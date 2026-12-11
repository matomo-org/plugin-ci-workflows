#!/bin/bash
# Applies the test autofix agent's patch to the index of a plugin checkout, and refuses it unless
# every change is a regular file under tests/.
# Usage: test_autofix_guard.sh <plugin-checkout> <patch-file>
#
# The patch comes from a job that ran an AI agent over CI logs, so it is untrusted input to the job
# that holds the write token. git apply already refuses a path that leaves the work tree or enters
# .git/. This adds the rules that make the pull request a test fix and nothing else:
#
#   - every changed path starts with tests/ (so plugin.json, source, lang/, .github/ and config
#     are all refused, wherever they sit);
#   - no symlink or submodule, which could point a later step outside the work tree;
#   - at least one change, and no more than MAX_FILES of them.
#
# The patch is applied with --index, so the changes are staged when this succeeds. On a refusal the
# index and work tree are reset, so nothing the patch held is left for a later step to commit.
set -euo pipefail

CHECKOUT="${1:-}"
PATCH="${2:-}"
MAX_FILES="${MAX_FILES:-500}"
MAX_BYTES="${MAX_BYTES:-52428800}" # 50 MiB

if [ -z "$CHECKOUT" ] || [ -z "$PATCH" ]; then
  echo "Usage: $0 <plugin-checkout> <patch-file>" >&2
  exit 2
fi

refuse() {
  echo "::error::The agent's patch was refused: $1"
  git -C "$CHECKOUT" reset -q --hard
  git -C "$CHECKOUT" clean -qfd
  exit 1
}

if [ ! -s "$PATCH" ]; then
  echo "::error::The agent's patch was refused: it is empty."
  exit 1
fi
if [ "$(stat -c %s "$PATCH")" -gt "$MAX_BYTES" ]; then
  echo "::error::The agent's patch was refused: it is larger than $MAX_BYTES bytes."
  exit 1
fi
if [ -n "$(git -C "$CHECKOUT" status --porcelain)" ]; then
  echo "::error::The checkout is not clean, so the patch was not applied."
  exit 1
fi

if ! out=$(git -C "$CHECKOUT" apply --index --whitespace=nowarn "$(realpath "$PATCH")" 2>&1); then
  refuse "git apply failed: $out"
fi

# --no-renames, so a rename out of tests/ shows as a deletion inside it and an addition outside it,
# and the addition is refused.
count=0
while IFS= read -r -d '' path; do
  count=$((count + 1))
  case "$path" in
    tests/*) ;;
    *) refuse "it changes $path, which is not under tests/." ;;
  esac
done < <(git -C "$CHECKOUT" diff --cached --no-renames --name-only -z)

if [ "$count" -eq 0 ]; then
  refuse "it changes nothing."
fi
if [ "$count" -gt "$MAX_FILES" ]; then
  refuse "it changes $count files, more than $MAX_FILES."
fi

# --raw prints ":<old mode> <new mode> <old sha> <new sha> <status>\t<path>". A new mode of 120000
# is a symlink and 160000 a submodule.
while IFS= read -r line; do
  new_mode=$(cut -d' ' -f2 <<< "$line")
  case "$new_mode" in
    120000) refuse "it adds a symlink (${line#*$'\t'})." ;;
    160000) refuse "it adds a submodule (${line#*$'\t'})." ;;
  esac
done < <(git -C "$CHECKOUT" diff --cached --no-renames --raw)

echo "The agent's patch changes $count file(s), all under tests/."
