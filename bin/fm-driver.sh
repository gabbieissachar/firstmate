#!/usr/bin/env bash
# fm-driver.sh - mark a crew as driven by the captain, and read the mark.
#
# Usage: fm-driver.sh set <task-id> [--by captain|leader|spawn|crew]
#        fm-driver.sh clear <task-id>
#        fm-driver.sh show <task-id>
#        fm-driver.sh list [--proposed]
#
# A crew is captain-driven when the captain works with it directly in its own
# window. The mark is three lines of state/<task-id>.meta, in the style of the
# rest of that record:
#   driver=captain
#   driver_since=<epoch>
#   driver_by=<captain|leader|spawn|crew>
# No mark means the supervisors drive the crew, as they always did. There is no
# third value: a crew can be a design lane, a reviewer or a teaching session,
# and the mark says only who talks to it. The record already survives a
# relaunch and a context rollover, because bin/fm-spawn.sh keeps every meta key
# it does not own, and teardown removes it with the rest of the record.
#
# What the mark changes is owned where it takes effect: the drain's
# CAPTAIN-DRIVEN CREWS section and the supervision wake's tail line
# (bin/fm-wake-drain.sh, .pi/extensions/lib/fm-branch-dispatch.ts), the
# watcher's wake bound (bin/fm-classify-lib.sh, bin/fm-watch.sh), the rollover
# skip (bin/fm-rollover.sh), the teardown refusal (bin/fm-teardown.sh), and the
# fleet snapshot's driver field (bin/fm-fleet-snapshot.sh). docs/configuration.md
# "Captain-driven crews" is the one place that lists them together.
#
# Who may set it. The captain's word, a spawn request that says the captain
# works with the crew, or a leader that reads the crew's own report that the
# captain typed to it; --by records which. The supervision branch never sets or
# clears a mark: it judges notices, it does not decide who drives a crew.
# Who clears it. Only the captain's word, or the end of the task. This script
# cannot check that word, so a caller clears only on it. Nothing clears a mark
# by time: an idle marked crew is shown to the captain, never taken back.
#
# set     Mark the task. Setting an already-marked task changes nothing, so the
#         original time and setter stand. Refuses a task with no record here.
# clear   Remove the mark. Clearing an unmarked task is a no-op.
# show    Print one line `<id> driver=captain since=<epoch> by=<who> typed=<epoch|->`
#         and exit 0 for a marked task; print `<id> driver=leader` and exit 1
#         for an unmarked one or for a task with no record here.
# list    Print one tab-separated line per marked task, sorted by id:
#         id, since, by, typed (the typing detector's last evidence, or empty).
#         With --proposed it instead prints the ids of UNMARKED crews the typing
#         detector saw the captain type to, or whose own status log reports that
#         the captain did (`working [key=captain-driven]`), within the last day
#         (FM_DRIVER_ENGAGED_SECS): a proposal for the leader to read, never a mark.
#
# set and clear take the task record's own lock, rewrite the record into a temp
# file beside it, and publish it with the shared atomic task-record transition,
# keeping every other line, so a concurrent spawn, relaunch or status writer
# never sees a half-written record. The reason and the captain's words belong in
# the backlog note, not in the record.
#
# Exit codes: 0 done (or marked, for show); 1 refused, failed, or unmarked;
# 2 usage; 6 the supervision branch may not change a mark.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}" >&2
  exit 2
}

die() {
  echo "fm-driver: $1" >&2
  exit "${2:-1}"
}

case "${1:-}" in
  -h|--help) usage ;;
esac

CMD=${1:-}
[ -n "$CMD" ] || usage
shift

require_id() {  # <id>
  fm_driver_id_valid "${1-}" || die "invalid task id" 2
}

meta_path_checked() {  # <id>
  local meta="$STATE/$1.meta"
  [ -d "$STATE" ] || die "no state directory at $STATE"
  [ -f "$meta" ] && [ ! -L "$meta" ] || die "no task record for $1 in this home"
  printf '%s' "$meta"
}

# Source what the guarded record rewrite needs only for the two commands that
# write, so a read never loads the lock and transition libraries.
load_writer() {
  # shellcheck source=bin/fm-gate-refuse-lib.sh
  . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
  fm_refuse_if_gate_agent
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-lease-lib.sh
  . "$SCRIPT_DIR/fm-lease-lib.sh"
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  if [ "$(fm_lease_actor)" = branch ]; then
    echo "fm-driver: the supervision branch cannot change who drives a crew" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  fi
}

# rewrite_record <id> <set|clear> [<by>]: one locked, atomic rewrite of the
# record. Prints `marked`, `already-marked`, `cleared` or `not-marked`.
rewrite_record() {
  local id=$1 op=$2 by=${3:-} meta lock tmp line now outcome
  meta=$(meta_path_checked "$id") || exit 1
  lock=$(fm_meta_lock_path "$meta") || die "invalid task record path for $id"
  fm_lock_acquire_wait "$lock"
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    fm_lock_release "$lock"
    die "no task record for $id in this home"
  fi
  if [ "$op" = set ] && fm_driver_marked "$STATE" "$id"; then
    fm_lock_release "$lock"
    printf 'already-marked\n'
    return 0
  fi
  if [ "$op" = clear ] && ! fm_driver_marked "$STATE" "$id" \
    && [ -z "$(fm_driver_get "$STATE" "$id" driver_since)" ] \
    && [ -z "$(fm_driver_get "$STATE" "$id" driver_by)" ]; then
    fm_lock_release "$lock"
    printf 'not-marked\n'
    return 0
  fi
  tmp=$(mktemp "$STATE/.$id.meta.driver.XXXXXX") || {
    fm_lock_release "$lock"
    die "could not stage the task record for $id"
  }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      driver=*|driver_since=*|driver_by=*) ;;
      *)
        printf '%s\n' "$line" >> "$tmp" || {
          rm -f "$tmp"
          fm_lock_release "$lock"
          die "could not stage the task record for $id"
        }
        ;;
    esac
  done < "$meta" || {
    rm -f "$tmp"
    fm_lock_release "$lock"
    die "could not read the task record for $id"
  }
  if [ "$op" = set ]; then
    now=$(date +%s)
    {
      printf 'driver=captain\n'
      printf 'driver_since=%s\n' "$now"
      printf 'driver_by=%s\n' "$by"
    } >> "$tmp" || {
      rm -f "$tmp"
      fm_lock_release "$lock"
      die "could not stage the task record for $id"
    }
    outcome=marked
  else
    outcome=cleared
  fi
  if ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$STATE"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    die "could not publish the task record for $id: ${FM_BACKLOG_TRANSITION_ERROR:-unknown error}"
  fi
  fm_lock_release "$lock"
  printf '%s\n' "$outcome"
}

cmd_set() {
  local id='' by=leader
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --by)
        [ "$#" -ge 2 ] || usage
        by=$2
        shift
        ;;
      -*) usage ;;
      *)
        [ -z "$id" ] || usage
        id=$1
        ;;
    esac
    shift
  done
  [ -n "$id" ] || usage
  require_id "$id"
  case "$by" in
    captain|leader|spawn|crew) ;;
    *) die "--by takes captain, leader, spawn or crew" 2 ;;
  esac
  load_writer
  rewrite_record "$id" set "$by"
}

cmd_clear() {
  [ "$#" -eq 1 ] || usage
  require_id "$1"
  load_writer
  rewrite_record "$1" clear
}

cmd_show() {
  local id=${1:-} since by typed
  [ "$#" -eq 1 ] || usage
  require_id "$id"
  if ! fm_driver_marked "$STATE" "$id"; then
    printf '%s driver=leader\n' "$id"
    return 1
  fi
  since=$(fm_driver_get "$STATE" "$id" driver_since)
  by=$(fm_driver_get "$STATE" "$id" driver_by)
  typed=$(fm_driver_typed_epoch "$STATE" "$id" 2>/dev/null) || typed=
  printf '%s driver=captain since=%s by=%s typed=%s\n' \
    "$id" "${since:--}" "${by:--}" "${typed:--}"
}

cmd_list() {
  local proposed=0 meta id since by typed
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --proposed) proposed=1 ;;
      *) usage ;;
    esac
    shift
  done
  [ -d "$STATE" ] || return 0
  if [ "$proposed" -eq 1 ]; then
    fm_driver_proposed_ids "$STATE"
    return 0
  fi
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    fm_driver_marked "$STATE" "$id" || continue
    since=$(fm_driver_get "$STATE" "$id" driver_since)
    by=$(fm_driver_get "$STATE" "$id" driver_by)
    typed=$(fm_driver_typed_epoch "$STATE" "$id" 2>/dev/null) || typed=
    printf '%s\t%s\t%s\t%s\n' "$id" "$since" "$by" "$typed"
  done
}

case "$CMD" in
  set) cmd_set "$@" ;;
  clear) cmd_clear "$@" ;;
  show) cmd_show "$@" ;;
  list) cmd_list "$@" ;;
  *) usage ;;
esac
