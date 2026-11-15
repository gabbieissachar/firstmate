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
  jq -e --arg command "$FAKE_HOME/.local/bin/fm-session hook --claude-wake" '
    ([.hooks.Stop[] | .hooks[] | select(.command == $command and .asyncRewake == true and .timeout == 604800)] | length) == 1
  ' "$FAKE_HOME/.claude/settings.json" >/dev/null || fail "the wake hook must be installed exactly once as a background Stop hook"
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

has_hooks() {  # <settings-file>  exactly one prompt hook, one wake hook, one guard
  jq -e --arg bin "$MULTI_HOME/.local/bin" '
    ([.hooks.UserPromptSubmit[]?.hooks[]? | select(.command == ($bin + "/fm-session hook --claude"))] | length) == 1 and
    ([.hooks.Stop[]?.hooks[]? | select(.command == ($bin + "/fm-session hook --claude-wake") and .asyncRewake == true)] | length) == 1 and
    ([.hooks.PreToolUse[]? | select(.matcher == "SendMessage")] | length) == 1
  ' "$1" >/dev/null
}

test_installer_covers_every_claude_config_dir_in_use() {
  local out
  MULTI_HOME="$TMP_ROOT/multi"
  mkdir -p "$MULTI_HOME/.claude-personal" "$MULTI_HOME/.claude-bare" "$MULTI_HOME/elsewhere" "$MULTI_HOME/env-dir"
  printf '%s\n' '{"permissions":{"allow":["Bash"]}}' > "$MULTI_HOME/.claude-personal/settings.json"
  : > "$MULTI_HOME/.claude.json"

  out=$(HOME="$MULTI_HOME" FM_INSTALL_PROFILE="$TMP_ROOT/multi-profile" CLAUDE_CONFIG_DIR="$MULTI_HOME/env-dir" \
    "$ROOT/bin/fm-install-agent-tools.sh" --config-dir "$MULTI_HOME/elsewhere" 2>&1) || fail "installer failed: $out"
  HOME="$MULTI_HOME" FM_INSTALL_PROFILE="$TMP_ROOT/multi-profile" CLAUDE_CONFIG_DIR="$MULTI_HOME/env-dir" \
    "$ROOT/bin/fm-install-agent-tools.sh" --config-dir "$MULTI_HOME/elsewhere" >/dev/null 2>&1 || fail "second installer run failed"

  for dir in .claude .claude-personal elsewhere env-dir; do
    has_hooks "$MULTI_HOME/$dir/settings.json" || fail "$dir must carry each hook exactly once after two runs"
    assert_equals "$ROOT/skills/fm-fleet-messaging" "$(readlink "$MULTI_HOME/$dir/skills/fm-fleet-messaging")" \
      "$dir must get the fleet skill"
    assert_contains "$out" "Claude hooks installed in $MULTI_HOME/$dir/settings.json" "the installer names $dir"
  done
  jq -e '.permissions.allow == ["Bash"]' "$MULTI_HOME/.claude-personal/settings.json" >/dev/null ||
    fail "existing settings in a discovered config dir must be preserved"
  assert_absent "$MULTI_HOME/.claude-bare/settings.json" "a ~/.claude-* directory without settings.json is not a config dir in use"
  assert_absent "$MULTI_HOME/.claude.json/settings.json" "a file next to the config dirs is left alone"
  pass "the installer covers ~/.claude, \$CLAUDE_CONFIG_DIR, ~/.claude-* with settings and --config-dir, each once"
}

fm_test_run test_installer_converges_links_settings_and_profile test_installer_covers_every_claude_config_dir_in_use
