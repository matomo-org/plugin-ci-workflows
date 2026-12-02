#!/bin/bash
# Tests the Marketplace import check and its one re-send of a missing tag, with fake gh and curl.
# shellcheck disable=SC2016,SC2034 # The checks are eval'd strings, which read $code and $TAG_OBJECT.

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/bash/check_marketplace_import.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAKE_BIN="$WORK/bin"
mkdir "$FAKE_BIN"
# FAKE_MP lists the Marketplace's answers in turn, the last repeating: listed, missing, newer
# (a later version listed), absent (404) or error (500).
cat > "$FAKE_BIN/curl" <<'SH'
#!/bin/bash
out=""
while (( $# )); do
    [[ "$1" == -o ]] && out="$2"
    shift
done
calls=$(( $(cat "$FAKE_MP_CALLS" 2>/dev/null || echo 0) + 1 ))
echo "$calls" > "$FAKE_MP_CALLS"
IFS=, read -ra answers <<< "$FAKE_MP"
answer="${answers[$(( calls <= ${#answers[@]} ? calls - 1 : ${#answers[@]} - 1 ))]}"
case "$answer" in
    listed) echo '{"latestVersion":"6.0.1","versions":[{"name":"6.0.1"}]}' > "$out"; printf 200 ;;
    missing) echo '{"latestVersion":"6.0.0","versions":[{"name":"6.0.0"}]}' > "$out"; printf 200 ;;
    newer) echo '{"latestVersion":"6.0.2","versions":[{"name":"6.0.2"}]}' > "$out"; printf 200 ;;
    absent) echo '{}' > "$out"; printf 404 ;;
    error) echo 'oops' > "$out"; printf 500 ;;
esac
SH
cat > "$FAKE_BIN/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
# FAKE_GH_LOOKUP=error fails the release lookups as a GitHub outage would.
if [[ "${FAKE_GH_LOOKUP:-}" == error && "$*" == *releases/* && "$*" != *'--method PATCH'* ]]; then
    echo 'gh: Server Error (HTTP 502)' >&2
    exit 1
fi
case "$*" in
    *'--method PATCH'*) exit 0 ;;
    *releases/latest*) echo 6.0.1 ;;
    # The release was published just now, by the run finishing it.
    *published_at*) date +%s ;;
    *'releases/tags/6.0.1 --jq .id'*) echo 77 ;;
    *'releases/tags/'*) echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
    *) echo "Unexpected gh invocation: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$FAKE_BIN/curl" "$FAKE_BIN/gh"

git init -q --bare "$WORK/origin.git"
git init -q "$WORK/plugin"
git -C "$WORK/plugin" remote add origin "$WORK/origin.git"
printf '{"name":"Example","version":"6.0.1","require":{"matomo":">=6.0.0-b1,<7.0.0-b1"}}\n' > "$WORK/plugin/plugin.json"
git -C "$WORK/plugin" add plugin.json
# Tagged an hour ago, as by an earlier run.
export GIT_COMMITTER_DATE="@$(( $(date +%s) - 3600 )) +0000" GIT_AUTHOR_DATE="@$(( $(date +%s) - 3600 )) +0000"
git -C "$WORK/plugin" -c user.name=Test -c user.email=test@example.com commit -qm Release
git -C "$WORK/plugin" -c user.name=Test -c user.email=test@example.com tag -a 6.0.1 -m 6.0.1
unset GIT_COMMITTER_DATE GIT_AUTHOR_DATE
git -C "$WORK/plugin" push -q origin HEAD:refs/heads/6.x-dev refs/tags/6.0.1
TAG_OBJECT=$(git -C "$WORK/origin.git" rev-parse refs/tags/6.0.1)

tests=0
failures=0
check() {
    tests=$((tests + 1))
    if eval "$2"; then
        echo "ok - $1"
    else
        echo "FAIL - $1"
        failures=$((failures + 1))
    fi
}

# Runs the check with the Marketplace answering FAKE_MP; GRACE is how long the import is given.
run() {
    rm -f "$WORK/calls" "$WORK/gh.log"
    touch "$WORK/gh.log"
    (cd "$WORK/plugin" && PATH="$FAKE_BIN:$PATH" FAKE_MP="$1" FAKE_MP_CALLS="$WORK/calls" FAKE_GH_LOG="$WORK/gh.log" \
        GITHUB_REPOSITORY=matomo-org/plugin-Example MARKETPLACE_GRACE_SECONDS="${GRACE:-0}" MARKETPLACE_POLL_SECONDS=0 \
        MARKETPLACE_RESEND="${RESEND:-false}" MARKETPLACE_NEW_TAG="${NEW_TAG:-}" FAKE_GH_LOOKUP="${GH_LOOKUP:-}" \
        bash "$SCRIPT" Example "${@:2}" > "$WORK/out" 2>&1)
    code=$?
}
resent() { grep -q -- '--method PATCH' "$WORK/gh.log"; }

run listed 6.0.1
check "a listed version passes without a re-send" '[[ $code == 0 ]] && ! resent'

run newer 6.0.1
check "a version superseded by a later one passes without a re-send" \
    '[[ $code == 0 ]] && ! resent && grep -q "a later version is on the Marketplace" "$WORK/out"'

run absent 6.0.1
check "a plugin not on the Marketplace is not checked" '[[ $code == 0 ]] && ! resent && grep -q "not on the Marketplace, so" "$WORK/out"'

run error 6.0.1
check "an unreadable Marketplace fails without a re-send after three tries" \
    '[[ $code != 0 ]] && ! resent && [[ $(cat "$WORK/calls") == 3 ]]'

run error,listed 6.0.1
check "one failed Marketplace request is retried rather than failing the run" '[[ $code == 0 ]]'

run listed 6.0.9
check "an untagged version is skipped" '[[ $code == 0 ]] && [[ ! -e $WORK/calls ]]'

GRACE=7200 run missing,missing,listed 6.0.1
check "a recent tag is polled until it is listed, not re-sent" '[[ $code == 0 ]] && ! resent && [[ $(cat "$WORK/calls") == 3 ]]'

run missing 6.0.1
check "a scheduled run reports a missing version without re-sending it" \
    '[[ $code != 0 ]] && ! resent && grep -q "by hand to re-send" "$WORK/out"'

# A deadline five seconds out, so the run polls briefly instead of for the whole grace period.
TAG_TIME=$(git -C "$WORK/plugin" for-each-ref --format='%(creatordate:unix)' refs/tags/6.0.1)
RESEND=true GRACE=$(( $(date +%s) - TAG_TIME + 5 )) run missing 6.0.1
check "a person's run does not re-send a tag pushed within the grace period" '[[ $code != 0 ]] && ! resent'

RESEND=true NEW_TAG=6.0.1 run missing 6.0.1
check "a person's run never re-sends the tag it pushed itself" '[[ $code != 0 ]] && ! resent'

GRACE=300 NEW_TAG=6.0.1 run missing,listed 6.0.1
check "the tag this run pushed is polled from now, though its commit is older" '[[ $code == 0 ]] && [[ $(cat "$WORK/calls") == 2 ]]'

RESEND=true run missing,listed 6.0.1
check "a person's run re-sends a missing version once and then passes" \
    '[[ $code == 0 ]] && resent && grep -q "after its tag was re-sent" "$WORK/out"'
check "the re-sent tag is the same tag object" '[[ $(git -C "$WORK/origin.git" rev-parse refs/tags/6.0.1) == "$TAG_OBJECT" ]]'
check "the release is published again as latest, as it was" \
    'grep -q "releases/77 --raw-field tag_name=6.0.1 --field draft=false --raw-field make_latest=true" "$WORK/gh.log"'

RESEND=true GRACE=300 run missing,listed 6.0.1
check "a person's run re-sends an older tag whose release it published just now" '[[ $code == 0 ]] && resent'

RESEND=true GH_LOOKUP=error run missing 6.0.1
check "a failed release lookup leaves the tag alone" \
    '[[ $code != 0 ]] && ! resent && [[ $(git -C "$WORK/origin.git" rev-parse refs/tags/6.0.1) == "$TAG_OBJECT" ]] && grep -q "was not re-sent" "$WORK/out"'

RESEND=true run missing 6.0.1
check "a version still missing after the re-send fails the run" \
    '[[ $code != 0 ]] && [[ $(grep -c -- "--method PATCH" "$WORK/gh.log") == 1 ]] && grep -q "still not on the Marketplace" "$WORK/out"'

# Origin refuses the tag's re-push while the block file exists, so the run is in its retry wait when
# it is cancelled.
cat > "$WORK/origin.git/hooks/pre-receive" <<SH
#!/bin/bash
while read -r old new ref; do
    if [[ "\$new" != 0000000000000000000000000000000000000000 && -e "$WORK/block" ]]; then
        touch "$WORK/refused"
        exit 1
    fi
done
SH
chmod +x "$WORK/origin.git/hooks/pre-receive"
touch "$WORK/block"
rm -f "$WORK/calls" "$WORK/refused"
(cd "$WORK/plugin" && exec env PATH="$FAKE_BIN:$PATH" FAKE_MP=missing FAKE_MP_CALLS="$WORK/calls" FAKE_GH_LOG="$WORK/gh.log" \
    GITHUB_REPOSITORY=matomo-org/plugin-Example MARKETPLACE_GRACE_SECONDS=0 MARKETPLACE_POLL_SECONDS=0 \
    MARKETPLACE_RESEND=true bash "$SCRIPT" Example 6.0.1 > "$WORK/out" 2>&1) &
pid=$!
for _ in $(seq 100); do
    [[ -e "$WORK/refused" ]] && break
    sleep 0.1
done
rm -f "$WORK/block"
kill -TERM "$pid"
wait "$pid"
check "a run cancelled while the tag is deleted pushes it back" \
    '[[ -e $WORK/refused ]] && [[ $(git -C "$WORK/origin.git" rev-parse refs/tags/6.0.1 2>/dev/null) == "$TAG_OBJECT" ]]'
rm -f "$WORK/origin.git/hooks/pre-receive"

echo
echo "$tests tests, $failures failures"
(( failures == 0 ))
