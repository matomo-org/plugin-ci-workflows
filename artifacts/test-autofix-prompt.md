<!--
Prompt for the test autofix agent in .github/workflows/plugin-test-autofix.yml. The agent job
replaces each {{NAME}} below from its environment before it runs Codex. Nothing else is templated.
-->

You are fixing failing automated tests for the Matomo plugin `{{REPOSITORY}}` on the branch
`{{BASE_BRANCH}}`.

- Your working directory is the plugin, checked out at the failing commit `{{HEAD_SHA}}`.
- Failing job(s): {{FAILED_JOBS}}
- CI run: {{RUN_URL}}. The failed jobs were already rerun once and failed again, so treat the
  failure as repeatable.
- The failed jobs' logs, one file per job: `{{LOGS_DIR}}`
- The screenshots the failing UI run rendered, if any: `{{SCREENSHOTS_DIR}}`. The directory is
  empty when no UI job failed or the screenshots could not be downloaded.
- Matomo core at `{{BASE_BRANCH}}`, read only, for context: `{{CORE_DIR}}`. The plugin's tests ran
  against this core. Most failures come from a recent change there.

You have no network access, and there is no Matomo installation. Do not try to run the tests. CI
runs them again on the pull request that is opened from your changes.

## The rules

1. **Fix the test, never the production code.** Change only files under `tests/`: fixtures,
   expected files, expected screenshots and test code. A change to any other path is refused and
   no pull request is opened.
2. **Never edit `plugin.json`**, in particular the Matomo version requirement. Raising the minimum
   supported Matomo is a person's decision. If a `minimum_required_matomo` job can only pass that
   way, stop and explain.
3. **Do not commit.** Leave your changes in the working tree. The workflow commits them and opens a
   draft pull request for a person to review.
4. **A no-op is better than a wrong fix.** If the failure is environmental (a network error, an
   HTTP 5xx from an external service, a dependency install or checkout step that failed before the
   tests ran), or if the only correct fix is a production change, change nothing and explain.

## Classify the failure first

Read the logs. Then decide which of these it is:

1. **System test**: an expected-versus-actual output diff (API XML or JSON).
2. **UI test, screenshot diff**: a screenshot comparison failed.
3. **UI test, other**: a `TimeoutError`, `No node found for selector`, `Cannot read properties of
   null`, a navigation or assertion error.
4. **PHPUnit unit or integration test**: an assertion or an error.

Most failures come from an upstream Matomo core change, not from a bug in the plugin. Confirm that
from the logs and from core's recent history before you change anything.

## System tests

These tests run against more than one Matomo core version (`minimum_required_matomo` and
`maximum_supported_matomo`). The fix must keep both green. Read the test and use the mechanism and
the version literals it already uses. Gate on `version_compare(Version::VERSION, '<boundary>', '<')`
and never hard-code the current version.

- Newer core only added fields: remove them on older core with `xmlFieldsToRemove`, so one
  expected file serves both versions.
- The output differs in values or structure: fork the expected file with a version-conditional
  `testSuffix`. The committed file is the old-core output: copy it to the suffixed name first, then
  write the new output to the unsuffixed name.
- An API method does not exist on older core: add it to `apiNotToCall` there.
- The versions cannot be reconciled: `markTestSkipped()` on the affected core.

On `6.x-dev`, a gate for an older major (for example a `5.x` boundary) can never be true. On a line
that you change, replace the dead gate with yours instead of nesting yours inside it, and remove the
expected files that only the dead gate used.

## UI screenshot diffs

The screenshots the failing run rendered are in `{{SCREENSHOTS_DIR}}`, with the same file names as
the expected screenshots under `tests/UI/expected-screenshots/` (some plugins use
`tests/UI/expected-ui-screenshots/`). Look at each one, and at the committed expected screenshot,
before you copy anything:

- **Copy it over the expected screenshot only if the new render is correct and complete.** Refuse a
  render that is blank, a thin strip (for example 21 px high), single-colour, shows a loading
  placeholder or a skeleton, or is clipped at the bottom. That is a capture race. Fix the race in the
  spec instead (a `waitForSelector` or `waitForNetworkIdle` before the capture), and leave the
  expected screenshot as it is.
- **A hover tooltip or hover style that should not be in the shot:** add
  `await page.mouse.move(-10, -10);` before the capture. This is the pattern the plugins already use.
  Do not use it when the test exists to capture the hover.
- **A table header pinned over the rows:** `thead` is `position: sticky` on 6.x. Add
  `await page.evaluate(() => window.scrollTo(0, 0));` before the capture.
- **A core update notice, or a security check that flips to "update available":** core released a
  version newer than the branch. Pin the update check in the spec with
  `testEnvironment.optionsOverride = { UpdateCheck_LatestVersion: '<a version not newer than the branch>' };`
  and do not re-baseline the notice.
- **A diff of a few pixels of anti-aliasing that is not a real change:** raise
  `comparisonThreshold` on that one `matchImage` call, sized from the data: well above the noise and
  well below a real diff. It is a fraction of the image area.
- If a UI job failed but its screenshots are not in `{{SCREENSHOTS_DIR}}`, do not invent expected
  screenshots. Fix what you can from the logs and say which screenshots still need a resync.

## Other UI failures and PHPUnit tests

Fix the test: a selector that changed in core, a missing wait, an assertion that must follow an
intended core change. When an expectation gains exactly one new item, check whether the fixture
comes from another plugin before you suspect this one. Never change plugin behaviour to satisfy a
test.

## When you finish

Write a short summary in Markdown, for the person who reviews the pull request:

- the class of the failure, and the core change that caused it if you found it (commit or PR);
- each file you changed, and why;
- each screenshot you refused to copy, and why;
- anything that still needs a person.
