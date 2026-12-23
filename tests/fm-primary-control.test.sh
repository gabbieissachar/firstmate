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
#      primary to stop nothing and list each task under "## Restart list", and
#      the gate needs a list with as many entries as the count at the request.
#   3. The governor charter's compaction checks hold the clear: a blocked
#      answer, a missing pointer document, a pointer that does not resolve, an
#      unnamed uncommitted path, a crewmate under way, and an open decision
#      (a parked captain hold does not count).
#   4. When everything holds, the live path types exactly one /clear.
#   5. Through bin/fm-rollover.sh: dry-run logs and does nothing, and a live
#      roll queues the request, waits for the primary's own answer, clears
#      once, rebinds the record to the successor session, and writes one audit
#      record and one notice. On top of the queued request the roll types one
#      line into an idle pane (bin/fm-roll-route-lib.sh); any skip leaves the
#      queued request as the only delivery.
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
# re-keys the lock. Enter on the roll's wake-up line submits it. The stub Claude
# beside it lists no session unless a case writes `claude-listing`, so no case
# reads this machine's own sessions.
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
  'pane list')
    printf '{"result":{"panes":[{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1","agent":"%s","agent_status":"%s","agent_session":{"kind":"id","value":"%s"}}]}}\n' \
      "$(cat "$D/agent")" "$(cat "$D/agent-status")" "$(cat "$D/agent-session")" ;;
  'pane layout')
    printf '{"result":{"layout":{"panes":[{"pane_id":"w1:p1","rect":{"width":120,"height":40}}]}}}\n' ;;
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
        elif [ "$(head -c 1 "$D/composer" 2>/dev/null)" = : ]; then
          : > "$D/composer"
        fi ;;
      ctrl+u) : > "$D/composer" ;;
    esac ;;
  *) printf '{"error":{"code":"unsupported"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  cat > "$fb/claude" <<'SH'
#!/usr/bin/env bash
cat "$FM_FAKE_DIR/claude-listing" 2>/dev/null || printf '[]\n'
SH
  chmod +x "$fb/claude"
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
    "FM_ROLLOVER_PRIMARY_ANSWER_WAIT=${FM_TEST_ANSWER_WAIT:-60}" "FM_WHO_CLAUDE_CONFIG_DIRS=$1/claude-config"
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

GAUGE_CTX=''
set_gauge() {  # <case-dir> <percent> <tokens> <background-tasks> [stop-ts-offset]
  local ctx="${GAUGE_CTX:-$1/home/state/ctx}" now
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
new_case() {  # <name> [leader]
  # The previous case's stand-in session has nothing left to do.
  [ -z "${DIR:-}" ] || : > "$DIR/fake/stop-primary"
  DIR="$TMP_ROOT/$1"
  GAUGE_CTX=''
  mkdir -p "$DIR/home/state" "$DIR/home/data" "$DIR/home/config" "$DIR/fake" "$DIR/handoffs"
  if [ "${2:-}" = leader ]; then
    # A leader: a secondmate home that opted in to its own pass, whose parent's
    # state directory holds its gauge records (the settings file its parent
    # launched it with writes them there).
    make_leader_home "$DIR"
  fi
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

make_leader_home() {  # <case-dir>
  mkdir -p "$1/parent/state/ctx" "$1/parent/config" "$1/parent/data"
  printf 'leader-sm\n' > "$1/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$1/parent" > "$1/home/.fm-secondmate-parent"
  : > "$1/home/config/rollover-primary-leader"
  GAUGE_CTX="$1/parent/state/ctx"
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
  assert_contains "$out" 'it has 2 background tasks it would be asked to list under "## Restart list" (the clear leaves them running)' \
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
  assert_grep 'Under a heading "## Restart list" in that document, list every one still running, those started since your last turn ended included, one entry per line, as "not needed: survives the clear - <what it is for>".' \
    "$DIR/home/state/rollover/primary-request.md" "the request must ask for the restart list"
  assert_grep "Your context gauge shows 2 running, so list at least 2 entries." "$DIR/home/state/rollover/primary-request.md" \
    "the request must name the count"
  assert_grep "Stop no background task, monitor or cron job: they keep running through the clear." \
    "$DIR/home/state/rollover/primary-request.md" "the request must not ask the primary to stop anything"
  assert_no_grep "Stop the background tasks and monitors you can stop" "$DIR/home/state/rollover/primary-request.md" \
    "a session cleared in place keeps its background jobs"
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

# A task still running when the primary answers needs its restart-list entry: the
# gate lets it through when the list has one, whatever the count was when the
# request went out.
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

# The same live roll with a stand-in that does only what the queued request
# says: it runs the request's facts command, writes the document, and runs its
# finish command, with one background task left running through the clear.
follow_request() {  # <case-dir>
  local dir=$1 req i=0 handoff facts finish
  req="$dir/home/state/rollover/.primary.request"
  while ! grep -q '^handoff=' "$req" 2>/dev/null; do
    /bin/sleep 0.1
    i=$((i + 1))
    [ "$i" -lt 600 ] || return 1
  done
  /bin/sleep 0.3
  handoff=$(sed -n 's/^handoff=//p' "$req")
  facts=$(sed -n 's/^1\. Run this once: //p' "$dir/home/state/rollover/primary-request.md")
  finish=$(sed -n 's/^5\. Finish with this command[^:]*: //p' "$dir/home/state/rollover/primary-request.md")
  in_primary "$dir" "$(primary_cmd "$dir" bash -c "$facts")" > "$dir/fake/facts.out" 2>&1
  printf '# Handoff\n\nNext step: carry on.\n\n## Restart list\n\n- not needed: survives the clear - the CI watch\n' > "$handoff"
  in_primary "$dir" "$(primary_cmd "$dir" bash -c "$finish")" > "$dir/fake/finish.out" 2>&1
  : > "$dir/home/state/.wake-queue"
  set_gauge "$dir" 40 400000 1 1
}

test_live_roll_through_the_request_commands() {
  local i=0 audit answerer
  new_case commands
  : > "$DIR/home/config/rollover-primary-live"
  set_gauge "$DIR" 40 400000 1
  printf 'successor-session-2\n' > "$DIR/fake/successor-sid"
  follow_request "$DIR" &
  answerer=$!
  run "$DIR" "$ROLLOVER" tick >/dev/null
  audit="$DIR/home/state/rollover/audit.log"
  while [ ! -s "$audit" ] || [ -d "$DIR/home/state/rollover/.rolling" ]; do
    /bin/sleep 0.2
    i=$((i + 1))
    [ "$i" -lt 900 ] || fail "the live roll never finished"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
  done
  wait "$answerer"
  assert_grep "(primary, read " "$DIR/fake/facts.out" "the facts command must read the primary's own request: $(cat "$DIR/fake/facts.out")"
  assert_grep "note case: full (1 background tasks, " "$DIR/fake/facts.out" "a running task must make the case full"
  assert_grep "answered done to rollover request" "$DIR/fake/finish.out" \
    "the finish command must record the answer: $(cat "$DIR/fake/finish.out")"
  assert_grep "outcome=cleared verify=pass" "$audit" "the roll must clear on that answer"$'\n'"$(cat "$audit")"
  assert_equals "/clear" "$(typed "$DIR")" "a live roll must type exactly one /clear"
  pass "a primary that follows the request's two commands is checked, answered, and cleared"
}

# The calls the primary's own log gets for the request, as Claude writes them:
# the wake, the read of the request, and one more call.
log_request_calls() {  # <case-dir> <log>
  local req="$1/home/state/rollover/.primary.request" i=0 at handoff
  while ! grep -q '^handoff=' "$req" 2>/dev/null; do
    /bin/sleep 0.1
    i=$((i + 1))
    [ "$i" -lt 600 ] || return 1
  done
  handoff=$(sed -n 's/^handoff=//p' "$req")
  at=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  {
    printf '{"type":"attachment","timestamp":"%s","attachment":{"type":"queued_command","prompt":"Stop hook feedback"}}\n' "$at"
    printf '{"type":"assistant","timestamp":"%s","message":{"id":"n1","model":"claude-sonnet-5-6","content":[],"usage":{"cache_read_input_tokens":400000,"output_tokens":5}}}\n' "$at"
    printf '{"type":"user","timestamp":"%s","message":{"content":[{"type":"tool_result","content":"Write a pointer document at %s"}]}}\n' "$at" "$handoff"
    printf '{"type":"assistant","timestamp":"%s","message":{"id":"n2","model":"claude-sonnet-5-6","content":[],"usage":{"cache_read_input_tokens":401000,"cache_creation_input_tokens":1000,"output_tokens":7}}}\n' "$at"
  } > "$2"
}

test_live_roll_asks_clears_and_rebinds() {
  local i=0 audit answerer logger
  new_case roll
  printf '%s\n' "$DIR/handoffs" > "$DIR/home/config/rollover-primary-handoff-dir"
  : > "$DIR/home/config/rollover-primary-live"
  printf 'successor-session-2\n' > "$DIR/fake/successor-sid"
  answer_request "$DIR" &
  answerer=$!
  mkdir -p "$DIR/claude/projects/p"
  log_request_calls "$DIR" "$DIR/claude/projects/p/$SID.jsonl" &
  logger=$!
  CLAUDE_CONFIG_DIR="$DIR/claude" run "$DIR" "$ROLLOVER" tick >/dev/null
  audit="$DIR/home/state/rollover/audit.log"
  # The notice follows the audit record, and the roll lock goes when it exits.
  while [ ! -s "$audit" ] || [ -d "$DIR/home/state/rollover/.rolling" ]; do
    /bin/sleep 0.2
    i=$((i + 1))
    [ "$i" -lt 900 ] || fail "the live roll never finished"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
  done
  wait "$answerer" "$logger"
  assert_grep "outcome=cleared verify=pass" "$audit" "the roll must clear and confirm its successor"$'\n'"$(cat "$audit")"
  # 801000 read, 1000 written and a successor of unknown size: no total yet.
  assert_grep " note_calls=2 note_read_tokens=801000 note_write_tokens=1000 note_output_tokens=12 model=claude-sonnet-5-6 units_spent=" \
    "$audit" "the audit must carry what the roll cost"$'\n'"$(cat "$audit")"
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

# A leader reopened with a plain `claude --resume` has no gauge record at all.
# Its size then comes from its own transcript, every verdict says so, and the
# background-count rule, which only a Stop record can meet, still holds it.
test_a_reopened_leader_is_sized_from_its_transcript() {
  local out log
  new_case leader-reopened leader
  mv "$DIR/parent/state/ctx/$SID.json" "$DIR/parent/state/ctx/$SID.stop.json" "$DIR/"
  log="$DIR/claude/projects/-w/$SID.jsonl"
  mkdir -p "${log%/*}"
  printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":399990}}}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" > "$log"
  # HOME is a throwaway: the gauge also searches its Claude accounts for a log.
  local -a reopened=(env HOME="$DIR/user-home" CLAUDE_CONFIG_DIR="$DIR/claude" "$ROLLOVER")

  out=$(run "$DIR" "${reopened[@]}" check --primary); expect_code 1 $? "no Stop record must still hold the roll"$'\n'"$out"
  assert_contains "$out" "its background-task count is unknown (its gauge has no current Stop record); its size is read from its transcript, not the gauge" \
    "the size must be accepted from the transcript and labelled, and the background-count rule kept"
  out=$(run "$DIR" "${reopened[@]}" report)
  assert_contains "$out" "its size is read from its transcript, not the gauge" "the report line must label the reading"

  mv "$log" "$log.spare"
  out=$(run "$DIR" "${reopened[@]}" check --primary)
  assert_contains "$out" "no gauge record for session $SID, so its context is unknown" \
    "with no transcript either the context must stay unknown"

  set_gauge "$DIR" 40 400000 0
  out=$(run "$DIR" "${reopened[@]}" check --primary); expect_code 0 $? "a current record must judge as before"$'\n'"$out"
  assert_not_contains "$out" "read from its transcript" "a gauge reading must not be labelled as a transcript one"
  pass "a reopened leader is sized from its transcript, says so, and stays held until a Stop record counts its background tasks"
}

# --- 6. the successor's digest ------------------------------------------------

# live_roll_case <name> [leader]: a registered case with the live switch whose Claude
# lists the primary's session as idle, so the roll's typed line can find it.
live_roll_case() {  # <name> [leader]
  new_case "$@"
  printf '%s\n' "$DIR/handoffs" > "$DIR/home/config/rollover-primary-handoff-dir"
  : > "$DIR/home/config/rollover-primary-live"
  printf '[{"sessionId":"%s","pid":%s,"status":"idle","kind":"interactive"}]\n' "$SID" "$PRIMARY_PID" \
    > "$DIR/fake/claude-listing"
}

# One roll nobody answers: it queues the request, tries the typed line, and ends.
unanswered_roll() {  # <case-dir>
  FM_TEST_ANSWER_WAIT=1 run "$1" "$ROLLOVER" roll --primary >/dev/null
}

WAKE_LINE=': Firstmate instruction waiting: run bin/fm-wake-drain.sh'

# Lets the same case roll again: no earlier attempt, no queued wake, no log.
forget_roll() {  # <case-dir>
  : > "$1/home/state/rollover/primary.attempts"
  : > "$1/home/state/rollover/log"
  : > "$1/home/state/.wake-queue"
}

expect_queued_request() {  # <case-dir> <label>
  assert_grep "rollover-primary-request-" "$1/home/state/.wake-queue" "$2: the request must stay queued"
  assert_grep "and the whole stow" "$1/home/state/rollover/log" "$2: the roll must go on to wait for the answer"
}

test_a_roll_types_one_line_on_top_of_the_queued_request() {
  live_roll_case ring-reached
  unanswered_roll "$DIR"
  expect_queued_request "$DIR" "reached"
  assert_equals "$WAKE_LINE" "$(typed "$DIR")" "an idle primary gets exactly the one wake-up line"
  assert_grep "typed line reached; request " "$DIR/home/state/rollover/log" "the roll line must record the ring"

  # A leader's own pass rings too, whether or not its parent holds a record of
  # it under a fleet name.
  live_roll_case ring-reached-leader leader
  unanswered_roll "$DIR"
  expect_queued_request "$DIR" "leader"
  assert_equals "$WAKE_LINE" "$(typed "$DIR")" "an idle leader gets exactly the one wake-up line"
  assert_grep "typed line reached; request " "$DIR/home/state/rollover/log" "the leader's roll line must record the ring"
  pass "a roll queues its request and types one line into an idle pane"
}

test_a_skipped_line_leaves_the_queued_request() {
  local status
  live_roll_case ring-skipped
  # The proof's other answers, from a stub in its place.
  # shellcheck disable=SC2034,SC2329 # Exported: the roll's own process calls it and reads these.
  fm_ring_idle_wake() {
    FM_RING_IDLE_STATUS=$STUB_RING FM_RING_IDLE_REASON="stubbed $STUB_RING" FM_RING_IDLE_LOCATED=1
    return 1
  }
  export -f fm_ring_idle_wake
  for status in skipped-busy skipped-pending skipped-unproven failed; do
    STUB_RING=$status unanswered_roll "$DIR"
    expect_queued_request "$DIR" "$status"
    assert_grep "typed line $status: stubbed $status; request " "$DIR/home/state/rollover/log" \
      "$status: the roll line must record it"
    forget_roll "$DIR"
  done
  unset -f fm_ring_idle_wake

  # A tab that cannot be found: Claude lists no session.
  printf '[]\n' > "$DIR/fake/claude-listing"
  unanswered_roll "$DIR"
  expect_queued_request "$DIR" "unreachable"
  assert_grep "unreachable by typed line: no running Claude session is known for it" "$DIR/home/state/rollover/log" \
    "the roll line must record the unreachable reason"
  assert_equals '' "$(typed "$DIR")" "no skip or failure may type anything"
  pass "a skipped, failed or impossible typed line leaves the queued request to deliver the roll"
}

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
  assert_equals "PENDING HANDOFF: read $doc first - the pointer document your previous session wrote before this context rollover. If it has a \"## Restart list\" heading, start again now each entry under it that gives a command; an entry marked \"not needed\" stays as it is." \
    "$first" "the successor's first digest line must name the primary's pointer document"
  pass "the session-start digest's first line names the primary's pointer document"
}

# The successor of a leader's /clear gets its pointer document through the same
# session-start digest as the main primary's, run by the SessionStart entry the
# home's tracked .claude/settings.json already carries (a /clear fires SessionStart
# for the same session process, with no matcher to exclude it).
test_a_leaders_digest_names_the_pointer_document() {
  local dir home doc first
  dir="$TMP_ROOT/leader-digest"
  home="$dir/home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$dir/fakebin" "$dir/personal"
  printf 'leader-sm\n' > "$home/.fm-secondmate-home"
  : > "$home/config/rollover-primary-leader"
  for tool in gh gh-axi tmux; do printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/$tool"; chmod +x "$dir/fakebin/$tool"; done
  doc="$dir/personal/firstmate-rollover-20261221T000000Z.md"
  printf '# Handoff\n' > "$doc"
  printf '%s\nsession=%s\n' "$doc" "$SID" > "$home/state/.pending-handoff"
  first=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-session-start.sh" 2>/dev/null | sed -n '1p')
  assert_equals "PENDING HANDOFF: read $doc first - the pointer document your previous session wrote before this context rollover. If it has a \"## Restart list\" heading, start again now each entry under it that gives a command; an entry marked \"not needed\" stays as it is." \
    "$first" "a leader's successor must get its pointer document as the first digest line"
  jq -e '(.hooks.SessionStart | all(has("matcher") | not))
    and ([.hooks.SessionStart[].hooks[].command | select(test("fm-sessionstart-run.sh"))] | length == 1)' "$ROOT/.claude/settings.json" >/dev/null \
    || fail "the tracked SessionStart entry must run the digest for every session source, /clear included"
  pass "a leader's successor gets its pointer document as the first digest line, through the home's tracked SessionStart entry"
}

# --- 7. a leader's own session --------------------------------------------------------

# A secondmate home refuses every subcommand but hook, as before, until it opts in
# with config/rollover-primary-leader; then it works with the primary's own checks,
# its gauge read from its parent's state directory.
test_a_leader_home_needs_the_opt_in_and_then_works_like_the_primary() {
  local dir out rc wiring
  dir="$TMP_ROOT/leader-off"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/fakebin"
  printf 'leader-sm\n' > "$dir/home/.fm-secondmate-home"
  for sub in register wiring status; do
    out=$(pc "$dir" "$sub"); rc=$?
    expect_code 1 "$rc" "a secondmate home without the opt-in must refuse $sub"$'\n'"$out"
    assert_contains "$out" "its own session is rolled by its parent home unless the home opts in by creating config/rollover-primary-leader" \
      "the refusal for $sub must name the opt-in file"
  done
  printf '{"session_id":"x"}' | run "$dir" "$PCTL" hook busy user-prompt-submit >/dev/null || fail "the hook must still exit 0 in a secondmate home"
  # A symlink is not an opt-in.
  printf 'x\n' > "$dir/elsewhere"
  ln -s "$dir/elsewhere" "$dir/home/config/rollover-primary-leader"
  out=$(pc "$dir" status); expect_code 1 $? "a symlinked opt-in must not count"$'\n'"$out"

  new_case leader leader
  out=$(pc "$DIR" status); expect_code 0 $? "an opted-in leader home must be judged like the primary"$'\n'"$out"
  assert_contains "$out" "ready: primary session $SID" "status must read ready"
  assert_absent "$DIR/home/state/ctx/$SID.json" "the fixture's gauge records must be in the parent's state only"
  assert_present "$DIR/parent/state/ctx/$SID.json" "the fixture's gauge records must be in the parent's state"
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 0 $? "check --primary must read the leader's gauge from its parent's state"$'\n'"$out"
  assert_contains "$out" "context 40% (400000 of 1000000 tokens)" "the verdict must carry the parent-held gauge reading"
  assert_contains "$out" "dry-run: config/rollover-primary-live is absent" "a leader is dry-run until the primary switch exists"

  out=$(run "$DIR" "$ROLLOVER" report)
  assert_contains "$out" "primary | primary | 400000 of 250000 tokens | blocker: it is eligible, but dry-run (config/rollover-primary-live does not cover it), so nothing is sent" \
    "the report must list the leader's own session when it is over its threshold"

  wiring=$(pc "$DIR" wiring)
  printf '%s' "$wiring" | jq -e '(.hooks | keys) == ["SessionEnd","Stop","StopFailure","UserPromptSubmit"]
    and (.statusLine == null) and (.hooks.Stop[0].hooks | length) == 1' >/dev/null \
    || fail "a leader's wiring must be the four busy-state hooks only: $wiring"
  # Its own state holds no digest entry or gauge step; the tracked settings and
  # the parent's launch settings carry those.
  assert_not_contains "$wiring" "fm-sessionstart-run.sh" "the digest entry is in the home's tracked settings"
  assert_not_contains "$wiring" "fm-ctx-gauge.sh" "the gauge is written by the parent's launch settings"
  grep -q '"SessionStart"' "$ROOT/.claude/settings.json" || fail "the tracked settings must carry the digest entry a leader relies on"
  pass "a secondmate home refuses until it opts in, then works like the primary with its gauge read from its parent's state"
}

# A leader's pass clears its own session once, and its parent's pass can neither
# start nor continue while it holds the lease.
test_a_leader_clears_once_through_its_own_pass() {
  local i=0 audit answerer
  new_case leader-roll leader
  printf '%s\n' "$DIR/handoffs" > "$DIR/home/config/rollover-primary-handoff-dir"
  : > "$DIR/home/config/rollover-primary-live"
  printf 'successor-session-3\n' > "$DIR/fake/successor-sid"
  answer_request "$DIR" &
  answerer=$!
  run "$DIR" "$ROLLOVER" tick >/dev/null
  audit="$DIR/home/state/rollover/audit.log"
  while [ ! -s "$audit" ] || [ -d "$DIR/home/state/rollover/.rolling" ]; do
    /bin/sleep 0.2
    i=$((i + 1))
    [ "$i" -lt 900 ] || fail "the leader's live roll never finished"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
  done
  wait "$answerer"
  assert_grep "outcome=cleared verify=pass" "$audit" "the leader's own pass must clear and confirm its successor"$'\n'"$(cat "$audit")"
  assert_equals "/clear" "$(typed "$DIR")" "a leader's roll must type exactly one /clear, and nothing else"
  assert_equals 1 "$(clears "$DIR")" "a leader's roll must clear exactly once"
  assert_contains "$(cat "$DIR/home/state/rollover/.attempt")" "self " "the roll must stamp its attempt for its parent to read"
  assert_absent "$DIR/home/state/rollover/.lease" "the lease must be released when the roll ends"
  assert_absent "$DIR/home/state/.pending-handoff" "a confirmed successor must leave no marker"
  pass "a leader's own pass clears its session once, stamps its attempt, and releases the lease"
}

# One owner at a time: each side refuses while the other holds a live lease, has
# attempted within the owner bound, or (for the leader's pass) while its parent
# has judged it eligible within the freshness bound.
test_a_leader_session_has_one_owner_at_a_time() {
  local out holder now
  now=$(date +%s)
  new_case leader-owner leader
  : > "$DIR/home/config/rollover-primary-live"
  # The parent's lease, held by a live process.
  /bin/sleep 600 & holder=$!
  fm_wake_lib_run() { bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-rollover-owner-lib.sh"; shift; "$@"' _ "$ROOT" "$@"; }
  fm_wake_lib_run fm_owner_lease_take "$DIR/home" parent "$holder" || fail "fixture: the parent's lease could not be taken"
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 1 $? "a live parent lease must hold the leader's pass"$'\n'"$out"
  assert_contains "$out" "its parent's pass holds an open roll on its session" "the verdict must name the parent's lease"
  run "$DIR" "$ROLLOVER" roll --primary >/dev/null
  assert_grep "roll not started: its parent's pass holds an open roll on its session" "$DIR/home/state/rollover/log" \
    "a roll started under the parent's lease must not start"
  assert_equals 0 "$(clears "$DIR")" "no /clear may be typed under the parent's lease"
  assert_absent "$DIR/home/state/rollover/primary.attempts" "a refused roll must not spend an attempt"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 0 $? "a dead parent's lease must not hold the leader's pass"$'\n'"$out"

  printf 'parent %s\n' "$((now - 60))" > "$DIR/home/state/rollover/.attempt"
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 1 $? "a parent attempt within the bound must hold the leader's pass"$'\n'"$out"
  assert_contains "$out" "its parent's pass attempted a roll 1m ago, within the 1800s owner bound, so its own pass waits" "the verdict must name the bound"
  printf 'parent %s\n' "$((now - 2000))" > "$DIR/home/state/rollover/.attempt"
  run "$DIR" "$ROLLOVER" check --primary >/dev/null || fail "a parent attempt past the bound must not hold the leader's pass"
  printf 'self %s\n' "$((now - 60))" > "$DIR/home/state/rollover/.attempt"
  run "$DIR" "$ROLLOVER" check --primary >/dev/null || fail "the leader's own attempt must not hold its own pass"
  printf 'owner-bound 30\n' > "$DIR/home/config/rollover"
  printf 'parent %s\n' "$((now - 60))" > "$DIR/home/state/rollover/.attempt"
  run "$DIR" "$ROLLOVER" check --primary >/dev/null || fail "owner-bound must set the bound"
  rm -f "$DIR/home/config/rollover" "$DIR/home/state/rollover/.attempt"

  # The parent is up and live for it: its pass judged the mate eligible recently.
  printf '%s\n' "$((now - 60))" > "$DIR/home/state/rollover/.parent-eligible"
  out=$(run "$DIR" "$ROLLOVER" check --primary); expect_code 1 $? "a present parent must hold the leader's pass"$'\n'"$out"
  assert_contains "$out" "its parent's pass judged it eligible 1m ago and is live for it, so the parent rolls it" "the verdict must say the parent rolls it"
  printf '%s\n' "$((now - 2000))" > "$DIR/home/state/rollover/.parent-eligible"
  run "$DIR" "$ROLLOVER" check --primary >/dev/null || fail "a parent silent past the freshness bound must not hold the leader's pass"
  printf 'parent-fresh 30\n' > "$DIR/home/config/rollover"
  printf '%s\n' "$((now - 60))" > "$DIR/home/state/rollover/.parent-eligible"
  run "$DIR" "$ROLLOVER" check --primary >/dev/null || fail "parent-fresh must set the freshness bound"
  rm -f "$DIR/home/config/rollover"
  printf 'parent-fresh 0\n' > "$DIR/home/config/rollover"
  assert_contains "$(run "$DIR" "$ROLLOVER" check --primary)" "parent-fresh must be at least 1 second" "a zero bound must be a config error"
  rm -f "$DIR/home/config/rollover"
  pass "each side refuses while the other holds a live lease or has attempted within the bound, and the leader's pass waits for a present parent"
}

# Two passes racing for one leader's session produce exactly one owner and at most
# one /clear: the leader's own roll and a contender that takes the parent's lease
# the way roll_mate does, started together, round after round.
test_two_passes_racing_for_a_leader_produce_one_clear() {
  local round parent_won self_clears audit answerer contender own_side i first total_parent=0 total_self=0
  for round in 1 2 3 4 5 6; do
    # Both sides start at one barrier. The first three rounds hold the parent's
    # side back until the leader's holds the lease, and the last three the
    # leader's until the parent's does, so each outcome is certain to occur while
    # the two still overlap. Waiting on the lease, not on a clock, keeps that
    # true on a loaded host.
    if [ "$round" -le 3 ]; then first=self; else first=parent; fi
    new_case "leader-race-$round" leader
    printf '%s\n' "$DIR/handoffs" > "$DIR/home/config/rollover-primary-handoff-dir"
    : > "$DIR/home/config/rollover-primary-live"
    printf 'successor-race-%s\n' "$round" > "$DIR/fake/successor-sid"
    answer_request "$DIR" &
    answerer=$!
    # The parent's side: wait at the barrier, then take the lease as its roll does.
    ( while [ ! -f "$DIR/go" ]; do /bin/sleep 0.01; done
      while [ "$first" = self ] && [ ! -d "$DIR/home/state/rollover/.lease" ] && [ ! -f "$DIR/self-done" ]; do /bin/sleep 0.05; done
      bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-rollover-owner-lib.sh"
        if fm_owner_lease_take "$2" parent; then
          printf "won\n" > "$3/parent-won"
          while [ ! -f "$3/self-done" ]; do /bin/sleep 0.05; done
          fm_owner_lease_release
        fi' _ "$ROOT" "$DIR/home" "$DIR" ) &
    contender=$!
    # The leader's side: its own roll, started at the same barrier.
    ( while [ ! -f "$DIR/go" ]; do /bin/sleep 0.01; done
      while [ "$first" = parent ] && [ ! -f "$DIR/parent-won" ]; do /bin/sleep 0.05; done
      run "$DIR" "$ROLLOVER" roll --primary >/dev/null
      : > "$DIR/self-done" ) &
    own_side=$!
    : > "$DIR/go"
    wait "$own_side"
    wait "$contender"
    # Give a winning leader roll the time its answer and clear take.
    i=0
    while [ -d "$DIR/home/state/rollover/.rolling" ] || { [ ! -f "$DIR/parent-won" ] && [ ! -s "$DIR/home/state/rollover/audit.log" ] && [ "$i" -lt 50 ]; }; do
      /bin/sleep 0.2
      i=$((i + 1))
      [ "$i" -lt 900 ] || fail "round $round never settled"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
    done
    [ -f "$DIR/parent-won" ] && parent_won=1 || parent_won=0
    self_clears=$(clears "$DIR")
    kill "$answerer" 2>/dev/null || true
    wait "$answerer" 2>/dev/null || true
    [ "$self_clears" -le 1 ] || fail "round $round typed $self_clears /clear"
    assert_equals 1 "$((parent_won + self_clears))" "round $round: exactly one owner must act (parent won $parent_won, /clear typed $self_clears)"$'\n'"$(cat "$DIR/home/state/rollover/log" 2>/dev/null)"
    total_parent=$((total_parent + parent_won)) total_self=$((total_self + self_clears))
    if [ "$parent_won" = 1 ]; then
      assert_grep "roll not started: its parent's pass holds an open roll on its session" "$DIR/home/state/rollover/log" \
        "round $round: the losing leader pass must say why it did not start"
    fi
  done
  [ "$total_parent" -ge 1 ] && [ "$total_self" -ge 1 ] || fail "the rounds must cover both outcomes (parent won $total_parent, leader cleared $total_self)"
  pass "two passes racing for a leader's session produce one owner and one /clear in each of six rounds"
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
test_live_roll_through_the_request_commands
test_a_roll_types_one_line_on_top_of_the_queued_request
test_a_skipped_line_leaves_the_queued_request
test_digest_names_the_primary_pointer_document
test_a_leader_home_needs_the_opt_in_and_then_works_like_the_primary
test_a_reopened_leader_is_sized_from_its_transcript
test_a_leader_clears_once_through_its_own_pass
test_a_leader_session_has_one_owner_at_a_time
test_a_leaders_digest_names_the_pointer_document
test_two_passes_racing_for_a_leader_produce_one_clear

echo "# fm-primary-control.test.sh: all assertions passed"
