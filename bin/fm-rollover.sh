#!/usr/bin/env bash
# fm-rollover.sh - automatic context rollover for the Claude sessions this home
# supervises: when a second mate's, crewmate's, or scout's context passes its
# threshold, ask it to write down everything it holds only in conversation,
# wait for its own answer, restart it, and check that the successor came up
# with what it needs.
#
# Usage: fm-rollover.sh tick
#        fm-rollover.sh check <id>|--primary
#        fm-rollover.sh roll <id>|--primary
#        fm-rollover.sh gate <id> --corr <corr-id> --handoff <path>
#        fm-rollover.sh note-check <id> <document>
#        fm-rollover.sh reset <id>
#        fm-rollover.sh report [--json]
#
# tick   One pass over this home's sessions; bin/fm-watch.sh runs it detached
#        every FM_ROLLOVER_SECS. It judges each session and appends a line to
#        state/rollover/log whenever that session's verdict changes. In
#        dry-run, the default, an eligible session is only logged with what a
#        roll would do and nothing is sent or restarted. In live mode it
#        starts one detached `roll` for an eligible session, at most one roll
#        per home at a time. A live session that stays at or above its
#        threshold for `stuck-after` seconds with no restart also queues one
#        `check:` notice per blocker ("Stuck sessions", below).
# check  Prints one session's verdict and exits 0 only when it is eligible.
#        Read-only.
# roll   One session's whole rollover. It judges the session again and records
#        the attempt. A second mate then goes through
#        bin/fm-secondmate-restart.sh --rollover, which sends the marked
#        request, waits for the session's own correlated answer, and relaunches
#        only after `gate` passes. A worker is asked through its steering inbox,
#        and after its own correlated answer and the same gate read here, it is
#        relaunched through bin/fm-control.sh <id> relaunch --note-file with
#        the note it wrote. Either way the roll then checks the successor,
#        writes one audit record, and queues one `check:` wake that tells
#        firstmate to give the captain a one-line notice.
# gate   The pre-restart gate fm-secondmate-restart.sh --rollover runs between
#        the first correlated answer and the relaunch. The session's latest
#        correlated line is its answer: blocked, needs-decision, or failed
#        refuses; done passes only with a non-empty pointer document that
#        names every uncommitted path in the home; anything else is waited
#        on. With a done answer it re-reads the quiet-state checks below until
#        all hold, except that after the answer the background-task count must
#        be known, from a Stop record written since the answer. A task that
#        record counts as still running ends with the restart, so it needs an
#        entry under "## Restart list" in the document (as many non-empty
#        entries as tasks running, and as many as the gauge counted when the
#        session was asked: a structural count, not a match to tasks; below);
#        0 running is not required. Every wait is bounded by
#        FM_ROLLOVER_IDLE_WAIT, and the off switch refuses at any point. The
#        restart then follows a trusted idle read immediately:
#        bin/fm-control.sh relaunch interrupts a busy agent, so never-mid-turn
#        is this caller's job.
# note-check
#        The gate's checks on the document alone, which bin/fm-roll-finish.sh
#        runs before it acknowledges a second mate's or worker's request: a
#        non-empty document; for a mate, every uncommitted path in its home
#        named; for a worker, the note's shape ("The note" below); and the
#        restart list the count at request time owes. Read-only; exits 1 with
#        the reason. It reads no answer and no quiet state, which stay the
#        gate's.
# reset  Clears <id>'s breaker (below) with its size history, and its retry
#        clock, after someone has looked, so rolling may resume. Run by hand;
#        nothing else clears the breaker.
# report Read-only. One line per Claude session of this home that is at or above
#        its threshold, and per session rolled in the last day: its context
#        tokens and threshold, its kind, the blocker in plain words, since when
#        that blocker has held (the pass that first logged it), when the next
#        try is due (the clock a pacing blocker lifts at, else the next pass),
#        and how its last attempt ended. A finished task is not listed.
#        With --json it prints the same judgement for another program, covering
#        every Claude session of this home at any size ("The JSON report",
#        below).
#
# A captain-driven crew (bin/fm-driver.sh) is skipped while the captain has
# engaged it within the last day, because a roll would interrupt that
# conversation; judge_scope owns the check.
#
# Scope: Claude second mates, crewmates, and scouts of this home, and the
# primary (below). A secondmate home's own session is rolled by its parent
# unless that home opted in to its own pass ("A leader's own session", below),
# other harnesses (Pi and Codex are deferred), and remote second mates (their
# busy-state and gauge records are not readable here) are skipped with a
# logged reason. The id `primary` names the primary and is reserved.
#
# Eligibility, every item of which must hold:
#   - the session's input-side tokens are at least `threshold-tokens` (250000),
#     read from the gauge records (bin/fm-ctx-gauge.sh) of the session
#     named in <home>/state/.lock-session for a second mate, or of a worker's
#     current session (bin/fm-ctx-gauge.sh task); unknown never passes. The
#     percent is never read for this: a model's percent can count against a
#     smaller size than the window it reports;
#   - restart-floor guard: its input-side tokens are at least twice `floor`,
#     so a roll at least halves its context. A fresh Claude session starts at
#     about 72k to 87k tokens, so a threshold set under that would roll a
#     session into a loop;
#   - pacing. After a roll that restarted (and after an attempt still under
#     way), at least `min-interval` seconds since its last attempt began. After
#     an attempt that ended held or unanswered, its retry clock instead: a
#     back-off of `retry-base` seconds (600), doubled for each such attempt in
#     a row, capped at `retry-cap` (3600) and never above `min-interval`,
#     counted from the end of that attempt, so a held roll is tried again in
#     minutes and not in two hours. Only when `daily-cap` is set above 0, also
#     fewer than that many attempts in the last 24 hours. An attempt is every
#     roll that sent the request, restarted or not, because writing everything
#     down is the cost;
#   - no breaker: a session whose last two rolls each ended above half its old
#     size is not rolled again until `reset <id>` (Records, below);
#   - the host's 1-minute load average is at or below `max-load`, or, for a
#     session at or above the `high-water` percent (60), at or below
#     `max-load-urgent` (three times `max-load`, never below it): a session near
#     its window is worse off waiting for a quiet host than rolling on a busy
#     one, where its roll is slower and its relaunch competes with the load;
#   - quiet state: a known busy-state (bin/fm-busy-lib.sh; unknown or a dead
#     endpoint never passes). A second mate must read idle. A crewmate or scout
#     may read busy: its request is read at its next tool call or when its
#     turn ends (Workers, below), and the restart itself still needs a trusted
#     idle read after its answer. Also needed: a known background-task count in
#     its Stop record for a second mate (unknown fails), while a worker passes
#     with the count unknown (it has not ended a turn, so it has no Stop record,
#     and the gate reads the count after its answer) and with a count above 0
#     (the request asks it to stop what it can and list the rest), and no open
#     decision on its status log. A
#     second mate's status log is its parent channel, which also carries every
#     captain hold it placed (bin/fm-captain-hold.sh publishes them there);
#     it also needs no non-terminal child (every task record in its home has
#     a done or failed latest status) and no open pending reply. A worker
#     also needs a latest status other than done or failed (its task is not
#     over), no unhandled steering message, and, for a ship, no no-mistakes
#     validation run under way: bin/fm-crew-state.sh reads its run-step, and
#     any run-step state but done or failed is mid-pipeline, and a gauge not
#     written for more than FM_ROLLOVER_GAUGE_STALE_SECS before the worker's
#     own status log was (the session now running is not the one the gauge
#     describes);
#   - a clean home or worktree, or, for a second mate, one whose uncommitted
#     paths the pointer document names (the request lists them and the gate
#     checks them). A worker's paths are listed by code in the facts block.
#
# A size the gauge could only read from the session's own transcript
# (bin/fm-ctx-gauge.sh owns that source rule) is judged like any other, and every
# verdict on it says so. Such a reading has no background-task count, so the
# count rule above applies as to a session with no current Stop record, and a
# worker sized this way is not asked at all: its records stopped, so no Stop
# record would follow its answer.
#
# Workers (crewmates and scouts). A worker is not a supervisor, so it is not
# asked to run /stow, which curates a firstmate home's memory; the request
# (worker_request below) is the worker-scoped whole write-down instead: at a
# safe stopping point, commit what its instructions allow, write everything
# conversation-only down (a scout into its report as well), write a pointer
# document - its note - to data/<id>/handoffs/<UTC>.md in this home, list each
# background task and monitor under a "## Restart list" heading in the note
# with the exact command its successor runs to start it again, and stop the
# ones it can stop. The note step is built to take few model calls, since each
# one re-reads the whole conversation: bin/fm-roll-facts.sh gives the facts and
# the note case (lean or full) in one call, and bin/fm-roll-finish.sh checks
# the note, acknowledges the message, and appends the one correlated status
# line in another. The ready answer is `paused`, because done on a worker's
# status log means its task is finished; `working` declines for now.
# The gate then needs that paused answer as the worker's latest status, a
# non-empty note, for a scout a non-empty report at data/<id>/report.md written
# since the request, and the quiet state above, re-read, which for a worker
# that was busy when asked means a trusted idle. The note is not checked for
# uncommitted paths: the worker says only why they are uncommitted, and the
# facts block below lists the paths from git.
#
# A worker held in one long turn (it waits on a shared lock with one blocking
# command, reissued, so no turn ends and its Stop hook never fires) reads its
# steering inbox only at a turn boundary. bin/fm-spawn.sh therefore also wires
# bin/fm-task-inbox-pretool.sh as a PreToolUse step, which surfaces a waiting
# rollover request, once, at the worker's next tool call. A worker launched
# before that wiring existed keeps its old settings until its next relaunch.
# bin/fm-control.sh relaunch --note-file appends the note, behind a wrapper
# line and a facts block (below), to the worker's brief as a progress note, so
# the successor starts from its brief and the note. A roll that ends without a
# restart after the worker answered paused (held, or a relaunch refused before
# it stopped the agent) sends it one message calling the roll off, so it does
# not sit waiting for a restart that is not coming.
#
# The note (crewmates and scouts) is one note kept current, in fixed headings.
# Code records what code can know, and the writer writes only the rest. The
# writer's part is a title line, then "## Pending asks", "## Done" (one line per
# finished item, with its evidence), "## In progress", "## Next" (at most six),
# "## Constraints", "## Exact ids" and "## Unverified", plus "## Restart list"
# and "## Uncommitted changes" where they apply, in at most FM_ROLLOVER_NOTE_MAX
# bytes (6000; the request asks for 4000, and under 1500 in the lean case,
# where nothing is running, uncommitted or open). The request has the writer start from
# the previous rollover note, the block between the fm-rollover-note markers at
# the end of its instructions: finished items move to Done, and the oldest Done
# lines go first once the note passes 4000 bytes. With no previous rollover note
# it writes a first one. A note that is over the limit, lacks a heading, or
# carries a block only firstmate writes (a marker line, the facts block) is
# refused once with one correction message; a second fault holds the roll.
# Every Nth roll of a task, N being `fresh-every` (below; off by default), the
# request says not to copy the previous note and to write it from scratch from
# what the writer knows and the files, under the same headings and limits.
# Firstmate then writes <UTC>.final.md beside the note: a wrapper line (what the
# successor is, which part to trust, and not to wait for a go), the block
# "Facts at roll time" (read after the gate, so it is current: the replaced
# session and its log, branch, head, ahead and behind, uncommitted paths, the
# files that session used last, task state, the last status lines, unhandled
# steering messages, background tasks), and the writer's note unchanged. Those
# files are names only, at most 30, newest first, taken by code from the old
# session's log (session_files_used owns which count), and a log that cannot be
# read, or not in time, never holds a roll. The file is built in a private
# temporary file and moved into place; a symlink at either name, or a final name
# that already exists, holds the roll. That file is what relaunch appends, and
# bin/fm-control.sh replaces the brief's previous rollover block with it (the
# replaced text stays in the earlier <UTC>.final.md and the relaunch journal's
# prior copy of the brief), so the brief holds one rollover note however many
# rolls there were. A manual relaunch --note still appends.
#
# The wait for a worker's answer has two clocks. A busy worker reads the
# request when its turn ends, so the roll waits up to FM_ROLLOVER_BUSY_WAIT for
# the request to be read (its record moved to handled/ in the steering inbox),
# then FM_ROLLOVER_ANSWER_WAIT from that moment for the answer. At either
# deadline, and when the off switch appears, the request is withdrawn so a
# late reader cannot stop its own work for a restart that is not coming: a
# request nobody read is moved to handled/ by this script, and one that was
# read gets one message calling it off. A request never read ends as `held`
# (nothing was written down, so the agent is left as it was); one read but
# never answered ends as `unanswered`.
#
# Switches and tunables, all local to this home and never inherited
# (docs/configuration.md "Context rollover" owns the operator contract):
#   config/rollover-off   any presence stops every roll, including one under
#                         way before it sends its request or restarts.
#   config/rollover-live  a regular file enables live rolling for second
#                         mates; empty, it covers every eligible one, and with
#                         ids listed one per line it covers only those. Absent
#                         means dry-run. Nothing in firstmate creates it.
#   config/rollover-crew-live  the same switch, separately, for crewmates and
#                         scouts. Absent means dry-run for every worker.
#                         Nothing in firstmate creates it.
#   config/rollover       optional tunables, one per line: `<key> <value>`, or
#                         `<key> <session-id> <value>` for one session, which
#                         wins. Keys: threshold-tokens (default 250000; its
#                         `<session-id>` may also be a kind, secondmate, ship,
#                         scout, or primary, and the session's line wins, then
#                         its kind's, then the line for every session), floor
#                         (tokens, default 87000), min-interval (seconds,
#                         default 7200),
#                         daily-cap (default 0: no daily limit; a positive
#                         number is a cap), fresh-every (default 0: off; N
#                         makes every Nth roll of a crewmate or scout ask for
#                         a from-scratch note, 5 being the value the owner
#                         named as one he may want; FM_ROLLOVER_FRESH_EVERY,
#                         when set to a number, overrides every line), and
#                         max-load (all sessions only, default 8 per CPU),
#                         high-water (percent, all sessions only, default 60),
#                         max-load-urgent (all sessions only, default three times
#                         max-load, never below it), retry-base (seconds, 600),
#                         retry-cap (seconds, 3600), and stuck-after (seconds,
#                         7200; the stuck notice below), owner-bound and
#                         parent-fresh (seconds, all sessions only, 1800 and 900;
#                         a leader's own session below).
#                         Blank lines and lines starting with # are skipped.
#                         The old percent key `threshold` is ignored, and
#                         `report` says so. Anything else stops every roll until
#                         it is fixed.
#
# Records, under state/rollover/:
#   log            decision log: one line per verdict change and per roll step.
#   audit.log      one key=value line per roll attempt, written when it ends;
#                  cache= and cache_age= are the cache clock as the request
#                  went out; note_bytes= is the size of the note the session
#                  wrote, note= how it was asked for it (first, update, or
#                  fresh), and score= how the hand-off worked, read from the
#                  successor's first ten turns (counts only: errs, rederive,
#                  chain_reads; - when not scored; see successor_score).
#                  note_calls= through units_spent=, after handoff=, are what
#                  the roll cost (bin/fm-roll-cost-lib.sh owns them);
#                  bin/fm-roll-payback.sh reads whether it paid back.
#   <id>.attempts  epoch of every attempt; min-interval and daily-cap read it.
#   <id>.bg        the session's background-task count when the last attempt's
#                  request went out; the gate reads it to know whether a
#                  restart list is owed (absent means none).
#   <id>.retry     "<end-epoch> <attempt-epoch> <count>" for an attempt that ended
#                  held or unanswered: the retry clock judge_pacing reads, count
#                  being those attempts in a row. A restart, or reset, removes it.
#   <id>.since     the epoch the verdict last logged for <id> began, for report.
#   <id>.over      the epoch a pass first read <id> at or above its threshold
#                  with no restart since; <id>.notified holds the blockers the
#                  stuck notice already named. Both end when <id> is read below
#                  its threshold, its task is over, or it restarts.
#   <id>.sizes     "<epoch> <old-tokens> <new-tokens>" per finished roll; the
#                  breaker reads the last two, and `fresh-every` counts its
#                  lines (the cheapest durable roll count: one line per roll
#                  that restarted with a known successor size, which `reset`
#                  moves aside, so the count starts again after a reset).
#   <id>.breaker   present when the last two rolls each ended above half the old
#                  size; no further roll for that session until `reset <id>`.
#   <id>.verdict   the verdict last logged, numbers aside, so an unchanged one
#                  stays quiet.
#   .rolling/      the one-roll-per-home lock, holding the roller's pid.
# In a mate's home: data/handoffs/<UTC>.md is the pointer document,
# data/handoffs/<UTC>.verify the successor's quotes, and state/.pending-handoff
# names the pointer document while a roll is under way; bin/fm-session-start.sh
# prints it as the digest's first line. A roll removes the marker when it ends.
# For a worker, data/<id>/handoffs/<UTC>.md in this home is its note, and
# <UTC>.final.md beside it is the wrapper, facts block, and note the relaunch
# appends to its brief.
#
# Successor check, second mate: after the restart, the new session must take
# the helm (a new id in <home>/state/.lock-session with its session start
# recorded complete), then answer a marked request by writing the .verify file
# from its session-start output alone: the pointer document path the digest
# named, and the last non-empty line of data/learnings.md and data/captain.md
# (ABSENT for a missing file). Memory prints last in the digest, so those
# lines are the first thing a truncated hook output loses. Firstmate plants a
# distinctive last line in each for a proof run.
# Successor check, worker: the relaunch journal reached complete, the brief's
# last progress note carries the note's first line, and a new session recorded
# its context for the worktree, with a known token count (the size the breaker
# reads). A worker has no session-start digest; its brief, note included, is
# its launch prompt.
#
# Stuck sessions: no roll, however it ends, makes a session over its threshold
# visible by itself, so a pass also keeps <id>.over (the first pass that read
# the session at or above its threshold). A session whose live switch covers it
# and that has stayed over its threshold for `stuck-after` seconds (7200) with
# no restart gets one `check:` wake naming its tokens, its age over, and its
# blocker (the verdict, which is this script's own words), once per blocker, and
# `report` shows the same blocker, since when, and the next try at any time. A
# dry-run session is not expected to roll and is not reported by the wake, and
# neither is a finished task or the primary.
#
# The JSON report (`report --json`). Read-only like the text report. It prints
# one object:
#   schema        "fm-rollover-report.v1".
#   generated_at  epoch seconds.
#   off           true when config/rollover-off is present.
#   config_error  null, or why config/rollover stops every roll; `sessions` is
#                 then null and the exit status 1.
#   sessions      one object per Claude session of this home. This home's own
#                 session comes first, when a Claude session has recorded its id
#                 in state/.lock-session or it is registered. Then every task
#                 record of a Claude second mate, crewmate, or scout, finished
#                 and remote ones included.
# Each session object has every key below, and a value the records do not hold
# is null:
#   id               `primary` for this home's own session, else the task id.
#   kind             secondmate, crewmate (config/rollover calls it `ship`),
#                    scout, or primary (a leader's own session too).
#   finished         true for a crewmate or scout whose latest status is done or
#                    failed.
#   tokens           input-side tokens.
#   threshold        the roll threshold in tokens; null for a secondmate home's
#                    own session without the opt-in, which its parent judges.
#   size_source      gauge (a statusLine or Stop record) or transcript.
#   verdict          eligible, ineligible, or skip, as `check` judges it. An off
#                    switch makes every session it covers that is not skip
#                    ineligible.
#   reason           the blocker, or what happens to an eligible session, in
#                    plain words.
#   held_since       epoch of the pass that first logged this blocker; null for
#                    an eligible session and when no pass has logged it.
#   next_try_at      epoch a pacing blocker lifts (the retry clock, the minimum
#                    interval, or a leader's wait for its parent).
#   last_outcome     the outcome of the newest audit.log record,
#   last_outcome_at  and that record's epoch.
#   quiet_minutes    a home's own session only (a second mate's, or this
#                    home's): minutes since the last model call the gauge saw, 0
#                    while its busy-state reads busy. An unknown busy-state does
#                    not read as busy, as in bin/fm-rollover-coverage.sh. null
#                    when no call time is recorded or the session is not running.
#
# Failure rule: a session that does not answer the request is never restarted.
# Its notice tells firstmate to hand it to stuck-crewmate-recovery and tell the
# captain. Every other refusal leaves the agent running and says why.
#
# Breaker: there is no daily limit by default, so a session whose rolls do not
# help must not be rolled again and again. A roll whose successor has a known
# size appends "<epoch> <old-tokens> <new-tokens>" to <id>.sizes, the new size
# being the successor's first reported one; when the last two lines each end
# above half the old size, the roll writes <id>.breaker, queues one `check:`
# wake that tells firstmate to tell the captain, and the pacing check refuses
# that session until `reset <id>`. It covers second mates, crewmates, and
# scouts; the primary clears in place and has no breaker.
#
# Cache clock: a verdict, the line a roll writes when it sends its request, and
# its audit record (cache=, cache_age=) say how long ago the session's last turn
# was, from the gauge, and whether its prompt cache is then warm (under
# FM_ROLLOVER_CACHE_SECS) or cold, in which case the next message re-sends the
# whole context. It is status only: it never gates or skips a session. When
# several live sessions are eligible in one pass, the roll that runs is the one
# whose cache is warm but oldest; any other tie keeps the session order.
#
# The primary (rollover step D): this home's own session, when this is not a
# secondmate home, rolls by /clear in place through its own control plane,
# bin/fm-primary-control.sh, whose header owns its record, identity checks,
# quiet state, the governor charter's five compaction checks, and the clear.
# The clear leaves its background tasks and cron jobs running, so its request
# has it list them instead of stopping them.
# It is judged only once registered there, and only under its own switch pair:
# any config/rollover-primary-off stops it, and only a regular
# config/rollover-primary-live makes it live (config/rollover-live never
# covers it); config/rollover-off stops it too. Nothing in firstmate creates
# config/rollover-primary-live. Its tunables are config/rollover lines for the
# session id `primary`. Eligibility is the context and pacing checks above
# plus `fm-primary-control.sh status`, which allows a known background-task
# count above 0 as the other sessions do. A roll records the attempt, names the
# pointer document in state/.pending-handoff (line 1, read by the digest, and
# a `session=<old id>` line 2), and queues the request as a check: wake, so the
# Stop-hook rewake delivers it at a turn boundary. It then tries once to type
# one line into the session's idle tab so it drains that wake at once
# (bin/fm-roll-route-lib.sh owns the per-harness route and its result, which the
# roll log line records); the queued wake stands either way. It waits up to
# FM_ROLLOVER_PRIMARY_ANSWER_WAIT for the primary's own answer (no answer: no
# clear, and the notice tells firstmate to tell the captain, because the
# primary has no supervisor of its own to recover it), then retries
# `fm-primary-control.sh clear` while it reads not quiet yet, up to
# FM_ROLLOVER_IDLE_WAIT. The pointer document goes in the one absolute
# directory config/rollover-primary-handoff-dir names, default data/handoffs.
# The successor is the same process under a new session id: the roll waits up
# to FM_ROLLOVER_VERIFY_WAIT for that id in state/.lock-session with
# state/.lock unchanged, rebinds the record, and removes the marker. An
# unconfirmed successor keeps the marker until a later pass sees a new id.
#
# A leader's own session. A secondmate home (a leader) whose parent is not
# running has nobody to roll its session, so a home may opt in, with a regular
# config/rollover-primary-leader file (nothing in firstmate creates it), to roll
# its own session by the primary's own mechanism: the same registration,
# checks, request, and /clear in its pane (bin/fm-primary-control.sh), judged by
# this home's own pass under the same config/rollover-primary-live and -off
# switches and the primary lines of config/rollover. Its gauge is read from its
# parent's state directory, where the settings file its parent launched it with
# writes it. One owner acts for the session at a time, by the lease, the attempt
# stamp, and the parent's presence mark described under "One owner for a
# leader's session" in the code (bin/fm-rollover-owner-lib.sh owns the
# primitives): the parent rolls it when its pass is up and live for it, and the
# home's own pass otherwise, never both. The tunables `owner-bound` (1800 s) and
# `parent-fresh`
# (900 s) set the two bounds. The open chat is cleared, not carried over.
#
# Environment knobs (seconds):
#   FM_ROLLOVER_IDLE_WAIT    gate's wait for the ready answer and quiet state (600)
#   FM_ROLLOVER_VERIFY_WAIT  wait for the successor's helm and its answer (1200)
#   FM_ROLLOVER_BUSY_WAIT    a worker's wait for its turn to end and the request to be
#                            read, before the request is withdrawn (3600)
#   FM_ROLLOVER_ANSWER_WAIT  a worker's wait for its correlated answer, counted from
#                            the moment it read the request (900); also the wait
#                            for its corrected note
#   FM_ROLLOVER_NOTE_MAX     largest worker note in bytes the gate accepts (6000)
#   FM_ROLLOVER_FILES_USED_WAIT  bound on each of the two reads of a session's log
#                            for the files it used last (60)
#   FM_ROLLOVER_FRESH_EVERY  overrides `fresh-every` for every session (see above)
#   FM_ROLLOVER_SCORE_WAIT   wait for the successor's first ten turns, to score the
#                            hand-off, while the roll still holds its lock (900)
#   FM_ROLLOVER_PRIMARY_ANSWER_WAIT  the primary's wait for its answer (1800)
#   FM_ROLLOVER_CACHE_SECS   a last turn younger than this counts as a warm prompt
#                            cache in the cache clock; status only (3300)
#   FM_ROLLOVER_GAUGE_STALE_SECS  a worker's gauge older than its status log by
#                            more than this is not trusted (3600)
#   FM_ROLLOVER_POLL         poll interval for every wait (5)
#   FM_SECONDMATE_PERSIST_WAIT bounds a second mate's answer (fm-secondmate-restart.sh)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
RDIR="$STATE/rollover"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  tick|check|roll|gate|note-check|reset|report) ;;
  *) usage >&2; exit 2 ;;
esac

# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-secondmate-restart-lib.sh
. "$SCRIPT_DIR/fm-secondmate-restart-lib.sh"
# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-rollover-owner-lib.sh
. "$SCRIPT_DIR/fm-rollover-owner-lib.sh"
# shellcheck source=bin/fm-roll-request-lib.sh
. "$SCRIPT_DIR/fm-roll-request-lib.sh"
# shellcheck source=bin/fm-roll-cost-lib.sh
. "$SCRIPT_DIR/fm-roll-cost-lib.sh"
# shellcheck source=bin/fm-roll-route-lib.sh
. "$SCRIPT_DIR/fm-roll-route-lib.sh"

IDLE_WAIT=${FM_ROLLOVER_IDLE_WAIT:-600}
VERIFY_WAIT=${FM_ROLLOVER_VERIFY_WAIT:-1200}
ANSWER_WAIT=${FM_ROLLOVER_ANSWER_WAIT:-900}
BUSY_WAIT=${FM_ROLLOVER_BUSY_WAIT:-3600}
NOTE_MAX=${FM_ROLLOVER_NOTE_MAX:-6000}
SCORE_WAIT=${FM_ROLLOVER_SCORE_WAIT:-900}
CACHE_SECS=${FM_ROLLOVER_CACHE_SECS:-3300}
PRIMARY_ANSWER_WAIT=${FM_ROLLOVER_PRIMARY_ANSWER_WAIT:-1800}
POLL=${FM_ROLLOVER_POLL:-5}
GAUGE_STALE=${FM_ROLLOVER_GAUGE_STALE_SECS:-3600}
case "$GAUGE_STALE" in ''|*[!0-9]*) GAUGE_STALE=3600 ;; esac
case "$IDLE_WAIT" in ''|*[!0-9]*) IDLE_WAIT=600 ;; esac
case "$VERIFY_WAIT" in ''|*[!0-9]*) VERIFY_WAIT=1200 ;; esac
case "$ANSWER_WAIT" in ''|*[!0-9]*) ANSWER_WAIT=900 ;; esac
case "$BUSY_WAIT" in ''|*[!0-9]*) BUSY_WAIT=3600 ;; esac
case "$NOTE_MAX" in ''|*[!0-9]*|0) NOTE_MAX=6000 ;; esac
case "$SCORE_WAIT" in ''|*[!0-9]*) SCORE_WAIT=900 ;; esac
case "$CACHE_SECS" in ''|*[!0-9]*) CACHE_SECS=3300 ;; esac
case "$PRIMARY_ANSWER_WAIT" in ''|*[!0-9]*) PRIMARY_ANSWER_WAIT=1800 ;; esac
case "$POLL" in ''|*[!0-9]*|0) POLL=5 ;; esac
PCTL="$SCRIPT_DIR/fm-primary-control.sh"
# The size the request asks the writer to stay under (about 1,800 tokens); the
# gate's limit is NOTE_MAX.
NOTE_TARGET=4000
[ "$NOTE_TARGET" -le "$NOTE_MAX" ] || NOTE_TARGET=$NOTE_MAX
# The smaller size the request aims a lean-case note at.
NOTE_LEAN_TARGET=1500
[ "$NOTE_LEAN_TARGET" -le "$NOTE_TARGET" ] || NOTE_LEAN_TARGET=$NOTE_TARGET
# How many of the files a worker's session used last the facts block lists, and
# how long each read of its log for them may take.
FILES_USED_MAX=30
FILES_USED_WAIT=${FM_ROLLOVER_FILES_USED_WAIT:-60}
case "$FILES_USED_WAIT" in ''|*[!0-9]*|0*) FILES_USED_WAIT=60 ;; esac
# The headings of the writer's part of a worker's note, in order. The gate needs
# each one, and the request names and explains each.
NOTE_HEADINGS=("Pending asks" "Done" "In progress" "Next" "Constraints" "Exact ids" "Unverified")
# The two lines fm-control.sh looks for to replace the previous rollover note.
NOTE_BEGIN=$(fm_rollover_note_begin)
NOTE_END=$(fm_rollover_note_end)

# The blockers a pass logs without judging a session; `report --json` words them
# the same, so it finds when each began.
OFF_HOME='config/rollover-off is present, so no session is rolled'
OFF_PRIMARY='config/rollover-primary-off is present, so the primary is not rolled'
ROLLED_BY_PARENT="this secondmate home's own session is rolled by its parent home (config/rollover-primary-leader is absent)"

now() { date +%s; }

# One line, no tabs or newlines, for the log, the audit record, and wakes.
one_line() {
  printf '%s' "$1" | LC_ALL=C tr '\t\r\n' '   ' | cut -c1-600
}

rlog() {  # <id> <text>
  mkdir -p "$RDIR" 2>/dev/null || return 0
  printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$(one_line "$2")" >> "$RDIR/log" 2>/dev/null || true
}

# Log <code>: <detail> only when it differs, numbers aside, from the verdict
# last logged for <id>, so a pass every few minutes stays quiet while only the
# gauge moves, yet a new reason is always logged.
rlog_verdict() {  # <id> <code> <detail>
  local f="$RDIR/$1.verdict" key
  key=$(verdict_key "$2" "$3")
  [ "$(cat "$f" 2>/dev/null)" = "$key" ] && return 0
  mkdir -p "$RDIR" 2>/dev/null || return 0
  printf '%s\n' "$key" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  # When this blocker began, for `report` (the verdict file alone holds no time).
  now > "$RDIR/$1.since" 2>/dev/null || true
  rlog "$1" "$2: $3"
}

# A verdict with its numbers dropped: the identity of a blocker, the same while
# only the gauge, the load, or an age moves.
verdict_key() {  # <code> <detail>
  one_line "$1: $2" | tr -d '0-9'
}

# Keep the decision log bounded: past 512 KiB, keep its last 2000 lines.
rotate_log() {
  local f="$RDIR/log" size
  [ -f "$f" ] || return 0
  size=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$size" -gt 524288 ] || return 0
  tail -n 2000 "$f" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f"
}

# The first line of <text> that carries anything.
first_line() {
  printf '%s\n' "$1" | sed -n '/./{s/^error: //;p;q;}'
}

# --- switches and tunables -------------------------------------------------

off_switch() {
  [ -e "$CONFIG/rollover-off" ] || [ -L "$CONFIG/rollover-off" ]
}

# The live switch for a session of <kind>: second mates and workers each have
# their own, so a worker proof run cannot go live for second mates or back.
live_name() {  # <kind>
  case "$1" in
    secondmate) printf 'rollover-live' ;;
    *) printf 'rollover-crew-live' ;;
  esac
}

# 0 when the live switch for <kind> enables live rolling for <id>.
live_for() {  # <id> <kind>
  local f line listed=0
  f="$CONFIG/$(live_name "$2")"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    case "$line" in ''|'#'*) continue ;; esac
    listed=1
    [ "$line" = "$1" ] && return 0
  done < "$f"
  [ "$listed" -eq 0 ]
}

live_summary_for() {  # <kind> <noun>
  local name f ids
  name=$(live_name "$1")
  f="$CONFIG/$name"
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    printf '%s: dry-run: config/%s is absent, so nothing is sent or restarted' "$2" "$name"
    return
  fi
  ids=$(sed 's/[[:space:]]//g; /^$/d; /^#/d' "$f" | paste -sd ',' -)
  if [ -n "$ids" ]; then
    printf '%s: live for %s; every other one is dry-run' "$2" "$ids"
  else
    printf '%s: live for every eligible one' "$2"
  fi
}

live_summary() {
  printf '%s; %s' "$(live_summary_for secondmate 'second mates')" "$(live_summary_for ship 'crewmates and scouts')"
}

CONF_ERR=
CONF_LINES=
conf_load() {
  local f="$CONFIG/rollover" line key a b c n=0
  CONF_ERR=
  CONF_LINES=
  [ -e "$f" ] || [ -L "$f" ] || return 0
  if [ ! -f "$f" ] || [ -L "$f" ] || [ ! -r "$f" ]; then
    CONF_ERR="config/rollover is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    key='' a='' b='' c=''
    read -r key a b c <<EOF
$line
EOF
    case "$key" in ''|'#'*) continue ;; esac
    if [ -n "$c" ] || [ -z "$a" ]; then
      CONF_ERR="config/rollover line $n is not '<key> [<session-id>] <value>'"
      return 1
    fi
    if [ -z "$b" ]; then b=$a; a='*'; fi
    case "$a" in '*') ;; *[!A-Za-z0-9._-]*) CONF_ERR="config/rollover line $n names an invalid session id"; return 1 ;; esac
    case "$b" in ''|*[!0-9]*) CONF_ERR="config/rollover line $n: '$b' is not a non-negative integer"; return 1 ;; esac
    b=$((10#$b))
    case "$key" in
      threshold) ;;  # the old percent key: ignored, and `report` says so
      threshold-tokens)
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: threshold-tokens must be at least 1 token"; return 1; }
        ;;
      daily-cap|fresh-every) ;;
      max-load)
        [ "$a" = '*' ] || { CONF_ERR="config/rollover line $n: max-load applies to every session"; return 1; }
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: max-load must be at least 1"; return 1; }
        ;;
      high-water)
        [ "$a" = '*' ] || { CONF_ERR="config/rollover line $n: high-water applies to every session"; return 1; }
        { [ "$b" -ge 1 ] && [ "$b" -le 100 ]; } || { CONF_ERR="config/rollover line $n: high-water must be 1 to 100"; return 1; }
        ;;
      max-load-urgent)
        [ "$a" = '*' ] || { CONF_ERR="config/rollover line $n: max-load-urgent applies to every session"; return 1; }
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: max-load-urgent must be at least 1"; return 1; }
        ;;
      retry-base|retry-cap|stuck-after)
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: $key must be at least 1 second"; return 1; }
        ;;
      owner-bound|parent-fresh)
        [ "$a" = '*' ] || { CONF_ERR="config/rollover line $n: $key applies to every session"; return 1; }
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: $key must be at least 1 second"; return 1; }
        ;;
      floor|min-interval) ;;
      *) CONF_ERR="config/rollover line $n: unknown key '$key'"; return 1 ;;
    esac
    CONF_LINES="$CONF_LINES$key	$a	$b
"
  done < "$f"
  return 0
}

conf_get() {  # <key> <id> <default>
  local v
  v=$(printf '%s' "$CONF_LINES" | awk -F '\t' -v k="$1" -v id="$2" '
    $1 == k && $2 == id { s = $3 } $1 == k && $2 == "*" { g = $3 }
    END { if (s != "") print s; else if (g != "") print g }')
  printf '%s' "${v:-$3}"
}

# The roll threshold in tokens. A `threshold-tokens` line may name one session
# or one kind (secondmate, ship, scout, primary) where other keys name only a
# session: the session's line wins, then its kind's, then the line for every
# session, then 250000.
threshold_tokens() {  # <id> <kind>
  local v
  v=$(printf '%s' "$CONF_LINES" | awk -F '\t' -v id="$1" -v kind="$2" '
    $1 != "threshold-tokens" { next }
    $2 == id { s = $3 } $2 == kind { k = $3 } $2 == "*" { g = $3 }
    END { if (s != "") print s; else if (k != "") print k; else if (g != "") print g }')
  printf '%s' "${v:-250000}"
}

ncpu() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)
  case "$n" in ''|*[!0-9]*|0) n=1 ;; esac
  printf '%s' "$n"
}

load_1m() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_ROLLOVER_TEST_LOAD:-}" ]; then
    printf '%s' "$FM_ROLLOVER_TEST_LOAD"
  elif [ -r /proc/loadavg ]; then
    awk '{ print $1; exit }' /proc/loadavg
  else
    sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1; exit }'
  fi
}

# --- attempt ledger and the one-roll lock -------------------------------------

attempts_file() { printf '%s/%s.attempts' "$RDIR" "$1"; }

# <bg> is the session's background-task count as the request goes out, kept
# beside the ledger so the gate, which can run in another process, knows
# whether a restart list is owed; "-" records a count the gauge did not have (a
# worker with no Stop record yet). ATTEMPT_AT is this attempt's epoch.
ATTEMPT_AT=0
record_attempt() {  # <id> [<bg>]
  local bg=${2:-0}
  case "$bg" in -) ;; ''|*[!0-9]*) bg=0 ;; esac
  ATTEMPT_AT=$(now)
  mkdir -p "$RDIR" && printf '%s\n' "$ATTEMPT_AT" >> "$(attempts_file "$1")" || return 1
  printf '%s\n' "$bg" > "$RDIR/$1.bg"
}

# The background-task count recorded with <id>'s last attempt: a number (0 when
# none was recorded) or "-" for one the gauge did not have. Nonzero when the
# record is unreadable.
request_bg() {  # <id>
  local f="$RDIR/$1.bg" v
  [ -e "$f" ] || { printf 0; return 0; }
  v=$(sed -n '1p' "$f" 2>/dev/null)
  case "$v" in
    -) printf '%s' - ;;
    ''|*[!0-9]*) return 1 ;;
    *) printf '%s' "$((10#$v))" ;;
  esac
}

# The text for a background-task count in a log line: its number, or that the
# gauge had none.
bg_text() {  # <count>|-
  case "$1" in
    ''|-) printf 'an unknown number of' ;;
    *) printf '%s' "$1" ;;
  esac
}

# --- the retry clock --------------------------------------------------------------
#
# An attempt that ended without a restart (held, or unanswered) leaves
# <id>.retry as "<end-epoch> <attempt-epoch> <count>", count being how many
# attempts in a row ended that way. judge_pacing then holds the session for a
# back-off of retry-base seconds doubled per earlier failure and capped at
# retry-cap, measured from the end of that attempt, instead of the long
# min-interval measured from its start. A restart removes the record, so the
# long interval is kept for a roll that succeeded.
retry_file() { printf '%s/%s.retry' "$RDIR" "$1"; }

# Prints "<end> <attempt> <count>" for <id>, nothing when there is no usable record.
retry_read() {  # <id>
  local end='' att='' cnt=''
  [ -f "$(retry_file "$1")" ] || return 1
  read -r end att cnt < "$(retry_file "$1")" || true
  case "$end" in ''|*[!0-9]*) return 1 ;; esac
  case "$att" in ''|*[!0-9]*) return 1 ;; esac
  case "$cnt" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s %s %s' "$end" "$att" "$cnt"
}

# The back-off after the <count>th failure in a row: retry-base doubled per
# earlier failure, capped at retry-cap.
retry_delay() {  # <id> <count>
  local base cap d=0 n=${2:-1}
  base=$(conf_get retry-base "$1" 600)
  cap=$(conf_get retry-cap "$1" 3600)
  [ "$base" -le "$cap" ] || base=$cap
  d=$base
  while [ "$n" -gt 1 ] && [ "$d" -lt "$cap" ]; do d=$((d * 2)); n=$((n - 1)); done
  [ "$d" -le "$cap" ] || d=$cap
  printf '%s' "$d"
}

# Record how <id>'s attempt at <attempt-epoch> ended: held and unanswered start
# or extend the retry clock, anything else ends it.
retry_note() {  # <id> <outcome> <attempt-epoch>
  local old cnt=0 f
  f=$(retry_file "$1")
  case "$2" in
    held|unanswered)
      if old=$(retry_read "$1"); then cnt=${old##* }; fi
      mkdir -p "$RDIR" 2>/dev/null || return 0
      printf '%s %s %s\n' "$(now)" "$3" "$((cnt + 1))" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
      ;;
    *) rm -f "$f" ;;
  esac
  return 0
}

# Prints "<last-attempt-epoch> <attempts-in-last-24h>"; nonzero when unreadable.
attempt_stats() {  # <id>
  local f
  f=$(attempts_file "$1")
  [ -e "$f" ] || { printf '0 0'; return 0; }
  [ -f "$f" ] && [ -r "$f" ] || return 1
  awk -v now="$(now)" '/^[0-9]+$/ { if ($1 > last) last = $1; if (now - $1 < 86400) n++ }
    END { printf "%d %d", last, n }' "$f"
}

ROLL_LOCK="$RDIR/.rolling"
ROLL_LOCK_HELD=0
# The lock outlives no roll: a holder whose pid is gone, or one older than any
# roll can last, is reclaimed.
roll_running() {
  local pid age
  [ -d "$ROLL_LOCK" ] || return 1
  pid=$(cat "$ROLL_LOCK/pid" 2>/dev/null || true)
  age=$(fm_path_age "$ROLL_LOCK")
  if [ -z "$pid" ]; then
    [ "$age" -lt 60 ]
    return
  fi
  kill -0 "$pid" 2>/dev/null && [ "$age" -lt 14400 ]
}

roll_lock_take() {
  mkdir -p "$RDIR" || return 1
  if ! mkdir "$ROLL_LOCK" 2>/dev/null; then
    roll_running && return 1
    rm -rf -- "$ROLL_LOCK"
    mkdir "$ROLL_LOCK" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$ROLL_LOCK/pid"
  ROLL_LOCK_HELD=1
}

roll_lock_release() {
  fm_owner_lease_release
  [ "$ROLL_LOCK_HELD" = 1 ] || return 0
  rm -rf -- "$ROLL_LOCK"
  ROLL_LOCK_HELD=0
}

# --- one owner for a leader's session ----------------------------------------------
#
# A leader is a second mate whose own Claude session can be rolled by two passes:
# its parent's (judge_scope kind secondmate, roll_mate: the session is restarted
# through fm-control relaunch) and its own home's (judge_primary in that home,
# cmd_roll_primary: /clear typed into its pane), the latter only when the home
# opted in with config/rollover-primary-leader. Exactly one of them acts for a
# session at a time, by three rules every roll checks in its verdict and again
# when it starts:
#   - the lease: <leader-home>/state/rollover/.lease is a directory made by mkdir,
#     which holds `owner` (parent or self), the roller's `pid`, and `at`, for the
#     whole roll. A side refuses while the other holds a live lease (its roller's
#     pid is alive and it is under four hours old), so two rolls racing for one
#     session start exactly one.
#   - the attempt stamp: <leader-home>/state/rollover/.attempt holds "<owner>
#     <epoch>" of the last attempt by either side, written when a roll takes the
#     lease. A side refuses for `owner-bound` seconds (1800) after the other's.
#   - the parent's presence: when its pass judges the mate eligible while the live
#     switch covers it, the parent writes the epoch to
#     <leader-home>/state/rollover/.parent-eligible, only in a home that opted
#     in. The home's own pass defers to the parent while that is under
#     `parent-fresh` seconds (900, three passes) old, and acts for itself when it
#     is older or absent: the parent is not running, or does not cover it.
# The roll lock (.rolling) stays per home and unchanged.
# 0 when the other side attempted on <home> within the owner bound; prints how
# many seconds ago.
other_attempted() {  # <home> <me>
  fm_owner_other_attempted "$1" "$2" "$(conf_get owner-bound '*' 1800)"
}

leader_opt_in() {  # <home>
  [ -f "$1/config/rollover-primary-leader" ] && [ ! -L "$1/config/rollover-primary-leader" ]
}

# The refusals for the parent's roll of a second mate whose home opted in to its
# own pass. Run after the mate's home is known (RV_HOME).
judge_owner_parent() {
  local held age
  leader_opt_in "$RV_HOME" || return 0
  if held=$(fm_owner_lease_holder "$RV_HOME") && [ "${held%% *}" != parent ]; then
    rv ineligible "the second mate's own pass holds an open roll on its session (started $(short_age $(( $(now) - ${held#* } ))) ago), and one owner rolls a leader at a time"
    return 1
  fi
  if age=$(other_attempted "$RV_HOME" parent); then
    rv ineligible "the second mate's own pass attempted a roll $(short_age "$age") ago, within the $(conf_get owner-bound '*' 1800)s owner bound, so its parent waits"
    return 1
  fi
  return 0
}

# The refusals for a leader home's own pass.
judge_owner_self() {
  local held age beat fresh
  [ -f "$FM_HOME/.fm-secondmate-home" ] || return 0
  if held=$(fm_owner_lease_holder "$FM_HOME") && [ "${held%% *}" != self ]; then
    rv ineligible "its parent's pass holds an open roll on its session (started $(short_age $(( $(now) - ${held#* } ))) ago), and one owner rolls a leader at a time"
    return 1
  fi
  if age=$(other_attempted "$FM_HOME" self); then
    rv ineligible "its parent's pass attempted a roll $(short_age "$age") ago, within the $(conf_get owner-bound '*' 1800)s owner bound, so its own pass waits"
    return 1
  fi
  beat=$(cat "$RDIR/.parent-eligible" 2>/dev/null || true)
  fresh=$(conf_get parent-fresh '*' 900)
  case "$beat" in
    ''|*[!0-9]*) ;;
    *)
      if [ $(( $(now) - beat )) -lt "$fresh" ]; then
        RV_NEXT=$(( beat + fresh ))
        rv ineligible "its parent's pass judged it eligible $(short_age $(( $(now) - beat ))) ago and is live for it, so the parent rolls it; its own pass waits until the parent has been silent for ${fresh}s"
        return 1
      fi
      ;;
  esac
  return 0
}

# The parent's presence mark: a pass that finds a second mate eligible while the
# live switch covers it tells the mate's home, when that home opted in to its own
# pass, that its parent is up and live for it.
parent_presence() {  # <id>
  [ "$RV_KIND" = secondmate ] && [ "$RV_CODE" = eligible ] || return 0
  leader_opt_in "$RV_HOME" || return 0
  live_for "$1" secondmate || return 0
  mkdir -p "$RV_HOME/state/rollover" 2>/dev/null || return 0
  now > "$RV_HOME/state/rollover/.parent-eligible.tmp.$$" 2>/dev/null \
    && mv -f "$RV_HOME/state/rollover/.parent-eligible.tmp.$$" "$RV_HOME/state/rollover/.parent-eligible" 2>/dev/null || true
}

# --- judging one session --------------------------------------------------------

# judge <id> fills RV_CODE (eligible, skip, or ineligible) and RV_DETAIL, and
# for a session in scope RV_KIND (secondmate, ship, or scout), RV_DIR (the
# checkout whose uncommitted paths the pointer document must name: a second
# mate's home or a worker's worktree), RV_SID, RV_PCT, RV_TOKENS, RV_WINDOW,
# RV_BG, and RV_DIRTY (those uncommitted paths, one per line); RV_HOME is a
# second mate's home.
RV_CODE='' RV_DETAIL='' RV_KIND='' RV_HOME='' RV_DIR='' RV_SID='' RV_PCT='' RV_TOKENS='' RV_WINDOW='' RV_BG='' RV_DIRTY='' RV_BUSY='' RV_FAULT=''
# The gauge's last-turn times (usage_epoch, then its newest write) and the cache
# clock cache_clock derives from them, for the verdict, the log, and the audit.
RV_USAGE_AT='' RV_GAUGE_AT='' RV_CACHE=unknown RV_CACHE_AGE=- RV_CACHE_TEXT=''
# RV_OVER is 1 when the gauge read the session at or above its threshold, 0 when
# it read it below, and empty when its context is unknown; RV_NEXT is the epoch
# a pacing refusal lifts at, when there is one; RV_THRESHOLD is the threshold
# judged against.
RV_OVER='' RV_NEXT='' RV_THRESHOLD=''
# RV_SRC is the gauge's source for the session's size; a size read from the
# session's own transcript is labelled on every verdict and report line.
RV_SRC=''
SIZE_FROM_TRANSCRIPT='its size is read from its transcript, not the gauge'
rv() {
  RV_CODE=$1 RV_DETAIL=$2
  [ "$RV_SRC" != transcript ] || RV_DETAIL="$RV_DETAIL; $SIZE_FROM_TRANSCRIPT"
}

judge_scope() {  # <id>
  local id=$1 meta="$STATE/$1.meta" kind harness wt
  RV_KIND='' RV_HOME='' RV_DIR='' RV_SID='' RV_PCT='' RV_TOKENS='' RV_WINDOW='' RV_BG='' RV_DIRTY='' RV_BUSY=''
  RV_USAGE_AT='' RV_GAUGE_AT='' RV_CACHE=unknown RV_CACHE_AGE=- RV_CACHE_TEXT=''
  RV_OVER='' RV_NEXT='' RV_THRESHOLD='' RV_SRC=''
  if [ "$id" = primary ]; then
    rv skip "the id primary is reserved for this home's own session"; return 1
  fi
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    rv skip "no task record for $id in this home"; return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  harness=$(fm_meta_get "$meta" harness)
  case "$kind" in
    secondmate|ship|scout) ;;
    '') kind=ship ;;
    *) rv skip "kind '$kind' is not rolled"; return 1 ;;
  esac
  case "$harness" in
    claude*) ;;
    *) rv skip "only Claude sessions roll for now; '${harness:-unknown}' is deferred"; return 1 ;;
  esac
  if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    rv skip "a remote second mate's busy-state and gauge are not readable from this home"; return 1
  fi
  RV_KIND=$kind
  if [ "$kind" = secondmate ]; then
    RV_HOME=$(fm_meta_get "$meta" home)
    if [ -z "$RV_HOME" ] || [ ! -d "$RV_HOME" ] || [ "$(cat "$RV_HOME/.fm-secondmate-home" 2>/dev/null)" != "$id" ]; then
      rv ineligible "its record names no seeded home of its own"; return 1
    fi
    RV_DIR=$RV_HOME
    return 0
  fi
  # A captain-driven crew (bin/fm-driver.sh) is in conversation with the
  # captain, and a roll asks it to write everything down and restarts it, which
  # would interrupt that conversation. It is left alone while the captain has
  # engaged it - typed to it (bin/fm-captain-typed.sh) or marked it - within
  # fm_driver_engaged_secs, a day unless FM_DRIVER_ENGAGED_SECS says otherwise.
  if fm_driver_marked "$STATE" "$id" && fm_driver_engaged_within "$STATE" "$id" "$(fm_driver_engaged_secs)"; then
    rv ineligible "it is captain-driven and the captain engaged it within the last day, so a roll would interrupt that conversation"; return 1
  fi
  wt=$(fm_meta_get "$meta" worktree)
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    rv ineligible "its record names no existing worktree"; return 1
  fi
  if [ ! -f "$DATA/$id/brief.md" ] || [ -L "$DATA/$id/brief.md" ]; then
    rv ineligible "it has no instructions at data/$id/brief.md for a relaunch to carry its note"; return 1
  fi
  RV_DIR=$wt
  return 0
}

# One session's gauge object. A leader's own pass reads its parent's state
# directory when its records are there (fm_gauge_state_for_session).
gauge_session_json() {  # <session-id>
  local gstate=$STATE
  [ "$RV_KIND" != primary ] || gstate=$(fm_gauge_state_for_session "$FM_HOME" "$STATE" "$1")
  "$SCRIPT_DIR/fm-ctx-gauge.sh" session "$gstate" "$1" 2>/dev/null
}

# The session the gauge reads for <id>: a second mate's from its home's
# .lock-session, the primary's from this home's, and a worker's from its newest
# gauge record (fm-ctx-gauge.sh task).
session_of() {  # <id>
  local sid
  if [ "$RV_KIND" = secondmate ]; then
    sid=$(sed -n '1p' "$RV_HOME/state/.lock-session" 2>/dev/null)
  elif [ "$RV_KIND" = primary ]; then
    sid=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null)
  else
    sid=$("$SCRIPT_DIR/fm-ctx-gauge.sh" task "$STATE" "$1" 2>/dev/null | jq -r '.session_id // empty' 2>/dev/null)
  fi
  case "$sid" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s' "$sid"
}

judge_context() {  # <id>
  local id=$1 threshold floor ctx src pct
  threshold=$(threshold_tokens "$id" "$RV_KIND")
  floor=$(conf_get floor "$id" 87000)
  if ! RV_SID=$(session_of "$id"); then
    RV_SID=
    if [ "$RV_KIND" = secondmate ] || [ "$RV_KIND" = primary ]; then
      rv ineligible "its session id is unknown (no state/.lock-session)"
    else
      rv ineligible "no gauge record names its session, so its context is unknown"
    fi
    return 1
  fi
  ctx=$(gauge_session_json "$RV_SID") || ctx=
  IFS=$'\t' read -r src pct RV_TOKENS RV_WINDOW RV_BG RV_USAGE_AT RV_GAUGE_AT <<EOF
$(printf '%s' "$ctx" | jq -r '[(.source // "-"), (.percent // "-"), (.input_tokens // "-"), (.window // "-"), (.background_tasks // "-"), (.usage_epoch // "-"), (.ts // "-")] | map(tostring) | @tsv' 2>/dev/null)
EOF
  RV_SRC=$src
  [ "$src" != - ] && [ -n "$src" ] || { rv ineligible "no gauge record for session $RV_SID, so its context is unknown"; return 1; }
  # Only the token count decides. The percent and window are printed where known
  # and never read for this: a model's percent can count against a smaller size
  # than the window it reports.
  case "$RV_TOKENS" in
    ''|*[!0-9]*) RV_TOKENS=; rv ineligible "its context is unknown (gauge tokens missing)"; return 1 ;;
  esac
  [ "$RV_WINDOW" != - ] || RV_WINDOW='?'
  RV_PCT=
  [ "$pct" = - ] || RV_PCT=$(awk -v p="$pct" 'BEGIN { printf "%d", p + 0.5 }')
  RV_THRESHOLD=$threshold
  if [ "$RV_TOKENS" -lt "$threshold" ]; then
    RV_OVER=0
    rv ineligible "its context of $RV_TOKENS tokens is below the ${threshold}-token threshold"; return 1
  fi
  RV_OVER=1
  if [ "$RV_TOKENS" -lt $((2 * floor)) ]; then
    rv ineligible "its $RV_TOKENS tokens are under twice the $floor-token restart floor, so a roll would not halve its context"; return 1
  fi
  return 0
}

# The host load bound for a session at <pct> percent: max-load, or for one at or
# above the high-water mark the urgent bound (max-load-urgent, default three
# times max-load, never below max-load). Prints "<bound> <urgent|normal>".
load_bound() {  # <pct>
  local max hw urgent
  max=$(conf_get max-load '*' $(( 8 * $(ncpu) )))
  hw=$(conf_get high-water '*' 60)
  if [ -n "$1" ] && [ "$1" -ge "$hw" ]; then
    urgent=$(conf_get max-load-urgent '*' $(( 3 * max )))
    [ "$urgent" -ge "$max" ] || urgent=$max
    printf '%s urgent' "$urgent"
    return 0
  fi
  printf '%s normal' "$max"
}

judge_pacing() {  # <id>
  local id=$1 interval cap stats last n bound how load delay due retry rend ratt cnt eff base rcap
  interval=$(conf_get min-interval "$id" 7200)
  cap=$(conf_get daily-cap "$id" 0)
  stats=$(attempt_stats "$id") || { rv ineligible "its attempt ledger is unreadable"; return 1; }
  last=${stats% *} n=${stats#* }
  if [ "$last" -gt 0 ]; then
    # An attempt that ended held or unanswered has its own, shorter retry clock
    # (retry_note); every other attempt, and one still under way, keeps the long
    # minimum interval from its start.
    retry='' ratt=''
    if retry=$(retry_read "$id"); then
      read -r rend ratt cnt <<EOF
$retry
EOF
    fi
    if [ -n "$ratt" ] && [ "$ratt" = "$last" ]; then
      delay=$(retry_delay "$id" "$cnt")
      eff=$delay
      [ "$eff" -le "$interval" ] || eff=$interval
      due=$(( rend + eff ))
      if [ "$(now)" -lt "$due" ]; then
        RV_NEXT=$due
        base=$(conf_get retry-base "$id" 600) rcap=$(conf_get retry-cap "$id" 3600)
        rv ineligible "its last attempt ended without a restart $(short_age $(( $(now) - rend ))) ago (${cnt} in a row), so its retry clock holds it ${eff}s from the end of that attempt (back-off ${base}s, doubled per repeat, capped at ${rcap}s)"
        return 1
      fi
    elif [ $(( $(now) - last )) -lt "$interval" ]; then
      RV_NEXT=$(( last + interval ))
      rv ineligible "its last attempt was $(( $(now) - last ))s ago, under the ${interval}s minimum interval"; return 1
    fi
  fi
  if [ "$cap" -gt 0 ] && [ "$n" -ge "$cap" ]; then
    rv ineligible "it reached the daily cap of $cap attempts in 24 hours"; return 1
  fi
  if [ -e "$RDIR/$id.breaker" ]; then
    rv ineligible "rolls are stopped for it: its last two rolls each ended above half its old size (state/rollover/$id.breaker); after a look, run fm-rollover.sh reset $id"; return 1
  fi
  held=$(load_bound "$RV_PCT")
  bound=${held% *} how=${held#* }
  load=$(load_1m)
  case "$load" in ''|*[!0-9.]*) rv ineligible "the host load average is unreadable"; return 1 ;; esac
  if ! awk -v l="$load" -v m="$bound" 'BEGIN { exit !(l + 0 <= m + 0) }'; then
    if [ "$how" = urgent ]; then
      rv ineligible "host 1-minute load $load is above the $bound urgent load bound (it is at ${RV_PCT}%, past the high-water mark)"
    else
      rv ineligible "host 1-minute load $load is above the $bound load bound"
    fi
    return 1
  fi
  return 0
}

# The trusted busy-state read of <id>'s agent, or nothing when it cannot be read.
busy_of() {  # <id>
  local meta="$STATE/$1.meta"
  fm_busy_classify_live "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" \
    "$(fm_meta_get "$meta" harness)" "$1" "$STATE" 2>/dev/null
}

# The quiet-state checks, shared by tick and gate. Judging eligibility, a known
# background-task count of any size passes: the request asks the session to stop
# those it can and list the rest. A worker with no Stop record at all passes too
# (its count is unknown, not refused): it is held in one long turn that has
# never ended, which is the case the request reaches at a tool boundary, and the
# gate reads the count after its answer. A second mate still needs a known count.
# After the session's answer (gate), the count must come from a Stop record
# written at or after GATE_ANSWER_TS, so a stale record cannot pass, and any
# task it counts as still running needs an entry in the session's document
# (gate_once checks that against RV_BG, the count this function read).
GATE_ANSWER_TS=0
judge_quiet() {  # <id> [gate]
  local id=$1 when=${2:-eligible} busy open stop_ts
  busy=$(busy_of "$id") || busy=
  RV_BUSY=idle
  case "$busy" in
    idle\ *) ;;
    busy\ *)
      # A known-busy worker is asked now: the request queues in its steering inbox
      # until its turn ends. Never a restart: after its answer the gate needs idle.
      if [ "$RV_KIND" = secondmate ]; then
        rv ineligible "busy-state is '$busy', and only a trusted idle may roll"; return 1
      fi
      if [ "$when" = gate ]; then
        rv ineligible "busy-state is '$busy', and only a trusted idle may be restarted"; return 1
      fi
      RV_BUSY=busy
      ;;
    *)
      if [ "$RV_KIND" = secondmate ]; then
        rv ineligible "busy-state is '${busy:-unknown}', and only a trusted idle may roll"
      else
        rv ineligible "busy-state is '${busy:-unknown}', and only a known idle or busy worker may roll"
      fi
      return 1
      ;;
  esac
  [ -n "$RV_SID" ] || RV_SID=$(session_of "$id") || RV_SID=
  [ -n "$RV_SID" ] || { rv ineligible "its session id is unknown"; return 1; }
  IFS=$'\t' read -r RV_BG stop_ts <<EOF
$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$STATE" "$RV_SID" 2>/dev/null | jq -r '[(.background_tasks // "-"), (.stop_ts // "-")] | map(tostring) | @tsv' 2>/dev/null)
EOF
  if [ "$when" = gate ]; then
    case "$stop_ts" in ''|*[!0-9]*) stop_ts=0 ;; esac
    if [ "$stop_ts" -lt "$GATE_ANSWER_TS" ]; then
      rv ineligible "no gauge Stop record since its answer, so its background-task count is not current"; return 1
    fi
    case "$RV_BG" in
      ''|*[!0-9]*) rv ineligible "its gauge Stop record since its answer carries no background-task count"; return 1 ;;
    esac
  else
    case "$RV_BG" in
      ''|*[!0-9]*)
        if [ "$RV_KIND" = secondmate ]; then
          rv ineligible "its background-task count is unknown (no current gauge Stop record)"; return 1
        fi
        RV_BG=-
        ;;
    esac
  fi
  if [ "$RV_KIND" = secondmate ]; then
    judge_quiet_mate "$id" || return 1
  else
    judge_quiet_worker "$id" || return 1
  fi
  open=$(status_open_decisions "$STATE/$id.status" "$RV_KIND")
  if [ -n "$open" ]; then
    rv ineligible "it has an open decision or captain hold on its status log (key ${open%%	*})"; return 1
  fi
  return 0
}

judge_quiet_mate() {  # <id>
  local id=$1 child line verb
  if [ ! -d "$RV_HOME/state" ] || [ ! -r "$RV_HOME/state" ]; then
    rv ineligible "its home's task records are unreadable"; return 1
  fi
  for child in "$RV_HOME/state"/*.meta; do
    [ -e "$child" ] || continue
    child=${child##*/}
    child=${child%.meta}
    line=$(last_status_line "$RV_HOME/state/$child.status")
    status_line_verb "$line" verb
    case "$verb" in
      done|failed) ;;
      *) rv ineligible "its child task $child is still under way (latest status: ${verb:-none})"; return 1 ;;
    esac
  done
  if fm_pending_reply_task_has_open "$STATE" "$id"; then
    rv ineligible "it owes an open pending reply"; return 1
  fi
  return 0
}

judge_quiet_worker() {  # <id>
  local id=$1 line verb msg crew stat_at
  line=$(last_status_line "$STATE/$id.status")
  status_line_verb "$line" verb
  case "$verb" in
    done|failed) rv ineligible "its latest status is $verb, so its task is over and there is nothing to roll"; return 1 ;;
  esac
  if msg=$(fm_task_inbox_oldest_unhandled "$STATE" "$id"); then
    rv ineligible "it has not handled the steering message ${msg##*/} yet"; return 1
  fi
  # A size read from the transcript means its gauge records stopped, so no Stop
  # record would follow its answer and the gate could never pass.
  if [ "$RV_SRC" = transcript ]; then
    rv ineligible "its gauge records stopped, so no Stop record would follow its answer"; return 1
  fi
  # A gauge that stopped being written while the session went on working does
  # not describe it: its percent, its background-task count, and its cache clock
  # are the last ones written. The session is judged only by a gauge written
  # within GAUGE_STALE of its own status log's last line (the gate has no
  # RV_GAUGE_AT and skips this: it reads a Stop record written since the answer).
  case "$RV_GAUGE_AT" in
    ''|*[!0-9]*) ;;
    *)
      stat_at=$(fm_path_mtime "$STATE/$id.status" 2>/dev/null) || stat_at=0
      case "$stat_at" in ''|*[!0-9]*) stat_at=0 ;; esac
      if [ "$stat_at" -gt $(( RV_GAUGE_AT + GAUGE_STALE )) ]; then
        rv ineligible "its newest gauge record is $(short_age $(( $(now) - RV_GAUGE_AT ))) old, yet its status log was written $(short_age $(( $(now) - stat_at ))) ago, so the gauge does not describe the session running now (it probably runs outside the worktree whose hooks write the gauge)"; return 1
      fi
      ;;
  esac
  [ "$RV_KIND" = ship ] || return 0
  # bin/fm-crew-state.sh owns attributing a no-mistakes run to this worktree.
  crew=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null) || crew=
  case "$crew" in
    '') rv ineligible "its current state cannot be read, so a validation run under way cannot be ruled out"; return 1 ;;
    'state: done '*|'state: failed '*) ;;
    *'source: run-step'*) rv ineligible "it is mid-pipeline: a no-mistakes validation run is under way ($crew)"; return 1 ;;
  esac
  return 0
}

# Seconds as a short age: 45s, 12m, 3h, 2d.
short_age() {  # <seconds>
  if [ "$1" -lt 60 ]; then printf '%ss' "$1"
  elif [ "$1" -lt 3600 ]; then printf '%sm' $(( $1 / 60 ))
  elif [ "$1" -lt 86400 ]; then printf '%sh' $(( $1 / 3600 ))
  else printf '%sd' $(( $1 / 86400 ))
  fi
}

# The prompt-cache clock for the verdict, the log, and the audit. Status only:
# it never gates, skips, or delays a session. The age is how long ago the
# session's last turn was: the gauge's usage_epoch (its last model call as that
# turn ended), else the gauge record's own time. A session that is busy now is
# inside a turn, whose calls keep the cache warm and whose Stop record is the
# previous turn's, so the newest gauge write is the better read for it.
# `warm` is an age under FM_ROLLOVER_CACHE_SECS, an estimate of the cache's life
# (about an hour on a subscription, five minutes on an API key); `cold` means
# the next message re-sends the whole context. Unknown stays unknown.
# Fills RV_CACHE (warm, cold, or unknown), RV_CACHE_AGE (seconds or -), and
# RV_CACHE_TEXT.
cache_clock() {
  local first=$RV_USAGE_AT second=$RV_GAUGE_AT at='' v age
  [ "${RV_BUSY:-}" != busy ] || { first=$RV_GAUGE_AT second=$RV_USAGE_AT; }
  for v in "$first" "$second"; do
    case "$v" in ''|*[!0-9]*) ;; *) at=$v; break ;; esac
  done
  if [ -z "$at" ]; then
    RV_CACHE=unknown RV_CACHE_AGE=- RV_CACHE_TEXT='last turn unknown, cache unknown'
    return 0
  fi
  age=$(( $(now) - at ))
  [ "$age" -ge 0 ] || age=0
  RV_CACHE_AGE=$age
  if [ "$age" -lt "$CACHE_SECS" ]; then
    RV_CACHE=warm RV_CACHE_TEXT="last turn $(short_age "$age") ago, cache warm"
    return 0
  fi
  RV_CACHE=cold RV_CACHE_TEXT="last turn $(short_age "$age") ago, cache cold"
  case "$RV_TOKENS" in
    ''|*[!0-9]*) ;;
    *) RV_CACHE_TEXT="$RV_CACHE_TEXT, the next message re-sends about $(( (RV_TOKENS + 500) / 1000 ))k tokens" ;;
  esac
}

judge() {  # <id>
  local id=$1 where=home detail state flight
  judge_scope "$id" || return 1
  judge_context "$id" || return 1
  judge_pacing "$id" || return 1
  [ "$RV_KIND" != secondmate ] || judge_owner_parent || return 1
  judge_quiet "$id" || return 1
  [ "$RV_KIND" = secondmate ] || where=worktree
  if ! RV_DIRTY=$(git -C "$RV_DIR" status --porcelain 2>/dev/null | cut -c4-); then
    rv ineligible "its $where's uncommitted changes cannot be read"; return 1
  fi
  cache_clock
  state=${RV_BUSY:-idle} flight='nothing in flight'
  if [ "$state" = busy ]; then
    state='busy (its request waits in its steering inbox until its turn ends)' flight='nothing else in flight'
  fi
  detail="context ${RV_PCT:-?}% ($RV_TOKENS of $RV_WINDOW tokens), $state, $RV_CACHE_TEXT, $flight"
  case "$RV_BG" in
    -) detail="$detail; its background-task count is unknown (it has not ended a turn, so there is no gauge Stop record), so it would be asked to list every one it started under \"## Restart list\" and the gate reads the count after its answer" ;;
    0) ;;
    *) detail="$detail; it has $RV_BG background tasks it would be asked to stop or list under \"## Restart list\"" ;;
  esac
  if [ -n "$RV_DIRTY" ]; then
    if [ "$RV_KIND" = secondmate ]; then
      detail="$detail; its $where has $(printf '%s\n' "$RV_DIRTY" | grep -c .) uncommitted paths its pointer document must name"
    else
      detail="$detail; its $where has $(printf '%s\n' "$RV_DIRTY" | grep -c .) uncommitted paths that firstmate lists for its successor"
    fi
  fi
  rv eligible "$detail"
  return 0
}

# --- the primary -----------------------------------------------------------------

primary_off() {
  [ -e "$CONFIG/rollover-primary-off" ] || [ -L "$CONFIG/rollover-primary-off" ]
}

primary_live() {
  [ -f "$CONFIG/rollover-primary-live" ] && [ ! -L "$CONFIG/rollover-primary-live" ]
}

# The directory for the primary's pointer documents: the one absolute,
# existing directory config/rollover-primary-handoff-dir names, or
# data/handoffs when that file is absent. Nonzero for a file naming no such
# directory.
primary_handoff_dir() {
  local f="$CONFIG/rollover-primary-handoff-dir" d
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    printf '%s' "$FM_HOME/data/handoffs"
    return 0
  fi
  d=$(sed -e '/^[[:space:]]*#/d' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$f" 2>/dev/null | sed -n '/./{p;q;}')
  case "$d" in /*) ;; *) return 1 ;; esac
  [ -d "$d" ] || return 1
  printf '%s' "$d"
}

# The RV_* of this home's own session before anything about it is read.
primary_fields() {
  RV_KIND=primary RV_HOME=$FM_HOME RV_DIR='' RV_SID='' RV_PCT='' RV_TOKENS='' RV_WINDOW='' RV_BG='' RV_DIRTY='' RV_BUSY=idle
  RV_USAGE_AT='' RV_GAUGE_AT='' RV_CACHE=unknown RV_CACHE_AGE=- RV_CACHE_TEXT=''
  RV_OVER='' RV_NEXT='' RV_THRESHOLD='' RV_SRC=''
}

# judge_primary fills RV_* for the primary as judge does for a mate.
judge_primary() {
  local out rc
  primary_fields
  if [ ! -e "$STATE/.primary-control" ] && [ ! -L "$STATE/.primary-control" ]; then
    rv skip "the primary is not registered for rollover; run bin/fm-primary-control.sh register from its own session"
    return 1
  fi
  primary_handoff_dir >/dev/null \
    || { rv ineligible "config/rollover-primary-handoff-dir names no existing absolute directory"; return 1; }
  judge_context primary || return 1
  judge_pacing primary || return 1
  judge_owner_self || return 1
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$PCTL" status 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    out=$(printf '%s\n' "$out" | sed -n '/./{p;q;}')
    rv ineligible "${out#*: }"
    return 1
  fi
  cache_clock
  out="context ${RV_PCT:-?}% ($RV_TOKENS of $RV_WINDOW tokens), idle, $RV_CACHE_TEXT, nothing in flight"
  case "$RV_BG" in
    ''|0|*[!0-9]*) ;;
    *) out="$out; it has $RV_BG background tasks it would be asked to list under \"## Restart list\" (the clear leaves them running)" ;;
  esac
  rv eligible "$out"
}

# A roll whose successor was not confirmed leaves state/.pending-handoff for
# the successor's digest. Once a new session holds the lock, its session start
# has printed it, so the marker goes. Only a primary marker carries line 2.
primary_marker_cleanup() {
  local m="$STATE/.pending-handoff" old cur
  [ -f "$m" ] && [ ! -L "$m" ] || return 0
  old=$(sed -n 's/^session=//p' "$m" | sed -n '1p')
  [ -n "$old" ] || return 0
  roll_running && return 0
  cur=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null)
  [ -n "$cur" ] && [ "$cur" != "$old" ] || return 0
  rm -f "$m"
  rlog primary "session $cur took the helm after a clear; removed the pending-handoff marker"
}

# One pass for the primary; 0 only when it started a live roll.
tick_primary() {
  primary_marker_cleanup
  if primary_off; then
    rlog_verdict primary off "$OFF_PRIMARY"
    return 1
  fi
  judge_primary
  if [ "$RV_CODE" != eligible ]; then
    rlog_verdict primary "$RV_CODE" "$RV_DETAIL"
    return 1
  fi
  if ! primary_live; then
    rlog_verdict primary dry-run "would roll: $RV_DETAIL; it would be asked through the wake queue for its pointer document and the whole stow, and /clear typed into its pane after its own answer and the five compaction checks; nothing was sent or typed"
    return 1
  fi
  if roll_running; then
    rlog_verdict primary waiting "eligible, but another roll in this home is under way"
    return 1
  fi
  rlog_verdict primary rolling "starting a live roll: $RV_DETAIL"
  start_roll --primary
  return 0
}

# --- over threshold for too long, and the report -------------------------------------

# 0 when a worker's latest status is done or failed: its task is over, so being
# above its threshold is not a problem to report.
task_over() {  # <id>
  local verb
  [ "$RV_KIND" != secondmate ] && [ "$RV_KIND" != primary ] || return 1
  status_line_verb "$(last_status_line "$STATE/$1.status")" verb
  case "$verb" in done|failed) return 0 ;; esac
  return 1
}

# The stuck notice. A session the gauge reads at or above its threshold has its
# first such pass kept in <id>.over; one that stays there for `stuck-after`
# seconds (7200) with no restart, while its live switch covers it, queues one
# `check:` wake per blocker (a blocker is a verdict with its numbers dropped,
# kept in <id>.notified, so a session that flaps between two blockers is
# reported once for each). The wake carries this script's own words: the verdict
# never quotes what a session wrote. A pass that reads the session below its
# threshold, a finished task, or a restart ends the record. The primary has no
# notice: its own roll queues its failures, and it is not this home's to report.
track_over() {  # <id>
  local id=$1 f="$RDIR/$1.over" n="$RDIR/$1.notified" since limit age key
  [ "$RV_KIND" != primary ] || return 0
  case "$RV_OVER" in
    1) ;;
    0) rm -f "$f" "$n"; return 0 ;;
    *) return 0 ;;
  esac
  if task_over "$id"; then rm -f "$f" "$n"; return 0; fi
  mkdir -p "$RDIR" 2>/dev/null || return 0
  since=$(sed -n '1p' "$f" 2>/dev/null)
  case "$since" in
    ''|*[!0-9]*) now > "$f" 2>/dev/null || true; return 0 ;;
  esac
  limit=$(conf_get stuck-after "$id" 7200)
  age=$(( $(now) - since ))
  [ "$age" -gt "$limit" ] || return 0
  live_for "$id" "$RV_KIND" || return 0
  key=$(verdict_key "$RV_CODE" "$RV_DETAIL")
  grep -Fxq -- "$key" "$n" 2>/dev/null && return 0
  if fm_wake_append check "rollover-stuck-$id-$(now)" "$(one_line "check: rollover $id has stayed at $RV_TOKENS tokens of context, over its ${RV_THRESHOLD}-token threshold, for $(short_age "$age") with no successful roll; $RV_CODE: $RV_DETAIL - run bin/fm-rollover.sh report and tell the captain")"; then
    printf '%s\n' "$key" >> "$n" 2>/dev/null || true
  else
    rlog "$id" "the stuck notice could not be queued"
  fi
}

# <epoch> as a UTC clock time, for the report.
clock_of() {  # <epoch>
  date -u -r "$1" +%H:%MZ 2>/dev/null || date -u -d "@$1" +%H:%MZ 2>/dev/null || printf '%s' "$1"
}

# The newest audit.log record of <id> as "<epoch> <outcome>", or nothing.
last_attempt() {  # <id>
  local rec ts out
  rec=$(grep -F -- " id=$1 " "$RDIR/audit.log" 2>/dev/null | tail -n 1)
  [ -n "$rec" ] || return 1
  ts=$(printf '%s' "$rec" | sed -n 's/^ts=\([0-9]*\) .*/\1/p')
  out=$(printf '%s' "$rec" | sed -n 's/.* outcome=\([a-z-]*\) .*/\1/p')
  [ -n "$ts" ] && [ -n "$out" ] || return 1
  printf '%s %s' "$ts" "$out"
}

# The last attempt of <id> in the audit log, as "<outcome> <age> ago", or nothing.
last_attempt_text() {  # <id>
  local last
  last=$(last_attempt "$1") || return 1
  printf '%s %s ago' "${last#* }" "$(short_age $(( $(now) - ${last%% *} )))"
}

# The epoch of the pass that first logged <code>: <detail> as <id>'s verdict
# (the verdict file holds its identity, the since file its time), or nothing when
# that is not the verdict last logged.
verdict_since() {  # <id> <code> <detail>
  local at
  [ "$(cat "$RDIR/$1.verdict" 2>/dev/null)" = "$(verdict_key "$2" "$3")" ] || return 1
  at=$(sed -n '1p' "$RDIR/$1.since" 2>/dev/null)
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$at"
}

# Fills RR_REASON, the judged verdict's reason in the report's words, and RR_LIVE
# (1 for an eligible session its live switch covers).
RR_REASON='' RR_LIVE=0
report_reason() {  # <id>
  local switch
  RR_REASON=$RV_DETAIL RR_LIVE=0
  [ "$RV_CODE" = eligible ] || return 0
  if [ "$RV_KIND" = primary ]; then
    ! primary_live || RR_LIVE=1
    switch=rollover-primary-live
  else
    ! live_for "$1" "$RV_KIND" || RR_LIVE=1
    switch=$(live_name "$RV_KIND")
  fi
  if [ "$RR_LIVE" = 1 ]; then
    RR_REASON="it is eligible, and a roll starts on the next pass"
  else
    RR_REASON="it is eligible, but dry-run (config/$switch does not cover it), so nothing is sent"
  fi
  [ "$RV_SRC" != transcript ] || RR_REASON="$RR_REASON; $SIZE_FROM_TRANSCRIPT"
}

# One line for <id> from the judge_* variables: the blocker in plain words, how
# long it has held, when the next try is due, and the last attempt.
report_line() {  # <id>
  local id=$1 blocker since_text next_text at last
  report_reason "$id"
  blocker=$RR_REASON
  if [ "$RV_CODE" = eligible ]; then
    if [ "$RR_LIVE" = 1 ]; then
      blocker="none: $blocker"
      next_text="the next pass"
    else
      next_text="never while it is dry-run"
    fi
  elif [ -n "$RV_NEXT" ] && [ "$RV_NEXT" -gt "$(now)" ]; then
    next_text="in $(short_age $(( RV_NEXT - $(now) ))) (at $(clock_of "$RV_NEXT"))"
  else
    next_text="when the blocker clears (a pass runs every ${FM_ROLLOVER_SECS:-300}s)"
  fi
  # An eligible session has no blocker.
  since_text='for an unknown time (no pass has logged it yet)'
  if [ "$RV_CODE" = eligible ]; then
    since_text=-
  elif at=$(verdict_since "$id" "$RV_CODE" "$RV_DETAIL"); then
    since_text="for $(short_age $(( $(now) - at )))"
  fi
  last=$(last_attempt_text "$id") || last='no attempt yet'
  printf '%s | %s | %s of %s tokens | blocker: %s | held %s | next try: %s | last attempt: %s\n' \
    "$id" "$RV_KIND" "${RV_TOKENS:-?}" "${RV_THRESHOLD:-?}" "$blocker" "$since_text" "$next_text" "$last"
}

# --- the report as JSON -------------------------------------------------------------

json_number() {  # <value>: a non-negative integer as it is, else null
  case "$1" in ''|*[!0-9]*) printf 'null' ;; *) printf '%s' "$((10#$1))" ;; esac
}

# Reads the size of a session the judgement stopped before reading, keeping the
# judged verdict.
read_size() {  # <id>
  local code=$RV_CODE detail=$RV_DETAIL next=$RV_NEXT
  judge_context "$1" || true
  RV_CODE=$code RV_DETAIL=$detail RV_NEXT=$next
}

# Minutes since the last model call of a home's own session, 0 while it reads
# busy; nothing for any other session, for one that is not running, and when the
# gauge holds no call time.
quiet_minutes() {  # <id> <kind>
  local busy='' rec="$STATE/.primary-control" pid age
  case "$2" in
    secondmate)
      [ -n "$RV_DIR" ] || return 0
      busy=$(busy_of "$1") || busy=
      ;;
    primary)
      pid=$(cat "$STATE/.lock" 2>/dev/null)
      case "$pid" in ''|*[!0-9]*) return 0 ;; esac
      kill -0 "$pid" 2>/dev/null || return 0
      # A registration of an earlier session says nothing about this one.
      if [ -f "$rec" ] && [ ! -L "$rec" ] && [ "$(fm_meta_get "$rec" session_id)" = "$RV_SID" ]; then
        busy=$(fm_busy_classify herdr "$(fm_meta_get "$rec" window)" claude .primary "$STATE" 2>/dev/null) || busy=
      fi
      ;;
    *) return 0 ;;
  esac
  case "$busy" in
    busy\ *) printf 0; return 0 ;;
    dead\ *) return 0 ;;
  esac
  case "$RV_USAGE_AT" in ''|*[!0-9]*) return 0 ;; esac
  age=$(( $(now) - RV_USAGE_AT ))
  [ "$age" -ge 0 ] || age=0
  printf '%s' $(( age / 60 ))
}

# One session's object from the judge_* variables. <log-id> is the name a pass
# logs its verdict under; <by-parent> is 1 for a session the parent home judges.
json_session() {  # <id> <kind> <log-id> [<by-parent>]
  local id=$1 kind=$2 log_id=$3 verdict reason since='' next='' threshold='' source='' last outcome='' at='' finished=false quiet verb
  verdict=$RV_CODE
  if [ -z "$RV_SID" ] && [ -n "$RV_KIND" ] && { [ "$kind" != secondmate ] || [ -n "$RV_DIR" ]; }; then
    read_size "$id"
  fi
  report_reason "$id"
  reason=$RR_REASON
  if [ "$verdict" != eligible ]; then
    since=$(verdict_since "$log_id" "$verdict" "$RV_DETAIL")
    if [ -n "$RV_NEXT" ] && [ "$RV_NEXT" -gt "$(now)" ]; then next=$RV_NEXT; fi
  fi
  # An off switch is the blocker of every session it covers: a pass logs it and
  # judges none of them.
  if [ "$verdict" != skip ]; then
    if off_switch; then
      verdict=ineligible reason=$OFF_HOME next=
      since=$(verdict_since home off "$OFF_HOME")
    elif [ "$kind" = primary ] && primary_off; then
      verdict=ineligible reason=$OFF_PRIMARY next=
      since=$(verdict_since primary off "$OFF_PRIMARY")
    fi
  fi
  [ "${4:-0}" = 1 ] || threshold=$(threshold_tokens "$id" "$kind")
  if [ -n "$RV_TOKENS" ]; then
    case "$RV_SRC" in
      statusline|stop) source=gauge ;;
      transcript) source=transcript ;;
    esac
  fi
  if last=$(last_attempt "$id"); then at=${last%% *} outcome=${last#* }; fi
  quiet=$(quiet_minutes "$id" "$kind")
  case "$kind" in
    ship|scout)
      status_line_verb "$(last_status_line "$STATE/$id.status")" verb
      case "$verb" in done|failed) finished=true ;; esac
      ;;
  esac
  [ "$kind" != ship ] || kind=crewmate
  jq -n -c --arg id "$id" --arg kind "$kind" --argjson finished "$finished" \
    --argjson tokens "$(json_number "$RV_TOKENS")" --argjson threshold "$(json_number "$threshold")" \
    --arg source "$source" --arg verdict "$verdict" --arg reason "$reason" \
    --argjson since "$(json_number "$since")" --argjson next "$(json_number "$next")" \
    --arg outcome "$outcome" --argjson at "$(json_number "$at")" --argjson quiet "$(json_number "$quiet")" '
    def opt: if . == "" then null else . end;
    {id: $id, kind: $kind, finished: $finished, tokens: $tokens, threshold: $threshold,
     size_source: ($source | opt), verdict: $verdict, reason: $reason, held_since: $since,
     next_try_at: $next, last_outcome: ($outcome | opt), last_outcome_at: $at, quiet_minutes: $quiet}'
}

# The whole JSON report ("The JSON report" in the header).
report_json() {
  local meta id kind off=false rows='' row
  command -v jq >/dev/null 2>&1 || { echo "error: report --json needs jq" >&2; exit 1; }
  ! off_switch || off=true
  if ! conf_load; then
    jq -n --argjson now "$(now)" --argjson off "$off" --arg err "$CONF_ERR" \
      '{schema: "fm-rollover-report.v1", generated_at: $now, off: $off, config_error: $err, sessions: null}'
    exit 1
  fi
  # Only a Claude session records its id beside the lock.
  if [ -s "$STATE/.lock-session" ] || [ -e "$STATE/.primary-control" ] || [ -L "$STATE/.primary-control" ]; then
    if [ -f "$FM_HOME/.fm-secondmate-home" ] && ! leader_opt_in "$FM_HOME"; then
      primary_fields
      rv skip "$ROLLED_BY_PARENT"
      row=$(json_session primary primary self 1)
    else
      judge_primary
      row=$(json_session primary primary primary)
    fi
    [ -n "$row" ] || { echo "error: could not report this home's own session" >&2; exit 1; }
    rows="$row
"
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|primary|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$(fm_meta_get "$meta" harness)" in claude*) ;; *) continue ;; esac
    kind=$(fm_meta_get "$meta" kind)
    judge "$id"
    row=$(json_session "$id" "${kind:-ship}" "$id")
    [ -n "$row" ] || { echo "error: could not report $id" >&2; exit 1; }
    rows="$rows$row
"
  done
  printf '%s' "$rows" | jq -s --argjson now "$(now)" --argjson off "$off" \
    '{schema: "fm-rollover-report.v1", generated_at: $now, off: $off, config_error: null, sessions: .}'
}

# The report: every Claude session over its threshold, and every one rolled in
# the last day, one line each. Read-only; it judges each session as a pass does.
cmd_report() {
  local meta id over='' rolled='' last ts
  case "$#:${1:-}" in
    0:|1:) ;;
    1:--json) report_json; return ;;
    *:-h|*:--help) usage; exit 0 ;;
    *) echo "error: report takes only --json" >&2; exit 2 ;;
  esac
  if off_switch; then echo "rollover is off: config/rollover-off is present, so no session is rolled"; fi
  conf_load || { echo "config-error: $CONF_ERR"; exit 1; }
  if printf '%s' "$CONF_LINES" | grep -q '^threshold	'; then
    echo "config/rollover has a \`threshold\` line, which is ignored: the roll threshold is a token count now (\`threshold-tokens\`, default 250000)"
  fi
  # This home's own session, when it is the primary or an opted-in leader and is registered.
  if [ ! -f "$FM_HOME/.fm-secondmate-home" ] || leader_opt_in "$FM_HOME"; then
    judge_primary
    if [ "$RV_OVER" = 1 ]; then
      over="$over$(report_line primary)
"
    fi
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    judge "$id"
    [ -n "$RV_KIND" ] || continue
    task_over "$id" && continue
    if [ "$RV_OVER" = 1 ]; then
      over="$over$(report_line "$id")
"
    elif last=$(last_attempt_text "$id"); then
      [ "$RV_SRC" != transcript ] || last="$last; $SIZE_FROM_TRANSCRIPT"
      # A rolled session under its threshold now: show how its last attempt ended
      # when that was in the last day.
      ts=$(grep -F -- " id=$id " "$RDIR/audit.log" 2>/dev/null | tail -n 1 | sed -n 's/^ts=\([0-9]*\) .*/\1/p')
      [ -n "$ts" ] && [ $(( $(now) - ts )) -lt 86400 ] || continue
      rolled="$rolled$(printf '%s | %s | %s of %s tokens | under its threshold now | last attempt: %s' "$id" "$RV_KIND" "${RV_TOKENS:-?}" "${RV_THRESHOLD:-?}" "$last")
"
    fi
  done
  printf 'rollover report, %s: %s over their threshold, %s rolled in the last day\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$(printf '%s' "$over" | grep -c .)" "$(printf '%s' "$rolled" | grep -c .)"
  [ -z "$over" ] || printf '%s' "$over"
  [ -z "$rolled" ] || printf '%s' "$rolled"
  return 0
}

# --- tick ----------------------------------------------------------------------

start_roll() {  # <id>|--primary
  local monitor_was_on=0
  case $- in *m*) monitor_was_on=1 ;; esac
  # Its own process group and nohup, so the roll outlives this pass and the
  # watcher cycle that started it; a roll waits many minutes on the session.
  set -m 2>/dev/null || true
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" \
    nohup "$SCRIPT_DIR/fm-rollover.sh" roll "$1" >/dev/null 2>&1 </dev/null &
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
}

cmd_tick() {
  local meta id started=0 own would best='' best_detail='' best_cache='' best_age=0
  mkdir -p "$RDIR" || return 1
  rotate_log
  if off_switch; then
    rlog_verdict home off "$OFF_HOME"
    return 0
  fi
  if ! conf_load; then
    rlog_verdict home config-error "$CONF_ERR; no session is rolled until it is fixed"
    return 0
  fi
  rlog_verdict home on "$(live_summary)"
  own=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null)
  if [ -f "$FM_HOME/.fm-secondmate-home" ] && ! leader_opt_in "$FM_HOME"; then
    [ -z "$own" ] || rlog_verdict self skip "$ROLLED_BY_PARENT"
  elif tick_primary; then
    started=1
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    judge "$id"
    parent_presence "$id"
    track_over "$id"
    if [ "$RV_CODE" != eligible ]; then
      rlog_verdict "$id" "$RV_CODE" "$RV_DETAIL"
      continue
    fi
    if ! live_for "$id" "$RV_KIND"; then
      if [ "$RV_KIND" = secondmate ]; then
        would="it would be asked for its pointer document and the whole stow, restarted through fm-secondmate-restart.sh after its own answer, and its successor checked"
      else
        would="it would be asked, through its steering inbox, to write everything down and its note at a safe stopping point, relaunched through fm-control.sh relaunch --note-file after its own answer, and its successor checked"
      fi
      rlog_verdict "$id" dry-run "would roll: $RV_DETAIL; $would; nothing was sent"
      continue
    fi
    if [ "$started" -eq 1 ] || roll_running; then
      rlog_verdict "$id" waiting "eligible, but another roll in this home is under way"
      continue
    fi
    # Only one roll runs at a time, so of the eligible live sessions the one whose
    # prompt cache is warm but oldest (closest to going cold) goes first, before
    # waiting lets it go cold; every other tie keeps this order.
    if [ -n "$best" ] && [ "$RV_CACHE" = warm ] && { [ "$best_cache" != warm ] || [ "$RV_CACHE_AGE" -gt "$best_age" ]; }; then
      rlog_verdict "$best" waiting "eligible, but another roll in this home is under way"
      best=''
    elif [ -n "$best" ]; then
      rlog_verdict "$id" waiting "eligible, but another roll in this home is under way"
      continue
    fi
    best=$id best_detail=$RV_DETAIL best_cache=$RV_CACHE best_age=$RV_CACHE_AGE
  done
  if [ -n "$best" ]; then
    rlog_verdict "$best" rolling "starting a live roll: $best_detail"
    start_roll "$best"
  fi
  return 0
}

cmd_check() {  # <id>|--primary
  local id=${1:-}
  if [ "$id" = --primary ]; then
    if off_switch; then echo "off: config/rollover-off is present"; exit 1; fi
    if primary_off; then echo "off: config/rollover-primary-off is present"; exit 1; fi
    conf_load || { echo "config-error: $CONF_ERR"; exit 1; }
    judge_primary
    if [ "$RV_CODE" = eligible ] && ! primary_live; then
      printf 'eligible: %s (dry-run: config/rollover-primary-live is absent)\n' "$RV_DETAIL"
    else
      printf '%s: %s\n' "$RV_CODE" "$RV_DETAIL"
    fi
    [ "$RV_CODE" = eligible ]
    exit
  fi
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: check needs a task id" >&2; exit 2 ;; esac
  if off_switch; then echo "off: config/rollover-off is present"; exit 1; fi
  conf_load || { echo "config-error: $CONF_ERR"; exit 1; }
  judge "$id"
  if [ "$RV_CODE" = eligible ] && ! live_for "$id" "$RV_KIND"; then
    printf 'eligible: %s (dry-run: config/%s does not cover it)\n' "$RV_DETAIL" "$(live_name "$RV_KIND")"
  else
    printf '%s: %s\n' "$RV_CODE" "$RV_DETAIL"
  fi
  [ "$RV_CODE" = eligible ]
}

# --- gate ----------------------------------------------------------------------

# Prints the first of the newline-separated <paths> that <document> does not
# name and returns 0; returns 1 when it names each.
unnamed_path() {  # <document> <paths>
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    grep -qF -- "$path" "$1" || { printf '%s' "$path"; return 0; }
  done <<EOF
$2
EOF
  return 1
}

# One read of the pre-restart gate for <id>, whose scope judge_scope set.
# Returns 0 to restart now, 1 to refuse, and 2 to keep waiting, with RV_DETAIL
# saying why. A second mate's ready answer is done and <document> its pointer
# document; a worker's is paused and <document> its note. <asked> is when the
# request went out, which a scout's report must postdate.
# 0, with the reason, when the scout's report was not written since <asked-epoch>.
report_fault() {  # <id> <asked-epoch>
  local report="$DATA/$1/report.md" mtime
  mtime=$(fm_path_mtime "$report" 2>/dev/null) || mtime=0
  if [ ! -f "$report" ] || [ -L "$report" ] || [ ! -s "$report" ] || [ "${mtime:-0}" -lt "$2" ]; then
    printf 'its report at %s was not written since the request, so its findings would stay only in the conversation' "$report"
    return 0
  fi
  return 1
}

gate_once() {  # <id> <corr> <document> <asked-epoch>
  local id=$1 corr=$2 doc=$3 asked=$4 answer verb ready='done' paper='pointer document' where=home path req_bg listed fault
  RV_FAULT=''
  if [ "$RV_KIND" != secondmate ]; then
    ready=paused paper=note where=worktree
  fi
  if off_switch; then RV_DETAIL="the off switch config/rollover-off is present"; return 1; fi
  # The first correlated line released the wait; the latest one is the
  # session's actual answer, so an early acknowledgement is not enough.
  answer=$(last_answer "$STATE/$id.status" "$corr")
  [ -n "$answer" ] || { RV_DETAIL="no correlated answer is on its status log"; return 1; }
  status_line_verb "$answer" verb
  case "$verb:$RV_KIND" in
    "$ready":*) ;;
    blocked:*|needs-decision:*|failed:*)
      RV_DETAIL="it answered $verb: $(status_line_note "$answer")"; return 1 ;;
    done:ship|done:scout)
      RV_DETAIL="it answered done, which on its status log means its task is finished"; return 1 ;;
    working:ship|working:scout)
      RV_DETAIL="it declined for now: $(status_line_note "$answer")"; return 1 ;;
    *) RV_DETAIL="its latest answer is a '${verb:-unrecognized}' line, not $ready"; return 2 ;;
  esac
  # After a correction request, the answer that drew it does not count again:
  # the gate reads the note once a newer answer line arrives.
  if [ -n "$FIX_FROM" ] && [ "$answer" = "$FIX_FROM" ]; then
    RV_DETAIL="waiting for its corrected note"; return 2
  fi
  if [ ! -f "$doc" ] || [ -L "$doc" ] || [ ! -s "$doc" ]; then
    RV_DETAIL="it answered $ready but wrote no $paper at $doc"; return 1
  fi
  if [ "$RV_KIND" != secondmate ] && fault=$(note_shape_fault "$doc"); then
    RV_DETAIL="its $paper $fault"; RV_FAULT=shape; return 1
  fi
  if ! RV_DIRTY=$(git -C "$RV_DIR" status --porcelain 2>/dev/null | cut -c4-); then
    RV_DETAIL="its $where's uncommitted changes cannot be read"; return 1
  fi
  # A second mate's pointer document is all its successor reads, so it must name
  # every uncommitted path. A worker's successor also reads the facts block the
  # code writes at restart time (handoff_facts), which lists them, so a worker's
  # note is never held for omitting one.
  if [ "$RV_KIND" = secondmate ] && path=$(unnamed_path "$doc" "$RV_DIRTY"); then
    RV_DETAIL="its $paper does not name the uncommitted path $path"; return 1
  fi
  if [ "$RV_KIND" != secondmate ]; then
    # A worker that answered and then went on writing status lines did not stop.
    if [ "$(last_status_line "$STATE/$id.status")" != "$answer" ]; then
      RV_DETAIL="it wrote another status line after its answer, so it did not stop for the restart"; return 1
    fi
  fi
  if [ "$RV_KIND" = scout ] && fault=$(report_fault "$id" "$asked"); then
    RV_DETAIL=$fault; return 1
  fi
  # A session that had background tasks when asked owes a restart list: as many
  # entries as the gauge counted. Structural only; no entry is matched to a task.
  req_bg=$(request_bg "$id") || { RV_DETAIL="its request-time background-task record is unreadable"; return 1; }
  case "$req_bg" in -) req_bg=0 ;; esac
  listed=$(fm_rollover_restart_list_entries "$doc")
  if [ "$req_bg" -gt 0 ] && [ "$listed" -lt "$req_bg" ]; then
    RV_DETAIL="its $paper has $listed entries under \"## Restart list\", but the session had $req_bg background tasks when it was asked"; return 1
  fi
  # The answer's own time when its line carries one, else the status log's last
  # write, which the answer's line is at or before.
  GATE_ANSWER_TS=$(status_line_at_epoch "$answer") || GATE_ANSWER_TS=$(fm_path_mtime "$STATE/$id.status" 2>/dev/null) || GATE_ANSWER_TS=0
  RV_SID=
  judge_quiet "$id" gate || return 2
  # Whatever the Stop record still counts as running ends with the restart, so
  # each such task needs a list entry (the command that starts it again, or why
  # none is needed). That is the safety property: nothing is stopped while the
  # session holds work its successor has no way to start again.
  if [ "$RV_BG" -gt 0 ] && [ "$listed" -lt "$RV_BG" ]; then
    RV_DETAIL="$RV_BG background tasks were still running when it answered, and its $paper has $listed entries under \"## Restart list\" (each task still running ends with the restart and needs an entry: the command that starts it again, or \"not needed: <why>\")"
    return 1
  fi
  return 0
}

cmd_gate() {  # <id> --corr <corr> --handoff <path>
  local id=${1:-} corr='' handoff='' deadline rc
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --corr) corr=${2:-}; shift 2 || shift ;;
      --handoff) handoff=${2:-}; shift 2 || shift ;;
      *) echo "error: unexpected argument '$1'" >&2; exit 2 ;;
    esac
  done
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: gate needs a task id" >&2; exit 2 ;; esac
  [ -n "$corr" ] && [ -n "$handoff" ] || { echo "error: gate needs --corr and --handoff" >&2; exit 2; }
  judge_scope "$id" || { echo "$RV_DETAIL"; exit 1; }
  deadline=$(( $(now) + IDLE_WAIT ))
  while :; do
    gate_once "$id" "$corr" "$handoff" 0
    rc=$?
    [ "$rc" -ne 0 ] || exit 0
    [ "$rc" -eq 2 ] || { echo "$RV_DETAIL"; exit 1; }
    [ "$(now)" -lt "$deadline" ] || { echo "after its answer, $RV_DETAIL (waited ${IDLE_WAIT}s)"; exit 1; }
    sleep "$POLL"
  done
}

# The gate's checks of the document alone, for the session to run before it
# answers (bin/fm-roll-finish.sh): the note's shape for a worker, the
# uncommitted paths for a second mate, and the restart-list count for both.
# Prints why the document would be refused and exits 1; prints nothing when not.
cmd_note_check() {  # <id> <document>
  local id=${1:-} doc=${2:-} kind home dirty path fault req_bg listed asked
  [ "$#" -eq 2 ] || { echo "error: note-check needs a task id and the document" >&2; exit 2; }
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: note-check needs a task id" >&2; exit 2 ;; esac
  [ -f "$STATE/$id.meta" ] || { echo "there is no task record for $id in $STATE"; exit 1; }
  kind=$(fm_meta_get "$STATE/$id.meta" kind)
  if [ ! -f "$doc" ] || [ -L "$doc" ] || [ ! -s "$doc" ]; then
    echo "there is no document at $doc (a regular, non-empty file)"; exit 1
  fi
  if [ "$kind" = secondmate ]; then
    home=$(fm_meta_get "$STATE/$id.meta" home)
    if ! dirty=$(git -C "$home" status --porcelain 2>/dev/null); then
      echo "the home's uncommitted changes cannot be read"; exit 1
    fi
    if path=$(unnamed_path "$doc" "$(printf '%s\n' "$dirty" | cut -c4-)"); then
      echo "the document does not name the uncommitted path $path"; exit 1
    fi
  elif fault=$(note_shape_fault "$doc"); then
    echo "the note $fault"; exit 1
  fi
  if [ "$kind" = scout ]; then
    asked=$(sed -n '2p' "$RDIR/$id.waiting" 2>/dev/null)
    case "$asked" in ''|*[!0-9]*) asked=0 ;; esac
    if fault=$(report_fault "$id" "$asked"); then echo "$fault"; exit 1; fi
  fi
  req_bg=$(request_bg "$id") || { echo "the request-time background-task record is unreadable"; exit 1; }
  case "$req_bg" in -) req_bg=0 ;; esac
  listed=$(fm_rollover_restart_list_entries "$doc")
  if [ "$req_bg" -gt 0 ] && [ "$listed" -lt "$req_bg" ]; then
    echo "the document has $listed entries under \"## Restart list\", but $req_bg background tasks ran when it was asked"; exit 1
  fi
  exit 0
}

# The latest line on <status-file> that answers <corr>.
last_answer() {  # <status-file> <corr>
  local line last=''
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    fm_pending_reply_line_resolves "$line" "$2" && last=$line
  done <<EOF
$(grep -F -- "$2" "$1" 2>/dev/null)
EOF
  printf '%s' "$last"
}

# --- roll ----------------------------------------------------------------------

verify_request() {  # <verify-path>
  printf '%s\n' "Context rollover check: you are the successor of a session that was just restarted. Answer from your session-start output only; do not open data/learnings.md or data/captain.md for this. Write $1 with exactly these three lines:"
  printf '%s\n' "handoff: <the pointer document path the first line of your session start named, or NONE>"
  printf '%s\n' "learnings: <the last non-empty line of data/learnings.md exactly as your session start printed it; ABSENT if it printed that file as absent; NOT SEEN if your context does not show it>"
  printf '%s\n' "captain: <the same for data/captain.md>"
  printf '%s\n' "Then reply on your parent channel with a done line saying it is written."
}

# The worker variant of the rollover request; the header's Workers paragraph
# says why it differs from the second mate's (bin/fm-secondmate-restart-lib.sh)
# and "The note" paragraph owns the note's shape. It has the worker read the
# facts in one call (bin/fm-roll-facts.sh, which names the lean or full case)
# and finish in one call (bin/fm-roll-finish.sh), because every model call of a
# session being rolled re-reads its whole conversation. <dirty-paths> is the
# worktree's uncommitted paths, one per line, which the note must say the reason
# for. <bg> is the session's background-task count as the request goes out; the
# note's restart list must have that many entries. <mode> is how the note is
# asked for: update (start from the previous rollover note), fresh (the same,
# but written from scratch), or first (there is no previous rollover note).
# <brief> is the worker's instructions file, where the previous note is the last
# block between the markers.
worker_request() {  # <kind> <corr> <note> <report> [<dirty-paths>] [<bg>] [<mode>] [<brief>] [<inbox>]
  local kind=$1 corr=$2 note=$3 report=$4 dirty=${5:-} bg=${6:-} mode=${7:-first} brief=${8:-} inbox=${9:-} named h heads=''
  for h in "${NOTE_HEADINGS[@]}"; do heads="${heads:+$heads, }\"## $h\""; done
  printf '%s\n' "$FM_TASK_INBOX_ROLLOVER_HEAD, so firstmate will restart you to save tokens. The restart keeps your local copy, every commit, and every uncommitted change, and drops this conversation: your successor starts from your instructions, a facts block that firstmate reads at restart time and adds above your note, and the note you write now. Finish the step you are on without starting another, then do these in order. Every model call now re-reads your whole conversation, so use as few as you can: put independent commands and checks in the same turn."
  printf '%s\n' "1. Run this once: $(fm_roll_command fm-roll-facts.sh "$note" ${inbox:+"FM_TASK_INBOX=$inbox"})"
  printf '%s\n' "   It acknowledges this message, so do not do that yourself, and prints in one result what your note needs - your local copy's git state, your status log, open decisions, unread messages, pending replies, background tasks and cron jobs - and which note case applies, lean or full. Do not check any of those one by one."
  printf '%s\n' "2. Write down everything that exists only in this conversation. Commit finished work on your branch where your instructions allow it (do not push for this), and put the rest - decisions and why, what you tried that failed, and every instruction firstmate or the captain gave you directly in this conversation - into the note below."
  if [ "$kind" = scout ]; then
    printf '%s\n' "   Also write everything you have found so far into your report at $report, marking what is still unfinished; you will not be restarted until that report is written."
  fi
  printf '%s\n' "3. Write the note for your successor at $note, at most $NOTE_MAX bytes (aim for $NOTE_TARGET). One title line, \"# Hand-off: <task id>, <short title>\", then exactly these headings in this order, each with at least one line (write none under a heading that has nothing): $heads. After them come \"## Restart list\" and \"## Uncommitted changes\", only where the lines below ask for them."
  printf '%s\n' "   Lean case: nothing is uncommitted, running or open, so leave out only what git, your status log or your report already shows. Everything that exists only in this conversation stays: asks and instructions, your reasoning, what you tried that failed, exact ids, what you did not check, the next step, and anything surprising. Keep every heading, write none under each that then has nothing, and aim for under $NOTE_LEAN_TARGET bytes. Full case: fill every heading as described next."
  printf '%s\n' "   \"## Pending asks\": every ask, decision, or instruction still open, one line each - what it is, who gave it, and the captain's exact words when they are his - including everything firstmate or the captain told you only in this conversation. \"## Done\": each finished item as one line, done: <what> | evidence: <path or commit>. \"## In progress\": the step you are on, each half-done item and what it needs, and what you tried that failed and why. \"## Next\": numbered, at most 6, item 1 runnable now, commands copied exactly. \"## Constraints\": the rules and decisions that still bind you, one line each, citing the entry in data/learnings.md or data/captain.md when there is one and stating the rule in full when there is not. \"## Exact ids\": the ids, paths, hashes, commands, and URLs your successor needs verbatim that the facts block does not hold. \"## Unverified\": what you believe but did not check, each with the one command that checks it, or none."
  printf '%s\n' "   Do not write the branch head, the ahead and behind counts, task status, or steering inbox state: firstmate reads those from the repository and your status log at restart time and puts them above your note. It also lists there the last $FILES_USED_MAX files this session used, so name a file in your note only to say why it matters. Never write a line that is only $NOTE_BEGIN or $NOTE_END, and never copy the \"Facts at roll time\" block or the paragraph above it: firstmate writes those at every restart. Nothing sensitive - no secrets, credentials, tokens, or personal data."
  case "$mode" in
    update)
      printf '%s\n' "   This task has rolled over before, so keep one note current instead of starting over. Your instructions end with your previous rollover note, between the lines $NOTE_BEGIN and $NOTE_END${brief:+ (also the last such block in $brief)}.${brief:+ If it is no longer in this conversation, read it there in the same turn as the facts.} Copy its own text, from its \"# Hand-off\" title line to the end of that block, to $note and edit it in place: keep every open ask and every constraint that still holds; move each item that has finished since into \"## Done\" as one line with its evidence; bring \"## In progress\", \"## Next\", and \"## Exact ids\" to where you are now; delete what no longer holds. Once the note passes $NOTE_TARGET bytes, drop the oldest \"## Done\" lines first. Build \"## Restart list\" and \"## Uncommitted changes\" from the present, never from the previous note."
      ;;
    fresh)
      printf '%s\n' "   Write this note from scratch: do not copy or edit the previous rollover note in your instructions (between the lines $NOTE_BEGIN and $NOTE_END). Write it from what you know and from the files in your local copy, with the same headings and limits, so that nothing the old note carried that is no longer true comes along."
      ;;
    *)
      printf '%s\n' "   This is the first rollover note for this task, so write it from what you know and from the files, under the headings above. Your next successor will start from it and keep it current."
      ;;
  esac
  printf '%s\n' "   If this message reached you in the middle of a turn, that is expected: finish the step you are on, then write the note."
  if [ -n "$dirty" ]; then
    named=$(printf '%s\n' "$dirty" | sed '/^$/d' | paste -sd ',' - | sed 's/,/, /g')
    printf '%s\n' "   Your local copy has uncommitted changes ($named). Firstmate lists their paths for your successor in the facts block, so do not copy the paths. Under a heading \"## Uncommitted changes\" in that note, say why they stay uncommitted and what each group of them is for."
  fi
  printf '%s\n' "   $(fm_rollover_restart_list_text "that note" "$bg") A cron job or scheduled wake-up ends with the restart too, so list each one the facts name and each one you made since your last turn ended, which they cannot show. Put the line \"Start each entry below again first, then continue.\" directly above that heading, since your successor reads this note as part of its instructions."
  printf '%s\n' "4. A run you started and are waiting on (tests, a build, a validation) is part of the step you are on: let it finish and read its result first. Then stop the background tasks and monitors you can stop without losing work (any still running when you answer ends with the restart, so it must be on your restart list)."
  printf '%s\n' "5. Finish with this command, in the same turn as writing the note and after it: $(fm_roll_command fm-roll-finish.sh "$note" ${inbox:+"FM_TASK_INBOX=$inbox"})"
  printf '%s\n' "   It checks the note and appends your ready answer to your status log (paused [corr=$corr] [at=<epoch>]: ready for the context rollover; note at $note), so do not write that line yourself. If it refuses, it says why and changes nothing: do what it says. Then end your turn without starting new work."
  printf '%s\n' "   If a command cannot run at all (your permission mode refuses it), do its part by hand: check your git state and status log yourself, acknowledge this message the usual way, and append that ready line yourself."
  printf '%s\n' "Never answer with done: on your status log that means your task is finished. If you cannot stop safely now - mid-change, a validation run under way, or something you cannot write down - do not run the finish command: acknowledge this message the usual way if step 1 has not, append working [corr=$corr] [at=<epoch>]: not ready for the context rollover: <why>, and carry on; firstmate asks again later."
}

# A worker that answered paused stopped for a restart that is not coming; tell
# it so, once, so it does not sit idle. Any other answer left it working.
call_off() {  # <id> <corr> <reason>
  local answer verb
  answer=$(last_answer "$STATE/$1.status" "$2")
  status_line_verb "$answer" verb
  [ "$verb" = paused ] || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$1" \
    "Context rollover called off: $3. You are not being restarted now, so carry on with your task from where you stopped; leave the note where it is." \
    >/dev/null 2>&1 || rlog "$1" "the call-off message could not be delivered"
}

# The record of <id>'s steering inbox that carries the request <corr> while the
# worker has not read it (its acknowledgement moves a record to handled/); fails
# when the worker has read it. Only this request counts, never another steer.
request_unread() {  # <id> <corr>
  local rec
  for rec in "$(fm_task_inbox_dir "$STATE" "$1")"/*.msg; do
    [ -f "$rec" ] || continue
    grep -qF -- "$2" "$rec" 2>/dev/null || continue
    printf '%s' "$rec"
    return 0
  done
  return 1
}

# The record bin/fm-roll-finish.sh reads to see that this roll still waits
# (bin/fm-roll-request-lib.sh owns it). <id> is .primary for this home's own
# session.
ROLL_WAITING=''
roll_wait_begin() {  # <id> <note> <asked-epoch>
  ROLL_WAITING=$1
  fm_roll_wait_begin "$STATE" "$1" "$2" "$3"
}
roll_wait_end() {
  [ -z "$ROLL_WAITING" ] || fm_roll_wait_end "$STATE" "$ROLL_WAITING"
  ROLL_WAITING=''
}

# Take back a request the roll will not follow through on. A request the worker
# has not read is moved to handled/, so its doorbell finds nothing to act on; one
# it has read (or read just now) gets one message that calls it off and says how
# to undo what the request had it stop.
withdraw_request() {  # <id> <corr> <reason>
  local rec handled
  roll_wait_end
  if rec=$(request_unread "$1" "$2"); then
    handled=$(fm_task_inbox_handled_dir "$STATE" "$1")
    if mkdir -p "$handled" && mv -f "$rec" "$handled/${rec##*/}" 2>/dev/null; then
      rlog "$1" "withdrew its unread rollover request ${rec##*/}: $3"
      return 0
    fi
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$1" \
    "Context rollover withdrawn: $3. You are not being restarted now. If you already stopped background tasks or paused for it, start them again from the restart list in your note and carry on with your task from where you stopped." \
    >/dev/null 2>&1 || rlog "$1" "the withdrawal message could not be delivered"
}

# --- the hand-off note: how it is asked for, its shape, facts, wrapper, score ----

# The number of finished rolls after which a worker is asked for a from-scratch
# note instead of an update: FM_ROLLOVER_FRESH_EVERY when it is a number, else
# the `fresh-every` line for <id> in config/rollover, else 0 (off).
fresh_every() {  # <id>
  local v=${FM_ROLLOVER_FRESH_EVERY:-}
  case "$v" in ''|*[!0-9]*) v=$(conf_get fresh-every "$1" 0) ;; esac
  printf '%s' "$((10#${v:-0}))"
}

# How this roll asks <id> for its note: fresh when `fresh-every` is N above 0
# and this roll is the Nth, 2Nth, and so on (the finished rolls in <id>.sizes,
# plus this one); else update when the task's instructions already end in a
# rollover note; else first.
note_mode() {  # <id>
  local n rolls
  n=$(fresh_every "$1")
  if [ "$n" -gt 0 ]; then
    rolls=$(grep -c . "$RDIR/$1.sizes" 2>/dev/null) || rolls=0
    [ $(( (rolls + 1) % n )) -ne 0 ] || { printf fresh; return 0; }
  fi
  if grep -qxF -- "$NOTE_BEGIN" "$DATA/$1/brief.md" 2>/dev/null; then
    printf update
  else
    printf first
  fi
}

# Prints why <note> is not in the fixed shape and returns 0; returns 1 when it is.
note_shape_fault() {  # <note>
  local f=$1 size h
  size=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  if [ "$size" -gt "$NOTE_MAX" ]; then
    printf 'is %s bytes, over the %s-byte limit' "$size" "$NOTE_MAX"
    return 0
  fi
  for h in "${NOTE_HEADINGS[@]}"; do
    grep -qiE "^## $h([[:space:]]|\$)" "$f" || { printf 'has no "## %s" heading' "$h"; return 0; }
  done
  # A block only firstmate writes would put a stale copy in the successor's
  # instructions, and a marker line would break the replacement of this note.
  if grep -qE "^($NOTE_BEGIN|$NOTE_END|## Facts at roll time)" "$f"; then
    printf 'carries a block only firstmate writes (a fm-rollover-note marker line or the "Facts at roll time" block)'
    return 0
  fi
  return 1
}

# One correction request for a note that is not in the fixed shape. FIX_FROM is
# the answer that drew it, which gate_once ignores until a newer one arrives.
FIX_FROM=''
fix_note() {  # <id> <corr> <note> <fault>
  local heads='' h
  for h in "${NOTE_HEADINGS[@]}"; do heads="${heads:+$heads, }$h"; done
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$1" \
    "Context rollover correction: your note $3 $4. Fix it in place: one title line, then the headings $heads, plus Restart list and Uncommitted changes where they apply, in at most $NOTE_MAX bytes. Cut finished history first (the oldest Done lines); keep every open ask, every instruction you were given only in conversation, and every exact id; remove any marker line or Facts block you copied. Then append once more: paused [corr=$2] [at=<epoch>]: note fixed at $3" \
    >/dev/null 2>&1 || rlog "$1" "the correction message could not be delivered"
}

# The paragraph every successor reads first, written once by code.
handoff_wrapper() {
  printf '%s\n' "**You are the successor of this task's previous session.** Firstmate restarted it because its context was full. Your instructions above still bind you. The block \"Facts at roll time\" was read by firstmate from the repository, the status log and the replaced session's log at the moment of the restart: trust it over the prose below it. The prose is your predecessor's account: it is right about what that session saw, and may be out of date about anything outside this local copy, so check only what is under \"Unverified\" or what the facts contradict. Do not redo anything listed under \"Done\": its evidence is named. Do not wait for anyone to say go: begin with item 1 under \"Next\" now. Your tools and permissions are exactly what they were."
}

# The Claude log of session <id>, as its gauge record names it; fails when no
# record names an absolute .jsonl path.
session_log_path() {  # <session-id>
  local f p
  for f in "$STATE/ctx/$1.json" "$STATE/ctx/$1.stop.json"; do
    p=$(jq -r '.transcript_path // empty' "$f" 2>/dev/null) || p=
    case "$p" in /*.jsonl) printf '%s' "$p"; return 0 ;; esac
  done
  return 1
}

# The two jq programs of session_files_used. The first reads the log line by
# line and keeps, of the main conversation, each compaction and the paths each
# tool call names, so no file body is held. The second turns what follows the
# last compaction into names, newest first and without repeats.
files_used_calls_jq() {
  cat <<'JQ'
def words:
  (split("<<")[0] // "")
  # Blanks and shell operators become spaces, then one literal split: a regex
  # split takes quadratic time on a long command.
  | explode
  | map(if . <= 32 or . == 38 or . == 59 or . == 60 or . == 61 or . == 62 or . == 124 then 32 else . end)
  | implode
  | split(" ")[]
  # Judged before quotes and brackets cut it apart, since what is left of a word
  # that goes on after a variable or a substitution names another file.
  | select(contains("/") and ((contains("$") or contains("*") or contains("://")) | not))
  | select((split("\"") | join("") | split("'") | join("")
            | contains(")/") or (.[1:] | contains("`/"))) | not)
  | split("\"")[] | split("'")[] | split("(")[] | split(")")[] | split("`")[]
  | select(length <= 4096 and contains("/") and test("\\.[A-Za-z0-9]+$"));
fromjson? | select(type == "object")
| {},
  (select(.isSidechain != true)
   | if .type == "system" and .subtype == "compact_boundary" then {compact: true}
     elif .type == "assistant" then
       .cwd as $cwd
       | .message.content? | arrays | .[] | select(type == "object" and .type == "tool_use")
       | .name as $tool | .input | objects
       | {cwd: $cwd, paths: [(.file_path, .notebook_path | strings),
                             (select($tool == "Bash") | .command | strings | words)]}
     else empty end)
JQ
}

files_used_names_jq() {
  cat <<'JQ'
def norm:
  reduce (split("/")[] | select(. != "" and . != ".")) as $s
    ([]; if $s == ".." then .[:-1] else . + [$s] end)
  | "/" + join("/");
# What the successor reads anyway, and names shaped like credentials.
def left_out:
  test("/handoffs/|\\.inbox/|/operational-inbox/")
  or (split("/") | last // ""
      | test("^((brief|launch-brief|CLAUDE|AGENTS)\\.md$|\\.env|secrets\\.)|\\.(status|pem|key)$"));
# The successor's brief holds these names, and the spawn's Herdr check refuses a
# brief that holds one of these spellings anywhere (bin/fm-spawn.sh).
def refused_at_spawn:
  test("bin/fm-herdr-lab\\.sh|(^|[^0-9A-Za-z_])herdr\\s+(session|server)\\s+(start|stop|delete|restart|reload-config|live-handoff)($|[^0-9A-Za-z_-])");
if length == 0 then error("no record in the log") else . end
| . as $all
| (([range(length) | select($all[.].compact)] | last) // -1) as $cut
| [ $all[$cut + 1:] | reverse | .[]
    | .cwd as $cwd | .paths[]?
    | if startswith("/") then .
      elif ($cwd | type) == "string" then $cwd + "/" + .
      else empty end
    | norm
    | select(left_out | not)
    | ltrimstr($wt + "/")
    | select(refused_at_spawn | not)
    | select((test("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}\\x{FE00}-\\x{FE0F}\\x{E0000}-\\x{E0FFF}]") | not)
             and utf8bytelength <= 240) ]
| to_entries | group_by(.value) | map(min_by(.key)) | sort_by(.key) | .[].value
JQ
}

# Whether <path> is one of the scripts that the roll request, the instructions
# and the inbox notices have a worker run or source, which say nothing about its
# task. The request names this tree's copy; the instructions and the notices name
# the copy under the root that started the worker, FM_ROOT.
own_script() {  # <path>
  local base=${1##*/}
  case "$base" in
    fm-roll-facts.sh|fm-roll-finish.sh|fm-fleet-ledger.sh|fm-watch-doorbell.sh) ;;
    fm-task-inbox-ack.sh|fm-task-inbox-lib.sh|fm-captain-hold.sh) ;;
    *) return 1 ;;
  esac
  [ "$1" -ef "$SCRIPT_DIR/$base" ] || [ "$1" -ef "$FM_ROOT/bin/$base" ]
}

# Every file the session whose log is <log> used, one name per line, newest
# first and without repeats; the caller caps the list. They are the paths the
# tool calls of its main conversation named since its last compaction, read from
# the last 32 MiB of the log: file_path or notebook_path, and, of a Bash command
# up to its first "<<", each word that holds a "/" and ends in a file extension,
# but nothing of a word that holds "$", "*" or "://" or goes on after a command
# substitution. A path stays only while it is a file, and is printed relative to
# <worktree> when under it. Since these lines go into the successor's
# instructions, a name with a control, invisible format or variation selector
# character or over 240 bytes is dropped, as is what the successor reads anyway,
# what is shaped like a credential and what the spawn would refuse in its brief.
# Outside <worktree>, firstmate's own scripts (own_script) are left out too, so a
# worker whose task is firstmate still has its copies listed.
# Fails when the log cannot be read, a read of it passes FILES_USED_WAIT
# seconds, or it holds no record.
session_files_used() {  # <log> <worktree>
  local log=$1 wt=$2 names name file
  [ -f "$log" ] && [ -r "$log" ] || return 1
  [ -s "$log" ] || return 0
  names=$(
    set -o pipefail
    tail -c 33554432 "$log" \
      | fm_run_timed "$FILES_USED_WAIT" jq -R -c "$(files_used_calls_jq)" 2>/dev/null \
      | fm_run_timed "$FILES_USED_WAIT" jq -s -r --arg wt "$wt" "$(files_used_names_jq)" 2>/dev/null
  ) || return 1
  while IFS= read -r name; do
    case "$name" in
      '') continue ;;
      /*) file=$name; ! own_script "$file" || continue ;;
      *) file="$wt/$name" ;;
    esac
    [ ! -f "$file" ] || printf '%s\n' "$name"
  done <<EOF
$names
EOF
}

# What only code can know at the moment of the restart, read after the gate so
# it is current: the writer's own typed copies of these go stale or wrong. Needs
# the judge_* variables of the session just rolled.
handoff_facts() {  # <id>
  local id=$1 wt=$RV_DIR base cnt behind='?' ahead='?' dirty ndirty msgs log status used nused shown
  base=$(fm_roll_base_ref "$wt" "$STATE/$id.meta") || base=
  if [ -n "$base" ] && cnt=$(git -C "$wt" rev-list --left-right --count "$base...HEAD" 2>/dev/null); then
    behind=${cnt%%[[:space:]]*} ahead=${cnt##*[[:space:]]}
  fi
  dirty=$(git -C "$wt" status --porcelain 2>/dev/null)
  ndirty=$(printf '%s\n' "$dirty" | grep -c .)
  msgs=$(find "$(fm_task_inbox_dir "$STATE" "$id")" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' ')
  log=$(session_log_path "$RV_SID") || log=
  status=$(tail -n 3 "$STATE/$id.status" 2>/dev/null | cut -c1-240 | sed 's/^/    /')
  printf '## Facts at roll time (read by firstmate at %s)\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- the session you replace: %s, at %s%% of its %s-token window (%s tokens)%s.\n' \
    "$RV_SID" "${RV_PCT:-?}" "$RV_WINDOW" "$RV_TOKENS" "${log:+; its log is $log}"
  printf -- '- local copy %s: branch %s at %s, %s ahead of and %s behind %s.\n' \
    "$wt" "$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" "$(git -C "$wt" rev-parse --short=12 HEAD 2>/dev/null)" \
    "$ahead" "$behind" "${base:-no base branch that resolves}"
  # The paths come from git, not from the writer's note: the note only says why.
  if [ "$ndirty" -eq 0 ]; then
    printf -- '- uncommitted paths: none.\n'
  else
    printf -- '- uncommitted paths (%s, git status --porcelain read now; the note says why they are uncommitted):\n' "$ndirty"
    printf '%s\n' "$dirty" | sed -n '1,60p; 61{s/.*/    ... and more/;p;q;}' | sed '/^    \.\.\. and more$/!s/^/    /'
  fi
  # The names the successor would otherwise search for again. The indent keeps
  # any name from standing as a marker line or a heading.
  if [ -n "$log" ] && used=$(session_files_used "$log" "$wt"); then
    nused=$(printf '%s\n' "$used" | grep -c .)
    if [ "$nused" -eq 0 ]; then
      printf -- '- files the replaced session used last: none.\n'
    else
      shown=$nused
      [ "$shown" -le "$FILES_USED_MAX" ] || shown=$FILES_USED_MAX
      printf -- '- files the replaced session used last (newest first, %s of %s; names only, read the ones you need):\n' "$shown" "$nused"
      printf '%s\n' "$used" | sed -n "1,${shown}s/^/    /p"
    fi
  else
    printf -- '- files the replaced session used last: not known (its log could not be read).\n'
  fi
  printf -- '- task state: %s\n' "$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null | sed -n '1p' | cut -c1-240)"
  printf -- '- last status lines (the newest is this rollover'"'"'s own pause, not a task state):\n%s\n' "${status:-    none}"
  printf -- '- steering messages not yet handled: %s. Background tasks: %s when asked, %s still running when it answered (they ended with the restart: start each again from the "Restart list" in the note).\n\n' \
    "$msgs" "$(request_bg "$id" 2>/dev/null | sed 's/^-$/unknown/')" "${RV_BG:-?}"
}

# The jq program that scores a successor's first 10 assistant records; run it with
# jq -rs --arg own <own-note-stem> over the head of its session log. It prints
# counts only. A hand-off note (a .md under a handoffs/ folder) it reads that is
# not this roll's own counts as a chain read: its own note is in its instructions.
score_jq() {
  cat <<'JQ'
[.[] | select(.type=="assistant" or .type=="user")] as $ev
| [$ev[] | select(.type=="assistant")][0:10] as $a
| [$a[] | .message.content[]? | select(type=="object" and .type=="tool_use")] as $uses
| ($uses | map(.id)) as $ids
| [$ev[] | select(.type=="user") | .message.content | arrays | .[] | select(type=="object" and .type=="tool_result" and ((.tool_use_id as $i | $ids | index($i)) != null))] as $res
| { turns: ($a | length),
    errs: ([$res[] | select(.is_error==true or ((.content|tostring)[0:300]|test("command not found|No such file|File does not exist|Exit code [1-9]|has been denied|is blocked")))] | length),
    rederive: ([$uses[] | select(.name=="Bash") | (.input.command // "") | select(test("git (-C [^ ]+ )?(status|log|rev-parse|branch)|fm-crew-state|fm-peek|fm-wake-drain|[.]status|[.]inbox|fm-fleet-view"))] | length),
    chain: ([$uses[] | (.input|tostring) | scan("handoffs/[A-Za-z0-9._-]+[.]md") | select(startswith("handoffs/" + $own) | not)] | unique | length) }
| "turns=\(.turns) errs=\(.errs) rederive=\(.rederive) chain_reads=\(.chain)"
JQ
}

# Prints "errs=N rederive=N chain_reads=N" for the successor <session-id> once its
# log holds 10 assistant records; returns 1 when it does not within SCORE_WAIT,
# and at once when no gauge record names its log, which no wait can fix (the
# successor check already needed a record for it). <own-note-stem> is the
# roll's own note, whose reads are not chain reads.
successor_score() {  # <session-id> <own-note-stem>
  local log out deadline
  deadline=$(( $(now) + SCORE_WAIT ))
  log=$(session_log_path "$1") || return 1
  while :; do
    if [ -f "$log" ]; then
      out=$(head -n 800 "$log" | jq -rs --arg own "$2" "$(score_jq)" 2>/dev/null) || out=
      case "$out" in "turns=10 "*) printf '%s' "${out#turns=10 }"; return 0 ;; esac
    fi
    [ "$(now)" -lt "$deadline" ] || return 1
    sleep "$POLL"
  done
}

# Clear a session's breaker after a person has looked. The size history goes
# aside with it, so the next trip needs two fresh rolls rather than one more.
cmd_reset() {  # <id>
  local id=${1:-} did=''
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: reset needs a task id" >&2; exit 2 ;; esac
  if [ -e "$RDIR/$id.retry" ]; then
    rm -f "$RDIR/$id.retry" || exit 1
    rlog "$id" "retry clock cleared by hand; the next pass may try it again"
    did="the retry clock"
  fi
  if [ -e "$RDIR/$id.breaker" ]; then
    mv -f "$RDIR/$id.breaker" "$RDIR/$id.breaker.cleared" || exit 1
    [ ! -e "$RDIR/$id.sizes" ] || mv -f "$RDIR/$id.sizes" "$RDIR/$id.sizes.cleared" || exit 1
    rlog "$id" "breaker cleared by hand; rolls may resume"
    did="${did:+$did and }the breaker"
  fi
  [ -n "$did" ] || { echo "no breaker or retry clock is set for $id"; exit 0; }
  echo "cleared $did for $id"
}

norm() { tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }

# The last non-empty line of <file>, normalized, or ABSENT.
expected_line() {  # <file>
  [ -f "$1" ] || { printf 'ABSENT'; return; }
  awk 'NF { last = $0 } END { print last }' "$1" | norm
}

# The value of "<key>: ..." in the verify file, normalized, without one pair of
# surrounding backticks or quotes.
quoted_value() {  # <file> <key>
  # shellcheck disable=SC2016 # the backticks are literal characters to strip
  sed -n "s/^[[:space:]]*$2:[[:space:]]*//p" "$1" | sed -n '1p' | norm \
    | sed 's/^`\(.*\)`$/\1/; s/^"\(.*\)"$/\1/'
}

# Fills VERIFY (pass or fail), VERIFY_DETAIL, and NEW_SID.
VERIFY=skipped VERIFY_DETAIL='' NEW_SID=''
verify_successor() {  # <id> <home> <old-sid> <handoff> <verify-path>
  local id=$1 home=$2 old=$3 handoff=$4 vfile=$5 deadline sid lockpid done_pid request corr out key file want got bad=''
  deadline=$(( $(now) + VERIFY_WAIT ))
  VERIFY=fail
  while :; do
    sid=$(sed -n '1p' "$home/state/.lock-session" 2>/dev/null)
    lockpid=$(cat "$home/state/.lock" 2>/dev/null || true)
    done_pid=$(cat "$home/state/.session-start-complete" 2>/dev/null || true)
    case "$sid" in ''|*[!A-Za-z0-9_-]*) sid= ;; esac
    if [ -n "$sid" ] && [ "$sid" != "$old" ] && [ -n "$lockpid" ] && [ "$lockpid" = "$done_pid" ]; then
      NEW_SID=$sid
      break
    fi
    [ "$(now)" -lt "$deadline" ] || { VERIFY_DETAIL="the successor did not record a completed session start within ${VERIFY_WAIT}s"; return; }
    sleep "$POLL"
  done
  request=$(verify_request "$vfile")
  if ! corr=$(fm_pending_reply_create "$FM_HOME" "$STATE" "$id" "$request"); then
    VERIFY_DETAIL="the check request could not be tracked"; return
  fi
  if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SCRIPT_DIR/fm-send.sh" "$id" "$request" 2>&1); then
    fm_pending_reply_discard_undelivered "$STATE" "$corr" >/dev/null 2>&1 || true
    VERIFY_DETAIL="the check request could not be delivered: $(first_line "$out")"; return
  fi
  until fm_pending_reply_try_resolve "$STATE" "$corr"; do
    [ "$(now)" -lt "$deadline" ] || { VERIFY_DETAIL="the successor did not answer the check within ${VERIFY_WAIT}s"; return; }
    sleep "$POLL"
  done
  [ -f "$vfile" ] && [ ! -L "$vfile" ] || { VERIFY_DETAIL="the successor answered but wrote no regular file at $vfile"; return; }
  got=$(quoted_value "$vfile" handoff)
  [ "$got" = "$handoff" ] || bad="it named handoff '${got:-nothing}', not $handoff"
  for key in learnings captain; do
    file="$home/data/$key.md"
    want=$(expected_line "$file")
    got=$(quoted_value "$vfile" "$key")
    [ "$got" = "$want" ] && continue
    bad="${bad:+$bad; }it quoted $key.md as '${got:-nothing}', not '$want'"
  done
  if [ -n "$bad" ]; then
    VERIFY_DETAIL=$bad
  else
    VERIFY=pass
    VERIFY_DETAIL="it took the helm as session $NEW_SID, named its pointer document, and quoted its learnings.md and captain.md lines"
  fi
}

# A worker's successor check. Fills VERIFY, VERIFY_DETAIL, and NEW_SID.
verify_worker() {  # <id> <old-sid> <note> <restart-epoch>
  local id=$1 old=$2 note=$3 since=$4 brief="$DATA/$1/brief.md" phase first deadline ctx sid ts tok
  VERIFY=fail
  phase=$(sed -n 's/^phase=//p' "$STATE/$id.control-relaunch" 2>/dev/null | tail -1)
  [ "$phase" = complete ] || { VERIFY_DETAIL="its relaunch record reads phase '${phase:-none}', not complete"; return; }
  first=$(awk 'NF { print; exit }' "$note" 2>/dev/null)
  if [ -z "$first" ] || ! awk -v want="$first" '
      /^## Progress note \(/ { seen = 1; text = ""; next }
      seen { text = text $0 "\n" }
      END { exit !(seen && index(text, want) > 0) }' "$brief" 2>/dev/null; then
    VERIFY_DETAIL="its instructions' last progress note does not carry its note"; return
  fi
  deadline=$(( $(now) + VERIFY_WAIT ))
  while :; do
    ctx=$("$SCRIPT_DIR/fm-ctx-gauge.sh" task "$STATE" "$id" 2>/dev/null)
    sid=$(printf '%s' "$ctx" | jq -r '.session_id // empty' 2>/dev/null)
    ts=$(printf '%s' "$ctx" | jq -r '.ts // 0' 2>/dev/null)
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    # Its first status line can carry no token count yet; the breaker needs the
    # size its first model call reports, so that is what this waits for too.
    tok=$(printf '%s' "$ctx" | jq -r '.input_tokens // 0' 2>/dev/null)
    case "$tok" in ''|*[!0-9]*) tok=0 ;; esac
    if [ -n "$sid" ] && [ "$sid" != "$old" ] && [ "$ts" -ge "$since" ] && [ "$tok" -gt 0 ]; then
      NEW_SID=$sid
      break
    fi
    [ "$(now)" -lt "$deadline" ] || { VERIFY_DETAIL="no new session recorded its context for the worktree within ${VERIFY_WAIT}s"; return; }
    sleep "$POLL"
  done
  VERIFY=pass
  VERIFY_DETAIL="it relaunched with its note as the last progress note in its instructions and took over as session $NEW_SID"
}

# The kind-specific halves of a roll set ROLL_OUTCOME (restarted, unanswered,
# held, or failed), ROLL_DETAIL, ROLL_DOC (the pointer document or note), and
# ROLL_START; cmd_roll writes the record and the notice for both.
ROLL_OUTCOME='' ROLL_DETAIL='' ROLL_DOC='' ROLL_START='' ROLL_NOTE_MODE=- ROLL_SCORE=-

roll_mate() {  # <id>
  local id=$1 stamp vfile marker tmp out line
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  ROLL_DOC="$RV_HOME/data/handoffs/$stamp.md"
  vfile="$RV_HOME/data/handoffs/$stamp.verify"
  marker="$RV_HOME/state/.pending-handoff"
  mkdir -p "$RV_HOME/data/handoffs" || { rlog "$id" "roll not started: cannot create $RV_HOME/data/handoffs"; exit 1; }
  # One owner for a leader's session: the lease is taken before anything is sent,
  # and the other side's attempt bound is read again under it.
  if leader_opt_in "$RV_HOME"; then
    fm_owner_lease_take "$RV_HOME" parent || { rlog "$id" "roll not started: the second mate's own pass holds an open roll on its session"; exit 0; }
    judge_owner_parent || { rlog "$id" "roll not started: $RV_DETAIL"; exit 0; }
    fm_owner_stamp_attempt "$RV_HOME" parent
  fi
  record_attempt "$id" "$RV_BG" || { rlog "$id" "roll not started: its attempt ledger is unwritable"; exit 1; }
  # The marker goes in before the request so it is already there when the
  # successor's session start runs; the digest prints it only once the
  # document it names exists. It is published by rename, so a symlink the
  # mate's home holds at that path is replaced rather than followed.
  if ! tmp=$(mktemp "$RV_HOME/state/.pending-handoff.XXXXXX") \
    || ! printf '%s\n' "$ROLL_DOC" > "$tmp" || ! mv -f "$tmp" "$marker"; then
    rm -f "${tmp:-}"
    rlog "$id" "roll not started: cannot write $marker"
    exit 1
  fi
  ROLL_START=$(now)
  roll_wait_begin "$id" "$ROLL_DOC" "$ROLL_START" || { rlog "$id" "roll not started: its waiting record is unwritable"; exit 1; }
  rlog "$id" "roll started at ${RV_PCT:-?}% ($RV_TOKENS of $RV_WINDOW tokens, session $RV_SID, $RV_CACHE_TEXT): asking for its pointer document at $ROLL_DOC and the whole stow"
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_ROLLOVER_BG="$RV_BG" \
    "$SCRIPT_DIR/fm-secondmate-restart.sh" --rollover "$ROLL_DOC" "$id" 2>&1)
  line=$(printf '%s\n' "$out" | grep -v '^summary:' | sed -n '/./{p;q;}')
  ROLL_OUTCOME=${line%%:*}
  ROLL_DETAIL=${line#*: "$id": }
  [ "$ROLL_DETAIL" != "$line" ] || ROLL_DETAIL=${line#*: }
  case "$ROLL_OUTCOME" in
    restarted)
      rlog "$id" "restarted; checking the successor"
      verify_successor "$id" "$RV_HOME" "$RV_SID" "$ROLL_DOC" "$vfile"
      ;;
    unanswered|held) ;;
    *)
      ROLL_OUTCOME=failed
      ROLL_DETAIL=${line:-the restart produced no outcome}
      ;;
  esac
  rm -f "$marker"
}

roll_worker() {  # <id>
  local id=$1 old_sid=$RV_SID stamp corr request out answer deadline rc restart_at busy read_at final final_tmp waited=$IDLE_WAIT retried=0
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  ROLL_DOC="$DATA/$id/handoffs/$stamp.md"
  mkdir -p "$DATA/$id/handoffs" || { rlog "$id" "roll not started: cannot create $DATA/$id/handoffs"; exit 1; }
  corr=$(LC_ALL=C od -An -v -tx1 -N 8 /dev/urandom 2>/dev/null | tr -d ' \n')
  case "$corr" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) rlog "$id" "roll not started: no correlation id could be made for the request"; exit 1 ;;
  esac
  ROLL_NOTE_MODE=$(note_mode "$id")
  record_attempt "$id" "$RV_BG" || { rlog "$id" "roll not started: its attempt ledger is unwritable"; exit 1; }
  ROLL_START=$(now)
  roll_wait_begin "$id" "$ROLL_DOC" "$ROLL_START" || { rlog "$id" "roll not started: its waiting record is unwritable"; exit 1; }
  rlog "$id" "roll started at ${RV_PCT:-?}% ($RV_TOKENS of $RV_WINDOW tokens, session $RV_SID, $(bg_text "$RV_BG") background tasks, $RV_CACHE_TEXT): asking for everything written down and its $ROLL_NOTE_MODE note at $ROLL_DOC"
  request=$(worker_request "$RV_KIND" "$corr" "$ROLL_DOC" "$DATA/$id/report.md" "$RV_DIRTY" "$RV_BG" "$ROLL_NOTE_MODE" "$DATA/$id/brief.md" \
    "$(fm_task_inbox_dir "$STATE" "$id")")
  if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$id" "$request" 2>&1); then
    ROLL_OUTCOME=held ROLL_DETAIL="the request could not be delivered: $(first_line "$out")"
    return
  fi
  # The answer first: without the worker's own correlated line nothing restarts.
  # A busy worker reads the request when its turn ends (it queues in the steering
  # inbox), so the wait has two clocks: up to BUSY_WAIT until the worker has read
  # it, then ANSWER_WAIT from that moment. A request still pending at its deadline
  # is withdrawn, so a late answer cannot stop a worker for a restart that is not coming.
  read_at=0 deadline=$(( ROLL_START + BUSY_WAIT ))
  FIX_FROM=''
  until answer=$(last_answer "$STATE/$id.status" "$corr"); [ -n "$answer" ]; do
    if off_switch; then
      withdraw_request "$id" "$corr" "the off switch config/rollover-off is present"
      ROLL_OUTCOME=held ROLL_DETAIL="the off switch config/rollover-off is present"
      return
    fi
    if [ "$read_at" -eq 0 ] && ! request_unread "$id" "$corr" >/dev/null; then
      read_at=$(now) deadline=$(( $(now) + ANSWER_WAIT ))
    fi
    if [ "$(now)" -ge "$deadline" ]; then
      if [ "$read_at" -eq 0 ]; then
        withdraw_request "$id" "$corr" "it was still in its turn after ${BUSY_WAIT}s and never read the request"
        ROLL_OUTCOME=held ROLL_DETAIL="it was still in its turn after ${BUSY_WAIT}s and never read the request, which was withdrawn; its conversation was not spent"
      else
        withdraw_request "$id" "$corr" "it read the request but did not answer within ${ANSWER_WAIT}s"
        ROLL_OUTCOME=unanswered ROLL_DETAIL="it read the request but did not answer within ${ANSWER_WAIT}s, so its conversation was not spent"
      fi
      return
    fi
    sleep "$POLL"
  done
  deadline=$(( $(now) + IDLE_WAIT ))
  while :; do
    gate_once "$id" "$corr" "$ROLL_DOC" "$ROLL_START"
    rc=$?
    [ "$rc" -ne 0 ] || break
    if [ "$rc" -eq 1 ] && [ "$RV_FAULT" = shape ] && [ "$retried" -eq 0 ]; then
      # One correction, then the gate reads the corrected note or refuses.
      retried=1
      FIX_FROM=$(last_answer "$STATE/$id.status" "$corr")
      fix_note "$id" "$corr" "$ROLL_DOC" "${RV_DETAIL#its note }"
      deadline=$(( $(now) + ANSWER_WAIT )) waited=$ANSWER_WAIT
      sleep "$POLL"
      continue
    fi
    if [ "$rc" -eq 2 ] && [ "$(now)" -ge "$deadline" ]; then
      RV_DETAIL="after its answer, $RV_DETAIL (waited ${waited}s)"
      rc=1
    fi
    if [ "$rc" -eq 1 ]; then
      ROLL_OUTCOME=held ROLL_DETAIL=$RV_DETAIL
      call_off "$id" "$corr" "$RV_DETAIL"
      return
    fi
    sleep "$POLL"
  done
  rlog "$id" "answered, note written, and quiet; relaunching with its note"
  # What the successor reads: the wrapper line, the facts read now, then the
  # writer's own note unchanged. The writer's file stays as written, and its
  # first line is inside the final one, which is what verify_worker looks for.
  # The worker can write in handoffs/, so the file is built in a fresh private
  # one (mktemp, never a guessable name) and moved into place; a name or a note
  # that is already a symlink, or a final name that already exists, is refused.
  final="${ROLL_DOC%.md}.final.md" final_tmp=
  if [ -e "$final" ] || [ -L "$final" ] || [ -L "$ROLL_DOC" ] \
    || ! final_tmp=$(mktemp "${ROLL_DOC%.md}.final.XXXXXX") \
    || ! { handoff_wrapper; echo; handoff_facts "$id"; cat "$ROLL_DOC"; } > "$final_tmp" \
    || ! mv -f "$final_tmp" "$final"; then
    [ -z "$final_tmp" ] || rm -f "$final_tmp"
    ROLL_OUTCOME=held ROLL_DETAIL="the final note could not be written at $final (it exists already, or it or the note is a symlink)"
    call_off "$id" "$corr" "$ROLL_DETAIL"
    return
  fi
  restart_at=$(now)
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" FM_CONTROL_NOTE_KIND=rollover \
    "$SCRIPT_DIR/fm-control.sh" "$id" relaunch --note-file "$final" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    ROLL_OUTCOME=failed ROLL_DETAIL="the restart outcome is unknown: $(first_line "$out")"
    # A relaunch refused before it stopped the agent leaves the worker that
    # answered ready idle and waiting.
    busy=$(busy_of "$id") || busy=
    case "$busy" in
      idle\ *) call_off "$id" "$corr" "the relaunch did not go through" ;;
    esac
    return
  fi
  ROLL_OUTCOME=restarted ROLL_DETAIL=$(first_line "$out")
  rlog "$id" "restarted; checking the successor"
  verify_worker "$id" "$old_sid" "$ROLL_DOC" "$restart_at"
}

cmd_roll() {  # <id>|--primary
  local id=${1:-} reason new_tokens old_sid pct tokens window cache cache_age stem note_bytes cost
  [ "$id" != --primary ] || cmd_roll_primary
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: roll needs a task id" >&2; exit 2 ;; esac
  roll_lock_take || { rlog "$id" "roll not started: another roll in this home is under way"; exit 0; }
  trap 'roll_wait_end; roll_lock_release' EXIT
  if off_switch; then rlog "$id" "roll not started: config/rollover-off is present"; exit 0; fi
  conf_load || { rlog "$id" "roll not started: $CONF_ERR"; exit 1; }
  judge_scope "$id" || { rlog "$id" "roll not started: $RV_DETAIL"; exit 0; }
  if ! live_for "$id" "$RV_KIND"; then rlog "$id" "roll not started: config/$(live_name "$RV_KIND") does not cover it (dry-run)"; exit 0; fi
  judge "$id"
  [ "$RV_CODE" = eligible ] || { rlog "$id" "roll not started: $RV_DETAIL"; exit 0; }
  old_sid=$RV_SID pct=${RV_PCT:-?} tokens=$RV_TOKENS window=$RV_WINDOW cache=$RV_CACHE cache_age=$RV_CACHE_AGE
  VERIFY=skipped VERIFY_DETAIL='' NEW_SID=''
  if [ "$RV_KIND" = secondmate ]; then
    roll_mate "$id"
  else
    roll_worker "$id"
  fi
  roll_wait_end
  case "$ROLL_OUTCOME" in
    restarted)
      if [ "$VERIFY" = pass ]; then
        reason="check: rollover $id restarted at ${pct}% of its context ($tokens of $window tokens) and its successor passed the check - give the captain a one-line notice"
      else
        reason="check: rollover $id restarted at ${pct}% of its context, but the successor check failed - read the last state/rollover/audit.log record, inspect $id, and tell the captain"
      fi
      ;;
    unanswered)
      reason="check: rollover $id not restarted: it did not answer the persist request in time - load stuck-crewmate-recovery for $id and tell the captain"
      ;;
    held)
      reason="check: rollover $id not restarted: held before the restart, with its agent left running - the reason is the last state/rollover/audit.log record; give the captain a one-line notice"
      ;;
    *)
      reason="check: rollover $id outcome unknown - read the last state/rollover/audit.log record, inspect $id, and tell the captain"
      ;;
  esac
  # The wake carries only this script's own words: the details, which can
  # quote what the session wrote, stay in the audit record as data.
  new_tokens=-
  [ -z "$NEW_SID" ] || new_tokens=$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$STATE" "$NEW_SID" 2>/dev/null | jq -r '.input_tokens // "-"' 2>/dev/null)
  note_bytes=$(wc -c < "$ROLL_DOC" 2>/dev/null | tr -d ' ')
  note_bytes=${note_bytes:--}
  # How the hand-off worked, read from the successor's first 10 turns (counts only).
  ROLL_SCORE=-
  if [ "$RV_KIND" != secondmate ] && [ "$ROLL_OUTCOME" = restarted ] && [ -n "$NEW_SID" ]; then
    stem=${ROLL_DOC##*/}
    ROLL_SCORE=$(successor_score "$NEW_SID" "${stem%.md}") || ROLL_SCORE=-
  fi
  # The breaker: two finished rolls in a row whose successor started above half
  # the old size stop further rolls for this session until someone looks.
  case "${new_tokens:--}" in -|*[!0-9]*) ;; *)
    printf '%s %s %s\n' "$(now)" "$tokens" "$new_tokens" >> "$RDIR/$id.sizes"
    if [ "$(tail -n 2 "$RDIR/$id.sizes" | awk '$3 * 2 > $2 { n++ } END { print n + 0 }')" -ge 2 ]; then
      printf 'tripped at %s: two rolls in a row ended above half the old size (last: %s to %s tokens)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tokens" "$new_tokens" > "$RDIR/$id.breaker"
      fm_wake_append check "rollover-breaker-$id-$ROLL_START" \
        "check: rollover $id stopped: its last two rolls each ended above half the old size, so rolling it again would not help - tell the captain, and run bin/fm-rollover.sh reset $id after a look" \
        || rlog "$id" "the breaker notice could not be queued"
    fi ;;
  esac
  cost=$(fm_roll_cost_fields "$(fm_roll_cost_transcript "$old_sid" "$CONFIG" "$STATE")" \
    "$ROLL_START" "$(now)" "$ROLL_DOC" "${new_tokens:--}" "$ROLL_OUTCOME")
  printf 'ts=%s id=%s kind=%s outcome=%s verify=%s pct=%s tokens=%s window=%s old_session=%s new_session=%s new_tokens=%s cache=%s cache_age=%s secs=%s note_bytes=%s note=%s score=%s handoff=%s %s detail=%s\n' \
    "$(now)" "$id" "$RV_KIND" "$ROLL_OUTCOME" "$VERIFY" "$pct" "$tokens" "$window" "$old_sid" "${NEW_SID:--}" "${new_tokens:--}" \
    "$cache" "$cache_age" "$(( $(now) - ROLL_START ))" "$note_bytes" "$ROLL_NOTE_MODE" \
    "$(printf '%s' "${ROLL_SCORE:--}" | tr ' ' ',')" "$ROLL_DOC" "$cost" "$(one_line "${VERIFY_DETAIL:-$ROLL_DETAIL}")" >> "$RDIR/audit.log"
  rlog "$id" "roll ended: $ROLL_OUTCOME, successor check $VERIFY: $(one_line "${VERIFY_DETAIL:-$ROLL_DETAIL}")"
  # A held or unanswered attempt starts or extends the session's retry clock; a
  # restart ends it, and with it the over-threshold record the stuck notice reads.
  retry_note "$id" "$ROLL_OUTCOME" "$ATTEMPT_AT"
  [ "$ROLL_OUTCOME" != restarted ] || rm -f "$RDIR/$id.over" "$RDIR/$id.notified"
  # The next pass logs this session's verdict afresh.
  rm -f "$RDIR/$id.verdict"
  fm_wake_append check "rollover-$id-$ROLL_START" "$(one_line "$reason")" \
    || rlog "$id" "the captain notice could not be queued: $reason"
}

# The successor of a /clear is the same process under a new session id. Wait
# for that id in state/.lock-session with state/.lock still naming the
# registered process, then rebind the record to it. Fills VERIFY,
# VERIFY_DETAIL, and NEW_SID.
verify_primary() {  # <old-sid> <registered-pid>
  local deadline sid lockpid out
  deadline=$(( $(now) + VERIFY_WAIT ))
  VERIFY=fail NEW_SID=''
  while :; do
    sid=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null)
    lockpid=$(cat "$STATE/.lock" 2>/dev/null || true)
    case "$sid" in ''|*[!A-Za-z0-9_-]*) sid= ;; esac
    if [ -n "$sid" ] && [ "$sid" != "$1" ]; then
      if [ "$lockpid" != "$2" ]; then
        VERIFY_DETAIL="process ${lockpid:-none}, not the registered $2, holds the lock after the clear"
        return
      fi
      NEW_SID=$sid
      break
    fi
    [ "$(now)" -lt "$deadline" ] || {
      VERIFY_DETAIL="no new session took the helm within ${VERIFY_WAIT}s; state/.pending-handoff stays for the successor's session start"
      return
    }
    sleep "$POLL"
  done
  if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$PCTL" rebind 2>&1); then
    VERIFY_DETAIL="session $NEW_SID took the helm, but the record could not be rebound to it: $(one_line "$out")"
    return
  fi
  VERIFY=pass
  VERIFY_DETAIL="session $NEW_SID took the helm in the same process, and the record now names it"
}

cmd_roll_primary() {
  local id=primary hdir stamp handoff marker tmp start corr wake out rc verb outcome detail reason
  local old_sid pct tokens window regpid deadline new_tokens cache cache_age cost
  roll_lock_take || { rlog "$id" "roll not started: another roll in this home is under way"; exit 0; }
  trap 'roll_wait_end; roll_lock_release' EXIT
  if off_switch; then rlog "$id" "roll not started: config/rollover-off is present"; exit 0; fi
  if primary_off; then rlog "$id" "roll not started: config/rollover-primary-off is present"; exit 0; fi
  conf_load || { rlog "$id" "roll not started: $CONF_ERR"; exit 1; }
  if ! primary_live; then rlog "$id" "roll not started: config/rollover-primary-live is absent (dry-run)"; exit 0; fi
  # A leader home's own pass takes the lease on its session before it judges
  # again, so a parent roll that started first is seen and one that starts
  # after it refuses (one owner at a time; "One owner for a leader's session").
  if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
    leader_opt_in "$FM_HOME" || { rlog "$id" "roll not started: config/rollover-primary-leader is absent (its parent rolls it)"; exit 0; }
    fm_owner_lease_take "$FM_HOME" self || { rlog "$id" "roll not started: its parent's pass holds an open roll on its session"; exit 0; }
  fi
  judge_primary
  [ "$RV_CODE" = eligible ] || { rlog "$id" "roll not started: $RV_DETAIL"; exit 0; }
  [ ! -f "$FM_HOME/.fm-secondmate-home" ] || fm_owner_stamp_attempt "$FM_HOME" self
  old_sid=$RV_SID pct=${RV_PCT:-?} tokens=$RV_TOKENS window=$RV_WINDOW cache=$RV_CACHE cache_age=$RV_CACHE_AGE
  regpid=$(fm_meta_get "$STATE/.primary-control" lock_pid)
  hdir=$(primary_handoff_dir) || { rlog "$id" "roll not started: config/rollover-primary-handoff-dir names no existing absolute directory"; exit 1; }
  # Only firstmate's own default directory is created; a configured one must
  # already exist.
  [ -d "$hdir" ] || mkdir -p "$hdir" || { rlog "$id" "roll not started: cannot create $hdir"; exit 1; }
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  handoff="$hdir/firstmate-rollover-$stamp.md"
  marker="$STATE/.pending-handoff"
  corr="p$(date +%s)$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  record_attempt "$id" || { rlog "$id" "roll not started: its attempt ledger is unwritable"; exit 1; }
  # Published by rename before the request, as for a mate: the digest prints
  # line 1 only once the document exists, and line 2 lets a later pass remove
  # the marker once a new session holds the lock.
  if ! tmp=$(mktemp "$STATE/.pending-handoff.XXXXXX") \
    || ! printf '%s\nsession=%s\n' "$handoff" "$old_sid" > "$tmp" || ! mv -f "$tmp" "$marker"; then
    rm -f "${tmp:-}"
    rlog "$id" "roll not started: cannot write $marker"
    exit 1
  fi
  start=$(now)
  if ! roll_wait_begin .primary "$handoff" "$start"; then
    rm -f "$marker"
    rlog "$id" "roll not started: its waiting record is unwritable"
    exit 1
  fi
  if ! wake=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$PCTL" request --corr "$corr" --handoff "$handoff" --percent "$pct" 2>&1); then
    rm -f "$marker"
    rlog "$id" "roll not started: the request could not be recorded: $(one_line "$wake")"
    exit 1
  fi
  if ! fm_wake_append check "rollover-primary-request-$corr" "$(one_line "$wake")"; then
    rm -f "$marker"
    rlog "$id" "roll not started: the request wake could not be queued"
    exit 1
  fi
  # One typed line on top of the queued wake, tried once: a skip or a failure
  # leaves the wake to deliver the request.
  fm_roll_ring "$FM_HOME" "$STATE" || true
  # The ring result goes first: the log line is cut at a fixed width.
  rlog "$id" "roll started at ${pct}% ($tokens of $window tokens, session $old_sid, $RV_CACHE_TEXT): $(fm_roll_ring_note); request $corr queued for its pointer document at $handoff and the whole stow"
  outcome='' detail=''
  deadline=$(( $(now) + PRIMARY_ANSWER_WAIT ))
  while :; do
    if off_switch || primary_off; then outcome=held detail="an off switch appeared before the clear"; break; fi
    if [ "$(fm_meta_get "$RDIR/.primary.answer" corr)" = "$corr" ]; then
      verb=$(fm_meta_get "$RDIR/.primary.answer" verb)
      case "$verb" in
        done) break ;;
        *) outcome=held detail="it answered $verb: $(fm_meta_get "$RDIR/.primary.answer" note)"; break ;;
      esac
    fi
    if [ "$(now)" -ge "$deadline" ]; then
      outcome=unanswered detail="no answer to request $corr within ${PRIMARY_ANSWER_WAIT}s"
      break
    fi
    sleep "$POLL"
  done
  if [ -n "$outcome" ]; then
    roll_wait_end
  else
    rlog "$id" "answered done; waiting for the five compaction checks and a quiet pane before the clear"
    deadline=$(( $(now) + IDLE_WAIT ))
    while :; do
      out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$PCTL" clear --corr "$corr" --handoff "$handoff" 2>&1)
      rc=$?
      out=$(printf '%s\n' "$out" | sed -n '/./{p;q;}')
      case "$rc" in
        0) outcome=cleared detail=$out; break ;;
        3)
          if [ "$(now)" -ge "$deadline" ]; then
            outcome=held detail="after its answer, ${out#*: } (waited ${IDLE_WAIT}s)"
            break
          fi
          sleep "$POLL"
          ;;
        4) outcome=failed detail=$out; break ;;
        *) outcome=held detail=$out; break ;;
      esac
    done
  fi
  VERIFY=skipped VERIFY_DETAIL='' NEW_SID=''
  case "$outcome" in
    cleared)
      rlog "$id" "cleared; waiting for the successor to take the helm"
      verify_primary "$old_sid" "$regpid"
      if [ "$VERIFY" = pass ]; then
        rm -f "$marker"
        reason="check: rollover primary cleared at ${pct}% of its context ($tokens of $window tokens) and its successor took the helm - give the captain a one-line notice"
      else
        reason="check: rollover primary cleared at ${pct}% of its context, but its successor is not confirmed - if this session has not run its session start, run it, read the pointer document state/.pending-handoff names, and tell the captain"
      fi
      ;;
    unanswered)
      rm -f "$marker"
      reason="check: rollover primary not cleared: it did not answer the pointer-document request in time - tell the captain, because no other session can recover the primary"
      ;;
    held)
      rm -f "$marker"
      reason="check: rollover primary not cleared: held before the clear, with the session left as it was - the reason is the last state/rollover/audit.log record; give the captain a one-line notice"
      ;;
    *)
      # The clear may have landed unconfirmed: a new session in the same
      # process still takes the helm and is rebound, and the marker stays
      # for it otherwise.
      outcome=failed
      verify_primary "$old_sid" "$regpid"
      [ "$VERIFY" != pass ] || rm -f "$marker"
      reason="check: rollover primary: /clear was typed but its submit was not confirmed - inspect the primary's pane, read the last state/rollover/audit.log record, and tell the captain"
      ;;
  esac
  new_tokens=-
  [ -z "$NEW_SID" ] || new_tokens=$(gauge_session_json "$NEW_SID" | jq -r '.input_tokens // "-"' 2>/dev/null)
  cost=$(fm_roll_cost_fields "$(fm_roll_cost_transcript "$old_sid" "$CONFIG" "$(fm_gauge_state_for_session "$FM_HOME" "$STATE" "$old_sid")" "$STATE")" \
    "$start" "$(now)" "$handoff" "${new_tokens:--}" "$outcome")
  printf 'ts=%s id=%s outcome=%s verify=%s pct=%s tokens=%s window=%s old_session=%s new_session=%s new_tokens=%s cache=%s cache_age=%s secs=%s handoff=%s %s detail=%s\n' \
    "$(now)" "$id" "$outcome" "$VERIFY" "$pct" "$tokens" "$window" "$old_sid" "${NEW_SID:--}" "${new_tokens:--}" \
    "$cache" "$cache_age" "$(( $(now) - start ))" "$handoff" "$cost" "$(one_line "${VERIFY_DETAIL:-$detail}")" >> "$RDIR/audit.log"
  rlog "$id" "roll ended: $outcome, successor check $VERIFY: $(one_line "${VERIFY_DETAIL:-$detail}")"
  retry_note "$id" "$outcome" "$ATTEMPT_AT"
  [ "$outcome" != cleared ] || rm -f "$RDIR/$id.over" "$RDIR/$id.notified"
  rm -f "$RDIR/$id.verdict"
  fm_wake_append check "rollover-$id-$start" "$(one_line "$reason")" \
    || rlog "$id" "the captain notice could not be queued: $reason"
  exit 0
}

cmd=$1
shift
case "$cmd" in
  tick) cmd_tick ;;
  check) cmd_check "$@" ;;
  gate) cmd_gate "$@" ;;
  note-check) cmd_note_check "$@" ;;
  roll) cmd_roll "$@" ;;
  reset) cmd_reset "$@" ;;
  report) cmd_report "$@" ;;
esac
