#!/usr/bin/env bash
# fm-rollover-coverage-lib.sh - is anything in place that would wake a home's
# own session? ONE owner of that judgement, shared by
# bin/fm-rollover-coverage.sh and by any script that wants the one-line
# warning. Read-only: it never arms, signals, or searches for a process.
#
# A fresh heartbeat does not prove a session will be woken. A watcher left over
# from an earlier turn keeps the beacon fresh with nothing attached to deliver
# its wake (leader-fleet-watch, 22 Dec 2026). So for a Claude session the proof
# is the Stop hook's own open claim (bin/fm-wake-lib.sh
# fm_autoarm_claim_open), and the heartbeat only words the reason.
#
# fm_coverage_loop <home> <session-status> <harness> <session-id> <readiness-json>
#   <session-status> is what Claude's own session list says: idle, busy, or
#   anything else for unknown;
#   <readiness-json> is the readiness record bin/fm-who.sh carries for a leader
#   (bin/fm-inbox.sh ready). Sets:
#     FM_COVERAGE_LOOP         on | off | mid-turn | not-needed
#     FM_COVERAGE_LOOP_REASON  one plain sentence
#   mid-turn is a session working right now: its hook arms the loop only when
#   the turn ends, so nothing can be said until it is idle. not-needed is a
#   Claude home outside away and quiet mode with nothing to watch
#   (bin/fm-supervision-lib.sh fm_supervision_needed), whose hook arms no loop
#   by design. A Pi or OMP session is judged by its extension's rule, and any
#   other non-Claude session needs a live watcher process, never a heartbeat
#   alone.
#
# fm_coverage_loop_off_line <home> [--mid-turn]
#   Prints "this home's supervision loop is off: <reason>" and returns 0 when
#   the loop is off. Prints nothing and returns 1 when it is on or not needed,
#   and 2 when the home's readiness record cannot be read. A caller running
#   inside the session's own turn (a session-start check) passes --mid-turn: a
#   turn has no open claim by design, so the line is printed only when the
#   heartbeat is stale or missing too. With no session holding the lock the
#   harness is unknown, so the home reads off whatever it has to watch.
#
# Sourced, never executed. Needs jq.

_FM_COVERAGE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Sourced only when the caller has not already: fm-wake-lib sets STATE and
# FM_HOME defaults as it loads.
if ! declare -F fm_autoarm_claim_open >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_COVERAGE_LIB_DIR/fm-wake-lib.sh"
fi
if ! declare -F fm_supervision_needed >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_COVERAGE_LIB_DIR/fm-supervision-lib.sh"
fi

FM_COVERAGE_LOOP=
FM_COVERAGE_LOOP_REASON=

# Seconds as a short age: 45s, 12m, 3h05m, 2d.
fm_coverage_age() {  # <seconds>
  if [ "$1" -lt 60 ]; then printf '%ss' "$1"
  elif [ "$1" -lt 3600 ]; then printf '%sm' $(( $1 / 60 ))
  elif [ "$1" -lt 86400 ]; then printf '%sh%02dm' $(( $1 / 3600 )) $(( $1 % 3600 / 60 ))
  else printf '%sd' $(( $1 / 86400 ))
  fi
}

_fm_coverage_loop_set() {  # <on|off|mid-turn|not-needed> <reason>
  FM_COVERAGE_LOOP=$1
  FM_COVERAGE_LOOP_REASON=$2
}

fm_coverage_loop() {  # <home> <session-status> <harness> <session-id> <readiness-json>
  local home=$1 status=$2 harness=$3 sid=$4 ready=$5 state="$1/state"
  local grace lock consumer why age beat model=persistent fresh=0
  grace=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
  IFS=$'\t' read -r lock consumer why age <<EOF
$(printf '%s' "$ready" | jq -r '[.lock.state // "unknown", .wake_consumer.state // "unknown", .wake_consumer.reason // "-", .wake_consumer.beacon_age_seconds // "-"] | map(tostring) | @tsv' 2>/dev/null)
EOF
  case "$age" in
    ''|*[!0-9]*) beat='no heartbeat was ever written' ;;
    *)
      beat="the last heartbeat is $(fm_coverage_age "$age") old"
      [ "$age" -ge "$grace" ] || fresh=1
      ;;
  esac
  # A Claude home with nothing to watch arms no loop, so none can be missing.
  if [ "$harness" = claude ] && [ ! -e "$state/.afk" ] && [ "$status" != busy ] &&
    ! FM_HOME="$home" fm_supervision_needed "$state" "$grace" &&
    ! { [ "$lock" = held ] && fm_autoarm_claim_open "$state" "$grace" "$sid"; }; then
    _fm_coverage_loop_set not-needed "nothing to watch there, so no loop is armed by design"
    return 0
  fi
  if [ "$lock" != held ]; then
    _fm_coverage_loop_set off "this home's lock is not held (${lock:-unknown}), and $beat"
    return 0
  fi
  if [ -e "$state/.afk" ]; then
    if fm_afk_daemon_owns_supervision "$state" && [ "$fresh" = 1 ]; then
      _fm_coverage_loop_set on "away or quiet mode: its daemon runs the loop"
    else
      _fm_coverage_loop_set off "away or quiet mode is set, but its daemon is not running or $beat"
    fi
    return 0
  fi
  if [ "$harness" = claude ]; then
    if fm_autoarm_claim_open "$state" "$grace" "$sid"; then
      _fm_coverage_loop_set on "a Stop hook of this session is waiting and will wake it"
    elif [ "$status" = busy ]; then
      _fm_coverage_loop_set mid-turn "it is working now; the loop is armed when this turn ends"
    elif [ "$fresh" = 1 ]; then
      _fm_coverage_loop_set off "$beat, but no Stop hook of this session is waiting, so nothing would start a turn"
    else
      _fm_coverage_loop_set off "no Stop hook of this session is waiting, and $beat"
    fi
    return 0
  fi
  # Other harnesses: the readiness rule, read with the home's own watcher path
  # and root. A leader runs its own checkout, so the path this checkout would
  # compare against never matches its watcher.
  case "$harness" in pi|pi-signed|omp) model=extension ;; esac
  if [ -f "$home/bin/fm-watch.sh" ]; then
    FM_SUPERVISION_MODEL=$model \
      fm_watcher_supervision_verdict "$state" "$home/bin/fm-watch.sh" "$grace" "$home" "$home"
    if [ "$FM_WATCHER_VERDICT_OK" = true ]; then consumer=healthy; else why=$FM_WATCHER_VERDICT_REASON; fi
  fi
  if [ "$consumer" = healthy ]; then
    _fm_coverage_loop_set on "supervised, and $beat"
  elif [ "$status" = busy ]; then
    _fm_coverage_loop_set mid-turn "it is working now; check again once it is idle"
  else
    _fm_coverage_loop_set off "$why, and $beat"
  fi
}

fm_coverage_loop_off_line() {  # <home> [--mid-turn]
  local home=$1 mid=${2:-} state="$1/state" ready pid sid='' anc harness='' age grace
  # The readiness read creates a missing state directory; never make one here.
  [ -d "$state" ] || return 2
  ready=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$_FM_COVERAGE_LIB_DIR/fm-inbox.sh" ready 2>/dev/null) || return 2
  [ -n "$ready" ] || return 2
  if [ "$mid" = --mid-turn ]; then
    grace=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
    age=$(printf '%s' "$ready" | jq -r '.wake_consumer.beacon_age_seconds // empty' 2>/dev/null)
    [ -z "$age" ] || [ "$age" -ge "$grace" ] || return 1
  fi
  pid=$(printf '%s' "$ready" | jq -r '.lock.pid // empty' 2>/dev/null)
  [ -f "$state/.lock-session" ] && sid=$(sed -n '1p' "$state/.lock-session" 2>/dev/null)
  if [ -n "$pid" ]; then
    anc=$("$_FM_COVERAGE_LIB_DIR/fm-harness.sh" ancestry "$pid" 2>/dev/null || true)
    harness=${anc#* }
  fi
  fm_coverage_loop "$home" unknown "$harness" "$sid" "$ready"
  [ "$FM_COVERAGE_LOOP" = off ] || return 1
  printf "this home's supervision loop is off: %s\n" "$FM_COVERAGE_LOOP_REASON"
}
