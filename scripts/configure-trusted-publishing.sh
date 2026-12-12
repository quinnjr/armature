#!/usr/bin/env bash
# =============================================================================
# Configure crates.io Trusted Publishing for every member crate
# =============================================================================
#
# Each member crate lives in its own repository (a submodule here) and
# publishes itself from that repository's `.github/workflows/release.yml`,
# exchanging a GitHub OIDC token for a short-lived crates.io token. crates.io
# accepts that exchange only for a crate that has a matching GitHub Trusted
# Publisher. This script creates that publisher for each crate:
#
#   owner        armature-framework (from the crate's `repository` URL)
#   repository   the crate's own repository (from its `repository` URL)
#   workflow     release.yml
#   environment  crates-io
#
# It is idempotent: a crate that already has this exact publisher is left
# alone. Publishers other than this one are reported, never deleted.
#
# Usage:
#   CRATES_IO_TOKEN=... ./scripts/configure-trusted-publishing.sh [OPTIONS]
#
# Options:
#   --dry-run         Show what would change; send only read requests
#   --crate NAME      Only this crate (can be repeated)
#   --root DIR        Workspace checkout to read the crates from (default: the
#                     one holding this script; a git worktree has no
#                     submodules checked out, so point it at one that does)
#   --trustpub-only   Also set the crate to accept only Trusted Publishing,
#                     which makes token-based `cargo publish` (and therefore
#                     scripts/publish.sh) fail for it
#   --help            Show this help
#
# Environment:
#   CRATES_IO_TOKEN   A crates.io API token of an owner of the crates. Give it
#                     a short expiry and revoke it afterwards. --dry-run needs it too:
#                     only an owner can list a crate's publishers.
#
# Requires the submodules to be checked out (`git submodule update --init`),
# plus cargo, curl and jq.
# =============================================================================

set -euo pipefail

API="https://crates.io/api/v1"
USER_AGENT="armature-trusted-publishing-script/1.0 (+https://github.com/armature-framework/armature)"
WORKFLOW="release.yml"
ENVIRONMENT="crates-io"
# The workspace root is published by scripts/publish.sh, not by a per-repo
# release workflow, so it gets no publisher here.
ROOT_PACKAGE="armature-framework"

DRY_RUN=false
TRUSTPUB_ONLY=false
ONLY_CRATES=()
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

show_help() {
    awk 'NR > 4 && /^# =====/ { exit } NR > 4 { sub(/^# ?/, ""); print }' "$0"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        --trustpub-only) TRUSTPUB_ONLY=true; shift ;;
        --crate)
            if [[ $# -lt 2 ]]; then
                echo "--crate needs a crate name" >&2
                exit 2
            fi
            ONLY_CRATES+=("$2"); shift 2 ;;
        --root)
            if [[ $# -lt 2 ]]; then
                echo "--root needs a directory" >&2
                exit 2
            fi
            ROOT="$(cd "$2" && pwd)"; shift 2 ;;
        --help|-h) show_help; exit 0 ;;
        *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

for tool in cargo curl jq; do
    if ! command -v "$tool" >/dev/null; then
        echo "error: $tool is required" >&2
        exit 1
    fi
done

# Listing a crate's publishers is owner-only too, so even --dry-run needs it.
if [[ -z "${CRATES_IO_TOKEN:-}" ]]; then
    echo "error: set CRATES_IO_TOKEN" >&2
    exit 1
fi

# name<TAB>owner<TAB>repo for every publishable member, taken from each
# crate's own `repository` URL so the publisher matches where it releases from.
if ! metadata="$(cd "$ROOT" && cargo metadata --no-deps --format-version 1 2>/dev/null)"; then
    echo "error: cargo metadata failed; are the submodules checked out?" >&2
    echo "       git submodule update --init" >&2
    exit 1
fi
mapfile -t CRATES < <(jq -r --arg root "$ROOT_PACKAGE" '
    .packages[]
    | select(.publish != [] and .name != $root)
    | [.name, (.repository // "")] | @tsv' <<<"$metadata" | sort)

# api METHOD PATH [JSON] -> sets HTTP_CODE and BODY
api() {
    local method="$1" path="$2" data="${3:-}"
    # The token goes in through a header file on stdin, so it never appears
    # in the process list.
    local args=(-sS -X "$method" -A "$USER_AGENT" -H "Accept: application/json"
        -H @- -w '\n%{http_code}' --retry 3 --retry-connrefused)
    if [[ -n "$data" ]]; then
        args+=(-H "Content-Type: application/json" --data "$data")
    fi
    local out
    # A network failure fails only this crate, not the whole run.
    if ! out="$(printf 'Authorization: %s\n' "$CRATES_IO_TOKEN" | curl "${args[@]}" "$API$path")"; then
        HTTP_CODE="000"
        BODY="request failed (network)"
        return 0
    fi
    HTTP_CODE="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}

selected() {
    local name="$1"
    if [[ ${#ONLY_CRATES[@]} -eq 0 ]]; then
        return 0
    fi
    local c
    for c in "${ONLY_CRATES[@]}"; do
        if [[ "$c" == "$name" ]]; then
            return 0
        fi
    done
    return 1
}

created=0 present=0 failed=0
for line in "${CRATES[@]}"; do
    IFS=$'\t' read -r name repository <<<"$line"
    if ! selected "$name"; then
        continue
    fi

    if [[ ! "$repository" =~ ^https://github\.com/([^/]+)/([^/]+)/?$ ]]; then
        echo "✗ $name: repository '$repository' is not a GitHub URL"
        failed=$((failed + 1))
        continue
    fi
    owner="${BASH_REMATCH[1]}"
    repo="${BASH_REMATCH[2]%.git}"

    api GET "/trusted_publishing/github_configs?crate=$name"
    if [[ "$HTTP_CODE" != 200 ]]; then
        echo "✗ $name: listing publishers returned HTTP $HTTP_CODE: $BODY"
        failed=$((failed + 1))
        continue
    fi

    match="$(jq -r --arg o "$owner" --arg r "$repo" --arg w "$WORKFLOW" --arg e "$ENVIRONMENT" '
        [.github_configs[]
         | select((.repository_owner | ascii_downcase) == ($o | ascii_downcase)
                  and (.repository_name | ascii_downcase) == ($r | ascii_downcase)
                  and .workflow_filename == $w
                  and (.environment // "") == $e)] | length' <<<"$BODY")"
    others="$(jq -r --arg o "$owner" --arg r "$repo" --arg w "$WORKFLOW" --arg e "$ENVIRONMENT" '
        [.github_configs[]
         | select(((.repository_owner | ascii_downcase) == ($o | ascii_downcase)
                   and (.repository_name | ascii_downcase) == ($r | ascii_downcase)
                   and .workflow_filename == $w
                   and (.environment // "") == $e) | not)
         | "\(.repository_owner)/\(.repository_name) \(.workflow_filename) env=\(.environment // "-")"]
        | join("; ")' <<<"$BODY")"
    if [[ -n "$others" ]]; then
        echo "  note: $name also trusts: $others"
    fi

    if [[ "$match" -gt 0 ]]; then
        echo "✓ $name: already trusts $owner/$repo $WORKFLOW (env $ENVIRONMENT)"
        present=$((present + 1))
    elif [[ "$DRY_RUN" == true ]]; then
        echo "~ $name: would trust $owner/$repo $WORKFLOW (env $ENVIRONMENT)"
    else
        payload="$(jq -nc --arg c "$name" --arg o "$owner" --arg r "$repo" \
            --arg w "$WORKFLOW" --arg e "$ENVIRONMENT" \
            '{github_config: {crate: $c, repository_owner: $o, repository_name: $r,
                              workflow_filename: $w, environment: $e}}')"
        api POST "/trusted_publishing/github_configs" "$payload"
        if [[ "$HTTP_CODE" == 200 || "$HTTP_CODE" == 201 ]]; then
            echo "+ $name: now trusts $owner/$repo $WORKFLOW (env $ENVIRONMENT)"
            created=$((created + 1))
        else
            echo "✗ $name: creating the publisher returned HTTP $HTTP_CODE: $BODY"
            failed=$((failed + 1))
            continue
        fi
    fi

    if [[ "$TRUSTPUB_ONLY" == true ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            echo "~ $name: would accept Trusted Publishing only"
        else
            api PATCH "/crates/$name" '{"crate":{"trustpub_only":true}}'
            if [[ "$HTTP_CODE" == 200 ]]; then
                echo "  $name: now accepts Trusted Publishing only"
            else
                echo "✗ $name: setting trustpub_only returned HTTP $HTTP_CODE: $BODY"
                failed=$((failed + 1))
            fi
        fi
    fi

    # Stay well inside crates.io's API rate limits.
    sleep 1
done

echo
echo "Created: $created  Already present: $present  Failed: $failed"
if [[ "$failed" -gt 0 ]]; then
    exit 1
fi
