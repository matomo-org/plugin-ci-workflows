#!/bin/bash
# Tests for the steps in .github/workflows/plugin-marketplace-lint.yml.
# Usage: bash tests/marketplace_lint_test.sh
#
# The failure this guards against is a lint that passes without checking anything: with the
# runner's php.ini, or without log_errors, php -l reports no deprecation at all, and the check
# would read as coverage while every release it approved could still be refused.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="$ROOT/.github/workflows/plugin-marketplace-lint.yml"
if ! command -v php >/dev/null 2>&1; then
  echo "FAIL - php is not available, so the lint step cannot be exercised"
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

tests=0
failures=()

pass() { echo "ok - $1"; }
fail() {
  local description="$1"; shift
  echo "FAIL - $description"
  [ $# -gt 0 ] && echo "$*"
  failures+=("$description")
}

python3 - "$WORKFLOW" "$WORK/lint.sh" "$WORK/resolve.sh" <<'PY' || { echo "could not extract the steps"; exit 1; }
import sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
steps = doc['jobs']['marketplace-lint']['steps']


def only(predicate, what):
    found = [s for s in steps if predicate(s)]
    assert len(found) == 1, f"expected one {what} step, found {len(found)}"
    return found[0]


open(sys.argv[2], 'w').write(only(lambda s: s.get('name') == 'Lint', 'Lint')['run'])
open(sys.argv[3], 'w').write(only(lambda s: s.get('id') == 'resolve', 'resolve')['run'])
PY

# --- the resolve step -----------------------------------------------------------------------

# $2 is what the stubbed alias resolver echoes back, or "absent" for a scripts-ref without it.
resolve_step() {
  local description="$1" alias_output="$2" expected="$3" want_output="$4"
  local dir="$WORK/resolve-$tests"
  tests=$((tests + 1))
  mkdir -p "$dir/scripts/scripts/bash"
  if [ "$alias_output" != absent ]; then
    printf '#!/bin/bash\nprintf %%s "%s"\n' "$alias_output" > "$dir/scripts/scripts/bash/resolve_php_version.sh"
    chmod +x "$dir/scripts/scripts/bash/resolve_php_version.sh"
  fi

  local output status
  output="$(cd "$dir" && GITHUB_OUTPUT="$dir/out" PHP_VERSION_INPUT=matomo6_max_php SCRIPTS_REF=somesha \
    SCRIPTS_CHECKOUT=scripts bash --noprofile --norc -eo pipefail "$WORK/resolve.sh" 2>&1)"
  status=$?
  if [ "$status" != "$expected" ]; then
    fail "$description (expected exit $expected, got $status)" "$output"
    return
  fi
  if [[ "$output" != *"$want_output"* ]]; then
    fail "$description (output did not contain '$want_output')" "$output"
    return
  fi
  if [ "$expected" = 0 ] && [ -e "$dir/scripts" ]; then
    fail "$description (the helper checkout was left in the workspace)"
    return
  fi
  pass "$description"
}

resolve_step "a known alias resolves to a version" '8.6' 0 'Linting against PHP 8.6'
resolve_step "an alias the shared table cannot resolve fails" 'matomo9_max_php' 1 '::error::'
resolve_step "a scripts-ref without the alias resolver fails loudly" absent 1 '::error::scripts-ref'

# --- the lint step ----------------------------------------------------------------------------

# Builds a committed plugin repository under $WORK/<name>. Arguments after the name are
# path=content pairs; content is passed through printf, so \n works.
plugin() {
  local dir="$WORK/$1"; shift
  mkdir -p "$dir"
  git -C "$dir" init -q
  local pair path
  for pair in "$@"; do
    path="${pair%%=*}"
    mkdir -p "$dir/$(dirname "$path")"
    # shellcheck disable=SC2059
    printf "${pair#*=}" > "$dir/$path"
  done
  git -C "$dir" add -A
  git -C "$dir" -c user.name=t -c user.email=t@example.invalid commit -q -m fixture
}

# shellcheck disable=SC2016 # the $ variables are PHP's, and must not be expanded by the shell
CLEAN='<?php\nclass Fine { public function f(?int $a = null) { return $a; } }\n'
# Reported by php -l since PHP 8.0, so the test means the same thing on any runner. The
# implicitly nullable case the Marketplace actually rejected needs 8.4 and is covered below when
# the local PHP is new enough.
# shellcheck disable=SC2016 # as above
DEPRECATED='<?php\nfunction late($a = 1, $b) { return $b; }\n'

PHP_ON_PATH="$(command -v php)"

# Runs the extracted lint step in $2 and asserts the exit status and a substring.
lints() {
  local description="$1" dir="$2" expected="$3" want_output="$4"
  local output status
  tests=$((tests + 1))
  output="$(cd "$dir" && PATH="${LINT_PATH_PREFIX:-}$PATH" PHP_VERSION='test' \
    bash --noprofile --norc -eo pipefail "$WORK/lint.sh" 2>&1)"
  status=$?
  if [ "$status" != "$expected" ]; then
    fail "$description (expected exit $expected, got $status)" "$output"
    return
  fi
  if [ -n "$want_output" ] && [[ "$output" != *"$want_output"* ]]; then
    fail "$description (output did not contain '$want_output')" "$output"
    return
  fi
  pass "$description"
}

plugin clean "Fine.php=$CLEAN"
plugin deprecated "Fine.php=$CLEAN" "Late.php=$DEPRECATED"
plugin broken "Fine.php=$CLEAN" "Broken.php=<?php\nclass Broken { public function f(  { }\n"
plugin vendored "Fine.php=$CLEAN" "vendor/lib/Late.php=$DEPRECATED" "libs/x/vendor/Late.php=$DEPRECATED"
plugin ignored "Fine.php=$CLEAN" "tests/Late.php=$DEPRECATED" ".gitattributes=/tests export-ignore\n"
plugin nophp "README.md=nothing here\n"
plugin php5 "Fine.php=$CLEAN" "Old.php5=$DEPRECATED"
plugin percent "Pct.php=<?php\nfunction f(%%%%) { }\n"
plugin untracked "Fine.php=$CLEAN"
printf '%b' "$DEPRECATED" > "$WORK/untracked/Late.php"

lints "clean PHP passes and reports what it linted" "$WORK/clean" 0 'Linted 1 file(s)'
lints "a deprecation fails although php -l exits 0" "$WORK/deprecated" 1 '::error file=Late.php::'
lints "the annotation carries PHP's message" "$WORK/deprecated" 1 'Deprecated'
lints "a parse error fails" "$WORK/broken" 1 '::error file=Broken.php::'
# The Marketplace skips any path with a vendor directory in it, at the root or nested.
lints "vendor directories are skipped" "$WORK/vendored" 0 'Linted 1 file(s)'
lints "export-ignored paths are not in the release, so not linted" "$WORK/ignored" 0 'Linted 1 file(s)'
lints "untracked files are not in the release, so not linted" "$WORK/untracked" 0 'Linted 1 file(s)'
lints "older PHP extensions are linted too" "$WORK/php5" 1 '::error file=Old.php5::'
lints "a release with no PHP fails rather than passing quietly" "$WORK/nophp" 1 '::error::'
lints "a percent in the message is escaped" "$WORK/percent" 1 '%25'

tests=$((tests + 1))
output="$(cd "$WORK/deprecated" && PHP_VERSION='test' bash --noprofile --norc -eo pipefail "$WORK/lint.sh" 2>&1)"
if [[ "$output" == *"$WORK"* ]] || [[ "$output" == */tmp/* ]]; then
  fail "no temporary path leaks into the output" "$output"
else
  pass "no temporary path leaks into the output"
fi

tests=$((tests + 1))
count="$(printf '%s\n' "$output" | grep -c '^::error')"
if [ "$count" = 1 ]; then
  pass "one failing file is one annotation line"
else
  fail "one failing file is one annotation line (got $count)" "$output"
fi

if php -r 'exit(PHP_VERSION_ID >= 80400 ? 0 : 1);'; then
  plugin nullable "Fine.php=$CLEAN" "Ctrl.php=<?php\nclass Ctrl { public function __construct(Ctrl \$c = null) {} }\n"
  lints "an implicitly nullable parameter fails" "$WORK/nullable" 1 '::error file=Ctrl.php::'
elif [ -n "${REQUIRE_PHP84_CASE:-}" ]; then
  tests=$((tests + 1))
  fail "an implicitly nullable parameter fails (REQUIRE_PHP84_CASE is set, but this is PHP $(php -r 'echo PHP_VERSION;'))"
else
  echo "skip - implicitly nullable parameter (needs PHP 8.4, this is $(php -r 'echo PHP_VERSION;'))"
fi

# The self-checks: a PHP that reports nothing must not certify the plugin, and a PHP that is noisy
# for every file must say so once rather than annotate the whole plugin.
mkdir -p "$WORK/mute" "$WORK/noisy"
printf '#!/bin/bash\n"%s" "$@" 2>/dev/null\n' "$PHP_ON_PATH" > "$WORK/mute/php"
printf '#!/bin/bash\necho "PHP Warning:  Module already loaded" >&2\n"%s" "$@"\n' "$PHP_ON_PATH" > "$WORK/noisy/php"
chmod +x "$WORK/mute/php" "$WORK/noisy/php"
LINT_PATH_PREFIX="$WORK/mute:" lints "a PHP that reports no deprecation fails the probe" \
  "$WORK/deprecated" 1 'did not report a known deprecation'
LINT_PATH_PREFIX="$WORK/mute:" lints "a PHP that reports no deprecation fails even a clean plugin" \
  "$WORK/clean" 1 'did not report a known deprecation'
LINT_PATH_PREFIX="$WORK/noisy:" lints "a PHP noisy for an empty file fails once, up front" \
  "$WORK/clean" 1 'even for an empty file'

# --- the workflow's own guarantees ----------------------------------------------------------

yaml_output="$(python3 - "$WORKFLOW" <<'YAMLPY'
import sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
failed = False


def check(description, ok):
    global failed
    print(("ok - " if ok else "FAIL - ") + description)
    failed = failed or not ok


steps = doc['jobs']['marketplace-lint']['steps']
inputs = doc[True]['workflow_call']['inputs']

check("the workflow only reads the repository", doc.get('permissions') == {'contents': 'read'})

# The Marketplace checks a release on a recent PHP. A floor alias here would lint on the version
# where the deprecations that block a release do not exist yet.
check("the default version is the newest supported PHP",
      str(inputs['php-version'].get('default', '')).endswith('_max_php'))

unshelled = [s.get('name') or s.get('id') for s in steps if 'run' in s and s.get('shell') != 'bash']
check(f"every run step declares shell: bash (missing: {unshelled})", not unshelled)

setup = next(s for s in steps if str(s.get('uses', '')).startswith('shivammathur/setup-php'))
check("setup-php takes the resolved version",
      setup.get('with', {}).get('php-version') == "${{ steps.resolve.outputs.version }}")

checkouts = [s for s in steps if str(s.get('uses', '')).startswith('actions/checkout')]
check("no checkout persists credentials",
      all((s.get('with') or {}).get('persist-credentials') is False for s in checkouts))

sys.exit(1 if failed else 0)
YAMLPY
)"
yaml_status=$?
echo "$yaml_output"
tests=$((tests + $(printf '%s\n' "$yaml_output" | grep -c '^\(ok\|FAIL\) - ')))
if [ "$yaml_status" != 0 ]; then
  while IFS= read -r line; do failures+=("$line"); done \
    < <(printf '%s\n' "$yaml_output" | grep '^FAIL - ')
  # A traceback exits non-zero and prints no FAIL line, which would otherwise read as success.
  if ! printf '%s\n' "$yaml_output" | grep -q '^FAIL - '; then
    tests=$((tests + 1))
    echo "FAIL - the workflow invariants block ran to completion (exited $yaml_status)"
    failures+=("the workflow invariants block ran to completion")
  fi
fi

echo
if [ "${#failures[@]}" -gt 0 ]; then
  echo "${#failures[@]} of $tests tests failed"
  exit 1
fi
echo "All $tests tests passed"
