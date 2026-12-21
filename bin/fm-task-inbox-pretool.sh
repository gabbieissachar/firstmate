#!/usr/bin/env bash
# fm-task-inbox-pretool.sh - surface a waiting context-rollover request at a tool
# boundary. A Claude PreToolUse step for ship and scout workers, wired by
# bin/fm-spawn.sh beside the Stop-hook waiter bin/fm-task-inbox-wake.sh.
#
# Why: the waiter starts a turn only after a turn ends, and a worker that waits
# on a shared lock in one long turn never ends one, so a rollover request in its
# steering inbox sat unread until bin/fm-rollover.sh withdrew it. A tool call
# does happen in such a turn (the standard wait is one bounded blocking command,
# reissued), so this step looks at the inbox on every tool call.
#
# What it does: for each record in $FM_TASK_INBOX it has not looked at before,
# it checks whether the record is a context-rollover request
# (fm_task_inbox_is_rollover_request in bin/fm-task-inbox-lib.sh, which owns the
# record format and the notice text). Each record is looked at once, kept in
# $FM_TASK_INBOX/.pretool-seen. When a new request is waiting it prints one
# hookSpecificOutput.additionalContext object with the notice (the doorbell line
# and the exact command that acknowledges each record), which Claude Code adds
# to the worker's context beside the tool's result. Any other record is left
# for the turn boundary, and nothing is printed. It never blocks a tool call,
# never moves a record, and exits 0 on every path, so a fault cannot stop the
# worker; a tool call with an empty inbox costs one directory glob.
#
# Usage: FM_TASK_INBOX=<inbox-dir> fm-task-inbox-pretool.sh   (hook JSON on stdin)
set -u

INBOX=${FM_TASK_INBOX:-}
[ -n "$INBOX" ] && [ -d "$INBOX" ] || exit 0
cat >/dev/null 2>&1 || true

SEEN="$INBOX/.pretool-seen"
FRESH=''
for rec in "$INBOX"/*.msg; do
  [ -f "$rec" ] || continue
  grep -Fqx -- "${rec##*/}" "$SEEN" 2>/dev/null && continue
  FRESH="$FRESH$rec
"
done
[ -n "$FRESH" ] || exit 0

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh" || exit 0
command -v jq >/dev/null 2>&1 || exit 0

REQUESTS=()
while IFS= read -r rec; do
  [ -n "$rec" ] || continue
  if fm_task_inbox_is_rollover_request "$rec"; then
    REQUESTS+=("$rec")
  fi
done <<EOF
$FRESH
EOF

if [ "${#REQUESTS[@]}" -gt 0 ]; then
  text=$(fm_task_inbox_pretool_notice "${REQUESTS[@]}") || text=''
fi
# Every record seen now is recorded, rollover request or not, so it is looked at
# once. A notice that could not be built is not retried.
while IFS= read -r rec; do
  [ -n "$rec" ] || continue
  printf '%s\n' "${rec##*/}" >> "$SEEN" 2>/dev/null || true
done <<EOF
$FRESH
EOF
[ -n "${text:-}" ] || exit 0
jq -n -c --arg t "$text" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $t}}' 2>/dev/null || true
exit 0
