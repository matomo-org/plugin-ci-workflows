#!/bin/bash
# Checks that each given version reached plugins.matomo.org, which imports a tag when GitHub delivers
# its push. GitHub does not retry a failed delivery, so a version still missing once the import has
# had time is reported. When MARKETPLACE_RESEND is true, a version whose import time had passed
# before this run is re-sent once, by deleting the tag and pushing the same tag again: the
# Marketplace ignores the deletion and imports the new push. A version already listed is never
# re-sent, since a second import of it mails the developer that it is already published. When
# MARKETPLACE_UNREADABLE is warn, as for a caller that checks again later, a listing that cannot be
# read is a warning rather than a failure.
# Usage: check_marketplace_import.sh <plugin-name> <version>...

set -uo pipefail

PLUGIN_NAME="${1:-}"
shift || true
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}"
MARKETPLACE_URL="${MARKETPLACE_URL:-https://plugins.matomo.org}"
# How long after a tag is pushed its import is given before it counts as missing.
GRACE_SECONDS="${MARKETPLACE_GRACE_SECONDS:-300}"
POLL_SECONDS="${MARKETPLACE_POLL_SECONDS:-30}"
RESEND="${MARKETPLACE_RESEND:-false}"
UNREADABLE="${MARKETPLACE_UNREADABLE:-error}"

if [[ -z "$PLUGIN_NAME" || -z "$GITHUB_REPOSITORY" ]]; then
    echo "Usage: $0 <plugin-name> <version>..." >&2
    exit 1
fi

listing=$(mktemp)
# Set while a tag is deleted and not yet pushed back, so a cancelled job still restores it.
pending_tag=""
# shellcheck disable=SC2317 # Only the EXIT trap calls it.
cleanup() {
    [[ -n "$pending_tag" ]] && git push --quiet origin "refs/tags/$pending_tag"
    rm -f "$listing"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# The Matomo major the version is for, from its tag's plugin.json, since a premium plugin's listing
# only shows the newest version for the Matomo version asked about.
matomo_major() {
    git show "refs/tags/$1:plugin.json" 2>/dev/null | python3 -I -c '
import json, re, sys
require = (json.load(sys.stdin).get("require") or {})
match = re.search(r">=?\s*v?(\d+)", str(require.get("matomo") or require.get("piwik") or ""))
print(match.group(1) if match else "")
' 2>/dev/null
}

# Prints listed, superseded, missing, absent (the plugin is not on the Marketplace) or unknown.
marketplace_state() {
    local version="$1" major="$2" status
    status=$(curl -sS -o "$listing" -w '%{http_code}' --max-time 30 \
        "$MARKETPLACE_URL/api/2.0/plugins/$PLUGIN_NAME/info?piwik=$major.99.0&prefer_stable=1" 2>/dev/null) || status=000
    case "$status" in
        200) ;;
        404) echo absent; return ;;
        *) echo unknown; return ;;
    esac
    python3 -I - "$listing" "$version" <<'PY' 2>/dev/null || echo unknown
import json, re, sys

def key(v):
    return [int(p) for p in re.findall(r"\d+", v)]

info = json.load(open(sys.argv[1], encoding="utf-8"))
version = sys.argv[2]
names = [str(v.get("name")) for v in info.get("versions") or [] if isinstance(v, dict)]
latest = str(info.get("latestVersion") or "")
if version in names or latest == version:
    print("listed")
elif latest and key(latest) > key(version):
    # A later version is out, so this one is not worth a re-send.
    print("superseded")
else:
    print("missing")
PY
}

# When the tag was made: an annotated tag's own date, or the date of the commit the workflow made
# just before tagging it. Not its release's, which a run publishing an older tag sets to now.
pushed_at() {
    local created
    created=$(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$1" 2>/dev/null)
    echo "${created:-0}"
}

# Polls until the version is listed or the deadline passes, and prints the last state. An unreadable
# listing is tried three times even past the deadline, so one failed request does not fail the run.
wait_for() {
    local version="$1" major="$2" deadline="$3" state unknown_tries=0
    while :; do
        state=$(marketplace_state "$version" "$major")
        [[ "$state" == unknown ]] && unknown_tries=$((unknown_tries + 1))
        if [[ "$state" != missing && "$state" != unknown ]] \
            || { (( $(date +%s) >= deadline )) && [[ "$state" == missing || unknown_tries -ge 3 ]]; }; then
            echo "$state"
            return
        fi
        sleep "$POLL_SECONDS"
    done
}

# Deletes the tag and pushes it again at the same object, then republishes its GitHub release, which
# GitHub turns into a draft when the tag goes.
resend() {
    local version="$1" release_id="" make_latest=false object
    object=$(git rev-parse "refs/tags/$version") || return 1
    local lookup latest
    # Only a 404 means there is no release: deleting the tag drafts the release, which a lookup that
    # merely failed would leave unpublished.
    if lookup=$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$version" --jq .id 2>&1); then
        release_id="$lookup"
        if latest=$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name 2>&1); then
            [[ "$latest" == "$version" ]] && make_latest=true
        elif [[ "$latest" != *"(HTTP 404)"* ]]; then
            echo "::error::Could not look up the latest GitHub Release, so the $version tag was not re-sent. Run the workflow again to retry."
            return 1
        fi
    elif [[ "$lookup" != *"(HTTP 404)"* ]]; then
        echo "::error::Could not look up the GitHub Release for $version, so its tag was not re-sent. Run the workflow again to retry."
        return 1
    fi
    pending_tag="$version"
    if ! git push --quiet origin ":refs/tags/$version"; then
        pending_tag=""
        echo "::error::Could not delete the $version tag to re-send it to the Marketplace. Ask someone with access to the webhook to redeliver its push."
        return 1
    fi
    local attempt
    for attempt in 1 2 3; do
        git push --quiet origin "refs/tags/$version" && { pending_tag=""; break; }
        if (( attempt == 3 )); then
            pending_tag=""
            echo "::error::The $version tag was deleted to re-send it, but could not be pushed back. Push it again from $object."
            return 1
        fi
        sleep 5
    done
    if [[ -n "$release_id" ]] && ! gh api --method PATCH "repos/$GITHUB_REPOSITORY/releases/$release_id" \
            --raw-field "tag_name=$version" --field draft=false --raw-field "make_latest=$make_latest" >/dev/null; then
        echo "::error::The $version tag was re-sent, but its GitHub Release (id $release_id) could not be published again."
        return 1
    fi
}

status=0
for version in "$@"; do
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    if ! git fetch --quiet --no-tags origin "+refs/tags/$version:refs/tags/$version" 2>/dev/null; then
        echo "$version is not tagged, so there is nothing on the Marketplace to check."
        continue
    fi
    major=$(matomo_major "$version")
    if [[ -z "$major" ]]; then
        echo "::warning::Could not read the Matomo version $version requires from its plugin.json, so whether it reached the Marketplace was not checked."
        continue
    fi
    deadline=$(( $(pushed_at "$version") + GRACE_SECONDS ))
    # Only a tag whose import time had passed before this check is re-sent.
    overdue=false
    (( $(date +%s) >= deadline )) && overdue=true
    state=$(wait_for "$version" "$major" "$deadline")
    case "$state" in
        listed) echo "$PLUGIN_NAME $version is on the Marketplace."; continue ;;
        superseded) echo "$PLUGIN_NAME $version was not found, but a later version is on the Marketplace."; continue ;;
        absent) echo "$PLUGIN_NAME is not on the Marketplace, so $version was not checked."; continue ;;
        unknown)
            if [[ "$UNREADABLE" == warn ]]; then
                echo "::warning::Could not read the Marketplace listing for $PLUGIN_NAME, so whether $version reached it is unknown. A later check will look again."
            else
                echo "::error::Could not read the Marketplace listing for $PLUGIN_NAME, so whether $version reached it is unknown. Run the check again later."
                status=1
            fi
            continue ;;
    esac
    if [[ "$RESEND" != true || "$overdue" != true ]]; then
        echo "::error::$PLUGIN_NAME $version is not on the Marketplace, so its webhook delivery probably failed. Run the check with MARKETPLACE_RESEND=true once its import time has passed to re-send it."
        status=1
        continue
    fi
    echo "$PLUGIN_NAME $version is not on the Marketplace; re-sending its tag."
    if ! resend "$version"; then
        status=1
        continue
    fi
    state=$(wait_for "$version" "$major" $(( $(date +%s) + GRACE_SECONDS )))
    if [[ "$state" == listed || "$state" == superseded ]]; then
        echo "$PLUGIN_NAME $version reached the Marketplace after its tag was re-sent."
    else
        echo "::error::$PLUGIN_NAME $version is still not on the Marketplace after its tag was re-sent. Check the plugin's import errors, or ask someone with access to the webhook to look at its deliveries."
        status=1
    fi
done
exit "$status"
