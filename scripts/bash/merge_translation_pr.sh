#!/bin/bash
# Approves and merges a Weblate pull request whose translations passed check_translation_update.py,
# as APPROVER_TOKEN's user, or withdraws that user's approval when they did not pass, so an approval
# given to an earlier commit cannot carry over to one that failed. Leaves the pull request for a
# person whenever it is no longer the commit that was checked, or a merge is refused.
# A pull request left for a person at the checked commit is labelled Needs Review and sent for review
# to REVIEWER_TEAM or the organisation's plugin reviewers, unless someone is already reviewing it.
# Usage: merge_translation_pr.sh <pull request> <checked head commit> <check result> <checked base commit>

set -euo pipefail

PR="$1"
HEAD_SHA="$2"
CHECK_RESULT="$3"
BASE_SHA="$4"
TRANSLATION_AUTHOR="${TRANSLATION_AUTHOR:-weblate}"

# The callers grant the workflow's token only contents: read, so without the approver token nobody
# can be asked, and the run's warning is the only sign of the missing secret.
if [[ -z "${APPROVER_TOKEN:-}" ]]; then
    echo "::warning::No approver token, so #$PR is left for a person to review and merge, and nobody was asked to. Pass TESTS_ACCESS_TOKEN as approver-token to fix it."
    exit 0
fi
export GH_TOKEN="$APPROVER_TOKEN"
api="repos/$GITHUB_REPOSITORY/pulls/$PR"

approver=$(gh api user --jq .login)

APPROVAL="Only translation files change, and each changed string keeps the markup and placeholders of its English source."

# The approvals this script gave that still count, on any commit. Matching the body leaves alone an
# approval the token's user gave by hand.
approvals() {
    gh api --paginate "$api/reviews" \
        --jq ".[] | select(.state == \"APPROVED\" and .user.login == \"$approver\" and .body == \"$APPROVAL\") | \"\(.id) \(.commit_id)\""
}

# Withdraws those approvals, except one for the commit $2, which a newer run may have given.
withdraw() {
    local reason="$1" keep="${2:-}" id sha existing
    if ! existing=$(approvals); then
        echo "::warning::Could not list the approvals on #$PR to withdraw them."
        return 0
    fi
    while read -r id sha; do
        [[ -n "$id" && "$sha" != "$keep" ]] || continue
        if gh api --method PUT "$api/reviews/$id/dismissals" -f "message=$reason" > /dev/null; then
            echo "Withdrew approval $id from #$PR."
        else
            echo "::warning::Could not withdraw approval $id from #$PR."
        fi
    done <<< "$existing"
}

annotation() {
    local s="${1//[$'\r\n']/ }"
    echo "${s//%/%25}"
}

# As merge_plugin_release_date_pr.sh's ask_for_review does it.
ask_for_review() {
    local out team="${REVIEWER_TEAM:-}" owner="${GITHUB_REPOSITORY%%/*}"
    out=$(gh api --method POST "repos/$GITHUB_REPOSITORY/issues/$PR/labels" -f 'labels[]=Needs Review' 2>&1 >/dev/null) \
        || echo "::warning::Could not label #$PR Needs Review: $(annotation "$out")"
    if [[ -z "$team" ]]; then
        case "$owner" in
            matomo-org) team=plugin-reviewers ;;
            innocraft) team=premium-plugins-reviewers ;;
            *)
                echo "::warning::No reviewer team is known for $owner, so none was asked to review #$PR. Pass reviewer-team to name one."
                return 0
                ;;
        esac
    fi
    # A rerun or a new Weblate push must not notify the team again, and a reviewer leaves
    # requested_reviewers once they review, so both are read. This script's own reviews don't count.
    out=$(gh api "$api/requested_reviewers" --jq '(.users | length) + (.teams | length)' 2>&1) \
        || { echo "::warning::Could not read the requested reviewers on #$PR: $(annotation "$out")"; return 0; }
    [[ "$out" == 0 ]] || return 0
    # --paginate runs the filter on each page, so a count would print one number per page.
    out=$(gh api --paginate "$api/reviews" \
        --jq ".[] | select(.user.login != \"$approver\" or .body != \"$APPROVAL\") | .id" 2>&1) \
        || { echo "::warning::Could not read the reviews on #$PR: $(annotation "$out")"; return 0; }
    [[ -z "$out" ]] || return 0
    out=$(gh api --method POST "$api/requested_reviewers" -f "team_reviewers[]=$team" 2>&1 >/dev/null) \
        || echo "::warning::Could not request review from $owner/$team on #$PR: $(annotation "$out")"
}

pr=$(gh api "$api" --jq '"\(.state) \(.head.sha) \(.user.login) \(.head.repo.full_name) \(.base.ref)"')
read -r state head author head_repo base_ref <<< "$pr"

if [[ "$CHECK_RESULT" != success ]]; then
    # A run for a commit that is no longer the head leaves the approvals to the run for the head.
    if [[ "$head" == "$HEAD_SHA" ]]; then
        withdraw "The translation check no longer passes on $HEAD_SHA."
    fi
    echo "::notice::The translations need a person to review #$PR."
    if [[ "$state" == open && "$head" == "$HEAD_SHA" ]]; then
        ask_for_review
    fi
    exit 0
fi

# The branch is the plugin's own or in the author's fork; a deleted fork reads as null.
if [[ "$head_repo" == "$GITHUB_REPOSITORY" || "$head_repo" == "$TRANSLATION_AUTHOR/"* ]]; then
    trusted_head=1
else
    trusted_head=
fi
if [[ "$state" != open || "$head" != "$HEAD_SHA" || "$author" != "$TRANSLATION_AUTHOR" || -z "$trusted_head" ]]; then
    echo "::notice::#$PR is no longer the open $TRANSLATION_AUTHOR pull request at the checked commit, so it is left alone."
    exit 0
fi

# A person's request for changes holds the pull request until they approve or it is dismissed. Reviews
# are listed oldest first, and a comment leaves a reviewer's verdict as it was.
held=$(gh api --paginate "$api/reviews" \
    --jq ".[] | select(.state != \"COMMENTED\" and (.user.login != \"$approver\" or .body != \"$APPROVAL\")) | \"\(.user.login) \(.state)\"" |
    awk '{ last[$1] = $2 } END { for (user in last) if (last[user] == "CHANGES_REQUESTED") n++; print n + 0 }')
if (( held > 0 )); then
    withdraw "Changes are requested on the pull request."
    echo "::notice::Changes are requested on #$PR, so it is left for a person."
    exit 0
fi

# The strings were checked against the English at $BASE_SHA, but the merge ships the branch's English now.
checked_en=$(gh api "repos/$GITHUB_REPOSITORY/contents/lang/en.json?ref=$BASE_SHA" --jq .sha)
current_en=$(gh api "repos/$GITHUB_REPOSITORY/contents/lang/en.json?ref=$base_ref" --jq .sha)
if [[ "$checked_en" != "$current_en" ]]; then
    withdraw "lang/en.json has changed on $base_ref since the translation check."
    echo "::notice::lang/en.json has changed on $base_ref since the check, so #$PR is left for a person."
    ask_for_review
    exit 0
fi

# Captured first: grep -q stopping early would fail the pipeline under pipefail and approve twice.
existing=$(approvals)
if ! grep -q " $HEAD_SHA\$" <<< "$existing"; then
    gh api --method POST "$api/reviews" -f event=APPROVE -f "commit_id=$HEAD_SHA" -f "body=$APPROVAL" > /dev/null
    echo "Approved #$PR at $HEAD_SHA."
fi

# A merge commit where the repository allows one, as people merge these, and otherwise a squash. A
# token that cannot see the settings gets null for them, so only an explicit false rules one out.
method=$(gh api "repos/$GITHUB_REPOSITORY" --jq 'if .allow_merge_commit != false then "merge" elif .allow_squash_merge != false then "squash" else "rebase" end')
# sha makes GitHub refuse the merge if the head has moved on since the check.
if ! output=$(gh api --method PUT "$api/merge" -f "sha=$HEAD_SHA" -f "merge_method=$method" 2>&1); then
    # An approval of a commit that is no longer the head must not stand in for a review of the new one.
    # Unknown, it is treated as unmoved, so the warning below still reaches a person.
    head=$(gh api "$api" --jq .head.sha) || head="$HEAD_SHA"
    if [[ "$head" != "$HEAD_SHA" ]]; then
        withdraw "The pull request has moved on from $HEAD_SHA, which the translation check approved." "$head"
    fi
    echo "::warning::#$PR passed the translation check, but could not be merged, so a person needs to merge it: ${output//$'\n'/ }"
    if [[ "$head" == "$HEAD_SHA" ]]; then
        ask_for_review
    fi
    exit 0
fi
echo "Merged #$PR."
