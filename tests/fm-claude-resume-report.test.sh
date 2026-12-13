#!/usr/bin/env bash
# Regression tests for bin/fm-claude-resume-report.sh, the report a Claude worker's
# SessionStart hook sends so Herdr's own restore brings it back with its account
# and permission mode.
#
# The Herdr CLI is a fake that records the arguments it is given, so these cases
# prove exactly what Herdr is told: the pane, the source and agent labels, the
# session id, a sequence number, and the resume command after `--`. They also pin
# every case where nothing may be sent: outside a Herdr pane, a payload without a
# usable session id, an unknown permission mode, and an apostrophe in any argument
# (Herdr refuses one). A failed report is retried once and then recorded; none of
# it may ever fail the worker.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-claude-resume-report)
SCRIPT="$ROOT/bin/fm-claude-resume-report.sh"
SID=3f9a1c52-7d44-4e0b-9a6e-2b8d51c0aa17

# make_case <name>: a state dir and a fake herdr that logs one line per call, the
# arguments joined by the ASCII unit separator, and fails the first
# $FM_FAKE_HERDR_FAILS calls.
make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state" "$dir/fakebin"
  : > "$dir/herdr.log"
  printf '0' > "$dir/herdr.calls"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$FM_FAKE_DIR/herdr.calls") + 1 ))
printf '%s' "$n" > "$FM_FAKE_DIR/herdr.calls"
{ for a in "$@"; do printf '%s\x1f' "$a"; done; printf '\n'; } >> "$FM_FAKE_DIR/herdr.log"
[ "$n" -gt "${FM_FAKE_HERDR_FAILS:-0}" ] || exit 1
exit 0
SH
  chmod +x "$dir/fakebin/herdr"
  printf '%s\n' "$dir"
}

# report <case-dir> <payload> <mode> [env assignments...]: run the script as the
# hook would, with the payload on stdin and a pane environment, and no wait.
report() {
  local dir=$1 payload=$2 mode=$3
  shift 3
  printf '%s' "$payload" | env -u CLAUDE_CONFIG_DIR -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir" HERDR_BIN_PATH="$dir/fakebin/herdr" \
    HERDR_ENV=1 HERDR_PANE_ID=w1:p7 FM_CLAUDE_RESUME_REPORT_DELAY=0 \
    "$@" "$SCRIPT" report "$dir/state" task-a "$mode"
}

payload() { printf '{"session_id":"%s","source":"startup"}' "${1:-$SID}"; }

# The first logged call as one line of unit-separated arguments.
call() { sed -n "${2:-1}p" "$1/herdr.log"; }

test_bypass_report_carries_the_flag_and_resume_id() {
  local dir line
  dir=$(make_case bypass)
  report "$dir" "$(payload)" bypass || fail "the report must never fail the worker"
  line=$(call "$dir")
  assert_contains "$line" "pane"$'\x1f'"report-agent-session"$'\x1f'"w1:p7"$'\x1f' "the report must name the pane"
  assert_contains "$line" "--source"$'\x1f'"herdr:claude"$'\x1f' "the report must come from the Claude source"
  assert_contains "$line" "--agent"$'\x1f'"claude"$'\x1f' "the report must name the agent"
  assert_contains "$line" "--agent-session-id"$'\x1f'"$SID"$'\x1f' "the report must name the session"
  assert_contains "$line" "--"$'\x1f'"env"$'\x1f'"claude"$'\x1f'"--dangerously-skip-permissions"$'\x1f'"--resume"$'\x1f'"$SID"$'\x1f' \
    "the resume command must be claude with the bypass flag resuming this session, with no account for the ordinary one"
  assert_not_contains "$line" "CLAUDE_CONFIG_DIR" "the ordinary account needs no account assignment"
  case "$line" in *"--seq"$'\x1f'[0-9]*$'\x1f'*) ;; *) fail "the report must carry a numeric sequence: $line" ;; esac
  [ "$(cat "$dir/state/task-a.claude-resume")" = "$SID ok" ] || fail "a delivered report must be recorded"
  pass "resume report: a bypass worker reports claude with its permission flag resuming its own session"
}

test_account_and_auto_mode_ride_the_resume_command() {
  local dir line
  dir=$(make_case account)
  report "$dir" "$(payload)" auto CLAUDE_CONFIG_DIR=/accounts/second || fail "the report must never fail the worker"
  line=$(call "$dir")
  assert_contains "$line" "--"$'\x1f'"env"$'\x1f'"CLAUDE_CONFIG_DIR=/accounts/second"$'\x1f'"claude"$'\x1f'"--permission-mode"$'\x1f'"auto"$'\x1f'"--resume"$'\x1f'"$SID"$'\x1f' \
    "the worker's own account and the auto permission mode must ride the resume command"
  pass "resume report: the worker's own account and the auto mode ride the resume command"
}

test_nothing_is_sent_when_it_cannot_be_safe() {
  local dir
  dir=$(make_case skip)
  printf '%s' "$(payload)" | env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir" HERDR_BIN_PATH="$dir/fakebin/herdr" FM_CLAUDE_RESUME_REPORT_DELAY=0 \
    "$SCRIPT" report "$dir/state" task-a bypass || fail "a pane outside Herdr must be a quiet no-op"
  printf '%s' "$(payload)" | env -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir" HERDR_BIN_PATH="$dir/fakebin/herdr" HERDR_ENV=1 FM_CLAUDE_RESUME_REPORT_DELAY=0 \
    "$SCRIPT" report "$dir/state" task-a bypass || fail "a missing pane id must be a quiet no-op"
  report "$dir" '{"session_id":"not a session"}' bypass || fail "an unusable session id must be a quiet no-op"
  report "$dir" '{}' bypass || fail "a payload without a session id must be a quiet no-op"
  report "$dir" 'garbage' bypass || fail "an unparseable payload must be a quiet no-op"
  report "$dir" "$(payload)" strict || fail "an unknown permission mode must be a quiet no-op"
  report "$dir" "$(payload)" bypass CLAUDE_CONFIG_DIR="/accounts/o'brien" || fail "an apostrophe must be a quiet no-op"
  [ ! -s "$dir/herdr.log" ] || fail "something was sent that could not be safe: $(cat "$dir/herdr.log")"
  [ ! -e "$dir/state/task-a.claude-resume" ] || fail "a skipped report must leave no outcome record"
  pass "resume report: nothing is sent outside Herdr, for an unusable session, an unknown mode, or an apostrophe"
}

test_a_failed_report_is_retried_once_then_recorded() {
  local dir calls
  dir=$(make_case retry)
  report "$dir" "$(payload)" bypass FM_FAKE_HERDR_FAILS=1 || fail "a failed report must never fail the worker"
  calls=$(cat "$dir/herdr.calls")
  [ "$calls" = 2 ] || fail "one failure should be retried once, got $calls calls"
  [ "$(cat "$dir/state/task-a.claude-resume")" = "$SID ok" ] || fail "the retry's delivery must be recorded"
  dir=$(make_case giveup)
  report "$dir" "$(payload)" bypass FM_FAKE_HERDR_FAILS=9 || fail "a failed report must never fail the worker"
  [ "$(cat "$dir/herdr.calls")" = 2 ] || fail "a report must give up after one retry"
  [ "$(cat "$dir/state/task-a.claude-resume")" = "$SID failed" ] || fail "a report that never landed must be recorded as failed"
  pass "resume report: a failed report is retried once, then recorded as failed, and never fails the worker"
}

test_bypass_report_carries_the_flag_and_resume_id
test_account_and_auto_mode_ride_the_resume_command
test_nothing_is_sent_when_it_cannot_be_safe
test_a_failed_report_is_retried_once_then_recorded

echo "# all fm-claude-resume-report tests passed"
