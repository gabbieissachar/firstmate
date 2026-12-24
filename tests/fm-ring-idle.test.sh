#!/usr/bin/env bash
# bin/fm-ring-idle-lib.sh and the idle wake-up line it gives bin/fm-ask.sh.
#
# fm-ask records a request durably, and a target that sits idle at its prompt
# with nothing to start its turn (a leader Herdr reopened after a restart, a
# worker Herdr reopened without its task setup) never reads it. The library
# types ONE line into that target's tab, and only when the target is proven
# idle. These tests pin the proof through the real library, the real Herdr
# adapter, the real composer classifier and the real shared verified submit,
# against a stub Herdr that models one Claude pane and a stub `claude agents`
# listing. The real Claude Code and Herdr are proven in
# tests/fm-ask-ring-idle-herdr-lab-e2e.test.sh.
#
#   1. The decision. With every reading idle one line is typed, once, into the
#      tab found by SESSION ID (the record's pane id is stale on purpose), and
#      submitted. Each independent idle reading, taken ALONE, refuses and types
#      nothing: Claude's own listing, Herdr's agent status, and the rendered
#      busy footer. So do text in the input line, an open dialog, a session no
#      pane holds, two panes holding it, a pane whose agent is not Claude, a
#      Claude process that is not in the pane, a session Claude does not list,
#      a Herdr session that is not running, and a tab too narrow for one row.
#      state/<id>.busy-state is never read: the fixtures leave a frozen busy
#      record behind and the typing still happens.
#   2. The wording. The line fits one row of the tab: the widest candidate that
#      fits is typed, the leader line is path-free, and a worker without its
#      task setup gets the line that names its inbox folder, then the path-free
#      pointer when even that is too wide. Every line opens with the Firstmate
#      doorbell prefix.
#   3. Not applicable. A record that is not a Herdr-hosted Claude session is
#      left to the caller and touches nothing.
#   4. Through fm-ask: an idle leader and an idle worker each get the line and
#      the request reads `saved` until it is shown; a busy one, or one with text in its input
#      line, gets nothing typed and a plain notice saying why; so does a leader
#      whose home is in away mode; a worker that runs without its task setup
#      reads open-not-listening and says so.
#   5. The process reader behind that presence: a real process with and
#      without FM_TASK_INBOX in its environment, by name only.
# shellcheck disable=SC2016 # the doorbell text contains a literal "$FM_TASK_INBOX"
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the Herdr adapter)"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-ring-idle)
# A Herdr session name no real server can hold; the stub refuses any other.
HSESSION="fm-test-ring-idle-$$"
SID='3f1c9a52-7d2e-4b8a-9c10-5e6d7a8b9c01'
OTHER_SID='9a8b7c6d-1111-4222-8333-444455556666'
ROOT_BIN="$ROOT/bin"
unset FM_HOME FM_MAIN_HOME FM_TASK_ID FM_TASK_INBOX FM_STATE_OVERRIDE FM_ROOT_OVERRIDE \
  HERDR_SESSION HERDR_PANE_ID HERDR_ENV HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH

STANDIN_PIDS=''
stop_standins() {
  local pid
  for pid in $STANDIN_PIDS; do kill "$pid" 2>/dev/null || true; done
}
trap 'stop_standins; fm_test_cleanup' EXIT

# The stub Herdr. It models one pane holding a Claude agent, plus an optional
# second pane. Everything it reports comes from files in FM_FAKE_DIR, typed text
# lands in the input line and in `typed`, and Enter on a non-empty input line
# records it in `submitted`, empties the line and flips the agent to working.
# Any call that names another Herdr session is refused loudly.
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
    --session)
      [ "${2:-}" = "$FM_FAKE_SESSION" ] || { echo "stub herdr: foreign session ${2:-}" >&2; exit 97; }
      shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
val() { cat "$D/$1" 2>/dev/null; }
pane_json() {  # <pane> <agent> <status> <session-id>
  printf '{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1","agent":"%s","agent_status":"%s","agent_session":{"kind":"id","value":"%s"},"label":"","foreground_cwd":"/tmp"}' \
    "$1" "$2" "$3" "$4"
}
screen() {
  if [ -f "$D/dialog" ]; then
    printf '  Background work is running\n  ❯ 1. Exit and stop tasks\n  2. Cancel\n\n  Enter to confirm · Esc to cancel\n'
    return
  fi
  if [ -f "$D/busy-footer" ]; then printf '  ✻ Thinking… (12s · esc to interrupt)\n\n'; fi
  printf '  ╭%s╮\n' '───────────────────────────────────────────────────────────────────────────────────────────────────'
  printf '  │ ❯ %-96s│\n' "$(val composer)"
  printf '  ╰%s╯\n' '───────────────────────────────────────────────────────────────────────────────────────────────────'
}
case "${1:-} ${2:-}" in
  'status --json')
    if [ -f "$D/server-stopped" ]; then printf '{"server":{"running":false}}\n'; else printf '{"server":{"running":true}}\n'; fi ;;
  'pane list')
    printf '{"result":{"panes":[%s' "$(pane_json "$(val pane-id)" "$(val agent)" "$(val agent-status)" "$(val agent-session)")"
    if [ -f "$D/second-pane-session" ]; then printf ',%s' "$(pane_json w1:p2 claude idle "$(val second-pane-session)")"; fi
    printf ']}}\n' ;;
  'pane get')
    printf '{"result":{"pane":{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1"}}}\n' "$3" ;;
  'agent get')
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s","pane_id":"%s","agent_session":{"kind":"id","value":"%s"}}}}\n' \
      "$(val agent)" "$(val agent-status)" "$3" "$(val agent-session)" ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n' \
      "$4" "$(val shell-pid)" "$(val agent-pid)" ;;
  'pane layout')
    printf '{"result":{"layout":{"panes":[{"pane_id":"%s","rect":{"width":%s,"height":40}}]}}}\n' "$(val pane-id)" "$(val width)" ;;
  'pane read') screen ;;
  'pane send-text')
    printf '%s\n' "$4" >> "$D/typed"
    printf '%s' "$4" > "$D/composer" ;;
  'pane send-keys')
    printf '%s\n' "$4" >> "$D/keys"
    case "$4" in
      enter)
        if [ -n "$(val composer)" ]; then
          val composer >> "$D/submitted"
          printf '\n' >> "$D/submitted"
          : > "$D/composer"
          printf 'working' > "$D/agent-status"
        fi ;;
      ctrl+u) : > "$D/composer" ;;
    esac ;;
  *) printf '{"error":{"code":"unsupported"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  # The stub Claude CLI: only `agents --json`, read from the config dir's file.
  cat > "$fb/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
cat "${CLAUDE_CONFIG_DIR:?}/agents.json"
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

# new_case <name> [agent-pid]: one pane that is idle by every reading.
CASE_SEQ=0
D='' CFG='' RECORD='' INBOX_RECORD=''
new_case() {
  local name=$1 pid=${2:-424242}
  CASE_SEQ=$((CASE_SEQ + 1))
  D="$TMP_ROOT/case-$CASE_SEQ-$name"
  CFG="$D/claude-config"
  mkdir -p "$D" "$CFG" "$D/state/task1.inbox"
  make_herdr "$D"
  printf 'w1:p1' > "$D/pane-id"
  printf 'claude' > "$D/agent"
  printf 'idle' > "$D/agent-status"
  printf '%s' "$SID" > "$D/agent-session"
  printf '%s' "$pid" > "$D/agent-pid"
  printf '99999' > "$D/shell-pid"
  printf '120' > "$D/width"
  : > "$D/composer"
  set_listing idle "$pid"
  # The record names a pane that no longer exists: the tab is found by session id.
  RECORD="$D/target.meta"
  fm_write_meta "$RECORD" \
    "backend=herdr" "harness=claude" "herdr_session=$HSESSION" \
    "window=$HSESSION:w1:p9" "herdr_pane_id=w1:p9" "endpoint_task_id=task1" "kind=ship"
  INBOX_RECORD="$D/state/task1.inbox/001.msg"
  printf 'schema=fm-task-inbox.v1\n--\nhello\n' > "$INBOX_RECORD"
  # A frozen busy record, the shape Herdr leaves a reopened worker: it must not
  # be what the decision rests on.
  printf 'busy\n' > "$D/state/task1.busy-state"
}

# set_listing <status> <pid> [kind]: what Claude's own listing shows for SID.
set_listing() {
  printf '[{"pid":%s,"sessionId":"%s","kind":"%s","status":"%s","name":"t"}]\n' \
    "$2" "$SID" "${3:-interactive}" "$1" > "$CFG/agents.json"
}

# who_json <setup: true|false|null> [pid] [status]: the fm-who JSON the library reads.
who_json() {
  local setup=$1 pid=${2:-424242} status=${3:-idle}
  printf '{"kind":"child","session_id":"%s","process":{"pid":%s,"status":"%s","config_dir":"%s"},"task_setup":%s}' \
    "$SID" "$pid" "$status" "$CFG" "$setup"
}

# run_wake <kind> <who-json> [<inbox-record>]: prints rc/status/reason/line.
run_wake() {
  local kind=$1 who=$2 inbox=${3:-}
  env FM_FAKE_DIR="$D" FM_FAKE_SESSION="$HSESSION" PATH="$D/fakebin:$PATH" bash -c '
    . "$1/fm-ring-idle-lib.sh"
    shift
    fm_ring_idle_wake "$@"
    rc=$?
    printf "rc=%s\nstatus=%s\nreason=%s\nline=%s\ntarget=%s\n" "$rc" "$FM_RING_IDLE_STATUS" "$FM_RING_IDLE_REASON" "$FM_RING_IDLE_LINE" "$FM_RING_IDLE_TARGET"
  ' _ "$ROOT_BIN" "$kind" "$who" "$RECORD" "$inbox" 2>/dev/null
}

field() {  # <output> <key>
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1
}

typed_count() {
  if [ -f "$D/typed" ]; then wc -l < "$D/typed" | tr -d ' '; else printf 0; fi
}

assert_untouched() {  # <out> <status> <reason-fragment> <label>
  assert_equals 1 "$(field "$1" rc)" "$4: nothing was typed, so the return is 1"
  assert_equals "$2" "$(field "$1" status)" "$4: the status names why"
  assert_contains "$(field "$1" reason)" "$3" "$4: the reason is said in words"
  assert_equals 0 "$(typed_count)" "$4: nothing was typed"
  assert_absent "$D/keys" "$4: no key was pressed"
}

test_idle_target_gets_one_submitted_line() {
  local out
  new_case idle
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals 0 "$(field "$out" rc)" "an idle worker is woken: $out"
  assert_equals reached "$(field "$out" status)" "the status says the line reached it"
  assert_equals "$HSESSION:w1:p1" "$(field "$out" target)" "the tab was found by session id, not by the record's stale pane"
  assert_equals 1 "$(typed_count)" "exactly one line was typed"
  assert_equals "$(field "$out" line)" "$(sed -n '1p' "$D/typed")" "the typed text is the reported line"
  assert_equals "$(field "$out" line)" "$(sed -n '1p' "$D/submitted")" "the line was submitted"
  case "$(field "$out" line)" in
    ': Firstmate instruction waiting:'*) ;;
    *) fail "the line opens with the Firstmate doorbell prefix: $(field "$out" line)" ;;
  esac
  pass "an idle target gets one verified wake-up line, in the tab found by its session id"
}

# The three idle readings are independent: each, alone, must refuse. The idle
# control above keeps these from passing vacuously.
test_each_busy_reading_alone_refuses() {
  local out
  new_case claude-busy
  set_listing busy 424242
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-busy "Claude reports the session busy" "Claude busy alone"

  new_case herdr-working
  printf 'working' > "$D/agent-status"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-busy "Herdr reports its agent working" "Herdr working alone"

  new_case herdr-blocked
  printf 'blocked' > "$D/agent-status"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-busy "waiting on a prompt" "Herdr blocked alone"

  new_case footer-busy
  : > "$D/busy-footer"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-busy "busy footer" "the busy footer alone"

  new_case claude-unknown-status
  set_listing waiting 424242
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "not idle" "a status that is neither idle nor busy"
  pass "Claude's listing, Herdr's status and the busy footer each refuse on their own"
}

test_the_frozen_busy_record_is_never_the_decision() {
  local out
  new_case frozen-busy
  [ "$(cat "$D/state/task1.busy-state")" = busy ] || fail "the fixture leaves a busy record"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals reached "$(field "$out" status)" "a frozen busy record does not stop an idle worker being woken"
  pass "state/<id>.busy-state is not consulted"
}

test_input_line_and_dialog_are_never_typed_over() {
  local out
  new_case text-in-input
  printf 'half a sentence' > "$D/composer"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-pending "input line holds text" "text in the input line"
  assert_equals 'half a sentence' "$(cat "$D/composer")" "the person's text is left exactly as it was"

  new_case dialog
  : > "$D/dialog"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-busy "shows a prompt" "an open dialog"
  pass "text in the input line and an open dialog get nothing typed"
}

test_the_tab_must_be_proven_by_session_id() {
  local out
  new_case no-pane-holds-it
  printf '%s' "$OTHER_SID" > "$D/agent-session"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "registers harness session" "no pane holds the session"

  new_case two-panes
  printf '%s' "$SID" > "$D/second-pane-session"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "more than one pane" "two panes hold the session"

  new_case not-claude
  printf 'codex' > "$D/agent"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "not claude" "the pane's agent is not Claude"

  new_case process-not-in-pane
  printf '777777' > "$D/agent-pid"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "not among the agent processes" "the Claude process is not in the pane"

  new_case not-listed
  printf '[]\n' > "$CFG/agents.json"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "shows no running session" "Claude lists no such session"

  new_case background-kind
  set_listing idle 424242 background
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "not interactive" "a background listing row"

  new_case server-stopped
  : > "$D/server-stopped"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "is not running" "a stopped Herdr session"

  new_case no-session-known
  out=$(run_wake child '{"kind":"child","session_id":null,"process":null,"task_setup":null}' "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "no tab can be found by session id" "an unknown session"
  pass "an unproven tab, process or session gets nothing typed"
}

test_the_line_always_fits_one_row() {
  local out line
  # A leader: the longer line when the tab is wide, the short one in between,
  # and nothing when neither fits.
  new_case leader-wide
  out=$(run_wake leader '{"kind":"leader","presence":"open-not-listening","session_id":"'"$SID"'","process":{"pid":424242,"status":"idle","config_dir":"'"$CFG"'"},"task_setup":null}')
  assert_equals reached "$(field "$out" status)" "a leader in a wide tab is woken: $out"
  line=$(field "$out" line)
  assert_contains "$line" 'peer request in your inbox, run bin/fm-session-start.sh' "the wide leader line says what waits"
  case "$line" in *'/Users/'*|*"$TMP_ROOT"*) fail "the leader line carries no path: $line" ;; esac

  new_case leader-medium
  printf '90' > "$D/width"
  out=$(run_wake leader '{"kind":"leader","presence":"open-not-listening","session_id":"'"$SID"'","process":{"pid":424242,"status":"idle","config_dir":"'"$CFG"'"},"task_setup":null}')
  assert_equals reached "$(field "$out" status)" "a leader in a medium tab is woken: $out"
  assert_equals ': Firstmate instruction waiting: run bin/fm-session-start.sh' "$(field "$out" line)" "the short leader line fits 90 columns"

  new_case leader-narrow
  printf '60' > "$D/width"
  out=$(run_wake leader '{"kind":"leader","presence":"open-not-listening","session_id":"'"$SID"'","process":{"pid":424242,"status":"idle","config_dir":"'"$CFG"'"},"task_setup":null}')
  assert_untouched "$out" skipped-unproven "60 columns wide, too narrow" "a 60-column tab"

  new_case unreadable-width
  : > "$D/width"
  out=$(run_wake leader '{"kind":"leader","presence":"open-not-listening","session_id":"'"$SID"'","process":{"pid":424242,"status":"idle","config_dir":"'"$CFG"'"},"task_setup":null}')
  assert_untouched "$out" skipped-unproven "width of" "a width Herdr does not give"

  # A worker with its task setup: the constant steering doorbell.
  new_case worker-setup
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals ': Firstmate instruction waiting: read, act on and mv each "$FM_TASK_INBOX"/*.msg to handled/.' \
    "$(field "$out" line)" "a worker with its setup gets the constant doorbell"

  # Without it "$FM_TASK_INBOX" is empty, so the line names the folder: only
  # when the tab is wide enough for that, else the path-free pointer.
  new_case worker-no-setup-wide
  printf '400' > "$D/width"
  out=$(run_wake child "$(who_json false)" "$INBOX_RECORD")
  assert_equals reached "$(field "$out" status)" "a reopened worker in a wide tab is woken: $out"
  assert_contains "$(field "$out" line)" "'$D/state/task1.inbox'/*.msg" "the line names the inbox folder itself"
  case "$(field "$out" line)" in *'$FM_TASK_INBOX'*) fail "the empty variable is not used: $(field "$out" line)" ;; esac

  new_case worker-no-setup-normal
  out=$(run_wake child "$(who_json false)" "$INBOX_RECORD")
  assert_equals ': Firstmate instruction waiting: see the steering inbox named in your brief.' \
    "$(field "$out" line)" "a reopened worker in a normal tab gets the path-free pointer"

  new_case worker-setup-unknown
  out=$(run_wake child "$(who_json null)" "$INBOX_RECORD")
  assert_equals ': Firstmate instruction waiting: see the steering inbox named in your brief.' \
    "$(field "$out" line)" "a worker whose setup cannot be told never gets the empty variable"

  new_case worker-narrow
  printf '60' > "$D/width"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_untouched "$out" skipped-unproven "too narrow" "a 60-column tab for a worker"
  pass "the typed line is the widest candidate that fits one row, and never an empty variable"
}

test_targets_that_are_not_herdr_claude_are_left_alone() {
  local out
  # A leader that is listening wakes itself, and one no Claude process holds has
  # no tab: neither is typed into, and neither is reported as a refusal.
  new_case leader-listening
  out=$(run_wake leader '{"kind":"leader","presence":"listening","session_id":"'"$SID"'","process":{"pid":424242,"status":"idle","config_dir":"'"$CFG"'"},"task_setup":null}')
  assert_equals not-applicable "$(field "$out" status)" "a listening leader is not woken by typing"
  assert_equals 1 "$(field "$out" rc)" "and the return is 1"
  assert_absent "$D/typed" "nothing was typed into a listening leader"
  new_case leader-not-running
  out=$(run_wake leader '{"kind":"leader","presence":"not-running","session_id":"'"$SID"'","process":null,"task_setup":null}')
  assert_equals not-applicable "$(field "$out" status)" "a leader no process holds is not applicable"
  assert_equals '' "$(field "$out" reason)" "and no refusal is invented for it"
  assert_absent "$D/typed" "nothing was typed"

  new_case tmux-record
  fm_write_meta "$RECORD" "backend=tmux" "harness=claude" "window=s:w"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals not-applicable "$(field "$out" status)" "a tmux record is not this library's"
  assert_equals 1 "$(field "$out" rc)" "and returns 1 so the caller keeps its own path"
  assert_absent "$D/typed" "nothing was typed"

  new_case codex-record
  fm_write_meta "$RECORD" "backend=herdr" "harness=codex" "herdr_session=$HSESSION"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals not-applicable "$(field "$out" status)" "a Codex record is out of scope"
  assert_absent "$D/typed" "nothing was typed"

  new_case remote-record
  fm_write_meta "$RECORD" "backend=herdr" "harness=claude" "herdr_session=$HSESSION" "remote_host=elsewhere"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals not-applicable "$(field "$out" status)" "a record on another host is out of scope"
  assert_absent "$D/typed" "nothing was typed"

  new_case no-record
  RECORD="$D/absent.meta"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals not-applicable "$(field "$out" status)" "no record at all is not applicable"
  pass "a record that is not a Herdr-hosted Claude session is left to the caller"
}

test_a_failed_typing_is_reported_and_leaves_the_input_line_empty() {
  local out
  new_case send-fails
  cat > "$D/fakebin/herdr.real" < "$D/fakebin/herdr"
  chmod +x "$D/fakebin/herdr.real"
  cat > "$D/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *' pane send-text '*) echo "herdr stub: socket closed" >&2; exit 1 ;;
esac
exec "$(dirname "$0")/herdr.real" "$@"
SH
  chmod +x "$D/fakebin/herdr"
  out=$(run_wake child "$(who_json true)" "$INBOX_RECORD")
  assert_equals 2 "$(field "$out" rc)" "a typing failure returns 2: $out"
  assert_equals failed "$(field "$out" status)" "the status says typing failed"
  assert_equals 0 "$(typed_count)" "nothing reached the input line"
  assert_absent "$D/submitted" "nothing was submitted"
  pass "a typing failure is reported, and nothing is submitted"
}

# --- through fm-ask -----------------------------------------------------------

# A fleet with a root home and a leader home, and a Herdr stub whose one pane
# holds the leader's session. The leader's lock names a dead pid (the shape a
# restart leaves) and Claude lists the session as running.
ask_fleet() {  # <name> [agent-pid]
  local name=$1 pid=${2:-424242} dead
  new_case "$name" "$pid"
  ROOT_HOME="$D/root"
  A_HOME="$D/leader-a"
  B_HOME="$D/leader-b"
  mkdir -p "$ROOT_HOME/state/inbox" "$A_HOME/state/inbox" "$B_HOME/state/inbox" "$ROOT_HOME/data" "$ROOT_HOME/config"
  fm_write_meta "$ROOT_HOME/state/mate-a.meta" \
    "kind=secondmate" "home=$A_HOME" "leader_label=leader-a" "backend=herdr" "harness=claude" \
    "herdr_session=$HSESSION" "window=$HSESSION:w1:p9" "herdr_pane_id=w1:p9"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$A_HOME/.fm-secondmate-parent"
  printf 'mate-a\n' > "$A_HOME/.fm-secondmate-home"
  ( exit 0 ) &
  dead=$!
  wait "$dead"
  printf '%s\n' "$dead" > "$A_HOME/state/.lock"
  printf '%s\n' "$SID" > "$A_HOME/state/.lock-session"
  # A worker of leader-b whose pane holds a Claude agent.
  fm_write_meta "$B_HOME/state/task-b.meta" \
    "kind=ship" "backend=herdr" "harness=claude" "herdr_session=$HSESSION" \
    "window=$HSESSION:w1:p1" "herdr_pane_id=w1:p1" "endpoint_task_id=task-b"
  fm_write_meta "$ROOT_HOME/state/mate-b.meta" \
    "kind=secondmate" "home=$B_HOME" "leader_label=leader-b" "backend=herdr" "harness=claude" \
    "herdr_session=$HSESSION" "window=$HSESSION:w1:p8"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$B_HOME/.fm-secondmate-parent"
  printf 'mate-b\n' > "$B_HOME/.fm-secondmate-home"
}

# fm-who and fm-ask resolve the home they run in from the working directory
# first, and this checkout may sit inside a firstmate home: both run from the case
# directory, with the stub Herdr and Claude first on PATH.
run_ask() {  # <target> <request-id> [status] -> output (stderr merged)
  local -a args=("$1" --request-id "$2" -- 'please read this')
  [ "${3:-}" != status ] || args=(status "$2")
  (
    cd "$D" || exit 1
    env -u CLAUDE_CODE_SESSION_ID -u FM_TASK_ID -u FM_TASK_INBOX \
      FM_FAKE_DIR="$D" FM_FAKE_SESSION="$HSESSION" PATH="$D/fakebin:$PATH" \
      FM_WHO_CLAUDE_CONFIG_DIRS="$CFG" FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_SESSIONS_DIR="$D/sessions" \
      "$ROOT_BIN/fm-ask.sh" "${args[@]}" 2>&1
  )
}

run_who() {  # <role> -> fm-who JSON
  (
    cd "$D" || exit 1
    env FM_FAKE_DIR="$D" FM_FAKE_SESSION="$HSESSION" PATH="$D/fakebin:$PATH" \
      FM_WHO_CLAUDE_CONFIG_DIRS="$CFG" FM_MAIN_HOME="$ROOT_HOME" \
      "$ROOT_BIN/fm-who.sh" --json "$1" 2>/dev/null
  )
}

ledger_value() {  # <home> <request-id> <key>
  sed -n "s/^$3=//p" "$1/state/fm-ask/$2.meta" | head -n 1
}

test_ask_wakes_an_idle_leader() {
  local out
  ask_fleet ask-leader-idle
  # The leader's process listing, with the pane's agent being that very process.
  printf '4242' > "$D/agent-pid"
  set_listing idle 4242
  out=$(run_ask leader-a ask-idle-1)
  assert_contains "$out" "leader-a was idle, so one wake-up line was typed into its tab" "the sender is told the line was typed"
  assert_contains "$out" "saved ask-idle-1 target=leader-a" "a typed line does not yet show the request to the agent"
  assert_equals 1 "$(typed_count)" "one line was typed into the leader's tab"
  assert_contains "$(cat "$D/submitted")" 'bin/fm-session-start.sh' "the leader is sent to session start"
  assert_equals typed "$(ledger_value "$ROOT_HOME" ask-idle-1 ring_status)" "the ledger records the typed line"
  assert_equals recorded "$(ledger_value "$ROOT_HOME" ask-idle-1 outcome)" "and keeps the outcome word others read"
  assert_equals saved "$(ledger_value "$ROOT_HOME" ask-idle-1 state)" "with the state beside it"
  assert_equals 1 "$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the durable note is still written"
  pass "fm-ask types the wake-up line into an idle open leader and reports it saved"
}

test_ask_types_nothing_into_a_busy_or_occupied_leader() {
  local out
  ask_fleet ask-leader-busy
  printf '4242' > "$D/agent-pid"
  set_listing busy 4242
  out=$(run_ask leader-a ask-busy-1)
  assert_contains "$out" "saved ask-busy-1 target=leader-a" "a busy leader's request is only saved"
  assert_contains "$out" "Nothing was typed into its tab: Claude reports the session busy" "the notice says why nothing was typed"
  assert_contains "$out" "type anything in the leader-a tab" "and still says how to start its turn"
  assert_equals 0 "$(typed_count)" "nothing was typed into a busy leader"
  assert_equals skipped-busy "$(ledger_value "$ROOT_HOME" ask-busy-1 ring_status)" "the ledger records why"
  assert_equals 1 "$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the durable note is written"

  ask_fleet ask-leader-text
  printf '4242' > "$D/agent-pid"
  set_listing idle 4242
  printf 'a half-typed question' > "$D/composer"
  out=$(run_ask leader-a ask-text-1)
  assert_contains "$out" "Nothing was typed into its tab: its input line holds text" "text in the input line is left alone"
  assert_equals 0 "$(typed_count)" "nothing was typed over the person's text"
  assert_equals 'a half-typed question' "$(cat "$D/composer")" "the half-typed text is intact"
  assert_equals skipped-pending "$(ledger_value "$ROOT_HOME" ask-text-1 ring_status)" "the ledger records the pending text"
  pass "fm-ask types nothing into a busy leader or one with text in its input line"
}

test_ask_types_nothing_into_an_away_leader() {
  local out
  ask_fleet ask-leader-away
  printf '4242' > "$D/agent-pid"
  set_listing idle 4242
  # Away mode with no daemon running: nothing would start a turn, and the tab is
  # idle by every reading, so only the away record keeps the line out.
  : > "$A_HOME/state/.afk"
  out=$(run_ask leader-a ask-away-1)
  assert_contains "$out" "leader-a is in away mode: saved, not rung" "the sender is told why nothing was typed"
  assert_contains "$out" "saved ask-away-1 target=leader-a" "the request is saved"
  assert_equals 0 "$(typed_count)" "nothing was typed into an away leader's tab"
  assert_absent "$D/keys" "no key was pressed"
  assert_equals skipped-away "$(ledger_value "$ROOT_HOME" ask-away-1 ring_status)" "the ledger records why"
  assert_equals 1 "$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the durable note is written"
  out=$(run_ask status ask-away-1 status)
  assert_contains "$out" "leader-a is in away mode: saved, not rung" "status says the same as the send"
  assert_not_contains "$out" "type anything" "and never asks for a line that would end away mode"

  ask_fleet ask-leader-quiet
  printf '4242' > "$D/agent-pid"
  set_listing idle 4242
  printf 'quiet\n' > "$A_HOME/state/.afk"
  out=$(run_ask leader-a ask-quiet-1)
  assert_equals 1 "$(typed_count)" "a quiet leader has its person present and is rung: $out"
  pass "fm-ask never types into an away leader's tab, and still rings a quiet one"
}

# The workers below run as real processes so the presence reader has an
# environment to read.
start_worker_process() {  # <with-setup: yes|no> -> pid on stdout
  local standin
  standin=$(fm_agent_standin "$TMP_ROOT/standin") || return 1
  if [ "$1" = yes ]; then
    env -i PATH="$PATH" HOME="$HOME" FM_TASK_INBOX=/x/inbox "$standin" 120 >/dev/null 2>&1 &
  else
    env -i PATH="$PATH" HOME="$HOME" "$standin" 120 >/dev/null 2>&1 &
  fi
  STANDIN_PIDS="$STANDIN_PIDS $!"
  printf '%s' "$!"
}

test_ask_wakes_an_idle_worker_with_and_without_its_setup() {
  local out pid
  if ! pid=$(start_worker_process yes); then
    pass "fm-ask worker wake-up skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  ask_fleet ask-worker-setup "$pid"
  set_listing idle "$pid"
  out=$(run_ask fm-task-b ask-worker-1)
  assert_contains "$out" "fm-task-b was idle, so one wake-up line was typed into its tab" "an idle worker with its setup is woken"
  assert_contains "$out" "saved ask-worker-1 target=fm-task-b" "its request reads saved until a hook shows it"
  assert_contains "$(cat "$D/submitted")" '"$FM_TASK_INBOX"' "a worker with its setup gets the constant doorbell"
  assert_equals typed "$(ledger_value "$ROOT_HOME" ask-worker-1 ring_status)" "the ledger records it"
  assert_equals 1 "$(find "$B_HOME/state/task-b.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" "the durable record is written"

  pid=$(start_worker_process no)
  ask_fleet ask-worker-reopened "$pid"
  set_listing idle "$pid"
  out=$(run_ask fm-task-b ask-worker-2)
  assert_contains "$out" "fm-task-b was idle, so one wake-up line was typed into its tab" "an idle reopened worker is woken too"
  assert_not_contains "$(cat "$D/submitted")" '$FM_TASK_INBOX' "the typed line never uses the empty variable"
  assert_contains "$(cat "$D/submitted")" 'steering inbox' "it points the worker at its steering inbox"
  pass "fm-ask wakes an idle worker, and a reopened one gets a line that does not use the empty variable"
}

test_ask_says_a_reopened_busy_worker_runs_without_its_setup() {
  local out pid who
  if ! pid=$(start_worker_process no); then
    pass "fm-ask reopened-worker notice skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  ask_fleet ask-worker-reopened-busy "$pid"
  set_listing busy "$pid"
  who=$(run_who fm-task-b)
  assert_equals open-not-listening "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["presence"])')" \
    "a worker without FM_TASK_INBOX reads open-not-listening"
  assert_equals False "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["task_setup"])')" \
    "and its JSON says it lacks its task setup"
  out=$(run_ask fm-task-b ask-worker-3)
  assert_contains "$out" "runs without its task setup" "the notice says the worker lost its setup"
  assert_contains "$out" "Nothing was typed into its tab: Claude reports the session busy" "and why nothing was typed"
  assert_equals 0 "$(typed_count)" "nothing was typed into the busy worker"
  assert_contains "$out" "saved ask-worker-3 target=fm-task-b" "the request is saved"
  assert_equals 1 "$(find "$B_HOME/state/task-b.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" "the durable record is written"
  pass "fm-ask names a reopened worker open-not-listening and types nothing while it is busy"
}

test_worker_presence_listening_and_unknown() {
  local pid who
  if ! pid=$(start_worker_process yes); then
    pass "worker presence skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  ask_fleet presence-listening "$pid"
  set_listing idle "$pid"
  who=$(run_who fm-task-b)
  assert_equals listening "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["presence"])')" \
    "a worker that carries FM_TASK_INBOX reads listening"
  assert_equals True "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["task_setup"])')" \
    "and its JSON says it has its task setup"
  # Claude's listing has no such process: nothing proves a Claude session, so no claim.
  printf '[]\n' > "$CFG/agents.json"
  who=$(run_who fm-task-b)
  assert_equals unknown "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["presence"])')" \
    "a worker with no listed Claude process is unknown, never listening"
  pass "fm-who reports a worker listening, open-not-listening or unknown from its process environment"
}

# `claude agents --json` is a snapshot of Claude's own session files while the
# sessions rewrite them: a live lab run once read a running worker's process as
# absent for one call and present for the next. fm-who asks once more before a
# miss can read as "no such process".
test_a_listing_that_misses_a_running_session_is_asked_again() {
  local who calls
  ask_fleet listing-gap 4242
  set_listing idle 4242
  cat > "$D/fakebin/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
n=$(cat "${CLAUDE_CONFIG_DIR:?}/calls" 2>/dev/null || printf 0)
printf '%s' "$((n + 1))" > "$CLAUDE_CONFIG_DIR/calls"
if [ "$n" -eq 0 ]; then printf '[]\n'; else cat "$CLAUDE_CONFIG_DIR/agents.json"; fi
SH
  chmod +x "$D/fakebin/claude"
  who=$(run_who leader-a)
  assert_equals open-not-listening "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["presence"])')" \
    "a running leader missed by the first listing is found by the second"
  calls=$(cat "$CFG/calls")
  assert_equals 2 "$calls" "the listing was asked exactly twice"
  # A session that really is not running costs the one extra listing and still reads so.
  printf '[]\n' > "$CFG/agents.json"
  printf '0' > "$CFG/calls"
  who=$(run_who leader-a)
  assert_equals not-running "$(printf '%s' "$who" | python3 -c 'import json,sys; print(json.load(sys.stdin)["presence"])')" \
    "a leader no listing holds still reads not-running"
  assert_equals 2 "$(cat "$CFG/calls")" "and the miss was asked again exactly once"
  pass "fm-who asks Claude's session listing a second time before reading a session as not running"
}

test_task_setup_reader_reads_names_only() {
  local pid_with pid_without
  if ! pid_with=$(start_worker_process yes); then
    pass "task-setup reader skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  pid_without=$(start_worker_process no)
  sleep 0.3
  assert_equals true "$(bash -c '. "$1/fm-agent-process-lib.sh"; fm_agent_process_task_setup "$2"' _ "$ROOT_BIN" "$pid_with")" \
    "a process with FM_TASK_INBOX in its environment has its setup"
  assert_equals false "$(bash -c '. "$1/fm-agent-process-lib.sh"; fm_agent_process_task_setup "$2"' _ "$ROOT_BIN" "$pid_without")" \
    "a process with an environment and no FM_TASK_INBOX lacks it"
  assert_equals unknown "$(bash -c '. "$1/fm-agent-process-lib.sh"; fm_agent_process_task_setup 999999' _ "$ROOT_BIN")" \
    "a pid that does not exist is unknown, never false"
  assert_equals unknown "$(bash -c '. "$1/fm-agent-process-lib.sh"; fm_agent_process_task_setup ""' _ "$ROOT_BIN")" \
    "no pid is unknown"
  pass "the task-setup reader answers from the environment's names alone"
}

fm_test_run \
  test_idle_target_gets_one_submitted_line \
  test_each_busy_reading_alone_refuses \
  test_the_frozen_busy_record_is_never_the_decision \
  test_input_line_and_dialog_are_never_typed_over \
  test_the_tab_must_be_proven_by_session_id \
  test_the_line_always_fits_one_row \
  test_targets_that_are_not_herdr_claude_are_left_alone \
  test_a_failed_typing_is_reported_and_leaves_the_input_line_empty \
  test_ask_wakes_an_idle_leader \
  test_ask_types_nothing_into_a_busy_or_occupied_leader \
  test_ask_types_nothing_into_an_away_leader \
  test_ask_wakes_an_idle_worker_with_and_without_its_setup \
  test_ask_says_a_reopened_busy_worker_runs_without_its_setup \
  test_worker_presence_listening_and_unknown \
  test_a_listing_that_misses_a_running_session_is_asked_again \
  test_task_setup_reader_reads_names_only
