#!/usr/bin/env bash
# fm-sendmessage-guard.test.sh - Claude fleet-recipient guard behavior.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-sendmessage-guard)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config"
cd "$TMP_ROOT"

run_guard() {
  local payload=$1 err=$TMP_ROOT/guard.err out status
  set +e
  out=$(FM_MAIN_HOME="$HOME_DIR" FM_TASK_INBOX='' \
    "$ROOT/bin/fm-sendmessage-guard.sh" --claude <<<"$payload" 2>"$err")
  status=$?
  set -e
  printf '%s\t%s\n' "$status" "$out"
}

test_fleet_names_are_denied_with_a_durable_redirect() {
  local result status output
  result=$(run_guard '{"tool_input":{"to":"leader-lab [a72d64]"}}')
  status=${result%%$'\t'*}
  output=${result#*$'\t'}
  expect_code 2 "$status" "a fleet-shaped Claude recipient must be denied"
  assert_equals '' "$output" "the guard must not write a permission payload to stdout"
  assert_contains "$(cat "$TMP_ROOT/guard.err")" 'permissionDecision' "the guard must return a Claude deny decision"
  assert_contains "$(cat "$TMP_ROOT/guard.err")" 'fm-ask leader-lab' "the guard must name the durable fm-ask redirect"
  pass "fleet-shaped SendMessage recipients are redirected to fm-ask"
}

test_firstmate_aliases_and_resolved_roles_are_denied() {
  local result status output
  for payload in \
    '{"tool_input":{"to":"big-boss"}}' \
    '{"tool_input":{"recipient":"firstmate"}}'; do
    result=$(run_guard "$payload")
    status=${result%%$'\t'*}
    output=${result#*$'\t'}
    expect_code 2 "$status" "resolved fleet roles must be denied"
    assert_equals '' "$output" "resolved role denial must stay on stderr"
  done
  pass "Firstmate aliases and fm-who-resolved labels are denied"
}

test_nonfleet_recipients_fail_open() {
  local result status output
  for payload in \
    '{"tool_input":{"to":"own-subagent"}}' \
    '{"tool_input":{"to":"teammate-1"}}' \
    '{"tool_input":{"to":"pmos-33"}}'; do
    result=$(run_guard "$payload")
    status=${result%%$'\t'*}
    output=${result#*$'\t'}
    expect_code 0 "$status" "ordinary Claude recipients must pass through"
    assert_equals '' "$output" "ordinary recipients must produce no stdout"
    assert_equals '' "$(cat "$TMP_ROOT/guard.err")" "ordinary recipients must produce no denial"
  done
  pass "ordinary Claude recipients remain available to SendMessage"
}

fm_test_run \
  test_fleet_names_are_denied_with_a_durable_redirect \
  test_firstmate_aliases_and_resolved_roles_are_denied \
  test_nonfleet_recipients_fail_open
