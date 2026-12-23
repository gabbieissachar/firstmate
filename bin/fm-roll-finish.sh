#!/usr/bin/env bash
# fm-roll-finish.sh - finish a context-rollover request in one call: check the
# note, acknowledge the request, and give the ready answer.
#
# Usage: fm-roll-finish.sh <note> [<left-out>]
# <note> is the path the rollover request names for the note or pointer
# document; bin/fm-roll-request-lib.sh owns how the request is found from it.
# <left-out> is a second mate's only: what it deliberately left out, and why,
# which goes on its done line.
#
# It checks first and changes nothing when no roll waits for the request any
# more (bin/fm-roll-request-lib.sh) or when the document would be refused. The
# document checks are the gate's own, run where the gate lives: bin/fm-rollover.sh
# note-check for a worker or a second mate, and bin/fm-primary-control.sh
# note-check for this home's own session. Then:
#   - a worker: acknowledges the request in $FM_TASK_INBOX when
#     bin/fm-roll-facts.sh has not already, and appends
#     `paused [corr=<id>] [at=<epoch>]: ready for the context rollover; note at <note>`
#     to its status log, with the fleet ledger record and watcher doorbell its
#     own status appends make;
#   - a second mate: acknowledges the request and sends its done line on the
#     parent channel (bin/fm-secondmate-report.sh);
#   - this home's own session: records the done answer
#     (bin/fm-primary-control.sh answer). Acknowledging the wake stays with the
#     session.
# A session that cannot stop does not run this; its request says what to do.
#
# Exit codes: 0 finished; 1 refused, with the reason; 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
{ [ "$#" -ge 1 ] && [ "$#" -le 2 ] && [ -n "$1" ]; } || { usage >&2; exit 2; }
NOTE=$1 LEFT=${2:-}

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-watch-doorbell.sh
. "$SCRIPT_DIR/fm-watch-doorbell.sh"
# shellcheck source=bin/fm-roll-request-lib.sh
. "$SCRIPT_DIR/fm-roll-request-lib.sh"

refuse() {
  printf 'refused: %s\n' "$1" >&2
  exit 1
}

fm_roll_find "$NOTE" || refuse "$FM_ROLL_ERROR"
[ -z "$LEFT" ] || [ "$FM_ROLL_KIND" = secondmate ] \
  || refuse "only a second mate passes what it left out; put it in the note instead"
fm_roll_waiting "$FM_ROLL_STATE" "${FM_ROLL_ID:-.primary}" "$NOTE" \
  || refuse "$(fm_roll_gone_text "$FM_ROLL_KIND") Nothing was changed; do not run this again."

if [ "$FM_ROLL_KIND" = primary ]; then
  out=$("$SCRIPT_DIR/fm-primary-control.sh" note-check --corr "$FM_ROLL_CORR" --handoff "$NOTE" 2>&1) || refuse "$out"
  "$SCRIPT_DIR/fm-primary-control.sh" answer "$FM_ROLL_CORR" 'done' || refuse "the done answer was not recorded"
  exit 0
fi

out=$(FM_HOME="${FM_ROLL_STATE%/*}" FM_STATE_OVERRIDE="$FM_ROLL_STATE" \
  "$SCRIPT_DIR/fm-rollover.sh" note-check "$FM_ROLL_ID" "$NOTE" 2>&1) || refuse "$out"

# Acknowledge first, so the answer never stands beside an unread request.
fm_roll_ack "$NOTE" || refuse "the request could not be acknowledged"

ready="ready for the context rollover; note at $NOTE"
if [ "$FM_ROLL_KIND" = secondmate ]; then
  home=$(fm_meta_get "$FM_ROLL_STATE/$FM_ROLL_ID.meta" home)
  FM_HOME="$home" "$SCRIPT_DIR/fm-secondmate-report.sh" 'done' "$FM_ROLL_CORR" "$ready${LEFT:+; left out: $LEFT}" \
    || refuse "the done line could not be sent on your parent channel; send it yourself with corr=$FM_ROLL_CORR"
  printf 'finished: request acknowledged and done line sent (corr=%s); start no new work\n' "$FM_ROLL_CORR"
  exit 0
fi

status="$FM_ROLL_STATE/$FM_ROLL_ID.status"
line="paused [corr=$FM_ROLL_CORR] [at=$(date +%s)]: $ready"
printf '%s\n' "$line" >> "$status" || refuse "the answer could not be appended to $status"
# What a worker's own status append does after the write (bin/fm-brief.sh).
config=${FM_CONFIG_OVERRIDE:-${FM_ROLL_STATE%/*}/config}
[ ! -e "$config/fleet-ledger" ] \
  || "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$config" "$status" >/dev/null 2>&1 || true
! fm_watcher_fast_wake_enabled "$config" \
  || fm_watcher_ring_doorbell "$FM_ROLL_STATE" "$config" >/dev/null 2>&1 || true
printf 'finished: request acknowledged, and appended: %s\n' "$line"
printf 'End your turn now without writing another status line.\n'
