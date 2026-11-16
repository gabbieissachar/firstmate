#!/usr/bin/env bash
# fm-install-agent-tools.sh - install the user-level fleet commands, the fleet
# messaging skill and the Claude hooks for fm-who, fm-ask and fm-session.
#
# Usage: fm-install-agent-tools.sh [--config-dir <dir>]...
#
# Claude Code reads its hooks from the settings.json of its own config dir, which
# is ~/.claude unless the session runs with CLAUDE_CONFIG_DIR. A hook installed in
# one config dir does nothing for a session that runs under another, so the hooks
# and the skill go into every config dir in use:
#   - ~/.claude, always;
#   - $CLAUDE_CONFIG_DIR, when this shell sets it;
#   - every ~/.claude-<suffix> directory that already holds a settings.json
#     (for example ~/.claude-personal);
#   - each directory named with --config-dir, which is how to cover one that is
#     elsewhere. It is created when missing.
# Each directory covered is printed. FM_INSTALL_CLAUDE_SETTINGS (tests and labs)
# replaces the first three with one settings file and no discovery.
set -euo pipefail
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SOURCE_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)
INSTALL_HOME=${HOME:?HOME is required}
LOCAL_BIN=${FM_INSTALL_BIN:-$INSTALL_HOME/.local/bin}

extra_dirs=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config-dir) [ "$#" -ge 2 ] && [ -n "$2" ] || { echo 'usage: fm-install-agent-tools.sh [--config-dir <dir>]...' >&2; exit 1; }
      extra_dirs+=("$2"); shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo 'usage: fm-install-agent-tools.sh [--config-dir <dir>]...' >&2; exit 1 ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo 'fm-install-agent-tools: jq is required' >&2; exit 1; }

link_owned() {
  local target=$1 source=$2
  if [ -e "$target" ] || [ -L "$target" ]; then
    [ -L "$target" ] && [ "$(readlink "$target")" = "$source" ] && return 0
    printf 'fm-install-agent-tools: refusing to replace existing %s\n' "$target" >&2; return 1
  fi
  ln -s "$source" "$target"
}

# Settings files and skill directories to cover, as parallel lists.
settings_list=()
skills_list=()
add_target() {  # <settings-file> <skills-dir>
  local i
  for i in "${!settings_list[@]}"; do
    [ "${settings_list[$i]}" != "$1" ] || return 0
  done
  settings_list+=("$1")
  skills_list+=("$2")
}
add_config_dir() {  # <config-dir>
  local dir=${1%/}
  add_target "$dir/settings.json" "$dir/skills"
}

if [ -n "${FM_INSTALL_CLAUDE_SETTINGS:-}" ]; then
  add_target "$FM_INSTALL_CLAUDE_SETTINGS" "${FM_INSTALL_CLAUDE_SKILLS:-$INSTALL_HOME/.claude/skills}"
else
  add_target "$INSTALL_HOME/.claude/settings.json" "${FM_INSTALL_CLAUDE_SKILLS:-$INSTALL_HOME/.claude/skills}"
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    add_config_dir "$CLAUDE_CONFIG_DIR"
  fi
  for candidate in "$INSTALL_HOME"/.claude-*; do
    [ -d "$candidate" ] && [ -f "$candidate/settings.json" ] || continue
    add_config_dir "$candidate"
  done
fi
for candidate in ${extra_dirs[@]+"${extra_dirs[@]}"}; do
  add_config_dir "$candidate"
done

mkdir -p "$LOCAL_BIN"
link_owned "$LOCAL_BIN/fm-who" "$SOURCE_ROOT/bin/fm-who.sh"
link_owned "$LOCAL_BIN/fm-ask" "$SOURCE_ROOT/bin/fm-ask.sh"
link_owned "$LOCAL_BIN/fm-session" "$SOURCE_ROOT/bin/fm-session.sh"
link_owned "$LOCAL_BIN/fm-sendmessage-guard.sh" "$SOURCE_ROOT/bin/fm-sendmessage-guard.sh"

# The hooks, each added once:
#   - SendMessage guard: redirects a SendMessage to a fleet role to fm-ask;
#   - fm-session hook --claude (UserPromptSubmit): shows a registered plain
#     session its fm-ask requests and the answers to requests it sent;
#   - fm-session hook --claude-wake (Stop, asyncRewake): starts a turn in an idle
#     session when one of those lands. Its timeout is 604800 s (seven days), and
#     the hook ends itself a little before it. The primary auto-arm hook keeps
#     its separate 28800 s timeout. Unlike the other two, a re-run also rewrites
#     an existing wake hook (same command string) to this entry in place, so an
#     install made with an older timeout converges; no other hook is touched.
guard_hook="$LOCAL_BIN/fm-sendmessage-guard.sh --claude"
session_hook="$LOCAL_BIN/fm-session hook --claude"
wake_hook="$LOCAL_BIN/fm-session hook --claude-wake"
# shellcheck disable=SC2016
JQ_HOOKS='
  def add_event($event; $matcher; $entry):
    if any(.hooks[$event][]?; any(.hooks[]?; .type == "command" and .command == $entry.command))
    then . else .hooks[$event] += [($entry | if $matcher == "" then {hooks: [.]} else {matcher: $matcher, hooks: [.]} end)] end;
  def refresh_event($event; $entry):
    (.hooks[$event][]?.hooks[]? | select(.type == "command" and .command == $entry.command)) |= (. + $entry);
  {type: "command", command: $wake, asyncRewake: true, timeout: 604800} as $wake_entry
  | .hooks = (.hooks // {})
  | .hooks.PreToolUse = (.hooks.PreToolUse // [])
  | .hooks.UserPromptSubmit = (.hooks.UserPromptSubmit // [])
  | .hooks.Stop = (.hooks.Stop // [])
  | add_event("PreToolUse"; "SendMessage"; {type: "command", command: $guard})
  | add_event("UserPromptSubmit"; ""; {type: "command", command: $session})
  | add_event("Stop"; ""; $wake_entry)
  | refresh_event("Stop"; $wake_entry)
'
for i in "${!settings_list[@]}"; do
  settings=${settings_list[$i]}
  mkdir -p "$(dirname "$settings")" "${skills_list[$i]}"
  link_owned "${skills_list[$i]}/fm-fleet-messaging" "$SOURCE_ROOT/skills/fm-fleet-messaging"
  [ -e "$settings" ] || printf '{}\n' > "$settings"
  tmp=$(mktemp "${settings}.XXXXXX")
  if ! jq --arg guard "$guard_hook" --arg session "$session_hook" --arg wake "$wake_hook" "$JQ_HOOKS" "$settings" > "$tmp"; then
    rm -f "$tmp"
    printf 'fm-install-agent-tools: could not update %s (is it valid JSON?)\n' "$settings" >&2
    exit 1
  fi
  mv "$tmp" "$settings"
  printf 'Claude hooks installed in %s\n' "$settings"
done

profile=${FM_INSTALL_PROFILE:-$INSTALL_HOME/.profile}; mkdir -p "$(dirname "$profile")"; touch "$profile"
# shellcheck disable=SC2016
grep -Fqx 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' "$profile" || printf '%s\n' 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' >> "$profile"
# shellcheck disable=SC2016
grep -Fqx 'export PATH="$HOME/.local/bin:$PATH"' "$profile" || printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' >> "$profile"
printf 'installed fleet tools in %s and Claude hooks in %s config location(s)\n' "$LOCAL_BIN" "${#settings_list[@]}"
printf 'A Claude session that is already running may need a restart to load new hooks.\n'
