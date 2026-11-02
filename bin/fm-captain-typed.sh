#!/usr/bin/env bash
# fm-captain-typed.sh - the typing detector for captain-driven crews.
#
# Usage: fm-captain-typed.sh <state-dir> <task-id>      (prompt payload on stdin)
#
# Wired by bin/fm-spawn.sh as a second UserPromptSubmit hook command on a Claude
# crewmate or scout. Claude Code hands each hook the submitted prompt as JSON on
# stdin (`{"prompt": "..."}`); a payload that is not JSON is read as the prompt
# itself. When the prompt is not Firstmate's own input, a person typed it, and
# the only thing this script does is touch state/<task-id>.captain-typed, whose
# mtime bin/fm-driver-lib.sh reads as the last time the captain typed to that
# crew.
#
# Firstmate's own input is: a prompt that opens with the invisible operational
# marker, the constant steering doorbell (`: Firstmate instruction waiting`), an
# operational-input doorbell whose record sits in this home's own inbox
# (fm_operational_doorbell_kind, so a pasted copy of a doorbell with no record
# behind it counts as typed), and a system notice that opens with a
# <system-reminder> or <task-notification> tag. Everything else, including a
# slash command, counts as typed.
#
# EVIDENCE ONLY. This script never writes the driver mark, never clears it, and
# never wakes anyone: the evidence file feeds the drain's proposal line and the
# one-day bounds, and a leader decides whether to mark the crew with
# bin/fm-driver.sh. It prints nothing, because a UserPromptSubmit hook's
# standard output is added to the conversation, and it always exits 0 so a
# failure can never break the harness's own prompt handling.
#
# Claude only. A harness without a prompt-submit hook leaves no evidence, which
# reads as "unknown", never as "the captain did not type".
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE=${1:-}
ID=${2:-}

# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"

[ -n "$STATE" ] && [ -d "$STATE" ] || exit 0
fm_driver_id_valid "$ID" || exit 0
meta="${STATE%/}/$ID.meta"
[ -f "$meta" ] && [ ! -L "$meta" ] || exit 0
[ "$(fm_driver_get "$STATE" "$ID" kind)" != secondmate ] || exit 0

payload=$(cat 2>/dev/null; printf x)
payload=${payload%x}
prompt=$payload
if command -v jq >/dev/null 2>&1 \
  && printf '%s' "$payload" | jq -e 'type == "object"' >/dev/null 2>&1; then
  # A JSON object is the hook payload, so only its prompt field is the text;
  # an object with no prompt is no prompt at all, never typed JSON.
  prompt=$(printf '%s' "$payload" | jq -r '.prompt // ""' 2>/dev/null) || exit 0
fi

# Leading whitespace is not part of what the harness classified.
trimmed=${prompt#"${prompt%%[![:space:]]*}"}
[ -n "$trimmed" ] || exit 0

case "$trimmed" in
  "$FM_OPERATIONAL_MARK"*) exit 0 ;;
  ': Firstmate instruction waiting:'*) exit 0 ;;
  '<system-reminder>'*|'<task-notification>'*) exit 0 ;;
esac
# shellcheck disable=SC2034  # Output variable of the record-backed classifier.
if fm_operational_doorbell_kind "$trimmed" "$STATE" doorbell_kind; then
  exit 0
fi

evidence="${STATE%/}/$ID.captain-typed"
[ ! -L "$evidence" ] || exit 0
touch -- "$evidence" 2>/dev/null || true
exit 0
