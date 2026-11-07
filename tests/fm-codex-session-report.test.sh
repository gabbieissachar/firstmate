#!/usr/bin/env bash
# tests/fm-codex-session-report.test.sh - bin/fm-codex-session-report.sh, the
# hook-free reporter that tells Herdr which Codex session a Firstmate-launched
# crewmate pane runs. docs/herdr-backend.md "Codex session reporting" owns the
# contract.
#
# Every report goes to a scripted `herdr` stand-in (HERDR_BIN_PATH) or, in the
# wire test, to the installed herdr CLI pointed at a throwaway Unix socket this
# test serves itself. Nothing here ever reaches a real Herdr server: the
# inherited pane identity is dropped first and each case sets its own.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the reporter)"; exit 0; }

REPORTER="$ROOT/bin/fm-codex-session-report.sh"
TMP_ROOT=$(fm_test_tmproot fm-codex-session-report)
ID_A=01a1b5d2-a08f-7c21-8b3b-7bcdf2abf360
ID_B=01a1b5d9-1111-7c21-8b3b-7bcdf2abf361
ID_SUB=01a1b5d9-2222-7c21-8b3b-7bcdf2abf362

# A pane identity inherited from the developer's own terminal must never reach
# these cases.
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION HERDR_BIN_PATH

# new_case <name>: a fresh directory with a logging `herdr` stand-in, a Codex
# home, and the per-task record path. Sets CASE, FAKE_LOG, RECORD, CODEX_HOME_DIR.
new_case() {
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE/codex-home/sessions" "$CASE/worktree"
  FAKE_LOG="$CASE/herdr.log"
  RECORD="$CASE/task.codex-session"
  CODEX_HOME_DIR="$CASE/codex-home"
  : >"$FAKE_LOG"
  cat >"$CASE/herdr" <<'SH'
#!/usr/bin/env bash
{
  printf 'herdr'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >>"$FAKE_HERDR_LOG"
[ -z "${FAKE_HERDR_FAIL:-}" ] || exit 1
exit 0
SH
  chmod +x "$CASE/herdr"
}

# in_pane <command...>: run the reporter's environment as Herdr gives a pane.
in_pane() {
  env HERDR_ENV=1 HERDR_PANE_ID=w7:p3 HERDR_BIN_PATH="$CASE/herdr" FAKE_HERDR_LOG="$FAKE_LOG" \
    CODEX_HOME="$CODEX_HOME_DIR" FM_CODEX_SESSION_POLL=0.1 "$@"
}

calls() {
  grep -c '^herdr' "$FAKE_LOG" || true
}

# write_rollout <id> <cwd> [parent-id]: a rollout in today's directory whose first
# line is the session_meta record shape codex-cli 0.160.0 writes (a subagent
# carries parent_thread_id and an object source).
write_rollout() {
  local id=$1 cwd=$2 parent=${3:-} dir file
  dir="$CODEX_HOME_DIR/sessions/$(date +%Y/%m/%d)"
  mkdir -p "$dir"
  file="$dir/rollout-$(date +%Y-%m-%dT%H-%M-%S)-$id.jsonl"
  if [ -n "$parent" ]; then
    jq -nc --arg id "$id" --arg cwd "$cwd" --arg parent "$parent" \
      '{type: "session_meta", payload: {id: $id, session_id: $parent, parent_thread_id: $parent, cwd: $cwd, originator: "codex-tui", source: {subagent: {other: "guardian"}}}}' >"$file"
  else
    jq -nc --arg id "$id" --arg cwd "$cwd" \
      '{type: "session_meta", payload: {id: $id, session_id: $id, cwd: $cwd, originator: "codex-tui", source: "cli", thread_source: "user"}}' >"$file"
  fi
  printf '%s\n' "$file"
}

payload() {  # <type> <thread-id>
  jq -nc --arg type "$1" --arg id "$2" \
    '{type: $type, "thread-id": $id, "turn-id": "t1", cwd: "/w", client: "codex-tui", "input-messages": ["x"], "last-assistant-message": "ok"}'
}

# wait_for_calls <n>: the detached watcher reports on its own schedule.
wait_for_calls() {
  local want=$1 i
  for i in $(seq 1 100); do
    [ "$(calls)" -ge "$want" ] && return 0
    sleep 0.1
  done
  return 1
}

test_report_sends_the_integration_request_once_per_session_id() {
  new_case report-once
  in_pane bash "$REPORTER" report "$RECORD" "$ID_A"
  assert_equals "1" "$(calls)" "the first report reaches Herdr"
  assert_contains "$(tr '\037' ' ' <"$FAKE_LOG")" \
    "herdr pane report-agent-session w7:p3 --source herdr:codex --agent codex --seq " \
    "the report names the pane, the herdr:codex source and the codex agent"
  assert_contains "$(tr '\037' ' ' <"$FAKE_LOG")" "--agent-session-id $ID_A" "the report carries the session id"
  assert_equals "$ID_A" "$(cat "$RECORD")" "the record holds the reported id"
  in_pane bash "$REPORTER" report "$RECORD" "$ID_A"
  assert_equals "1" "$(calls)" "the same id is not reported twice"
  in_pane bash "$REPORTER" report "$RECORD" "$ID_B"
  assert_equals "2" "$(calls)" "a changed id (resume, new session) is reported"
  assert_equals "$ID_B" "$(cat "$RECORD")" "the record follows the latest id"
  pass "report: one request per session id, in the shape Herdr's own integration sends"
}

test_report_is_silent_outside_a_herdr_pane() {
  new_case report-outside
  env HERDR_BIN_PATH="$CASE/herdr" FAKE_HERDR_LOG="$FAKE_LOG" bash "$REPORTER" report "$RECORD" "$ID_A"
  env HERDR_ENV=1 HERDR_BIN_PATH="$CASE/herdr" FAKE_HERDR_LOG="$FAKE_LOG" bash "$REPORTER" report "$RECORD" "$ID_A"
  env HERDR_PANE_ID=w7:p3 HERDR_BIN_PATH="$CASE/herdr" FAKE_HERDR_LOG="$FAKE_LOG" bash "$REPORTER" report "$RECORD" "$ID_A"
  assert_equals "0" "$(calls)" "no Herdr pane means no report"
  assert_absent "$RECORD" "no record is written when nothing was reported"
  pass "report: skips quietly outside a Herdr-managed pane"
}

test_failed_report_is_retried_not_recorded() {
  new_case report-retry
  in_pane env FAKE_HERDR_FAIL=1 bash "$REPORTER" report "$RECORD" "$ID_A"
  assert_equals "1" "$(calls)" "the failing report was attempted"
  assert_absent "$RECORD" "a failed report leaves the record unwritten"
  in_pane bash "$REPORTER" report "$RECORD" "$ID_A"
  assert_equals "2" "$(calls)" "the next opportunity reports again"
  assert_equals "$ID_A" "$(cat "$RECORD")" "the retry is recorded"
  in_pane env HERDR_BIN_PATH="$CASE/missing-herdr" bash "$REPORTER" report "$CASE/other.codex-session" "$ID_B"
  assert_absent "$CASE/other.codex-session" "a missing herdr binary is a quiet skip"
  pass "report: a failed report is retried and never recorded as done"
}

test_report_refuses_malformed_ids() {
  local bad
  new_case report-malformed
  # shellcheck disable=SC2016 # the command substitution is deliberately literal
  for bad in '' 'x y' '$(touch pwned)' '../etc' 'zzzzzzzz-zzzz'; do
    in_pane bash "$REPORTER" report "$RECORD" "$bad"
  done
  assert_equals "0" "$(calls)" "a malformed id never reaches Herdr"
  assert_absent "$CASE/pwned" "a malformed id is never executed"
  pass "report: refuses ids that are not UUID-shaped"
}

test_notify_touches_the_turn_end_file_and_reports_the_thread_id() {
  local turnend
  new_case notify
  turnend="$CASE/task.turn-ended"
  in_pane bash "$REPORTER" notify "$turnend" "$RECORD" "$(payload agent-turn-complete "$ID_A")"
  assert_present "$turnend" "the turn-end signal is touched"
  assert_equals "1" "$(calls)" "the completed turn reports its thread id"
  assert_contains "$(tr '\037' ' ' <"$FAKE_LOG")" "--agent-session-id $ID_A" "the payload's thread-id is the reported session"
  : >"$turnend"
  in_pane bash "$REPORTER" notify "$turnend" "$RECORD" "$(payload agent-turn-complete "$ID_A")"
  assert_equals "1" "$(calls)" "the same thread id on the next turn is not re-reported"
  in_pane bash "$REPORTER" notify "$turnend" "$RECORD" "$(payload agent-turn-complete "$ID_B")"
  assert_equals "2" "$(calls)" "a new thread id (a new session in the same pane) is reported"
  pass "notify: touches the turn-end file and reports the payload's thread-id when it changes"
}

test_notify_keeps_the_turn_end_signal_whatever_else_happens() {
  local turnend
  new_case notify-signal
  turnend="$CASE/task.turn-ended"
  # Outside Herdr, with a broken payload, with no payload, with a failing herdr:
  # the supervision signal this program has always carried must still land.
  env bash "$REPORTER" notify "$turnend" "$RECORD" "$(payload agent-turn-complete "$ID_A")"
  assert_present "$turnend" "the signal lands outside Herdr"
  in_pane bash "$REPORTER" notify "$turnend.2" "$RECORD" 'not json {'
  assert_present "$turnend.2" "the signal lands for an unparseable payload"
  in_pane bash "$REPORTER" notify "$turnend.3" "$RECORD"
  assert_present "$turnend.3" "the signal lands with no payload"
  in_pane env FAKE_HERDR_FAIL=1 bash "$REPORTER" notify "$turnend.4" "$RECORD" "$(payload agent-turn-complete "$ID_A")"
  assert_present "$turnend.4" "the signal lands when Herdr rejects the report"
  assert_equals "1" "$(calls)" "only the well-formed in-pane payload with a failing herdr was attempted"
  pass "notify: the turn-end signal never depends on the report"
}

test_notify_ignores_other_events_and_malformed_thread_ids() {
  new_case notify-ignore
  in_pane bash "$REPORTER" notify "$CASE/t" "$RECORD" "$(payload approval-requested "$ID_A")"
  in_pane bash "$REPORTER" notify "$CASE/t" "$RECORD" "$(payload agent-turn-complete 'a b')"
  in_pane bash "$REPORTER" notify "$CASE/t" "$RECORD" '{"type":"agent-turn-complete"}'
  assert_equals "0" "$(calls)" "only a completed turn with a UUID-shaped thread-id reports"
  pass "notify: ignores other events and malformed payloads"
}

test_notify_never_lets_a_subagent_replace_the_pane_session() {
  new_case notify-subagent
  write_rollout "$ID_A" "$CASE/worktree" >/dev/null
  write_rollout "$ID_SUB" "$CASE/worktree" "$ID_A" >/dev/null
  in_pane bash "$REPORTER" notify "$CASE/t" "$RECORD" "$(payload agent-turn-complete "$ID_SUB")"
  assert_equals "0" "$(calls)" "a subagent thread is not reported as the pane's session"
  in_pane bash "$REPORTER" notify "$CASE/t" "$RECORD" "$(payload agent-turn-complete "$ID_A")"
  assert_equals "1" "$(calls)" "the root thread still is"
  pass "notify: a subagent's completed turn never replaces the pane's session id"
}

test_watch_reports_the_root_rollout_created_for_this_worktree() {
  local pid old
  new_case watch
  # A session from an earlier launch in the same worktree, older than the watcher.
  old=$(write_rollout "$ID_B" "$CASE/worktree")
  touch -t 202001010000 "$old"
  in_pane bash "$REPORTER" watch "$RECORD" "$CASE/worktree" 20 &
  pid=$!
  sleep 0.5
  write_rollout "$ID_SUB" "$CASE/worktree" "$ID_A" >/dev/null
  write_rollout 01a1b5d9-3333-7c21-8b3b-7bcdf2abf363 "$CASE/elsewhere" >/dev/null
  sleep 0.5
  assert_equals "0" "$(calls)" "neither a subagent nor another worktree's session is reported"
  write_rollout "$ID_A" "$CASE/worktree" >/dev/null
  wait_for_calls 1 || fail "the watcher did not report the new root rollout"
  wait "$pid" || fail "the watcher exited non-zero"
  assert_equals "1" "$(calls)" "exactly one report"
  assert_contains "$(tr '\037' ' ' <"$FAKE_LOG")" "--agent-session-id $ID_A" "the new root session is the one reported"
  assert_equals "$ID_A" "$(cat "$RECORD")" "the record holds it"
  pass "watch: reports the root session created after launch for this worktree, ignoring subagents, other worktrees and older sessions"
}

test_watch_gives_up_quietly_when_nothing_appears() {
  local status
  new_case watch-timeout
  in_pane bash "$REPORTER" watch "$RECORD" "$CASE/worktree" 1
  status=$?
  expect_code 0 "$status" "a watcher that finds nothing"
  assert_equals "0" "$(calls)" "nothing reported"
  env bash "$REPORTER" watch "$RECORD" "$CASE/worktree" 1
  expect_code 0 "$?" "a watcher outside Herdr"
  pass "watch: gives up quietly after its timeout, and does nothing outside Herdr"
}

test_launch_starts_the_watcher_under_herdr_and_execs_the_command() {
  new_case launch
  cat >"$CASE/fake-codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_CODEX_ARGS"
sleep 1
exit 0
SH
  chmod +x "$CASE/fake-codex"
  in_pane env FAKE_CODEX_ARGS="$CASE/args" FM_CODEX_SESSION_WATCH_TIMEOUT=10 \
    bash "$REPORTER" launch "$RECORD" "$CASE/worktree" -- "$CASE/fake-codex" --flag 'a b' &
  sleep 0.5
  write_rollout "$ID_A" "$CASE/worktree" >/dev/null
  wait_for_calls 1 || fail "the watcher started by launch did not report"
  wait
  assert_equals "--flag
a b" "$(cat "$CASE/args")" "the command runs with its arguments intact"
  assert_equals "$ID_A" "$(cat "$RECORD")" "the launch-time watcher recorded the session"

  new_case launch-plain
  cat >"$CASE/fake-codex" <<'SH'
#!/usr/bin/env bash
printf 'ran %s\n' "$*" >"$FAKE_CODEX_ARGS"
SH
  chmod +x "$CASE/fake-codex"
  env FAKE_CODEX_ARGS="$CASE/args" bash "$REPORTER" launch "$RECORD" "$CASE/worktree" -- "$CASE/fake-codex" x
  assert_equals "ran x" "$(cat "$CASE/args")" "outside Herdr the command still runs"
  if bash "$REPORTER" launch "$RECORD" "$CASE/worktree" "$CASE/fake-codex" 2>/dev/null; then
    fail "launch without the -- separator must refuse"
  fi
  pass "launch: starts the watcher under Herdr, then execs the command with its arguments intact"
}

# The installed herdr CLI against a socket this test serves: the request that
# reaches the wire is the one Herdr's own Codex integration sends.
test_wire_request_matches_the_herdr_codex_integration() {
  local herdr_bin protocol version sock log srv i
  herdr_bin=$(command -v herdr 2>/dev/null) || { pass "wire: skipped, herdr not installed"; return 0; }
  command -v python3 >/dev/null 2>&1 || { pass "wire: skipped, python3 not found"; return 0; }
  version=$("$herdr_bin" status client --json 2>/dev/null | jq -r '.version // empty') || version=
  protocol=$("$herdr_bin" status client --json 2>/dev/null | jq -r '.protocol // empty') || protocol=
  [ -n "$version" ] && [ -n "$protocol" ] || { pass "wire: skipped, this herdr does not report its protocol"; return 0; }
  new_case wire
  sock="$CASE/h.sock"
  log="$CASE/wire.log"
  : >"$log"
  python3 - "$sock" "$log" "$version" "$protocol" <<'PY' &
import json, socket, sys
path, log, version, protocol = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(path)
srv.listen(4)
srv.settimeout(20)
try:
    while True:
        conn, _ = srv.accept()
        conn.settimeout(3)
        data = b""
        try:
            while b"\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        line = data.decode(errors="replace").splitlines()[0] if data else ""
        try:
            req = json.loads(line)
        except ValueError:
            req = {}
        with open(log, "a") as handle:
            handle.write(line + "\n")
        if req.get("method") == "ping":
            result = {"type": "pong", "version": version, "protocol": protocol}
        else:
            result = {"type": "ok"}
        conn.sendall((json.dumps({"id": req.get("id", ""), "result": result}) + "\n").encode())
        conn.close()
except socket.timeout:
    pass
PY
  srv=$!
  for i in $(seq 1 50); do [ -S "$sock" ] && break; sleep 0.1; done
  env HERDR_ENV=1 HERDR_PANE_ID=w9:p9 HERDR_SOCKET_PATH="$sock" HERDR_BIN_PATH="$herdr_bin" \
    bash "$REPORTER" report "$RECORD" "$ID_A"
  for _ in $(seq 1 50); do grep -q 'pane.report_agent_session' "$log" && break; sleep 0.1; done
  kill "$srv" 2>/dev/null || true
  wait "$srv" 2>/dev/null || true
  assert_equals "pane.report_agent_session" \
    "$(grep 'pane.report_agent_session' "$log" | jq -r '.method')" "the wire method is the one the integration uses"
  assert_equals "w9:p9 herdr:codex codex $ID_A" \
    "$(grep 'pane.report_agent_session' "$log" | jq -r '.params | "\(.pane_id) \(.source) \(.agent) \(.agent_session_id)"')" \
    "the wire params match the integration's"
  assert_equals "number" "$(grep 'pane.report_agent_session' "$log" | jq -r '.params.seq | type')" "the ordering key is sent"
  assert_equals "$ID_A" "$(cat "$RECORD")" "a delivered report is recorded"
  pass "wire: the installed herdr CLI sends the integration's pane.report_agent_session request"
}

fm_test_run \
  test_report_sends_the_integration_request_once_per_session_id \
  test_report_is_silent_outside_a_herdr_pane \
  test_failed_report_is_retried_not_recorded \
  test_report_refuses_malformed_ids \
  test_notify_touches_the_turn_end_file_and_reports_the_thread_id \
  test_notify_keeps_the_turn_end_signal_whatever_else_happens \
  test_notify_ignores_other_events_and_malformed_thread_ids \
  test_notify_never_lets_a_subagent_replace_the_pane_session \
  test_watch_reports_the_root_rollout_created_for_this_worktree \
  test_watch_gives_up_quietly_when_nothing_appears \
  test_launch_starts_the_watcher_under_herdr_and_execs_the_command \
  test_wire_request_matches_the_herdr_codex_integration
