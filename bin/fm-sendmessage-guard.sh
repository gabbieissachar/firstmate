#!/usr/bin/env bash
# fm-sendmessage-guard.sh - redirect Claude fleet-role SendMessage calls.
# This guard is intentionally narrow: ordinary Claude peers remain fail-open.
set -u

SCRIPT_PATH=${BASH_SOURCE[0]}
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 1
  SCRIPT_TARGET=$(readlink "$SCRIPT_PATH") || exit 1
  case "$SCRIPT_TARGET" in
    /*) SCRIPT_PATH=$SCRIPT_TARGET ;;
    *) SCRIPT_PATH="$SCRIPT_DIR/$SCRIPT_TARGET" ;;
  esac
done
SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 1

payload=$(cat 2>/dev/null || true)
command -v jq >/dev/null 2>&1 || exit 0
recipient=$(printf '%s' "$payload" | jq -r '.tool_input.to // .tool_input.recipient // .input.to // empty' 2>/dev/null || true)
message=$(printf '%s' "$payload" | jq -r '.tool_input.content // .tool_input.message // .input.content // .input.message // empty' 2>/dev/null || true)
[ -n "$recipient" ] || exit 0
recipient=${recipient% [*]}

fleet_role=0
case "$recipient" in
  big-boss|firstmate|leader-*|leader_*|secondmate-*|secondmate_*|scout-*|scout_*|crewmate-*|crewmate_*|fm-*) fleet_role=1 ;;
esac
if [ "$fleet_role" -eq 0 ]; then
  if FM_ROOT="$SCRIPT_DIR/.." "$SCRIPT_DIR/fm-who.sh" --json "$recipient" >/dev/null 2>&1; then
    fleet_role=1
  fi
fi
[ "$fleet_role" -eq 1 ] || exit 0

printf '%s\n' "fm-sendmessage-guard: SendMessage to '$recipient' is denied; use fm-ask $recipient -- \"$message\" for durable Firstmate delivery." >&2
printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Firstmate fleet roles use fm-ask for durable delivery."}}' >&2
exit 2
