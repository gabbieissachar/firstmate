---
name: idle-work
description: >-
  Load on a `check: idle work` wake, or when asked to clear old open work.
user-invocable: false
metadata:
  internal: true
---

# Giving resting work a next step

Work through this home's own records; nothing here stops a session.
`bin/fm-progress-sweep.sh --help` owns what each reason means.

1. Run `bin/fm-progress-sweep.sh` and leave out `queued-ready`.
2. Take ten at most: those whose status log ends in `done` first, then the oldest.
3. For each, read `bin/fm-crew-state.sh <id>`, its last status line, and `bin/fm-teardown.sh <id> --check`.
4. Then do exactly one of these.

| The record | The leader does |
|---|---|
| Says "done", has no open question in its log, and `--check` passes | Plain `bin/fm-teardown.sh <id>`. Nobody is asked. With an open question, settle that first, because cleanup removes the log |
| "Done", not landed | `ship-landing`. If landing needs the captain's word, hold the row for them |
| Scout, stopped at its gate | `scout-completion`: read the report, list its calls, then plain teardown. No report: resume it to write one |
| Paused, no worker, no stated wait | Read why. Resume it (`stuck-crewmate-recovery`), or state the wait (below). Close it only when nothing is left to do and `--check` passes |
| Captain-driven, window gone or left at a shell | Hold it with one question: "finished, or start it again?" Only after "finished": teardown with `--captain-released` |
| Call whose date passed (`captain-date-passed`) | Put it to the captain again (`captain-asks`). Only their answer closes it or moves its date |
| No row in flight | Row done and `--check` passes: plain teardown. Otherwise put the row back in flight, then as above |

A row with any other reason gets its next step the same way: resume or steer the worker, answer or hold its question, or state the wait.

**State the wait** with a date: `bin/fm-tasks-axi.sh hold <id> --kind external --until <date> --reason "<who or what, and what happens then>"`.
A hold ends by itself on its date, so the row comes back.
A held row cannot be started again, so when the answer comes early, run `bin/fm-tasks-axi.sh unhold <id>`, then resume.
A wait on the captain is `bin/fm-captain-hold.sh hold` (`captain-hold-lifecycle`).

Never use `--force`, close work because it is old, remove the captain-driven mark, close a standing worker named in `data/captain.md`, change or push a branch only to make the check pass, or type in a window.

A session restarted by hand runs in a new window while the record names the old one.
`bin/fm-crew-state.sh` says so: then `bin/fm-control.sh <id> adopt`, never a teardown.

Work the captain gives up but that never landed cannot be closed here.
Record the captain's words, keep the row held, and leave the discard to the home's existing rule.
