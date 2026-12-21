#!/usr/bin/env bash
# fm-rollover-owner-lib.sh - the primitives behind "one owner for a leader's
# session" (bin/fm-rollover.sh owns the rules built on them; its header and
# docs/configuration.md "A leader's own session" own the contract). A leader is
# a second mate whose own session can be rolled by its parent's pass and, when
# its home opted in, by its own home's pass; these functions make sure only one
# of them acts for the session at a time. Source only.
#
#   lease     <home>/state/rollover/.lease is a directory made by mkdir, which holds
#             `owner` (parent or self), the roller's `pid`, and `at`, for the whole
#             roll. A lease is live while its pid is alive and it is under four
#             hours old; a dead one is renamed aside by exactly one claimant.
#   stamp     <home>/state/rollover/.attempt holds "<owner> <epoch>" of the last
#             attempt by either side.
#
# Needs fm_path_age (bin/fm-wake-lib.sh) from its caller.
FM_OWNER_LEASE_HOME='' FM_OWNER_LEASE_ID=''

fm_owner_lease_dir() { printf '%s/state/rollover/.lease' "$1"; }

# Prints "<owner> <epoch>" of a live lease on <home>; fails when there is none.
fm_owner_lease_holder() {  # <home>
  local d pid owner at
  d=$(fm_owner_lease_dir "$1")
  [ -d "$d" ] || return 1
  pid=$(cat "$d/pid" 2>/dev/null || true)
  owner=$(cat "$d/owner" 2>/dev/null || true)
  at=$(cat "$d/at" 2>/dev/null || true)
  case "$at" in ''|*[!0-9]*) at=$(date +%s) ;; esac
  case "$pid" in
    ''|*[!0-9]*)
      # Just made, pid not written yet.
      [ "$(fm_path_age "$d")" -lt 60 ] || return 1
      printf '%s %s' "${owner:-unknown}" "$at"
      return 0
      ;;
  esac
  kill -0 "$pid" 2>/dev/null && [ "$(fm_path_age "$d")" -lt 14400 ] || return 1
  printf '%s %s' "${owner:-unknown}" "$at"
}

# Take <home>'s lease as <owner> for process <pid> (default: the caller's shell);
# fails when the other side holds a live one.
fm_owner_lease_take() {  # <home> <owner> [<pid>]
  local d stale pid=${3:-$$}
  d=$(fm_owner_lease_dir "$1")
  mkdir -p "$1/state/rollover" 2>/dev/null || return 1
  if ! mkdir "$d" 2>/dev/null; then
    fm_owner_lease_holder "$1" >/dev/null && return 1
    # A dead holder's directory is renamed aside, which one claimant wins.
    stale="$d.stale.$$"
    mv "$d" "$stale" 2>/dev/null || return 1
    rm -rf -- "$stale"
    mkdir "$d" 2>/dev/null || return 1
  fi
  printf '%s\n' "$pid" > "$d/pid"
  printf '%s\n' "$2" > "$d/owner"
  date +%s > "$d/at"
  FM_OWNER_LEASE_HOME=$1 FM_OWNER_LEASE_ID=$pid
}

# Release the lease this shell took, and only that one.
fm_owner_lease_release() {
  local d
  [ -n "$FM_OWNER_LEASE_HOME" ] || return 0
  d=$(fm_owner_lease_dir "$FM_OWNER_LEASE_HOME")
  [ "$(cat "$d/pid" 2>/dev/null || true)" != "$FM_OWNER_LEASE_ID" ] || rm -rf -- "$d"
  FM_OWNER_LEASE_HOME='' FM_OWNER_LEASE_ID=''
}

# Record that <owner> is attempting a roll on <home> now.
fm_owner_stamp_attempt() {  # <home> <owner>
  local f="$1/state/rollover/.attempt"
  mkdir -p "$1/state/rollover" 2>/dev/null || return 0
  printf '%s %s\n' "$2" "$(date +%s)" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null || true
}

# 0 when someone other than <me> attempted on <home> within <bound> seconds;
# prints how many seconds ago.
fm_owner_other_attempted() {  # <home> <me> <bound>
  local owner at
  [ -f "$1/state/rollover/.attempt" ] || return 1
  read -r owner at < "$1/state/rollover/.attempt" || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$owner" ] && [ "$owner" != "$2" ] || return 1
  [ $(( $(date +%s) - at )) -lt "$3" ] || return 1
  printf '%s' "$(( $(date +%s) - at ))"
}
