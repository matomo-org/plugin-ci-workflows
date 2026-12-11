#!/bin/bash
# Decides whether the test autofix should run for a failed test workflow run, and collects what the
# agent needs: the failed jobs' logs and whether a UI job failed.
#
# Environment (all required unless noted):
#   GH_TOKEN             token with actions: write (rerun) and actions: read (logs)
#   GITHUB_REPOSITORY    owner/repo of the calling repository
#   GITHUB_OUTPUT        the step's output file
#   RUN_ID               id of the failed run (github.event.workflow_run.id)
#   RUN_EVENT            event that started it (github.event.workflow_run.event)
#   RUN_HEAD_REPO        github.event.workflow_run.head_repository.full_name
#   RUN_HEAD_BRANCH      github.event.workflow_run.head_branch
#   RUN_HEAD_SHA         github.event.workflow_run.head_sha
#   BRANCHES             whitespace-separated development branches to fix
#   FIX_BRANCH_PREFIX    prefix of the fix branch; the base branch is appended
#   RERUN_FIRST          'true' to rerun the failed jobs once before any fix
#   RERUN_WAIT_MINUTES   how long to wait for that rerun
#   LOGS_DIR             directory to write one log file per failed job into
#
# Outputs: should_run, base_branch, head_sha, fix_branch, run_url, failed_jobs, has_ui.
# Every "no" is a notice and a successful exit: a skipped fix is not a failure of this workflow.
set -euo pipefail

POLL_SECONDS="${POLL_SECONDS:-60}"
MAX_LOG_BYTES="${MAX_LOG_BYTES:-5242880}" # 5 MiB a job, from the end, where the failures are
api="repos/$GITHUB_REPOSITORY"

output() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }

skip() {
  echo "::notice::No test fix: $1"
  output should_run false
  exit 0
}

# The caller's `if:` filters these too. They are checked again here because this workflow is the
# one that holds the OpenAI key and the write token, and a caller's condition can be edited.
if [ "$RUN_HEAD_REPO" != "$GITHUB_REPOSITORY" ]; then
  skip "the run is from $RUN_HEAD_REPO, not $GITHUB_REPOSITORY."
fi
case "$RUN_EVENT" in
  push|schedule|workflow_dispatch) ;;
  *) skip "the run was started by $RUN_EVENT, and only push, schedule and workflow_dispatch runs are fixed." ;;
esac
in_list=false
for branch in $BRANCHES; do
  [ "$branch" = "$RUN_HEAD_BRANCH" ] && in_list=true
done
if [ "$in_list" != true ]; then
  skip "$RUN_HEAD_BRANCH is not one of the branches to fix ($BRANCHES)."
fi

fix_branch="${FIX_BRANCH_PREFIX}${RUN_HEAD_BRANCH}"

# A run of an older commit is superseded by the run of the branch's head, which fixes or skips itself.
branch_head=$(gh api "$api/branches/$RUN_HEAD_BRANCH" --jq .commit.sha)
if [ "$branch_head" != "$RUN_HEAD_SHA" ]; then
  skip "$RUN_HEAD_BRANCH has moved on from $RUN_HEAD_SHA to $branch_head since this run."
fi

# One fix pull request per branch. A person reviews it; this workflow does not refresh it.
open_pr=$(gh pr list --repo "$GITHUB_REPOSITORY" --head "$fix_branch" --base "$RUN_HEAD_BRANCH" \
  --state open --json url --jq '.[0].url // ""')
if [ -n "$open_pr" ]; then
  skip "a fix pull request is already open: $open_pr"
fi

run_json() { gh api "$api/actions/runs/$RUN_ID" --jq "$1"; }

attempt=$(run_json .run_attempt)
if [ "$RERUN_FIRST" = true ] && [ "$attempt" = 1 ]; then
  # Most failures on a commit that passed before are flakes, and a rerun costs no agent run. The
  # rerun is waited for here rather than picked up from its own workflow_run event: whether a rerun
  # requested with GITHUB_TOKEN raises one is not something to depend on. If it does, that second
  # run of this workflow queues behind this one and then finds the fix pull request already open.
  echo "Rerunning the failed jobs of run $RUN_ID once before any fix."
  gh api -X POST "$api/actions/runs/$RUN_ID/rerun-failed-jobs" > /dev/null
  polls=$(( RERUN_WAIT_MINUTES * 60 / POLL_SECONDS ))
  while :; do
    sleep "$POLL_SECONDS"
    read -r attempt status conclusion < <(run_json '"\(.run_attempt) \(.status) \(.conclusion)"')
    if [ "$attempt" -ge 2 ] && [ "$status" = completed ]; then
      break
    fi
    if (( polls-- <= 0 )); then
      skip "the rerun of run $RUN_ID did not finish within $RERUN_WAIT_MINUTES minutes."
    fi
  done
  if [ "$conclusion" != failure ]; then
    skip "the rerun of run $RUN_ID finished with '$conclusion', so the failure was not repeatable."
  fi
  echo "The rerun failed again, so the failure is repeatable."
fi

mkdir -p "$LOGS_DIR"
failed=()
has_ui=false
while IFS=$'\t' read -r job_id job_name; do
  failed+=("$job_name")
  case "$job_name" in
    *UI*) has_ui=true ;;
  esac
  # A name such as "Plugin X Tests (matomo6_max_php, minimum_required_matomo)" becomes a file name.
  file="$LOGS_DIR/$(printf '%s' "$job_name" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-120).log"
  if ! gh api "$api/actions/jobs/$job_id/logs" 2>/dev/null | tail -c "$MAX_LOG_BYTES" > "$file"; then
    echo "::warning::Could not download the log of job '$job_name'."
  fi
done < <(gh api --paginate "$api/actions/runs/$RUN_ID/attempts/$attempt/jobs" \
  --jq '.jobs[] | select(.conclusion == "failure") | "\(.id)\t\(.name)"')

if [ "${#failed[@]}" -eq 0 ]; then
  skip "run $RUN_ID attempt $attempt has no failed job (all cancelled or skipped?)."
fi

failed_jobs=$(printf '%s, ' "${failed[@]}")
output base_branch "$RUN_HEAD_BRANCH"
output head_sha "$RUN_HEAD_SHA"
output fix_branch "$fix_branch"
output run_url "https://github.com/$GITHUB_REPOSITORY/actions/runs/$RUN_ID/attempts/$attempt"
output failed_jobs "${failed_jobs%, }"
output has_ui "$has_ui"
output should_run true
echo "Fixing ${#failed[@]} failed job(s) of run $RUN_ID attempt $attempt: ${failed_jobs%, }"
