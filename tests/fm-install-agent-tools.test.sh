#!/usr/bin/env bash
# fm-install-agent-tools.test.sh - isolated user-tool installation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-install-agent-tools)
FAKE_HOME="$TMP_ROOT/home"
PROFILE="$TMP_ROOT/profile"
mkdir -p "$FAKE_HOME/.claude"
printf '%s\n' '{"permissions":{"allow":["Read"]}}' > "$FAKE_HOME/.claude/settings.json"

run_installer() {
  HOME="$FAKE_HOME" SHELL=/bin/zsh FM_INSTALL_PROFILE="$PROFILE" \
    "$ROOT/bin/fm-install-agent-tools.sh" >/dev/null
}

test_installer_converges_links_settings_and_profile() {
  local command="$FAKE_HOME/.local/bin/fm-sendmessage-guard.sh --claude"
  run_installer
  run_installer

  assert_equals "$ROOT/bin/fm-who.sh" "$(readlink "$FAKE_HOME/.local/bin/fm-who")" \
    "fm-who must link to the checked-out implementation"
  assert_equals "$ROOT/bin/fm-ask.sh" "$(readlink "$FAKE_HOME/.local/bin/fm-ask")" \
    "fm-ask must link to the checked-out implementation"
  assert_equals "$ROOT/bin/fm-session.sh" "$(readlink "$FAKE_HOME/.local/bin/fm-session")" \
    "fm-session must link to the checked-out implementation"
  assert_equals "$ROOT/bin/fm-sendmessage-guard.sh" "$(readlink "$FAKE_HOME/.local/bin/fm-sendmessage-guard.sh")" \
    "the guard must link to the checked-out implementation"
  assert_equals "$ROOT/skills/fm-fleet-messaging" "$(readlink "$FAKE_HOME/.claude/skills/fm-fleet-messaging")" \
    "the public fleet skill must be installed into Claude's skill directory"
  jq -e --arg command "$command" '
    .permissions.allow == ["Read"] and
    ([.hooks.PreToolUse[] | select(.matcher == "SendMessage") | .hooks[] | select(.command == $command)] | length) == 1
  ' "$FAKE_HOME/.claude/settings.json" >/dev/null || fail "settings.json was not preserved and updated exactly once"
  jq -e --arg command "$FAKE_HOME/.local/bin/fm-session hook --claude" '
    ([.hooks.UserPromptSubmit[] | .hooks[] | select(.command == $command)] | length) == 1
  ' "$FAKE_HOME/.claude/settings.json" >/dev/null || fail "the session hook must be installed exactly once"
  # shellcheck disable=SC2016
  assert_grep 'export PATH="$HOME/.local/bin:$PATH"' "$PROFILE" "profile must expose the installed commands"
  # shellcheck disable=SC2016
  assert_grep 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' "$PROFILE" "profile must expose the main Firstmate home"
  # shellcheck disable=SC2016
  [ "$(grep -Fc 'export PATH="$HOME/.local/bin:$PATH"' "$PROFILE")" -eq 1 ] || fail "PATH export was duplicated"
  # shellcheck disable=SC2016
  [ "$(grep -Fc 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' "$PROFILE")" -eq 1 ] || fail "FM_MAIN_HOME export was duplicated"
  pass "the user installer converges links, the Claude hook, and shell identity settings"
}

fm_test_run test_installer_converges_links_settings_and_profile
