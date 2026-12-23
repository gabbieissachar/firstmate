#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_ROLL_RING_* results are read by the sourcing caller.
# fm-roll-route-lib.sh - how a session's own roll request reaches it.
#
# bin/fm-rollover.sh queues the primary's or a leader's own roll request as a
# `check:` wake, which the session's supervision hands over at some later turn
# boundary. This library adds one faster delivery on top, chosen per harness and
# backend: a line typed into the session's idle tab, which makes it drain that
# wake now. The queued wake is written first and stands whatever happens here,
# so a skipped or failed line costs only the speed.
# docs/configuration.md "How the request reaches the session" owns the route
# table and how to add a harness to it.
#
# Public functions:
#   fm_roll_ring <home> <state>
#     One attempt. Sets FM_ROLL_RING_STATUS and FM_ROLL_RING_REASON and returns
#     0 only for `reached`. The statuses are the ring words of
#     bin/fm-ring-idle-lib.sh (reached, skipped-busy, skipped-pending,
#     skipped-unproven, failed) and:
#       unreachable    the session's tab cannot be found
#       skipped-away   the home is away, where a typed line reads as the
#                      captain's return
#       queued         there is no typed-line route for this session
#   fm_roll_ring_note
#     The phrase for the roll log line, from those two results.
#   fm_roll_reachable <home> [<state>]
#     Reads only and types nothing. Prints `reachable by typed line` and returns
#     0, or prints `unreachable by typed line: <reason>` and returns 1. It says
#     whether the tab can be found now, not whether it is idle. It answers for a
#     leader that has not registered too, from its parent's record of it; a roll
#     types only to a registered session.
#
# Sourced, never executed. Sourcing it defines functions only: the tab proof and
# its libraries load inside the subshell each public function runs it in, so
# none of them can replace a function of the caller's.

_FM_ROLL_ROUTE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROLL_RING_STATUS=
FM_ROLL_RING_REASON=

# The route table: the name of the route for <harness> on <backend>, or nothing
# for the queued request alone. A route <name> is the two functions
# fm_roll_ring_<name> and fm_roll_find_<name>.
fm_roll_route_of() {  # <harness> <backend>
  case "$1/$2" in
    claude/herdr) printf 'claude_herdr' ;;
  esac
}

# Every library loaded here is a lint root of its own, so each source below is an
# analysis boundary.
_fm_roll_load() {
  if ! command -v fm_ring_idle_wake >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$_FM_ROLL_ROUTE_DIR/fm-ring-idle-lib.sh" || return 1
  fi
  command -v fm_secondmate_parent_record_parse >/dev/null 2>&1 && return 0
  # shellcheck source=/dev/null
  . "$_FM_ROLL_ROUTE_DIR/fm-secondmate-parent-lib.sh"
}

# The record that says where <home>'s session runs: its primary registration,
# else, for the read-only lookup, the task record a parent on this host holds for
# it as a leader. Prints nothing when there is neither.
_fm_roll_record() {  # <ring|find> <home> <state>
  local record="$3/.primary-control"
  if [ ! -e "$record" ] && [ "$1" = find ] && [ -f "$2/.fm-secondmate-home" ] \
    && fm_secondmate_parent_record_parse "$2/.fm-secondmate-parent" \
    && [ "$FM_SECONDMATE_PARENT_ROUTE" = local ]; then
    record="$FM_SECONDMATE_PARENT_HOME/state/$(sed -n '1p' "$2/.fm-secondmate-home").meta"
  fi
  [ -f "$record" ] && [ ! -L "$record" ] && printf '%s' "$record"
}

# True while the home is away. A quiet record is a present captain, whom an
# ordinary message does not end.
_fm_roll_home_away() {  # <state>
  (
    # shellcheck source=/dev/null
    . "$_FM_ROLL_ROUTE_DIR/fm-afk-contract.sh"
    fm_afk_contract_away_present "$1"
  ) >/dev/null 2>&1 && return 0
  [ -e "$1/.afk" ] || return 1
  [ "$(
    if ! command -v fm_afk_mode >/dev/null 2>&1; then
      # shellcheck source=/dev/null
      . "$_FM_ROLL_ROUTE_DIR/fm-wake-lib.sh"
    fi
    fm_afk_mode "$1"
  )" = away ]
}

# bin/fm-who.sh's answer for <home>'s own session. Asked from / with that home as
# FM_MAIN_HOME, its `big-boss` is this home's own session, a leader's too:
# asking by a leader's fleet name would depend on the parent's record of it.
_fm_roll_who() {  # <home>
  (
    cd / || exit 1
    FM_HOME="$1" FM_MAIN_HOME="$1" "$_FM_ROLL_ROUTE_DIR/fm-who.sh" --json --no-sessions big-boss 2>/dev/null
  )
}

# The claude/herdr route. The tab is Claude's own, found by session id. A
# registration names that session, so a lookup that answers for any other one
# types nothing; a parent's record names none, and the home's lock does.
_fm_roll_who_claude_herdr() {  # <home> <record>  -> _FM_ROLL_WHO, or _FM_ROLL_WHY
  local sid want
  command -v jq >/dev/null 2>&1 || { _FM_ROLL_WHY="jq is not installed"; return 1; }
  _FM_ROLL_WHO=$(_fm_roll_who "$1") \
    || { _FM_ROLL_WHY="fm-who could not look up this home's session"; return 1; }
  sid=$(printf '%s' "$_FM_ROLL_WHO" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] || { _FM_ROLL_WHY="fm-who knows no session for this home"; return 1; }
  case "$2" in
    */.primary-control)
      want=$(fm_meta_get "$2" session_id)
      [ "$sid" = "$want" ] \
        || { _FM_ROLL_WHY="fm-who reports session $sid, not the registered session ${want:-none}"; return 1; }
      ;;
  esac
}

fm_roll_find_claude_herdr() {  # <home> <record>
  _fm_roll_who_claude_herdr "$1" "$2" || return 1
  fm_ring_idle_locate rollover "$_FM_ROLL_WHO" "$2" \
    || { _FM_ROLL_WHY=${FM_RING_IDLE_REASON:-"its record does not name a Claude session in a local Herdr tab"}; return 1; }
}

fm_roll_ring_claude_herdr() {  # <home> <record>
  if ! _fm_roll_who_claude_herdr "$1" "$2"; then
    FM_ROLL_RING_STATUS=unreachable
    FM_ROLL_RING_REASON=$_FM_ROLL_WHY
    return 1
  fi
  fm_ring_idle_wake rollover "$_FM_ROLL_WHO" "$2" || true
  FM_ROLL_RING_STATUS=$FM_RING_IDLE_STATUS
  FM_ROLL_RING_REASON=$FM_RING_IDLE_REASON
  case "$FM_ROLL_RING_STATUS" in
    skipped-unproven) [ -n "${FM_RING_IDLE_LOCATED:-}" ] || FM_ROLL_RING_STATUS=unreachable ;;
    not-applicable)
      FM_ROLL_RING_STATUS=queued
      FM_ROLL_RING_REASON="its record does not name a Claude session in a local Herdr tab"
      ;;
  esac
}

# Picks the route from that record and runs <verb> (ring or find) of it. Runs
# only inside a public function's subshell.
_fm_roll_route() {  # <ring|find> <home> <state>
  local record route harness backend
  if ! _fm_roll_load; then
    FM_ROLL_RING_STATUS=failed
    FM_ROLL_RING_REASON="the typed-line library could not be loaded"
    _FM_ROLL_WHY=$FM_ROLL_RING_REASON
    return 1
  fi
  FM_ROLL_RING_STATUS=queued
  if ! record=$(_fm_roll_record "$1" "$2" "$3"); then
    FM_ROLL_RING_REASON="nothing records where its session runs (no state/.primary-control, and no parent record on this host)"
    _FM_ROLL_WHY=$FM_ROLL_RING_REASON
    return 1
  fi
  harness=$(fm_meta_get "$record" harness)
  backend=$(fm_backend_of_meta "$record")
  route=$(fm_roll_route_of "$harness" "$backend")
  if [ -z "$route" ]; then
    FM_ROLL_RING_REASON="there is no typed-line route for harness ${harness:-unknown} on $backend"
    _FM_ROLL_WHY=$FM_ROLL_RING_REASON
    return 1
  fi
  if [ "$1" = ring ] && _fm_roll_home_away "$3"; then
    FM_ROLL_RING_STATUS=skipped-away
    FM_ROLL_RING_REASON="the home is away, and a typed line would read as the captain's return"
    return 1
  fi
  "fm_roll_$1_$route" "$2" "$record"
}

fm_roll_ring() {  # <home> <state>
  local out
  out=$(
    _fm_roll_route ring "$1" "$2" >/dev/null 2>&1
    printf '%s\t%s' "$FM_ROLL_RING_STATUS" "$FM_ROLL_RING_REASON"
  ) || out=
  FM_ROLL_RING_STATUS=${out%%$'\t'*}
  FM_ROLL_RING_REASON=${out#*$'\t'}
  if [ -z "$FM_ROLL_RING_STATUS" ]; then
    FM_ROLL_RING_STATUS=failed
    FM_ROLL_RING_REASON="the typed-line attempt did not finish"
  fi
  [ "$FM_ROLL_RING_STATUS" = reached ]
}

fm_roll_ring_note() {
  case "$FM_ROLL_RING_STATUS" in
    reached) printf 'typed line reached' ;;
    unreachable) printf 'unreachable by typed line: %s' "$FM_ROLL_RING_REASON" ;;
    queued) printf 'no typed line: %s' "$FM_ROLL_RING_REASON" ;;
    *) printf 'typed line %s: %s' "$FM_ROLL_RING_STATUS" "$FM_ROLL_RING_REASON" ;;
  esac
}

fm_roll_reachable() {  # <home> [<state>]
  (
    if _fm_roll_route find "$1" "${2:-$1/state}" >/dev/null 2>&1; then
      printf 'reachable by typed line\n'
    else
      printf 'unreachable by typed line: %s\n' "$_FM_ROLL_WHY"
      exit 1
    fi
  )
}
