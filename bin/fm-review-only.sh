#!/usr/bin/env bash
# fm-review-only.sh - the review-only posture: switch it, ask it, and render the review.
#
# Usage: fm-review-only.sh status
#        fm-review-only.sh on [<note>]
#        fm-review-only.sh off
#        fm-review-only.sh active
#        fm-review-only.sh review
#
# A home in the review-only posture runs no fleet supervision. A session opening
# it takes the lock, prints the review below, and does nothing else: no watcher,
# supervision host, daemon, or Stop-hook cycle is armed, the wake queue is not
# drained, no leader or worker is relaunched, and nothing is relayed, nudged, or
# chased. Captain answers given in that session still work through the ordinary
# commands (bin/fm-captain-hold.sh answer, bin/fm-send.sh).
#
# The posture is the home-local, gitignored file config/review-only
# (bin/fm-review-only-lib.sh owns the predicate and docs/configuration.md
# "Review-only posture" owns the operator contract and the list of places that
# stand down). It is not inherited by secondmate homes.
#
#   status   print "review-only: on" or "review-only: off" and exit 0.
#   on       create config/review-only (an optional one-line note goes in it).
#            Idempotent. It changes no running process: the turn-end guard and
#            every auto-arm stand down at once, and the next session start
#            prints the review; a watcher an open session already started keeps
#            running until that session ends.
#   off      remove config/review-only. The next session start supervises again.
#   active   exit 0 while the posture is on, 1 otherwise; prints nothing.
#   review   print the review: read-only, safe in any home and any posture.
#
# The review reuses what exists instead of reading state files again. Backlog
# rows and their captain-hold classification come from
# bin/fm-fleet-snapshot.sh --contribution-input (the local backlog only: no
# worker observation, no cross-home or remote read, no cache write). A worker's
# current state comes from bin/fm-crew-state.sh with the forge read switched
# off, and an open worker decision from fm-classify-lib.sh's
# status_open_decisions. Sections, in order:
#
#   NEEDS YOU   captain holds that are live now (a hold whose deferral date has
#               passed is live), then in-flight work with an open decision
#   IN FLIGHT   backlog rows in flight, each with its current state and the last
#               line of its status log
#   QUEUED      queued rows that are not held, bounded by
#               FM_REVIEW_ONLY_QUEUED_LIMIT (default 20) with the remainder counted
#   PARKED      captain holds that are not live: dated (deferred to a future
#               date), blocked (waiting on unfinished work), or aged
#   LEADERS     registered secondmates with their on-demand mark and the last line
#               of their parent-channel status log
#
# Every status line is a wake EVENT, not current state, and is capped per line
# (bin/fm-line-cap-lib.sh). FM_REVIEW_ONLY_TIMEOUT (default 30) bounds the
# snapshot, FM_REVIEW_ONLY_STATE_TIMEOUT (default 8) bounds each state read, and
# FM_REVIEW_ONLY_STATE_BUDGET (default 40) bounds all state reads together so
# the digest this feeds (bin/fm-session-start.sh) cannot outrun its own bound.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

HOME_STATE=$STATE HOME_DATA=$DATA HOME_CONFIG=$CONFIG

# shellcheck source=bin/fm-review-only-lib.sh
. "$SCRIPT_DIR/fm-review-only-lib.sh"

usage() {
  sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-review-only.sh" | sed 's/^# \{0,1\}//; $d'
}

cmd_status() {
  if fm_review_only_active "$CONFIG"; then
    printf 'review-only: on (%s)\n' "$(fm_review_only_file "$CONFIG")"
  else
    printf 'review-only: off\n'
  fi
}

cmd_on() {
  local file tmp note=${1:-}
  file=$(fm_review_only_file "$CONFIG")
  if [ -L "$file" ]; then
    printf 'fm-review-only: %s is a symlink; refusing to replace it\n' "$file" >&2
    return 1
  fi
  if [ -e "$file" ] && [ ! -f "$file" ]; then
    printf 'fm-review-only: %s exists and is not a regular file\n' "$file" >&2
    return 1
  fi
  if [ -f "$file" ]; then
    printf 'review-only: already on (%s)\n' "$file"
    return 0
  fi
  mkdir -p "$CONFIG" || return 1
  tmp=$(mktemp "$CONFIG/.review-only.XXXXXX") || return 1
  {
    printf '# review-only posture, set %s by bin/fm-review-only.sh on\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ -z "$note" ] || printf '# %s\n' "$(printf '%s' "$note" | tr '\r\n' '  ')"
  } > "$tmp" || return 1
  mv -f "$tmp" "$file" || return 1
  printf 'review-only: on (%s)\n' "$file"
  printf 'The next session start prints the review and supervises nothing; a watcher an open session already started keeps running until that session ends.\n'
}

cmd_off() {
  local file
  file=$(fm_review_only_file "$CONFIG")
  if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
    printf 'fm-review-only: %s is not a regular file, so it is not the posture; left alone\n' "$file" >&2
    return 1
  fi
  if [ ! -e "$file" ]; then
    printf 'review-only: already off\n'
    return 0
  fi
  rm -f "$file" || return 1
  printf 'review-only: off - the next session start supervises again\n'
}

# --- review ----------------------------------------------------------------

SNAPSHOT_TIMEOUT=${FM_REVIEW_ONLY_TIMEOUT:-30}
STATE_TIMEOUT=${FM_REVIEW_ONLY_STATE_TIMEOUT:-8}
STATE_BUDGET=${FM_REVIEW_ONLY_STATE_BUDGET:-40}
QUEUED_LIMIT=${FM_REVIEW_ONLY_QUEUED_LIMIT:-20}
case "$SNAPSHOT_TIMEOUT" in ''|*[!0-9]*|0) SNAPSHOT_TIMEOUT=30 ;; esac
case "$STATE_TIMEOUT" in ''|*[!0-9]*|0) STATE_TIMEOUT=8 ;; esac
case "$STATE_BUDGET" in ''|*[!0-9]*|0) STATE_BUDGET=40 ;; esac
case "$QUEUED_LIMIT" in ''|*[!0-9]*|0) QUEUED_LIMIT=20 ;; esac
FS=$'\037'

# review_status_line <id> [<status-file>]: the last non-empty line, capped, or nothing.
review_status_line() {
  local file=${2:-$STATE/$1.status} line
  [ -f "$file" ] && [ ! -L "$file" ] || return 0
  line=$(grep -v '^[[:space:]]*$' "$file" 2>/dev/null | tail -n 1)
  [ -n "$line" ] || return 0
  fm_cap_line "$line"
}

# Item layout: one title line, then indented detail lines.
print_item() {  # <id> <kind> <repo> <title>
  local kind=$2 repo=$3 tag=''
  [ -z "$repo" ] || tag=$repo
  if [ -n "$kind" ]; then
    if [ -n "$tag" ]; then tag="$tag/$kind"; else tag=$kind; fi
  fi
  if [ -n "$tag" ]; then
    printf -- '- %s [%s] %s\n' "$1" "$tag" "$(fm_cap_line "$4" 160)"
  else
    printf -- '- %s %s\n' "$1" "$(fm_cap_line "$4" 160)"
  fi
}

print_reason() {  # <reason>
  [ -n "$1" ] || return 0
  printf '    ask: %s\n' "$(fm_cap_line "$1" 320)"
}

print_latest() {  # <id> <show-none: 0|1>
  local line
  line=$(review_status_line "$1")
  if [ -n "$line" ]; then
    printf '    latest: %s\n' "$line"
  elif [ "$2" = 1 ]; then
    printf '    latest: (no status line recorded)\n'
  fi
}

# for_each_record <jq-filter> <callback>: call the callback with the fields of every selected
# backlog record, in order. Fields: id kind repo title hold_kind hold_bucket
# hold_until hold_age_days blockers reason.
for_each_record() {  # <jq-filter> <callback>
  local id kind repo title hold_kind hold_bucket hold_until age blockers reason
  while IFS=$FS read -r id kind repo title hold_kind hold_bucket hold_until age blockers reason; do
    [ -n "$id" ] || continue
    "$2" "$id" "$kind" "$repo" "$title" "$hold_kind" "$hold_bucket" "$hold_until" "$age" "$blockers" "$reason"
  done < <(printf '%s' "$RECORDS" | jq -r "$1"'
    | [.id, (.kind // ""), (.repo // ""), ((.title // "")|gsub("[\t\r\n]";" ")), (.hold_kind // ""),
       (.hold_bucket // ""), (.hold_until // ""), ((.hold_age_days // "")|tostring),
       ((.unresolved_blocker_ids // [])|join(",")), ((.hold_reason // "")|gsub("[\t\r\n]";" "))] | join("\u001f")')
}

row_needs_you() {  # id kind repo title hold_kind bucket until age blockers reason
  NEEDS_COUNT=$((NEEDS_COUNT + 1))
  print_item "$1" "$2" "$3" "$4"
  [ -z "$7" ] || printf '    deferred to %s, now due\n' "$7"
  [ -z "$8" ] || [ "$8" = null ] || printf '    held for %s day(s)\n' "$8"
  print_reason "${10}"
  print_latest "$1" 0
}

row_in_flight() {
  print_item "$1" "$2" "$3" "$4"
  local st
  if [ "$SECONDS" -ge "$STATE_DEADLINE" ]; then
    printf '    state: not read (the review state-read budget of %ss is spent)\n' "$STATE_BUDGET"
  else
    st=$(FM_CREW_STATE_NO_FORGE=1 FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      fm_run_timed "$STATE_TIMEOUT" bash "$SCRIPT_DIR/fm-crew-state.sh" "$1" 2>/dev/null | head -n 1)
    [ -n "$st" ] || st='state: unknown · source: none · the state read gave no answer'
    printf '    %s\n' "$(fm_cap_line "$st" 240)"
  fi
  print_latest "$1" 1
}

row_queued() {
  QUEUED_TOTAL=$((QUEUED_TOTAL + 1))
  [ "$QUEUED_TOTAL" -le "$QUEUED_LIMIT" ] || return 0
  print_item "$1" "$2" "$3" "$4"
  [ -z "$9" ] || printf '    blocked by %s\n' "$9"
}

row_parked() {
  PARKED_COUNT=$((PARKED_COUNT + 1))
  print_item "$1" "$2" "$3" "$4"
  case "$6" in
    dated) printf '    parked until %s\n' "$7" ;;
    blocked) printf '    waiting on %s\n' "${9:-unfinished work}" ;;
    aged) printf '    held for %s day(s) with no date\n' "${8:-unknown}" ;;
  esac
  print_reason "${10}"
  print_latest "$1" 0
}

print_leaders() {
  local reg=$DATA/secondmates.md line id mark route_status n=0
  [ -f "$reg" ] && [ ! -L "$reg" ] || { printf '(no registered leaders)\n'; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    if ! secondmate_registry_parse_line "$line"; then
      id=${line#- }
      printf -- '- %s (route line could not be read)\n' "${id%% *}"
      n=$((n + 1))
      continue
    fi
    id=$SECONDMATE_REGISTRY_ID
    mark='always on'
    [ "$SECONDMATE_REGISTRY_ON_DEMAND" -ne 1 ] || mark='on demand'
    printf -- '- %s (%s) %s\n' "$id" "$mark" "$(fm_cap_line "$SECONDMATE_REGISTRY_SCOPE" 140)"
    route_status=$(review_status_line "$id")
    [ -z "$route_status" ] || printf '    latest: %s\n' "$route_status"
    n=$((n + 1))
  done < "$reg"
  [ "$n" -gt 0 ] || printf '(no registered leaders)\n'
}

cmd_review() {
  local snap out_dir unstructured sub
  # shellcheck source=bin/fm-line-cap-lib.sh
  . "$SCRIPT_DIR/fm-line-cap-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-hold-reason-lib.sh
  . "$SCRIPT_DIR/fm-hold-reason-lib.sh"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  # The classifier library resolves its own STATE; this script's resolution wins.
  STATE=$HOME_STATE DATA=$HOME_DATA CONFIG=$HOME_CONFIG

  printf 'REVIEW - open and held items for %s\n' "$FM_HOME"
  if ! command -v jq >/dev/null 2>&1; then
    printf 'The review needs jq and it is not on PATH; read data/backlog.md directly or run bin/fm-tasks-axi.sh list --state held.\n'
    return 0
  fi
  if ! snap=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      fm_run_timed "$SNAPSHOT_TIMEOUT" bash "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null) \
    || ! printf '%s' "$snap" | jq -e '.backlog.records' >/dev/null 2>&1; then
    printf 'The review could not read the backlog (the snapshot failed or hit its %ss bound); read data/backlog.md or run bin/fm-tasks-axi.sh list --state held.\n' "$SNAPSHOT_TIMEOUT"
    return 0
  fi
  RECORDS=$(printf '%s' "$snap" | jq -c '{records: [.backlog.records[] | select(.structured == true and .state != "done")]}' \
    | fm_hold_reason_decode_stream json) || RECORDS='{"records":[]}'
  unstructured=$(printf '%s' "$snap" | jq -r '[.backlog.records[] | select(.structured != true and .state != "done")] | length')
  STATE_DEADLINE=$((SECONDS + STATE_BUDGET))
  NEEDS_COUNT=0 QUEUED_TOTAL=0 PARKED_COUNT=0
  out_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-review-only.XXXXXX") || out_dir=
  [ -n "$out_dir" ] || { printf 'The review could not make a scratch directory.\n'; return 0; }

  # Build each section into a file first so its heading can carry its count.
  { for_each_record '.records[] | select(.hold_bucket == "live")' row_needs_you; } > "$out_dir/needs"
  # A worker's own open decision is also a call waiting on the captain.
  local id kind repo title open_lines
  while IFS=$FS read -r id kind repo title; do
    [ -n "$id" ] || continue
    open_lines=$(status_open_decisions "$STATE/$id.status" 2>/dev/null || true)
    [ -n "$open_lines" ] || continue
    NEEDS_COUNT=$((NEEDS_COUNT + 1))
    {
      print_item "$id" "$kind" "$repo" "$title"
      printf '    worker decision open: %s\n' "$(fm_cap_line "$(printf '%s' "$open_lines" | tail -n 1 | tr '\t' ' ')" 300)"
    } >> "$out_dir/needs"
  done < <(printf '%s' "$RECORDS" | jq -r '.records[] | select(.state == "in_flight") | [.id, (.kind // ""), (.repo // ""), ((.title // "")|gsub("[\t\r\n]";" "))] | join("\u001f")')
  for_each_record '.records[] | select(.state == "in_flight")' row_in_flight > "$out_dir/flight"
  for_each_record '.records[] | select(.state == "queued" and .hold_bucket == null)' row_queued > "$out_dir/queued"
  for_each_record '[.records[] | select(.hold_bucket == "dated" or .hold_bucket == "blocked" or .hold_bucket == "aged")]
    | sort_by(if .hold_bucket == "dated" then "0" + (.hold_until // "") elif .hold_bucket == "blocked" then "1" else "2" end) | .[]' row_parked > "$out_dir/parked"
  FLIGHT_COUNT=$(printf '%s' "$RECORDS" | jq -r '[.records[] | select(.state == "in_flight")] | length')

  sub='--------------------------------------------------------------------------------'
  printf '%s\n' "$sub"
  printf 'NEEDS YOU (%s)\n' "$NEEDS_COUNT"
  if [ "$NEEDS_COUNT" -gt 0 ]; then cat "$out_dir/needs"; else printf '(nothing is waiting on a captain answer)\n'; fi
  printf '\n%s\n' "$sub"
  printf 'IN FLIGHT (%s)\n' "$FLIGHT_COUNT"
  if [ "$FLIGHT_COUNT" -gt 0 ]; then cat "$out_dir/flight"; else printf '(no work in flight)\n'; fi
  printf '\n%s\n' "$sub"
  printf 'QUEUED (%s)\n' "$QUEUED_TOTAL"
  if [ "$QUEUED_TOTAL" -gt 0 ]; then
    cat "$out_dir/queued"
    [ "$QUEUED_TOTAL" -le "$QUEUED_LIMIT" ] || printf '(%s more queued - bin/fm-tasks-axi.sh list --state queued, or raise FM_REVIEW_ONLY_QUEUED_LIMIT)\n' "$((QUEUED_TOTAL - QUEUED_LIMIT))"
  else
    printf '(no queued work)\n'
  fi
  printf '\n%s\n' "$sub"
  printf 'PARKED (%s)\n' "$PARKED_COUNT"
  if [ "$PARKED_COUNT" -gt 0 ]; then cat "$out_dir/parked"; else printf '(nothing is parked)\n'; fi
  printf '\n%s\n' "$sub"
  printf 'LEADERS\n'
  print_leaders
  if [ "${unstructured:-0}" -gt 0 ]; then
    printf '\n(%s free-form backlog line(s) are not shown - read data/backlog.md for them)\n' "$unstructured"
  fi
  printf '\nA status line is a past event, not current state. Full task bodies: bin/fm-tasks-axi.sh show <id> --full.\n'
  printf 'Answer a held call with bin/fm-captain-hold.sh answer <id> --decision-file <path>; steer a worker with bin/fm-send.sh.\n'
}

case "${1:-}" in
  status) cmd_status ;;
  on) shift; cmd_on "${1:-}" ;;
  off) cmd_off ;;
  active) fm_review_only_active "$CONFIG" ;;
  review) cmd_review ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
