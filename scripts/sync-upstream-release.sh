#!/usr/bin/env bash
#
# Rebuild the CMO integration branch on top of the current upstream release.
#
# Takes the latest upstream RELEASE tag, replays the patches listed in
# patches.yml on top of it, regenerates the build artefacts, has the fork's CI
# run the test suite on the result, and — only when everything is green — moves
# the integration branch and publishes an immutable tag.
#
# The branch is rebuilt, never merged into: it is force-pushed by design and
# the tags (v<release>-cmo.<n>) are the stable references.
#
# See README.md for the quick start.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$SCRIPT_DIR/lib.sh"

CONFIG_FILE="${SYNC_CONFIG:-$REPO_ROOT/patches.yml}"
# How often the CI is asked for the run, and how long it may take to appear.
CI_POLL_SECONDS=20
CI_APPEAR_TIMEOUT_SECONDS=600
DO_PUSH=0
CHECK_ONLY=0
SKIP_TESTS=0
KEEP_WORKTREE=0
WORKTREE=""

usage() {
    cat <<'EOF'
Usage: sync-upstream-release.sh [options]

Rebuilds the integration branch on the latest upstream release and, with
--push, publishes it as a branch update plus an immutable tag.

Options:
  --check         Only report whether a sync is needed (no build, no tests).
                  Exit 0 = up to date, 10 = work to do, >1 = error.
  --push          Publish the result: force-push the integration branch and
                  push the new tag. Without it the branch and tag stay local;
                  only the CI branches are pushed, so the suite can run.
  --skip-tests    Build but do not run the test suite. Refuses to combine
                  with --push: an unverified tag is exactly what we avoid.
  --config PATH   Config file (default: patches.yml next to this script's repo
                  root, override with SYNC_CONFIG).
  --keep          Leave the temporary worktree behind for inspection.
  -h, --help      This text.

Environment:
  GITHUB_TOKEN    Optional. Only lifts the anonymous GitHub API rate limit;
                  pushing uses whatever credentials git is configured with.
                  The CI gate uses the gh CLI and its own login.

Exit codes:
  0   done (or already up to date)
  10  --check: a sync is needed
  11  the integration branch was published but its tag is missing: a
      maintainer runs `run.sh tag`. Nothing is rebuilt until then.
  1   error — conflict that is not a generated file, red CI, missing tools
EOF
}

cleanup() {
    if [ -n "$WORKTREE" ] && [ "$KEEP_WORKTREE" -eq 0 ] && [ -d "$WORKTREE" ]; then
        git -C "$REPO_ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
        git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

while [ $# -gt 0 ]; do
    case "$1" in
        --check)      CHECK_ONLY=1 ;;
        --push)       DO_PUSH=1 ;;
        --skip-tests) SKIP_TESTS=1 ;;
        --keep)       KEEP_WORKTREE=1 ;;
        --config)     shift; CONFIG_FILE="${1:-}" ;;
        -h|--help)    usage; exit 0 ;;
        *)            usage >&2; die "unknown argument: $1" ;;
    esac
    shift
done

[ -f "$CONFIG_FILE" ] || die "config not found: $CONFIG_FILE"
[ "$SKIP_TESTS" -eq 1 ] && [ "$DO_PUSH" -eq 1 ] && die "--skip-tests cannot be combined with --push"

require_cmd git python3 curl
python3 -c 'import yaml' 2>/dev/null || die "python3 needs PyYAML (pip install pyyaml)"

UPSTREAM_REPO="$(cfg upstream.repo)"
UPSTREAM_URL="$(cfg upstream.url)"
FORK_REMOTE="$(cfg fork.remote)"
INTEGRATION_BRANCH="$(cfg fork.integration_branch)"
TAG_SUFFIX="$(cfg fork.tag_suffix)"
CI_WORKFLOW="$(cfg verify.ci.workflow)"
CI_BRANCH="$(cfg verify.ci.branch)"
CI_BASE_BRANCH="$(cfg verify.ci.base_branch)"

# ---------------------------------------------------------------- discovery

info "fetching $FORK_REMOTE and upstream"
git -C "$REPO_ROOT" remote get-url upstream >/dev/null 2>&1 \
    || git -C "$REPO_ROOT" remote add upstream "$UPSTREAM_URL"
git -C "$REPO_ROOT" fetch --quiet --tags "$FORK_REMOTE"
git -C "$REPO_ROOT" fetch --quiet --tags upstream

RELEASE_TAG="$(latest_release_tag "$UPSTREAM_URL")"
[ -n "$RELEASE_TAG" ] || die "could not determine the latest upstream release"
git -C "$REPO_ROOT" rev-parse --verify --quiet "refs/tags/$RELEASE_TAG^{commit}" >/dev/null \
    || die "upstream release tag $RELEASE_TAG is not in this clone after fetch"
RELEASE_SHA="$(git -C "$REPO_ROOT" rev-parse "refs/tags/$RELEASE_TAG^{commit}")"
ok "latest upstream release: $RELEASE_TAG ($(git -C "$REPO_ROOT" log -1 --format=%h "$RELEASE_SHA"))"

# Highest existing -<suffix>.<n> tag for this release, if any.
PREV_TAG="$(git -C "$REPO_ROOT" tag --list "${RELEASE_TAG}-${TAG_SUFFIX}.*" \
            | sed "s/.*-${TAG_SUFFIX}\.//" | sort -n | tail -1)"
if [ -n "$PREV_TAG" ]; then
    PREV_N="$PREV_TAG"
    PREV_TAG="${RELEASE_TAG}-${TAG_SUFFIX}.${PREV_N}"
    ok "existing tag for this release: $PREV_TAG"
else
    PREV_N=0
    ok "no tag for this release yet"
fi

# A publish that could push the branch but not the tag leaves a tested build
# with no tag on it. Rebuilding now would only run the same tree through CI
# again, and a new tag number would be handed out over one nobody has set yet.
if awaiting_tag "$FORK_REMOTE" "$INTEGRATION_BRANCH" "$TAG_SUFFIX" "$RELEASE_SHA"; then
    pending="$(git -C "$REPO_ROOT" rev-parse --short "refs/remotes/$FORK_REMOTE/$INTEGRATION_BRANCH")"
    warn "$FORK_REMOTE/$INTEGRATION_BRANCH ($pending) is published on $RELEASE_TAG but has no tag yet"
    log "     Set it from a local clone: ./scripts/run.sh tag"
    log "RESULT: awaiting-tag release=$RELEASE_TAG commit=$pending"
    exit 11
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$PREV_N" -eq 0 ]; then
        log "RESULT: sync-needed release=$RELEASE_TAG reason=no-tag-for-release"
        exit 10
    fi
    log "RESULT: maybe-up-to-date release=$RELEASE_TAG tag=$PREV_TAG"
    log "(a full run still rebuilds and compares trees — patches may have changed)"
    exit 0
fi

# The branch is moved with `git branch --force`, which git refuses while the
# branch is checked out anywhere. Without this the run does the whole build and
# the test suite first and only then dies on a bare git message that says
# nothing about what to do -- so ask now, while it is still cheap.
if git -C "$REPO_ROOT" worktree list --porcelain \
   | grep -qx "branch refs/heads/$INTEGRATION_BRANCH"; then
    die "$INTEGRATION_BRANCH is checked out in a worktree, so it cannot be rebuilt.
     Switch that worktree away from it first (git checkout --detach)."
fi

# ------------------------------------------------------------------- build

WORKTREE="$(mktemp -d "${TMPDIR:-/tmp}/pegaprox-sync.XXXXXX")"
rmdir "$WORKTREE"
info "building in $WORKTREE"
git -C "$REPO_ROOT" -c advice.detachedHead=false worktree add --quiet --detach "$WORKTREE" "$RELEASE_SHA"

# Plain counters and newline-separated lists: an empty array under `set -u` is
# a portability minefield (bash 3.2 treats it as unset), and these only ever
# feed the report and the tag message.
N_APPLIED=0
N_SKIPPED=0
APPLIED_LIST=""
SKIPPED_LIST=""

apply_commit() {   # apply_commit <sha> <patch-name>
    local sha="$1" name="$2" conflicts unresolved=0 path rebuild

    if git -C "$WORKTREE" cherry-pick --quiet "$sha" >/dev/null 2>&1; then
        return 0
    fi

    conflicts="$(git -C "$WORKTREE" diff --name-only --diff-filter=U)"

    # No conflict and nothing staged: the change is already in the release.
    if [ -z "$conflicts" ] && git -C "$WORKTREE" diff --cached --quiet; then
        git -C "$WORKTREE" cherry-pick --skip >/dev/null 2>&1 || true
        warn "  $name: $(git -C "$REPO_ROOT" log -1 --format=%h "$sha") already in the release, skipped"
        return 0
    fi

    # Conflicts only in generated files are resolved by regenerating them.
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        local known=0
        while IFS=$'\x1f' read -r gpath _; do
            # shellcheck disable=SC2053  # gpath is a glob on purpose (web/i18n/*.json)
            [[ "$path" == $gpath ]] && known=1
        done < <(cfg_generated)
        [ "$known" -eq 1 ] || { warn "  conflict in $path (not a generated file)"; unresolved=1; }
    done <<< "$conflicts"

    if [ "$unresolved" -eq 1 ]; then
        git -C "$WORKTREE" cherry-pick --abort >/dev/null 2>&1 || true
        die "$name: conflict needs a human — $(echo "$conflicts" | tr '\n' ' ')"
    fi

    local gpath hits hit
    while IFS=$'\x1f' read -r gpath rebuild; do
        [ -n "$gpath" ] || continue
        hits=()
        while IFS= read -r hit; do
            # shellcheck disable=SC2053  # gpath is a glob on purpose (web/i18n/*.json)
            [ -n "$hit" ] && [[ "$hit" == $gpath ]] && hits+=("$hit")
        done <<< "$conflicts"
        [ "${#hits[@]}" -gt 0 ] || continue
        git -C "$WORKTREE" checkout --theirs -- "${hits[@]}" 2>/dev/null || true
        ( cd "$WORKTREE" && bash "$rebuild" >/dev/null 2>&1 ) \
            || die "$name: regenerating $gpath via $rebuild failed"
        git -C "$WORKTREE" add -- "${hits[@]}"
    done < <(cfg_generated)

    GIT_EDITOR=true git -C "$WORKTREE" cherry-pick --continue >/dev/null 2>&1 \
        || die "$name: could not continue after regenerating the artefacts"
    return 0
}

validate_commit_message() {
    local name="$1" message="$2"
    [ -n "$message" ] || die "$name: commit_message is required"
    [[ "$message" =~ ^[a-z][a-z0-9-]*\([a-z0-9][a-z0-9-]*\):\ .+ ]] \
        || die "$name: commit_message must match <type>(<area>): <what changed>"
    [[ "$message" != *. ]] || die "$name: commit_message must not end with a full stop"
}

while IFS=$'\x1f' read -r name branch base pr summary kind requested_by commit_message; do
    [ -n "$name" ] || continue
    case "$kind" in
        fix|feature|internal) ;;
        *) die "$name: unknown kind '$kind' (expected fix, feature or internal)" ;;
    esac
    validate_commit_message "$name" "$commit_message"
    if [ "$kind" = internal ]; then
        info "patch: $name — $summary [internal${requested_by:+, requested by $requested_by}]"
    else
        info "patch: $name — $summary"
    fi

    if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "$FORK_REMOTE/$branch" >/dev/null; then
        die "$name: branch $FORK_REMOTE/$branch not found"
    fi
    # The patch is measured against the release tag we are building on, never
    # against an upstream branch. A branch keeps moving under us: once the
    # maintainer took one of our commits into `Testing`, the set computed from
    # `upstream/Testing` went empty and the patch was skipped as "done" while
    # the release it was being built onto did not contain the fix at all. A tag
    # cannot move, so the same question gets the same answer on every rebuild.
    merge_base="$(git -C "$REPO_ROOT" merge-base "$RELEASE_SHA" "$FORK_REMOTE/$branch")" \
        || die "$name: no merge base between $RELEASE_TAG and $FORK_REMOTE/$branch"

    commits="$(git -C "$REPO_ROOT" rev-list --reverse "$merge_base..$FORK_REMOTE/$branch")"
    if [ -z "$commits" ] && [ "$kind" = internal ]; then
        # An internal patch is meant to stay forever. Empty means the branch is
        # wrong, not that the work is done -- dropping it silently would remove
        # a feature from the fork and nobody would notice until it was missed.
        die "$name: internal patch has no commits beyond $RELEASE_TAG — check the branch"
    fi
    if [ -z "$commits" ]; then
        # The branch is an ancestor of the release: the work is in there. Said
        # as a warning rather than a success, because a branch that was reset
        # or force-pushed onto an upstream commit looks exactly like this, and
        # a patch leaving the fork should never do so on a green line.
        warn "  $branch is contained in $RELEASE_TAG — dropped (check the branch if that is a surprise)"
        SKIPPED_LIST="${SKIPPED_LIST}${name} (contained in ${RELEASE_TAG})"$'\n'
        N_SKIPPED=$((N_SKIPPED + 1))
        continue
    fi

    # A branch that sits on the release needs no check: everything above the
    # tag is this patch by construction. One that does not also reaches the
    # commits upstream made in between, and squashing those onto cmo/main under
    # the patch's name would put unreviewed upstream work into the fork wearing
    # our label -- which is how a tenants feature and two security commits came
    # within one run of being labelled as our snapshot-toast fix.
    #
    # Reachability from either upstream branch is the test, not from the one
    # `base` names: when the maintainer merges our pull request without
    # rebasing, our commit keeps its sha and lands in `Testing` while `base`
    # may well say `main`. Asking only about `base` would look straight past
    # the case this exists for.
    #
    # Our own commit, once taken upstream that way, is caught here too, and
    # the answer is the same one the message gives: rebase onto the release.
    # That gives the commit a new identity, upstream's own commits fall out of
    # the range, and what is left is the patch.
    if [ "$merge_base" != "$RELEASE_SHA" ]; then
        # The release lives on `main` and work is staged in `Testing`, so those
        # two answer the question for every patch; `base` is added for the case
        # where an entry names a third branch, and is validated by being asked.
        upstream_refs="upstream/main upstream/Testing"
        case " $upstream_refs " in
            *" upstream/$base "*) ;;
            *) upstream_refs="$upstream_refs upstream/$base" ;;
        esac
        for ref in $upstream_refs; do
            git -C "$REPO_ROOT" rev-parse --verify --quiet "$ref" >/dev/null \
                || die "$name: $ref is missing — fetch upstream, or fix this entry's base"
        done
        foreign=""
        while read -r sha; do
            [ -n "$sha" ] || continue
            for ref in $upstream_refs; do
                if git -C "$REPO_ROOT" merge-base --is-ancestor "$sha" "$ref"; then
                    foreign="${foreign}$(git -C "$REPO_ROOT" log -1 --format='    %h %s' "$sha")"$'\n'
                    break
                fi
            done
        done <<< "$commits"
        if [ -n "$foreign" ]; then
            die "$name: $branch reaches commits upstream already has. They are not this patch and must not be squashed into it under its name. Rebase $branch onto $RELEASE_TAG, then run again.
$foreign"
        fi
    fi

    # Has the release already got this work? `git cherry` compares patch-ids,
    # so it recognises our commits even when the maintainer rebased them. This
    # is the reliable signal and needs no network; the PR lookup below only
    # adds the squash-merge case, which patch-ids cannot see.
    if [ "$kind" != internal ] \
        && [ -z "$(git -C "$REPO_ROOT" cherry "$RELEASE_SHA" "$FORK_REMOTE/$branch" "$merge_base" | grep '^+' || true)" ]; then
        ok "  every commit is already in $RELEASE_TAG — dropping this patch"
        SKIPPED_LIST="${SKIPPED_LIST}${name} (already contained in ${RELEASE_TAG})"$'\n'
        N_SKIPPED=$((N_SKIPPED + 1))
        continue
    fi

    if [ -n "$pr" ] && [ "$kind" != internal ]; then
        merged="$(pr_merged "$UPSTREAM_REPO" "$pr")"
        case "$merged" in
            true)
                ok "  upstream PR #$pr is merged — dropping this patch from the set"
                SKIPPED_LIST="${SKIPPED_LIST}${name} (PR #${pr} merged upstream)"$'\n'
                N_SKIPPED=$((N_SKIPPED + 1))
                continue ;;
            unknown)
                warn "  PR #$pr status unavailable (API unreachable) — relying on patch-ids" ;;
        esac
    fi

    # Applied one at a time so a conflict is reported against the commit that
    # caused it, then squashed: the integration branch carries one commit per
    # patch, never a branch's development history. Rebuilding it is what makes
    # `git log cmo/main` readable as "upstream, plus these deltas".
    before="$(git -C "$WORKTREE" rev-parse HEAD)"
    n=0
    while IFS= read -r sha; do
        [ -n "$sha" ] || continue
        apply_commit "$sha" "$name"
        n=$((n + 1))
    done <<< "$commits"

    if [ "$(git -C "$WORKTREE" rev-parse HEAD)" = "$before" ]; then
        # Every commit turned out to be in the release already.
        ok "  nothing left to apply — all $n commit(s) already in $RELEASE_TAG"
    else
        landed="$(git -C "$WORKTREE" rev-list --count "$before..HEAD")"
        subject="$commit_message"
        git -C "$WORKTREE" reset --quiet --soft "$before"
        if [ "$landed" -gt 1 ]; then
            git -C "$WORKTREE" commit --quiet \
                -m "$subject" \
                -m "Squashed from $branch ($landed commits):" \
                -m "$(git -C "$REPO_ROOT" log --format='  %s' --reverse "$merge_base..$FORK_REMOTE/$branch")"
        else
            git -C "$WORKTREE" commit --quiet -m "$subject" \
                -m "From $branch."
        fi
        ok "  applied $n commit(s) as one ($subject)"
    fi
    if [ "$kind" = internal ]; then
        APPLIED_LIST="${APPLIED_LIST}${name}: ${summary} [internal — stays in the fork]"$'\n'
    else
        APPLIED_LIST="${APPLIED_LIST}${name}: ${summary}"$'\n'
    fi
    N_APPLIED=$((N_APPLIED + 1))
done < <(cfg_patches)

# Artefacts are regenerated once more at the end: later patches may have
# touched sources after an earlier conflict was resolved by a rebuild.
while IFS=$'\x1f' read -r path rebuild; do
    [ -n "$path" ] || continue
    info "regenerating $path"
    ( cd "$WORKTREE" && bash "$rebuild" >/dev/null 2>&1 ) || die "$rebuild failed"
done < <(cfg_generated)

if ! git -C "$WORKTREE" diff --quiet; then
    info "artefacts changed after the final rebuild — committing"
    git -C "$WORKTREE" add -A
    git -C "$WORKTREE" commit --quiet -m "build: regenerate artefacts for the backported fixes

Generated from the sources on top of $RELEASE_TAG; the upstream bundle is
built from a different tree, so it differs after the cherry-picks."
fi

BUILT_SHA="$(git -C "$WORKTREE" rev-parse HEAD)"
BUILT_TREE="$(git -C "$WORKTREE" rev-parse 'HEAD^{tree}')"
ok "built $(git -C "$WORKTREE" log -1 --format=%h) on $RELEASE_TAG"

# ------------------------------------------------------------------ verify

if [ "$SKIP_TESTS" -eq 0 ]; then
    [ -n "$CI_WORKFLOW" ] && [ -n "$CI_BRANCH" ] && [ -n "$CI_BASE_BRANCH" ] \
        || die "verify.ci in $CONFIG_FILE needs workflow, branch and base_branch"
    require_cmd gh
    FORK_SLUG="$(git -C "$REPO_ROOT" remote get-url "$FORK_REMOTE" \
                 | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')"

    # The base carries the release, the head the build on top of it. GitHub
    # tests the merge of the two, and because the build descends from the
    # release that merge has exactly the built tree -- so the run judges what
    # gets tagged, not an approximation of it. Base first: a head pushed onto
    # an old base would start a run on the wrong merge.
    #
    # The one exception is the fork's CI itself: the base may carry a single
    # commit on top of the release that spreads the suite over the runner's
    # cores and adds the browser jobs (ci_parallel_base). The merge is then the
    # built tree plus test.yml and .github/fork-ci/, and nothing the tag contains.
    info "running the test suite in the fork's CI ($CI_WORKFLOW, $CI_BRANCH -> $CI_BASE_BRANCH)"
    CI_BASE_SHA="$(ci_parallel_base "$RELEASE_SHA" ".github/workflows/$CI_WORKFLOW")"

    # One standing draft PR between the two branches is what makes upstream's
    # pull_request trigger fire on every push. It is never merged; the branches
    # cannot be deleted (ruleset), so they are reused instead of piling up.
    # REST only: `gh pr list/create` go through GraphQL, which the sandbox the
    # routine runs in answers with 403.
    fork_owner="${FORK_SLUG%%/*}"
    ci_pr="$(gh api --method GET "repos/$FORK_SLUG/pulls" -f state=open -f head="$fork_owner:$CI_BRANCH" \
             -f base="$CI_BASE_BRANCH" --jq '.[0].number // empty')"

    # Except when the base moves to a new release. Between the base push and the
    # head push the old build sits on the new release, which it does not merge
    # onto, and the PR never recovers from that moment: for v1.5.1 neither of
    # two later pushes to the head started a run, although both merged cleanly,
    # while a freshly opened PR on the same commits started one at once. So the
    # standing PR is closed before the base moves and a new one opened after
    # the head followed. A closed PR cannot be reopened once its head was
    # force-pushed, hence a new one rather than the old one again.
    live_base="$(gh api "repos/$FORK_SLUG/branches/$CI_BASE_BRANCH" --jq '.commit.sha' 2>/dev/null)" \
        || live_base=""
    if [ -n "$ci_pr" ] && [ "$live_base" != "$CI_BASE_SHA" ]; then
        info "$CI_BASE_BRANCH moves to a new release -- replacing CI pull request #$ci_pr"
        gh api -X PATCH "repos/$FORK_SLUG/pulls/$ci_pr" -f state=closed >/dev/null \
            || die "could not close the CI pull request #$ci_pr before moving $CI_BASE_BRANCH"
        ci_pr=""
    fi

    git -C "$REPO_ROOT" push --quiet --force-with-lease="$CI_BASE_BRANCH" \
        "$FORK_REMOTE" "$CI_BASE_SHA:refs/heads/$CI_BASE_BRANCH"
    git -C "$REPO_ROOT" push --quiet --force-with-lease="$CI_BRANCH" \
        "$FORK_REMOTE" "$BUILT_SHA:refs/heads/$CI_BRANCH"

    if [ -z "$ci_pr" ]; then
        gh api -X POST "repos/$FORK_SLUG/pulls" -F draft=true \
            -f head="$CI_BRANCH" -f base="$CI_BASE_BRANCH" \
            -f title="ci: test the rebuilt integration branch" \
            -f body="Standing draft PR used by scripts/sync-upstream-release.sh on cmo/automation: every rebuild is pushed to $CI_BRANCH so the test suite runs on it before a tag is published. Never merge it. The sync closes it and opens a new one whenever $CI_BASE_BRANCH moves to a new release." \
            >/dev/null || die "could not open the CI pull request $CI_BRANCH -> $CI_BASE_BRANCH"
    fi

    ci_run=""
    waited=0
    while [ -z "$ci_run" ]; do
        ci_run="$(gh run list -R "$FORK_SLUG" --workflow "$CI_WORKFLOW" --event pull_request \
                  --commit "$BUILT_SHA" --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
        [ -n "$ci_run" ] && break
        [ "$waited" -lt "$CI_APPEAR_TIMEOUT_SECONDS" ] \
            || die "no $CI_WORKFLOW run for $BUILT_SHA after ${CI_APPEAR_TIMEOUT_SECONDS}s — close the CI pull request $CI_BRANCH -> $CI_BASE_BRANCH and run the sync again; it opens a new one"
        sleep "$CI_POLL_SECONDS"
        waited=$((waited + CI_POLL_SECONDS))
    done
    CI_RUN_URL="https://github.com/$FORK_SLUG/actions/runs/$ci_run"
    ok "CI run started: $CI_RUN_URL"
    gh run watch -R "$FORK_SLUG" "$ci_run" --exit-status --interval 60 >/dev/null \
        || die "test suite failed in CI on the built tree — nothing published: $CI_RUN_URL"
    ok "test suite passed in CI"
else
    CI_RUN_URL=""
    warn "test suite skipped"
fi

# --------------------------------------------------------------- publish

if [ "$PREV_N" -gt 0 ]; then
    prev_tree="$(git -C "$REPO_ROOT" rev-parse "refs/tags/${PREV_TAG}^{tree}" 2>/dev/null || echo none)"
    if [ "$prev_tree" = "$BUILT_TREE" ]; then
        ok "result is identical to $PREV_TAG — no new revision needed"
        # Same tree is not the same thing as a consistent fork. The branch can
        # still point somewhere else -- someone pressing "Sync fork" in the
        # GitHub UI puts a merge commit on it -- and nothing else would ever
        # move it back, because a run that publishes no new tag used to stop
        # here. Heal it instead of reporting up-to-date over a drifted branch.
        prev_sha="$(git -C "$REPO_ROOT" rev-parse "refs/tags/${PREV_TAG}^{commit}")"
        if [ "$(git -C "$REPO_ROOT" rev-parse "$INTEGRATION_BRANCH" 2>/dev/null || echo none)" != "$prev_sha" ]; then
            warn "$INTEGRATION_BRANCH does not point at $PREV_TAG — moving it back"
            git -C "$REPO_ROOT" branch --force "$INTEGRATION_BRANCH" "$prev_sha"
        fi
        if [ "$DO_PUSH" -eq 1 ] \
           && [ "$(git -C "$REPO_ROOT" rev-parse "$FORK_REMOTE/$INTEGRATION_BRANCH" 2>/dev/null || echo none)" != "$prev_sha" ]; then
            warn "$FORK_REMOTE/$INTEGRATION_BRANCH differs — force-pushing it back to $PREV_TAG"
            git -C "$REPO_ROOT" push --force-with-lease "$FORK_REMOTE" "$INTEGRATION_BRANCH"
        fi
        # The tag is counted from local tags, so `sync` followed by `publish`
        # lands here with the revision already built but never pushed: the
        # branch would be healed onto a tag nobody else can see, and the run
        # would report it as the published one. What is deployed and rolled
        # back to is the tag, so ask the remote rather than assuming.
        if ! git -C "$REPO_ROOT" ls-remote --exit-code --tags "$FORK_REMOTE" "refs/tags/$PREV_TAG" >/dev/null 2>&1; then
            if [ "$DO_PUSH" -eq 1 ]; then
                warn "$PREV_TAG exists only locally — pushing it"
                git -C "$REPO_ROOT" push "$FORK_REMOTE" "$PREV_TAG"
            else
                warn "$PREV_TAG exists only locally — run publish to push it"
            fi
        fi
        log "RESULT: up-to-date release=$RELEASE_TAG tag=$PREV_TAG"
        exit 0
    fi
    warn "result differs from $PREV_TAG (patches changed) — publishing a new revision"
fi

NEW_N=$((PREV_N + 1))
NEW_TAG="${RELEASE_TAG}-${TAG_SUFFIX}.${NEW_N}"

tag_body="PegaProx ${RELEASE_TAG} + CMO fixes

Upstream release ${RELEASE_TAG} ($(git -C "$REPO_ROOT" log -1 --format=%h "$RELEASE_SHA")) with our not-yet-upstream fixes applied:

$(printf '%s' "$APPLIED_LIST" | sed '/^$/d; s/^/  - /')"
if [ "$N_SKIPPED" -gt 0 ]; then
    tag_body="$tag_body

Dropped from the patch set:

$(printf '%s' "$SKIPPED_LIST" | sed '/^$/d; s/^/  - /')"
fi
tag_body="$tag_body

Built by scripts/sync-upstream-release.sh; the test suite passed on this tree in CI:
${CI_RUN_URL}"

# Branch first, tag second. The other way round, anything that stops the branch
# from moving leaves a tag behind with no branch pointing at it -- and the next
# run then sees that tag, finds the same tree, and reports "up to date" over a
# fork that never got the commit.
git -C "$REPO_ROOT" branch --force "$INTEGRATION_BRANCH" "$BUILT_SHA"
git -C "$WORKTREE" tag -a "$NEW_TAG" -m "$tag_body" "$BUILT_SHA"
ok "local branch $INTEGRATION_BRANCH and tag $NEW_TAG created"

if [ "$DO_PUSH" -eq 1 ]; then
    info "publishing"
    git -C "$REPO_ROOT" push --force-with-lease "$FORK_REMOTE" "$INTEGRATION_BRANCH"
    if ! git -C "$REPO_ROOT" push "$FORK_REMOTE" "refs/tags/$NEW_TAG"; then
        # The branch is out and tested; only the tag is missing. That is the
        # normal end of a run in a sandbox that may not push tags, not an error:
        # the tag is set by a maintainer from what the remote has. The local
        # tag goes, so this clone does not count a revision nobody can see.
        git -C "$REPO_ROOT" tag -d "$NEW_TAG" >/dev/null
        warn "$INTEGRATION_BRANCH is pushed and tested, but the tag could not be pushed from here"
        log "     Set it from a local clone: ./scripts/run.sh tag"
        log "RESULT: awaiting-tag release=$RELEASE_TAG commit=$(git -C "$REPO_ROOT" rev-parse --short "$BUILT_SHA") ci=$CI_RUN_URL"
        exit 11
    fi
    ok "pushed $INTEGRATION_BRANCH and $NEW_TAG"
    log "RESULT: published release=$RELEASE_TAG tag=$NEW_TAG commit=$(git -C "$REPO_ROOT" rev-parse --short "$BUILT_SHA") applied=$N_APPLIED dropped=$N_SKIPPED"
else
    warn "not pushed (no --push) — branch and tag exist locally only"
    log "RESULT: built release=$RELEASE_TAG tag=$NEW_TAG commit=$(git -C "$REPO_ROOT" rev-parse --short "$BUILT_SHA") applied=$N_APPLIED dropped=$N_SKIPPED"
fi
