#!/bin/bash
# Tests the development release's preparation, dating, tagging and release date check with a bare
# origin and a fake gh CLI.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASH_SCRIPTS="$ROOT/scripts/bash"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export PLUGIN_RELEASE_TODAY=2026-10-12
export RELEASE_CI_WAIT_MINUTES=0
export GITHUB_REPOSITORY=matomo-org/plugin-TestPlugin
# On a runner prepare would write its outputs there, where the assertions below cannot see them.
unset GITHUB_OUTPUT
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
BOT=(GIT_AUTHOR_NAME="github-actions[bot]" GIT_AUTHOR_EMAIL="github-actions[bot]@users.noreply.github.com"
    GIT_COMMITTER_NAME="github-actions[bot]" GIT_COMMITTER_EMAIL="github-actions[bot]@users.noreply.github.com")

FAKE_BIN="$WORK/bin"
mkdir "$FAKE_BIN"
cat > "$FAKE_BIN/gh" <<'SH'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
if [[ "$1 $2" == "pr list" && " $* " != *" --base "* ]]; then
    # Listing a head's open pull requests runs the real --jq filter, the last argument, over them.
    prs='[]'
    for base in ${FAKE_GH_HEAD_BASES:-}; do
        prs=$(jq -c --arg b "$base" '. + [{baseRefName: $b, isCrossRepository: false}]' <<< "$prs")
    done
    for base in ${FAKE_GH_FORK_BASES:-}; do
        prs=$(jq -c --arg b "$base" '. + [{baseRefName: $b, isCrossRepository: true}]' <<< "$prs")
    done
    jq -r "${*: -1}" <<< "$prs"
elif [[ "$1 $2" == "pr list" && -n "${FAKE_GH_OPEN_PR:-}" ]]; then
    echo "$FAKE_GH_OPEN_PR"
elif [[ "$*" == *'/actions/runs?'* ]]; then
    # FAKE_GH_RUNS is workflow:id:status:conclusion:name entries, FAKE_GH_RUNS_ERROR a failed read.
    if [[ -n "${FAKE_GH_RUNS_ERROR:-}" ]]; then
        echo "$FAKE_GH_RUNS_ERROR" >&2
        exit 1
    fi
    # FAKE_GH_RUNS_LATER replaces FAKE_GH_RUNS from the second listing on.
    runs="${FAKE_GH_RUNS:-}"
    if [[ -f "$FAKE_GH_LOG.listed" ]]; then runs="${FAKE_GH_RUNS_LATER:-$runs}"; fi
    : > "$FAKE_GH_LOG.listed"
    jq -nc '{workflow_runs: ($ARGS.positional | map(split(":")) | map({workflow_id: (.[0] | tonumber),
        id: (.[1] | tonumber), status: .[2], conclusion: (if .[3] == "" then null else .[3] end), name: .[4]}))}' \
        --args $runs | jq -r "${*: -1}"
elif [[ "$*" == *'/releases/tags/'* ]]; then
    # FAKE_GH_RELEASES is tag:prerelease pairs; a tag not listed has no release, which the API reports as a 404.
    args="$*"
    tag="${args##*/releases/tags/}"
    release=$(jq -nc --arg t "${tag%% *}" '($ARGS.positional | map(split(":")) | map(select(.[0] == $t))[0] // empty)
        | {tag_name: .[0], prerelease: (.[1] == "true")}' --args ${FAKE_GH_RELEASES:-})
    [[ -n "$release" ]] || exit 1
    jq -r "${*: -1}" <<< "$release"
fi
exit 0
SH
# Records the CI wait instead of sleeping through it.
cat > "$FAKE_BIN/sleep" <<'SH'
#!/bin/bash
printf 'sleep %s\n' "$*" >> "$FAKE_GH_LOG"
SH
chmod +x "$FAKE_BIN/gh" "$FAKE_BIN/sleep"
export PATH="$FAKE_BIN:$PATH"

fail() {
    echo "FAIL - $*" >&2
    exit 1
}

# Builds <name>/origin.git with 6.x-dev, and a clone of it at <name>/clone. The plugin calls the
# weekly release unless a third argument says otherwise.
new_repo() {
    local name="$1" changelog_line="$2" calls_release="${3:-yes}"
    local seed="$WORK/$name/seed"
    mkdir -p "$seed/.github/workflows"
    git init -q "$seed"
    printf '{"name":"TestPlugin","version":"6.0.3"}\n' > "$seed/plugin.json"
    printf '## Changelog\n\n%s\n* 6.0.2 - 2026-10-05 - Two\n' "$changelog_line" > "$seed/CHANGELOG.md"
    if [[ "$calls_release" == yes ]]; then
        printf 'jobs:\n  release:\n    uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n' \
            > "$seed/.github/workflows/release.yml"
    elif [[ "$calls_release" == other-branch ]]; then
        printf 'jobs:\n  release:\n    uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n    with:\n      release-branch: 5.x-dev\n' \
            > "$seed/.github/workflows/release.yml"
    elif [[ "$calls_release" == no-translations ]]; then
        printf 'jobs:\n  release:\n    uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n    with:\n      release-translations: false\n' \
            > "$seed/.github/workflows/release.yml"
    elif [[ "$calls_release" == commented ]]; then
        printf 'jobs:\n  release:\n    # uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n    runs-on: ubuntu-24.04\n' \
            > "$seed/.github/workflows/release.yml"
    else
        printf 'jobs: {}\n' > "$seed/.github/workflows/ci.yml"
    fi
    git -C "$seed" add .
    git -C "$seed" commit -q -m initial
    git -C "$seed" branch -M 6.x-dev
    git clone -q --bare "$seed" "$WORK/$name/origin.git"
    git clone -q --branch 6.x-dev "$WORK/$name/origin.git" "$WORK/$name/clone"
    export FAKE_GH_LOG="$WORK/$name/gh.log"
    : > "$FAKE_GH_LOG"
}

set_version() {
    printf '{"name":"TestPlugin","version":"%s"}\n' "$2" > "$WORK/$1/clone/plugin.json"
}

run() {
    local name="$1" script="$2"
    shift 2
    (cd "$WORK/$name/clone" && bash "$BASH_SCRIPTS/$script" "$@") > "$WORK/$name/out" 2>&1
}

says() {
    grep -Fq "$2" "$WORK/$1/out"
}

origin_has() {
    git -C "$WORK/$1/origin.git" rev-parse --verify -q "$2" > /dev/null
}

date_branch_line() {
    git -C "$WORK/$1/origin.git" show "automated/release-date-6.0.3:CHANGELOG.md" | sed -n 3p
}

# --- prepare_plugin_dev_release.sh ---

new_repo prepare '* 6.0.3 Unreleased - Three'
run prepare prepare_plugin_dev_release.sh refs/heads/6.x-dev || { cat "$WORK/prepare/out" >&2; fail "an unreleased version is prepared"; }
says prepare 'release_needed=true' || fail "an unreleased version is released"
if ! { says prepare 'version=6.0.3' && says prepare 'plugin_name=TestPlugin' && says prepare 'today=2026-10-12'; }; then
    fail "preparation reports the version, the name and the day"
fi
# The workflow reads the outputs from the runner's file, not stdout.
GITHUB_OUTPUT="$WORK/prepare/gh_output" run prepare prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "an unreleased version is prepared on a runner"
if ! grep -qx 'release_needed=true' "$WORK/prepare/gh_output" || ! grep -qx 'version=6.0.3' "$WORK/prepare/gh_output" \
    || says prepare 'release_needed='; then
    fail "on a runner the outputs go to its output file"
fi

new_repo prepare-tagged '* 6.0.3 - 2026-10-05 - Three'
git -C "$WORK/prepare-tagged/origin.git" tag 6.0.3 6.x-dev
run prepare-tagged prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a released version is skipped, not failed"
says prepare-tagged 'release_needed=false' || fail "a released version is not released again"
says prepare-tagged 'publish_needed=false' || fail "a version tagged another way is not published"

# A run that tagged the dated commit and then failed is resumed from that tag by the next run.
new_repo prepare-resume '* 6.0.3 - Three'
run prepare-resume push_plugin_release_date.sh 6.x-dev 2026-10-05 || fail "dating for the resume succeeds"
git -C "$WORK/prepare-resume/clone" tag 6.0.3
git -C "$WORK/prepare-resume/clone" push -q origin refs/tags/6.0.3
git -C "$WORK/prepare-resume/clone" checkout -q -B 6.x-dev origin/6.x-dev
run prepare-resume prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "an unpublished tag is resumed, not failed"
if ! { says prepare-resume 'release_needed=false' && says prepare-resume 'publish_needed=true' \
    && says prepare-resume 'finish=6.0.3:2026-10-05'; }; then
    fail "an unpublished tag is published with the tag's date, without tagging again"
fi
export FAKE_GH_RELEASES=6.0.3:true
run prepare-resume prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a prerelease is resumed, not failed"
says prepare-resume 'finish=6.0.3:2026-10-05' || fail "a release left as a prerelease is resumed"
export FAKE_GH_RELEASES=6.0.3:false
run prepare-resume prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a published release is resumed, not failed"
says prepare-resume 'publish_needed=true' || fail "a published release whose date is not merged is resumed"
# However the date reached the branch, squashed included, the release is then finished.
git -C "$WORK/prepare-resume/clone" checkout -q 6.0.3 -- CHANGELOG.md
run prepare-resume prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a finished release is skipped, not failed"
unset FAKE_GH_RELEASES
says prepare-resume 'publish_needed=false' || fail "a published release with its date merged is not resumed"

# A version tagged by a run that then failed is still finished once plugin.json has moved on.
# Builds <name> with 6.0.3 dated 2026-10-05 and tagged, by the workflow unless a second argument
# says otherwise, and plugin.json moved on to an undated 6.0.4.
new_earlier() {
    local name="$1" by="${2:-workflow}" clone="$WORK/$1/clone"
    new_repo "$name" '* 6.0.3 - Three'
    if [[ "$by" == workflow ]]; then
        run "$name" push_plugin_release_date.sh 6.x-dev 2026-10-05 || fail "dating the earlier version succeeds"
    else
        # Every other value commits as the bot, forging the workflow's date commit in that way.
        local as=()
        [[ "$by" == human ]] || as=("${BOT[@]}")
        git -C "$clone" switch -q -c automated/release-date-6.0.3
        if [[ "$by" == unreviewed-parent ]]; then
            printf 'unreviewed\n' > "$clone/extra.php"
            git -C "$clone" add extra.php
            git -C "$clone" commit -q -m 'an unreviewed commit'
        fi
        sed -i 's/6.0.3 - Three/6.0.3 - 2026-10-05 - Three/' "$clone/CHANGELOG.md"
        if [[ "$by" == extra-file ]]; then
            printf 'unreviewed\n' > "$clone/extra.php"
            git -C "$clone" add extra.php
        fi
        if [[ "$by" == merge ]]; then
            git -C "$clone" switch -q -c side
            git -C "$clone" commit -q -am 'a side commit'
            git -C "$clone" switch -q automated/release-date-6.0.3
            env "${as[@]}" git -C "$clone" merge -q --no-ff -m 'Add release date for 6.0.3' side
        else
            env "${as[@]}" git -C "$clone" commit -q -am 'Add release date for 6.0.3'
        fi
        git -C "$clone" push -q origin automated/release-date-6.0.3
    fi
    git -C "$clone" tag 6.0.3
    git -C "$clone" push -q origin refs/tags/6.0.3
    git -C "$clone" checkout -q -B 6.x-dev origin/6.x-dev
    sed -i 's/^\* 6.0.3 - Three$/* 6.0.4 - Four\n&/' "$clone/CHANGELOG.md"
    set_version "$name" 6.0.4
}

new_earlier prepare-earlier
run prepare-earlier prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "an earlier unfinished version is resumed, not failed"
if ! { says prepare-earlier 'release_needed=true' && says prepare-earlier 'version=6.0.4' \
    && says prepare-earlier 'finish=6.0.3:2026-10-05 6.0.4:2026-10-12'; }; then
    fail "an earlier unfinished version is finished first, then plugin.json's is released"
fi
! says prepare-earlier 'tag carries this workflow' || fail "the workflow's own date commit is not warned about"
rm -f "$FAKE_GH_LOG.listed"
held_finishes_earlier() {
    if ! { says prepare-earlier 'finish=6.0.3:2026-10-05' && ! says prepare-earlier 'finish=6.0.3:2026-10-05 6.0.4' \
        && says prepare-earlier 'ci_held=6.0.4 is not released from'; }; then
        fail "$1 still finishes the earlier version"
    fi
}
FAKE_GH_RUNS='11:500:completed:failure:Plugins-CI' run prepare-earlier prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "a CI hold with an earlier version to finish is not failed"
held_finishes_earlier "a CI hold"
FAKE_GH_RUNS_ERROR=$'error connecting to api.github.com\ncheck your internet connection' \
    run prepare-earlier prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "unreadable CI runs with an earlier version to finish are not failed"
held_finishes_earlier "unreadable CI runs"
grep -q '^ci_held=.*(error connecting to api.github.com check your internet connection )' "$WORK/prepare-earlier/out" \
    || fail "a gh error over several lines is held on one output line"

mkdir "$WORK/prepare-earlier/bin"
cat > "$WORK/prepare-earlier/bin/git" <<SH
#!/bin/bash
[[ "\$1" == fetch ]] && exit 128
exec $(command -v git) "\$@"
SH
chmod +x "$WORK/prepare-earlier/bin/git"
if PATH="$WORK/prepare-earlier/bin:$PATH" run prepare-earlier prepare_plugin_dev_release.sh refs/heads/6.x-dev; then
    fail "a tag that cannot be fetched fails rather than passing as someone else's"
fi
says prepare-earlier 'Could not fetch the 6.0.3 tag' || fail "a failed tag fetch says so"

new_earlier prepare-earlier-done
sed -i 's/6.0.3 - Three/6.0.3 - 2026-10-05 - Three/' "$WORK/prepare-earlier-done/clone/CHANGELOG.md"
export FAKE_GH_RELEASES=6.0.3:false
run prepare-earlier-done prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "an earlier finished version is skipped, not failed"
unset FAKE_GH_RELEASES
says prepare-earlier-done 'finish=6.0.4:2026-10-12' || fail "an earlier finished version is not resumed"

new_earlier prepare-earlier-human human
run prepare-earlier-human prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "an earlier version tagged by a person is skipped, not failed"
says prepare-earlier-human 'finish=6.0.4:2026-10-12' || fail "an earlier version tagged by a person is never published by the workflow"

for forged in extra-file unreviewed-parent merge; do
    new_earlier "prepare-forged-$forged" "$forged"
    run "prepare-forged-$forged" prepare_plugin_dev_release.sh refs/heads/6.x-dev \
        || fail "a forged date commit ($forged) is skipped, not failed"
    says "prepare-forged-$forged" 'finish=6.0.4:2026-10-12' \
        || fail "a commit only dressed as the workflow's ($forged) is never published"
    says "prepare-forged-$forged" 'The 6.0.3 tag carries this workflow' || fail "a rejected forged tag ($forged) says so"
done

new_repo prepare-prerelease '* 6.0.3-rc1 - Three'
set_version prepare-prerelease 6.0.3-rc1
run prepare-prerelease prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a prerelease is skipped, not failed"
says prepare-prerelease 'release_needed=false' || fail "a prerelease is not released"

new_repo prepare-major '* 5.0.3 - Three'
set_version prepare-major 5.0.3
if run prepare-major prepare_plugin_dev_release.sh refs/heads/6.x-dev; then fail "a 5.x version on 6.x-dev fails"; fi
says prepare-major 'does not belong on 6.x-dev' || fail "a wrong major names the branch"

new_repo prepare-branch '* 6.0.3 - Three'
if run prepare-branch prepare_plugin_dev_release.sh refs/heads/6.x-prod; then fail "a branch other than N.x-dev fails"; fi
if run prepare-branch prepare_plugin_dev_release.sh refs/tags/6.x-dev; then fail "a tag named like the branch fails"; fi
says prepare-branch 'Unsupported release ref: refs/tags/6.x-dev' || fail "a tag ref says why"
if run prepare-branch prepare_plugin_dev_release.sh refs/heads/main; then fail "main fails without release-branch"; fi
says prepare-branch 'Unsupported release ref: refs/heads/main' || fail "main without release-branch says why"

# A bundle releases from main, versioned apart from Matomo. 1.0.3 was dated and tagged by a run that
# then failed, and plugin.json has moved on to 1.0.4.
new_repo prepare-release-branch '* 1.0.3 - Three'
release_clone="$WORK/prepare-release-branch/clone"
set_version prepare-release-branch 1.0.3
git -C "$release_clone" commit -q -am 'Release 1.0.3'
git -C "$release_clone" push -q origin HEAD:main
git -C "$release_clone" checkout -q -B main origin/main
run prepare-release-branch push_plugin_release_date.sh main 2026-10-05 || fail "dating 1.0.3 on main succeeds"
git -C "$release_clone" tag 1.0.3
git -C "$release_clone" push -q origin refs/tags/1.0.3
git -C "$release_clone" checkout -q -B main origin/main
sed -i 's/^\* 1.0.3 - Three$/* 1.0.4 - Four\n&/' "$release_clone/CHANGELOG.md"
set_version prepare-release-branch 1.0.4
RELEASE_BRANCH=main run prepare-release-branch prepare_plugin_dev_release.sh refs/heads/main \
    || { cat "$WORK/prepare-release-branch/out" >&2; fail "a release-branch version is prepared"; }
says prepare-release-branch 'release_needed=true' || fail "a release-branch version of any major is released"
says prepare-release-branch 'version=1.0.4' || fail "a release-branch release reports its version"
grep -Fq 'branch=main&event=push' "$FAKE_GH_LOG" || fail "the release branch's push runs are read"
says prepare-release-branch '::warning::No push CI ran on' || fail "a release branch with no push CI warns"
FAKE_GH_RUNS='11:500:completed:success:Plugins-CI' RELEASE_BRANCH=main \
    run prepare-release-branch prepare_plugin_dev_release.sh refs/heads/main || fail "a release branch with push CI is prepared"
if says prepare-release-branch 'No push CI ran'; then fail "a release branch whose CI ran does not warn"; fi
says prepare-release-branch 'finish=1.0.3:2026-10-05 1.0.4:2026-10-12' \
    || fail "an unfinished earlier version on the release branch is resumed"
# A plugin that released 5.0.3 through the workflow before moving to main and 1.x leaves that date
# branch and tag behind, and main's restarted changelog never dates 5.0.3.
new_repo prepare-release-branch-moved '* 5.0.3 - Three'
moved_clone="$WORK/prepare-release-branch-moved/clone"
set_version prepare-release-branch-moved 5.0.3
git -C "$moved_clone" commit -q -am 'Release 5.0.3'
git -C "$moved_clone" push -q origin HEAD:main
git -C "$moved_clone" checkout -q -B main origin/main
run prepare-release-branch-moved push_plugin_release_date.sh main 2026-09-28 || fail "dating 5.0.3 succeeds"
git -C "$moved_clone" tag 5.0.3
git -C "$moved_clone" push -q origin refs/tags/5.0.3
git -C "$moved_clone" checkout -q -B main origin/main
printf '## Changelog\n\n* 1.0.0 - One\n' > "$moved_clone/CHANGELOG.md"
set_version prepare-release-branch-moved 1.0.0
RELEASE_BRANCH=main run prepare-release-branch-moved prepare_plugin_dev_release.sh refs/heads/main \
    || { cat "$WORK/prepare-release-branch-moved/out" >&2; fail "a release branch after a major move is prepared"; }
says prepare-release-branch-moved 'finish=1.0.0:2026-10-12' || fail "another major's date branch is not resumed on the release branch"

if RELEASE_BRANCH=main run prepare-release-branch prepare_plugin_dev_release.sh refs/heads/6.x-dev; then
    fail "release-branch refuses any other branch, N.x-dev included"
fi
says prepare-release-branch 'release-branch only releases refs/heads/main' || fail "a ref other than release-branch says why"

new_repo prepare-missing '* 6.0.1 - 2026-09-28 - One'
if run prepare-missing prepare_plugin_dev_release.sh refs/heads/6.x-dev; then fail "a version with no changelog entry fails"; fi
says prepare-missing 'cannot be dated' || fail "a missing entry says why"

new_repo prepare-ci '* 6.0.3 Three'
head_sha=$(git -C "$WORK/prepare-ci/clone" rev-parse HEAD)
export FAKE_GH_RUNS='11:500:completed:failure:Plugins-CI 12:501:completed:success:Other'
run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a version whose CI failed is skipped, not failed"
grep -Fq "actions/runs?head_sha=$head_sha&branch=6.x-dev&event=push" "$FAKE_GH_LOG" || fail "the branch's push runs on its head are read"
says prepare-ci 'release_needed=false' || fail "a version whose CI failed is not released"
says prepare-ci 'publish_needed=false' || fail "a version whose CI failed is not published"
says prepare-ci "ci_held=6.0.3 is not released from ${head_sha:0:12}, because CI has not passed on it: Plugins-CI (failure)." \
    || fail "a failed CI run is named"
if says prepare-ci 'Other ('; then fail "a passing workflow is not named"; fi
export FAKE_GH_RUNS='11:500:completed:failure:Plugins-CI 11:502:completed:success:Plugins-CI 12:501:completed:skipped:Other'
run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a version whose CI passed on a later run is prepared"
says prepare-ci 'release_needed=true' || fail "the newest run of each workflow decides"
if ! grep -qx 'ci_held=' "$WORK/prepare-ci/out"; then fail "a release CI passed is not held"; fi
export FAKE_GH_RUNS='11:500:in_progress::Plugins-CI'
run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a version whose CI is running is skipped, not failed"
says prepare-ci 'release_needed=false' || fail "a version whose CI is still running is not released"
says prepare-ci 'ci_held=6.0.3 is not released from' || fail "a running CI run holds the release"
says prepare-ci 'Plugins-CI (in_progress)' || fail "a running CI run is named"
rm -f "$FAKE_GH_LOG.listed"
: > "$FAKE_GH_LOG"
RELEASE_CI_WAIT_MINUTES=2 RELEASE_CI_POLL_SECONDS=60 FAKE_GH_RUNS_LATER='11:500:completed:success:Plugins-CI' \
    run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "CI that passes while waiting is prepared"
says prepare-ci 'Waiting for CI on' || fail "the wait for running CI is reported"
says prepare-ci 'release_needed=true' || fail "CI that passes while waiting releases"
[[ "$(grep -c '^sleep 60$' "$FAKE_GH_LOG")" == 1 ]] || fail "the wait ends once CI has finished"
rm -f "$FAKE_GH_LOG.listed"
: > "$FAKE_GH_LOG"
RELEASE_CI_WAIT_MINUTES=2 RELEASE_CI_POLL_SECONDS=60 run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "CI still running after the wait is skipped, not failed"
says prepare-ci 'ci_held=6.0.3 is not released from' || fail "CI still running after the wait holds the release"
[[ "$(grep -c '^sleep 60$' "$FAKE_GH_LOG")" == 2 ]] || fail "the wait is capped by ci-wait-minutes"
rm -f "$FAKE_GH_LOG.listed"
: > "$FAKE_GH_LOG"
export FAKE_GH_RUNS='11:500:completed:failure:Plugins-CI 12:501:in_progress::Other'
RELEASE_CI_WAIT_MINUTES=2 run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a failure with CI still running is skipped, not failed"
if grep -q '^sleep' "$FAKE_GH_LOG"; then fail "a failed run is not waited on"; fi
says prepare-ci 'Plugins-CI (failure), Other (in_progress)' || fail "both the failed and the running CI are named"
for wait in 2.5 -1 46 18446744073709551616; do
    if RELEASE_CI_WAIT_MINUTES=$wait run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev; then
        fail "a ci-wait-minutes of $wait fails"
    fi
    says prepare-ci "::error::ci-wait-minutes must be a whole number of minutes from 0 to 45, not $wait." \
        || fail "a ci-wait-minutes of $wait is explained"
done
unset FAKE_GH_RUNS
FAKE_GH_RUNS_ERROR='HTTP 502: Bad Gateway' run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "unreadable CI runs hold the release rather than stop the run"
says prepare-ci 'ci_held=6.0.3 is not released from' || fail "unreadable CI runs hold the release rather than read as nothing to release"
says prepare-ci '::error::Could not read the CI runs on' || fail "unreadable CI runs say why"
says prepare-ci 'HTTP 502' || fail "unreadable CI runs give the error"
FAKE_GH_RUNS='11:500:completed:failure:Plugins-CI' RELEASE_SKIP_CI_CHECK=true run prepare-ci prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || fail "skip-ci-check prepares a version whose CI failed"
says prepare-ci 'release_needed=true' || fail "skip-ci-check releases whatever the CI says"
says prepare-ci '::warning::skip-ci-check is set' || fail "skip-ci-check warns"

# --- push_plugin_release_date.sh ---

new_repo open '* 6.0.3 Unreleased - Three'
run open push_plugin_release_date.sh 6.x-dev 2026-10-12 || { cat "$WORK/open/out" >&2; fail "dating succeeds"; }
[[ "$(date_branch_line open)" == '* 6.0.3 - 2026-10-12 - Three' ]] || fail "the date branch carries the release date"
[[ "$(git -C "$WORK/open/origin.git" log -1 --format=%ae automated/release-date-6.0.3)" == 'github-actions[bot]@users.noreply.github.com' ]] \
    || fail "the date commit is the workflow's"
[[ "$(git -C "$WORK/open/clone" rev-parse HEAD)" == "$(git -C "$WORK/open/origin.git" rev-parse automated/release-date-6.0.3)" ]] \
    || fail "HEAD is left on the dated commit"
if grep -Fq 'pr create' "$FAKE_GH_LOG"; then fail "the pull request waits until the version is tagged"; fi
[[ "$(git -C "$WORK/open/origin.git" show 6.x-dev:CHANGELOG.md | sed -n 3p)" == '* 6.0.3 Unreleased - Three' ]] \
    || fail "nothing is pushed to the development branch"

new_repo open-refresh '* 6.0.3 Three'
export FAKE_GH_OPEN_PR=7
run open-refresh push_plugin_release_date.sh 6.x-dev 2026-10-13 || fail "refreshing an open pull request succeeds"
unset FAKE_GH_OPEN_PR
[[ "$(date_branch_line open-refresh)" == '* 6.0.3 - 2026-10-13 - Three' ]] || fail "an explicit date is written"
says open-refresh 'dates 6.0.3 as 2026-10-13' || fail "the refreshed date is reported"
if says open-refresh '::warning'; then fail "an undated entry is dated without a warning"; fi

new_repo open-hand-dated '* 6.0.3 - 2026-10-01 - Three'
run open-hand-dated push_plugin_release_date.sh 6.x-dev 2026-10-12 || fail "an entry dated by hand is re-dated, not failed"
[[ "$(date_branch_line open-hand-dated)" == '* 6.0.3 - 2026-10-12 - Three' ]] || fail "a date set by hand is replaced"
says open-hand-dated '::warning file=CHANGELOG.md::6.x-dev dates 6.0.3 as 2026-10-01, which the release replaces with 2026-10-12.' \
    || fail "replacing a date set by hand warns"
run open-hand-dated push_plugin_release_date.sh 6.x-dev 2026-10-01 || fail "an entry dated by hand for today is kept"
if says open-hand-dated '::warning'; then fail "a date set by hand that matches the release does not warn"; fi

new_repo open-released '* 6.0.3 - 2026-10-05 - Three'
git -C "$WORK/open-released/origin.git" tag 6.0.3 6.x-dev
run open-released push_plugin_release_date.sh 6.x-dev || fail "a released version is skipped, not failed"
if origin_has open-released automated/release-date-6.0.3; then fail "a released version is never re-dated"; fi

new_repo open-human '* 6.0.3 Three'
git -C "$WORK/open-human/clone" switch -q -c automated/release-date-6.0.3
printf 'note\n' >> "$WORK/open-human/clone/CHANGELOG.md"
git -C "$WORK/open-human/clone" commit -q -am 'a human edit'
git -C "$WORK/open-human/clone" push -q origin automated/release-date-6.0.3
HUMAN_COMMIT=$(git -C "$WORK/open-human/clone" rev-parse HEAD)
git -C "$WORK/open-human/clone" switch -q 6.x-dev
run open-human push_plugin_release_date.sh 6.x-dev || fail "a branch with a human commit is skipped, not failed"
[[ "$(git -C "$WORK/open-human/origin.git" rev-parse automated/release-date-6.0.3)" == "$HUMAN_COMMIT" ]] \
    || fail "a human commit on the branch is never overwritten"
git -C "$WORK/open-human/clone" diff --quiet || fail "a skipped date leaves no unpushed date in the working tree"
says open-human 'has commits from someone other than this workflow' || fail "a human commit says why it is skipped"

new_repo open-own '* 6.0.3 Three'
git -C "$WORK/open-own/clone" switch -q -c automated/release-date-6.0.3
printf 'note\n' >> "$WORK/open-own/clone/CHANGELOG.md"
env "${BOT[@]}" git -C "$WORK/open-own/clone" commit -q -am 'an earlier date commit'
git -C "$WORK/open-own/clone" push -q origin automated/release-date-6.0.3
git -C "$WORK/open-own/clone" switch -q 6.x-dev
run open-own push_plugin_release_date.sh 6.x-dev 2026-10-13 || { cat "$WORK/open-own/out" >&2; fail "the workflow's own branch is refreshed"; }
[[ "$(date_branch_line open-own)" == '* 6.0.3 - 2026-10-13 - Three' ]] || fail "the refreshed branch carries the new date"

# Amending the workflow's commit keeps its author, so only the committer gives it away.
new_repo open-amended '* 6.0.3 Three'
git -C "$WORK/open-amended/clone" switch -q -c automated/release-date-6.0.3
printf 'note\n' >> "$WORK/open-amended/clone/CHANGELOG.md"
env "${BOT[@]:0:2}" git -C "$WORK/open-amended/clone" commit -q -am 'an amended date commit'
git -C "$WORK/open-amended/clone" push -q origin automated/release-date-6.0.3
AMENDED_COMMIT=$(git -C "$WORK/open-amended/clone" rev-parse HEAD)
git -C "$WORK/open-amended/clone" switch -q 6.x-dev
run open-amended push_plugin_release_date.sh 6.x-dev || fail "a branch with an amended commit is skipped, not failed"
[[ "$(git -C "$WORK/open-amended/origin.git" rev-parse automated/release-date-6.0.3)" == "$AMENDED_COMMIT" ]] \
    || fail "a commit someone else amended is never overwritten"

# A person pushes to the workflow's branch between its check and its push.
new_repo open-race '* 6.0.3 Three'
run open-race push_plugin_release_date.sh 6.x-dev 2026-10-12 || fail "dating for the race succeeds"
git -C "$WORK/open-race/clone" switch -q 6.x-dev
git clone -q --branch automated/release-date-6.0.3 "$WORK/open-race/origin.git" "$WORK/open-race/human"
git -C "$WORK/open-race/human" commit -q --allow-empty -m 'a human commit'
RACE_COMMIT=$(git -C "$WORK/open-race/human" rev-parse HEAD)
mkdir "$WORK/open-race/bin"
cat > "$WORK/open-race/bin/git" <<SH
#!/bin/bash
if [[ "\$1" == push ]]; then
    $(command -v git) -C "$WORK/open-race/human" push -q origin automated/release-date-6.0.3
fi
exec $(command -v git) "\$@"
SH
chmod +x "$WORK/open-race/bin/git"
if PATH="$WORK/open-race/bin:$PATH" run open-race push_plugin_release_date.sh 6.x-dev 2026-10-13; then
    fail "a push racing a person's push fails"
fi
[[ "$(git -C "$WORK/open-race/origin.git" rev-parse automated/release-date-6.0.3)" == "$RACE_COMMIT" ]] \
    || fail "a commit pushed during the run is never overwritten"

# A shallow checkout of a branch that has moved on since the date branch was cut from it.
new_repo open-shallow '* 6.0.3 Three'
run open-shallow push_plugin_release_date.sh 6.x-dev 2026-10-12 || fail "dating for the shallow checkout succeeds"
git -C "$WORK/open-shallow/clone" switch -q 6.x-dev
git -C "$WORK/open-shallow/clone" commit -q --allow-empty -m 'later work'
git -C "$WORK/open-shallow/clone" push -q origin 6.x-dev
rm -rf "$WORK/open-shallow/clone"
git clone -q --depth 1 --branch 6.x-dev "file://$WORK/open-shallow/origin.git" "$WORK/open-shallow/clone"
run open-shallow push_plugin_release_date.sh 6.x-dev 2026-10-13 \
    || { cat "$WORK/open-shallow/out" >&2; fail "the workflow's own branch is refreshed from a shallow checkout"; }
[[ "$(date_branch_line open-shallow)" == '* 6.0.3 - 2026-10-13 - Three' ]] || fail "the shallow checkout refreshes the date"

new_repo open-other-base '* 6.0.3 Three'
git -C "$WORK/open-other-base/clone" push -q origin 6.x-dev:refs/heads/automated/release-date-6.0.3
export FAKE_GH_HEAD_BASES=6.x-prod
run open-other-base push_plugin_release_date.sh 6.x-dev || fail "a branch proposed for another base is skipped, not failed"
unset FAKE_GH_HEAD_BASES
says open-other-base 'is proposed for 6.x-prod' || fail "the other base is named"

new_repo open-fork '* 6.0.3 Three'
git -C "$WORK/open-fork/clone" push -q origin 6.x-dev:refs/heads/automated/release-date-6.0.3
export FAKE_GH_FORK_BASES=6.x-prod
run open-fork push_plugin_release_date.sh 6.x-dev || { cat "$WORK/open-fork/out" >&2; fail "a fork's pull request does not stop the date being pushed"; }
unset FAKE_GH_FORK_BASES
[[ "$(date_branch_line open-fork)" == '* 6.0.3 - 2026-10-12 - Three' ]] || fail "the branch is dated despite a fork's pull request from the same name"

# --- tag_plugin_dev_release.sh ---

new_repo tag '* 6.0.3 Three'
run tag push_plugin_release_date.sh 6.x-dev
run tag tag_plugin_dev_release.sh 6.0.3 2026-10-12 || { cat "$WORK/tag/out" >&2; fail "the dated commit is tagged"; }
[[ "$(git -C "$WORK/tag/origin.git" rev-parse '6.0.3^{commit}')" == "$(git -C "$WORK/tag/origin.git" rev-parse automated/release-date-6.0.3)" ]] \
    || fail "the tag is on the release date commit"
# Only origin's tag is left, so only the check against origin can refuse it.
git -C "$WORK/tag/clone" tag -d 6.0.3 > /dev/null
if run tag tag_plugin_dev_release.sh 6.0.3 2026-10-12; then fail "an existing tag is not created again"; fi
says tag 'already exists' || fail "an existing tag says why"

new_repo tag-undated '* 6.0.3 Three'
if run tag-undated tag_plugin_dev_release.sh 6.0.3 2026-10-12; then fail "an undated HEAD is not tagged"; fi
says tag-undated 'does not date 6.0.3 as 2026-10-12' || fail "an undated HEAD says why"

# The working tree holds a date that HEAD does not, as when dating was refused after the dater ran.
new_repo tag-dirty '* 6.0.3 Three'
sed -i 's/6.0.3 Three/6.0.3 - 2026-10-12 - Three/' "$WORK/tag-dirty/clone/CHANGELOG.md"
if run tag-dirty tag_plugin_dev_release.sh 6.0.3 2026-10-12; then fail "a date only in the working tree is not tagged"; fi
if origin_has tag-dirty refs/tags/6.0.3; then fail "no tag is pushed for an undated commit"; fi

new_repo tag-version '* 6.0.3 - 2026-10-12 - Three'
if run tag-version tag_plugin_dev_release.sh 6.0.4 2026-10-12; then fail "a different version is not tagged"; fi

# The scripts run from the plugin checkout, whose own json.py must not stand in for the real module.
new_repo shadow '* 6.0.3 Three'
printf 'raise SystemExit("planted json.py was imported")\n' > "$WORK/shadow/clone/json.py"
run shadow check_plugin_release_date.sh 6.x-dev || { cat "$WORK/shadow/out" >&2; fail "the date check ignores a json.py in the plugin"; }
run shadow prepare_plugin_dev_release.sh refs/heads/6.x-dev || { cat "$WORK/shadow/out" >&2; fail "preparing ignores a json.py in the plugin"; }
run shadow push_plugin_release_date.sh 6.x-dev || { cat "$WORK/shadow/out" >&2; fail "dating ignores a json.py in the plugin"; }
run shadow tag_plugin_dev_release.sh 6.0.3 2026-10-12 || { cat "$WORK/shadow/out" >&2; fail "tagging ignores a json.py in the plugin"; }

# --- translation releases ---

# Builds <name> with 6.0.3 dated and tagged under a heading changelog, then commits each change on
# 6.x-dev and pushes them. A change is "<message>:<path> [<path>...]".
new_translated() {
    local name="$1" clone="$WORK/$1/clone" change path
    shift
    new_repo "$name" '* 6.0.3 - 2026-10-05 - Three'
    printf '## Changelog\n\n### 6.0.3 - 2026-10-05\n* Three\n\n### 6.0.2 - 2026-09-28\n* Two\n' > "$clone/CHANGELOG.md"
    git -C "$clone" commit -q -am 'Use headings'
    git -C "$clone" tag 6.0.3
    for change in "$@"; do
        for path in ${change#*:}; do
            mkdir -p "$clone/$(dirname "$path")"
            printf '{"%s":"x"}\n' "$path" > "$clone/$path"
            git -C "$clone" add "$path"
        done
        git -C "$clone" commit -q -m "${change%%:*}"
    done
    git -C "$clone" push -q origin 6.x-dev refs/tags/6.0.3
}

new_translated translate 'Translations update from Weblate:lang/de.json lang/fr.json'
run translate prepare_plugin_dev_release.sh refs/heads/6.x-dev || { cat "$WORK/translate/out" >&2; fail "a translation release is prepared"; }
if ! { says translate 'release_needed=true' && says translate 'version=6.0.4' && says translate 'bump_entry=Updated translations'; }; then
    fail "translations merged after a release are released as the next patch"
fi
RELEASE_BUMP_ENTRY='Updated translations' run translate push_plugin_release_date.sh 6.x-dev \
    || { cat "$WORK/translate/out" >&2; fail "a translation release is dated"; }
[[ "$(git -C "$WORK/translate/origin.git" show automated/release-date-6.0.4:plugin.json)" == '{"name":"TestPlugin","version":"6.0.4"}' ]] \
    || fail "the translation release's date commit bumps plugin.json"
[[ "$(git -C "$WORK/translate/origin.git" show automated/release-date-6.0.4:CHANGELOG.md | sed -n 3,4p)" == $'### 6.0.4 - 2026-10-12\n* Updated translations' ]] \
    || fail "the translation release's date commit adds its dated entry"
run translate tag_plugin_dev_release.sh 6.0.4 2026-10-12 || { cat "$WORK/translate/out" >&2; fail "a translation release is tagged"; }
git -C "$WORK/translate/clone" checkout -q -B 6.x-dev origin/6.x-dev
run translate prepare_plugin_dev_release.sh refs/heads/6.x-dev || { cat "$WORK/translate/out" >&2; fail "a tagged translation release is resumed"; }
if ! { says translate 'finish=6.0.4:2026-10-12' && says translate 'release_needed=false'; }; then
    fail "a tagged translation release is finished, and not released again"
fi

new_translated translate-code 'Translations update from Weblate:lang/de.json' 'Fix a bug:Controller.php'
run translate-code prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations behind a code change are skipped, not failed"
says translate-code 'release_needed=false' || fail "translations behind a code change wait for a person"
says translate-code 'wait for a person to release them with' || fail "translations left for a person say why"

new_translated translate-source 'Add a string:lang/en.json lang/de.json'
run translate-source prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a source string change is skipped, not failed"
says translate-source 'release_needed=false' || fail "a change to lang/en.json is not a translation update"

new_translated translate-ignored 'Translations update from Weblate:lang/de.json' '[ignore_release] Tidy the readme:README.md'
run translate-ignored prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations beside an ignored change are prepared"
says translate-ignored 'version=6.0.4' || fail "a commit marked [ignore_release] does not hold back translations"

new_translated translate-no-release 'Translations update from Weblate:lang/de.json' 'Fix failing tests [no_release]:tests/Test.php'
run translate-no-release prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations beside a [no_release] change are prepared"
says translate-no-release 'version=6.0.4' || fail "a commit marked [no_release] does not hold back translations"

new_translated translate-next-tagged 'Translations update from Weblate:lang/de.json'
git -C "$WORK/translate-next-tagged/origin.git" tag 6.0.4 6.x-dev
run translate-next-tagged prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a tagged next patch is skipped, not failed"
says translate-next-tagged 'release_needed=false' || fail "translations are not released again once the next patch is tagged"

# GitHub's default squash message lists each sub-commit, screenshot syncs marked [ignore_release] included.
new_translated translate-squash-marker 'Translations update from Weblate:lang/de.json' \
    $'Fix a bug (#12)\n\n* Fix a bug\n\n* [ignore_release] Sync screenshots:Controller.php'
run translate-squash-marker prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "a squash with a marked sub-commit is skipped, not failed"
says translate-squash-marker 'release_needed=false' || fail "a marker in a squash body does not pass over the code it changes"

# A merged pull request is marked in its title, the first line of the merge's body.
new_translated translate-merge-marker 'Translations update from Weblate:lang/de.json'
git -C "$WORK/translate-merge-marker/clone" checkout -q -b tidy
printf 'tidy\n' > "$WORK/translate-merge-marker/clone/README.md"
git -C "$WORK/translate-merge-marker/clone" add README.md
git -C "$WORK/translate-merge-marker/clone" commit -q -m 'Tidy the readme'
git -C "$WORK/translate-merge-marker/clone" checkout -q 6.x-dev
git -C "$WORK/translate-merge-marker/clone" merge -q --no-ff -m $'Merge pull request #5 from fork/tidy\n\n[ignore_release] Tidy the readme' tidy
git -C "$WORK/translate-merge-marker/clone" push -q origin 6.x-dev
run translate-merge-marker prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations beside a marked merge are prepared"
says translate-merge-marker 'version=6.0.4' || fail "a merge marked in its pull request title does not hold back translations"

# Builds <name> with merged translations and a vendored dependencies update branch at plugin.json <version>.
new_vendored_pending() {
    local clone="$WORK/$1/clone"
    new_translated "$1" 'Translations update from Weblate:lang/de.json'
    git -C "$clone" checkout -q -b automated/vendored-dependencies-6.x-dev
    set_version "$1" "$2"
    git -C "$clone" commit -q --allow-empty -am 'Update vendored dependencies'
    git -C "$clone" push -q origin automated/vendored-dependencies-6.x-dev
    git -C "$clone" checkout -q 6.x-dev
}

new_vendored_pending translate-vendored-bump 6.0.4
run translate-vendored-bump prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations behind a vendored update are skipped, not failed"
says translate-vendored-bump 'release_needed=false' || fail "translations do not take the patch an open vendored update bumps to"
says translate-vendored-bump 'so they are released with that update' || fail "translations left for a vendored update say why"

new_vendored_pending translate-vendored-unbumped 6.0.3
run translate-vendored-unbumped prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations beside an unbumped vendored update are prepared"
says translate-vendored-unbumped 'version=6.0.4' || fail "a vendored update that does not bump does not hold back translations"

# A branch origin lists but cannot send fails the run, rather than releasing the patch it may hold.
new_vendored_pending translate-vendored-unfetchable 6.0.4
broken=$(git -C "$WORK/translate-vendored-unfetchable/origin.git" rev-parse automated/vendored-dependencies-6.x-dev)
rm "$WORK/translate-vendored-unfetchable/origin.git/objects/${broken:0:2}/${broken:2}"
git -C "$WORK/translate-vendored-unfetchable/clone" update-ref -d refs/remotes/origin/automated/vendored-dependencies-6.x-dev
git -C "$WORK/translate-vendored-unfetchable/clone" branch -q -D automated/vendored-dependencies-6.x-dev
git -C "$WORK/translate-vendored-unfetchable/clone" reflog expire --expire=now --all
git -C "$WORK/translate-vendored-unfetchable/clone" gc -q --prune=now
if run translate-vendored-unfetchable prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || says translate-vendored-unfetchable 'release_needed=true'; then
    fail "a vendored update branch that cannot be fetched fails the run without a release"
fi

new_translated translate-off 'Translations update from Weblate:lang/de.json'
RELEASE_TRANSLATIONS=false run translate-off prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations with releases off are skipped, not failed"
says translate-off 'release_needed=false' || fail "release-translations: false leaves translations unreleased"

# A one-line changelog gets a one-line entry, which the release dates.
new_translated translate-one-line 'Translations update from Weblate:lang/de.json'
printf '## Changelog\n\n* 6.0.3 - 2026-10-05 - Three\n' > "$WORK/translate-one-line/clone/CHANGELOG.md"
git -C "$WORK/translate-one-line/clone" commit -q -am 'Use one line [ignore_release]'
git -C "$WORK/translate-one-line/clone" push -q origin 6.x-dev
run translate-one-line prepare_plugin_dev_release.sh refs/heads/6.x-dev \
    || { cat "$WORK/translate-one-line/out" >&2; fail "a one-line changelog's translation release is prepared"; }
says translate-one-line 'version=6.0.4' || fail "a one-line changelog's translations are released"
RELEASE_BUMP_ENTRY='Updated translations' run translate-one-line push_plugin_release_date.sh 6.x-dev \
    || { cat "$WORK/translate-one-line/out" >&2; fail "a one-line changelog's translation release is dated"; }
[[ "$(git -C "$WORK/translate-one-line/origin.git" show automated/release-date-6.0.4:CHANGELOG.md | sed -n 3p)" \
    == "* 6.0.4 - $PLUGIN_RELEASE_TODAY - Updated translations" ]] || fail "a one-line changelog gets a dated one-line entry"

new_translated translate-unbumpable 'Translations update from Weblate:lang/de.json'
printf '## Changelog\n\n### 6.0.3 - 2026-10-05\n#### Fixed\n* Three\n' > "$WORK/translate-unbumpable/clone/CHANGELOG.md"
git -C "$WORK/translate-unbumpable/clone" commit -q -am 'Group the changes [ignore_release]'
git -C "$WORK/translate-unbumpable/clone" push -q origin 6.x-dev
run translate-unbumpable prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "an unbumpable translation release is skipped, not failed"
says translate-unbumpable 'release_needed=false' || fail "translations whose version cannot be bumped are not released"
says translate-unbumpable '::warning::Translations were merged into 6.x-dev after 6.0.3, but they are not released' \
    || fail "translations that cannot be released warn"

# --- bump_plugin_translations.sh ---

bump_tip() {
    git -C "$WORK/$1/origin.git" rev-parse --verify -q automated/translation-version-6.0.4 || true
}

new_translated bump 'Translations update from Weblate:lang/de.json'
run bump bump_plugin_translations.sh 6.x-dev || { cat "$WORK/bump/out" >&2; fail "translations are bumped"; }
bumped=$(bump_tip bump)
{ says bump "sha=$bumped" && [[ -n "$bumped" ]] && says bump 'version=6.0.4'; } || fail "the bump's version and pushed commit are written out"
[[ "$(git -C "$WORK/bump/origin.git" show "$bumped:plugin.json")" == '{"name":"TestPlugin","version":"6.0.4"}' ]] \
    || fail "the bump moves plugin.json to the next patch"
[[ "$(git -C "$WORK/bump/origin.git" show "$bumped:CHANGELOG.md" | sed -n 3,4p)" == $'### 6.0.4\n* Updated translations' ]] \
    || fail "the bump adds an undated Updated translations entry"
[[ "$(git -C "$WORK/bump/origin.git" rev-parse "$bumped^")" == "$(git -C "$WORK/bump/origin.git" rev-parse 6.x-dev)" ]] \
    || fail "the bump sits on the branch's tip"
[[ "$(git -C "$WORK/bump/origin.git" log -1 --format='%ae %ce' "$bumped")" \
    == 'github-actions[bot]@users.noreply.github.com github-actions[bot]@users.noreply.github.com' ]] \
    || fail "the bump is the workflow's commit"

# Another date, so a commit made again would not be the same one.
GIT_AUTHOR_DATE=2026-10-13T00:00:00Z GIT_COMMITTER_DATE=2026-10-13T00:00:00Z run bump bump_plugin_translations.sh 6.x-dev \
    || fail "a rerun succeeds"
{ [[ "$(bump_tip bump)" == "$bumped" ]] && says bump "sha=$bumped"; } || fail "a rerun on the same tip keeps the pushed commit"

git -C "$WORK/bump/clone" checkout -q 6.x-dev
run bump prepare_plugin_dev_release.sh refs/heads/6.x-dev || fail "translations with a bump pending are skipped, not failed"
{ says bump 'release_needed=false' && says bump 'already moves plugin.json to 6.0.4' \
   ; } || fail "the weekly release leaves translations to a pending bump"

# A translation merged after the bump was pushed moves the bump onto the new tip.
printf '{"x":"y"}\n' > "$WORK/bump/clone/lang/fr.json"
git -C "$WORK/bump/clone" checkout -q 6.x-dev
git -C "$WORK/bump/clone" reset -q --hard origin/6.x-dev
git -C "$WORK/bump/clone" add lang/fr.json
git -C "$WORK/bump/clone" commit -q -m 'Translations update from Weblate'
git -C "$WORK/bump/clone" push -q origin 6.x-dev
git -C "$WORK/bump/clone" checkout -q --detach HEAD~1
run bump bump_plugin_translations.sh 6.x-dev || fail "translations merged after a pushed bump are bumped"
[[ "$(git -C "$WORK/bump/origin.git" rev-parse "$(bump_tip bump)^")" == "$(git -C "$WORK/bump/origin.git" rev-parse 6.x-dev)" ]] \
    || fail "the bump is rebuilt on origin's tip, not the checkout's"

new_translated bump-hand 'Translations update from Weblate:lang/de.json'
run bump-hand bump_plugin_translations.sh 6.x-dev || fail "a bump to be amended by hand is pushed"
git -C "$WORK/bump-hand/clone" fetch -q origin automated/translation-version-6.0.4
git -C "$WORK/bump-hand/clone" checkout -q FETCH_HEAD
git -C "$WORK/bump-hand/clone" commit -q --allow-empty -m 'Note'
git -C "$WORK/bump-hand/clone" push -q origin HEAD:automated/translation-version-6.0.4
hand_tip=$(bump_tip bump-hand)
printf '{"x":"y"}\n' > "$WORK/bump-hand/clone/lang/fr.json"
git -C "$WORK/bump-hand/clone" checkout -q 6.x-dev
git -C "$WORK/bump-hand/clone" add lang/fr.json
git -C "$WORK/bump-hand/clone" commit -q -m 'Translations update from Weblate'
git -C "$WORK/bump-hand/clone" push -q origin 6.x-dev
run bump-hand bump_plugin_translations.sh 6.x-dev || fail "a bump branch someone added to is skipped, not failed"
{ [[ "$(bump_tip bump-hand)" == "$hand_tip" ]] && says bump-hand 'sha=' && ! says bump-hand "sha=$hand_tip" \
   ; } || fail "a bump branch with someone else's commit is left alone"

new_translated bump-code 'Translations update from Weblate:lang/de.json' 'Fix a bug:Controller.php'
run bump-code bump_plugin_translations.sh 6.x-dev || fail "translations behind a code change are skipped, not failed"
[[ -z "$(bump_tip bump-code)" ]] || fail "translations behind a code change are not bumped"

# A code change merged after the bump was pushed closes its pull request, so auto-merge cannot release the code as translations.
new_translated bump-blocked 'Translations update from Weblate:lang/de.json'
run bump-blocked bump_plugin_translations.sh 6.x-dev || fail "the bump to be blocked is pushed"
[[ -n "$(bump_tip bump-blocked)" ]] || fail "the bump to be blocked is pushed"
git -C "$WORK/bump-blocked/clone" checkout -q 6.x-dev
printf '<?php\n' > "$WORK/bump-blocked/clone/Controller.php"
git -C "$WORK/bump-blocked/clone" add Controller.php
git -C "$WORK/bump-blocked/clone" commit -q -m 'Fix a bug'
git -C "$WORK/bump-blocked/clone" push -q origin 6.x-dev
FAKE_GH_OPEN_PR=7 run bump-blocked bump_plugin_translations.sh 6.x-dev || fail "a bump behind a code change is closed, not failed: $(cat "$WORK/bump-blocked/out")"
{ [[ -z "$(bump_tip bump-blocked)" ]] && grep -qx 'pr close 7' "$FAKE_GH_LOG" && grep -q '^pr comment 7 ' "$FAKE_GH_LOG" && says bump-blocked 'sha=' \
   ; } || fail "a bump behind a code change has its pull request closed and branch deleted"

# The same on a bump branch someone added to leaves it to them.
git -C "$WORK/bump-hand/clone" checkout -q 6.x-dev
printf '<?php\n' > "$WORK/bump-hand/clone/Controller.php"
git -C "$WORK/bump-hand/clone" add Controller.php
git -C "$WORK/bump-hand/clone" commit -q -m 'Fix a bug'
git -C "$WORK/bump-hand/clone" push -q origin 6.x-dev
FAKE_GH_LOG="$WORK/bump-hand/gh.log" FAKE_GH_OPEN_PR=8 run bump-hand bump_plugin_translations.sh 6.x-dev \
    || fail "a hand-edited bump behind a code change is skipped, not failed"
{ [[ "$(bump_tip bump-hand)" == "$hand_tip" ]] && ! grep -q '^pr close' "$WORK/bump-hand/gh.log" \
    && says bump-hand 'so it was left open' ; } || fail "a bump branch with someone else's commit is not closed"

new_translated bump-unreleased 'Translations update from Weblate:lang/de.json'
set_version bump-unreleased 6.0.4
git -C "$WORK/bump-unreleased/clone" commit -q -am 'Start 6.0.4'
git -C "$WORK/bump-unreleased/clone" push -q origin 6.x-dev
git -C "$WORK/bump-unreleased/clone" checkout -q --detach HEAD~1
run bump-unreleased bump_plugin_translations.sh 6.x-dev || fail "translations under an unreleased version are skipped, not failed"
{ [[ -z "$(bump_tip bump-unreleased)" ]] && says bump-unreleased 'not released yet' \
   ; } || fail "translations under an unreleased version on origin's tip are not bumped"

new_vendored_pending bump-vendored 6.0.4
run bump-vendored bump_plugin_translations.sh 6.x-dev || fail "translations behind a vendored update are skipped, not failed"
[[ -z "$(bump_tip bump-vendored)" ]] || fail "translations do not take the patch an open vendored update bumps to"

new_translated bump-dated 'Translations update from Weblate:lang/de.json'
git -C "$WORK/bump-dated/clone" push -q origin 6.0.3:refs/heads/automated/release-date-6.0.3
run bump-dated bump_plugin_translations.sh 6.x-dev || fail "translations after a merged release date are bumped, not failed"
[[ -n "$(bump_tip bump-dated)" ]] || fail "a release date branch left after its pull request merged does not hold translations"

# Tags <name>'s clone at 6.0.3 and pushes a translation update after it.
translate_after_tag() {
    local clone="$WORK/$1/clone"
    git -C "$clone" tag 6.0.3
    mkdir -p "$clone/lang"
    printf '{"de":"x"}\n' > "$clone/lang/de.json"
    git -C "$clone" add lang/de.json
    git -C "$clone" commit -q -m 'Translations update from Weblate'
    git -C "$clone" push -q origin 6.x-dev refs/tags/6.0.3
}

new_repo bump-date-pending '* 6.0.3 - Three'
translate_after_tag bump-date-pending
git -C "$WORK/bump-date-pending/clone" push -q origin 6.0.3:refs/heads/automated/release-date-6.0.3
run bump-date-pending bump_plugin_translations.sh 6.x-dev || fail "translations before a release date merges are skipped, not failed"
{ [[ -z "$(bump_tip bump-date-pending)" ]] && says bump-date-pending 'release date pull request is not merged yet'; } \
    || fail "translations wait for the release date pull request they would conflict with"

new_repo bump-no-release '* 6.0.3 - 2026-10-05 - Three' no
translate_after_tag bump-no-release
run bump-no-release bump_plugin_translations.sh 6.x-dev || fail "a plugin without the weekly release is skipped, not failed"
{ [[ -z "$(bump_tip bump-no-release)" ]] && says bump-no-release 'does not call plugin-dev-release.yml'; } \
    || fail "a plugin the weekly release does not release gets no translation bump"

new_repo bump-other-branch '* 6.0.3 - 2026-10-05 - Three' other-branch
translate_after_tag bump-other-branch
run bump-other-branch bump_plugin_translations.sh 6.x-dev || fail "a branch the weekly release skips is skipped, not failed"
{ [[ -z "$(bump_tip bump-other-branch)" ]] && says bump-other-branch 'does not release translations on 6.x-dev'; } \
    || fail "translations on a branch the weekly release skips are not bumped"

new_repo bump-opted-out '* 6.0.3 - 2026-10-05 - Three' no-translations
translate_after_tag bump-opted-out
run bump-opted-out bump_plugin_translations.sh 6.x-dev || fail "a plugin that releases its translations by hand is skipped, not failed"
{ [[ -z "$(bump_tip bump-opted-out)" ]] && says bump-opted-out 'does not release translations on 6.x-dev'; } \
    || fail "release-translations: false also turns off the translation bump"

new_repo bump-no-changelog '* 6.0.3 - 2026-10-05 - Three'
git -C "$WORK/bump-no-changelog/clone" rm -q CHANGELOG.md
git -C "$WORK/bump-no-changelog/clone" commit -q -m 'Drop the changelog'
translate_after_tag bump-no-changelog
run bump-no-changelog bump_plugin_translations.sh 6.x-dev \
    || { cat "$WORK/bump-no-changelog/out" >&2; fail "a plugin without a changelog is warned about, not failed"; }
{ [[ -z "$(bump_tip bump-no-changelog)" ]] && says bump-no-changelog 'could not be bumped'; } \
    || fail "a plugin without a changelog gets a warning and no bump"

new_translated translate-claimed 'Translations update from Weblate:lang/de.json'
git -C "$WORK/translate-claimed/clone" push -q origin 6.x-dev:refs/heads/automated/translation-version-6.0.4
if RELEASE_BUMP_ENTRY='Updated translations' run translate-claimed push_plugin_release_date.sh 6.x-dev; then
    fail "a translation release the after-merge bump claimed meanwhile is not dated"
fi
{ says translate-claimed 'was pushed during this run' \
    && ! git -C "$WORK/translate-claimed/origin.git" rev-parse -q --verify automated/release-date-6.0.4 > /dev/null; } \
    || fail "a translation release stops when the after-merge bump claims its patch"

# --- check_plugin_release_date.sh ---

new_repo check-undated '* 6.0.3 Three'
run check-undated check_plugin_release_date.sh 6.x-dev || fail "an undated entry passes"
# Bash 5.2 only warns about a here-document left outside its $( ); bash 5.1 runs its body as commands.
! says check-undated 'here-document' || fail "every here-document closes inside its command substitution"

new_repo check-unreleased '* 6.0.3 Unreleased - Three'
run check-unreleased check_plugin_release_date.sh 6.x-dev || fail "an Unreleased entry passes"

new_repo check-dated '* 6.0.3 - 2026-10-12 - Three'
if run check-dated check_plugin_release_date.sh 6.x-dev; then fail "an entry dated by hand fails"; fi
says check-dated '::error file=CHANGELOG.md::The 6.0.3 entry is dated 2026-10-12' || fail "a dated entry names its date"

new_repo check-missing '* 6.0.1 - 2026-09-28 - One'
if run check-missing check_plugin_release_date.sh 6.x-dev; then fail "a version with no changelog entry fails"; fi
says check-missing 'could not date the 6.0.3 entry' || fail "a missing entry says why"

new_repo check-released '* 6.0.3 - 2026-10-12 - Three'
git -C "$WORK/check-released/origin.git" tag 6.0.3 6.x-dev
run check-released check_plugin_release_date.sh 6.x-dev || fail "a released version passes, as on the release date pull request"

new_repo check-pending '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n## 6.0.4\n- Four\n\n## 6.0.3 - 2026-10-12\n- Three\n' > "$WORK/check-pending/clone/CHANGELOG.md"
git -C "$WORK/check-pending/origin.git" tag 6.0.3 6.x-dev
if run check-pending check_plugin_release_date.sh 6.x-dev; then fail "a released version under an undated, newer entry fails"; fi
says check-pending '::error file=plugin.json::Version 6.0.3 is already released, but CHANGELOG.md has a 6.0.4 entry' || fail "a pending entry names both versions"

new_repo check-pending-emphasis '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n__6.0.4__\n- Four\n\n__6.0.3__ - 2026-10-12\n- Three\n' > "$WORK/check-pending-emphasis/clone/CHANGELOG.md"
git -C "$WORK/check-pending-emphasis/origin.git" tag 6.0.3 6.x-dev
if run check-pending-emphasis check_plugin_release_date.sh 6.x-dev; then fail "an emphasised pending entry fails"; fi
says check-pending-emphasis 'has a 6.0.4 entry' || fail "an emphasised pending entry is named"

new_repo check-pending-list '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n* 6.0.4 Four\n* 6.0.3 - 2026-10-12 - Three\n' > "$WORK/check-pending-list/clone/CHANGELOG.md"
git -C "$WORK/check-pending-list/origin.git" tag 6.0.3 6.x-dev
if run check-pending-list check_plugin_release_date.sh 6.x-dev; then fail "a one-line pending entry fails"; fi
says check-pending-list 'has a 6.0.4 entry' || fail "a one-line pending entry is named"

new_repo check-newer-dated '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n* 6.0.4 - 2026-10-19 - Four\n* 6.0.3 - 2026-10-12 - Three\n' > "$WORK/check-newer-dated/clone/CHANGELOG.md"
git -C "$WORK/check-newer-dated/origin.git" tag 6.0.3 6.x-dev
if run check-newer-dated check_plugin_release_date.sh 6.x-dev; then fail "a released version under a dated, newer, untagged entry fails"; fi
says check-newer-dated 'has a 6.0.4 entry' || fail "a dated pending entry is named"

new_repo check-pending-untagged '* 6.0.3 Three'
printf '## Changelog\n\n## 6.0.4\n- Four\n\n## 6.0.3\n- Three\n' > "$WORK/check-pending-untagged/clone/CHANGELOG.md"
if run check-pending-untagged check_plugin_release_date.sh 6.x-dev; then fail "an entry above an unreleased plugin.json version fails"; fi
says check-pending-untagged "::error file=CHANGELOG.md::The 6.0.4 entry is above plugin.json's 6.0.3" || fail "an entry above an unreleased version names both versions"

new_repo check-newer-tagged '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n* 6.0.4 - 2026-10-19 - Four\n* 6.0.3 - 2026-10-12 - Three\n' > "$WORK/check-newer-tagged/clone/CHANGELOG.md"
git -C "$WORK/check-newer-tagged/origin.git" tag 6.0.3 6.x-dev
git -C "$WORK/check-newer-tagged/origin.git" tag v6.0.4 6.x-dev
run check-newer-tagged check_plugin_release_date.sh 6.x-dev || fail "a newer entry that is already tagged is not reported as waiting for a bump"

new_repo check-pending-prerelease '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n## 6.1.0-b1\n- 6.0.4 behaviour is kept\n\n## 6.0.3 - 2026-10-12\n- Three\n' > "$WORK/check-pending-prerelease/clone/CHANGELOG.md"
git -C "$WORK/check-pending-prerelease/origin.git" tag 6.0.3 6.x-dev
if run check-pending-prerelease check_plugin_release_date.sh 6.x-dev; then fail "a pending prerelease entry fails"; fi
says check-pending-prerelease 'has a 6.1.0-b1 entry' || fail "a pending prerelease is named, not a note under it"

new_repo check-pending-unreadable '* 6.0.3 - 2026-10-12 - Three'
git -C "$WORK/check-pending-unreadable/origin.git" tag 6.0.3 6.x-dev
rm "$WORK/check-pending-unreadable/clone/CHANGELOG.md"
if run check-pending-unreadable check_plugin_release_date.sh 6.x-dev; then fail "a released version with no readable changelog fails"; fi
says check-pending-unreadable 'Could not read the newest entry' || fail "an unreadable changelog says why"

new_repo check-newer-major '* 6.0.3 - 2026-10-12 - Three'
printf '## Changelog\n\n* 7.0.0 Seven\n* 6.0.3 - 2026-10-12 - Three\n' > "$WORK/check-newer-major/clone/CHANGELOG.md"
git -C "$WORK/check-newer-major/origin.git" tag 6.0.3 6.x-dev
run check-newer-major check_plugin_release_date.sh 6.x-dev || fail "an undated entry of the next major on N.x-dev passes, as it does not belong to this branch"

new_repo check-prerelease '* 6.0.3-rc1 - 2026-10-12 - Three'
set_version check-prerelease 6.0.3-rc1
run check-prerelease check_plugin_release_date.sh 6.x-dev || fail "a prerelease passes"

new_repo check-major '* 5.0.3 Three'
set_version check-major 5.0.3
if run check-major check_plugin_release_date.sh 6.x-dev; then fail "a 5.x version on 6.x-dev fails"; fi

new_repo check-not-adopted '* 6.0.3 - 2026-10-12 - Three' no
run check-not-adopted check_plugin_release_date.sh 6.x-dev || fail "a plugin without the weekly release passes"

new_repo check-commented '* 6.0.3 - 2026-10-12 - Three' commented
run check-commented check_plugin_release_date.sh 6.x-dev || fail "a commented-out call to the weekly release passes"

new_repo check-malformed '* 6.0.3 - 2026-10-12 - Three' no
printf 'jobs: [unclosed\n' > "$WORK/check-malformed/clone/.github/workflows/broken.yml"
if run check-malformed check_plugin_release_date.sh 6.x-dev; then fail "an unreadable workflow fails rather than passing as not adopted"; fi
says check-malformed 'broken.yml' || fail "an unreadable workflow is named"

new_repo check-invalid '* 6.0.3 - 2026-13-45 - Three'
if run check-invalid check_plugin_release_date.sh 6.x-dev; then fail "an impossible date fails"; fi
says check-invalid 'invalid date' || fail "an impossible date says why"

new_repo check-skipped '* 6.0.3 Three'
printf '## Changelog\n\n6.0.3\n- Three\n\n6.0.2\n- Two\n' > "$WORK/check-skipped/clone/CHANGELOG.md"
if run check-skipped check_plugin_release_date.sh 6.x-dev; then fail "a version bumped past an unreleased one fails"; fi
says check-skipped '::error file=CHANGELOG.md::The 6.0.2 entry is undated and 6.0.2 has not been released' || fail "a skipped version is named"

new_repo check-skipped-list '* 6.0.3 Three'
printf '## Changelog\n\n* 6.0.3 Three\n* 6.0.2 Two\n' > "$WORK/check-skipped-list/clone/CHANGELOG.md"
if run check-skipped-list check_plugin_release_date.sh 6.x-dev; then fail "a one-line entry bumped past an unreleased one fails"; fi
says check-skipped-list 'The 6.0.2 entry is undated' || fail "a skipped one-line entry is named"

new_repo check-earlier-v-tag '* 6.0.3 Three'
printf '## Changelog\n\n* 6.0.3 Three\n* 6.0.2 Two\n' > "$WORK/check-earlier-v-tag/clone/CHANGELOG.md"
git -C "$WORK/check-earlier-v-tag/origin.git" tag v6.0.2 6.x-dev
run check-earlier-v-tag check_plugin_release_date.sh 6.x-dev || fail "an undated entry below that was released as v6.0.2 passes"

new_repo check-earlier-major '* 6.0.0 Six'
set_version check-earlier-major 6.0.0
printf '## Changelog\n\n* 6.0.0 Six\n* 5.9.0 Five\n' > "$WORK/check-earlier-major/clone/CHANGELOG.md"
run check-earlier-major check_plugin_release_date.sh 6.x-dev || fail "an undated entry below from the previous major passes"

new_repo check-earlier-long-date '* 6.0.3 Three'
printf '## Changelog\n\n## 6.0.3\n- Three\n\n## 6.0.2 September 20, 2026\n- Two\n' > "$WORK/check-earlier-long-date/clone/CHANGELOG.md"
run check-earlier-long-date check_plugin_release_date.sh 6.x-dev || fail "an entry below dated in a format the release cannot write passes"

new_repo check-earlier-released '* 6.0.3 Three'
printf '## Changelog\n\n* 6.0.3 Three\n* 6.0.2 Two\n' > "$WORK/check-earlier-released/clone/CHANGELOG.md"
git -C "$WORK/check-earlier-released/origin.git" tag 6.0.2 6.x-dev
run check-earlier-released check_plugin_release_date.sh 6.x-dev || fail "an undated entry below that was released passes"

new_repo check-version-in-notes '* 6.0.3 Three'
printf '## Changelog\n\n## 6.0.3\n- Three\n\n6.0.2 behaviour is kept\n\n## 6.0.2 - 2026-10-05\n- Two\n' > "$WORK/check-version-in-notes/clone/CHANGELOG.md"
run check-version-in-notes check_plugin_release_date.sh 6.x-dev || { cat "$WORK/check-version-in-notes/out" >&2; fail "a note starting with a version is not read as an entry"; }

new_repo check-other-branch '* 6.0.3 - 2026-10-12 - Three'
run check-other-branch check_plugin_release_date.sh 6.x-prod || fail "a branch other than N.x-dev passes"

# A plugin released from main (or the third argument) through release-branch, with a version of its own major.
release_from_main() {
    printf 'jobs:\n  release:\n    uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n    with:\n      release-branch: %s\n' "${3:-main}" \
        > "$WORK/$1/clone/.github/workflows/release.yml"
    set_version "$1" 1.0.4
    printf '## Changelog\n\n%s\n\n1.0.3 - 2026-10-05\n- Three\n' "$2" > "$WORK/$1/clone/CHANGELOG.md"
}

new_repo check-release-branch '* 6.0.3 Three'
release_from_main check-release-branch $'1.0.4\n- Four'
run check-release-branch check_plugin_release_date.sh main || { cat "$WORK/check-release-branch/out" >&2; fail "an undated entry on the release branch passes"; }
says check-release-branch '1.0.4 is undated' || fail "the release branch's entry is checked, whatever its major"

new_repo check-release-branch-pending '* 6.0.3 Three'
release_from_main check-release-branch-pending $'2.0.0\n- Two\n\n1.0.4 - 2026-10-12\n- Four'
git -C "$WORK/check-release-branch-pending/origin.git" tag 1.0.4 6.x-dev
if run check-release-branch-pending check_plugin_release_date.sh main; then fail "a pending entry on the release branch fails, whatever its major"; fi
says check-release-branch-pending 'has a 2.0.0 entry' || fail "a pending entry on the release branch is named"

new_repo check-release-branch-dated '* 6.0.3 Three'
release_from_main check-release-branch-dated $'1.0.4 - 2026-10-12\n- Four'
if run check-release-branch-dated check_plugin_release_date.sh main; then fail "an entry dated by hand on the release branch fails"; fi
says check-release-branch-dated 'The 1.0.4 entry is dated 2026-10-12' || fail "a dated entry on the release branch names its date"
run check-release-branch-dated check_plugin_release_date.sh master || fail "a branch other than the release branch passes"
run check-release-branch-dated check_plugin_release_date.sh 6.x-dev || fail "N.x-dev passes when the only release is from another branch"

new_repo check-release-branch-xdev '* 6.0.3 Three'
release_from_main check-release-branch-xdev $'1.0.4\n- Four' 6.x-dev
run check-release-branch-xdev check_plugin_release_date.sh 6.x-dev || { cat "$WORK/check-release-branch-xdev/out" >&2; fail "an N.x-dev release branch is not held to its major"; }

new_repo check-release-branch-expression '* 6.0.3 Three'
release_from_main check-release-branch-expression $'1.0.4\n- Four' "'\${{ github.event.repository.default_branch }}'"
if run check-release-branch-expression check_plugin_release_date.sh main; then fail "an expression release-branch fails"; fi
says check-release-branch-expression 'release-branch must be a literal branch name' || fail "an expression release-branch is named"
if run check-release-branch-expression check_plugin_release_date.sh feature-x; then fail "an expression release-branch fails on any branch, as where it points is unknown"; fi

new_repo check-release-branch-number '* 6.0.3 Three'
release_from_main check-release-branch-number $'1.0.4\n- Four' 1.10
if run check-release-branch-number check_plugin_release_date.sh 1.10; then fail "an unquoted numeric release-branch fails"; fi
says check-release-branch-number "quote release-branch, it is read as 1.1" || fail "an unquoted numeric release-branch is named"

# One call releases N.x-dev and another main: each branch is held to its own rule.
new_repo check-release-branch-mixed '* 6.0.3 Three'
release_from_main check-release-branch-mixed $'1.0.4\n- Four'
printf 'jobs:\n  release:\n    uses: matomo-org/plugin-ci-workflows/.github/workflows/plugin-dev-release.yml@main\n' \
    > "$WORK/check-release-branch-mixed/clone/.github/workflows/release-dev.yml"
run check-release-branch-mixed check_plugin_release_date.sh main || { cat "$WORK/check-release-branch-mixed/out" >&2; fail "the release branch of a mixed plugin is checked without a major"; }
if run check-release-branch-mixed check_plugin_release_date.sh 6.x-dev; then fail "N.x-dev of a mixed plugin is held to its major"; fi
says check-release-branch-mixed 'Version 1.0.4 does not belong on 6.x-dev' || { cat "$WORK/check-release-branch-mixed/out" >&2; fail "N.x-dev of a mixed plugin names the major mismatch"; }

new_repo check-release-branch-skipped '* 6.0.3 Three'
release_from_main check-release-branch-skipped $'1.0.4\n- Four'
printf '## Changelog\n\n1.0.4\n- Four\n\n1.0.3\n- Three\n' > "$WORK/check-release-branch-skipped/clone/CHANGELOG.md"
if run check-release-branch-skipped check_plugin_release_date.sh main; then fail "a version bumped past an unreleased one on the release branch fails"; fi
says check-release-branch-skipped 'The 1.0.3 entry is undated and 1.0.3 has not been released' || fail "a skipped version on the release branch is named"

new_repo check-release-branch-skipped-major '* 6.0.3 Three'
release_from_main check-release-branch-skipped-major $'2.0.0\n- Two'
set_version check-release-branch-skipped-major 2.0.0
printf '## Changelog\n\n2.0.0\n- Two\n\n1.0.4\n- Four\n' > "$WORK/check-release-branch-skipped-major/clone/CHANGELOG.md"
if run check-release-branch-skipped-major check_plugin_release_date.sh main; then fail "a release branch's unreleased entry of an earlier major fails"; fi
says check-release-branch-skipped-major 'The 1.0.4 entry is undated and 1.0.4 has not been released' || fail "a release branch's skipped entry of an earlier major is named"

new_repo check-release-branch-empty '* 6.0.3 - 2026-10-12 - Three'
release_from_main check-release-branch-empty '* 6.0.3 - 2026-10-12 - Three' "''"
set_version check-release-branch-empty 6.0.3
printf '## Changelog\n\n* 6.0.3 - 2026-10-12 - Three\n' > "$WORK/check-release-branch-empty/clone/CHANGELOG.md"
if run check-release-branch-empty check_plugin_release_date.sh 6.x-dev; then fail "an empty release-branch is checked on N.x-dev"; fi
says check-release-branch-empty 'The 6.0.3 entry is dated 2026-10-12' || fail "an empty release-branch is checked on N.x-dev, by its date"

new_repo check-unreadable-other-branch '* 6.0.3 Three'
printf 'on: 2026-13-45\n' > "$WORK/check-unreadable-other-branch/clone/.github/workflows/broken.yml"
if run check-unreadable-other-branch check_plugin_release_date.sh feature-x; then fail "an unreadable workflow fails on any branch"; fi
says check-unreadable-other-branch 'broken.yml' || fail "an unreadable workflow is named in the error"

echo 'All development release tests passed.'
