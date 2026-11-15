#!/usr/bin/env bash
# Wait for one unhandled steering-inbox record and ask Claude to start a turn.
# This runs as an asynchronous Claude Stop hook. It never types into the pane:
# Claude's asyncRewake mechanism starts the turn after this hook exits 2.
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
# shellcheck source=bin/fm-session-lib.sh
. "$SCRIPT_DIR/fm-session-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"

[ "${CLAUDE_CODE_SESSION_ATTENDED:-1}" != 0 ] || exit 0
INBOX=${FM_TASK_INBOX:-}
[ -n "$INBOX" ] && [ -d "$INBOX" ] || exit 0

OWNER_DIR="$INBOX/.wake-owner"
OWNER_PID="$OWNER_DIR/pid"
WOKEN="$INBOX/.woken"
MAX_SECS=${FM_TASK_INBOX_WAKE_MAX_SECS:-28500}
case "$MAX_SECS" in ''|*[!0-9]*) MAX_SECS=28500 ;; esac

claim_owner() {
  local old
  if mkdir "$OWNER_DIR" 2>/dev/null; then
    printf '%s\n' "$$" > "$OWNER_PID" || return 1
    return 0
  fi
  old=$(cat "$OWNER_PID" 2>/dev/null || true)
  case "$old" in
    ''|*[!0-9]*) : ;;
    *) kill -0 "$old" 2>/dev/null && return 1 ;;
  esac
  rmdir "$OWNER_DIR" 2>/dev/null || return 1
  mkdir "$OWNER_DIR" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$OWNER_PID" || return 1
}

claim_record() {  # <record-path>
  local base=${1##*/}
  if grep -Fqx "$base" "$WOKEN" 2>/dev/null; then
    return 1
  fi
  printf '%s\n' "$base" >> "$WOKEN" 2>/dev/null || return 1
  return 0
}

next_record() {
  local record base
  while IFS= read -r record; do
    base=${record##*/}
    grep -Fqx "$base" "$WOKEN" 2>/dev/null && continue
    printf '%s' "$record"
    return 0
  done < <(find "$INBOX" -maxdepth 1 -type f -name '*.msg' -print 2>/dev/null | sort -n)
  return 1
}

claim_owner || exit 0
cleanup() { rmdir "$OWNER_DIR" 2>/dev/null || true; }
trap cleanup EXIT HUP INT TERM

start=$(date +%s)
while :; do
  fm_session_waiter_harness_alive || exit 0
  if record=$(next_record) && claim_record "$record"; then
    fm_task_inbox_doorbell_line "$record"
    exit 2
  fi
  now=$(date +%s)
  [ $((now - start)) -lt "$MAX_SECS" ] || exit 0
  fm_session_waiter_tick
done
# End of waiter.
