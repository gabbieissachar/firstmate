# Reconciling local-only patches against a moved upstream

Some projects carry commits that must never reach their public upstream (see that project's own policy for what counts and why).
`bin/fm-update.sh` / `bin/fm-fleet-sync.sh` are fast-forward-only by construction: they can never carry local-only commits into a checkout that has independently advanced past the point where local and upstream last agreed.
A divergence like that is reported and skipped, not resolved - this is expected, not a bug to file.

## Local-only patches (keep this table current)

| Patch | Commit(s) | Files | Trailer? | Reason |
|---|---|---|---|---|
| Deliver local-only work before landing (C1) | `1aa08b56` | `bin/fm-home-seed.sh`, `bin/fm-merge-local.sh`, `bin/fm-teardown.sh` | LOCAL PATCH | closes a silent data-loss window on secondmates |
| Per-home treehouse pool root | `e1dec575`, `7b31bfb8` | `bin/fm-spawn.sh`, `.agents/skills/stuck-crewmate-recovery/SKILL.md`, `bin/fm-treehouse-legacy-pool-report.sh` | none | multi-home-count bug, meaningless upstream |
| Home-local harness pin | `d0d5ac2d` | `bin/fm-harness.sh`, `bin/fm-control.sh`, `bin/fm-spawn.sh`, `docs/configuration.md`, `docs/agent-control.md` | none | keeps one secondmate on its own runtime across every respawn, and a home's own crews on it; since the 2026-11-01 merge it layers above upstream's per-mate `mate <id>:` lines in `config/secondmate-harness` (home pin, then mate line, then default line) and `fm-harness.sh secondmate|secondmate-model|secondmate-effort [<id> [<home>]]` takes the id and the home as two separate arguments; sits beside upstream's worker account pin (`config/claude-account`, `config/pi-account`), which pins the account, not the harness |
| Secondmate learnings seed and memory review | `feat(seed): give every seeded secondmate home its own learnings file` | `bin/fm-startup-memory-budget-lib.sh`, `bin/fm-home-seed.sh`, `bin/fm-remote-home-provision.sh`, `.agents/skills/stow/SKILL.md`, `.agents/skills/secondmate-provisioning/SKILL.md`, `docs/configuration.md`, `tests/fm-startup-memory-budget.test.sh` | LOCAL PATCH | context-rollover step H: each secondmate keeps a small learnings file that every roll's `/stow` pass reviews, moving task-scoped entries to task notes and holding project `AGENTS.md` candidates for the captain |
| On-demand token report | `feat(bin): add an on-demand Claude token report by home, role, task, and wake turn` | `bin/fm-token-report.sh`, `bin/fm-token-report.py`, `tests/fm-token-report.test.sh`, `docs/scripts.md`, `.agents/skills/operational-home-layout/SKILL.md` | none | operator-requested measurement of the weekly Claude limit on this machine; this home has no upstream publication role, so it stays local unless offered upstream later |
| Claude context gauge (rollover step B) | `feat(bin): add Claude context gauge` | `bin/fm-ctx-gauge.sh`, `bin/fm-spawn.sh`, `tests/fm-ctx-gauge.test.sh`, `docs/configuration.md`, `.agents/skills/operational-home-layout/SKILL.md` | none | read-only per-session context usage for the automatic context-rollover programme; the captain chose a local-only build with no upstream publication |
| Parked-wait wake gate (FW-37) | `fix(bin): wake parked waits only on change - the parked-wait wake gate (FW-37)` | `bin/fm-watch.sh`, `bin/fm-classify-lib.sh`, `tests/fm-watch-triage-pause.test.sh`, `tests/watch-triage-helpers.sh`, `docs/architecture.md`, `docs/configuration.md` | none | cuts supervisor wake turns for waits parked on the captain; hand-merged 2026-11-01 onto upstream's wedge-episode bookkeeping (the gate's two stale-terminal branches end the episode with `wedge_episode_end "$key" 0 1` where they used to `rm -f "$ssf"`); the gate never parks the token an expired unknown-alive bound leaves in `STALE_WAIT_DECLARATION`, so upstream's first-sight alarm still fires at expiry (`surface_nonterminal_stale`), complementary to upstream's `config/wedge-defer-*` and `config/open-decision-reminders` opt-ins; its tests moved into upstream's split `tests/fm-watch-triage-pause.test.sh`; local until the captain signs off the change set and the after-measurement confirms it, then a candidate for upstream |
| Context rollover check and guardrails (rollover steps C and F) | `feat(bin): add the context rollover check and guardrails` | `bin/fm-rollover.sh`, `bin/fm-watch.sh`, `bin/fm-secondmate-restart.sh`, `bin/fm-secondmate-restart-lib.sh`, `bin/fm-session-start.sh`, `bin/fm-ctx-gauge.sh`, `tests/fm-rollover.test.sh`, `docs/configuration.md`, `docs/scripts.md`, `.agents/skills/operational-home-layout/SKILL.md`, `.agents/skills/stuck-crewmate-recovery/SKILL.md`, `.agents/skills/agent-skill-trigger-index/SKILL.md` | none | automatic context rollover for Claude second mates, shipped dry-run until a proof run creates `config/rollover-live`; the captain chose a local-only build with no upstream publication |
| Context rollover for crewmates and scouts (rollover step E) | `feat(bin): extend the context rollover to crewmates and scouts` | `bin/fm-rollover.sh`, `bin/fm-ctx-gauge.sh`, `tests/fm-rollover-crew.test.sh`, `tests/fm-rollover.test.sh`, `docs/configuration.md`, `docs/scripts.md`, `docs/local-patch-reconciliation.md`, `.agents/skills/operational-home-layout/SKILL.md`, `.agents/skills/stuck-crewmate-recovery/SKILL.md`, `.agents/skills/agent-skill-trigger-index/SKILL.md` | none | automatic context rollover for Claude crewmates and scouts through `bin/fm-control.sh relaunch --note-file`, shipped dry-run until a proof run creates `config/rollover-crew-live`; the captain chose a local-only build with no upstream publication |
| Primary session rollover control (rollover step D) | `feat(bin): add the primary session's context rollover control` | `bin/fm-primary-control.sh`, `bin/fm-rollover.sh`, `tests/fm-primary-control.test.sh`, `tests/fm-rollover.test.sh`, `docs/configuration.md`, `docs/scripts.md`, `.agents/skills/operational-home-layout/SKILL.md` | none | lets the watcher type `/clear` into the captain's own Claude session after its pointer document and the governor charter's five compaction checks, under its own switch pair and shipped dry-run until a proof run creates `config/rollover-primary-live`; the captain chose a local-only build with no upstream publication |
| Identity-aware secondmate herdr placement and leader-label aliases | `feat(bin): add identity-aware secondmate herdr placement and leader-label aliases` | `bin/fm-leader-label-lib.sh`, `bin/fm-secondmate-liveness-lib.sh`, `bin/fm-spawn.sh`, `bin/fm-send.sh`, `bin/fm-watch.sh`, `bin/fm-bootstrap.sh`, `bin/backends/herdr.sh`, `tests/fm-secondmate-leader-identity.test.sh`, `docs/local-patch-reconciliation.md` | LOCAL PATCH | puts every persistent secondmate's herdr pane in the shared `leader-space` workspace under its leader label, adopts a live pane for the mate instead of spawning a duplicate after a restore, and lets `fm-send.sh` address a mate by its leader label; a local-only build with no upstream publication |
| Context rollover: stop and list background tasks | `feat(bin): let a session with background tasks roll by stopping and listing them` | `bin/fm-rollover.sh`, `bin/fm-primary-control.sh`, `bin/fm-secondmate-restart-lib.sh`, `bin/fm-secondmate-restart.sh`, `bin/fm-session-start.sh`, `tests/fm-rollover.test.sh`, `tests/fm-rollover-crew.test.sh`, `tests/fm-primary-control.test.sh`, `docs/configuration.md`, `docs/local-patch-reconciliation.md` | none | lets a session with background work roll by stopping and listing it under `## Restart list` instead of being skipped, with a structural entry-count check at the gate and a Stop-record freshness check for second mates and workers; the captain chose a local-only build with no upstream publication |
| Herdr visible-screen capture | `f7f1ae56`, `f53a13df` | `bin/backends/herdr.sh`, `bin/fm-watch.sh`, `bin/fm-pending-reply-lib.sh`, `bin/fm-supervise-daemon.sh`, `bin/fm-spawn.sh`, `bin/fm-task-inbox-lib.sh`, `bin/fm-remote-secondmate-control.sh`, `tests/fm-backend-herdr.test.sh`, `tests/fm-watch-triage.test.sh` | none | every live-screen read goes through `fm_backend_current_capture`, so a Herdr pane read is a viewport read instead of a 200-row scrollback floor; hand-merged 2026-11-01 onto upstream's `watcher_waited`/`watcher_capture` split, where `watcher_capture` now calls `fm_backend_current_capture`; the commit `f7f1ae56` carries the subject "wip, validation pending" and cannot be reworded without rewriting shared history |
| On-demand secondmate route | `376ef257` | `bin/fm-secondmate-liveness-lib.sh`, `bin/fm-watch.sh`, `bin/fm-bootstrap.sh`, `bin/fm-fleet-snapshot.sh`, `bin/fm-home-seed.sh`, `bin/fm-remote-home-seed.sh`, `bin/fm-secondmate-registry-lib.sh`, `.agents/skills/secondmate-provisioning/SKILL.md`, `docs/configuration.md`, `tests/fm-secondmate-liveness.test.sh`, `tests/fm-wake-queue.test.sh` | none | a route marked `on-demand` in `data/secondmates.md` runs only while its owner has it open, so a closed session is neither relaunched nor escalated; a local-only build with no upstream publication |
| Plainly fake canary values in the dispatch-resolve test | the commit titled `Merge upstream main (49dc31b2) into local main` | `tests/fm-dispatch-resolve.test.sh` | none | the pre-commit secret scan (CommitCat) flags upstream's three hex-shaped canary values (`SECRET`, `KC_OR_SECRET`, `EFFECTIVE_SECRET`) and refuses any commit that carries them; they are reworded to `fake-typesafe-canary-never-on-argv`, `fake-openrouter-canary-never-on-argv` and `fake-effective-canary-never-on-argv`, each still distinct and every assertion unchanged; reapply the three assignments on any merge that brings upstream's version of this file back, and never bypass the hook |
| Duration hints for local tests and an eleventh serial CI shard | the commit titled `test: give the local-only tests duration hints and an eleventh serial shard` | `bin/fm-test-run.sh`, `.github/workflows/ci.yml`, `docs/fm-test-portable-shards.md` | none | upstream's coverage guard refuses a serial lane with more than 15 percent unhinted scripts or a modeled shard above 1200000 ms; the nine local-only tests (`fm-ctx-gauge`, `fm-primary-control`, `fm-rollover`, `fm-rollover-crew`, `fm-secondmate-context`, `fm-secondmate-context-live-e2e`, `fm-secondmate-leader-identity`, `fm-token-report`, `fm-treehouse-pool-root`) carry provisional local hints and the lane gains a shard to hold them; on a later merge keep the hints and the shard count if upstream still packs ten shards, and drop them with the tests if a test leaves |
| Full-pool spawn message and pool table | `feat(bin): fail a spawn fast when the worker pool is full and list the copies that look freeable` | `bin/fm-pool.sh`, `bin/fm-pool-lib.sh`, `bin/fm-spawn.sh`, `bin/fm-teardown.sh`, `tests/fm-pool.test.sh`, `tests/pool-helpers.sh`, `tests/fm-spawn-pool-full.test.sh`, `tests/fm-pool-treehouse-live-e2e.test.sh`, `bin/fm-test-run.sh`, `docs/scripts.md`, `docs/architecture.md`, `docs/configuration.md`, `docs/fm-test-portable-shards.md`, `docs/local-patch-reconciliation.md`, `.agents/skills/stuck-crewmate-recovery/SKILL.md` | none | a spawn that finds the project's treehouse pool at `max_trees` stops within seconds instead of after 60 s, names the cause, and prints a table of the held copies with the freeable ones and their exact commands; `bin/fm-pool.sh status` prints the same table on demand and `bin/fm-teardown.sh <task> --check` is the read-only landed-work test it reuses; nothing is ever freed automatically; the captain chose a local-only build with no upstream publication, started after the upstream merge landed, and on a later merge keep `fm_pool_endpoint_present` as the single endpoint check that `spawn_slot_owner_is_live` also calls |
| Captain-driven crew mark | `feat(bin): mark crews the captain works with and bound the supervisors around them` | `bin/fm-driver.sh`, `bin/fm-driver-lib.sh`, `bin/fm-captain-typed.sh`, `bin/fm-wake-drain.sh`, `bin/fm-classify-lib.sh`, `bin/fm-watch.sh`, `bin/fm-rollover.sh`, `bin/fm-teardown.sh`, `bin/fm-spawn.sh`, `bin/fm-brief.sh`, `bin/fm-fleet-snapshot.sh`, `bin/fm-bearings-snapshot.sh`, `bin/fm-branch-prompt.sh`, `bin/fm-branch-dispatch.mjs`, `.pi/extensions/lib/fm-branch-dispatch.ts`, `.pi/extensions/fm-branch-supervision.ts`, `.agents/skills/bearings/SKILL.md`, `.agents/skills/ship-landing/SKILL.md`, `.agents/skills/scout-completion/SKILL.md`, `.agents/skills/stuck-crewmate-recovery/SKILL.md`, `bin/fm-test-run.sh`, `tests/fm-driver.test.sh`, `tests/fm-watch-triage.test.sh`, `tests/fm-watch-triage-pause.test.sh`, `tests/fm-rollover-crew.test.sh`, `tests/fm-teardown.test.sh`, `tests/fm-supervision-host-drain.test.sh`, `tests/fm-bearings-snapshot.test.sh`, `tests/fm-busy-adapter-wiring.test.sh`, `tests/fm-brief.test.sh`, `tests/fm-control-relaunch.test.sh`, `docs/configuration.md`, `docs/architecture.md`, `docs/scripts.md`, `docs/pi-supervision-branch.md`, `docs/fm-test-portable-shards.md`, `docs/local-patch-reconciliation.md` | none | a `driver=captain` line in the task record marks a crew the captain works with directly, so the drain, the supervision wake, the watcher, rollover, teardown and the Bearings digest stop standing between the captain and that crew; the watcher bound is two small predicates in `bin/fm-classify-lib.sh` (`crew_absorb_class`, `signal_crew_provably_working`) and three in `bin/fm-watch.sh` (the loop-top pause clear, `pause_state_class`, `handle_paused_stale`); the captain chose a local-only build with no upstream publication, to be reconsidered only after a trial and with the captain's consent |

Add a row here in the same commit whenever a patch is deliberately kept local-only, whether or not it also carries the `LOCAL PATCH, not upstream` trailer - the trailer alone has already missed real entries (this table's own third and fourth rows).

## Daily check (cheap, read-only, safe)

Compare against the real upstream, not against whatever `origin` is.
In an isolated home or a task worktree, `origin` is the captain's own clone (a local path), so its `origin/main` is a local branch and says nothing about upstream.
Resolve the upstream URL, read its tip once, and use that tip for every command below:

    up=$(git remote get-url origin)
    [ -d "$up" ] && up=$(git -C "$up" remote get-url origin)
    git fetch --no-tags --filter=blob:none "$up" main
    tip=$(git rev-parse FETCH_HEAD)

In the captain's own clone `origin` already is the upstream, so the same lines resolve to it unchanged.

    base=$(git merge-base main "$tip")
    comm -12 <(git diff --name-only "$base" main | sort) \
             <(git diff --name-only "$base" "$tip" | sort)

A non-empty result names files worth a closer look.
Additionally, using a single persisted cursor (last-seen upstream SHA), report how many new upstream commits landed since the last check and their one-line subjects - no grouping, no fit judgment, just visibility:

    git log --oneline "$(cat state/.upstream-reconcile-seen-sha)".."$tip"

Then advance the cursor to the current `$tip` regardless of whether anything merged.
On first run, with no cursor file, seed it to the current `git merge-base main "$tip"` (not to `$tip`), so the first check reports the real backlog once rather than silently swallowing it.

This tier stays silent unless it has something to say: a file-overlap hit, or a commit count worth mentioning.

## The actual reconciliation (requires human review - do not automate blindly)

Only in a checkout that shares the target repository's object store as a real git worktree:

    git fetch origin
    git merge origin/main

Resolve any conflict by preserving the *intent* of both sides.
Worked examples of what that reasoning looks like end to end: `data/upstream-reconcile-firstmate/report.md` and `data/resolve-spawn-launch-conflict/report.md`.

Over the commit range `<merge-base>..origin/main` computed before the merge, produce two evaluation sections, in this order and at these points:

1. **What changed and what it's about**, in plain terms.
   Read full commit bodies (not `--oneline`); upstream squash-merges each PR to one commit, so the body is usually already close to a PR description, often with `Refs #NNNN`.
   Group into a short paragraph per theme (2-4 sentences, "what shipped and why it matters"), naming the SHAs/PR numbers each theme rolls up so the raw commit set is never lost.
   Fall back to `gh pr view <number>` only for a commit whose subject carries no `(#NNNN)` and whose body is too terse to explain itself.
2. **Fit with local conventions.**
   Check, in order: (a) does the local-only-patch table above overlap any upstream-touched file - if so, read both sides' commits touching that file in full, the same depth as the worked examples; (b) does any local commit in this range carry the `LOCAL PATCH, not upstream` trailer over a touched file; (c) run `bin/fm-test-run.sh --all` against the merged result - a red suite is itself a semantic-conflict signal even with zero git conflict markers, exactly as it was for the dead gate-validator code in `data/resolve-spawn-launch-conflict/report.md` section 4.5.
   Any hit gets its own named subsection, never folded into general commentary, and blocks calling the merge routine until it is resolved with the same "preserve both intents" reasoning a literal conflict already requires.

### Where and when the evaluation is written

The task's own report, `data/<task-id>/report.md` in the supervising home, is the durable owner of the evaluation; a scratch or temporary file never counts.
Write section 1 and checks (a) and (b) of section 2 to that report as soon as conflicts are resolved, before starting the test suite, because the suite takes hours and the evaluation must survive a lost session.
Record check (c) afterwards as its own test section in the same report.
Create the merge commit with section 1 and every fit flag already in its body, so a future reader of `git log` or the PR sees them without having to find the report; never commit a placeholder message to amend later.
If the resolution or the test evaluation changes after that commit, amend the body so it still matches the report.

The report uses this shape:

- **Result**: merge-base, upstream tip, local and upstream commit counts, the merge commit, and whether it is ready.
- **What changed and what it's about**: section 1.
- **Fit with local conventions**: a per-file table (local commits, upstream commits, conflict or auto-merge, disposition), then one named subsection per hit from checks (a) and (b), then any literal conflict outside the table.
- **Table update**: which rows of the local-only table this merge added, changed, or confirmed.
- **Test evaluation**: exact command, start time and duration, and every failing script classified as regression, pre-existing environment blocker, or inconclusive, with the evidence for each; a failure is a regression only if it passes on pristine `origin/main` on the same host and fails on the merge.

Before calling the reconciliation ready, confirm both: the report exists at that path with every section filled, and `git log -1` on the merge commit shows section 1 and the fit flags.

## Cadence

As observed 2026-09-19: firstmate's own upstream moved 27 commits in under 3 days from a 4-day-old branch point, which argues for a daily read-only overlap check (with the commit tally above) and at most a weekly backstop for the actual reviewed merge, not monthly or "when it comes up."
The deep summary and fit-assessment are only affordable at this cadence; letting the weekly backstop slip turns an affordable per-merge read into an expensive one.
