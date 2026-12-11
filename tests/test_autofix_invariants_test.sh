#!/bin/bash

# The test autofix runs an AI agent over CI logs, holds OPENAI_API_KEY, and pushes to the calling
# repository. These assertions pin the controls that make that safe, so a refactor cannot quietly
# drop one:
#   - the job with the key can only read, and the key goes nowhere else;
#   - the agent runs sandboxed, without sudo;
#   - only push-pr can write contents, and only after the tests/-only guard;
#   - nothing approves or merges a pull request, and held CI runs are approved only on opt-in.

set -uo pipefail

WORKFLOW="$(dirname "$0")/../.github/workflows/plugin-test-autofix.yml"
FAILURES=0

check() {
  local description="$1"
  shift
  if "$@"; then
    echo "ok - $description"
  else
    echo "not ok - $description"
    FAILURES=$((FAILURES + 1))
  fi
}

if ! python3 -c 'import yaml' 2>/dev/null; then
  echo "not ok - PyYAML is not installed, so no invariant below can be checked"
  exit 1
fi

query() {
  python3 -c "
import sys, yaml
with open('$WORKFLOW') as handle:
    doc = yaml.safe_load(handle)
# PyYAML resolves the bare 'on' key to the boolean True.
doc['on'] = doc.pop(True, doc.get('on'))
jobs = doc['jobs']
def steps(job):
    return jobs[job].get('steps', [])
def body(step):
    return str(step.get('run', '')) + str(step.get('with', {}).get('script', ''))
$1
"
}

check "a workflow-level permission floor grants nothing" \
  query "sys.exit(0 if doc.get('permissions') == {'contents': 'none'} else 1)"

check "every job declares its own permissions block" \
  query "sys.exit(0 if all('permissions' in job for job in jobs.values()) else 1)"

check "the agent job can only read contents" \
  query "sys.exit(0 if jobs['agent']['permissions'] == {'contents': 'read'} else 1)"

check "only push-pr can write contents or pull requests" \
  query "
for name, job in jobs.items():
    perms = job.get('permissions') or {}
    writes = {k for k, v in perms.items() if v == 'write'} & {'contents', 'pull-requests', 'issues'}
    if writes and name != 'push-pr':
        sys.exit(1)
"

check "only preflight and approve-runs hold actions: write" \
  query "
holders = {n for n, j in jobs.items() if (j.get('permissions') or {}).get('actions') == 'write'}
sys.exit(0 if holders == {'preflight', 'approve-runs'} else 1)
"

check "OPENAI_API_KEY reaches only the codex step, as its key" \
  query "
import json
found = []
for name, job in jobs.items():
    for step in job.get('steps', []):
        if 'OPENAI_API_KEY' in json.dumps(step):
            found.append((name, step.get('uses', '').split('@')[0], step.get('with', {}).get('openai-api-key')))
    for key in ('env',):
        if 'OPENAI_API_KEY' in json.dumps(job.get(key, {})):
            sys.exit(1)
if 'OPENAI_API_KEY' in json.dumps(doc.get('env', {})):
    sys.exit(1)
sys.exit(0 if found == [('agent', 'openai/codex-action', '\${{ secrets.OPENAI_API_KEY }}')] else 1)
"

check "the artifact credentials reach only the screenshots job" \
  query "
import json
for name, job in jobs.items():
    if 'ARTIFACTS_HTTP' in json.dumps(job) and name != 'screenshots':
        sys.exit(1)
"

check "codex runs in workspace-write with drop-sudo, in the plugin checkout" \
  query "
codex = [s for s in steps('agent') if s.get('uses', '').startswith('openai/codex-action@')]
w = codex[0].get('with', {}) if len(codex) == 1 else {}
sys.exit(0 if w.get('sandbox') == 'workspace-write' and w.get('safety-strategy') == 'drop-sudo'
         and w.get('working-directory', '').endswith('/plugin') else 1)
"

check "every checkout drops its credentials" \
  query "
for job in jobs.values():
    for step in job.get('steps', []):
        if step.get('uses', '').startswith('actions/checkout@'):
            if step.get('with', {}).get('persist-credentials') is not False:
                sys.exit(1)
"

check "push-pr runs the tests/-only guard before it opens the pull request" \
  query "
names = [s.get('uses', '').split('@')[0] or ('guard' if 'test_autofix_guard.sh' in body(s) else 'run') for s in steps('push-pr')]
sys.exit(0 if 'guard' in names and 'peter-evans/create-pull-request' in names
         and names.index('guard') < names.index('peter-evans/create-pull-request') else 1)
"

check "the pull request is a draft, from the fix branch, with tests as its only path" \
  query "
pr = [s for s in steps('push-pr') if s.get('uses', '').startswith('peter-evans/create-pull-request@')]
w = pr[0].get('with', {}) if len(pr) == 1 else {}
sys.exit(0 if w.get('draft') is True and w.get('add-paths') == 'tests'
         and w.get('branch') == '\${{ needs.preflight.outputs.fix_branch }}' else 1)
"

check "approve-runs is opt-in, off by default" \
  query "
cond = ' '.join(str(jobs['approve-runs'].get('if', '')).split())
default = doc['on']['workflow_call']['inputs']['approve-held-runs']['default']
sys.exit(0 if 'inputs.approve-held-runs' in cond and default is False else 1)
"

check "approve-runs approves only runs on the commit push-pr made" \
  query "
b = ''.join(body(s) for s in steps('approve-runs'))
env = {k: v for s in steps('approve-runs') for k, v in (s.get('env') or {}).items()}
sys.exit(0 if 'head_sha=\$HEAD_SHA' in b and env.get('HEAD_SHA') == '\${{ needs.push-pr.outputs.head_sha }}' else 1)
"

check "no step approves, reviews or merges a pull request" \
  bash -c '! grep -nE "pulls/[^ ]*/(reviews|merge)|gh pr (merge|review)|enable-pull-request-automerge|APPROVER_TOKEN" "'"$WORKFLOW"'"'

# A branch name or a job name is chosen by whoever pushed. It may only reach a script through env.
check "no run: step interpolates the triggering event or a preflight output" \
  query "
import re
for job in jobs.values():
    for step in job.get('steps', []):
        if re.search(r'\\$\{\{[^}]*(github\.event|needs\.)', str(step.get('run', ''))):
            sys.exit(1)
"

check "every action is pinned to a full SHA with its version in a trailing comment" \
  bash -c '
    grep -nE "^[[:space:]]*-?[[:space:]]*uses:" "'"$WORKFLOW"'" \
      | grep -vE "uses:[[:space:]]*[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # " && exit 1
    exit 0
  '

echo
if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES invariant(s) failed"
  exit 1
fi
echo "all invariants hold"
