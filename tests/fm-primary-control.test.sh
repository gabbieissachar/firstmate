#!/usr/bin/env bash
# bin/fm-primary-control.sh and the primary's path through bin/fm-rollover.sh:
# context rollover step D, which types /clear into the captain's own session.
#
# What these pin, through the real commands (real record, endpoint-identity
# validation, busy-state records and hook, gauge reader, wake queue, Herdr
# adapter, and the shared verified submit) against a stub Herdr that models one
# Claude pane, and a stand-in Claude process that holds the home lock:
#
#   1. register binds the pane and the session from the primary's own Claude
#      identity, wiring prints valid settings, and the busy hook counts only
#      the primary's own events.
#   2. clear refuses, typing nothing, when the session is busy, when the
#      composer holds text, when the pane identity does not match, when a
#      background task runs after its answer, without the live switch (dry-run),
#      and under either off switch. Before a request, status allows a known
#      background-task count and refuses an unknown one; the request asks the
#      primary to stop its tasks and list each under "## Restart list", and the
#      gate needs a list with as many entries as the count at the request.
#   3. The governor charter's compaction checks hold the clear: a blocked
#      answer, a missing pointer document, a pointer that does not resolve, an
#      unnamed uncommitted path, a crewmate under way, and an open decision
#      (a parked captain hold does not count).
#   4. When everything holds, the live path types exactly one /clear.
#   5. Through bin/fm-rollover.sh: dry-run logs and does nothing, and a live
#      roll queues the request, waits for the primary's own answer, clears
#      once, rebinds the record to the successor session, and writes one audit
#      record and one notice.
#   6. The session-start digest's first line names the primary's pointer
#      document.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PCTL="$ROOT/bin/fm-primary-control.sh"
ROLLOVER="$ROOT/bin/fm-rollover.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-primary-control)
# A Herdr session name no real server can hold.
HSESSION="fm-test-primary-$$"
SID='primary-session-1'

PRIMARY_PIDS=''
stop_primaries() {
  local pid
  for pid in $PRIMARY_PIDS; do kill "$pid" 2>/dev/null || true; done
}
trap 'stop_primaries; fm_test_cleanup' EXIT

# The stub Herdr. It models one pane holding a Claude agent: its registration,
# process info, screen, and composer come from files in FM_FAKE_DIR, typed text
# lands in the composer and in `typed`, and Enter on a composer holding /clear
# empties it, appends to `clears`, and, when `successor-sid` exists, writes that
# id to the home's state/.lock-session the way the successor's session start
# re-keys the lock.
make_herdr() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --session) shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
screen() {
  if [ -f "$D/busy-footer" ]; then printf '  ✻ Thinking… (12s · esc to interrupt)\n\n'; fi
  printf '  ╭──────────────────────────────────╮\n'
  printf '  │ ❯ %-31s│\n' "$(cat "$D/composer" 2>/dev/null)"
  printf '  ╰──────────────────────────────────╯\n'
}
case "${1:-} ${2:-}" in
  'status --json') printf '{"server":{"running":true}}\n' ;;
  'pane get')
    if [ -f "$D/pane-gone" ]; then printf '{"error":{"code":"pane_not_found"}}\n'; exit 1; fi
    printf '{"result":{"pane":{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1"}}}\n' "$3" ;;
  'agent get')
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s","pane_id":"%s","agent_session":{"kind":"id","value":"%s"}}}}\n' \
      "$(cat "$D/agent")" "$(cat "$D/agent-status")" "$3" "$(cat "$D/agent-session")" ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude","argv":["claude"]}]}}}\n' \
      "$4" "$(cat "$D/shell-pid")" "$(cat "$D/agent-pid")" ;;
  'pane read') screen ;;
  'pane send-text')
    printf '%s\n' "$4" >> "$D/typed"
    printf '%s' "$4" > "$D/composer" ;;
  'pane send-keys')
    printf '%s\n' "$4" >> "$D/keys"
    case "$4" in
      enter)
        if [ "$(cat "$D/composer" 2>/dev/null)" = /clear ]; then
          : > "$D/composer"
          printf 'clear\n' >> "$D/clears"
          if [ -f "$D/successor-sid" ]; then cat "$D/successor-sid" > "$(cat "$D/home")/state/.lock-session"; fi
        fi ;;
      ctrl+u) : > "$D/composer" ;;
    esac ;;
  *) printf '{"error":{"code":"unsupported"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  ''|*[!0-9.]*) ;;
  *) /bin/sleep 0.02 ;;
esac
exit 0
SH
  chmod +x "$fb/sleep"
}

# start_primary <case-dir>: the stand-in for the captain's Claude session, a
# process whose argv[0] is claude and whose parent is this test shell, which
# plays the pane's shell. It runs the scripts in_primary queues, so a command
# it runs has a Claude process holding the home lock in its ancestry.
start_primary() {  # <case-dir>
  local d=$1/fake
  ( exec -a claude bash -c '
      export CLAUDE_PID=$$
      while [ ! -f "$1/stop-primary" ]; do
        if [ -f "$1/run.sh" ]; then
          mv "$1/run.sh" "$1/run.now"
          bash "$1/run.now" > "$1/run.out" 2>&1
          echo $? > "$1/run.rc"
        fi
        /bin/sleep 0.05
      done' _ "$d" ) &
  PRIMARY_PID=$!
  PRIMARY_PIDS="$PRIMARY_PIDS $PRIMARY_PID"
  printf '%s' "$PRIMARY_PID" > "$d/agent-pid"
  printf '%s' "$$" > "$d/shell-pid"
  printf '%s\n' "$PRIMARY_PID" > "$1/home/state/.lock"
}

# in_primary <case-dir> <script>: run <script> inside the stand-in session.
in_primary() {
  local d=$1/fake i=0
  rm -f "$d/run.rc" "$d/run.out"
  printf '%s\n' "$2" > "$d/run.tmp" && mv "$d/run.tmp" "$d/run.sh"
  while [ ! -f "$d/run.rc" ]; do
    /bin/sleep 0.05
    i=$((i + 1))
    [ "$i" -lt 1200 ] || { echo "the stand-in session never ran the command"; return 99; }
  done
  cat "$d/run.out"
  return "$(cat "$d/run.rc")"
}

# The environment every command sees: the stub Herdr, and none of the calling
# session's own Claude, tmux, or Herdr identity.
case_env() {  # <case-dir> -> prints env assignments for `env`
  printf '%s\n' "PATH=$1/fakebin:$PATH" "FM_HOME=$1/home" "FM_FAKE_DIR=$1/fake" \
    "FM_BACKEND_HERDR_BIN=$1/fakebin/herdr" "FM_PRIMARY_CONTROL_POLL=0.01" "FM_PRIMARY_CONTROL_SETTLE=0.01" \
    "FM_ROLLOVER_TEST_LOAD=${FM_ROLLOVER_TEST_LOAD:-0.5}" "FM_TEST_SEAM=1" "FM_ROLLOVER_POLL=1" \
    "FM_ROLLOVER_IDLE_WAIT=${FM_TEST_IDLE_WAIT:-60}" "FM_ROLLOVER_VERIFY_WAIT=60" \
    "FM_ROLLOVER_PRIMARY_ANSWER_WAIT=${FM_TEST_ANSWER_WAIT:-60}"
}

run() {  # <case-dir> <command> <args...>
  local dir=$1
  shift
  local -a envs=()
  local line
  while IFS= read -r line; do envs+=("$line"); done < <(case_env "$dir")
  env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PROJECT_DIR -u TMUX -u TMUX_PANE \
    -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    "${envs[@]}" "$@" 2>&1
}

pc() { local dir=$1; shift; run "$dir" "$PCTL" "$@"; }

# The script in_primary runs for one command: the stand-in's own Claude and
# Herdr identity, as a real session in a Herdr pane would carry.
primary_cmd() {  # <case-dir> <args...>
  local dir=$1 line
  shift
  while IFS= read -r line; do
    printf 'export %s=%q\n' "${line%%=*}" "${line#*=}"
  done < <(case_env "$dir")
  printf '%s\n' "unset TMUX TMUX_PANE CLAUDE_PROJECT_DIR"
  printf '%s\n' "export HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_SESSION=$HSESSION HERDR_WORKSPACE_ID=w1 HERDR_TAB_ID=w1:t1"
  printf '%s\n' "export CLAUDE_CODE_SESSION_ID=$SID"
  printf '%q ' "$@"
  printf '\n'
}

set_gauge() {  # <case-dir> <percent> <tokens> <background-tasks> [stop-ts-offset]
  local ctx="$1/home/state/ctx" now
  now=$(date +%s)
  mkdir -p "$ctx"
  printf '{"v":1,"source":"statusline","session_id":"%s","percent":%s,"window":1000000,"input_tokens":%s,"ts":%s}\n' \
    "$SID" "$2" "$3" "$now" > "$ctx/$SID.json"
  printf '{"v":1,"source":"stop","session_id":"%s","input_tokens":%s,"background_tasks":%s,"ts":%s}\n' \
    "$SID" "$3" "$4" "$((now + ${5:-0}))" > "$ctx/$SID.stop.json"
}

# new_case <name>: sets DIR to a home whose primary is registered, idle on its
# own hook, with an empty composer, 40% of a 1M window, no background task, a
# clean worktree, and nothing in flight.
new_case() {
  # The previous case's stand-in session has nothing left to do.
  [ -z "${DIR:-}" ] || : > "$DIR/fake/stop-primary"
  DIR="$TMP_ROOT/$1"
  mkdir -p "$DIR/home/state" "$DIR/home/data" "$DIR/home/config" "$DIR/fake" "$DIR/handoffs"
  make_herdr "$DIR"
  fm_git_init_commit "$DIR/ws" >/dev/null
  printf 'claude' > "$DIR/fake/agent"
  printf 'idle' > "$DIR/fake/agent-status"
  printf '%s' "$SID" > "$DIR/fake/agent-session"
  printf '%s' "$DIR/home" > "$DIR/fake/home"
  : > "$DIR/fake/composer"
  printf '%s\n' "$SID" > "$DIR/home/state/.lock-session"
  start_primary "$DIR"
  out=$(in_primary "$DIR" "$(primary_cmd "$DIR" "$PCTL" register --worktree "$DIR/ws")") \
    || fail "fixture: register failed"$'\n'"$out"
  hook "$DIR" idle stop "$SID"
  set_gauge "$DIR" 40 400000 0
}

hook() {  # <case-dir> <busy|idle> <event> <session-id>
  printf '{"session_id":"%s"}' "$4" | run "$1" "$PCTL" hook "$2" "$3" >/dev/null
}

# ready_request <case-dir>: an open request, its pointer document, and the
# primary's own done answer, with a gauge Stop record after it.
ready_request() {
  local out
  CORR=preq0001
  HANDOFF="$1/handoffs/firstmate-rollover-test.md"
  out=$(pc "$1" request --corr "$CORR" --handoff "$HANDOFF" --percent 40) || fail "fixture: request failed"$'\n'"$out"
  printf '# Handoff\n\nNext step: keep going. State lives in %s.\n' "$1/home/state" > "$HANDOFF"
  out=$(in_primary "$1" "$(primary_cmd "$1" "$PCTL" answer "$CORR" 'done')") || fail "fixture: answer failed"$'\n'"$out"
  set_gauge "$1" 40 400000 0 5
}

clears() { grep -c . "$1/fake/clears" 2>/dev/null || echo 0; }
typed() { cat "$1/fake/typed" 2>/dev/null; }

expect_clear() {  # <case-dir> <code> <needle> <label> [extra clear args...]
  local dir=$1 code=$2 needle=$3 label=$4 out rc
  shift 4
  out=$(pc "$dir" clear --corr "$CORR" --handoff "$HANDOFF" "$@"); rc=$?
  expect_code "$code" "$rc" "$label"$'\n'"$out"
  assert_contains "$out" "$needle" "$label"
}

# --- 1. register, wiring, hook ------------------------------------------------

test_register_wiring_and_hook() {
  local rec out
  new_case register
  rec="$DIR/home/state/.primary-control"
  assert_grep "window=$HSESSION:w1:p1" "$rec" "the record must name the primary's Herdr pane"
  assert_grep "session_id=$SID" "$rec" "the record must name the primary's session"
  assert_grep "lock_pid=$PRIMARY_PID" "$rec" "the record must name the lock-owning process"
  assert_grep "pane_proof=process" "$rec" "the process proof must bind the session to the pane"
  out=$(pc "$DIR" status); expect_code 0 $? "a registered idle primary must read ready"$'\n'"$out"

  out=$(pc "$DIR" wiring) || fail "wiring failed"
  printf '%s' "$out" | jq -e '.hooks.UserPromptSubmit[0].hooks[0].command | test("hook busy user-prompt-submit")' >/dev/null \
    || fail "wiring must carry the busy hook"$'\n'"$out"
  printf '%s' "$out" | jq -e '.hooks.SessionStart[0].hooks[0].command | test("fm-sessionstart-run.sh")' >/dev/null \
    || fail "wiring must carry the session-start entry"
  printf '%s' "$out" | jq -e '.statusLine.command | test("fm-ctx-gauge.sh. statusline")' >/dev/null \
    || fail "wiring must carry the gauge status line"

  hook "$DIR" busy user-prompt-submit other-session
  out=$(pc "$DIR" status); expect_code 0 $? "another session's hook must not move the primary's busy-state"$'\n'"$out"
  hook "$DIR" busy user-prompt-submit "$SID"
  out=$(pc "$DIR" status); expect_code 3 $? "the primary's own hook must mark it busy"$'\n'"$out"
  assert_contains "$out" "busy-state is 'busy claude-hook'" "a busy primary must say why"

  out=$(run "$DIR" "$PCTL" register); expect_code 1 $? "register outside the primary's session must refuse"
  assert_contains "$out" "from the primary's own Claude session" "register must name why it refused"
  pass "register binds the pane and session, wiring is valid, and the hook counts only the primary's events"
}

# --- 2. refusals that type nothing -------------------------------------------

test_refuses_busy_composer_and_background() {
  new_case quiet
  ready_request "$DIR"
  hook "$DIR" busy user-prompt-submit "$SID"
  : > "$DIR/home/config/rollover-primary-live"
  expect_clear "$DIR" 3 "busy-state is 'busy claude-hook'" "a busy primary must not be cleared"
  hook "$DIR" idle stop "$SID"
  printf 'working' > "$DIR/fake/agent-status"
  expect_clear "$DIR" 3 "Herdr reports its agent status as 'working'" "a working pane must not be cleared"
  printf 'idle' > "$DIR/fake/agent-status"
  : > "$DIR/fake/busy-footer"
  expect_clear "$DIR" 3 "Claude's busy footer" "a pane rendering Claude's busy footer must not be cleared"
  rm -f "$DIR/fake/busy-footer"

  printf 'half a thought' > "$DIR/fake/composer"
  expect_clear "$DIR" 3 "its composer holds pending text" "a composer holding text must not be cleared"
  : > "$DIR/fake/composer"

  set_gauge "$DIR" 40 400000 1 5
  expect_clear "$DIR" 1 '1 background tasks were still running when it answered, and its pointer document has 0 entries under "## Restart list"' \
    "a primary with a running task and no restart-list entry for it must not be cleared"
  set_gauge "$DIR" 40 400000 0 5

  printf '1\t1\tcheck\tk\tsome wake\n' > "$DIR/home/state/.wake-queue"
  expect_clear "$DIR" 3 "wakes wait in its wake queue" "a queued wake must hold the clear"
  rm -f "$DIR/home/state/.wake-queue"

  [ -z "$(typed "$DIR")" ] || fail "a refused clear typed: $(typed "$DIR")"
  assert_equals 0 "$(clears "$DIR")" "a refused clear must clear nothing"
  pass "refuses when busy, when the composer holds text, with a background task, and with a queued wake"
}

# Before a request, a known background-task count of any size is allowed, since
# the request asks the primary to stop those tasks; an unknown count is not.
test_status_allows_background_tasks() {
  local out
  new_case bgstatus
  set_gauge "$DIR" 40 400000 2
  out=$(pc "$DIR" status); expect_code 0 $? "a known background-task count must not stop status"$'\n'"$out"
  assert_contains "$out" "ready: " "status must read ready with background tasks running"
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 0 $? "check --primary must be eligible with background tasks"$'\n'"$out"
  assert_contains "$out" 'it has 2 background tasks it would be asked to stop or list under "## Restart list"' \
    "the verdict must say how many tasks it would be asked to stop"
  rm -f "$DIR/home/state/ctx/$SID.stop.json"
  out=$(pc "$DIR" status); expect_code 3 $? "an unknown count must not read ready"$'\n'"$out"
  assert_contains "$out" "background-task count is unknown" "status must say the count is unknown"
  pass "status allows a known background-task count and refuses an unknown one"
}

# A primary that had background tasks as the request went out owes a restart
# list in its pointer document with at least that many entries; the count is
# structural only.
test_restart_list_holds_the_clear() {
  local out
  new_case restart
  : > "$DIR/home/config/rollover-primary-live"
  set_gauge "$DIR" 40 400000 2
  CORR=preq0002
  HANDOFF="$DIR/handoffs/firstmate-rollover-restart.md"
  out=$(pc "$DIR" request --corr "$CORR" --handoff "$HANDOFF" --percent 40) || fail "fixture: request failed"$'\n'"$out"
  assert_grep "bg=2" "$DIR/home/state/rollover/.primary.request" "the request must record the background-task count"
  assert_grep 'Under a heading "## Restart list" in that document, list every background task and monitor you started' \
    "$DIR/home/state/rollover/primary-request.md" "the request must ask for the restart list"
  assert_grep "Your context gauge shows 2 running, so list at least 2 entries." "$DIR/home/state/rollover/primary-request.md" \
    "the request must name the count"
  assert_grep "3. Stop the background tasks and monitors you can stop without losing work (any still running when you answer ends with the clear, so it must be on the restart list)" \
    "$DIR/home/state/rollover/primary-request.md" "the request must tell the primary to stop what it can and list the rest"
  printf '# Handoff\n\nNext step: keep going.\n' > "$HANDOFF"
  in_primary "$DIR" "$(primary_cmd "$DIR" "$PCTL" answer "$CORR" 'done')" >/dev/null || fail "fixture: answer failed"
  set_gauge "$DIR" 40 400000 0 5
  expect_clear "$DIR" 1 'its pointer document has 0 entries under "## Restart list", but the session had 2 background tasks when it was asked' \
    "a pointer document with no restart list must hold the clear"
  printf '\n## Restart list\n\n- start the CI watch: watch-ci --pr 7\n' >> "$HANDOFF"
  expect_clear "$DIR" 1 "has 1 entries under" "a restart list shorter than the count must hold the clear"
  printf -- '- not needed: finished with its own run\n' >> "$HANDOFF"
  expect_clear "$DIR" 0 "cleared: typed /clear" "a restart list with as many entries as tasks must let the clear through"
  pass "a primary that had background tasks owes a restart list with at least that many entries"
}

# A task still running when the primary answers ends with the clear, so the gate
# lets it through when the restart list has an entry for it, whatever the count
# was when the request went out.
test_a_running_task_rides_on_the_restart_list() {
  local out
  new_case ride
  : > "$DIR/home/config/rollover-primary-live"
  ready_request "$DIR"
  set_gauge "$DIR" 40 400000 1 5
  expect_clear "$DIR" 1 "1 background tasks were still running when it answered" "no entry for the running task must hold the clear"
  printf '\n## Restart list\n\n- start the CI watch: watch-ci --pr 7\n' >> "$HANDOFF"
  expect_clear "$DIR" 0 "cleared: typed /clear" "an entry for the running task must let the clear through"
  # An unknown count after the answer is still refused.
  new_case ride-unknown
  : > "$DIR/home/config/rollover-primary-live"
  ready_request "$DIR"
  jq -c 'del(.background_tasks)' "$DIR/home/state/ctx/$SID.stop.json" > "$DIR/rec.tmp" && mv "$DIR/rec.tmp" "$DIR/home/state/ctx/$SID.stop.json"
  expect_clear "$DIR" 3 "background-task count is unknown" "an unknown count after the answer must hold the clear"
  out=
  pass "a task still running when the primary answers rides on the restart list, and an unknown count holds the clear"
}

test_refuses_wrong_identity() {
  local stranger
  new_case identity
  ready_request "$DIR"
  : > "$DIR/home/config/rollover-primary-live"
  /bin/sleep 300 &
  stranger=$!
  PRIMARY_PIDS="$PRIMARY_PIDS $stranger"
  printf '%s' "$stranger" > "$DIR/fake/shell-pid"
  printf 'someone-else' > "$DIR/fake/agent-session"
  expect_clear "$DIR" 1 "cannot be proven to live in pane $HSESSION:w1:p1" "a pane that does not hold the primary must not be cleared"
  printf '%s' "$SID" > "$DIR/fake/agent-session"
  expect_clear "$DIR" 0 "cleared" "Herdr's registration of the session is the other pane proof"
  rm -f "$DIR/fake/clears" "$DIR/fake/typed"
  printf '%s' "$$" > "$DIR/fake/shell-pid"

  printf 'codex' > "$DIR/fake/agent"
  expect_clear "$DIR" 1 "Herdr reports agent 'codex'" "a pane holding another agent must not be cleared"
  printf 'claude' > "$DIR/fake/agent"

  printf 'a-new-session\n' > "$DIR/home/state/.lock-session"
  expect_clear "$DIR" 1 "its session changed since it registered" "a session the record does not name must not be cleared"
  printf '%s\n' "$SID" > "$DIR/home/state/.lock-session"

  printf '%s\n' "$stranger" > "$DIR/home/state/.lock"
  expect_clear "$DIR" 1 "not the registered $PRIMARY_PID" "a lock held by another process must refuse"
  printf '%s\n' "$PRIMARY_PID" > "$DIR/home/state/.lock"

  sed -i.bak 's/^herdr_pane_id=.*/herdr_pane_id=w9:p9/' "$DIR/home/state/.primary-control"
  expect_clear "$DIR" 1 "fails the endpoint-identity check" "a record whose pane fields disagree must refuse"
  mv "$DIR/home/state/.primary-control.bak" "$DIR/home/state/.primary-control"

  [ -z "$(typed "$DIR")" ] || fail "an identity refusal typed: $(typed "$DIR")"
  pass "refuses when the pane, the agent, the session, the lock, or the record do not match"
}

test_dry_run_and_off_switches() {
  local out
  new_case switches
  ready_request "$DIR"
  expect_clear "$DIR" 1 "dry-run: config/rollover-primary-live is absent" "without the live switch a clear must refuse"
  expect_clear "$DIR" 0 "dry-run: would type /clear" "a dry-run clear reports what it would do" --dry-run
  : > "$DIR/home/config/rollover-primary-live"
  : > "$DIR/home/config/rollover-primary-off"
  expect_clear "$DIR" 1 "config/rollover-primary-off is present" "the primary off switch must refuse"
  expect_clear "$DIR" 1 "config/rollover-primary-off is present" "the off switch wins over a dry-run too" --dry-run
  rm -f "$DIR/home/config/rollover-primary-off"
  : > "$DIR/home/config/rollover-off"
  expect_clear "$DIR" 1 "config/rollover-off is present" "the home off switch must refuse"
  rm -f "$DIR/home/config/rollover-off"
  [ -z "$(typed "$DIR")" ] || fail "a dry-run or switched-off clear typed: $(typed "$DIR")"
  pass "refuses without the live switch, types nothing in dry-run, and honors both off switches"
}

# --- 3. the governor charter's compaction checks ------------------------------

test_compaction_checks_hold_the_clear() {
  local out
  new_case charter
  ready_request "$DIR"
  : > "$DIR/home/config/rollover-primary-live"

  in_primary "$DIR" "$(primary_cmd "$DIR" "$PCTL" answer "$CORR" blocked "the captain call about X")" >/dev/null
  expect_clear "$DIR" 1 "it answered blocked: the captain call about X" "a blocked answer must hold the clear"
  in_primary "$DIR" "$(primary_cmd "$DIR" "$PCTL" answer "$CORR" 'done')" >/dev/null
  set_gauge "$DIR" 40 400000 0 5

  mv "$HANDOFF" "$HANDOFF.away"
  expect_clear "$DIR" 1 "wrote no pointer document" "a missing pointer document must hold the clear"
  mv "$HANDOFF.away" "$HANDOFF"

  printf 'See /no/such/place/at-all and %s.\n' "$DIR/ws" >> "$HANDOFF"
  expect_clear "$DIR" 1 "1 absolute path(s) its pointer document names do not exist" "a pointer that does not resolve must hold the clear"
  out=$(pc "$DIR" gate --corr "$CORR" --handoff "$HANDOFF")
  assert_not_contains "$out" "/no/such/place" "a refusal must never print the document's content"
  printf '# Handoff\n\nNext step: keep going.\n' > "$HANDOFF"

  printf 'draft\n' > "$DIR/ws/notes.txt"
  expect_clear "$DIR" 1 "does not name the uncommitted path notes.txt" "an unnamed uncommitted path must hold the clear"
  printf '\n## Uncommitted changes\n\n- notes.txt: a draft kept on purpose\n' >> "$HANDOFF"

  printf 'window=x\nkind=ship\n' > "$DIR/home/state/c1.meta"
  printf 'working: halfway\n' > "$DIR/home/state/c1.status"
  expect_clear "$DIR" 3 "its ship task c1 is still under way" "a crewmate under way must hold the clear"
  printf 'done: ready on branch\n' >> "$DIR/home/state/c1.status"

  printf 'kind=secondmate\n' > "$DIR/home/state/sm1.meta"
  printf 'needs-decision [key=captain-hold-t7-1]: captain hold t7: which plan?\n' > "$DIR/home/state/sm1.status"
  printf 'needs-decision [key=q1]: which branch should I base on?\n' >> "$DIR/home/state/sm1.status"
  expect_clear "$DIR" 3 "task sm1 has an open decision (key q1)" "an open decision must hold the clear"
  printf 'resolved [key=q1]: base on main\n' >> "$DIR/home/state/sm1.status"

  set_gauge "$DIR" 40 400000 0 -100
  expect_clear "$DIR" 3 "no gauge Stop record since its answer" "a Stop record older than the answer must hold the clear"
  set_gauge "$DIR" 40 400000 0 5

  [ -z "$(typed "$DIR")" ] || fail "a held clear typed: $(typed "$DIR")"
  # Everything holds now, with the captain hold still parked.
  expect_clear "$DIR" 0 "cleared: typed /clear" "a parked captain hold and a finished crewmate must not hold the clear"
  pass "the five compaction checks hold the clear until each one passes"
}

# --- 4. the live path ---------------------------------------------------------

test_live_clear_types_exactly_one_clear() {
  new_case live
  ready_request "$DIR"
  : > "$DIR/home/config/rollover-primary-live"
  expect_clear "$DIR" 0 "cleared: typed /clear into pane $HSESSION:w1:p1" "the live path must clear when everything holds"
  assert_equals "/clear" "$(typed "$DIR")" "exactly one /clear must be typed, and nothing else"
  assert_equals 1 "$(clears "$DIR")" "exactly one clear must land"
  assert_equals enter "$(cat "$DIR/fake/keys")" "the submit must be one Enter"
  pass "the live path types exactly one /clear when everything holds"
}

# --- 5. through the rollover check --------------------------------------------

test_rollover_dry_run_and_unregistered() {
  local log out
  new_case rolldry
  run "$DIR" "$ROLLOVER" tick >/dev/null
  log="$DIR/home/state/rollover/log"
  assert_grep "primary dry-run: would roll: context 40%" "$log" "an eligible primary must be logged in dry-run"
  assert_absent "$DIR/home/state/.wake-queue" "dry-run queued a request"
  assert_absent "$DIR/home/state/rollover/primary.attempts" "dry-run recorded an attempt"
  assert_absent "$DIR/home/state/.pending-handoff" "dry-run wrote a pending-handoff marker"
  [ -z "$(typed "$DIR")" ] || fail "dry-run typed: $(typed "$DIR")"
  out=$(run "$DIR" "$ROLLOVER" check --primary)
  assert_contains "$out" "dry-run: config/rollover-primary-live is absent" "check must say the primary would not roll"

  : > "$DIR/home/config/rollover-live"
  run "$DIR" "$ROLLOVER" tick >/dev/null
  assert_absent "$DIR/home/state/.wake-queue" "config/rollover-live must not cover the primary"

  : > "$DIR/home/config/rollover-primary-off"
  run "$DIR" "$ROLLOVER" tick >/dev/null
  assert_grep "primary off: config/rollover-primary-off is present" "$log" "the primary off switch must be logged"
  rm -f "$DIR/home/config/rollover-primary-off" "$DIR/home/config/rollover-live"

  rm -f "$DIR/home/state/.primary-control"
  run "$DIR" "$ROLLOVER" tick >/dev/null
  assert_grep "primary skip: the primary is not registered for rollover" "$log" "an unregistered primary must be skipped by name"
  pass "the rollover pass logs the primary in dry-run, skips it unregistered, and sends nothing"
}

# The stand-in session's side of a live roll: it reads the queued request,
# writes its pointer document, answers from its own session, acknowledges the
# wake, and ends its turn (the gauge Stop record).
answer_request() {  # <case-dir>
  local dir=$1 req i=0 corr handoff
  req="$dir/home/state/rollover/.primary.request"
  while ! grep -q '^handoff=' "$req" 2>/dev/null; do
    /bin/sleep 0.1
    i=$((i + 1))
    [ "$i" -lt 600 ] || return 1
  done
  /bin/sleep 0.3
  corr=$(sed -n 's/^corr=//p' "$req")
  handoff=$(sed -n 's/^handoff=//p' "$req")
  printf '# Handoff\n\nNext step: carry on from the backlog.\n' > "$handoff"
  in_primary "$dir" "$(primary_cmd "$dir" "$PCTL" answer "$corr" 'done')" > "$dir/fake/answer.out" 2>&1
  : > "$dir/home/state/.wake-queue"
  set_gauge "$dir" 40 400000 0 1
}

test_live_roll_asks_clears_and_rebinds() {
  local i=0 audit answerer
  new_case roll
  printf '%s\n' "$DIR/handoffs" > "$DIR/home/config/rollover-primary-handoff-dir"
  : > "$DIR/home/config/rollover-primary-live"
  printf 'successor-session-2\n' > "$DIR/fake/successor-sid"
  answer_request "$DIR" &
  answerer=$!
  run "$DIR" "$ROLLOVER" tick >/dev/null
  audit="$DIR/home/state/rollover/audit.log"
  # The notice follows the audit record, and the roll lock goes when it exits.
  while [ ! -s "$audit" ] || [ -d "$DIR/home/state/rollover/.rolling" ]; do
    /bin/sleep 0.2
    i=$((i + 1))
    [ "$i" -lt 900 ] || fail "the live roll never finished"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
  done
  wait "$answerer"
  assert_grep "outcome=cleared verify=pass" "$audit" "the roll must clear and confirm its successor"$'\n'"$(cat "$audit")"
  assert_grep "new_session=successor-session-2" "$audit" "the audit must name the successor session"
  assert_equals "/clear" "$(typed "$DIR")" "a live roll must type exactly one /clear, and nothing else"
  assert_equals 1 "$(clears "$DIR")" "a live roll must clear exactly once"
  assert_grep "session_id=successor-session-2" "$DIR/home/state/.primary-control" "the record must be rebound to the successor"
  assert_absent "$DIR/home/state/.pending-handoff" "a confirmed successor must leave no marker"
  assert_grep "queued for its pointer document at $DIR/handoffs/firstmate-rollover-" "$DIR/home/state/rollover/log" \
    "the roll must log its request and the configured pointer-document directory"
  assert_grep "firstmate will type /clear into this pane once you answer" "$DIR/home/state/rollover/primary-request.md" \
    "the request text must say the clear waits for the answer"
  assert_grep "Run the whole /stow skill" "$DIR/home/state/rollover/primary-request.md" "the request must ask for the whole stow"
  assert_grep "Leave the heading out if you started none." "$DIR/home/state/rollover/primary-request.md" \
    "a request with no background task must say the restart-list heading is optional"
  assert_grep "bg=0" "$DIR/home/state/rollover/.primary.request" "the request must record that no background task ran"
  assert_grep "rollover primary cleared at 40% of its context" "$DIR/home/state/.wake-queue" "one notice must be queued for the captain"
  assert_equals 1 "$(grep -c . "$DIR/home/state/rollover/primary.attempts")" "the roll must record one attempt"
  assert_contains "$(cat "$DIR/fake/answer.out")" "answered done" "the primary's own answer must be accepted"
  pass "a live roll asks through the wake queue, waits for the answer, clears once, and rebinds the record"
}

# --- 6. the successor's digest ------------------------------------------------

test_digest_names_the_primary_pointer_document() {
  local dir home doc first
  dir="$TMP_ROOT/digest"
  home="$dir/home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$dir/fakebin" "$dir/personal"
  for tool in gh gh-axi tmux; do printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/$tool"; chmod +x "$dir/fakebin/$tool"; done
  doc="$dir/personal/firstmate-rollover-20261019T000000Z.md"
  printf '# Handoff\n' > "$doc"
  printf '%s\nsession=%s\n' "$doc" "$SID" > "$home/state/.pending-handoff"
  first=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-session-start.sh" 2>/dev/null | sed -n '1p')
  assert_equals "PENDING HANDOFF: read $doc first - the pointer document your previous session wrote before this context rollover. If it has a \"## Restart list\" heading, start every entry under it again now." \
    "$first" "the successor's first digest line must name the primary's pointer document"
  pass "the session-start digest's first line names the primary's pointer document"
}

test_register_wiring_and_hook
test_refuses_busy_composer_and_background
test_status_allows_background_tasks
test_restart_list_holds_the_clear
test_a_running_task_rides_on_the_restart_list
test_refuses_wrong_identity
test_dry_run_and_off_switches
test_compaction_checks_hold_the_clear
test_live_clear_types_exactly_one_clear
test_rollover_dry_run_and_unregistered
test_live_roll_asks_clears_and_rebinds
test_digest_names_the_primary_pointer_document

echo "# fm-primary-control.test.sh: all assertions passed"
