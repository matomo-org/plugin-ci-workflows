#!/bin/bash
# Tests merge_translation_pr.sh against a stub gh: when it approves and merges, when it withdraws an
# approval, and when it leaves the pull request for a person.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/bash/merge_translation_pr.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0
HEAD=aaaaaaa

fail() {
    echo "FAIL - $*" >&2
    failures=$((failures + 1))
}

mkdir "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/bin/bash
echo "$*" >> "$GH_LOG"
# Applies the caller's own --jq filter to canned JSON, so the filters are tested too.
filter=
for (( i = 1; i < $#; i++ )); do [[ "${!i}" == --jq ]] && { j=$((i + 1)); filter="${!j}"; }; done
case "$*" in
    'api user --jq .login') echo approver ;;
    *'--method POST'*'/labels'*) ;;
    *'--method POST'*'/requested_reviewers'*) [[ -z "${STUB_REQUEST_FAILS:-}" ]] || { echo 'Not found' >&2; exit 1; } ;;
    *'/requested_reviewers --jq'*) jq -r "$filter" <<< "${STUB_REQUESTED:-{\"users\": [], \"teams\": []\}}" ;;
    *'/reviews --jq'*) jq -r "$filter" <<< "${STUB_REVIEWS:-[]}" ;;
    *'--method PUT'*'/merge'*) touch "$GH_LOG.merged"; [[ -z "${STUB_MERGE_FAILS:-}" ]] || { echo 'Base branch was modified' >&2; exit 1; } ;;
    *'--method PUT'*'/dismissals'*) [[ -z "${STUB_DISMISS_FAILS:-}" ]] || exit 1 ;;
    'api repos/matomo-org/plugin-Demo/pulls/7 --jq .head.sha') [[ -z "${STUB_HEAD_FAILS:-}" ]] || exit 1; [[ -e "$GH_LOG.merged" ]] && echo "${STUB_HEAD_AFTER_MERGE:-aaaaaaa}" || echo aaaaaaa ;;
    'api repos/matomo-org/plugin-Demo/pulls/7 --jq'*) echo "${STUB_PR:-open aaaaaaa weblate matomo-org/plugin-Demo 6.x-dev}" ;;
    *'/contents/lang/en.json?ref=6.x-dev --jq'*) echo "${STUB_EN_NOW:-e1}" ;;
    *'/contents/lang/en.json?ref='*) echo e1 ;;
    'api repos/matomo-org/plugin-Demo --jq'*) jq -r "$filter" <<< "${STUB_REPO:-{\"allow_merge_commit\": true\}}" ;;
esac
EOF
chmod +x "$WORK/bin/gh"

APPROVAL="Only translation files change, and each changed string keeps the markup and placeholders of its English source."

# A review as the API lists it: id, commit, and optionally state, user and body.
review() {
    jq -nc --arg id "$1" --arg sha "$2" --arg state "${3:-APPROVED}" --arg user "${4:-approver}" --arg body "${5:-$APPROVAL}" \
        '{id: ($id | tonumber), commit_id: $sha, state: $state, user: {login: $user}, body: $body}'
}
reviews() {
    jq -sc . <<< "$(printf '%s\n' "$@")"
}

# Runs the script with the check result $1; the rest are VAR=value settings for the stub.
run() {
    local result="$1"
    shift
    : > "$WORK/log"
    rm -f "$WORK/log.merged"
    env PATH="$WORK/bin:$PATH" GH_LOG="$WORK/log" GITHUB_REPOSITORY=matomo-org/plugin-Demo \
        APPROVER_TOKEN=token "$@" bash "$SCRIPT" 7 "$HEAD" "$result" bbbbbbb > "$WORK/out" 2>&1
}

check() {
    local label="$1" pattern="$2" want="$3"
    if [[ "$(grep -c -- "$pattern" "$WORK/log" || true)" != "$want" ]]; then
        fail "$label: expected $want call(s) matching '$pattern': $(tr '\n' ';' < "$WORK/log")"
    else
        echo "ok - $label"
    fi
}

run success
check 'approves the checked commit' "reviews -f event=APPROVE -f commit_id=$HEAD" 1
check 'merges only the checked commit' "/merge -f sha=$HEAD -f merge_method=merge" 1

run success STUB_REVIEWS="$(reviews "$(review 1 "$HEAD")")"
check 'does not approve twice' 'event=APPROVE' 0
check 'merges when already approved' '/merge' 1

run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb)" "$(review 2 "$HEAD" APPROVED approver 'Looks fine')" "$(review 3 "$HEAD" DISMISSED)")"
check 'approves again when its only live approval is for another commit' 'event=APPROVE' 1

run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED someone 'Hold')" "$(review 2 "$HEAD" COMMENTED someone 'Still')")"
check 'a request for changes holds the pull request' 'event=APPROVE\|/merge' 0
run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED someone 'Hold')" "$(review 2 "$HEAD" APPROVED someone 'Fine now')")"
check 'a later approval by the same reviewer lifts the hold' '/merge' 1
run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb DISMISSED someone 'Hold')")"
check 'a dismissed request for changes does not hold it' '/merge' 1

check 'a dismissed request for changes withdraws nothing' '/dismissals' 0
run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED someone 'Hold')" "$(review 3 ccccccc)")"
check 'a request for changes withdraws its approval of an earlier commit' 'reviews/3/dismissals' 1

run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED approver 'Hold')")"
check "the token's user requesting changes by hand holds it too" 'event=APPROVE\|/merge' 0
run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED approver 'Hold')" "$(review 2 bbbbbbb)")"
check "the script's own later approval does not lift that hold" 'event=APPROVE\|/merge' 0

run success STUB_EN_NOW=e2 STUB_REVIEWS="$(reviews "$(review 3 ccccccc)")"
check 'English changed on the base since the check: left alone' 'event=APPROVE\|/merge' 0
check 'English changed on the base since the check: its approval is withdrawn' 'reviews/3/dismissals' 1

run success STUB_REPO='{"allow_merge_commit": false, "allow_squash_merge": true}'
check 'squashes where merge commits are off' 'merge_method=squash' 1
run success STUB_REPO='{"allow_merge_commit": false, "allow_squash_merge": false}'
check 'rebases where only rebasing is allowed' 'merge_method=rebase' 1

run failure STUB_PR='open ccccccc weblate matomo-org/plugin-Demo' STUB_REVIEWS="$(reviews "$(review 1 ccccccc)")"
check 'a failed run for an older commit leaves the approvals alone' '/dismissals' 0

run failure STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb)" "$(review 2 "$HEAD")" "$(review 3 "$HEAD" APPROVED approver 'Looks fine')" "$(review 4 "$HEAD" APPROVED someone)")"
check 'withdraws each approval it gave when the check fails' '/dismissals' 2
check 'withdraws approval 1' 'reviews/1/dismissals' 1
check 'withdraws approval 2' 'reviews/2/dismissals' 1
check 'neither approves nor merges when the check fails' 'event=APPROVE\|/merge' 0

for pr in 'open ccccccc weblate matomo-org/plugin-Demo' 'closed aaaaaaa weblate matomo-org/plugin-Demo' \
    'open aaaaaaa someone matomo-org/plugin-Demo' 'open aaaaaaa weblate someone/plugin-Demo' \
    'open aaaaaaa someone someone/plugin-Demo' 'open aaaaaaa weblate null' 'open aaaaaaa weblate weblatex/plugin-Demo'; do
    run success STUB_PR="$pr 6.x-dev"
    check "leaves alone: $pr" 'event=APPROVE\|/merge' 0
done

run success STUB_PR='open aaaaaaa weblate weblate/plugin-Demo 6.x-dev'
check "merges from the author's fork" "/merge -f sha=$HEAD" 1

run success STUB_MERGE_FAILS=1
if grep -q '^::warning::#7 passed the translation check, but could not be merged' "$WORK/out"; then
    echo 'ok - a refused merge is left for a person with a warning'
else
    fail "a refused merge: $(tr '\n' ' ' < "$WORK/out")"
fi
check 'a refused merge at the checked head withdraws nothing' '/dismissals' 0

# The head moves between the approval and the merge: the approval of the old commit goes, and one a
# newer run gave the new head stays.
run success STUB_MERGE_FAILS=1 STUB_HEAD_AFTER_MERGE=ccccccc STUB_REVIEWS="$(reviews "$(review 1 "$HEAD")" "$(review 2 ccccccc)")"
check 'withdraws its approval of the commit the pull request moved on from' 'reviews/1/dismissals' 1
check 'keeps the approval a newer run gave the new head' 'reviews/2/dismissals' 0

run failure STUB_DISMISS_FAILS=1 STUB_REVIEWS="$(reviews "$(review 1 "$HEAD")" "$(review 2 bbbbbbb)")"
check 'tries every withdrawal when one is refused' '/dismissals' 2
if [[ "$(grep -c '^::warning::Could not withdraw approval' "$WORK/out")" == 2 ]]; then
    echo 'ok - each refused withdrawal is a warning'
else
    fail "refused withdrawals: $(tr '\n' ' ' < "$WORK/out")"
fi

run success STUB_MERGE_FAILS=1 STUB_HEAD_FAILS=1
if grep -q '^::warning::#7 passed the translation check, but could not be merged' "$WORK/out"; then
    echo 'ok - a refused merge still warns when the head cannot be read'
else
    fail "a refused merge with an unreadable head: $(tr '\n' ' ' < "$WORK/out")"
fi

run success STUB_REPO='{"allow_merge_commit": null, "allow_squash_merge": null}'
check 'merges when the token cannot see the merge settings' 'merge_method=merge' 1

run success APPROVER_TOKEN=
check 'does nothing without a token' '' 0
if grep -q '^::warning::No approver token' "$WORK/out"; then
    echo 'ok - a missing token is a warning'
else
    fail "a missing token: $(tr '\n' ' ' < "$WORK/out")"
fi

# Asking for a review, when the pull request is left for a person.
ASK='requested_reviewers -f team_reviewers\[\]=plugin-reviewers'
run success
check 'a merged pull request is not labelled' '/labels' 0
check 'nobody is asked to review a merged pull request' "$ASK" 0

run failure STUB_REVIEWS="$(reviews "$(review 1 "$HEAD")")"
check 'a failed check labels it Needs Review' 'labels -f labels\[\]=Needs Review' 1
check "a failed check asks the organisation's plugin reviewers, past the script's own approval" "$ASK" 1
run failure REVIEWER_TEAM=translators
check 'reviewer-team names the team asked' 'team_reviewers\[\]=translators' 1
run failure STUB_PR='open ccccccc weblate matomo-org/plugin-Demo 6.x-dev'
check 'a failed run for an older commit asks nobody' 'requested_reviewers\|/labels' 0
run failure STUB_PR='closed aaaaaaa weblate matomo-org/plugin-Demo 6.x-dev'
check 'a failed run on a closed pull request asks nobody' 'requested_reviewers\|/labels' 0
run failure STUB_REQUESTED='{"users": [], "teams": [{"slug": "plugin-reviewers"}]}'
check 'a team already requested is not asked again' "$ASK" 0
run failure STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb COMMENTED someone 'Looking')")"
check 'a pull request someone has reviewed is not sent for review' "$ASK" 0
run failure STUB_REQUEST_FAILS=1
if grep -q '^::warning::Could not request review from matomo-org/plugin-reviewers on #7' "$WORK/out"; then
    echo 'ok - a refused review request is a warning'
else
    fail "a refused review request: $(tr '\n' ' ' < "$WORK/out")"
fi

run success STUB_EN_NOW=e2
check 'English changed on the base since the check: asks for a review' "$ASK" 1
run success STUB_MERGE_FAILS=1
check 'a refused merge at the checked head asks for a review' "$ASK" 1
run success STUB_MERGE_FAILS=1 STUB_HEAD_AFTER_MERGE=ccccccc
check 'a refused merge after the head moved asks nobody' "$ASK" 0
run success STUB_REVIEWS="$(reviews "$(review 1 bbbbbbb CHANGES_REQUESTED someone 'Hold')")"
check 'a request for changes asks nobody' "$ASK" 0

if (( failures > 0 )); then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "All merge_translation_pr tests passed."
