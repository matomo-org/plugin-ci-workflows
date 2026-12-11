#!/bin/bash

# The guard is the only thing between the agent's patch and the job holding the write token, so each
# refusal is tested with a real patch, and so is the one shape it must accept.

set -uo pipefail

GUARD="$(cd "$(dirname "$0")/.." && pwd)/scripts/bash/test_autofix_guard.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

# A plugin-shaped repository, and a patch made from whatever change the caller makes in a copy.
git init -q "$WORK/origin"
(
  cd "$WORK/origin" || exit 1
  git config user.email t@example.com
  git config user.name t
  mkdir -p tests/UI/expected-screenshots tests/System
  echo '{"name":"Example"}' > plugin.json
  echo '<?php' > Controller.php
  printf 'old\n' > tests/System/expected.xml
  printf 'dead\n' > tests/System/expected_old.xml
  printf '\x89PNG old' > tests/UI/expected-screenshots/shot.png
  git add -A
  git commit -qm init
)

make_patch() { # make_patch <name> <shell commands run in a fresh copy>
  rm -rf "$WORK/edit"
  git clone -q "$WORK/origin" "$WORK/edit"
  (cd "$WORK/edit" && eval "$2" && git add -A && git diff --cached --binary) > "$WORK/$1.patch"
}

# expect <accept|refuse> <description> <patch name> [message the refusal must contain]
expect() {
  local want="$1" description="$2" name="$3" message="${4:-}" out status
  rm -rf "$WORK/target"
  git clone -q "$WORK/origin" "$WORK/target"
  out=$(bash "$GUARD" "$WORK/target" "$WORK/$name.patch" 2>&1)
  status=$?
  local ok=false
  if [ "$want" = accept ] && [ "$status" -eq 0 ]; then
    ok=true
  elif [ "$want" = refuse ] && [ "$status" -ne 0 ] && [[ "$out" == *"$message"* ]] \
    && [ -z "$(git -C "$WORK/target" status --porcelain)" ]; then
    # A refusal must also leave nothing behind for a later step to commit.
    ok=true
  fi
  if $ok; then
    echo "ok - $description"
  else
    echo "not ok - $description (exit $status): $out"
    FAILURES=$((FAILURES + 1))
  fi
}

make_patch good 'printf "new\n" > tests/System/expected.xml; printf "\x89PNG new\x00\x01" > tests/UI/expected-screenshots/shot.png; echo x > tests/UI/expected-screenshots/added.png; git rm -q tests/System/expected_old.xml'
expect accept "a patch that only changes tests/, binary files included, is accepted" good

make_patch manifest 'echo "{\"name\":\"Example\",\"require\":{}}" > plugin.json'
expect refuse "a change to plugin.json is refused" manifest "plugin.json"

make_patch source 'echo "// x" >> Controller.php; echo y > tests/System/expected.xml'
expect refuse "a change outside tests/ is refused even beside a test change" source "Controller.php"

make_patch workflow 'mkdir -p .github/workflows; echo "on: push" > .github/workflows/x.yml'
expect refuse "a new workflow file is refused" workflow ".github/workflows/x.yml"

make_patch nested 'mkdir -p sub/tests; echo z > sub/tests/x.xml'
expect refuse "a tests/ directory that is not at the root does not count" nested "sub/tests/x.xml"

make_patch rename 'git mv tests/System/expected.xml lang.xml'
expect refuse "a rename out of tests/ is refused" rename "lang.xml"

make_patch symlink 'ln -s ../../plugin.json tests/System/link.xml'
expect refuse "a symlink under tests/ is refused" symlink "symlink"

: > "$WORK/empty.patch"
expect refuse "an empty patch is refused" empty "empty"

printf 'this is not a patch\n' > "$WORK/junk.patch"
expect refuse "a file that is not a patch is refused" junk "git apply failed"

echo
if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES case(s) failed"
  exit 1
fi
echo "all cases pass"
