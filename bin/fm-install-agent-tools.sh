#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SOURCE_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)
INSTALL_HOME=${HOME:?HOME is required}
LOCAL_BIN=${FM_INSTALL_BIN:-$INSTALL_HOME/.local/bin}
CLAUDE_SKILLS=${FM_INSTALL_CLAUDE_SKILLS:-$INSTALL_HOME/.claude/skills}
mkdir -p "$LOCAL_BIN" "$CLAUDE_SKILLS"
link_owned() {
  local target=$1 source=$2
  if [ -e "$target" ] || [ -L "$target" ]; then
    [ -L "$target" ] && [ "$(readlink "$target")" = "$source" ] && return 0
    printf 'fm-install-agent-tools: refusing to replace existing %s\n' "$target" >&2; return 1
  fi
  ln -s "$source" "$target"
}
link_owned "$LOCAL_BIN/fm-who" "$SOURCE_ROOT/bin/fm-who.sh"
link_owned "$LOCAL_BIN/fm-ask" "$SOURCE_ROOT/bin/fm-ask.sh"
link_owned "$LOCAL_BIN/fm-session" "$SOURCE_ROOT/bin/fm-session.sh"
link_owned "$LOCAL_BIN/fm-sendmessage-guard.sh" "$SOURCE_ROOT/bin/fm-sendmessage-guard.sh"
link_owned "$CLAUDE_SKILLS/fm-fleet-messaging" "$SOURCE_ROOT/skills/fm-fleet-messaging"
settings=${FM_INSTALL_CLAUDE_SETTINGS:-$INSTALL_HOME/.claude/settings.json}
mkdir -p "$(dirname "$settings")"; [ -e "$settings" ] || printf '{}\n' > "$settings"
command -v jq >/dev/null 2>&1 || { echo 'fm-install-agent-tools: jq is required' >&2; exit 1; }
command_path="$LOCAL_BIN/fm-sendmessage-guard.sh --claude"
tmp=$(mktemp "${settings}.XXXXXX")
jq --arg command "$command_path" '.hooks=(.hooks//{})|.hooks.PreToolUse=(.hooks.PreToolUse//[])|if any(.hooks.PreToolUse[]?; .matcher=="SendMessage" and any(.hooks[]?; .type=="command" and .command==$command)) then . else .hooks.PreToolUse += [{"matcher":"SendMessage","hooks":[{"type":"command","command":$command}]}] end' "$settings" > "$tmp"
mv "$tmp" "$settings"
# The per-prompt hook that shows a registered plain session its fm-ask requests
# (bin/fm-session.sh). It prints nothing for any session that did not register.
session_hook="$LOCAL_BIN/fm-session hook --claude"
tmp=$(mktemp "${settings}.XXXXXX")
jq --arg command "$session_hook" '.hooks=(.hooks//{})|.hooks.UserPromptSubmit=(.hooks.UserPromptSubmit//[])|if any(.hooks.UserPromptSubmit[]?; any(.hooks[]?; .type=="command" and .command==$command)) then . else .hooks.UserPromptSubmit += [{"hooks":[{"type":"command","command":$command}]}] end' "$settings" > "$tmp"
mv "$tmp" "$settings"
profile=${FM_INSTALL_PROFILE:-$INSTALL_HOME/.profile}; mkdir -p "$(dirname "$profile")"; touch "$profile"
# shellcheck disable=SC2016
grep -Fqx 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' "$profile" || printf '%s\n' 'export FM_MAIN_HOME="$HOME/fm-homes/pmos"' >> "$profile"
# shellcheck disable=SC2016
grep -Fqx 'export PATH="$HOME/.local/bin:$PATH"' "$profile" || printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' >> "$profile"
printf 'installed fleet tools in %s and Claude hook in %s\n' "$LOCAL_BIN" "$settings"
