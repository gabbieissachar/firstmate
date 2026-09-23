# Reconciling local-only patches against a moved upstream

Some projects carry commits that must never reach their public upstream (see that project's own policy for what counts and why).
`bin/fm-update.sh` / `bin/fm-fleet-sync.sh` are fast-forward-only by construction: they can never carry local-only commits into a checkout that has independently advanced past the point where local and upstream last agreed.
A divergence like that is reported and skipped, not resolved - this is expected, not a bug to file.

## Local-only patches (keep this table current)

| Patch | Commit(s) | Files | Trailer? | Reason |
|---|---|---|---|---|
| Codex approval flags | `b40929da` | `bin/fm-spawn.sh` | LOCAL PATCH | ShopBack enterprise Codex policy disallows the bypass flag |
| Deliver local-only work before landing (C1) | `1aa08b56` | `bin/fm-home-seed.sh`, `bin/fm-merge-local.sh`, `bin/fm-teardown.sh` | LOCAL PATCH | closes a silent data-loss window on secondmates |
| Per-home treehouse pool root | `e1dec575`, `7b31bfb8` | `bin/fm-spawn.sh`, `.agents/skills/stuck-crewmate-recovery/SKILL.md`, `bin/fm-treehouse-legacy-pool-report.sh` | none | multi-home-count bug, meaningless upstream |

Add a row here in the same commit whenever a patch is deliberately kept local-only, whether or not it also carries the `LOCAL PATCH, not upstream` trailer - the trailer alone has already missed real entries once (this table's own third row).

## Daily check (cheap, read-only, safe)

    base=$(git merge-base main origin/main)
    comm -12 <(git diff --name-only "$base" main | sort) \
             <(git diff --name-only "$base" origin/main | sort)

A non-empty result names files worth a closer look.
Additionally, using a single persisted cursor (last-seen `origin/main` SHA), report how many new upstream commits landed since the last check and their one-line subjects - no grouping, no fit judgment, just visibility:

    git log --oneline "$(cat state/.upstream-reconcile-seen-sha)"..origin/main

Then advance the cursor to the current `origin/main` tip regardless of whether anything merged.
On first run, with no cursor file, seed it to the current `git merge-base main origin/main` (not to `origin/main`'s tip), so the first check reports the real backlog once rather than silently swallowing it.

This tier stays silent unless it has something to say: a file-overlap hit, or a commit count worth mentioning.

## The actual reconciliation (requires human review - do not automate blindly)

Only in a checkout that shares the target repository's object store as a real git worktree:

    git fetch origin
    git merge origin/main

Resolve any conflict by preserving the *intent* of both sides.
Worked examples of what that reasoning looks like end to end: `data/upstream-reconcile-firstmate/report.md` and `data/resolve-spawn-launch-conflict/report.md`.

Before reporting this reconciliation as ready, produce two more things, over the commit range `<merge-base>..origin/main` computed before the merge:

1. **What changed and what it's about**, in plain terms.
   Read full commit bodies (not `--oneline`); upstream squash-merges each PR to one commit, so the body is usually already close to a PR description, often with `Refs #NNNN`.
   Group into a short paragraph per theme (2-4 sentences, "what shipped and why it matters"), naming the SHAs/PR numbers each theme rolls up so the raw commit set is never lost.
   Fall back to `gh pr view <number>` only for a commit whose subject carries no `(#NNNN)` and whose body is too terse to explain itself.
2. **Fit with local conventions.**
   Check, in order: (a) does the local-only-patch table above overlap any upstream-touched file - if so, read both sides' commits touching that file in full, the same depth as the worked examples; (b) does any local commit in this range carry the `LOCAL PATCH, not upstream` trailer over a touched file; (c) scratch-merge and run `bin/fm-test-run.sh --all` against the result - a red suite is itself a semantic-conflict signal even with zero git conflict markers, exactly as it was for the dead gate-validator code in `data/resolve-spawn-launch-conflict/report.md` section 4.5.
   Any hit gets its own named subsection, never folded into general commentary, and blocks calling the merge routine until it is resolved with the same "preserve both intents" reasoning a literal conflict already requires.

Put the plain-language theme list and any fit-conflict flags in the merge commit or PR body, in addition to the fuller version in the task's own report, so a future reader of `git log` or the PR sees them without having to find the report.

## Cadence

As observed 2026-09-19: firstmate's own upstream moved 27 commits in under 3 days from a 4-day-old branch point, which argues for a daily read-only overlap check (with the commit tally above) and at most a weekly backstop for the actual reviewed merge, not monthly or "when it comes up."
The deep summary and fit-assessment are only affordable at this cadence; letting the weekly backstop slip turns an affordable per-merge read into an expensive one.
