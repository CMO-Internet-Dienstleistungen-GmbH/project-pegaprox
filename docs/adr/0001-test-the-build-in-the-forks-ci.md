# ADR 0001: Test the rebuilt tree in the fork's CI, not on the sync host

- Status: accepted
- Date: 2026-10-08

## Context

`scripts/sync-upstream-release.sh` used to run the test suite in a local venv
on whatever machine ran the sync, and refused to tag unless it was green.

Upstream's suite assumes the environment of its own CI (`test.yml`,
`ubuntu-24.04`, Python 3.12, a non-root user). Starting with v1.3.0 it
contains tests that read `/proc/uptime`, run scripts under `dash` and rely on
Linux file semantics. On a macOS workstation 107 of them fail on the plain,
unpatched release tag — the same 107 that failed on the patched build. Earlier
syncs had already failed on the host for other environmental reasons, such as
the descriptor limit of a terminal-launched process. A red result on the host
therefore says nothing about the tree, and a sync that cannot go green blocks
every release.

A Linux container on the host was considered and rejected: it reproduces CI
only approximately (it ran as root, which made three upstream tests fail that
are green in upstream's CI) and it still ties the gate to one machine.

## Decision

The test gate runs upstream's own `test.yml`, unchanged, in the fork's GitHub
Actions:

- the release tag is force-pushed to `cmo/ci-base`, the built commit to
  `cmo/ci`;
- one standing draft pull request `cmo/ci` → `cmo/ci-base` makes upstream's
  `pull_request` trigger fire on every push to `cmo/ci`. Because the build
  descends from the release, the merge GitHub tests has exactly the built tree;
- the script waits for the run whose head is the built commit and stops on any
  result other than success. The tag message links the run.

The suite is no longer run on the sync host. `verify.ci` in `patches.yml` names
the workflow and both branches.

## Consequences

- The gate is the environment upstream itself tests in; a red run means the tree
  is red.
- No workflow file is added or changed — patches stay clear of
  `.github/workflows/`, and upstream changes to `test.yml` apply automatically.
- The sync needs the `gh` CLI with push rights to the fork. A sync without
  `--push` now pushes the two CI branches; `cmo/main` and the tag stay local.
- The CI branches are reused, never deleted — the repository's ruleset forbids
  deleting branches, so a branch per build would pile up.
- Actions minutes for standard runners are free for public repositories, so the
  billing concern that keeps the watcher out of Actions does not apply here. If
  the fork ever becomes private, the gate consumes the organisation's minutes.
- The routine that runs the sync in a cloud sandbox needs `gh` and network
  access to the GitHub API; without them the gate stops with an error instead of
  publishing.

## Amendment 2026-11-02: the suite runs on every core

Upstream's suite grew from 522 tests in v1.0.2 to 15,364 in v1.4.1, and
`test.yml` runs them one after another. The gate took 50 minutes for v1.4.0,
spent almost entirely in the pytest step; no single test hangs; the time is
spread over the whole HA suite. One sync that needs a second attempt then
costs well over an hour of CI.

`cmo/ci-base` therefore no longer points at the bare release. It points at one
commit on top of it that changes two lines of `test.yml`: `pytest-xdist` (pinned
in `scripts/lib.sh`) is installed next to upstream's dev requirements, and
pytest runs with `-n auto`. The commit is built deterministically from the
release, so a re-run pushes the same sha.

- The tag still contains nothing of it: the build descends from the release, not
  from that commit, and the merge GitHub tests is the built tree plus those two
  workflow lines.
- Upstream changes to `test.yml` keep applying. If upstream rewords either of
  the two lines, the script warns and the base falls back to the plain
  release: the suite runs serially again, slower but with the same verdict.
- Checked before the change, in a root sandbox with Python 3.11: the whole
  suite with `-n 4` on the patched build passed 14,059 tests in 24 minutes and
  failed 17 -- the same 17 that fail on the plain release with `-n 4`, and that
  still fail when run serially, so they belong to the sandbox, not to xdist.
  The first CI run with this change is the real confirmation; a red result
  that a serial run would not give is a reason to revert it.
- Patch branches still keep out of `.github/workflows/`; the change lives only
  in what the sync pushes to `cmo/ci-base`.

## Amendment 2026-12-07: a new release gets a new pull request

The standing pull request stopped starting runs after v1.5.1 moved
`cmo/ci-base`. The sync pushes the base first and the head a few seconds later,
and in between the old build (v1.5.0 plus the patches) sat on the new release,
which it does not merge onto: 14 files conflict. GitHub Actions created no
check suite for either of the two later pushes to `cmo/ci`, although both
merged cleanly. The sync waited in vain, and the build was tagged by hand
without the gate. A freshly opened pull request on the same two commits
started a run at once.

Why GitHub never recovers is not documented; the conflict at the moment of the
base push is confirmed, the stale merge state that follows is inferred from the
missing check suites. The decision does not depend on it:

- When the base moves to a new release, the sync closes the standing pull
  request before pushing and opens a new one after both pushes. Its `opened`
  event starts the run on the finished pair, with no conflict in between.
- A closed pull request cannot be reopened once its head was force-pushed, so
  it is a new pull request, not the old one reopened. Pull request numbers grow
  by one per release; the closed ones stay as a record.
- A sync on the same release pushes the same base sha (`ci_parallel_base` is
  deterministic) and keeps the standing pull request.
- If a run still does not appear, the sync stops as before and says to close
  the pull request and run again.

## Amendment 2026-12-07: the browser tests run against the release

Upstream's `test.yml` installs no browser, so every Playwright test skips in
its CI and in ours; on v1.5.1 the files that drive a browser hold about 2,300
tests. Our patches carry no browser tests of their own, so what the gate
missed is a patch breaking one of upstream's.

Measured locally on v1.5.1 (Ubuntu 24.04, Python 3.12, Playwright 1.65.3,
Chromium and Firefox): the plain release fails 42 of its browser tests, the
build 41. Only 30 failed in both runs, and the rest moved from run to run.
Run three more times each, one test failed on the build every time and never
on the release: the corporate *Add Cluster* dialog, where the Hyper-V
connection type added by `feat/hyperv-migration-source` covers the ESXi
button. Upstream has no browser results to compare against -- its own CI skips
these tests -- so the fork produces the reference itself.

- Three jobs are appended to `test.yml` on `cmo/ci-base` (`ci/ui-jobs.yml`),
  running next to the pytest job: the browser tests on the build and on the
  release, side by side, then a job that compares them.
- A test that fails on the build but not on the release is run three more
  times in both trees. The gate fails only for a test that fails every time on
  the build and never on the release. A red result on the release alone, or a
  test that flickers in either tree, does not decide anything.
- The logic lives in `ci/ui-gate.sh` on `cmo/automation`. The sync copies it
  to `.github/fork-ci/ui-gate.sh` in the base commit; neither reaches a tag.
- Playwright is pinned in `scripts/lib.sh` like pytest-xdist. The jobs reuse
  upstream's pinned checkout action. If `test.yml` has none, or `jobs:` is no
  longer its last top-level key, the browser jobs are left out with a warning
  and the gate is what it was before.
- A regression in a test that already flickers on the release is not caught.
  That is the price of a gate that does not turn red for upstream's own
  instability.
