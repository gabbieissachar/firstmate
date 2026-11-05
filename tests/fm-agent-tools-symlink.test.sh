#!/usr/bin/env bash
# fm-agent-tools-symlink.test.sh - installed fleet commands follow symlinks.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agent-tools-symlink)
FAKE_HOME="$TMP_ROOT/home"
PROFILE="$TMP_ROOT/profile"
mkdir -p "$FAKE_HOME/.claude" "$FAKE_HOME/state" "$FAKE_HOME/data" "$FAKE_HOME/config"
printf '%s\n' '{}' > "$FAKE_HOME/.claude/settings.json"

run_installer() {
  HOME="$FAKE_HOME" FM_INSTALL_PROFILE="$PROFILE" \
    "$ROOT/bin/fm-install-agent-tools.sh" >/dev/null
}

run_command() {
  local output_file=$1
  shift
  set +e
  HOME="$FAKE_HOME" FM_MAIN_HOME="$FAKE_HOME" "$@" >"$output_file" 2>&1
  RUN_STATUS=$?
  set -e
}

test_installed_commands_start_through_symlinks() {
  local output_file="$TMP_ROOT/output"
  run_installer

  run_command "$output_file" "$FAKE_HOME/.local/bin/fm-who" --help
  expect_code 1 "$RUN_STATUS" "installed fm-who reports usage"
  assert_grep 'usage: fm-who.sh' "$output_file" "installed fm-who starts through its symlink"

  run_command "$output_file" "$FAKE_HOME/.local/bin/fm-ask" --help
  expect_code 1 "$RUN_STATUS" "installed fm-ask reports usage"
  assert_grep 'usage: fm-ask.sh' "$output_file" "installed fm-ask starts through its symlink"

  run_command "$output_file" "$FAKE_HOME/.local/bin/fm-session" --help
  expect_code 1 "$RUN_STATUS" "installed fm-session reports usage"
  assert_grep 'usage: fm-session.sh' "$output_file" "installed fm-session starts through its symlink"

  run_command "$output_file" "$FAKE_HOME/.local/bin/fm-sendmessage-guard.sh" --claude \
    <<< '{"tool_input":{"to":"leader-lab"}}'
  expect_code 2 "$RUN_STATUS" "installed guard denies a fleet role"
  assert_grep 'permissionDecision' "$output_file" "installed guard starts through its symlink"
  if grep -q 'No such file or directory' "$output_file"; then
    fail "installed fleet commands must not report missing sibling files"
  fi
  pass "installed fleet commands resolve their real script directory through symlinks"
}

fm_test_run test_installed_commands_start_through_symlinks
