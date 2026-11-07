#!/usr/bin/env bash
# fm-reply-mark.sh - record a captain's reply mark on a task's own record.
#
# Usage: fm-reply-mark.sh <task-id> in|out|clear <turn> --source reader|card
#        fm-reply-mark.sh --help
#
# A reply mark says that one turn of a session transcript belongs to a task
# (`in`), does not (`out`), or that an earlier mark on that turn is withdrawn
# (`clear`). It is the captain's correction of the Tasks board's reply matching,
# kept on the task's own record so it outlives the worker and the reader.
#
# The record is `data/<task-id>/reply-marks.jsonl` in the home that owns the
# task: `data/<id>/` already holds the task's brief and report and survives
# teardown, and a task with no worker (a held captain call) has a backlog row
# but may have no such directory, so this command creates it. One call appends
# exactly one JSON line and prints it:
#   {"turn":"2d824621:6ba04dfa:reply","mark":"in","at":1793985000,"by":"card"}
# `turn` is the transcript turn id (the first 8 characters of the session file
# and of the message uuid, then `reply` or `in`, joined by colons; 1 to 80 of
# A-Za-z0-9:._-), `mark` is in, out or clear, `at` is the UTC Unix time of the
# call, and `by` is the --source: reader or card. Readers fold the file with
# the LAST line per turn winning. The command accepts no reply text and stores
# none: the only free values are the validated turn id and the task id.
#
# The task must exist in this home's backlog (a Done row still within the
# retention window counts), so a mark can never be filed against a task that
# another home owns; a missing task writes nothing. An append is serialized by
# a per-task lock (state/.reply-marks-<id>.lock, bin/fm-wake-lib.sh's lock
# helpers) so concurrent marks each leave one whole line. The supervision branch
# is refused (exit 6, bin/fm-lease-lib.sh's role partition): a mark records the
# captain's own call from the reader or a card, and the branch never makes it.
#
# Exit codes: 0 appended; 1 refused or failed (missing task, unreadable backlog,
# unwritable record); 2 usage; 6 the supervision branch may not write marks.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}" >&2
  exit 2
}

die() {
  printf 'fm-reply-mark: %s\n' "$1" >&2
  exit "${2:-1}"
}

case "${1:-}" in
  -h|--help) usage ;;
esac

[ "$#" -eq 5 ] || usage
ID=$1 MARK=$2 TURN=$3
[ "$4" = --source ] || usage
BY=$5

case "$ID" in
  ''|.*|*[!A-Za-z0-9._-]*) die "task id must be a non-empty privacy-safe slug: $ID" 2 ;;
esac
case "$MARK" in
  in|out|clear) ;;
  *) die "mark must be in, out or clear: $MARK" 2 ;;
esac
case "$BY" in
  reader|card) ;;
  *) die "--source must be reader or card: $BY" 2 ;;
esac
case "$TURN" in
  ''|*[!A-Za-z0-9:._-]*) die "turn must be 1 to 80 characters of A-Za-z0-9:._-: $TURN" 2 ;;
esac
[ "${#TURN}" -le 80 ] || die "turn must be 1 to 80 characters of A-Za-z0-9:._-" 2

# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

fm_lease_forbid_branch "reply mark"

command -v tasks-axi >/dev/null 2>&1 || die "tasks-axi is not on PATH"
fm_tasks_axi_compatible || die "compatible tasks-axi is required"
if ! fm_backlog_row_probe "$DATA" "$ID"; then
  if [ "${FM_BACKLOG_ROW_RESULT:-}" = not_found ]; then
    die "no task $ID in this home's backlog (data directory $DATA); a mark is filed in the home that owns the task"
  fi
  die "could not read task $ID from this home's backlog: ${FM_BACKLOG_ROW_ERROR:-unknown error}"
fi

DIR="$DATA/$ID"
FILE="$DIR/reply-marks.jsonl"
[ ! -L "$DIR" ] && [ ! -L "$FILE" ] || die "$DIR or its mark file is a symlink; refusing to write through it"
mkdir -p -- "$DIR" || die "cannot create $DIR"

AT=$(date +%s)
LINE=$(printf '{"turn":"%s","mark":"%s","at":%s,"by":"%s"}' "$TURN" "$MARK" "$AT" "$BY")

LOCK="$STATE/.reply-marks-$ID.lock"
[ -d "$STATE" ] || die "no state directory at $STATE"
fm_lock_acquire_wait_max "$LOCK" 15 || die "another mark for $ID is being written; retry"
if ! printf '%s\n' "$LINE" >> "$FILE"; then
  fm_lock_release "$LOCK"
  die "cannot append to $FILE"
fi
fm_lock_release "$LOCK"
printf '%s\n' "$LINE"
