#!/usr/bin/env bash
#
# The browser half of the fork's CI gate. Never part of a tag: the sync copies
# this file into the commit it pushes to cmo/ci-base (scripts/lib.sh,
# ci_parallel_base), next to the jobs in ci/ui-jobs.yml that call it.
#
# Upstream's CI installs no browser, so its Playwright tests always skip there,
# and on Linux some 40 of them fail on the plain release as well -- not always
# the same ones. Their result on the build alone therefore says nothing. What
# the gate asks instead is whether a test fails on the build and not on the
# release it was built on:
#
#   run      runs every test file that drives a browser in the current
#            checkout, writes the failing test ids as a JSON array to $2
#   confirm  takes the tests that failed on the build but not on the release
#            and runs them three more times in both trees; a test that fails
#            every time on the build and never on the release is a regression
#            of the build, and fails the gate
#
# See docs/adr/0001-test-the-build-in-the-forks-ci.md on cmo/automation.

set -euo pipefail

# How often a candidate is run again in each tree before it counts.
CONFIRM_ROUNDS=3

usage() {
    cat <<'EOF'
Usage: ui-gate.sh install <requirement>...
       ui-gate.sh run <failed.json>
       ui-gate.sh candidates <build-failed.json> <release-failed.json> <out.txt>
       ui-gate.sh confirm <build tree> <release tree> <candidates.txt>
EOF
}

die() { printf 'ui-gate: %s\n' "$*" >&2; exit 2; }

# The venv in the current directory, with the app's requirements, the pinned
# extras the gate needs (Playwright, pytest-xdist) and the two engines the tests
# use. Same isolated-venv layout as upstream's own job, for the same reason (a
# system zope namespace shadows gevent's).
install_tree() {
    python3 -m venv .venv
    .venv/bin/pip install --quiet --upgrade pip
    .venv/bin/pip install --quiet -r requirements.txt -r requirements-dev.txt "$@"
    .venv/bin/python -m playwright install --with-deps chromium firefox
}

# Every test file that imports Playwright. Files that only reuse fixtures from
# another browser test import it too, so nothing is missed by naming it.
browser_test_files() {
    git grep -l --fixed-strings playwright -- 'tests/*.py' ':!tests/conftest.py'
}

# Test ids from pytest's short summary ("FAILED <id> - <message>"). The id can
# hold spaces (parametrised names), never " - ".
failed_ids_from() {
    sed -nE 's/^(FAILED|ERROR) //p' "$1" | sed -E 's/ - .*$//' | sort -u
}

# pytest exit codes: 0 all passed, 1 some failed -- both are a result. Anything
# else (interrupted, internal error, nothing collected) is a broken run.
pytest_result() {
    local log="$1"; shift
    local rc=0
    .venv/bin/python -m pytest "$@" -q -p no:cacheprovider -rfE >"$log" 2>&1 || rc=$?
    if [ "$rc" -gt 1 ]; then
        cat "$log"
        die "pytest stopped with exit code $rc"
    fi
}

cmd_run() {
    local out="$1" log files
    log="$(mktemp)"
    mapfile -t files < <(browser_test_files)
    [ "${#files[@]}" -gt 0 ] || die "no browser tests found in this tree"
    pytest_result "$log" -n auto "${files[@]}"
    tail -n 1 "$log"
    failed_ids_from "$log" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().splitlines()))' >"$out"
    rm -f "$log"
}

cmd_candidates() {
    local build="$1" release="$2" out="$3"
    python3 - "$build" "$release" "$out" <<'PY'
import json, sys
build, release, out = sys.argv[1:4]
with open(build) as fh:
    failed_build = set(json.load(fh))
with open(release) as fh:
    failed_release = set(json.load(fh))
candidates = sorted(failed_build - failed_release)
with open(out, "w") as fh:
    fh.write("".join(f"{c}\n" for c in candidates))
print(f"{len(failed_build)} failed on the build, {len(failed_release)} on the release, "
      f"{len(candidates)} only on the build")
for c in candidates:
    print(f"  {c}")
PY
}

# Runs the candidates CONFIRM_ROUNDS times in one tree and prints, per test id,
# how many rounds it failed in.
failure_counts() {
    local tree="$1" ids_file="$2" log _
    local -a tests
    mapfile -t tests <"$ids_file"
    log="$(mktemp)"
    (
        cd "$tree"
        for _ in $(seq "$CONFIRM_ROUNDS"); do
            pytest_result "$log" "${tests[@]}"
            failed_ids_from "$log"
        done
    ) | sort | uniq -c
    rm -f "$log"
}

cmd_confirm() {
    local build="$1" release="$2" ids="$3" build_counts release_counts
    [ -s "$ids" ] || { echo "nothing failed only on the build"; return 0; }
    build_counts="$(mktemp)"; release_counts="$(mktemp)"
    failure_counts "$build" "$ids" >"$build_counts"
    failure_counts "$release" "$ids" >"$release_counts"
    python3 - "$ids" "$build_counts" "$release_counts" "$CONFIRM_ROUNDS" <<'PY'
import sys
ids_file, build_file, release_file, rounds = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])

def counts(path):
    result = {}
    with open(path) as fh:
        for line in fh:
            n, test = line.strip().split(" ", 1)
            result[test] = int(n)
    return result

with open(ids_file) as fh:
    ids = fh.read().splitlines()
on_build, on_release = counts(build_file), counts(release_file)
regressions = []
print(f"failed rounds out of {rounds}:  build  release  test")
for test in ids:
    b, r = on_build.get(test, 0), on_release.get(test, 0)
    verdict = "REGRESSION" if b == rounds and r == 0 else ""
    print(f"{b:>27}  {r:>7}  {test}  {verdict}")
    if verdict:
        regressions.append(test)
if regressions:
    print(f"\n{len(regressions)} browser test(s) fail on the build every time and never on the release")
    sys.exit(1)
print("\nno browser test fails on the build that passes on the release")
PY
    rm -f "$build_counts" "$release_counts"
}

case "${1:-}" in
    install)    [ $# -ge 2 ] || { usage; exit 2; }; shift; install_tree "$@" ;;
    run)        [ $# -eq 2 ] || { usage; exit 2; }; cmd_run "$2" ;;
    candidates) [ $# -eq 4 ] || { usage; exit 2; }; cmd_candidates "$2" "$3" "$4" ;;
    confirm)    [ $# -eq 4 ] || { usage; exit 2; }; cmd_confirm "$2" "$3" "$4" ;;
    -h|--help)  usage ;;
    *)          usage; exit 2 ;;
esac
