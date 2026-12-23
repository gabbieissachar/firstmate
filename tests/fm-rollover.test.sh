#!/usr/bin/env bash
# bin/fm-rollover.sh: the context-rollover check, its guardrails, and the roll.
#
# What these pin, through the real commands (real gauge reader, real busy-state
# records, real status-log fold, real pending-reply records, real fm-send,
# fm-secondmate-restart.sh --rollover, and fm-control relaunch) against a tmux
# stub that models one second mate session:
#
#   1. Eligibility refuses, naming why, when the session is busy, when its
#      busy-state is unknown, with a child under way, with a captain hold or
#      other decision open, with a pending reply open, under host load, before
#      the minimum interval or past a configured daily cap (there is none by
#      default), below its threshold, and under the restart-floor guard. A
#      finished child does not block. A busy mate is refused even though a busy
#      worker is asked (tests/fm-rollover-crew.test.sh).
#   2. Scope: non-Claude mates and this home's own session are skipped with a
#      logged reason, and a crewmate is judged by the worker rules
#      (tests/fm-rollover-crew.test.sh); the off switch and a malformed
#      tunables file stop every roll.
#   3. Dry-run (no config/rollover-live) logs what it would do and sends,
#      records, and restarts nothing.
#   4. Live: a session that never answers is not restarted and its notice
#      hands it to stuck-crewmate-recovery; a blocked answer or a dirty home
#      the pointer document does not name is held with the agent running; and
#      the full ask, wait, restart, verify sequence runs in that order with
#      one audit record and one captain notice, including a successor that
#      misquotes its memory.
#      A background task does not block: its count is allowed, an unknown one is
#      not, and the request asks the mate to stop the tasks it can and list each
#      under "## Restart list"; the gate needs that list, a Stop record written
#      since the answer, and an entry for every task that record counts as still
#      running.
#   5. The session-start digest's first line names a pending pointer document
#      and tells the successor to start its restart list again.
#   6. The worker note shape does not touch a second mate: its pointer document
#      needs no fixed headings and gets no wrapper or facts block, its audit
#      record carries no note kind and no score, and `fresh-every` is a valid
#      tunable that a mate's roll never reads.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLLOVER="$ROOT/bin/fm-rollover.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-rollover)

# The tmux stub: the exit command stops the agent and a launch brief starts the
# replacement, as in tests/fm-secondmate-restart.test.sh. A doorbell makes the
# modelled mate read its newest instruction and act on it the way FM_FAKE_DIR's
# mode files say: answer the rollover request (write the pointer document and a
# correlated done line), answer blocked, or stay silent; and, as the successor,
# answer the check by quoting its memory files' last lines. A launch models the
# successor taking the helm: a new session id and a completed session start.
make_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
answer_inbox() {
  local msg corr body handoff vfile mode status=$(cat "$D/answer-status") home=$(cat "$D/mate-home")
  for msg in $(find "$(cat "$D/answer-inbox")" -maxdepth 1 -name '*.msg' 2>/dev/null | sort); do
    body=$(cat "$msg")
    corr=$(printf '%s' "$body" | grep -oE 'corr=[0-9a-f]{16}' | head -1)
    case "$body" in
      *'Context rollover check:'*)
        vfile=$(printf '%s\n' "$body" | sed -n 's/.*Write \(\/[^ ]*\.verify\) with exactly.*/\1/p' | head -1)
        {
          printf 'handoff: %s\n' "$(sed -n '1p' "$home/state/.pending-handoff" 2>/dev/null)"
          printf 'learnings: %s\n' "$(awk 'NF { l = $0 } END { print l }' "$home/data/learnings.md")"
          if [ -f "$D/misquote" ]; then
            printf 'captain: NOT SEEN\n'
          else
            printf 'captain: %s\n' "$(awk 'NF { l = $0 } END { print l }' "$home/data/captain.md")"
          fi
        } > "$vfile"
        printf 'done [%s]: rollover check written\n' "$corr" >> "$status"
        ;;
      *'Context rollover:'*)
        mode=$(cat "$D/persist-mode" 2>/dev/null || echo answer)
        [ "$mode" != silent ] || continue
        # An early acknowledgement releases the wait; the latest line is the answer.
        printf 'working [%s]: starting the stow\n' "$corr" >> "$status"
        if [ "$mode" = finish ]; then
          # Only what the request says: run its facts command, write the pointer
          # document, and run its finish command, which acknowledges the request
          # and sends the done line. The turn's Stop hook then records.
          handoff=$(printf '%s\n' "$body" | sed -n 's/.*pointer document for your successor at \(\/[^:]*\.md\):.*/\1/p' | head -1)
          facts=$(printf '%s\n' "$body" | sed -n 's/^1\. Run this once: //p')
          finish=$(printf '%s\n' "$body" | sed -n 's/^5\. Finish with this command[^:]*: //p')
          FM_HOME=$home FM_TASK_INBOX=$(cat "$D/answer-inbox") CLAUDE_CODE_SESSION_ID=old-session-1 bash -c "$facts" > "$D/facts.out" 2>&1
          printf '# Handoff\n\nNext step: keep watching.\n' > "$handoff"
          FM_HOME=$home FM_TASK_INBOX=$(cat "$D/answer-inbox") bash -c "$finish" > "$D/finish.out" 2>&1
          printf '{"v":1,"source":"stop","session_id":"old-session-1","input_tokens":400000,"background_tasks":0,"ts":%s}\n' \
            "$(date +%s)" > "$(dirname "$status")/ctx/old-session-1.stop.json"
          continue
        elif [ "$mode" = blocked ]; then
          printf 'blocked [%s]: cannot persist the captain call about X\n' "$corr" >> "$status"
        elif [ "$mode" = ack ]; then
          :
        else
          handoff=$(printf '%s\n' "$body" | sed -n 's/.*pointer document for your successor at \(\/[^:]*\.md\):.*/\1/p' | head -1)
          printf '# Handoff\n\nNext step: keep watching.\n' > "$handoff"
          # A restart list of the length the case names, as the request asks.
          if [ -f "$D/restart-entries" ]; then
            printf '\n## Restart list\n\n' >> "$handoff"
            n=$(cat "$D/restart-entries")
            while [ "$n" -gt 0 ]; do printf -- '- run command %s\n' "$n" >> "$handoff"; n=$((n - 1)); done
          fi
          printf 'done [%s]: whole stow run, pointer document written\n' "$corr" >> "$status"
          # The turn's Stop hook then records the background tasks still running,
          # unless the case says the record lags the answer.
          if [ ! -f "$D/stale-stop" ]; then
            printf '{"v":1,"source":"stop","session_id":"old-session-1","input_tokens":400000,"background_tasks":%s,"ts":%s}\n' \
              "$(cat "$D/bg-after" 2>/dev/null || echo 0)" "$(date +%s)" > "$(dirname "$status")/ctx/old-session-1.stop.json"
          fi
        fi
        ;;
      *) continue ;;
    esac
    mkdir -p "${msg%/*}/handled" && mv "$msg" "${msg%/*}/handled/"
  done
}
successor_starts() {
  local home=$(cat "$D/mate-home")
  printf 'successor-%s\n' "$RANDOM" > "$home/state/.lock-session"
  printf '4242\n' > "$home/state/.lock"
  printf '4242\n' > "$home/state/.session-start-complete"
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
          answer_inbox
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

# new_case <name>: a parent home holding one local Claude second mate, sm1,
# that is eligible as built: 40% of a 1M window, idle on its Claude hook, no
# background tasks, a clean seeded home, and memory files with planted lines.
new_case() {
  local dir="$TMP_ROOT/$1" home smhome
  home="$dir/home"
  smhome="$dir/sm1-home"
  mkdir -p "$home/state/ctx" "$home/data/sm1" "$home/config" "$dir/fake"
  printf 'claude\n' > "$home/config/secondmate-harness"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  : > "$dir/fake/rings"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_stub "$dir"

  fm_git_worktree "$dir/sm1-repo" "$smhome" sm-sm1
  printf '%s\n' '/state/' '/data/' '/bin/' '/AGENTS.md' '/.fm-secondmate-home' > "$smhome/.gitignore"
  git -C "$smhome" add .gitignore
  git -C "$smhome" commit -qm ignore
  mkdir -p "$smhome/state" "$smhome/data" "$smhome/bin"
  printf 'sm1\n' > "$smhome/.fm-secondmate-home"
  printf '# agents\n' > "$smhome/AGENTS.md"
  printf '# charter\n' > "$home/data/sm1/brief.md"
  printf '# Learnings\n\n- planted learnings canary 7f3a\n' > "$smhome/data/learnings.md"
  printf '# Captain\n\n- planted captain canary 9b2c\n\n' > "$smhome/data/captain.md"
  printf 'old-session-1\n' > "$smhome/state/.lock-session"

  fm_write_secondmate_meta "$home/state/sm1.meta" "$smhome" fmses:fm-sm1 '' claude
  printf '%s\n' 'model=default' 'effort=default' >> "$home/state/sm1.meta"
  printf 'fm-sm1\n' > "$dir/fake/windows"
  printf '%s' "$smhome" > "$dir/fake/cwd"
  printf '%s' "$smhome" > "$dir/fake/mate-home"
  printf '%s' "$home/state/sm1.inbox" > "$dir/fake/answer-inbox"
  printf '%s' "$home/state/sm1.status" > "$dir/fake/answer-status"

  "$ROOT/bin/fm-busy-event.sh" arm "$home/state" sm1 --state idle --source claude-hook --event Stop >/dev/null
  set_gauge "$dir" 40 1000000 400000 0
  printf '%s\n' "$dir"
}

set_gauge() {  # <case-dir> <percent> <window> <tokens> <background-tasks>
  local ctx="$1/home/state/ctx" now
  now=$(date +%s)
  printf '{"v":1,"source":"statusline","session_id":"old-session-1","percent":%s,"window":%s,"input_tokens":%s,"ts":%s}\n' \
    "$2" "$3" "$4" "$now" > "$ctx/old-session-1.json"
  printf '{"v":1,"source":"stop","session_id":"old-session-1","input_tokens":%s,"background_tasks":%s,"ts":%s}\n' \
    "$4" "$5" "$((now - 1))" > "$ctx/old-session-1.stop.json"
}

rollover() {  # <case-dir> <args...>
  local dir=$1
  shift
  # The host's real load must not decide a fixture, so it is pinned low here and
  # raised only by the load case.
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_ROLLOVER_TEST_LOAD="${FM_ROLLOVER_TEST_LOAD:-0.5}" \
    FM_SPAWN_NO_GUARD=1 FM_SECONDMATE_PERSIST_POLL=1 \
    FM_SECONDMATE_PERSIST_WAIT="${FM_TEST_PERSIST_WAIT:-20}" \
    FM_ROLLOVER_POLL=1 FM_ROLLOVER_IDLE_WAIT=2 FM_ROLLOVER_VERIFY_WAIT=20 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$ROLLOVER" "$@" 2>&1
}

expect_refusal() {  # <case-dir> <needle> <label>
  local out rc
  out=$(rollover "$1" check sm1); rc=$?
  expect_code 1 "$rc" "$3"$'\n'"$out"
  assert_contains "$out" "ineligible: " "$3"
  assert_contains "$out" "$2" "$3"
}

# --- 1. eligibility ------------------------------------------------------------

test_eligible_baseline_and_finished_child() {
  local dir out rc
  dir=$(new_case baseline)
  mkdir -p "$dir/sm1-home/state"
  printf 'window=x\nkind=ship\n' > "$dir/sm1-home/state/c1.meta"
  printf 'working: started\ndone: ready on branch\n' > "$dir/sm1-home/state/c1.status"
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 0 "$rc" "the built case should be eligible"$'\n'"$out"
  assert_contains "$out" "eligible: context 40% (400000 of 1000000 tokens)" "the verdict should carry the gauge numbers"
  assert_contains "$out" "dry-run" "check must say a session outside rollover-live would not roll"
  pass "an idle mate past its threshold with only a finished child is eligible"
}

test_refuses_when_busy() {
  local dir
  dir=$(new_case busy)
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" sm1 busy --current-gen --source claude-hook --event UserPromptSubmit >/dev/null
  expect_refusal "$dir" "busy-state is 'busy claude-hook'" "a busy session must not roll"
  pass "refuses a busy session"
}

test_refuses_when_busy_state_unknown() {
  local dir
  dir=$(new_case unknown)
  "$ROOT/bin/fm-busy-event.sh" retire "$dir/home/state" sm1 --current-gen >/dev/null
  expect_refusal "$dir" "busy-state is 'unknown missing'" "an unknown busy-state must never read as idle"
  pass "refuses when busy-state is unknown"
}

test_refuses_with_child_running() {
  local dir
  dir=$(new_case child)
  printf 'window=x\nkind=ship\n' > "$dir/sm1-home/state/c1.meta"
  printf 'working: halfway\n' > "$dir/sm1-home/state/c1.status"
  expect_refusal "$dir" "child task c1 is still under way" "a child under way must block the roll"
  pass "refuses with a non-terminal child"
}

test_refuses_with_hold_open() {
  local dir
  dir=$(new_case hold)
  printf 'needs-decision [key=captain-hold-t7-1]: captain hold t7: which plan?\n' > "$dir/home/state/sm1.status"
  expect_refusal "$dir" "open decision or captain hold on its status log (key captain-hold-t7-1)" \
    "an open captain hold must block the roll"
  printf 'resolved [key=captain-hold-t7-1]: captain hold t7: answered\n' >> "$dir/home/state/sm1.status"
  rollover "$dir" check sm1 >/dev/null || fail "a resolved hold should no longer block the roll"
  pass "refuses with an open captain hold, and not once it is resolved"
}

test_refuses_with_pending_reply() {
  local dir
  dir=$(new_case pending)
  STATE="$dir/home/state" bash -c '. "$1/bin/fm-pending-reply-lib.sh"
    fm_pending_reply_create "$2" "$3" sm1 "report back" >/dev/null' _ "$ROOT" "$dir/home" "$dir/home/state" \
    || fail "fixture: could not create the pending reply"
  expect_refusal "$dir" "owes an open pending reply" "an open pending reply must block the roll"
  pass "refuses with a pending reply open"
}

test_refuses_under_load() {
  local dir out rc
  dir=$(new_case load)
  out=$(FM_ROLLOVER_TEST_LOAD=999 rollover "$dir" check sm1); rc=$?
  expect_code 1 "$rc" "a host above its load bound must not roll"$'\n'"$out"
  assert_contains "$out" "host 1-minute load 999 is above the" "the refusal must name the load"
  printf 'max-load 1000\n' > "$dir/home/config/rollover"
  FM_ROLLOVER_TEST_LOAD=999 rollover "$dir" check sm1 >/dev/null || fail "a raised max-load should admit the roll"
  pass "refuses under load, against a configurable bound"
}

test_refuses_before_min_interval_and_past_a_configured_daily_cap() {
  local dir now
  dir=$(new_case pacing)
  now=$(date +%s)
  mkdir -p "$dir/home/state/rollover"
  printf '%s\n' "$((now - 60))" > "$dir/home/state/rollover/sm1.attempts"
  expect_refusal "$dir" "under the 7200s minimum interval" "a recent attempt must block the roll"
  printf '%s\n' "$((now - 80000))" "$((now - 70000))" "$((now - 60000))" "$((now - 50000))" \
    > "$dir/home/state/rollover/sm1.attempts"
  rollover "$dir" check sm1 >/dev/null || fail "four attempts in a day must not block a mate when no cap is set"
  printf 'daily-cap 4\n' > "$dir/home/config/rollover"
  expect_refusal "$dir" "reached the daily cap of 4 attempts" "four attempts in a day must block the roll under a cap of 4"
  printf 'daily-cap sm1 5\n' >> "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "a per-session daily cap should win over the line for every session"
  printf 'daily-cap 0\n' > "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "daily-cap 0 must mean no limit"
  pass "refuses before the minimum interval and past a configured daily cap, and has no cap by default"
}

# The cache clock is status only: a second mate's verdict carries it, an unknown
# age stays unknown, and a cold cache never refuses the mate.
# fresh-every is a tunable like the others: a number for every session or for
# one, off at 0, and a non-number stops every roll like any malformed line.
test_fresh_every_is_a_valid_tunable() {
  local dir out rc
  dir=$(new_case fresh-every)
  printf 'fresh-every 5\n' > "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "fresh-every 5 must be a valid tunable"
  printf 'fresh-every 0\nfresh-every sm1 3\n' > "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "fresh-every 0 and a per-session line must be valid"
  printf 'fresh-every five\n' > "$dir/home/config/rollover"
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 1 "$rc" "a non-number must stop the roll"$'\n'"$out"
  assert_contains "$out" "config-error: config/rollover line 1: 'five' is not a non-negative integer" "the error must name the line"
  printf 'fresh-every 5 7 9\n' > "$dir/home/config/rollover"
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 1 "$rc" "a malformed line must stop the roll"$'\n'"$out"
  pass "fresh-every is a valid tunable (a number for every session or one, 0 for off), and a non-number is a config error"
}

test_the_cache_clock_in_a_mates_verdict() {
  local dir out rc ctx
  dir=$(new_case cache)
  ctx="$dir/home/state/ctx"
  out=$(rollover "$dir" check sm1)
  assert_contains "$out" "idle, last turn " "the verdict must carry the cache clock"
  assert_contains "$out" "s ago, cache warm, nothing in flight" "a record written just now must read warm"
  # A Stop record whose last model call was three hours ago.
  printf '{"v":1,"source":"stop","session_id":"old-session-1","input_tokens":400000,"background_tasks":0,"usage_ts":"%s","ts":%s}\n' \
    "$(date -u -d "@$(( $(date +%s) - 10800 ))" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$(( $(date +%s) - 10800 ))" +%Y-%m-%dT%H:%M:%S.000Z)" \
    "$(( $(date +%s) - 1 ))" > "$ctx/old-session-1.stop.json"
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 0 "$rc" "a cold cache must not refuse a mate"$'\n'"$out"
  assert_contains "$out" "idle, last turn 3h ago, cache cold, the next message re-sends about 400k tokens, nothing in flight" \
    "the verdict must say the cache is cold and what the next message re-sends"
  # Gauge records that carry no time at all: the age stays unknown, and is still not a gate.
  printf '{"v":1,"source":"statusline","session_id":"old-session-1","percent":40,"window":1000000,"input_tokens":400000}\n' > "$ctx/old-session-1.json"
  printf '{"v":1,"source":"stop","session_id":"old-session-1","input_tokens":400000,"background_tasks":0}\n' > "$ctx/old-session-1.stop.json"
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 0 "$rc" "an unknown age must not refuse a mate"$'\n'"$out"
  assert_contains "$out" "idle, last turn unknown, cache unknown, nothing in flight" "an unknown age must stay unknown"
  pass "a second mate's verdict carries the cache clock, an unknown age stays unknown, and neither a cold nor an unknown cache refuses it"
}

test_refuses_below_threshold_and_floor() {
  local dir
  dir=$(new_case threshold)
  set_gauge "$dir" 20 1000000 200000 0
  expect_refusal "$dir" "its context of 200000 tokens is below the 250000-token threshold" "a session under its threshold must not roll"
  printf 'threshold-tokens sm1 190000\n' > "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "a per-session threshold should win"
  set_gauge "$dir" 40 200000 80000 0
  printf 'threshold-tokens sm1 50000\n' > "$dir/home/config/rollover"
  expect_refusal "$dir" "under twice the 87000-token restart floor" "a small-window session must not roll into its own floor"
  pass "refuses below the threshold and under the restart-floor guard"
}

test_background_tasks_no_longer_block_eligibility() {
  local dir out rc
  dir=$(new_case background)
  set_gauge "$dir" 40 1000000 400000 2
  out=$(rollover "$dir" check sm1); rc=$?
  expect_code 0 "$rc" "a known background-task count must not make a session ineligible"$'\n'"$out"
  assert_contains "$out" 'it has 2 background tasks it would be asked to stop or list under "## Restart list"' \
    "the verdict must say how many tasks it would be asked to stop"
  # An unknown count, with no Stop record at all, still fails for a second mate
  # (a worker held in one long turn is the case that is let through; a mate must
  # read idle, so it always has one).
  rm -f "$dir/home/state/ctx/old-session-1.stop.json"
  expect_refusal "$dir" "background-task count is unknown" "a session with no Stop record must not roll"
  pass "a known background-task count is eligible and an unknown one is not"
}

test_restart_list_entry_count() {
  local dir doc got
  dir="$TMP_ROOT/restart-list"
  mkdir -p "$dir"
  doc="$dir/doc.md"
  count() { bash -c '. "$1/bin/fm-secondmate-restart-lib.sh"; fm_rollover_restart_list_entries "$2"' _ "$ROOT" "$1"; }
  assert_equals 0 "$(count "$dir/missing.md")" "an absent document has no entries"
  printf '# Handoff\n\n- one\n- two\n' > "$doc"
  assert_equals 0 "$(count "$doc")" "entries outside the heading do not count"
  printf '# Handoff\n\n## Restart list\n\n- one\n- two\n\n## Uncommitted changes\n\n- three\n' > "$doc"
  assert_equals 2 "$(count "$doc")" "the next heading must end the list"
  # shellcheck disable=SC2016 # the backticks are literal code-fence markers
  printf '## restart list  \n- one\n### detail\n- two\n```\n```\n\n  \n' > "$doc"
  got=$(count "$doc")
  assert_equals 2 "$got" "the heading is case-insensitive, a deeper heading and code fences are not entries or ends"
  printf '## Restart list\n' > "$doc"
  assert_equals 0 "$(count "$doc")" "a heading with no entries counts none"
  pass "the restart list counts non-empty entries under its heading and nothing else"
}

# --- 2. scope and switches ------------------------------------------------------

test_tick_scope_switches_and_dry_run() {
  local dir out log
  dir=$(new_case dryrun)
  printf 'window=x:y\nkind=ship\nharness=claude\n' > "$dir/home/state/c9.meta"
  fm_write_secondmate_meta "$dir/home/state/sm2.meta" "$dir/sm2-home" fmses:fm-sm2 '' pi
  printf 'main-session\n' > "$dir/home/state/.lock-session"
  out=$(rollover "$dir" tick)
  log=$(cat "$dir/home/state/rollover/log")
  assert_contains "$log" "home on: " "the pass should log its mode"
  assert_contains "$log" "dry-run: config/rollover-live is absent" "the default must be dry-run"
  assert_contains "$log" "primary skip: the primary is not registered for rollover" "an unregistered primary must be skipped by name"
  assert_contains "$log" "c9 ineligible: its record names no existing worktree" "a crewmate must be judged by the worker rules"
  assert_contains "$log" "sm2 skip: only Claude sessions roll for now; 'pi' is deferred" "a Pi mate must be skipped by name"
  assert_contains "$log" "sm1 dry-run: would roll: context 40%" "an eligible mate must be logged with what a roll would do"
  # Dry-run restarts nothing, sends nothing, and spends no attempt.
  assert_absent "$dir/home/state/sm1.inbox" "dry-run sent the mate a request"
  assert_absent "$dir/home/state/rollover/sm1.attempts" "dry-run recorded an attempt"
  assert_absent "$dir/home/state/rollover/audit.log" "dry-run wrote an audit record"
  assert_no_grep '/exit' "$dir/fake/literal" "dry-run stopped an agent"
  # An unchanged verdict stays quiet on the next pass.
  rollover "$dir" tick >/dev/null
  [ "$(grep -c 'sm1 dry-run' "$dir/home/state/rollover/log")" = 1 ] || fail "an unchanged verdict was logged twice"

  : > "$dir/home/config/rollover-off"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" tick >/dev/null
  assert_grep "home off: config/rollover-off is present" "$dir/home/state/rollover/log" "the off switch must be logged"
  assert_absent "$dir/home/state/sm1.inbox" "the off switch let a roll start"
  out=$(rollover "$dir" roll sm1)
  assert_grep "roll not started: config/rollover-off is present" "$dir/home/state/rollover/log" "a roll must refuse under the off switch"
  rm -f "$dir/home/config/rollover-off" "$dir/home/config/rollover-live"

  printf 'threshold forty\n' > "$dir/home/config/rollover"
  rollover "$dir" tick >/dev/null
  assert_grep "home config-error: config/rollover line 1" "$dir/home/state/rollover/log" "a malformed tunables file must stop rolls"
  pass "the pass skips out-of-scope sessions by name, honors the off switch and config errors, and dry-run touches nothing"
}

# --- 3. live rolls --------------------------------------------------------------

test_no_answer_means_no_restart() {
  local dir out
  dir=$(new_case silent)
  printf 'silent' > "$dir/fake/persist-mode"
  : > "$dir/home/config/rollover-live"
  out=$(FM_TEST_PERSIST_WAIT=1 rollover "$dir" roll sm1)
  assert_no_grep '/exit' "$dir/fake/literal" "a session that never answered was stopped"
  assert_absent "$dir/home/state/sm1.control-relaunch" "a restart transaction was opened without the answer"
  assert_grep "outcome=unanswered" "$dir/home/state/rollover/audit.log" "the audit must record the unanswered roll"
  assert_grep "load stuck-crewmate-recovery for sm1 and tell the captain" "$dir/home/state/.wake-queue" \
    "the notice must hand the session to stuck recovery"
  assert_absent "$dir/sm1-home/state/.pending-handoff" "the pending-handoff marker outlived a roll that did not restart"
  assert_present "$dir/home/state/rollover/sm1.attempts" "an unanswered request still spends an attempt"
  assert_no_grep 're-read your AGENTS.md' "$dir/home/state/sm1.inbox/001.msg" "a rollover must not fall back to the update nudge"
  pass "without the answer nothing is restarted, and the notice hands the session to stuck recovery"
}

test_blocked_answer_is_held() {
  local dir
  dir=$(new_case blocked)
  printf 'blocked' > "$dir/fake/persist-mode"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a mate that answered blocked was stopped"
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a blocked answer must be held"
  assert_grep "it answered blocked: cannot persist the captain call about X" "$dir/home/state/rollover/audit.log" \
    "the held reason must carry the mate's own words"
  assert_no_grep "cannot persist the captain call" "$dir/home/state/.wake-queue" "the notice must not carry text the mate wrote"
  dir=$(new_case ack-only)
  printf 'ack' > "$dir/fake/persist-mode"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a mate that only acknowledged was stopped"
  assert_grep "latest answer is a 'working' line, not done" "$dir/home/state/rollover/audit.log" \
    "an acknowledgement without a done line must hold the restart"
  pass "a blocked answer, or an acknowledgement with no done line, holds the restart"
}

test_dirty_home_must_be_named() {
  local dir request
  dir=$(new_case dirty)
  printf 'draft\n' > "$dir/sm1-home/notes.txt"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  request=$(cat "$dir/home/state/sm1.inbox/handled/001.msg")
  assert_contains "$request" 'name each of these paths and why it stays uncommitted: notes.txt' \
    "the request must list the uncommitted paths"
  assert_no_grep '/exit' "$dir/fake/literal" "a dirty home was restarted although its pointer document did not name it"
  assert_grep "does not name the uncommitted path notes.txt" "$dir/home/state/rollover/audit.log" \
    "the held reason must name the unnamed path"
  pass "a dirty home rolls only when the pointer document names its uncommitted paths"
}

test_live_roll_asks_waits_restarts_and_verifies() {
  local dir out audit wake request handoff doorbell_line exit_line i
  dir=$(new_case live)
  printf 'sm1\n' > "$dir/home/config/rollover-live"
  # A symlink the mate's home holds at the marker path is replaced, not followed.
  printf 'victim\n' > "$dir/victim"
  ln -s "$dir/victim" "$dir/sm1-home/state/.pending-handoff"
  # Through the watcher's entry point: the pass starts the roll detached.
  out=$(rollover "$dir" tick)
  assert_grep "sm1 rolling: starting a live roll" "$dir/home/state/rollover/log" "the live pass did not start a roll"
  i=0
  while [ ! -s "$dir/home/state/rollover/audit.log" ] || [ -d "$dir/home/state/rollover/.rolling" ]; do
    i=$((i + 1))
    [ "$i" -le 600 ] || fail "the detached roll did not finish"$'\n'"$(cat "$dir/home/state/rollover/log")"
    /bin/sleep 0.5
  done

  request=$(cat "$dir/home/state/sm1.inbox/handled/001.msg")
  assert_contains "$request" "Run the whole /stow skill" "the request must ask for the whole stow"
  assert_contains "$request" "everything the captain told you directly in this conversation" \
    "the request must name direct captain instructions as conversation-only knowledge"
  assert_contains "$request" "nothing sensitive" "the pointer document must exclude sensitive content"
  assert_not_contains "$request" "Firstmate was updated" "the rollover must not reuse the update request"
  handoff=$(sed -n 's/.*handoff=\([^ ]*\).*/\1/p' "$dir/home/state/rollover/audit.log")
  case "$handoff" in "$dir/sm1-home/data/handoffs/"*.md) ;; *) fail "the pointer document is not under the mate's data/handoffs: $handoff" ;; esac
  assert_present "$handoff" "the pointer document was not written"

  # Ask, then wait for the answer, then restart: the doorbell precedes /exit.
  doorbell_line=$(grep -n '^: Firstmate instruction waiting: ' "$dir/fake/literal" | head -1 | cut -d: -f1)
  exit_line=$(grep -n '^/exit$' "$dir/fake/literal" | head -1 | cut -d: -f1)
  [ -n "$doorbell_line" ] && [ -n "$exit_line" ] || fail "the ask or the restart never happened"$'\n'"$(cat "$dir/home/state/rollover/log")"
  [ "$doorbell_line" -lt "$exit_line" ] || fail "the agent was stopped before it was asked"

  audit=$(cat "$dir/home/state/rollover/audit.log")
  [ "$(printf '%s\n' "$audit" | grep -c .)" = 1 ] || fail "one roll must write exactly one audit record"
  assert_contains "$audit" "outcome=restarted verify=pass pct=40 tokens=400000 window=1000000 old_session=old-session-1 new_session=successor-" \
    "the audit must record the restart, the check, and the numbers"
  printf '%s\n' "$audit" | grep -Eq ' cache=warm cache_age=[0-9]+ secs=' \
    || fail "the audit record must carry the cache clock as the request went out"$'\n'"$audit"
  grep -Eq "roll started at 40% \(400000 of 1000000 tokens, session old-session-1, last turn [0-9]+s ago, cache warm\)" \
    "$dir/home/state/rollover/log" || fail "the roll's request line must carry the cache clock"$'\n'"$(cat "$dir/home/state/rollover/log")"
  wake=$(grep -c 'check: rollover sm1 restarted' "$dir/home/state/.wake-queue")
  [ "$wake" = 1 ] || fail "one roll must queue exactly one captain notice"
  assert_grep "and its successor passed the check" "$dir/home/state/.wake-queue" "the notice must report the successor check"
  assert_absent "$dir/sm1-home/state/.pending-handoff" "the pending-handoff marker outlived the roll"
  assert_equals victim "$(cat "$dir/victim")" "writing the marker followed a symlink"
  printf '%s\n' "$audit" | grep -Eq ' secs=[0-9]+ note_bytes=[0-9]+ note=- score=- handoff=' \
    || fail "a mate's audit record must carry its document's size and no note kind or score"$'\n'"$audit"
  assert_equals 0 "$(find "$dir/sm1-home/data/handoffs" -name '*.final.md' | grep -c .)" "a mate's pointer document gets no wrapper or facts block"
  assert_not_contains "$request" "## Pending asks" "a mate is not asked for the worker's headings"
  assert_grep "learnings: - planted learnings canary 7f3a" "${handoff%.md}.verify" "the successor must quote the planted learnings line"
  assert_grep "captain: - planted captain canary 9b2c" "${handoff%.md}.verify" "the successor must quote the planted captain line"
  pass "live: asks for the pointer document and the whole stow, waits for the answer, restarts, and verifies the successor"
}

# A mate that follows the request's commands reads the facts, is acknowledged,
# answers on its parent channel, and is restarted on its document.
test_live_roll_through_the_request_commands() {
  local dir
  dir=$(new_case finish-cmd)
  : > "$dir/home/config/rollover-live"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/home" > "$dir/sm1-home/.fm-secondmate-parent"
  printf '/.fm-secondmate-parent\n' >> "$(git -C "$dir/sm1-home" rev-parse --git-path info/exclude)"
  printf 'finish' > "$dir/fake/persist-mode"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "(secondmate, read " "$dir/fake/facts.out" "the facts command must find the mate's request: $(cat "$dir/fake/facts.out" 2>/dev/null)"
  assert_grep "finished: request acknowledged and done line sent" "$dir/fake/finish.out" \
    "the request's finish command must succeed: $(cat "$dir/fake/finish.out" 2>/dev/null)"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" \
    "the gate must accept what the finish command wrote"$'\n'"$(cat "$dir/home/state/rollover/audit.log")"
  assert_present "$dir/home/state/sm1.inbox/handled/001.msg" "the request must be acknowledged"
  pass "a mate that runs the request's commands is restarted on its pointer document"
}

# A session with background tasks is asked to stop what it can and list them; the
# gate then needs a list with at least as many entries as the count when it was
# asked.
test_background_tasks_need_a_restart_list_at_the_gate() {
  local dir request handoff
  dir=$(new_case list-ok)
  set_gauge "$dir" 40 1000000 400000 2
  printf '2' > "$dir/fake/restart-entries"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  request=$(cat "$dir/home/state/sm1.inbox/handled/001.msg")
  assert_contains "$request" 'Under a heading "## Restart list" in that document, list every background task and monitor you started' \
    "the request must ask for the restart list"
  assert_contains "$request" 'or "not needed: <why>"' "the request must allow a not-needed entry"
  assert_contains "$request" "Your context gauge shows 2 running, so list at least 2 entries." "the request must name the count"
  assert_contains "$request" "4. Stop the background tasks and monitors you can stop without losing work (any still running when you reply ends with the restart, so it must be on the restart list)." \
    "the second-mate request must tell the mate to stop what it can and list the rest"
  assert_contains "$request" "any still running when you answer ends with the restart, so each of those needs an entry" \
    "the restart-list paragraph must say a running task needs an entry"
  assert_equals 2 "$(cat "$dir/home/state/rollover/sm1.bg")" "the count must be recorded with the attempt"
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "a full list and a fresh 0 must pass the gate"
  handoff=$(sed -n 's/.*handoff=\([^ ]*\).*/\1/p' "$dir/home/state/rollover/audit.log")
  assert_grep "## Restart list" "$handoff" "the pointer document must carry the list"

  dir=$(new_case list-missing)
  set_gauge "$dir" 40 1000000 400000 2
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a mate with no restart list was restarted"
  assert_grep 'outcome=held' "$dir/home/state/rollover/audit.log" "a missing restart list must hold the restart"
  assert_grep 'has 0 entries under "## Restart list", but the session had 2 background tasks when it was asked' \
    "$dir/home/state/rollover/audit.log" "the held reason must name the shortfall"

  dir=$(new_case list-short)
  set_gauge "$dir" 40 1000000 400000 3
  printf '2' > "$dir/fake/restart-entries"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a mate with too short a restart list was restarted"
  assert_grep 'has 2 entries under "## Restart list", but the session had 3 background tasks' \
    "$dir/home/state/rollover/audit.log" "a list shorter than the count must hold the restart"

  # No background task when asked: no list is owed.
  dir=$(new_case list-none)
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "no background task means no restart list is owed"
  assert_contains "$(cat "$dir/home/state/sm1.inbox/handled/001.msg")" "Leave the heading out if you started none." \
    "a request with no background task must say the heading is optional"
  pass "a session with background tasks owes a restart list with at least that many entries, and none otherwise"
}

test_gate_lets_running_tasks_ride_on_the_list_and_needs_a_fresh_record() {
  local dir
  # A task still running when the mate answers ends with the restart, so a list
  # with an entry for it passes.
  dir=$(new_case still-running)
  set_gauge "$dir" 40 1000000 400000 1
  printf '1' > "$dir/fake/restart-entries"
  printf '1' > "$dir/fake/bg-after"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" \
    "a task still running after the answer must not hold a roll whose list covers it"

  dir=$(new_case running-unlisted)
  set_gauge "$dir" 40 1000000 400000 1
  printf '1' > "$dir/fake/restart-entries"
  printf '2' > "$dir/fake/bg-after"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a mate with a running task and no list entry for it was restarted"
  assert_grep "outcome=held" "$dir/home/state/rollover/audit.log" "a running task with no list entry must hold the restart"
  assert_grep '2 background tasks were still running when it answered, and its pointer document has 1 entries under "## Restart list"' \
    "$dir/home/state/rollover/audit.log" "the held reason must name the shortfall"

  # The mate's Stop record from before its answer reads 0, but it is stale.
  dir=$(new_case stale-stop)
  : > "$dir/fake/stale-stop"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_no_grep '/exit' "$dir/fake/literal" "a stale Stop record let the mate be restarted"
  assert_grep "no gauge Stop record since its answer, so its background-task count is not current" \
    "$dir/home/state/rollover/audit.log" "a Stop record older than the answer must hold the restart"
  pass "the gate lets a running task ride on the restart list, refuses one with no entry, and refuses a Stop record older than the answer"
}

# A leader is a second mate whose own home may also roll its session (the home
# opts in with config/rollover-primary-leader; tests/fm-primary-control.test.sh
# covers that side). The parent's pass shares one owner at a time with it: it
# refuses while the home's own pass holds the lease or attempted within the owner
# bound, takes the lease and stamps its attempt when it rolls, and tells the home
# it is up and live for it when it judges the mate eligible.
test_a_second_mate_that_opted_in_has_one_owner_with_its_parent() {
  local dir smhome holder now out
  now=$(date +%s)
  dir=$(new_case leader-parent)
  smhome="$dir/sm1-home"
  mkdir -p "$smhome/config" "$smhome/state/rollover"
  owner_lib() { bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-rollover-owner-lib.sh"; shift; "$@"' _ "$ROOT" "$@"; }
  # A home that never opted in is unaffected by a lease or a stamp in it.
  /bin/sleep 600 & holder=$!
  owner_lib fm_owner_lease_take "$smhome" self "$holder" || fail "fixture: the lease could not be taken"
  printf 'self %s\n' "$((now - 60))" > "$smhome/state/rollover/.attempt"
  rollover "$dir" check sm1 >/dev/null || fail "a home that did not opt in must not hold its parent's pass"
  : > "$smhome/config/rollover-primary-leader"
  expect_refusal "$dir" "the second mate's own pass holds an open roll on its session (started" "a live lease of the home's own pass must hold the parent"
  : > "$dir/fake/literal"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "roll not started: the second mate's own pass holds an open roll on its session" "$dir/home/state/rollover/log" \
    "a roll started under the home's own lease must not start"
  assert_no_grep '/exit' "$dir/fake/literal" "a parent roll under the home's own lease stopped the session"
  assert_absent "$dir/home/state/rollover/sm1.attempts" "a refused roll must not spend an attempt"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  expect_refusal "$dir" "the second mate's own pass attempted a roll 1m ago, within the 1800s owner bound, so its parent waits" \
    "an attempt by the home's own pass within the bound must hold the parent"
  printf 'self %s\n' "$((now - 2000))" > "$smhome/state/rollover/.attempt"
  rollover "$dir" check sm1 >/dev/null || fail "an attempt past the owner bound must not hold the parent"
  printf 'parent %s\n' "$((now - 60))" > "$smhome/state/rollover/.attempt"
  rollover "$dir" check sm1 >/dev/null || fail "the parent's own attempt must not hold the parent"
  printf 'self %s\n' "$((now - 60))" > "$smhome/state/rollover/.attempt"
  printf 'owner-bound 30\n' > "$dir/home/config/rollover"
  rollover "$dir" check sm1 >/dev/null || fail "owner-bound must set the bound"
  rm -f "$dir/home/config/rollover" "$smhome/state/rollover/.attempt"

  # Presence: a pass that finds the mate eligible while the live switch covers it
  # marks the home, and only then; the roll itself is held off here by a held lock.
  : > "$dir/home/config/rollover-live"
  mkdir -p "$dir/home/state/rollover/.rolling"
  /bin/sleep 600 & holder=$!
  printf '%s\n' "$holder" > "$dir/home/state/rollover/.rolling/pid"
  rollover "$dir" tick >/dev/null
  assert_present "$smhome/state/rollover/.parent-eligible" "a live pass that finds the mate eligible must mark its home"
  assert_contains "$(rollover "$dir" check sm1)" "eligible: " "the mark must not hold the parent itself"
  rm -f "$smhome/state/rollover/.parent-eligible"
  rm -f "$dir/home/config/rollover-live"
  rollover "$dir" tick >/dev/null
  assert_absent "$smhome/state/rollover/.parent-eligible" "a dry-run pass must not tell the home its parent is live for it"
  : > "$dir/home/config/rollover-live"
  rm -f "$smhome/config/rollover-primary-leader"
  rollover "$dir" tick >/dev/null
  assert_absent "$smhome/state/rollover/.parent-eligible" "a home that did not opt in must not be written to"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  rm -rf "$dir/home/state/rollover/.rolling"
  out=
  pass "the parent's pass refuses under the home's own lease or recent attempt, and marks an opted-in home when it is live for it"
}

# The parent's own roll takes the lease and stamps its attempt, and releases the
# lease when the roll ends.
test_a_parent_roll_of_an_opted_in_leader_stamps_and_releases() {
  local dir smhome
  dir=$(new_case leader-roll)
  smhome="$dir/sm1-home"
  mkdir -p "$smhome/config"
  printf '/config/\n' >> "$(git -C "$smhome" rev-parse --git-path info/exclude)"
  : > "$smhome/config/rollover-primary-leader"
  printf 'sm1\n' > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "outcome=restarted verify=pass" "$dir/home/state/rollover/audit.log" "the parent's roll must restart the leader"
  assert_contains "$(cat "$smhome/state/rollover/.attempt")" "parent " "the roll must stamp its attempt for the home's own pass"
  assert_absent "$smhome/state/rollover/.lease" "the lease must be released when the roll ends"
  pass "a parent roll of an opted-in leader stamps its attempt and releases the lease"
}

test_live_roll_reports_a_misquoting_successor() {
  local dir
  dir=$(new_case misquote)
  : > "$dir/fake/misquote"
  : > "$dir/home/config/rollover-live"
  rollover "$dir" roll sm1 >/dev/null
  assert_grep "outcome=restarted verify=fail" "$dir/home/state/rollover/audit.log" "a misquoting successor must fail the check"
  assert_grep "it quoted captain.md as 'NOT SEEN', not '- planted captain canary 9b2c'" \
    "$dir/home/state/rollover/audit.log" "the audit must name the line the successor did not have"
  assert_grep "but the successor check failed - read the last state/rollover/audit.log record" \
    "$dir/home/state/.wake-queue" "the notice must point at the audit record"
  assert_no_grep "NOT SEEN" "$dir/home/state/.wake-queue" "the notice must not carry text the mate wrote"
  pass "a successor that cannot quote its memory is reported"
}

# --- 4. the digest's first line ---------------------------------------------------

test_digest_first_line_names_pending_handoff() {
  local dir home doc first
  dir="$TMP_ROOT/digest"
  home="$dir/home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$dir/fakebin"
  for tool in gh gh-axi tmux; do printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/$tool"; chmod +x "$dir/fakebin/$tool"; done
  doc="$home/data/handoffs/20261019T000000Z.md"
  mkdir -p "${doc%/*}"
  printf '%s\n' "$doc" > "$home/state/.pending-handoff"
  first=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-session-start.sh" 2>/dev/null | sed -n '1p')
  assert_not_contains "$first" "PENDING HANDOFF" "a marker naming a missing document must print nothing"
  printf '# Handoff\n' > "$doc"
  first=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-session-start.sh" 2>/dev/null | sed -n '1p')
  assert_equals "PENDING HANDOFF: read $doc first - the pointer document your previous session wrote before this context rollover. If it has a \"## Restart list\" heading, start again now each entry under it that gives a command; an entry marked \"not needed\" stays as it is." \
    "$first" "the digest's first line must name the pending pointer document and the restart list"
  pass "the session-start digest's first line names the pending pointer document"
}

test_eligible_baseline_and_finished_child
test_refuses_when_busy
test_refuses_when_busy_state_unknown
test_refuses_with_child_running
test_refuses_with_hold_open
test_refuses_with_pending_reply
test_refuses_under_load
test_refuses_before_min_interval_and_past_a_configured_daily_cap
test_fresh_every_is_a_valid_tunable
test_the_cache_clock_in_a_mates_verdict
test_refuses_below_threshold_and_floor
test_background_tasks_no_longer_block_eligibility
test_restart_list_entry_count
test_tick_scope_switches_and_dry_run
test_no_answer_means_no_restart
test_blocked_answer_is_held
test_dirty_home_must_be_named
test_live_roll_asks_waits_restarts_and_verifies
test_live_roll_through_the_request_commands
test_background_tasks_need_a_restart_list_at_the_gate
test_gate_lets_running_tasks_ride_on_the_list_and_needs_a_fresh_record
test_a_second_mate_that_opted_in_has_one_owner_with_its_parent
test_a_parent_roll_of_an_opted_in_leader_stamps_and_releases
test_live_roll_reports_a_misquoting_successor
test_digest_first_line_names_pending_handoff

echo "# fm-rollover.test.sh: all assertions passed"
