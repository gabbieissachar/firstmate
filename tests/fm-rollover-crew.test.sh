#!/usr/bin/env bash
# bin/fm-rollover.sh for crewmates and scouts: the worker rollover.
#
# What these pin, through the real commands (real gauge reader, real busy-state
# records, real status-log fold, real steering inbox, real fm-send, real
# fm-crew-state.sh, and fm-control relaunch) against a tmux stub that models
# one worker session and a no-mistakes stub that models its validation run:
#
#   1. A worker past the default threshold (250000 tokens) is eligible; the
#      check names its own live switch.
#   2. The same refusals as the second mate path: busy, unknown busy-state, an
#      open decision, the worker analog of an owed reply (an unhandled steering
#      message), host load, the minimum interval and daily cap, the threshold
#      and the restart-floor guard, and no gauge record. A background task does
#      not block: its count is allowed, an unknown one is allowed too (a worker
#      held in one long turn has no Stop record), and a roll asks the worker to
#      stop the tasks it can and list each under "## Restart list" in its note;
#      the gate needs that list, a Stop record written since the answer, and an
#      entry for every task that record counts as still running.
#   3. The worker-specific refusals: a ship mid-pipeline, a worker whose task is
#      over, and, at the gate, a scout whose report is unwritten (it is told
#      the roll is off, so it does not sit waiting).
#   4. Switches: the worker live switch is separate from the second mate one.
#   5. Live: no answer means no restart; a blocked answer, a decline, and a
#      dirty worktree the note does not name are held; a relaunch refused
#      before the agent stopped tells the waiting worker the roll is off; and
#      a stubbed live roll asks, waits, relaunches with the note in the brief,
#      and checks the successor.
#   6. A busy worker: a known busy-state is asked while an unknown or dead one
#      is not, the restart still waits for a trusted idle after the answer, the
#      wait has two clocks (the worker's read, then its answer), and a request
#      nobody read, or that the off switch cut short, is withdrawn.
#   7. No hard daily cap: 0 (the default) means no limit and a number still
#      limits; two rolls in a row that end above half the old size trip a
#      breaker that stops further rolls until `reset <id>`.
#   8. The cache clock: the verdict, the logged lines and the audit record name
#      the age of the last turn and warm or cold (status only), and of several
#      eligible live sessions the one with the oldest warm cache rolls first.
#   9. The hand-off note: the request names the fixed headings and asks for a
#      first note, an update of the previous rollover note, or (every Nth roll,
#      `fresh-every`, off by default) a note from scratch; the gate refuses an
#      oversized or heading-less note once with one correction and then holds or
#      accepts; the successor reads a wrapper line, the facts block read at
#      restart time, and the note; and the audit record carries the note's size,
#      how it was asked for, and a score read from the successor's first turns.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLLOVER="$ROOT/bin/fm-rollover.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-rollover-crew)

# The tmux stub: the exit command stops the agent, a launch brief starts the
# replacement and models it recording its context under the worktree, and a
# doorbell makes the modelled worker read its inbox and act as FM_FAKE_DIR's
# answer-mode file says: ready (write the note, a scout's report, and a paused
# answer), no-report (a scout that answers without its report), decline,
# blocked, or silent. The fake no-mistakes serves one running validation run
# for the worker's branch while nm-running exists.
make_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
# A note in the fixed shape the request asks for.
write_good_note() {  # <path> <corr>
  cat > "$1" <<NOTE
# Hand-off: toy task, the focused fixture

## Pending asks

- none

## Done

- done: wrote the fixture | evidence: abc1234

## In progress

The fixture runs but is not asserted yet.

## Next

1. Next step: rerun the focused fixture.

## Constraints

- never use rm

## Exact ids

- fixture: tests/focused.sh
$([ ! -f "$D/note-tag" ] || printf -- '- tag: %s' "$(cat "$D/note-tag")")

## Unverified

- none
NOTE
}
answer_inbox() {
  local msg corr body note mode status report cur
  status=$(cat "$D/answer-status")
  report=$(cat "$D/report")
  mode=$(cat "$D/answer-mode" 2>/dev/null || echo ready)
  for msg in $(find "$(cat "$D/answer-inbox")" -maxdepth 1 -name '*.msg' 2>/dev/null | sort); do
    body=$(cat "$msg")
    corr=$(printf '%s' "$body" | grep -oE 'corr=[0-9a-f]{16}' | head -1)
    case "$body" in
      *'Context rollover called off:'*)
        printf '%s\n' "$body" | sed -n '/Context rollover called off:/p' >> "$D/called-off"
        ;;
      *'Context rollover withdrawn:'*)
        printf '%s\n' "$body" | sed -n '/Context rollover withdrawn:/p' >> "$D/withdrawn"
        ;;
      *'Context rollover correction:'*)
        # The worker fixes its note as asked (or, with fix-mode never, answers
        # again with the same fault), then answers once more.
        note=$(printf '%s\n' "$body" | sed -n 's/.*your note \(\/[^ ]*\.md\) .*/\1/p' | head -1)
        printf '%s\n' "$body" >> "$D/corrections"
        if [ "$(cat "$D/fix-mode" 2>/dev/null)" != never ]; then
          write_good_note "$note" "$corr"
        fi
        printf 'paused [%s] [at=%s]: note fixed at %s\n' "$corr" "$(date +%s)" "$note" >> "$status"
        # The turn that fixed the note ends with its own Stop record.
        cur=$(cat "$D/cur-sid" 2>/dev/null || echo old-w-1)
        printf '{"v":1,"source":"stop","session_id":"%s","cwd":"%s","input_tokens":400000,"background_tasks":%s,"ts":%s}\n' \
          "$cur" "$(cat "$D/cwd")" "$(cat "$D/bg-after" 2>/dev/null || echo 0)" "$(date +%s)" > "$(cat "$D/ctx-dir")/$cur.stop.json"
        ;;
      *'Context rollover:'*)
        [ "$mode" != silent ] || continue
        if [ "$mode" = read-only ]; then
          mkdir -p "${msg%/*}/handled" && mv "$msg" "${msg%/*}/handled/"
          continue
        fi
        note=$(printf '%s\n' "$body" | sed -n 's/.*note for your successor at \(\/[^ ,]*\.md\),.*/\1/p' | head -1)
        case "$mode" in
          decline) printf 'working [%s] [at=%s]: not ready for the context rollover: mid-edit\n' "$corr" "$(date +%s)" >> "$status" ;;
          blocked) printf 'blocked [%s] [at=%s]: cannot write down the review thread\n' "$corr" "$(date +%s)" >> "$status" ;;
          facts)
            # Reads the request with its facts command, writes the note, and
            # finishes too late: the test runs the finish command afterwards.
            write_good_note "$note" "$corr"
            printf '%s\n' "$body" > "$D/request.txt"
            facts=$(printf '%s\n' "$body" | sed -n 's/^1\. Run this once: //p')
            bash -c "$facts" > "$D/facts.out" 2>&1
            continue
            ;;
          finish)
            # Only what the request says: write the note, then run its finish
            # command, which acknowledges the request and answers. The turn's
            # Stop hook then records.
            write_good_note "$note" "$corr"
            finish=$(printf '%s\n' "$body" | sed -n 's/^5\. Finish with this command[^:]*: //p')
            bash -c "$finish" > "$D/finish.out" 2>&1
            cur=$(cat "$D/cur-sid" 2>/dev/null || echo old-w-1)
            printf '{"v":1,"source":"stop","session_id":"%s","cwd":"%s","input_tokens":400000,"background_tasks":0,"ts":%s}\n' \
              "$cur" "$(cat "$D/cwd")" "$(date +%s)" > "$(cat "$D/ctx-dir")/$cur.stop.json"
            continue
            ;;
          ready|no-report)
            case "$(cat "$D/note-style" 2>/dev/null)" in
              no-headings) printf '# Note\n\nNext step: rerun the focused fixture.\n' > "$note" ;;
              no-unverified) write_good_note "$note" "$corr"; sed -i.bak '/^## Unverified/,$d' "$note" ;;
              oversize) write_good_note "$note" "$corr"; head -c "$(cat "$D/note-bytes" 2>/dev/null || echo 7000)" /dev/zero | tr '\0' 'x' >> "$note" ;;
              marker) write_good_note "$note" "$corr"; printf '<!-- fm-rollover-note:begin -->\n' >> "$note" ;;
              facts-copied) write_good_note "$note" "$corr"; printf '\n## Facts at roll time (read by firstmate at then)\n' >> "$note" ;;
              # A worker that pre-creates the name firstmate will write its final note to.
              final-symlink) write_good_note "$note" "$corr"; printf 'keep\n' > "$D/decoy"; ln -s "$D/decoy" "${note%.md}.final.md" ;;
              *) write_good_note "$note" "$corr" ;;
            esac
            [ ! -f "$D/name-dirty" ] || printf '\n## Uncommitted changes\n\n- notes.txt: draft kept for the successor\n' >> "$note"
            # A restart list of the length the case names, as the request asks.
            if [ -f "$D/restart-entries" ]; then
              printf '\nStart each entry below again first, then continue.\n## Restart list\n\n' >> "$note"
              n=$(cat "$D/restart-entries")
              while [ "$n" -gt 0 ]; do printf -- '- run command %s\n' "$n" >> "$note"; n=$((n - 1)); done
            fi
            if [ "$mode" = ready ] && printf '%s' "$body" | grep -q 'into your report at'; then
              printf '# Report\n\nFindings so far: the gauge is enough.\n' > "$report"
            fi
            ;;
        esac
        mkdir -p "${msg%/*}/handled" && mv "$msg" "${msg%/*}/handled/"
        case "$mode" in
          ready|no-report)
            printf 'paused [%s] [at=%s]: ready for the context rollover; note at %s\n' "$corr" "$(date +%s)" "$note" >> "$status"
            # The turn's Stop hook then records the background tasks still
            # running, unless the case says the record lags the answer.
            if [ ! -f "$D/stale-stop" ]; then
              cur=$(cat "$D/cur-sid" 2>/dev/null || echo old-w-1)
              printf '{"v":1,"source":"stop","session_id":"%s","cwd":"%s","input_tokens":400000,"background_tasks":%s,"ts":%s}\n' \
                "$cur" "$(cat "$D/cwd")" "$(cat "$D/bg-after" 2>/dev/null || echo 0)" "$(date +%s)" > "$(cat "$D/ctx-dir")/$cur.stop.json"
            fi
            # A hook the case sets runs as its turn ends (for example, the Stop
            # hook that makes a busy worker idle).
            [ ! -x "$D/on-answer" ] || "$D/on-answer"
            ;;
        esac
        continue
        ;;
      *) continue ;;
    esac
    mkdir -p "${msg%/*}/handled" && mv "$msg" "${msg%/*}/handled/"
  done
}
# Each launch is the next successor session; its first statusline record carries
# the token count the case names (80000 unless successor-tokens says otherwise,
# and a count of null models a status line before the first model call).
successor_starts() {
  local wt now n tokens own
  wt=$(cat "$D/cwd")
  now=$(date +%s)
  n=$(( $(cat "$D/successor-n" 2>/dev/null || echo 0) + 1 ))
  printf '%s' "$n" > "$D/successor-n"
  printf 'successor-%s' "$n" > "$D/cur-sid"
  tokens=$(cat "$D/successor-tokens" 2>/dev/null || echo 80000)
  printf '{"v":1,"source":"statusline","session_id":"successor-%s","cwd":"%s","project_dir":"%s","percent":8,"window":1000000,"input_tokens":%s,"ts":%s}\n' \
    "$n" "$wt" "$wt" "$tokens" "$now" > "$(cat "$D/ctx-dir")/successor-$n.json"
  # A case that gives the successor a log: its transcript_path is named in its
  # gauge record, and the log is the case's template with @OWN@ replaced by the
  # stem of the note this roll just wrote (the newest *.final.md).
  if [ -f "$D/successor-log-template" ]; then
    own=$(ls -t "$(cat "$D/handoffs-dir")"/*.final.md 2>/dev/null | head -1)
    own=${own##*/}
    own=${own%.final.md}
    sed "s/@OWN@/$own/g" "$D/successor-log-template" > "$D/successor-log.jsonl"
    jq -c --arg p "$D/successor-log.jsonl" '. + {transcript_path: $p}' "$(cat "$D/ctx-dir")/successor-$n.json" \
      > "$D/rec.tmp" && mv "$D/rec.tmp" "$(cat "$D/ctx-dir")/successor-$n.json"
  fi
}
case "${1:-}" in
  send-keys)
    shift
    literal=0
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || payload=$(cat "$staged")
          ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command.$target" ;;
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*)
          cat "$D/becomes" > "$D/command.$target"
          successor_starts
          ;;
        ': Firstmate instruction waiting:'*)
          printf 'doorbell\n' >> "$D/rings"
          # A worker that is mid-turn leaves the doorbell unread until the case
          # ends its turn (defer-read back to 0, then a doorbell again).
          [ "$(cat "$D/defer-read" 2>/dev/null)" = 1 ] || answer_inbox
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
    fi
    exit 0 ;;
  display-message)
    target=
    prev=
    for a in "$@"; do
      if [ "$prev" = -t ]; then target=$a; fi
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*)
          if [ -f "$D/command.$target" ]; then cat "$D/command.$target"; else cat "$D/command"; fi
          printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
      prev=$a
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
run() {
  [ -f "$D/nm-running" ] || return 0
  cat <<EOF
run:
  id: "01RUN"
  branch: $(cat "$D/branch")
  status: running
  head: "$(git -C "$(cat "$D/cwd")" rev-parse HEAD)"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
EOF
}
case "${1:-} ${2:-}" in
  'daemon status') printf '  ● daemon running (pid 4242)\n' ;;
  'axi '|'axi status') run ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  ''|*[!0-9.]*) ;;
  *) /bin/sleep 0.01 ;;
esac
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> [kind]: a home holding one local Claude worker that is
# eligible as built: 40% of a 1M window, idle on its Claude hook, no
# background tasks, a clean worktree, and no validation run. Echoes the case
# dir; its task id is in <dir>/id.
new_case() {
  local name=$1 kind=${2:-ship} dir home wt id now
  dir="$TMP_ROOT/$name"
  home="$dir/home"
  wt="$dir/wt"
  id="w-$name-$$"
  now=$(date +%s)
  mkdir -p "$home/state/ctx" "$home/data/$id" "$home/config" "$dir/fake" "$dir/user-home"
  printf '%s' "$id" > "$dir/id"
  printf '%s\n' "/tmp/fm-$id" >> "$FM_TEST_CLEANUP_REGISTRY"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  : > "$dir/fake/rings"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_stub "$dir"
  fm_git_worktree "$dir/proj" "$wt" "task-$id"
  printf '%s\n' '# Task' "## Captain's intent" 'Exercise the worker rollover.' '' '## Firstmate spec' \
    'Keep working until asked to stop.' > "$home/data/$id/brief.md"
  fm_write_meta "$home/state/$id.meta" \
    "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$dir/proj" \
    "harness=claude" "kind=$kind" "mode=no-mistakes" "yolo=off" "branch=task-$id" \
    "model=default" "effort=default" "spawn_gen=s$((now - 3600)).1.1"
  printf 'fm-%s\n' "$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s' "task-$id" > "$dir/fake/branch"
  printf '%s' "$home/state/ctx" > "$dir/fake/ctx-dir"
  printf '%s' "$home/state/$id.inbox" > "$dir/fake/answer-inbox"
  printf '%s' "$home/state/$id.status" > "$dir/fake/answer-status"
  printf '%s' "$home/data/$id/report.md" > "$dir/fake/report"
  printf '%s' "$home/data/$id/handoffs" > "$dir/fake/handoffs-dir"
  printf 'old-w-1' > "$dir/fake/cur-sid"
  "$ROOT/bin/fm-busy-event.sh" arm "$home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  set_gauge "$dir" 40 1000000 400000 0
  printf '%s\n' "$dir"
}

# The worker's own session records, written under its worktree a minute ago.
# The session id is old-w-1 unless a sixth argument names another (a successor
# that has grown fat again), and a seventh sets how many seconds ago they were
# written (60; a relaunched worker's records must postdate its relaunch, so 0).
set_gauge() {  # <case-dir> <percent> <window> <tokens> <background-tasks> [session-id] [age-seconds]
  local ctx="$1/home/state/ctx" wt="$1/wt" ts sid=${6:-old-w-1}
  ts=$(( $(date +%s) - ${7:-60} ))
  printf '{"v":1,"source":"statusline","session_id":"%s","cwd":"%s","project_dir":"%s","percent":%s,"window":%s,"input_tokens":%s,"ts":%s}\n' \
    "$sid" "$wt" "$wt" "$2" "$3" "$4" "$ts" > "$ctx/$sid.json"
  printf '{"v":1,"source":"stop","session_id":"%s","cwd":"%s","input_tokens":%s,"background_tasks":%s,"ts":%s}\n' \
    "$sid" "$wt" "$4" "$5" "$((ts - 1))" > "$ctx/$sid.stop.json"
}

# The ISO time <seconds> ago, as a Stop record's usage_ts carries it.
iso_ago() {  # <seconds>
  local e=$(( $(date +%s) - $1 ))
  date -u -d "@$e" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$e" +%Y-%m-%dT%H:%M:%S.000Z
}

# Put a usage_ts <seconds> ago in the worker's Stop record: the last model call
# its last turn saw, which the cache clock reads first.
set_usage() {  # <case-dir> <seconds-ago> [session-id]
  local f="$1/home/state/ctx/${3:-old-w-1}.stop.json"
  jq -c --arg u "$(iso_ago "$2")" '. + {usage_ts: $u}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

rollover() {  # <case-dir> <args...>
  local dir=$1
  shift
  # The host's real load must not decide a fixture, so it is pinned low here and
  # raised only by the load case. A relaunch pre-registers Claude workspace
  # trust under HOME, so HOME is a throwaway.
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_ROLLOVER_TEST_LOAD="${FM_ROLLOVER_TEST_LOAD:-0.5}" \
    FM_SPAWN_NO_GUARD=1 FM_ROLLOVER_ANSWER_WAIT="${FM_TEST_ANSWER_WAIT:-20}" \
    FM_ROLLOVER_BUSY_WAIT="${FM_TEST_BUSY_WAIT:-30}" \
    FM_ROLLOVER_SCORE_WAIT="${FM_TEST_SCORE_WAIT:-2}" \
    FM_ROLLOVER_POLL=1 FM_ROLLOVER_IDLE_WAIT=2 FM_ROLLOVER_VERIFY_WAIT="${FM_TEST_VERIFY_WAIT:-20}" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$ROLLOVER" "$@" 2>&1
}

expect_refusal() {  # <case-dir> <needle> <label>
  local out rc
  out=$(rollover "$1" check "$(cat "$1/id")"); rc=$?
  expect_code 1 "$rc" "$3"$'\n'"$out"
  assert_contains "$out" "ineligible: " "$3"
  assert_contains "$out" "$2" "$3"
}

# --- 1. eligibility ------------------------------------------------------------

test_eligible_at_the_worker_threshold() {
  local dir out rc
  dir=$(new_case baseline)
  set_gauge "$dir" 32 1000000 320000 0
  out=$(rollover "$dir" check "$(cat "$dir/id")"); rc=$?
  expect_code 0 "$rc" "a worker at 320000 tokens should pass the default threshold"$'\n'"$out"
  assert_contains "$out" "eligible: context 32% (320000 of 1000000 tokens), idle, last turn 1m ago, cache warm, nothing in flight" \
    "the verdict should carry the gauge numbers and the cache clock"
  assert_contains "$out" "dry-run: config/rollover-crew-live does not cover it" "check must name the worker live switch"
  dir=$(new_case scout scout)
  rollover "$dir" check "$(cat "$dir/id")" >/dev/null || fail "an idle scout past its threshold should be eligible"
  pass "a ship and a scout past the default threshold are eligible, and check names the worker live switch"
}

# --- 2. the second mate path's refusals ------------------------------------------

test_same_refusals_as_the_secondmate_path() {
  local dir id now
  dir=$(new_case refusals)
  id=$(cat "$dir/id")
  "$ROOT/bin/fm-busy-event.sh" retire "$dir/home/state" "$id" --current-gen >/dev/null
  expect_refusal "$dir" "busy-state is 'unknown missing'" "an unknown busy-state must never read as idle"
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null

  printf 'needs-decision [key=q1] [at=1]: which shape?\n' > "$dir/home/state/$id.status"
  expect_refusal "$dir" "open decision or captain hold on its status log (key q1)" "an open decision must block the roll"
  printf 'resolved [key=q1] [at=2]: answered\n' >> "$dir/home/state/$id.status"
  rollover "$dir" check "$id" >/dev/null || fail "a resolved decision should no longer block the roll"

  mkdir -p "$dir/home/state/$id.inbox"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nplease also check Y\n' > "$dir/home/state/$id.inbox/001.msg"
  expect_refusal "$dir" "has not handled the steering message 001.msg" "an unhandled steer is the worker's owed reply"
  mkdir -p "$dir/home/state/$id.inbox/handled" && mv "$dir/home/state/$id.inbox/001.msg" "$dir/home/state/$id.inbox/handled/"

  FM_ROLLOVER_TEST_LOAD=999 expect_refusal "$dir" "host 1-minute load 999 is above the" "a host above its load bound must not roll"

  now=$(date +%s)
  mkdir -p "$dir/home/state/rollover"
  printf '%s\n' "$((now - 60))" > "$dir/home/state/rollover/$id.attempts"
  expect_refusal "$dir" "under the 7200s minimum interval" "a recent attempt must block the roll"
  rm -f "$dir/home/state/rollover/$id.attempts"

  set_gauge "$dir" 24 1000000 240000 0
  expect_refusal "$dir" "its context of 240000 tokens is below the 250000-token threshold" "a worker under its threshold must not roll"
  printf 'threshold-tokens %s 200000\n' "$id" > "$dir/home/config/rollover"
  rollover "$dir" check "$id" >/dev/null || fail "a per-task threshold should win over the default"
  set_gauge "$dir" 40 200000 80000 0
  printf 'threshold-tokens 50000\n' > "$dir/home/config/rollover"
  expect_refusal "$dir" "under twice the 87000-token restart floor" "a small-window worker must not roll into its own floor"
  rm -f "$dir/home/config/rollover"
  rm -f "$dir/home/state/ctx/old-w-1.json" "$dir/home/state/ctx/old-w-1.stop.json"
  expect_refusal "$dir" "no gauge record names its session" "a worker with no gauge record must not roll"
  pass "refuses when unknown, with an open decision or unhandled steer, under load, by pacing, threshold, floor, and without a gauge record"
}

test_background_tasks_no_longer_block_eligibility() {
  local dir id out rc
  dir=$(new_case background)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 2
  out=$(rollover "$dir" check "$id"); rc=$?
  expect_code 0 "$rc" "a known background-task count must not make a worker ineligible"$'\n'"$out"
  assert_contains "$out" 'it has 2 background tasks it would be asked to stop or list under "## Restart list"' \
    "the verdict must say how many tasks it would be asked to stop"
  # No Stop record at all is a worker held in one long turn: still eligible, its
  # count unknown until it answers (the gate then reads it from a Stop record).
  rm -f "$dir/home/state/ctx/old-w-1.stop.json"
  out=$(rollover "$dir" check "$id"); rc=$?
  expect_code 0 "$rc" "a worker with no Stop record must still be asked"$'\n'"$out"
  assert_contains "$out" "its background-task count is unknown (it has not ended a turn, so there is no gauge Stop record)" \
    "the verdict must say the count is unknown and why"
  pass "a known background-task count is eligible, and so is an unknown one for a worker held in one long turn"
}

# --- 3. worker-specific refusals ---------------------------------------------------

test_ship_mid_pipeline_and_finished_worker() {
  local dir id
  dir=$(new_case pipeline)
  id=$(cat "$dir/id")
  : > "$dir/fake/nm-running"
  expect_refusal "$dir" "it is mid-pipeline: a no-mistakes validation run is under way" "a ship mid-pipeline must not roll"
  rm -f "$dir/fake/nm-running"
  rollover "$dir" check "$id" >/dev/null || fail "the ship should be eligible once its run is gone"
  printf 'done [at=1]: ready in branch task-%s\n' "$id" > "$dir/home/state/$id.status"
  expect_refusal "$dir" "its latest status is done, so its task is over" "a finished worker must not roll"
  pass "refuses a ship mid-pipeline and a worker whose task is over"
}

# A captain-driven crew (bin/fm-driver.sh) is in conversation with the captain,
# and a roll would interrupt it: it is skipped while the captain engaged it (typed
# to it, or marked it) within the last day, and judged like any other worker after.
test_captain_driven_worker_is_skipped_while_the_captain_is_engaged() {
  local dir id now typed
  dir=$(new_case driven)
  id=$(cat "$dir/id")
  now=$(date +%s)
  rollover "$dir" check "$id" >/dev/null || fail "fixture: the worker should be eligible before it is marked"

  printf 'driver=captain\ndriver_since=%s\ndriver_by=captain\n' "$now" >> "$dir/home/state/$id.meta"
  expect_refusal "$dir" "it is captain-driven and the captain engaged it within the last day, so a roll would interrupt that conversation" \
    "a freshly marked worker must not roll"

  # The mark is old, and the captain last typed to the crew two days ago.
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$(cat "$dir/fake/cwd")" "project=$dir/proj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" "branch=task-$id" \
    "model=default" "effort=default" "spawn_gen=s$((now - 3600)).1.1" \
    "driver=captain" "driver_since=$((now - 259200))" "driver_by=captain"
  typed="$dir/home/state/$id.captain-typed"
  : > "$typed"
  fm_touch_epoch $((now - 172800)) "$typed"
  rollover "$dir" check "$id" >/dev/null || fail "a marked worker the captain left two days ago should be eligible"

  touch "$typed"
  expect_refusal "$dir" "it is captain-driven and the captain engaged it within the last day" "typing within the day must hold the roll"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$(cat "$dir/fake/cwd")" "project=$dir/proj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" "branch=task-$id" \
    "model=default" "effort=default" "spawn_gen=s$((now - 3600)).1.1"
  rollover "$dir" check "$id" >/dev/null || fail "a cleared mark must stop holding the roll even with typing evidence on file"
  pass "a captain-driven worker is not rolled while the captain engaged it within the last day, and rolls like any other afterwards"
}

test_scout_with_unwritten_report_is_held_and_told() {
  local dir id audit
  dir=$(new_case report scout)
  id=$(cat "$dir/id")
  printf 'no-report' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  audit=$(cat "$dir/home/state/rollover/audit.log")
  assert_contains "$audit" "kind=scout outcome=held" "a scout without its report must be held"
  assert_contains "$audit" "its report at $dir/home/data/$id/report.md was not written since the request" \
    "the held reason must name the unwritten report"
  assert_no_grep '/exit' "$dir/fake/literal" "a scout with an unwritten report was stopped"
  assert_contains "$(cat "$dir/home/state/$id.inbox/handled/001.msg")" "into your report at $dir/home/data/$id/report.md" \
    "a scout's request must ask for its report"
  assert_grep "Context rollover called off: its report" "$dir/fake/called-off" \
    "a worker that stopped for the roll must be told it is off"
  pass "a scout whose report is unwritten is held, and told the roll is off"
}

# --- 4. switches -----------------------------------------------------------------

test_worker_live_switch_is_separate() {
  local dir id log
  dir=$(new_case switch)
  id=$(cat "$dir/id")
  : > "$dir/home/config/rollover-live"
  rollover "$dir" tick >/dev/null
  log=$(cat "$dir/home/state/rollover/log")
  assert_contains "$log" "second mates: live for every eligible one; crewmates and scouts: dry-run: config/rollover-crew-live is absent" \
    "the pass must log each live switch"
  assert_contains "$log" "$id dry-run: would roll: context 40%" "the second mate switch must not make a worker live"
  assert_contains "$log" "relaunched through fm-control.sh relaunch --note-file" "the dry-run line must say what a worker roll does"
  printf 'someone-else\n' > "$dir/home/config/rollover-crew-live"
  rollover "$dir" tick >/dev/null
  assert_absent "$dir/home/state/$id.inbox" "a worker the switch does not list was sent a request"
  assert_absent "$dir/home/state/rollover/$id.attempts" "dry-run recorded an attempt"
  assert_no_grep '/exit' "$dir/fake/literal" "dry-run stopped an agent"
  pass "the worker live switch is separate, and dry-run touches nothing"
}

# --- 5. live rolls ---------------------------------------------------------------

test_no_answer_means_no_restart() {
  local dir id
  dir=$(new_case silent)
  id=$(cat "$dir/id")
  # The worker reads the request and never answers it.
  printf 'read-only' > "$dir/fake/answer-mode"
  : > "$dir/home/config/rollover-crew-live"
  FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker that never answered was stopped"
  assert_absent "$dir/home/state/$id.control-relaunch" "a restart transaction was opened without the answer"
  assert_grep "outcome=unanswered" "$dir/home/state/rollover/audit.log" "the audit must record the unanswered roll"
  assert_grep "it read the request but did not answer within 1s" "$dir/home/state/rollover/audit.log" \
    "the audit must say the worker read the request"
  assert_grep "load stuck-crewmate-recovery for $id and tell the captain" "$dir/home/state/.wake-queue" \
    "the notice must hand the worker to stuck recovery"
  assert_present "$dir/home/state/rollover/$id.attempts" "an unanswered request still spends an attempt"
  assert_grep "Context rollover withdrawn: it read the request but did not answer within 1s" "$dir/fake/withdrawn" \
    "a worker that read the request must be told it is withdrawn"
  pass "without the answer nothing is restarted, the worker is told the request is withdrawn, and the notice hands it to stuck recovery"
}

test_blocked_and_declined_are_held_and_an_unnamed_path_is_not() {
  local dir id request
  dir=$(new_case blocked)
  id=$(cat "$dir/id")
  printf 'blocked' > "$dir/fake/answer-mode"
  : > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a blocked answer must be held"
  assert_grep "it answered blocked: cannot write down the review thread" "$dir/home/state/rollover/audit.log" \
    "the held reason must carry the worker's own words"
  assert_no_grep "cannot write down" "$dir/home/state/.wake-queue" "the notice must not carry text the worker wrote"

  dir=$(new_case decline)
  id=$(cat "$dir/id")
  printf 'decline' > "$dir/fake/answer-mode"
  : > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "it declined for now: not ready for the context rollover: mid-edit" "$dir/home/state/rollover/audit.log" \
    "a decline must hold the roll"
  assert_absent "$dir/fake/called-off" "a worker that kept working was sent a call-off"

  dir=$(new_case dirty)
  id=$(cat "$dir/id")
  printf 'draft\n' > "$dir/wt/notes.txt"
  : > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  # The code lists the uncommitted paths for the successor, so a note that omits
  # one is not held: the request says so, and the facts block carries the path.
  request=$(cat "$dir/home/state/$id.inbox/handled/001.msg")
  assert_contains "$request" 'Your local copy has uncommitted changes (notes.txt). Firstmate lists their paths for your successor in the facts block, so do not copy the paths.' \
    "the request must show the uncommitted paths and say firstmate lists them"
  assert_contains "$request" 'say why they stay uncommitted' "the request must ask only for why they stay uncommitted"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "a note that names no uncommitted path must not hold the roll"
  assert_contains "$(cat "$dir/home/data/$id/brief.md")" "    ?? notes.txt" "the successor's instructions must list the path from the facts block"
  assert_present "$dir/wt/notes.txt" "the relaunch lost an uncommitted change"
  for dir in "$TMP_ROOT/blocked" "$TMP_ROOT/decline"; do
    assert_no_grep '/exit' "$dir/fake/literal" "a held worker was stopped ($dir)"
  done
  pass "a blocked answer and a decline hold the roll with the worker running, and a note that omits an uncommitted path does not"
}

test_refused_relaunch_calls_the_roll_off() {
  local dir id
  dir=$(new_case refused)
  id=$(cat "$dir/id")
  # An unreadable tool-exclusion list makes fm-control refuse before it stops
  # the agent, so the worker that answered ready is still there, waiting.
  mkdir "$dir/home/config/crew-exclude-tools"
  : > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "kind=ship outcome=failed" "$dir/home/state/rollover/audit.log" "a refused relaunch must be recorded as failed"
  assert_no_grep '/exit' "$dir/fake/literal" "a refused relaunch stopped the agent"
  assert_not_contains "$(cat "$dir/home/data/$id/brief.md")" "## Progress note" "a refused relaunch left the note in the brief"
  assert_grep "Context rollover called off: the relaunch did not go through" "$dir/fake/called-off" \
    "a worker left waiting after a refused relaunch must be told the roll is off"
  assert_grep "outcome unknown - read the last state/rollover/audit.log record" "$dir/home/state/.wake-queue" \
    "the notice must send firstmate to the audit record"
  pass "a relaunch refused before the agent stopped is reported, and the waiting worker is told the roll is off"
}

# A worker with background tasks is asked to stop what it can and list them; the
# gate then needs a list in its note with at least as many entries as the count
# when it was asked.
test_background_tasks_need_a_restart_list_at_the_gate() {
  local dir id request brief
  dir=$(new_case list-ok)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 2
  printf '2' > "$dir/fake/restart-entries"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  request=$(cat "$dir/home/state/$id.inbox/handled/001.msg")
  assert_contains "$request" 'Under a heading "## Restart list" in that note, list every background task and monitor you started' \
    "the request must ask for the restart list"
  assert_contains "$request" 'or "not needed: <why>"' "the request must allow a not-needed entry"
  assert_contains "$request" "Your context gauge shows 2 running, so list at least 2 entries." "the request must name the count"
  assert_contains "$request" "Then stop the background tasks and monitors you can stop without losing work (any still running when you answer ends with the restart, so it must be on your restart list)." \
    "the request must tell the worker to stop what it can and list the rest before it answers"
  assert_contains "$request" "any still running when you answer ends with the restart, so each of those needs an entry" \
    "the restart-list paragraph must say a running task needs an entry"
  assert_contains "$request" "Start each entry below again first, then continue." "the request must put the successor's instruction in the note"
  assert_equals 2 "$(cat "$dir/home/state/rollover/$id.bg")" "the count must be recorded with the attempt"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "a full list and a fresh 0 must pass the gate"
  brief=$(cat "$dir/home/data/$id/brief.md")
  assert_contains "$brief" "## Restart list" "the restart list must reach the successor through its brief"

  dir=$(new_case list-missing)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 2
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker with no restart list was restarted"
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a missing restart list must hold the restart"
  assert_grep 'its note has 0 entries under "## Restart list", but the session had 2 background tasks when it was asked' \
    "$dir/home/state/rollover/audit.log" "the held reason must name the shortfall"
  assert_grep "Context rollover called off: its note has 0 entries" "$dir/fake/called-off" \
    "a worker that stopped for the roll must be told it is off"

  dir=$(new_case list-short)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 3
  printf '2' > "$dir/fake/restart-entries"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker with too short a restart list was restarted"
  assert_grep 'its note has 2 entries under "## Restart list", but the session had 3 background tasks' \
    "$dir/home/state/rollover/audit.log" "a list shorter than the count must hold the restart"

  # No background task when asked: no list is owed.
  dir=$(new_case list-none)
  id=$(cat "$dir/id")
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "no background task means no restart list is owed"
  assert_contains "$(cat "$dir/home/state/$id.inbox/handled/001.msg")" "Leave the heading out if you started none." \
    "a request with no background task must say the heading is optional"
  pass "a worker with background tasks owes a restart list with at least that many entries, and none otherwise"
}

test_gate_lets_running_tasks_ride_on_the_list_and_needs_a_fresh_record() {
  local dir id facts
  # A task still running when the worker answers ends with the restart, so the
  # gate accepts it when the restart list has an entry for it.
  dir=$(new_case still-running)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 1
  printf '1' > "$dir/fake/restart-entries"
  printf '1' > "$dir/fake/bg-after"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" \
    "a task still running after the answer must not hold a roll whose list covers it"
  facts=$(cat "$(find "$dir/home/data/$id/handoffs" -maxdepth 1 -name '*.final.md' | head -1)")
  assert_contains "$facts" "Background tasks: 1 when asked, 1 still running when it answered (they ended with the restart" \
    "the facts must say what was still running when the worker answered"

  # Two running when it answers but one entry: held, naming the shortfall.
  dir=$(new_case running-unlisted)
  id=$(cat "$dir/id")
  set_gauge "$dir" 40 1000000 400000 1
  printf '1' > "$dir/fake/restart-entries"
  printf '2' > "$dir/fake/bg-after"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker with a running task and no list entry for it was restarted"
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a running task with no list entry must hold the restart"
  assert_grep '2 background tasks were still running when it answered, and its note has 1 entries under "## Restart list"' \
    "$dir/home/state/rollover/audit.log" "the held reason must name the shortfall"
  assert_grep "Context rollover called off: 2 background tasks were still running" "$dir/fake/called-off" \
    "a worker that stopped for the roll must be told it is off"

  # The worker's Stop record from before its answer reads 0, but it is stale.
  dir=$(new_case stale-stop)
  id=$(cat "$dir/id")
  : > "$dir/fake/stale-stop"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a stale Stop record let the worker be restarted"
  assert_grep "no gauge Stop record since its answer, so its background-task count is not current" \
    "$dir/home/state/rollover/audit.log" "a Stop record older than the answer must hold the restart"
  pass "the gate lets a running task ride on the restart list, refuses one with no entry, and refuses a Stop record older than the answer"
}

# A worker held in one long turn has no Stop record, so its count is unknown when
# it is asked. It is asked anyway, the request says every task must be listed,
# and the gate reads the count from the Stop record its turn end writes.
test_a_worker_with_no_stop_record_is_asked_and_the_gate_reads_the_count_after_its_answer() {
  local dir id request
  dir=$(new_case no-stop)
  id=$(cat "$dir/id")
  rm -f "$dir/home/state/ctx/old-w-1.stop.json"
  printf '1' > "$dir/fake/restart-entries"
  printf '1' > "$dir/fake/bg-after"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  request=$(cat "$dir/home/state/$id.inbox/handled/001.msg")
  assert_contains "$request" "Your context gauge has no count yet, so list every one you started." \
    "a request sent with no count must say the worker has to list every task"
  assert_equals - "$(cat "$dir/home/state/rollover/$id.bg")" "an unknown count must be recorded as unknown, never as 0"
  assert_grep "an unknown number of background tasks" "$dir/home/state/rollover/log" "the roll line must say the count was unknown"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" \
    "the Stop record written at its answer must satisfy the gate"
  assert_contains "$(cat "$(find "$dir/home/data/$id/handoffs" -maxdepth 1 -name '*.final.md' | head -1)")" \
    "Background tasks: unknown when asked, 1 still running when it answered" "the facts must say the count was unknown when asked"

  # Never answered with a Stop record: the gate waits for one and then holds.
  dir=$(new_case no-stop-held)
  id=$(cat "$dir/id")
  rm -f "$dir/home/state/ctx/old-w-1.stop.json"
  : > "$dir/fake/stale-stop"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker with no Stop record after its answer was restarted"
  assert_grep "no gauge Stop record since its answer" "$dir/home/state/rollover/audit.log" "the gate must hold when no Stop record follows the answer"
  pass "a worker with no Stop record is asked and listed, restarts on the count its turn end records, and is held when none arrives"
}

test_live_roll_relaunches_with_the_note() {
  local dir id out audit request note brief doorbell_line exit_line i
  dir=$(new_case live)
  id=$(cat "$dir/id")
  printf 'draft\n' > "$dir/wt/notes.txt"
  : > "$dir/fake/name-dirty"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  # Through the watcher's entry point: the pass starts the roll detached.
  out=$(rollover "$dir" tick)
  assert_grep "$id rolling: starting a live roll" "$dir/home/state/rollover/log" "the live pass did not start a roll"$'\n'"$out"
  i=0
  while [ ! -s "$dir/home/state/rollover/audit.log" ] || [ -d "$dir/home/state/rollover/.rolling" ]; do
    i=$((i + 1))
    [ "$i" -le 600 ] || fail "the detached roll did not finish"$'\n'"$(cat "$dir/home/state/rollover/log")"
    /bin/sleep 0.5
  done

  request=$(cat "$dir/home/state/$id.inbox/handled/001.msg")
  assert_contains "$request" "Write down everything that exists only in this conversation" "the request must ask for the whole write-down"
  assert_contains "$request" "every instruction firstmate or the captain gave you directly in this conversation" \
    "the request must name direct instructions as conversation-only knowledge"
  assert_contains "$request" "Nothing sensitive" "the note must exclude sensitive content"
  assert_contains "$request" "Never answer with done" "the request must keep the worker off its terminal verb"
  assert_not_contains "$request" "/stow" "a worker must not be asked to curate a home's memory"
  audit=$(cat "$dir/home/state/rollover/audit.log")
  [ "$(printf '%s\n' "$audit" | grep -c .)" = 1 ] || fail "one roll must write exactly one audit record"
  assert_contains "$audit" "kind=ship outcome=restarted verify=pass pct=40 tokens=400000 window=1000000 old_session=old-w-1 new_session=successor-1" \
    "the audit must record the restart, the check, and the numbers"$'\n'"$audit"
  note=$(sed -n 's/.*handoff=\([^ ]*\).*/\1/p' "$dir/home/state/rollover/audit.log")
  case "$note" in "$dir/home/data/$id/handoffs/"*.md) ;; *) fail "the note is not under data/$id/handoffs: $note" ;; esac
  # The cache clock rides on the line the roll writes as it sends the request and on its audit record.
  grep -Eq "roll started at 40% \(400000 of 1000000 tokens, session old-w-1, 0 background tasks, last turn [0-9]+m ago, cache warm\)" \
    "$dir/home/state/rollover/log" || fail "the roll's request line must carry the cache clock"$'\n'"$(cat "$dir/home/state/rollover/log")"
  printf '%s\n' "$audit" | grep -Eq ' new_tokens=80000 cache=warm cache_age=[0-9]+ secs=' \
    || fail "the audit record must carry the cache word and age as the request went out"$'\n'"$audit"

  # Ask, then wait for the answer, then restart: the doorbell precedes /exit.
  doorbell_line=$(grep -n '^: Firstmate instruction waiting: ' "$dir/fake/literal" | head -1 | cut -d: -f1)
  exit_line=$(grep -n '^/exit$' "$dir/fake/literal" | head -1 | cut -d: -f1)
  [ -n "$doorbell_line" ] && [ -n "$exit_line" ] || fail "the ask or the restart never happened"$'\n'"$(cat "$dir/home/state/rollover/log")"
  [ "$doorbell_line" -lt "$exit_line" ] || fail "the worker was stopped before it was asked"

  brief=$(cat "$dir/home/data/$id/brief.md")
  assert_contains "$brief" "## Progress note (" "the relaunch must append a progress note to the brief"
  assert_contains "$brief" "Next step: rerun the focused fixture." "the progress note must be the worker's own note"
  assert_contains "$brief" "- notes.txt: draft kept for the successor" "the note must carry the named uncommitted path"
  assert_grep 'phase=complete' "$dir/home/state/$id.control-relaunch" "the relaunch transaction must complete"
  assert_present "$dir/wt/notes.txt" "the relaunch lost an uncommitted change"
  [ "$(grep -c "check: rollover $id restarted" "$dir/home/state/.wake-queue")" = 1 ] || fail "one roll must queue exactly one captain notice"
  assert_grep "and its successor passed the check" "$dir/home/state/.wake-queue" "the notice must report the successor check"
  assert_absent "$dir/fake/called-off" "a restarted worker was sent a call-off"
  pass "live: asks for everything written down, waits for the paused answer, relaunches with the note in the brief, and checks the successor"
}

# --- 6. a busy worker ------------------------------------------------------------

# Mark the worker busy, as its UserPromptSubmit hook does.
mark_busy() {  # <case-dir>
  "$ROOT/bin/fm-busy-event.sh" apply "$1/home/state" "$(cat "$1/id")" busy --current-gen \
    --source claude-hook --event UserPromptSubmit >/dev/null
}

# A busy worker's turn ends <seconds> from now, in the background: its Stop hook
# makes it idle (unless <mode> says otherwise), it stops deferring the doorbell it
# was left holding, and it reads its inbox. The caller waits on END_TURN_PID.
END_TURN_PID=
end_turn_after() {  # <case-dir> <seconds> [idle|stay-busy]
  local dir=$1 secs=$2 mode=${3:-idle} id
  id=$(cat "$dir/id")
  (
    /bin/sleep "$secs"
    printf '0' > "$dir/fake/defer-read"
    [ "$mode" != idle ] || "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" "$id" idle --current-gen \
      --source claude-hook --event Stop >/dev/null
    PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" "$dir/fakebin/tmux" send-keys -t x -l ": Firstmate instruction waiting: read, act on and mv each \"\$FM_TASK_INBOX\"/*.msg to handled/."
  ) >/dev/null 2>&1 &
  END_TURN_PID=$!
}

# The inbox records still unread, and the ones moved to handled/.
unread_count() { find "$1/home/state/$(cat "$1/id").inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -c . || true; }
handled_count() { find "$1/home/state/$(cat "$1/id").inbox/handled" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -c . || true; }

# A worker that follows the request's finish command is acknowledged, answered,
# and restarted on it, with no status line or acknowledgement of its own.
test_live_roll_through_the_finish_command() {
  local dir id
  dir=$(new_case finish-cmd)
  id=$(cat "$dir/id")
  printf 'finish' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "finished: request acknowledged, and appended: paused [corr=" "$dir/fake/finish.out" \
    "the request's finish command must succeed: $(cat "$dir/fake/finish.out" 2>/dev/null)"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" \
    "the gate must accept what the finish command wrote"$'\n'"$(cat "$dir/home/state/rollover/audit.log")"
  assert_present "$dir/home/state/$id.inbox/handled/001.msg" "the request must be acknowledged"
  assert_contains "$(cat "$dir/home/data/$id/brief.md")" "rerun the focused fixture." "the note must reach the successor"
  pass "a worker that runs the request's finish command is restarted on its note"
}

test_a_finish_after_the_roll_gave_up_is_refused() {
  local dir id finish out rc audit
  dir=$(new_case finish-late)
  id=$(cat "$dir/id")
  printf 'facts' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
  audit=$(cat "$dir/home/state/rollover/audit.log")
  assert_contains "$audit" "outcome=unanswered" \
    "reading the facts must count as reading the request: $(cat "$dir/fake/facts.out" 2>/dev/null)"
  assert_present "$dir/fake/withdrawn" "a worker that read the request must be told it is withdrawn"
  finish=$(sed -n 's/^5\. Finish with this command[^:]*: //p' "$dir/fake/request.txt")
  out=$(env -u FM_HOME bash -c "$finish" 2>&1); rc=$?
  expect_code 1 "$rc" "a finish after the roll gave up must be refused"$'\n'"$out"
  assert_contains "$out" "no roll waits for this note any more" "the refusal must say why"
  # A worker that never answered may have no status log at all.
  ! grep -qs "ready for the context rollover" "$dir/home/state/$id.status" || fail "no ready line may be appended"
  pass "a worker that finishes after the roll gave up is told so, and does not stop for a restart"
}

test_a_busy_worker_is_asked_but_an_unknown_or_dead_one_is_not() {
  local dir id out rc
  dir=$(new_case busy-eligible)
  id=$(cat "$dir/id")
  mark_busy "$dir"
  out=$(rollover "$dir" check "$id"); rc=$?
  expect_code 0 "$rc" "a worker that is known to be busy should be eligible"$'\n'"$out"
  assert_contains "$out" "eligible: context 40% (400000 of 1000000 tokens), busy (its request waits in its steering inbox until its turn ends), last turn 1m ago, cache warm, nothing else in flight" \
    "the verdict must say the worker is busy and its request will wait"

  # A busy worker keeps every other quiet-state rule: an open decision, an
  # unhandled steer, and a validation run under way.
  printf 'needs-decision [key=q1] [at=1]: which shape?\n' > "$dir/home/state/$id.status"
  expect_refusal "$dir" "open decision or captain hold on its status log (key q1)" "a busy worker with an open decision must not roll"
  printf 'resolved [key=q1] [at=2]: answered\n' >> "$dir/home/state/$id.status"
  mkdir -p "$dir/home/state/$id.inbox"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nplease also check Y\n' > "$dir/home/state/$id.inbox/001.msg"
  expect_refusal "$dir" "has not handled the steering message 001.msg" "a busy worker with an unhandled steer must not roll"
  mkdir -p "$dir/home/state/$id.inbox/handled" && mv "$dir/home/state/$id.inbox/001.msg" "$dir/home/state/$id.inbox/handled/"
  : > "$dir/fake/nm-running"
  expect_refusal "$dir" "it is mid-pipeline: a no-mistakes validation run is under way" "a busy ship mid-pipeline must not roll"
  mv "$dir/fake/nm-running" "$dir/fake/nm-stopped"
  rollover "$dir" check "$id" >/dev/null || fail "the busy worker should be eligible again once its run is gone"

  # An unknown or a dead busy-state never passes, busy or not.
  "$ROOT/bin/fm-busy-event.sh" retire "$dir/home/state" "$id" --current-gen >/dev/null
  expect_refusal "$dir" "busy-state is 'unknown missing', and only a known idle or busy worker may roll" "an unknown busy-state must not roll"
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  mark_busy "$dir"
  : > "$dir/fake/windows"
  expect_refusal "$dir" "busy-state is 'dead endpoint-gone', and only a known idle or busy worker may roll" "a dead endpoint must not roll"
  pass "a known-busy worker is eligible with its other rules intact, while an unknown or dead busy-state is refused"
}

test_the_restart_still_waits_for_a_trusted_idle_after_the_answer() {
  local dir id
  dir=$(new_case busy-gate)
  id=$(cat "$dir/id")
  mark_busy "$dir"
  : > "$dir/home/config/rollover-crew-live"
  # It reads the request and answers ready, but its busy-state never goes idle.
  rollover "$dir" roll "$id" >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a worker that was still busy after its answer was restarted"
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a worker still busy after its answer must hold the restart"
  assert_grep "after its answer, busy-state is 'busy claude-hook', and only a trusted idle may be restarted (waited 2s)" \
    "$dir/home/state/rollover/audit.log" "the held reason must say the restart needs a trusted idle"
  assert_grep "Context rollover called off: after its answer, busy-state is 'busy claude-hook'" "$dir/fake/called-off" \
    "the worker that answered ready must be told the roll is off"
  pass "a worker that was busy when asked is still not restarted until a trusted idle read after its answer"
}

test_a_busy_worker_gets_its_answer_wait_from_the_moment_it_reads() {
  local dir id audit
  dir=$(new_case busy-late)
  id=$(cat "$dir/id")
  mark_busy "$dir"
  printf '1' > "$dir/fake/defer-read"
  : > "$dir/home/config/rollover-crew-live"
  # Its turn ends 7s after the request went out, past the 5s answer wait counted
  # from the send; it then reads, answers at once, and is idle.
  end_turn_after "$dir" 7
  FM_TEST_ANSWER_WAIT=5 FM_TEST_BUSY_WAIT=60 rollover "$dir" roll "$id" >/dev/null
  wait "$END_TURN_PID"
  audit=$(cat "$dir/home/state/rollover/audit.log")
  assert_contains "$audit" "outcome=restarted verify=pass" "a busy worker that read late and answered at once must be restarted"$'\n'"$audit"
  assert_not_contains "$audit" "unanswered" "the answer wait must not run while the worker was still in its turn"
  assert_equals 0 "$(unread_count "$dir")" "the request must have been read"
  assert_equals 1 "$(handled_count "$dir")" "only the request itself was ever sent"
  pass "a busy worker that reads its request after the answer wait has passed from the send still answers, and is restarted"
}

test_a_request_nobody_read_is_withdrawn_and_held() {
  local dir id i
  dir=$(new_case busy-never)
  id=$(cat "$dir/id")
  mark_busy "$dir"
  printf '1' > "$dir/fake/defer-read"
  : > "$dir/home/config/rollover-crew-live"
  FM_TEST_BUSY_WAIT=2 rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a request nobody read must end held"
  assert_no_grep "outcome=unanswered" "$dir/home/state/rollover/audit.log" "a request nobody read is not an unanswered one"
  assert_grep "it was still in its turn after 2s and never read the request, which was withdrawn" "$dir/home/state/rollover/audit.log" \
    "the audit must say the request was withdrawn"
  assert_equals 0 "$(unread_count "$dir")" "the withdrawn request must leave the inbox"
  assert_equals 1 "$(handled_count "$dir")" "only the request, moved aside, and no correction message to a worker that never read it"
  assert_contains "$(cat "$dir/home/state/$id.inbox/handled/001.msg")" "Context rollover: your session has passed its context threshold" \
    "the withdrawn record must be the request itself"
  assert_absent "$dir/fake/withdrawn" "a worker that never read the request was sent a correction"
  assert_no_grep '/exit' "$dir/fake/literal" "a worker that never read the request was stopped"
  assert_grep "held before the restart, with its agent left running" "$dir/home/state/.wake-queue" "the notice must be the held one"
  assert_no_grep "stuck-crewmate-recovery" "$dir/home/state/.wake-queue" "a worker in a long turn is not a stuck-recovery case"
  assert_present "$dir/home/state/rollover/$id.attempts" "the request went out, so it spends an attempt"

  # The off switch withdraws an unread request too, long before the busy wait ends.
  dir=$(new_case busy-off)
  id=$(cat "$dir/id")
  mark_busy "$dir"
  printf '1' > "$dir/fake/defer-read"
  : > "$dir/home/config/rollover-crew-live"
  ( /bin/sleep 2; : > "$dir/home/config/rollover-off" ) &
  i=$!
  FM_TEST_BUSY_WAIT=60 rollover "$dir" roll "$id" >/dev/null
  wait "$i"
  assert_grep "the off switch config/rollover-off is present" "$dir/home/state/rollover/audit.log" "the off switch must end the wait"
  assert_equals 0 "$(unread_count "$dir")" "the off switch must withdraw the unread request"
  assert_equals 1 "$(handled_count "$dir")" "the withdrawn request is the only record"
  pass "a request nobody read is moved aside, not answered later: busy-wait expiry and the off switch both withdraw it, with no message to a worker that never saw it"
}

# --- 7. no hard daily cap, and the breaker ---------------------------------------

test_no_daily_cap_by_default_and_a_number_still_limits() {
  local dir id now
  dir=$(new_case cap)
  id=$(cat "$dir/id")
  now=$(date +%s)
  mkdir -p "$dir/home/state/rollover"
  # Eight attempts in the last day, the newest more than the minimum interval ago.
  printf '%s\n' "$((now - 80000))" "$((now - 70000))" "$((now - 60000))" "$((now - 50000))" \
    "$((now - 40000))" "$((now - 30000))" "$((now - 20000))" "$((now - 10000))" > "$dir/home/state/rollover/$id.attempts"
  rollover "$dir" check "$id" >/dev/null || fail "eight attempts in a day must not stop a session when no cap is set"
  printf 'daily-cap 4\n' > "$dir/home/config/rollover"
  expect_refusal "$dir" "reached the daily cap of 4 attempts" "a configured cap must limit"
  printf 'daily-cap 4\ndaily-cap %s 9\n' "$id" > "$dir/home/config/rollover"
  rollover "$dir" check "$id" >/dev/null || fail "a per-session daily cap should win over the line for every session"
  printf 'daily-cap 0\n' > "$dir/home/config/rollover"
  rollover "$dir" check "$id" >/dev/null || fail "daily-cap 0 must mean no limit"
  printf 'daily-cap 8\n' > "$dir/home/config/rollover"
  expect_refusal "$dir" "reached the daily cap of 8 attempts" "a cap equal to the attempts must limit"
  pass "daily-cap defaults to no limit, 0 means no limit, and a number (for every session or one) still limits"
}

# Two live rolls on one worker whose successors each start above half the old
# size: the second trips the breaker.
test_two_rolls_that_do_not_shrink_trip_the_breaker() {
  local dir id out rc sizes
  dir=$(new_case breaker)
  id=$(cat "$dir/id")
  printf 'min-interval 0\n' > "$dir/home/config/rollover"
  printf '300000' > "$dir/fake/successor-tokens"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the first roll must restart the worker"
  assert_grep "new_tokens=300000" "$dir/home/state/rollover/audit.log" "the audit must carry the successor's size"
  sizes=$(cat "$dir/home/state/rollover/$id.sizes")
  case "$sizes" in *" 400000 300000") ;; *) fail "the first roll must record the old and the new size: $sizes" ;; esac
  assert_absent "$dir/home/state/rollover/$id.breaker" "one roll that did not shrink must not trip the breaker"
  assert_no_grep "stopped: its last two rolls" "$dir/home/state/.wake-queue" "one roll that did not shrink must not queue the breaker notice"

  # The successor grew fat again; the second roll ends above half again.
  set_gauge "$dir" 40 1000000 400000 0 successor-1 0
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  rollover "$dir" roll "$id" >/dev/null
  assert_equals 2 "$(grep -c "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log")" "the second roll must also restart the worker"
  assert_present "$dir/home/state/rollover/$id.breaker" "two rolls that did not shrink must trip the breaker"
  assert_grep "check: rollover $id stopped: its last two rolls each ended above half the old size" "$dir/home/state/.wake-queue" \
    "the breaker must queue one notice for the captain"
  [ "$(grep -c "rollover $id stopped" "$dir/home/state/.wake-queue")" = 1 ] || fail "the breaker must queue exactly one notice"

  # Even a session that is fat and past every other rule is now refused.
  set_gauge "$dir" 40 1000000 400000 0 successor-2 0
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  expect_refusal "$dir" "rolls are stopped for it: its last two rolls each ended above half its old size" "the breaker must stop further rolls"
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "fm-rollover.sh reset $id" "the refusal must name the command that clears it"
  out=$(rollover "$dir" tick) || true
  assert_no_grep "$id rolling: starting a live roll" "$dir/home/state/rollover/log" "a tripped session must not be started by the pass"

  out=$(rollover "$dir" reset "$id"); rc=$?
  expect_code 0 "$rc" "reset should succeed"$'\n'"$out"
  assert_contains "$out" "cleared the breaker for $id" "reset must say it cleared the breaker"
  assert_absent "$dir/home/state/rollover/$id.breaker" "reset must clear the breaker"
  assert_absent "$dir/home/state/rollover/$id.sizes" "reset must clear the size history, so a new trip needs two fresh rolls"
  rollover "$dir" check "$id" >/dev/null || fail "the session should be eligible again after a reset"
  out=$(rollover "$dir" reset "$id"); rc=$?
  expect_code 0 "$rc" "a second reset should be harmless"
  assert_contains "$out" "no breaker or retry clock is set for $id" "reset with no breaker must say so"
  out=$(rollover "$dir" reset 'bad/id'); rc=$?
  expect_code 2 "$rc" "reset must refuse a malformed id"
  pass "two rolls that end above half the old size trip the breaker, which stops the session and tells firstmate until reset clears it"
}

test_a_roll_that_shrinks_does_not_trip_the_breaker() {
  local dir id
  dir=$(new_case breaker-shrinks)
  id=$(cat "$dir/id")
  mkdir -p "$dir/home/state/rollover"
  printf '1 400000 390000\n' > "$dir/home/state/rollover/$id.sizes"
  printf 'min-interval 0\n' > "$dir/home/config/rollover"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the roll must restart the worker"
  assert_equals 2 "$(grep -c . "$dir/home/state/rollover/$id.sizes")" "the roll must add its own size line"
  assert_absent "$dir/home/state/rollover/$id.breaker" "a roll that halved the context must not trip the breaker, whatever came before"
  pass "a bad roll followed by one that shrinks the context leaves the breaker off"
}

test_a_successor_without_a_known_size_fails_the_check() {
  local dir id
  dir=$(new_case no-size)
  id=$(cat "$dir/id")
  printf 'null' > "$dir/fake/successor-tokens"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_TEST_VERIFY_WAIT=2 rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=fail" "$dir/home/state/rollover/audit.log" "a successor with no token count must not pass the check"
  assert_grep "no new session recorded its context for the worktree within 2s" "$dir/home/state/rollover/audit.log" \
    "the check must say the context was never recorded"
  assert_absent "$dir/home/state/rollover/$id.sizes" "an unknown size must not be recorded for the breaker"
  pass "the successor check waits for a known token count, so the breaker never reads a size that is not there"
}

# --- 8. the cache clock ------------------------------------------------------------

# Add one more eligible worker to a case's home: its own worktree, window, busy
# record, brief, and gauge records, with its last model call <usage-age> ago.
add_worker() {  # <case-dir> <name> <usage-age-seconds>
  local dir=$1 name=$2 age=$3 id wt ts now
  id="$name-$$"
  wt="$dir/wt-$name"
  now=$(date +%s)
  git -C "$dir/proj" worktree add --quiet -b "task-$id" "$wt"
  mkdir -p "$dir/home/data/$id"
  printf '%s\n' '# Task' "## Captain's intent" 'Exercise the worker rollover.' > "$dir/home/data/$id/brief.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$dir/proj" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off" "branch=task-$id" \
    "model=default" "effort=default" "spawn_gen=s$((now - 3600)).1.1"
  printf 'fm-%s\n' "$id" >> "$dir/fake/windows"
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  ts=$((now - 60))
  printf '{"v":1,"source":"statusline","session_id":"sid-%s","cwd":"%s","project_dir":"%s","percent":40,"window":1000000,"input_tokens":400000,"ts":%s}\n' \
    "$id" "$wt" "$wt" "$ts" > "$dir/home/state/ctx/sid-$id.json"
  printf '{"v":1,"source":"stop","session_id":"sid-%s","cwd":"%s","input_tokens":400000,"background_tasks":0,"usage_ts":"%s","ts":%s}\n' \
    "$id" "$wt" "$(iso_ago "$age")" "$((ts - 1))" > "$dir/home/state/ctx/sid-$id.stop.json"
  printf '%s' "$id"
}

test_the_cache_clock_in_the_verdict_and_the_logged_lines() {
  local dir id out rc
  dir=$(new_case cache)
  id=$(cat "$dir/id")
  # The gauge's own time when its Stop record has no usage_ts: a minute ago.
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "idle, last turn 1m ago, cache warm, nothing in flight" "a session with no usage_ts must fall back to the gauge's own time"
  set_usage "$dir" 300
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "idle, last turn 5m ago, cache warm, nothing in flight" "a recent usage_ts must read warm"
  set_usage "$dir" 10800
  out=$(rollover "$dir" check "$id"); rc=$?
  expect_code 0 "$rc" "a cold cache must never make a session ineligible"$'\n'"$out"
  assert_contains "$out" "idle, last turn 3h ago, cache cold, the next message re-sends about 400k tokens, nothing in flight" \
    "an old usage_ts must read cold, with the tokens the next message re-sends"
  out=$(FM_ROLLOVER_CACHE_SECS=14400 rollover "$dir" check "$id")
  assert_contains "$out" "last turn 3h ago, cache warm" "the warm bound must follow FM_ROLLOVER_CACHE_SECS"
  # A busy worker is inside a turn: the previous turn's usage_ts is stale, the newest gauge write is not.
  mark_busy "$dir"
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "last turn 1m ago, cache warm" "a busy worker's clock must read its newest gauge write, not the last Stop record's call"
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" "$id" idle --current-gen --source claude-hook --event Stop >/dev/null

  # The lines a pass logs carry it too.
  rollover "$dir" tick >/dev/null
  assert_grep "$id dry-run: would roll: context 40% (400000 of 1000000 tokens), idle, last turn 3h ago, cache cold, the next message re-sends about 400k tokens" \
    "$dir/home/state/rollover/log" "the dry-run line must carry the cache clock"
  pass "the verdict and the pass's log line carry the age of the last turn and warm or cold, status only"
}

test_the_oldest_warm_cache_rolls_first() {
  local dir main a b c d i passes
  dir=$(new_case order)
  main=$(cat "$dir/id")
  set_usage "$dir" 10800
  a=$(add_worker "$dir" a-cold 7200)
  b=$(add_worker "$dir" b-warm 600)
  c=$(add_worker "$dir" c-warm 1800)
  d=$(add_worker "$dir" d-warm 1200)
  printf '%s\n' "$a" "$b" "$c" "$d" "$main" > "$dir/home/config/rollover-crew-live"
  printf 'min-interval 86400\n' > "$dir/home/config/rollover"
  passes=0
  one_pass() {
    local n=0
    passes=$((passes + 1))
    rollover "$dir" tick >/dev/null
    while [ -d "$dir/home/state/rollover/.rolling" ] || [ "$(grep -c 'roll ended' "$dir/home/state/rollover/log" 2>/dev/null)" -lt "$passes" ]; do
      n=$((n + 1))
      [ "$n" -le 600 ] || fail "the detached roll did not finish"$'\n'"$(cat "$dir/home/state/rollover/log")"
      /bin/sleep 0.5
    done
  }
  # Warm 30m, 20m, 10m and two cold ones: the warm session closest to going cold goes first.
  FM_TEST_BUSY_WAIT=1 one_pass
  assert_grep "$c rolling: starting a live roll" "$dir/home/state/rollover/log" "the oldest warm cache must roll first"
  for i in "$a" "$b" "$d" "$main"; do
    assert_grep "$i waiting: eligible, but another roll in this home is under way" "$dir/home/state/rollover/log" \
      "the session $i must wait for the one roll"
    assert_no_grep "$i rolling: starting a live roll" "$dir/home/state/rollover/log" "the session $i rolled out of turn"
  done
  assert_present "$dir/home/state/rollover/$c.attempts" "the chosen session's roll must have sent its request"
  assert_absent "$dir/home/state/rollover/$a.attempts" "a session that waited must not have been asked"
  # The next pass: the oldest of the warm ones left.
  FM_TEST_BUSY_WAIT=1 one_pass
  assert_grep "$d rolling: starting a live roll" "$dir/home/state/rollover/log" "the next oldest warm cache must roll next"
  # Then the 10m one, and with none warm left the first in the pass's order.
  FM_TEST_BUSY_WAIT=1 one_pass
  assert_grep "$b rolling: starting a live roll" "$dir/home/state/rollover/log" "the last warm cache must roll before a cold one"
  FM_TEST_BUSY_WAIT=1 one_pass
  assert_grep "$a rolling: starting a live roll" "$dir/home/state/rollover/log" "with no warm cache left, the first in the pass's order rolls"
  assert_equals 4 "$(grep -c 'roll ended' "$dir/home/state/rollover/log")" "each pass must have run exactly one roll"
  pass "of several eligible live sessions the roll that runs is the one whose cache is warm but oldest, and ties keep the pass's order"
}


# --- 9. the hand-off note ------------------------------------------------------------

# The newest request the worker was sent (a record of the steering inbox that
# carries the rollover request, not a correction or a call-off).
last_request() {  # <case-dir>
  local dir=$1 id f out=''
  id=$(cat "$dir/id")
  for f in $(find "$dir/home/state/$id.inbox/handled" -maxdepth 1 -name '*.msg' | sort -V); do
    grep -q 'Context rollover: your session has passed' "$f" && out=$f
  done
  [ -n "$out" ] || fail "no rollover request reached $id's inbox"
  cat "$out"
}

# One key of the newest audit record.
audit_field() {  # <case-dir> <key>
  tail -n 1 "$1/home/state/rollover/audit.log" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1
}

# A previous rollover note in the brief, as fm-control.sh relaunch leaves it.
give_brief_a_rollover_note() {  # <case-dir>
  local dir=$1 id
  id=$(cat "$dir/id")
  printf '\n<!-- fm-rollover-note:begin -->\n## Progress note (2026-12-19T00:00:00Z)\n\n# Hand-off: toy task, an earlier roll\n<!-- fm-rollover-note:end -->\n' \
    >> "$dir/home/data/$id/brief.md"
}

# A roll that only sends its request: the worker reads it and never answers.
ask_only() {  # <case-dir>
  local dir=$1 id
  id=$(cat "$dir/id")
  printf 'read-only' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
}

test_the_request_names_the_headings_and_how_the_note_is_asked_for() {
  local dir id req h
  unset FM_ROLLOVER_FRESH_EVERY

  # No previous rollover note in the instructions: a first note.
  dir=$(new_case note-first)
  id=$(cat "$dir/id")
  ask_only "$dir"
  req=$(last_request "$dir")
  for h in "Pending asks" "Done" "In progress" "Next" "Constraints" "Exact ids" "Unverified"; do
    assert_contains "$req" "\"## $h\"" "the request must name the heading $h"
  done
  assert_contains "$req" 'One title line, "# Hand-off: <task id>, <short title>", then exactly these headings in this order' \
    "the request must give the title line and the fixed order"
  assert_contains "$req" "at most 6000 bytes (aim for 4000)" "the request must give the hard limit and the target"
  assert_contains "$req" "done: <what> | evidence: <path or commit>" "a finished item is one line with its evidence"
  assert_contains "$req" "Do not write the branch head, the ahead and behind counts, task status, or steering inbox state" \
    "the request must leave the facts to code"
  assert_contains "$req" "It also lists there the last 30 files this session used, so name a file in your note only to say why it matters." \
    "the request must say that code lists the files used last"
  assert_contains "$req" "This is the first rollover note for this task" "with no previous note the request asks for a first one"
  assert_not_contains "$req" "keep one note current" "a first note is not an update"
  assert_not_contains "$req" "from scratch" "a first note is not the from-scratch variant"
  assert_contains "$req" "A run you started and are waiting on (tests, a build, a validation) is part of the step you are on" \
    "a run the worker waits on must finish before it stops"
  assert_equals first "$(audit_field "$dir" note)" "the audit must say how the note was asked for"
  assert_equals - "$(audit_field "$dir" note_bytes)" "no note was written, so the audit carries no size"

  # The instructions end in a previous rollover note: update it in place.
  dir=$(new_case note-update)
  id=$(cat "$dir/id")
  give_brief_a_rollover_note "$dir"
  ask_only "$dir"
  req=$(last_request "$dir")
  assert_contains "$req" "keep one note current instead of starting over" "the request must ask for an update in place"
  assert_contains "$req" "between the lines <!-- fm-rollover-note:begin --> and <!-- fm-rollover-note:end --> (also the last such block in $dir/home/data/$id/brief.md)" \
    "the request must name the markers and the file that holds the previous note"
  assert_contains "$req" 'move each item that has finished since into "## Done" as one line with its evidence' \
    "finished items move to Done"
  assert_contains "$req" 'Once the note passes 4000 bytes, drop the oldest "## Done" lines first' "the oldest Done lines go first past the target"
  assert_contains "$req" "at most 6000 bytes" "the hard limit still applies to an update"
  assert_not_contains "$req" "This is the first rollover note" "a task with a previous note is not on its first"
  assert_not_contains "$req" "from scratch" "an update is not the from-scratch variant"
  assert_equals update "$(audit_field "$dir" note)" "the audit must say it was an update"

  # fresh-every names this roll: from scratch, with the same headings and limits.
  dir=$(new_case note-fresh)
  id=$(cat "$dir/id")
  give_brief_a_rollover_note "$dir"
  printf 'read-only' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_ROLLOVER_FRESH_EVERY=1 FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
  req=$(last_request "$dir")
  assert_contains "$req" "Write this note from scratch: do not copy or edit the previous rollover note in your instructions" \
    "the from-scratch request must say not to copy the previous note"
  assert_contains "$req" "Write it from what you know and from the files in your local copy, with the same headings and limits" \
    "the from-scratch request must keep the headings and limits"
  assert_contains "$req" "at most 6000 bytes (aim for 4000)" "the limits apply to a from-scratch note"
  assert_not_contains "$req" "keep one note current" "a from-scratch note is not an update"
  assert_equals fresh "$(audit_field "$dir" note)" "the audit must say it was from scratch"
  pass "the request names the fixed headings and asks for a first note, an update in place, or (when fresh-every says so) a note from scratch"
}

test_fresh_every_asks_from_scratch_on_the_nth_roll_only() {
  local dir id n got want
  unset FM_ROLLOVER_FRESH_EVERY
  dir=$(new_case fresh-every)
  id=$(cat "$dir/id")
  printf 'read-only' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  mkdir -p "$dir/home/state/rollover"
  # <n> rolls already finished (one line each in <id>.sizes), then one more roll;
  # prints how that roll asked for its note.
  mode_of_roll_after() {  # <finished-rolls> [<env-value>]
    local i=0
    : > "$dir/home/state/rollover/$id.sizes"
    while [ "$i" -lt "$1" ]; do printf '1 400000 100000\n' >> "$dir/home/state/rollover/$id.sizes"; i=$((i + 1)); done
    if [ -n "${2:-}" ]; then
      FM_ROLLOVER_FRESH_EVERY=$2 FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
    else
      FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
    fi
    audit_field "$dir" note
  }

  # Off by default: no count ever asks from scratch.
  printf 'min-interval 0\n' > "$dir/home/config/rollover"
  for n in 0 4 9 14; do
    got=$(mode_of_roll_after "$n")
    assert_equals first "$got" "with fresh-every unset, the roll after $n finished ones must not ask from scratch"
  done
  printf 'min-interval 0\nfresh-every 0\n' > "$dir/home/config/rollover"
  got=$(mode_of_roll_after 4)
  assert_equals first "$got" "fresh-every 0 must never ask from scratch"

  # 5: the 5th and the 10th roll, and no other.
  printf 'min-interval 0\nfresh-every 5\n' > "$dir/home/config/rollover"
  for n in 0 3 4 5 8 9 10; do
    want=first
    case "$n" in 4|9) want=fresh ;; esac
    got=$(mode_of_roll_after "$n")
    assert_equals "$want" "$got" "with fresh-every 5, the roll after $n finished ones must read $want"
  done

  # The environment overrides the file, in both directions; a non-number falls back to the file.
  got=$(mode_of_roll_after 4 0)
  assert_equals first "$got" "FM_ROLLOVER_FRESH_EVERY=0 must turn the file's setting off"
  got=$(mode_of_roll_after 3 4)
  assert_equals fresh "$got" "FM_ROLLOVER_FRESH_EVERY=4 must win over the file's 5"
  got=$(mode_of_roll_after 4 abc)
  assert_equals fresh "$got" "a non-number in FM_ROLLOVER_FRESH_EVERY must fall back to the file"

  # A line for one session wins over the line for every session.
  printf 'min-interval 0\nfresh-every 5\nfresh-every %s 2\n' "$id" > "$dir/home/config/rollover"
  got=$(mode_of_roll_after 1)
  assert_equals fresh "$got" "fresh-every <id> 2 must make the 2nd roll from scratch"
  got=$(mode_of_roll_after 4)
  assert_equals first "$got" "fresh-every <id> 2 must not make the 5th roll from scratch"
  pass "fresh-every is off by default, asks from scratch on every Nth roll only, and takes an environment and a per-session override"
}

test_the_gate_corrects_a_note_once_and_then_accepts_or_holds() {
  local dir id corr style want
  # An oversized, heading-less, marker-carrying or facts-copying note is corrected once and then read again.
  for style in no-headings oversize no-unverified marker facts-copied; do
    dir=$(new_case "fix-$style")
    id=$(cat "$dir/id")
    printf '%s' "$style" > "$dir/fake/note-style"
    printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
    rollover "$dir" roll "$id" >/dev/null
    assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "a note corrected once must restart the worker ($style)"
    assert_equals 1 "$(grep -c 'Context rollover correction:' "$dir/fake/corrections")" "exactly one correction is sent ($style)"
    corr=$(cat "$dir/fake/corrections")
    case "$style" in
      no-headings) want='has no "## Pending asks" heading' ;;
      oversize) want='bytes, over the 6000-byte limit' ;;
      no-unverified) want='has no "## Unverified" heading' ;;
      marker|facts-copied) want='carries a block only firstmate writes' ;;
    esac
    assert_contains "$corr" "$want" "the correction must name the fault ($style)"
    assert_contains "$corr" "Fix it in place: one title line, then the headings Pending asks, Done, In progress, Next, Constraints, Exact ids, Unverified" \
      "the correction must list the headings ($style)"
    assert_contains "$corr" "in at most 6000 bytes" "the correction must give the limit ($style)"
    assert_contains "$corr" "Then append once more: paused [corr=" "the correction must ask for one more answer ($style)"
    assert_not_contains "$(cat "$dir/home/data/$id/brief.md")" "# Note" "the refused note reached the instructions ($style)"
    assert_contains "$(cat "$dir/home/data/$id/brief.md")" "## Pending asks" "the corrected note must reach the instructions ($style)"
    assert_absent "$dir/fake/called-off" "a corrected worker was sent a call-off ($style)"
  done

  # A second fault is not corrected again: the roll is held, the worker told it is off.
  for style in no-headings oversize marker; do
    dir=$(new_case "hold-$style")
    id=$(cat "$dir/id")
    printf '%s' "$style" > "$dir/fake/note-style"
    printf 'never' > "$dir/fake/fix-mode"
    printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
    rollover "$dir" roll "$id" >/dev/null
    assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "an uncorrected note must hold the roll ($style)"
    assert_equals 1 "$(grep -c 'Context rollover correction:' "$dir/fake/corrections")" "only one correction is ever sent ($style)"
    assert_no_grep '/exit' "$dir/fake/literal" "a worker whose note stayed refused was stopped ($style)"
    assert_grep "Context rollover called off: its note " "$dir/fake/called-off" "a held worker must be told the roll is off ($style)"
    assert_equals 0 "$(find "$dir/home/data/$id/handoffs" -name '*.final.md' | grep -c .)" "no final note is written for a held roll ($style)"
    assert_not_contains "$(cat "$dir/home/data/$id/brief.md")" "## Progress note" "a held roll left a note in the instructions ($style)"
  done
  assert_grep 'its note has no "## Pending asks" heading' "$TMP_ROOT/hold-no-headings/home/state/rollover/audit.log" "the held reason must name the missing heading"
  grep -Eq 'its note is [0-9]+ bytes, over the 6000-byte limit' "$TMP_ROOT/hold-oversize/home/state/rollover/audit.log" \
    || fail "the held reason must name the size"
  assert_grep 'its note carries a block only firstmate writes' "$TMP_ROOT/hold-marker/home/state/rollover/audit.log" "the held reason must name the block"

  # The limit follows FM_ROLLOVER_NOTE_MAX, and the request asks for no more than it.
  dir=$(new_case note-max)
  id=$(cat "$dir/id")
  printf 'never' > "$dir/fake/fix-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_ROLLOVER_NOTE_MAX=300 rollover "$dir" roll "$id" >/dev/null
  assert_contains "$(last_request "$dir")" "at most 300 bytes (aim for 300)" "the target must never exceed the limit"
  grep -Eq 'its note is [0-9]+ bytes, over the 300-byte limit' "$dir/home/state/rollover/audit.log" \
    || fail "FM_ROLLOVER_NOTE_MAX must set the gate's limit"
  pass "the gate refuses an oversized, heading-less, marker-carrying, or facts-copying note once with one correction, then accepts the corrected note or holds the roll"
}

test_the_successor_reads_the_wrapper_the_facts_and_the_note() {
  local dir id wt final note facts want head12 brief first
  dir=$(new_case facts)
  id=$(cat "$dir/id")
  wt="$dir/wt"
  set_gauge "$dir" 40 1000000 400000 2
  jq -c '. + {transcript_path: "/toy/old-w-1.jsonl"}' "$dir/home/state/ctx/old-w-1.json" > "$dir/rec.tmp" && mv "$dir/rec.tmp" "$dir/home/state/ctx/old-w-1.json"
  printf '2' > "$dir/fake/restart-entries"
  printf 'draft\n' > "$wt/notes.txt"
  : > "$dir/fake/name-dirty"
  # One commit ahead of the base, the base one commit ahead of the branch point.
  git -C "$wt" commit --allow-empty -q -m wip
  git -C "$dir/proj" commit --allow-empty -q -m other
  printf 'working [at=%s]: reproduced the crash\n' "$(date +%s)" >> "$dir/home/state/$id.status"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the roll must restart the worker"

  final=$(find "$dir/home/data/$id/handoffs" -maxdepth 1 -name '*.final.md' | head -1)
  [ -n "$final" ] || fail "the roll wrote no final note"
  note="${final%.final.md}.md"
  facts=$(cat "$final")
  head12=$(git -C "$wt" rev-parse --short=12 HEAD)
  first=$(sed -n '/./{p;q;}' "$final")
  assert_contains "$first" "**You are the successor of this task's previous session.**" "the wrapper must come first"
  assert_contains "$facts" 'Do not wait for anyone to say go: begin with item 1 under "Next" now.' "the wrapper must say not to idle"
  assert_contains "$facts" 'Do not redo anything listed under "Done": its evidence is named.' "the wrapper must say not to redo finished work"
  assert_contains "$facts" 'trust it over the prose below it' "the wrapper must say which part to trust"
  assert_contains "$facts" "## Facts at roll time (read by firstmate at 20" "the facts block must be there, dated"
  assert_contains "$facts" "- the session you replace: old-w-1, at 40% of its 1000000-token window (400000 tokens); its log is /toy/old-w-1.jsonl." \
    "the facts must name the replaced session, its size, and its log"
  assert_contains "$facts" "- local copy $wt: branch task-$id at $head12, 1 ahead of and 1 behind main." \
    "the facts must give the branch, the head, and ahead and behind the base"
  assert_contains "$facts" "- uncommitted paths (1, git status --porcelain read now; the note says why they are uncommitted):" \
    "the facts must say how the uncommitted paths were read"
  assert_contains "$facts" "    ?? notes.txt" "the facts must list the uncommitted paths with their git status"
  assert_contains "$facts" "- task state: state: " "the facts must carry the task state"
  assert_contains "$facts" "- last status lines" "the facts must carry the last status lines"
  assert_contains "$facts" "    working [at=" "the status lines must be indented under their label"
  assert_contains "$facts" "reproduced the crash" "the facts must carry the worker's own earlier status line"
  assert_contains "$facts" "    paused [corr=" "the facts must carry the roll's own answer as the newest line"
  assert_contains "$facts" "- steering messages not yet handled: 0. Background tasks: 2 when asked, 0 still running when it answered (they ended with the restart" \
    "the facts must carry the inbox count and the background tasks"
  assert_contains "$facts" "- files the replaced session used last: not known (its log could not be read)." \
    "a log path that does not exist must say the files are not known"
  # Wrapper, then facts, then the writer's note, which is carried unchanged to the end.
  want=$(cat "$note")
  [ "${facts%"$want"}" != "$facts" ] || fail "the final note does not end with the writer's note"$'\n'"$facts"
  [ "$(grep -n '^\*\*You are the successor' "$final" | cut -d: -f1)" -lt "$(grep -n '^## Facts at roll time' "$final" | cut -d: -f1)" ] \
    || fail "the wrapper must precede the facts"
  [ "$(grep -n '^## Facts at roll time' "$final" | cut -d: -f1)" -lt "$(grep -n '^# Hand-off: toy task' "$final" | cut -d: -f1)" ] \
    || fail "the facts must precede the writer's note"
  assert_not_contains "$(cat "$note")" "Facts at roll time" "the writer's own file must stay as written"

  brief=$(cat "$dir/home/data/$id/brief.md")
  assert_equals 1 "$(grep -c '^<!-- fm-rollover-note:begin -->$' "$dir/home/data/$id/brief.md")" "the brief must hold one begin marker"
  assert_equals 1 "$(grep -c '^<!-- fm-rollover-note:end -->$' "$dir/home/data/$id/brief.md")" "the brief must hold one end marker"
  assert_contains "$brief" "**You are the successor of this task's previous session.**" "the wrapper must reach the instructions"
  assert_contains "$brief" "    ?? notes.txt" "the facts must reach the instructions"
  assert_contains "$brief" "## Constraints" "the writer's note must reach the instructions"
  assert_equals "$(wc -c < "$note" | tr -d ' ')" "$(audit_field "$dir" note_bytes)" "the audit must carry the writer's note size, not the final file's"
  assert_equals first "$(audit_field "$dir" note)" "the audit must say how the note was asked for"
  assert_equals - "$(audit_field "$dir" score)" "a successor with no named log has no score"
  pass "the successor's instructions get the wrapper line, the facts read at restart time, and the writer's note unchanged"
}

# A made-up Claude log, written record by record: one tool call of <tool> with
# <input> by a session working in <cwd>.
log_call() {  # <cwd> <tool> <input-json>
  jq -nc --arg cwd "$1" --arg tool "$2" --argjson input "$3" \
    '{type: "assistant", cwd: $cwd, message: {role: "assistant", content: [{type: "tool_use", id: "t", name: $tool, input: $input}]}}'
}
log_file() { log_call "$1" "$2" "$(jq -nc --arg p "$3" '{file_path: $p}')"; }  # <cwd> <tool> <path>
log_bash() { log_call "$1" Bash "$(jq -nc --arg c "$2" '{command: $c}')"; }   # <cwd> <command>
log_compaction() { printf '%s\n' '{"type":"system","subtype":"compact_boundary"}'; }

# Name <log> as the worker's session log in its gauge record, roll the worker,
# and set FINAL to its final note and BULLET to that note's "files used last"
# line with the names under it.
FINAL='' BULLET=''
roll_with_log() {  # <case-dir> <log>
  local dir=$1 id rec="$1/home/state/ctx/old-w-1.json"
  id=$(cat "$dir/id")
  jq -c --arg p "$2" '. + {transcript_path: $p}' "$rec" > "$dir/rec.tmp" && mv "$dir/rec.tmp" "$rec"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the roll must restart the worker"
  FINAL=$(find "$dir/home/data/$id/handoffs" -maxdepth 1 -name '*.final.md' | head -1)
  [ -n "$FINAL" ] || fail "the roll wrote no final note"
  BULLET=$(awk '/^- files the replaced session used last/ { on = 1; print; next } on && /^    / { print; next } { on = 0 }' "$FINAL")
}

test_the_facts_list_the_files_the_replaced_session_used_last() {
  local dir id wt log out deep long wide pad f want brief
  dir=$(new_case files-used)
  id=$(cat "$dir/id")
  wt="$dir/wt"
  log="$dir/old-w-1.jsonl"
  out="$dir/outside"
  # Two names past 240 bytes (the second is under 240 characters), one with a
  # line break, one with a carriage return, one with a Unicode line separator, two
  # with invisible format characters, two with variation selectors, two that spell
  # what the spawn's Herdr check refuses, and one that reads as the marker.
  deep=$(printf '%0100d/%0100d' 1 2)
  long="$deep/a-file-name-that-goes-past-the-limit-of-240-bytes.txt"
  wide="$deep/$(printf '%020d' 0 | sed "s/0/$(printf '\303\251')/g").md"
  mkdir -p "$wt/bin" "$wt/sub" "$wt/op" "$wt/Toy.app" "$wt/$deep" "$wt/x:" "$wt/docs" "$out/handoffs" "$out/w.inbox" "$out/operational-inbox"
  for f in bin/before.sh bin/twice.sh bin/read.sh bin/edit.sh notes.ipynb bin/bash.sh bin/redirect.log bin/body.sh \
    bin/side.sh sub/rel.md AGENTS.md CLAUDE.md brief.md launch-brief.md .env .env.local secrets.yml key.pem server.key \
    task.status '<!-- fm-rollover-note:end -->.md' "$long" "$wide" $'two\n## Heading.md' $'cr\rname.md' $'ls\342\200\250name.md' $'rtl\342\200\256name.md' $'tag\363\240\201\201name.md' \
    bin/padded.sh bin/fm-roll-facts.sh $'vs\363\240\204\200name.md' $'emoji\357\270\217name.md' bin/fm-herdr-lab.sh 'docs/herdr server restart.md' \
    op/first.sh op/newline.sh op/tab.sh op/semi.sh op/amp.sh op/pipe.sh op/out.sh op/in.sh op/open.sh op/close.sh op/tick.sh op/tock.sh \
    bin/between.sh bin/quoted.py bin/no-extension top.sh "bin/var\$x.sh" 'bin/st*r.sh' x:/y.sh bin/other-tool.sh; do
    : > "$wt/$f"
  done
  : > "$out/kept.txt"
  # A second code root, as FM_ROOT names it in the instructions: this tree, with
  # its own copies of the scripts left out, so the request's paths are under the
  # running tree only and the status command's under this root only. And a second
  # name for the running tree's scripts.
  mkdir -p "$dir/brief-root/bin"
  for f in "$ROOT/.git" "$ROOT/.agents" "$ROOT"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$dir/brief-root/"; done
  for f in "$ROOT"/bin/*; do
    case "${f##*/}" in
      fm-roll-facts.sh|fm-roll-finish.sh|fm-fleet-ledger.sh|fm-watch-doorbell.sh|fm-task-inbox-ack.sh) cp "$f" "$dir/brief-root/bin/" ;;
      *) ln -s "$f" "$dir/brief-root/bin/" ;;
    esac
  done
  ln -s "$ROOT/bin" "$dir/code-link"
  # A word past 4096 characters that would name a real file.
  pad=$(printf '%04100d' 0 | tr 0 /)
  # What is left of a word cut after a variable or a substitution names this.
  : > "$out/suffix.sh"
  : > "$out/handoffs/earlier.md"
  : > "$out/w.inbox/001.md"
  : > "$out/operational-inbox/1.md"
  {
    log_file "$wt" Read "$wt/bin/before.sh"
    log_compaction
    log_file "$wt" Read "$wt/bin/between.sh"
    log_compaction
    # One separator alone stands between each pair of names.
    log_bash "$wt" $'cat op/first.sh\nop/newline.sh\top/tab.sh;op/semi.sh&op/amp.sh|op/pipe.sh>op/out.sh<op/in.sh; (op/open.sh op/close.sh) `op/tick.sh op/tock.sh`'
    # The worker's own copy of such a script counts. The request's two commands,
    # the status command of the instructions, the inbox reader and
    # acknowledgement, and a scout's closing command do not.
    log_file "$wt" Read "$wt/bin/fm-roll-facts.sh"
    log_bash "$wt" "FM_TASK_INBOX='$dir/home/state/$id.inbox' '$ROOT/bin/fm-roll-facts.sh' '$dir/note.md'"
    log_bash "$wt" "echo working >> $dir/status && { '$dir/brief-root/bin/fm-fleet-ledger.sh' appended; '$dir/brief-root/bin/fm-watch-doorbell.sh' state; }"
    log_bash "$wt" "$dir/code-link/fm-task-inbox-ack.sh 001"
    log_bash "$wt" ". '$ROOT/bin/fm-task-inbox-lib.sh' && fm_task_inbox_body 001"
    log_bash "$wt" "bash '$ROOT/bin/fm-captain-hold.sh' complete $id --none"
    log_bash "$wt" "'$ROOT/bin/fm-roll-finish.sh' '$dir/note.md'"
    log_bash "$wt" "cat ./${pad}bin/padded.sh"
    log_file "$wt" Read "$wt/bin/twice.sh"
    log_file "$wt" Read "$wt/bin/read.sh"
    log_file "$wt" Edit "$wt/bin/edit.sh"
    log_call "$wt" NotebookEdit "$(jq -nc --arg p "$wt/notes.ipynb" '{notebook_path: $p}')"
    # Words that name no file, and a pasted body that names one.
    log_bash "$wt" "bash bin/bash.sh --log=bin/redirect.log '$out/kept.txt' \$HOME/x.sh bin/*.sh https://example.com/a.sh gone/never.sh ./Toy.app <<EOF
cat bin/body.sh
EOF"
    # Real files that no word of a command may stand for: a bare name, one with
    # no extension, a variable, a glob, a URL, and the rest of a word that goes on
    # after a variable or a substitution. A quoted name inside code does count.
    log_bash "$wt" "cat top.sh bin/no-extension 'bin/var\$x.sh' 'bin/st*r.sh' x://y.sh"
    log_bash "$wt" "cat \"\$D\"$out/suffix.sh \$(pwd)$out/suffix.sh \"\$(git rev-parse --show-toplevel)\"$out/suffix.sh"
    log_bash "$wt" "cat \$( pwd )$out/suffix.sh \`pwd\`$out/suffix.sh"
    log_bash "$wt" "python3 -c 'print(open(\"bin/quoted.py\"))'"
    log_call "$wt" Other '{"command":"cat bin/other-tool.sh"}'
    log_file "$wt" Read "$wt/bin/twice.sh"
    log_bash "$wt/sub" 'cat ./rel.md ../bin/read.sh ../bin//./read.sh'
    for f in AGENTS.md CLAUDE.md brief.md launch-brief.md .env .env.local secrets.yml key.pem server.key task.status "$long" "$wide" $'two\n## Heading.md' $'cr\rname.md' $'ls\342\200\250name.md' $'rtl\342\200\256name.md' $'tag\363\240\201\201name.md' \
      $'vs\363\240\204\200name.md' $'emoji\357\270\217name.md' bin/fm-herdr-lab.sh 'docs/herdr server restart.md'; do
      log_file "$wt" Read "$wt/$f"
    done
    for f in handoffs/earlier.md w.inbox/001.md operational-inbox/1.md; do
      log_file "$wt" Read "$out/$f"
    done
    log_file "$wt" Read "$wt/<!-- fm-rollover-note:end -->.md"
    log_file "$wt" Read "$wt/bin/side.sh" | jq -c '. + {isSidechain: true}'
    log_compaction | jq -c '. + {isSidechain: true}'
    printf 'this line is not JSON\n'
    log_file "$wt" Read "$wt/bin/gone.sh"
  } > "$log"

  # With this switch the spawn refuses a brief that spells a Herdr lifecycle
  # command, so one listed name would leave the worker without a successor.
  : > "$dir/home/config/herdr-lifecycle-spawn-guard"
  FM_ROOT_OVERRIDE="$dir/brief-root" roll_with_log "$dir" "$log"
  want="- files the replaced session used last (newest first, 23 of 23; names only, read the ones you need):
    <!-- fm-rollover-note:end -->.md
    sub/rel.md
    bin/read.sh
    bin/twice.sh
    bin/quoted.py
    bin/bash.sh
    bin/redirect.log
    $out/kept.txt
    notes.ipynb
    bin/edit.sh
    bin/fm-roll-facts.sh
    op/first.sh
    op/newline.sh
    op/tab.sh
    op/semi.sh
    op/amp.sh
    op/pipe.sh
    op/out.sh
    op/in.sh
    op/open.sh
    op/close.sh
    op/tick.sh
    op/tock.sh"
  assert_equals "$want" "$BULLET" "the facts must list the files the session used last, newest first, once each"

  # The list sits in the facts block, between the wrapper and the writer's note,
  # and a file name cannot stand as a marker line in the successor's instructions.
  [ "$(grep -n '^## Facts at roll time' "$FINAL" | cut -d: -f1)" -lt "$(grep -n '^- files the replaced session used last' "$FINAL" | cut -d: -f1)" ] \
    || fail "the list must be inside the facts block"
  [ "$(grep -n '^- files the replaced session used last' "$FINAL" | cut -d: -f1)" -lt "$(grep -n '^# Hand-off: toy task' "$FINAL" | cut -d: -f1)" ] \
    || fail "the list must precede the writer's note"
  brief="$dir/home/data/$id/brief.md"
  assert_contains "$(cat "$brief")" "$want" "the list must reach the instructions"
  assert_equals 1 "$(grep -c '^<!-- fm-rollover-note:end -->$' "$brief")" "a file name must not add a marker line to the instructions"
  pass "the facts list the files the replaced session used last, and leave out what it must not carry"
}

test_the_file_list_stops_at_thirty_and_says_when_there_is_none() {
  local dir wt log i want style
  dir=$(new_case files-many)
  wt="$dir/wt"
  log="$dir/old-w-1.jsonl"
  mkdir -p "$wt/many"
  i=1
  while [ "$i" -le 41 ]; do : > "$wt/many/f$i.sh"; i=$((i + 1)); done
  seq 1 41 | jq -R -c --arg wt "$wt" \
    '{type: "assistant", cwd: $wt, message: {content: [{type: "tool_use", name: "Read", input: {file_path: ($wt + "/many/f" + . + ".sh")}}]}}' > "$log"
  roll_with_log "$dir" "$log"
  want="- files the replaced session used last (newest first, 30 of 41; names only, read the ones you need):"
  i=41
  while [ "$i" -gt 11 ]; do want="$want
    many/f$i.sh"; i=$((i - 1)); done
  assert_equals "$want" "$BULLET" "41 files must give the newest 30 and the total"

  # An empty log and a log with no tool call have no files; a log that holds no
  # record at all could not be read.
  for style in empty no-call broken; do
    dir=$(new_case "files-$style")
    log="$dir/old-w-1.jsonl"
    want='- files the replaced session used last: none.'
    case "$style" in
      empty) : > "$log" ;;
      no-call) printf '%s\n' '{"type":"user","message":{"role":"user","content":"start"}}' > "$log" ;;
      broken)
        printf 'not a record\n{"type":\n' > "$log"
        want='- files the replaced session used last: not known (its log could not be read).'
        ;;
    esac
    roll_with_log "$dir" "$log"
    assert_equals "$want" "$BULLET" "wrong line for a log of style $style"
  done
  pass "the file list stops at 30 with the total, and says none or not known when the log gives nothing"
}

# <n> lines of 1 KiB that are no record.
log_filler() {  # <n>
  awk -v n="$1" 'BEGIN { line = "x"; while (length(line) < 1023) line = line line; line = substr(line, 1, 1023); for (i = 0; i < n; i++) print line }'
}

test_the_file_list_reads_the_last_32_mib_and_never_shows_a_part_read() {
  local dir wt log want style mark bound
  # A call 31 MiB from the end of the log counts and one 33 MiB from it does not.
  dir=$(new_case files-long)
  wt="$dir/wt"
  log="$dir/old-w-1.jsonl"
  : > "$wt/beyond.sh"
  : > "$wt/within.sh"
  : > "$wt/last.sh"
  {
    log_file "$wt" Read "$wt/beyond.sh"
    log_filler 2048
    log_file "$wt" Read "$wt/within.sh"
    log_filler 31744
    log_file "$wt" Read "$wt/last.sh"
  } > "$log"
  roll_with_log "$dir" "$log"
  want="- files the replaced session used last (newest first, 2 of 2; names only, read the ones you need):
    last.sh
    within.sh"
  assert_equals "$want" "$BULLET" "only the last 32 MiB of the log must be read"

  # A reader that fails part way, a log that may not be opened, and either read of
  # it running past its bound give no list rather than a short one.
  for style in cut-short unreadable slow-calls slow-names; do
    bound=60
    dir=$(new_case "files-$style")
    wt="$dir/wt"
    log="$dir/old-w-1.jsonl"
    : > "$wt/a.sh"
    : > "$wt/b.sh"
    case "$style" in
      cut-short)
        { log_file "$wt" Read "$wt/a.sh"; log_file "$wt" Read "$wt/b.sh"; } > "$log"
        cat > "$dir/fakebin/tail" <<SH
#!/usr/bin/env bash
# The file list's reader stops after one record; every other tail runs.
if [ "\${1:-} \${2:-}" = '-c 33554432' ]; then head -n 1 "\$3"; exit 1; fi
exec $(command -v tail) "\$@"
SH
        chmod +x "$dir/fakebin/tail"
        ;;
      unreadable)
        : > "$log"
        chmod 000 "$log"
        # Root opens it all the same, which leaves nothing to show.
        [ ! -r "$log" ] || continue
        ;;
      slow-calls|slow-names)
        { log_file "$wt" Read "$wt/a.sh"; log_file "$wt" Read "$wt/b.sh"; } > "$log"
        bound=2
        mark='def words:'
        [ "$style" = slow-calls ] || mark='def norm:'
        cat > "$dir/fakebin/jq" <<SH
#!/usr/bin/env bash
# One of the file list's two reads hangs; every other jq runs. The marker says
# the hung read was left running.
case "\$*" in *'$mark'*) /bin/sleep 30 && : > '$dir/outlived' ;; esac
exec $(command -v jq) "\$@"
SH
        chmod +x "$dir/fakebin/jq"
        ;;
    esac
    FM_ROLLOVER_FILES_USED_WAIT=$bound roll_with_log "$dir" "$log"
    assert_equals '- files the replaced session used last: not known (its log could not be read).' "$BULLET" \
      "a log of style $style must give no list"
    # The other read's bound ends in that same line, so the hung one is checked
    # by itself.
    [ ! -e "$dir/outlived" ] || fail "a log of style $style left the hung read running past its bound"
  done
  pass "the file list reads the last 32 MiB of the log, and a part read or a slow one gives no list"
}

test_a_second_roll_replaces_the_first_rollover_note_in_the_brief() {
  local dir id brief
  dir=$(new_case two-rolls)
  id=$(cat "$dir/id")
  brief="$dir/home/data/$id/brief.md"
  printf 'min-interval 0\n' > "$dir/home/config/rollover"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  printf 'first-roll' > "$dir/fake/note-tag"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the first roll must restart the worker"
  assert_equals first "$(audit_field "$dir" note)" "the first roll asks for a first note"
  assert_contains "$(cat "$brief")" "tag: first-roll" "the first note must reach the instructions"
  printf '\nA later manual note must survive the next roll.\n' >> "$brief"

  # The successor grew fat again and rolls; its brief ends in the first rollover note.
  # A second apart, so the two notes' UTC names differ.
  /bin/sleep 1
  printf 'second-roll' > "$dir/fake/note-tag"
  set_gauge "$dir" 40 1000000 400000 0 successor-1 0
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  rollover "$dir" roll "$id" >/dev/null
  assert_equals 2 "$(grep -c "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log")" "the second roll must restart the worker"
  assert_equals update "$(audit_field "$dir" note)" "the second roll must ask for an update of the first note"
  assert_contains "$(last_request "$dir")" "keep one note current instead of starting over" "the second request must ask for an update in place"
  assert_contains "$(cat "$brief")" "tag: second-roll" "the second note must reach the instructions"
  assert_not_contains "$(cat "$brief")" "tag: first-roll" "the first rollover note must be replaced, not kept behind the second"
  assert_equals 1 "$(grep -c '^<!-- fm-rollover-note:begin -->$' "$brief")" "the brief must hold exactly one rollover note after two rolls"
  assert_equals 1 "$(grep -c '^<!-- fm-rollover-note:end -->$' "$brief")" "the brief must hold exactly one end marker after two rolls"
  assert_equals 1 "$(grep -c '^\*\*You are the successor' "$brief")" "the brief must hold one wrapper after two rolls"
  assert_contains "$(cat "$brief")" "A later manual note must survive the next roll." "text outside the rollover block must survive a roll"
  assert_equals 2 "$(find "$dir/home/data/$id/handoffs" -name '*.final.md' | grep -c .)" "both rolls' final notes stay in handoffs/"
  pass "a second roll leaves one rollover note in the brief, asks for an update of the first, and keeps text outside the block"
}

test_a_final_note_is_never_written_through_a_name_the_worker_left() {
  local dir id
  dir=$(new_case final-symlink)
  id=$(cat "$dir/id")
  printf 'final-symlink' > "$dir/fake/note-style"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a symlink left at the final note's name must hold the roll"
  assert_grep "or it or the note is a symlink" "$dir/home/state/rollover/audit.log" "the held reason must say what was refused"
  assert_equals keep "$(cat "$dir/fake/decoy")" "the symlink's target was written through"
  assert_equals 0 "$(find "$dir/home/data/$id/handoffs" -name '*.final.??????' | grep -c .)" "a temporary final note was left behind"
  assert_not_contains "$(cat "$dir/home/data/$id/brief.md")" "## Progress note" "a held roll left a note in the instructions"
  assert_grep "Context rollover called off" "$dir/fake/called-off" "a held worker must be told the roll is off"
  pass "a final note is never written through a name or a symlink the worker left in handoffs/, and a held roll leaves no temporary file"
}

test_the_audit_carries_a_score_from_the_successors_first_ten_turns() {
  local dir id log
  # A successor whose log shows one failed call, two state commands the facts
  # already held, one older note read, and a read of this roll's own note.
  log=$(cat <<'LOG'
{"type":"user","message":{"role":"user","content":"start"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"git -C /x status --short"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"timeout 5 true"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","is_error":true,"content":"zsh: command not found: timeout"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t3","name":"Read","input":{"file_path":"/h/data/w/handoffs/20250101T000000Z.md"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t3","content":"older note"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t4","name":"Read","input":{"file_path":"/h/data/w/handoffs/@OWN@.final.md"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t4","content":"own note"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t5","name":"Bash","input":{"command":"bin/fm-crew-state.sh w"}}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t5","content":"state: working"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"turn 6"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"turn 7"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"turn 8"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"turn 9"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"turn 10"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t11","name":"Bash","input":{"command":"git status"}}]}}
LOG
)
  dir=$(new_case score)
  id=$(cat "$dir/id")
  printf '%s\n' "$log" > "$dir/fake/successor-log-template"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the roll must restart the worker"
  assert_equals "errs=1,rederive=2,chain_reads=1" "$(audit_field "$dir" score)" \
    "the audit must carry the counts from the first ten turns only (the 11th turn and this roll's own note do not count)"
  assert_not_contains "$(cat "$dir/home/state/rollover/audit.log")" "timeout" "the score must hold counts, never text the successor wrote"

  # A successor whose log has not reached ten turns within the wait is not scored.
  dir=$(new_case score-short)
  id=$(cat "$dir/id")
  printf '%s\n' "$log" | head -n 5 > "$dir/fake/successor-log-template"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "a successor that is slow to ten turns still passes the check"
  assert_equals - "$(audit_field "$dir" score)" "a log under ten turns must read as not scored"
  pass "the audit record carries errs, rederive and chain_reads from the successor's first ten turns, and a dash when they cannot be read"
}

# --- 10. the retry clock, the urgent load bound, the stale gauge, the report ---------

# An attempt that ended held or unanswered has its own, shorter retry clock with
# a back-off and a cap, measured from the end of that attempt; the long minimum
# interval is kept for a roll that restarted.
test_a_held_attempt_has_its_own_retry_clock_with_a_back_off() {
  local dir id att cnt out
  ago() { printf '%s' "$(( $(date +%s) - $1 ))"; }
  dir=$(new_case retry)
  id=$(cat "$dir/id")
  printf 'decline' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a decline must hold the roll"
  read -r _ att cnt < "$dir/home/state/rollover/$id.retry"
  assert_equals 1 "$cnt" "the first held attempt in a row must record a count of 1"
  assert_equals "$att" "$(tail -n 1 "$dir/home/state/rollover/$id.attempts")" "the retry record must name the attempt it describes"
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "its last attempt ended without a restart" "a held attempt must read as the retry clock"
  assert_contains "$out" "(1 in a row)" "the verdict must count the attempts in a row"
  assert_contains "$out" "retry clock holds it 600s from the end of that attempt (back-off 600s, doubled per repeat, capped at 3600s)" \
    "the verdict must say what each number is"
  assert_not_contains "$out" "minimum interval" "a held attempt must not wait out the long interval"

  # 601 s after the attempt ended it is due again, though the 7200 s interval is not.
  printf '%s %s 1\n' "$(ago 601)" "$att" > "$dir/home/state/rollover/$id.retry"
  rollover "$dir" check "$id" >/dev/null || fail "a held attempt must be tried again 600 s after it ended"
  # The second failure in a row waits twice as long, the next four times.
  printf '%s %s 2\n' "$(ago 601)" "$att" > "$dir/home/state/rollover/$id.retry"
  expect_refusal "$dir" "holds it 1200s from the end of that attempt" "the second failure in a row must wait 1200 s"
  printf '%s %s 2\n' "$(ago 1201)" "$att" > "$dir/home/state/rollover/$id.retry"
  rollover "$dir" check "$id" >/dev/null || fail "the second failure must be due after 1200 s"
  # The back-off is capped.
  printf '%s %s 9\n' "$(ago 3500)" "$att" > "$dir/home/state/rollover/$id.retry"
  expect_refusal "$dir" "holds it 3600s from the end of that attempt" "the back-off must stop at the cap"
  printf '%s %s 9\n' "$(ago 3601)" "$att" > "$dir/home/state/rollover/$id.retry"
  rollover "$dir" check "$id" >/dev/null || fail "a capped back-off must be due after the cap"
  # The retry clock never outlasts the minimum interval.
  printf 'min-interval 300\n' > "$dir/home/config/rollover"
  printf '%s %s 9\n' "$(ago 400)" "$att" > "$dir/home/state/rollover/$id.retry"
  rollover "$dir" check "$id" >/dev/null || fail "a retry clock longer than the minimum interval must not outlast it"
  # The two tunables, per session or for every session.
  printf 'retry-base 60\nretry-cap 120\n' > "$dir/home/config/rollover"
  printf '%s %s 1\n' "$(ago 61)" "$att" > "$dir/home/state/rollover/$id.retry"
  rollover "$dir" check "$id" >/dev/null || fail "retry-base must set the first back-off"
  printf '%s %s 5\n' "$(ago 60)" "$att" > "$dir/home/state/rollover/$id.retry"
  expect_refusal "$dir" "holds it 120s from the end of that attempt" "retry-cap must cap the back-off"
  printf 'retry-base 60\nretry-cap 120\nretry-cap %s 30\n' "$id" > "$dir/home/config/rollover"
  rollover "$dir" check "$id" >/dev/null || fail "a per-session retry-cap must win over the line for every session"
  rm -f "$dir/home/config/rollover"

  # A newer attempt under way is judged by the minimum interval from its start.
  printf '%s %s 1\n' "$(ago 5000)" "$att" > "$dir/home/state/rollover/$id.retry"
  printf '%s\n' "$(( $(tail -n 1 "$dir/home/state/rollover/$id.attempts") + 5 ))" >> "$dir/home/state/rollover/$id.attempts"
  expect_refusal "$dir" "under the 7200s minimum interval" "an attempt the retry record does not describe keeps the long interval"

  # reset clears the retry clock too.
  printf '%s %s 1\n' "$(ago 0)" "$(tail -n 1 "$dir/home/state/rollover/$id.attempts")" > "$dir/home/state/rollover/$id.retry"
  expect_refusal "$dir" "its last attempt ended without a restart" "the fixture must hold it"
  out=$(rollover "$dir" reset "$id")
  assert_contains "$out" "cleared the retry clock for $id" "reset must clear the retry clock"
  assert_absent "$dir/home/state/rollover/$id.retry" "reset must remove the retry record"
  out=$(rollover "$dir" reset "$id")
  assert_contains "$out" "no breaker or retry clock is set for $id" "a second reset must say there is nothing to clear"
  pass "a held attempt waits a back-off that doubles to a cap from its own end, a newer attempt keeps the long interval, and reset clears it"
}

test_a_restart_ends_the_retry_clock_and_keeps_the_long_interval() {
  local dir id
  dir=$(new_case retry-restart)
  id=$(cat "$dir/id")
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  # A held attempt, then a successful one once the retry clock has run out.
  printf 'decline' > "$dir/fake/answer-mode"
  rollover "$dir" roll "$id" >/dev/null
  assert_present "$dir/home/state/rollover/$id.retry" "a held attempt must start the retry clock"
  printf '%s %s 1\n' "$(( $(date +%s) - 700 ))" "$(tail -n 1 "$dir/home/state/rollover/$id.attempts")" > "$dir/home/state/rollover/$id.retry"
  printf 'ready' > "$dir/fake/answer-mode"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the second attempt must restart"
  assert_absent "$dir/home/state/rollover/$id.retry" "a restart must end the retry clock"
  set_gauge "$dir" 45 1000000 450000 0 successor-9 0
  rm -f "$dir/home/state/ctx/old-w-1.json" "$dir/home/state/ctx/old-w-1.stop.json" "$dir/home/state/ctx/successor-1.json"
  expect_refusal "$dir" "under the 7200s minimum interval" "after a restart the long interval applies"
  pass "a restart ends the retry clock, and the long minimum interval then applies"
}

test_an_unanswered_attempt_also_starts_the_retry_clock() {
  local dir id
  dir=$(new_case retry-unanswered)
  id=$(cat "$dir/id")
  printf 'read-only' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  FM_TEST_ANSWER_WAIT=1 rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=unanswered" "$dir/home/state/rollover/audit.log" "a request read but not answered must be unanswered"
  assert_present "$dir/home/state/rollover/$id.retry" "an unanswered attempt must start the retry clock"
  pass "an unanswered attempt starts the retry clock like a held one"
}

# A session at or above the high-water mark (60% by default) rolls at the urgent
# load bound, three times the normal one by default and never below it.
test_a_session_above_the_high_water_mark_rolls_at_the_urgent_load_bound() {
  local dir id out
  dir=$(new_case urgent)
  id=$(cat "$dir/id")
  printf 'max-load 10\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=25 expect_refusal "$dir" "host 1-minute load 25 is above the 10 load bound" "a session under the high-water mark keeps the normal bound"
  set_gauge "$dir" 70 1000000 700000 0
  out=$(FM_ROLLOVER_TEST_LOAD=25 rollover "$dir" check "$id") || fail "a session at 70% must roll at the urgent bound, which is three times 10"$'\n'"$out"
  out=$(FM_ROLLOVER_TEST_LOAD=31 rollover "$dir" check "$id")
  assert_contains "$out" "host 1-minute load 31 is above the 30 urgent load bound (it is at 70%, past the high-water mark)" \
    "the urgent bound must be named, with why it applies"
  printf 'max-load 10\nmax-load-urgent 50\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=31 rollover "$dir" check "$id" >/dev/null || fail "max-load-urgent must set the urgent bound"
  printf 'max-load 10\nhigh-water 80\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=25 expect_refusal "$dir" "above the 10 load bound" "high-water must move the mark"
  printf 'max-load 10\nmax-load-urgent 5\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=11 expect_refusal "$dir" "above the 10 urgent load bound" "an urgent bound below the normal one must never be stricter"
  set_gauge "$dir" 60 1000000 600000 0
  rm -f "$dir/home/config/rollover"
  printf 'max-load 10\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=25 rollover "$dir" check "$id" >/dev/null || fail "a session exactly at the high-water mark must roll at the urgent bound"
  # Malformed values stop every roll until fixed, like the other keys.
  printf 'high-water 0\n' > "$dir/home/config/rollover"
  out=$(rollover "$dir" check "$id")
  assert_contains "$out" "config-error: config/rollover line 1: high-water must be 1 to 100" "a zero high-water mark must be a config error"
  printf 'high-water %s 50\n' "$id" > "$dir/home/config/rollover"
  assert_contains "$(rollover "$dir" check "$id")" "high-water applies to every session" "high-water is not per session"
  printf 'max-load-urgent 0\n' > "$dir/home/config/rollover"
  assert_contains "$(rollover "$dir" check "$id")" "max-load-urgent must be at least 1" "a zero urgent bound must be a config error"
  printf 'retry-base 0\n' > "$dir/home/config/rollover"
  assert_contains "$(rollover "$dir" check "$id")" "retry-base must be at least 1 second" "a zero back-off must be a config error"
  pass "a session at or above the high-water mark rolls at the urgent load bound, which is never below the normal one"
}

# A gauge that stopped being written while the session went on working does not
# describe it: its percent and counts are the last ones written.
test_a_gauge_that_stopped_while_the_session_went_on_is_not_trusted() {
  local dir id
  dir=$(new_case stale-gauge)
  id=$(cat "$dir/id")
  # The task spawned a day ago, so a gauge record two hours old still belongs to it.
  sed -i.bak "s/^spawn_gen=.*/spawn_gen=s$(( $(date +%s) - 90000 )).1.1/" "$dir/home/state/$id.meta"
  set_gauge "$dir" 40 1000000 400000 0 old-w-1 8000
  printf 'paused [at=%s]: waiting for the captain in this window\n' "$(date +%s)" > "$dir/home/state/$id.status"
  expect_refusal "$dir" "its newest gauge record is 2h old, yet its status log was written" "a gauge older than the status log by over an hour is not trusted"
  expect_refusal "$dir" "so the gauge does not describe the session running now" "the verdict must say why"
  set_gauge "$dir" 40 1000000 400000 0 old-w-1 300
  rollover "$dir" check "$id" >/dev/null || fail "a gauge written within an hour of the status log must be trusted"
  # The session's own log shows it went on working, so its size is known, but
  # with its records stopped no Stop record could pass the gate.
  set_gauge "$dir" 40 1000000 400000 0 old-w-1 8000
  mkdir -p "$dir/user-home/.claude/projects/-w"
  printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":499990}}}\n' \
    "$(iso_ago 5)" > "$dir/user-home/.claude/projects/-w/old-w-1.jsonl"
  expect_refusal "$dir" "its gauge records stopped, so no Stop record would follow its answer; its size is read from its transcript" \
    "a worker sized from its transcript must not be asked"
  # A task that is over is reported as over, not as a stale gauge.
  set_gauge "$dir" 40 1000000 400000 0 old-w-1 8000
  printf 'done [at=%s]: ready in branch x\n' "$(date +%s)" >> "$dir/home/state/$id.status"
  expect_refusal "$dir" "its latest status is done" "a finished task must read as over"
  pass "a gauge much older than the session's status log is refused, with the reason, and a finished task reads as over"
}

# --- 11. the report and the stuck notice ------------------------------------------------

test_the_report_names_the_blocker_since_when_and_the_next_try() {
  local dir id out line now
  dir=$(new_case report-second)
  id=$(cat "$dir/id")
  now=$(date +%s)
  out=$(rollover "$dir" report)
  assert_not_contains "$out" "No such file" "a session with no retry record must not leak a shell error into the report"
  assert_contains "$out" "rollover report, 20" "the report must open with a header line"
  assert_contains "$out" "1 over their threshold, 0 rolled in the last day" "the header must count both groups"
  assert_contains "$out" "$id | ship | 400000 of 250000 tokens | blocker: it is eligible, but dry-run (config/rollover-crew-live does not cover it), so nothing is sent | held - | next try: never while it is dry-run | last attempt: no attempt yet" \
    "an eligible dry-run session must say so, with no blocker held"

  # A held attempt: the blocker is the retry clock, held since the pass that logged it, next try at its end.
  printf 'decline' > "$dir/fake/answer-mode"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  rollover "$dir" tick >/dev/null
  printf '%s\n' "$((now - 3700))" > "$dir/home/state/rollover/$id.since"
  out=$(rollover "$dir" report)
  line=$(printf '%s\n' "$out" | grep "^$id | ship | 400000 of 250000 tokens | blocker: its last attempt ended without a restart")
  [ -n "$line" ] || fail "the report must name the retry clock as the blocker"$'\n'"$out"
  assert_contains "$line" "| held for 1h |" "the report must say since when the blocker has held"
  assert_contains "$line" "| next try: in " "a pacing blocker must say when it lifts"
  assert_contains "$line" "Z) | last attempt: held " "the next try must carry a clock time, and the last attempt its outcome"

  # A finished task is not listed.
  printf 'done [at=%s]: ready in branch x\n' "$(date +%s)" >> "$dir/home/state/$id.status"
  out=$(rollover "$dir" report)
  assert_contains "$out" "0 over their threshold, 0 rolled in the last day" "a finished task must not be reported"
  pass "the report gives each over-threshold session its blocker, since when, the next try and its last attempt, and leaves a finished task out"
}

test_the_report_shows_a_session_rolled_in_the_last_day() {
  local dir id out
  dir=$(new_case report-rolled)
  id=$(cat "$dir/id")
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  rollover "$dir" roll "$id" >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the fixture roll must restart"
  set_gauge "$dir" 8 1000000 80000 0 successor-1 0
  rm -f "$dir/home/state/ctx/old-w-1.json" "$dir/home/state/ctx/old-w-1.stop.json"
  out=$(rollover "$dir" report)
  assert_not_contains "$out" "No such file" "an attempt with no retry record must not leak a shell error into the report"
  assert_contains "$out" "0 over their threshold, 1 rolled in the last day" "a rolled session under its threshold must be counted"
  assert_contains "$out" "$id | ship | 80000 of 250000 tokens | under its threshold now | last attempt: restarted " "its last attempt must be shown"
  pass "a session rolled in the last day shows its last attempt under its threshold"
}

# A live session at or above its threshold for over two hours with no restart
# queues one check: notice per blocker; a dry-run session and one back under its
# threshold queue none.
test_a_session_over_its_threshold_for_two_hours_is_reported_once_per_blocker() {
  local dir id now
  queued() { cat "$1/home/state/.wake-queue" 2>/dev/null || true; }
  stuck_notices() { queued "$1" | grep -c "has stayed at" || true; }
  dir=$(new_case stuck)
  id=$(cat "$dir/id")
  now=$(date +%s)
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  printf 'needs-decision [key=q1] [at=1]: which shape?\n' > "$dir/home/state/$id.status"
  rollover "$dir" tick >/dev/null
  assert_present "$dir/home/state/rollover/$id.over" "the first pass over the threshold must start the clock"
  assert_equals 0 "$(stuck_notices "$dir")" "the first pass must queue no notice"
  printf '%s\n' "$((now - 3000))" > "$dir/home/state/rollover/$id.over"
  rollover "$dir" tick >/dev/null
  assert_equals 0 "$(stuck_notices "$dir")" "under two hours must queue no notice"
  printf '%s\n' "$((now - 7300))" > "$dir/home/state/rollover/$id.over"
  rollover "$dir" tick >/dev/null
  assert_grep "check: rollover $id has stayed at 400000 tokens of context, over its 250000-token threshold, for 2h with no successful roll; ineligible: it has an open decision or captain hold on its status log (key q1) - run bin/fm-rollover.sh report and tell the captain" \
    "$dir/home/state/.wake-queue" "two hours over the threshold must queue one notice naming the blocker"
  rollover "$dir" tick >/dev/null
  assert_equals 1 "$(stuck_notices "$dir")" "the same blocker must be reported once"
  # A different blocker is a new notice.
  printf 'resolved [key=q1] [at=2]: answered\n' >> "$dir/home/state/$id.status"
  mkdir -p "$dir/home/state/$id.inbox"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nplease also check Y\n' > "$dir/home/state/$id.inbox/001.msg"
  rollover "$dir" tick >/dev/null
  assert_equals 2 "$(stuck_notices "$dir")" "a new blocker must be reported once more"
  assert_grep "has not handled the steering message 001.msg yet" "$dir/home/state/.wake-queue" "the second notice must name its own blocker"
  # Back under the threshold: the record ends.
  set_gauge "$dir" 10 1000000 100000 0
  rollover "$dir" tick >/dev/null
  assert_absent "$dir/home/state/rollover/$id.over" "a session under its threshold must end the record"
  assert_absent "$dir/home/state/rollover/$id.notified" "and the notified blockers"

  # A dry-run session queues nothing, and neither does a finished task.
  dir=$(new_case stuck-dry)
  id=$(cat "$dir/id")
  printf 'needs-decision [key=q1] [at=1]: which shape?\n' > "$dir/home/state/$id.status"
  rollover "$dir" tick >/dev/null
  printf '%s\n' "$(( $(date +%s) - 9000 ))" > "$dir/home/state/rollover/$id.over"
  rollover "$dir" tick >/dev/null
  assert_equals 0 "$(stuck_notices "$dir")" "a dry-run session is not expected to roll, so it is not reported"
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  printf 'stuck-after 60\n' > "$dir/home/config/rollover"
  printf '%s\n' "$(( $(date +%s) - 100 ))" > "$dir/home/state/rollover/$id.over"
  rollover "$dir" tick >/dev/null
  assert_grep "for 1m with no successful roll" "$dir/home/state/.wake-queue" "stuck-after must set the bound"
  pass "a live session over its threshold for two hours is reported once per blocker, and a dry-run session or one back under its threshold is not"
}

# The request's doorbell and the note calls land in the old session's log while
# the roll waits, as Claude writes them; the audit record prices them.
test_the_audit_carries_what_the_roll_cost() {
  local dir id audit
  dir=$(new_case cost)
  id=$(cat "$dir/id")
  printf '%s\n' "$id" > "$dir/home/config/rollover-crew-live"
  jq -c --arg p "$dir/old.jsonl" '. + {transcript_path: $p}' "$dir/home/state/ctx/old-w-1.json" > "$dir/record" \
    && mv "$dir/record" "$dir/home/state/ctx/old-w-1.json"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux.worker"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
# Before the modelled worker acts on its request, log the calls it makes for it.
D=$FM_FAKE_DIR
msg=$(find "$(cat "$D/answer-inbox")" -maxdepth 1 -name '*.msg' 2>/dev/null | head -1)
if [ -n "$msg" ] && [ ! -e "${D%/fake}/old.jsonl" ]; then
  at=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  call() {  # <message-id> <read> <write>
    jq -nc --arg at "$at" --arg id "$1" --argjson r "$2" --argjson w "$3" \
      '{type: "assistant", timestamp: $at, message: {id: $id, model: "claude-sonnet-5-6", content: [],
        usage: {cache_read_input_tokens: $r, cache_creation_input_tokens: $w, output_tokens: 10}}}'
  }
  {
    jq -nc --arg at "$at" '{type: "user", timestamp: $at, message: {content: ": Firstmate instruction waiting: read it"}}'
    call n1 400000 1000
    jq -nc --arg at "$at" --rawfile body "$msg" '{type: "user", timestamp: $at, message: {content: [{type: "tool_result", content: $body}]}}'
    call n2 401000 0
  } > "${D%/fake}/old.jsonl"
fi
exec "$0.worker" "$@"
SH
  chmod +x "$dir/fakebin/tmux"
  rollover "$dir" roll "$id" >/dev/null
  audit=$(cat "$dir/home/state/rollover/audit.log")
  # 801000 read + 1000 written x 40 + the successor's 80000 x 40.
  assert_contains "$audit" ".md note_calls=2 note_read_tokens=801000 note_write_tokens=1000 note_output_tokens=20 model=claude-sonnet-5-6 units_spent=4041000 detail=" \
    "the audit must carry what the roll cost, after its earlier fields"$'\n'"$audit"
  pass "a roll's audit record carries the note calls, their tokens, the model, and the units spent"
}

test_eligible_at_the_worker_threshold
test_same_refusals_as_the_secondmate_path
test_background_tasks_no_longer_block_eligibility
test_ship_mid_pipeline_and_finished_worker
test_captain_driven_worker_is_skipped_while_the_captain_is_engaged
test_scout_with_unwritten_report_is_held_and_told
test_worker_live_switch_is_separate
test_no_answer_means_no_restart
test_blocked_and_declined_are_held_and_an_unnamed_path_is_not
test_refused_relaunch_calls_the_roll_off
test_background_tasks_need_a_restart_list_at_the_gate
test_gate_lets_running_tasks_ride_on_the_list_and_needs_a_fresh_record
test_a_worker_with_no_stop_record_is_asked_and_the_gate_reads_the_count_after_its_answer
test_live_roll_relaunches_with_the_note
test_live_roll_through_the_finish_command
test_a_finish_after_the_roll_gave_up_is_refused
test_the_audit_carries_what_the_roll_cost
test_a_busy_worker_is_asked_but_an_unknown_or_dead_one_is_not
test_the_restart_still_waits_for_a_trusted_idle_after_the_answer
test_a_busy_worker_gets_its_answer_wait_from_the_moment_it_reads
test_a_request_nobody_read_is_withdrawn_and_held
test_no_daily_cap_by_default_and_a_number_still_limits
test_two_rolls_that_do_not_shrink_trip_the_breaker
test_a_roll_that_shrinks_does_not_trip_the_breaker
test_a_successor_without_a_known_size_fails_the_check
test_the_cache_clock_in_the_verdict_and_the_logged_lines
test_the_oldest_warm_cache_rolls_first
test_the_request_names_the_headings_and_how_the_note_is_asked_for
test_fresh_every_asks_from_scratch_on_the_nth_roll_only
test_the_gate_corrects_a_note_once_and_then_accepts_or_holds
test_the_successor_reads_the_wrapper_the_facts_and_the_note
test_the_facts_list_the_files_the_replaced_session_used_last
test_the_file_list_stops_at_thirty_and_says_when_there_is_none
test_the_file_list_reads_the_last_32_mib_and_never_shows_a_part_read
test_a_second_roll_replaces_the_first_rollover_note_in_the_brief
test_a_final_note_is_never_written_through_a_name_the_worker_left
test_the_audit_carries_a_score_from_the_successors_first_ten_turns
test_a_held_attempt_has_its_own_retry_clock_with_a_back_off
test_a_restart_ends_the_retry_clock_and_keeps_the_long_interval
test_an_unanswered_attempt_also_starts_the_retry_clock
test_a_session_above_the_high_water_mark_rolls_at_the_urgent_load_bound
test_a_gauge_that_stopped_while_the_session_went_on_is_not_trusted
test_the_report_names_the_blocker_since_when_and_the_next_try
test_the_report_shows_a_session_rolled_in_the_last_day
test_a_session_over_its_threshold_for_two_hours_is_reported_once_per_blocker

echo "# fm-rollover-crew.test.sh: all assertions passed"
