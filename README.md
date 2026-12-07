# CMO fork automation — PegaProx

This branch (`cmo/automation`) holds **only** the tooling that keeps our fork
of [PegaProx](https://github.com/PegaProx/project-pegaprox) in sync with
upstream releases. It carries no application code on purpose: it can never
conflict with an upstream release, and the integration branch stays exactly
"upstream release + our patches".

## Quick Start

From a clone of the fork, with `cmo/automation` checked out:

```bash
git clone git@github.com:CMO-Internet-Dienstleistungen-GmbH/project-pegaprox.git
cd project-pegaprox
git checkout cmo/automation

# Is there a new upstream release we have no tag for?
./scripts/run.sh check          # exit 0 = nothing to do, 10 = sync needed,
                                # 11 = a published build waits for its tag

# Rebuild locally and have the fork's CI test it — branch and tag stay local
./scripts/run.sh sync

# Same, but push the branch and the new tag once CI is green
./scripts/run.sh publish

# Set the tag a publish could not push (the cloud routine may not push tags)
./scripts/run.sh tag --dry-run  # show it
./scripts/run.sh tag            # set and push it

# Ask the fork what is actually published right now
./scripts/run.sh verify
```

Needs `git`, `python3` (with PyYAML), `curl`, and `node`/`npm` for the
frontend bundle. No GitHub token and no API access: releases are discovered
with `git ls-remote`, which works wherever a clone works — sandboxed runners
answer 403 for `api.github.com` on repositories they have not attached.
Pushing uses whatever credentials git is configured with.

## What it produces

| ref | meaning |
|---|---|
| `cmo/main` | current integration state. **Rebuilt and force-pushed** on every sync — never merge into it. |
| `v<release>-cmo.<n>` | immutable tag, e.g. `v1.0.2-cmo.1`. This is what you deploy and roll back to. |

`<n>` counts up within one upstream release: `v1.0.2-cmo.2` means the same
upstream release with a changed patch set (a fix added, reworked, or dropped).

## How a sync works

1. Find the highest upstream release tag with `git ls-remote` (`vMAJOR.MINOR…`;
   anything with a suffix is ignored, so neither a release candidate nor our
   own `-cmo.n` tags can be mistaken for one).
2. Start a throwaway worktree at that release tag.
3. Replay every patch from `patches.yml` in order. For each one:
   - if the release already contains the work, drop it. `git cherry` compares
     patch-ids, so this holds even when the maintainer rebased our commits.
     The `upstream_pr` lookup adds the squash-merge case on top, and is
     skipped silently when the API is unreachable;
   - if a single commit is already contained, skip it;
   - if a conflict is limited to a **generated file** (`web/index.html`),
     regenerate it with `web/Dev/build.sh` and continue;
   - any other conflict stops the run and asks for a human;
   - squash the applied branch commits under that patch's stable
     `commit_message`; branch commit order never decides the subject.
4. Regenerate the artefacts once more and commit them if they changed.
5. Run the test suite in the fork's GitHub Actions — upstream's own
   `test.yml`, with two changes: it runs on every core of the runner
   (`pytest-xdist`, `-n auto`), and three jobs from `ci/ui-jobs.yml` run
   upstream's browser tests, which upstream's CI never runs. They run on the
   build and on the release side by side; a test that fails on the build is
   run three more times in both trees, and the gate fails only when it fails
   every time on the build and never on the release (`ci/ui-gate.sh`). The
   build goes to `cmo/ci`, the release plus those workflow changes to
   `cmo/ci-base`, and a standing draft PR between the two triggers the
   workflow on exactly the built tree. When a new release
   moves `cmo/ci-base`, the script closes that PR first and opens a new one
   after both pushes, because GitHub starts no run on a PR that was in
   conflict while its base moved. The script waits for the run and stops on
   red. The suite never runs on the machine doing the sync: upstream's tests
   assume Linux and fail on a workstation for reasons unrelated to the tree
   ([ADR 0001](docs/adr/0001-test-the-build-in-the-forks-ci.md)). Needs the
   `gh` CLI, logged in with push rights to the fork.
6. Compare the result against the newest existing tag. Identical tree → nothing
   to publish. Otherwise move `cmo/main` and create the next tag.
7. With `--push`: force-push the branch, push the tag.

**A tag is only ever created after a green CI run**, and the tag message
links that run. `--skip-tests` refuses
to run together with `--push`.

### When the tag cannot be pushed

The cloud routine runs in a sandbox that may push branches but not tags, and
the tag is what gets deployed and rolled back to, so setting it stays with a
maintainer. A publish there pushes `cmo/main` once CI is green, then fails to
push the tag. It removes the local tag again (so no revision number is
handed out that nobody can see) and ends with exit 11 and
`RESULT: awaiting-tag`.

Until the tag is set, `check`, `sync` and `publish` all stop with exit 11
instead of rebuilding: a rebuild would only run the same tree through CI a
second time. In a local clone, `./scripts/run.sh tag` then tags exactly the
commit `origin/cmo/main` points at. It refuses when that commit does not sit on
the latest release, has merge commits above it, or has no green CI run, and it
builds the tag message from the commit subjects and `patches.yml`, in the
same wording a publish uses.

## Where an internal request goes

A request from a colleague is classified before a line of code is written,
because the category decides what it costs us on *every* future release:

| Category | Route | Cost per upstream release |
|---|---|---|
| **A — configuration** | config/ENV/theme, no code | none |
| **B — bug** | issue upstream, PR against `Testing`, entry here with `upstream_pr` | temporary — drops itself |
| **C — generic feature** | build it here **and** offer it upstream in parallel | temporary; rework if upstream builds it differently |
| **D — CMO-specific** | stays in the fork for good, `kind: internal` | permanent |

C is deliberately not "wait for upstream to agree first": being blocked for
weeks on a discussion costs more than the occasional rework. Keep such a patch
small and additive so that rework stays cheap.

The chain ends at the tag:

```
request -> issue in the fork -> triage A/B/C/D + priority
        -> branch + entry in patches.yml
        -> sync builds v<upstream>-cmo.<n>, tests green, tag pushed
        -> notification: a new version is ready to test
```

What happens after that — testing it, rolling it out, moving
`pegaprox_install_version` — belongs to the IaC repository, not here.

### The first step runs by itself

Opening an issue starts an automation, and so does every comment on one. It
reads the whole thread, looks for whether the thing already exists — in the
other issues, in the code, in `patches.yml` — classifies it A/B/C/D, says how
urgent it is, and leaves either a rough plan or up to three questions as a
comment, in German.

| Label | What it means |
|---|---|
| `triage/A-config` … `triage/D-internal` | the category; exactly one is ever set |
| `prio/blocker` | someone cannot work |
| `prio/hoch` | painful daily, or a workaround that costs real time |
| `prio/mittel` | wanted, has a workaround |
| `prio/niedrig` | nice to have |
| `needs-info` | a question is open, waiting on the requester |
| `needs-review` | a human has to decide |
| `triaged` | classified, the plan is in the thread |

**It classifies; it never builds.** No code, no diff, no branch, no commit, no
pull request, no estimate in hours — in any round, however often it is asked. A
sketch of what would have to happen is the answer; a solution is not.

**Every comment gets read.** There is no round limit: if a colleague writes,
that is processed. What keeps it from talking to itself is not a counter but
the rule that nothing is written unless it differs from what is already there —
a comment that adds nothing gets no reply, and labels that already fit are not
rewritten.

**It writes nothing itself.** The classification comes back as data, and the
workflow around it posts the comment and sets the labels. The run has no
credentials at all, so there is nothing to authenticate with even if it tried —
which is what makes it safe to point a language model at text other people
wrote. It also never closes an issue and never applies `duplicate` or
`wontfix`: a colleague's request does not get dismissed by an automation.

The run works on a throwaway checkout of this repository that is deleted when it
ends. It may read and search and run read-only commands; the file tools are
confined to that directory by the CLI itself.

A smaller self-hosted model was considered for the first pass and deferred: the
run does multi-step work — grep the code, read `patches.yml`, compare a patch
against a release tag — and has to recognise a prompt injection in text other
people wrote. What a small model could take over is the narrow part — category
plus reasoning as JSON against a schema, with a schema violation escalating —
but that drops the "does it already exist?" check, which is the most useful
thing it does. Worth revisiting once the volume justifies running and watching
another service.

Writing an issue requires being a collaborator on the fork: the repository is
public and interaction is limited to `collaborators_only`, so a colleague needs
`pull` access once, and nobody else can file anything.

## Adding, changing or retiring a patch

Everything lives in [`patches.yml`](patches.yml) — the scripts hardcode
nothing. What a patch has to look like to survive future releases is in
[`CLAUDE.md`](CLAUDE.md), not here.


```yaml
patches:
  - name: some-fix
    branch: fix/some-fix        # branch in the fork holding the commits
    base: Testing               # upstream branch it was built on
    kind: fix                   # fix | feature | internal   (default: fix)
    upstream_pr: 812            # drops the patch automatically once merged
    requested_by: 12            # issue in the fork; for internal patches
    summary: one line for the tag message
    commit_message: 'fix(web): describe the patch as a whole'
```

`kind` is the promise the entry makes. `fix` and `feature` are meant to end up
upstream and disappear from this file; `internal` is the opposite — it stays in
the fork, so neither drop heuristic may touch it, and a branch with no commits
is an error rather than a silent skip. An unknown value stops the run: a typo
must not quietly turn a permanent patch back into a droppable one.

The commits taken are `merge-base(<release tag>, origin/<branch>)..<branch>` —
measured against the release being built, never against an upstream branch. An
upstream branch moves: when the maintainer took one of our commits into
`Testing`, the set measured from `upstream/Testing` went empty and the patch
was skipped as "done" while the release did not contain the fix. A tag cannot
move, so a rebuild asks the same question and gets the same answer.

A branch that sits on the release needs nothing further: everything above the
tag is that patch by construction. One that does not also reaches the commits
upstream made in between, and squashing those in under the patch's name would
put unreviewed upstream work into the fork wearing our label. So the run asks
of every commit it is about to take whether upstream already has it — against
`main`, `Testing`, and whatever `base` names — and stops, listing them, if any
does. Rebase the branch onto the release tag, which is what a release does to
every patch branch anyway.

Asking only about `base` would miss the case this exists for: when the
maintainer merges our pull request without rebasing it, our commit keeps its
sha and appears in `Testing` while `base` may say `main`. That also means our
own commit is caught by this check once upstream has taken it, and the answer
is the same — the rebase gives it a new identity, upstream's commits drop out
of the range, and what remains is the patch.

`commit_message` is the stable subject of the patch's one squash commit on
`cmo/main`. It follows `<type>(<area>): <what changed>` and describes the whole
patch, not whichever branch commit happens to come first or last. Keep it
unchanged across rebuilds. Change it only when the patch scope changed or the
existing subject is materially wrong, and explain that reason in the
`cmo/automation` commit body.

When a fix lands upstream, you do not have to do anything: the next sync sees
the merged PR and drops it. Deleting the entry afterwards keeps the file tidy.

In practice the `upstream_pr` lookup is the one that fires. The patch-id check
(`git cherry`) only recognises our commits when they were taken *as they are* —
and so far the maintainer has reimplemented every one of our fixes in a revised
form, which gives them a different patch-id. So keep `upstream_pr` filled in:
without it, a patch that is long since fixed upstream will be replayed until
someone notices by hand.

## Triggering it

The work splits in two on purpose:

| half | what it does | cost |
|---|---|---|
| **notice** — `scripts/watch-upstream.sh` | compares the highest upstream release tag against the last one seen; fires a webhook when it changed | a `git ls-remote` — run it every 15 minutes if you like |
| **act** — the Claude Code routine | rebuilds, replays, tests, tags, and judges anything that went wrong | one cloud session, only when there really is a new release |

Nothing polls GitHub with a language model. `watch-upstream.sh` is a string
comparison; the routine only starts when that comparison changed.

### The watcher

```bash
WEBHOOK_URL='https://…' ./scripts/watch-upstream.sh          # cron / systemd timer
./scripts/watch-upstream.sh --dry-run                        # see what it would do
```

The first run only records the current release — setting it up never triggers
a rebuild of something that is already built. State goes to
`~/.local/state/pegaprox-upstream-release`; the webhook URL comes from the
environment and must stay out of the repository and out of `ps` (it is a
capability: whoever holds it can start the routine).

If a webhook call fails, the state is **not** advanced, so the next tick
retries instead of losing the release.

### With n8n (or any workflow engine)

The same thing without a host to maintain, and without touching an AI node —
three nodes:

1. **Schedule Trigger** — every 15 minutes.
2. **RSS Read** — `https://github.com/PegaProx/project-pegaprox/releases.atom`
   (public, no token, no API rate limit).
3. **Remove Duplicates** — in "keep items seen in previous executions" mode,
   keyed on the item `id`. This is n8n's own state; no code node needed.
4. **HTTP Request** — POST to the routine's webhook URL. Store it as an n8n
   credential, not inline in the node.

Whatever fires the webhook, the routine does the rest.

### The routine itself

Its prompt lives in [`routine-prompt.md`](routine-prompt.md) — that file is the
source of truth for what the routine is told to do; edit it there and update
the routine. A slow cron on the routine (weekly) is worth keeping as a safety
net in case the watcher host is down when a release lands.

**GitHub Actions is deliberately not used as the watcher.** Minutes are billed
per organization and simply stop when the allowance is used up — a watcher that
quietly dies is worse than no watcher. The test gate of a sync does run there
(see *How a sync works*), but it is started by the sync and fails loudly when
no run appears, so it cannot die quietly.
