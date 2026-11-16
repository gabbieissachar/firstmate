#!/usr/bin/env bash
# fm-task-inbox-ack.sh <number> - acknowledge one steering-inbox record.
#
# The worker's acknowledgement is moving the record into handled/
# (bin/fm-task-inbox-lib.sh owns the contract). This is the one command a
# Claude worker is pre-approved to run for that, so it validates everything
# itself instead of trusting its caller:
#   - exactly one argument, either digits (001) or digits plus .msg (001.msg);
#     nothing else is accepted, so no path, no option, and no second operand
#   - the inbox is $FM_TASK_INBOX, which must name an existing directory
#   - the record must be a regular, non-symlink file directly inside it
#   - handled/ must be a real directory inside it (created when absent)
# A record that is already gone is a success, so a late or repeated
# acknowledgement never fails. Refusals print one line on stderr and exit 2.
set -u

refuse() {
  printf 'fm-task-inbox-ack: %s\n' "$1" >&2
  exit 2
}

[ "$#" -eq 1 ] || refuse "expected exactly one argument: a record number such as 001"
number=${1%.msg}
case "$number" in
  ''|*[!0-9]*) refuse "the argument must be a record number such as 001 or 001.msg" ;;
esac

inbox=${FM_TASK_INBOX:-}
[ -n "$inbox" ] || refuse "FM_TASK_INBOX is not set"
[ -d "$inbox" ] || refuse "FM_TASK_INBOX is not an existing directory"

record="$inbox/$number.msg"
if [ -L "$record" ]; then
  refuse "$number.msg is a symlink, not an inbox record"
fi
if [ ! -e "$record" ]; then
  printf 'fm-task-inbox-ack: %s.msg is not in the inbox; nothing to do\n' "$number"
  exit 0
fi
[ -f "$record" ] || refuse "$number.msg is not a regular file"

handled="$inbox/handled"
if [ -L "$handled" ]; then
  refuse "handled/ is a symlink"
fi
mkdir -p "$handled" || refuse "cannot create handled/"
[ -d "$handled" ] || refuse "handled/ is not a directory"

if mv -- "$record" "$handled/"; then
  exit 0
fi
# A concurrent acknowledgement may have moved it between the check and the mv.
[ ! -e "$record" ] || refuse "could not move $number.msg into handled/"
exit 0
