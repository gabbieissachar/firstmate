#!/usr/bin/env bash
# fm-driver-lib.sh - readers for the captain-driven mark on a task record.
#
# Sourced, never executed. bin/fm-driver.sh owns writing the mark and its header
# owns the contract; this file only answers questions about it, so the watcher,
# the drain, the snapshots, rollover and teardown all read one definition.
#
# The mark is three lines of state/<id>.meta:
#   driver=captain          the captain works with this crew in its own window
#   driver_since=<epoch>    when the mark was set
#   driver_by=<who>         captain, leader, spawn, or crew
# An absent or any other driver= value means the supervisors drive the crew, as
# they always did. The last driver= line wins, like every other meta key.
#
# state/<id>.captain-typed is the typing detector's evidence (bin/fm-captain-typed.sh):
# its mtime is the last time a prompt that was not a Firstmate doorbell reached
# the crew's window. It is evidence only and never marks or clears anything.
#
# Every reader takes the state directory and the task id, never a path, and
# treats an id that could escape the state directory as unmarked.
#
# Functions (all quiet, status 0 = yes):
#   fm_driver_id_valid <id>
#   fm_driver_marked <state> <id>               the record says driver=captain
#   fm_driver_get <state> <id> <key>            prints the last value of <key>
#   fm_driver_typed_epoch <state> <id>          prints the evidence file's mtime
#   fm_driver_engaged_epoch <state> <id>        prints the later of typed and since
#   fm_driver_engaged_within <state> <id> <secs> [<now>]
#   fm_driver_typed_within <state> <id> <secs> [<now>]
#   fm_driver_marked_ids <state>                prints every marked id, sorted
#   fm_driver_reported_within <state> <id> <secs> [<now>]
#                                               the crew's own self-report is that recent
#   fm_driver_proposed_ids <state>              prints every UNMARKED crew the captain
#                                               typed to, or that reported he did, within
#                                               the last day (a proposal, never a mark)
#
# FM_DRIVER_ENGAGED_SECS (default 86400) is how long after the captain last typed
# to a marked crew the supervisors leave it alone; it is the one definition of
# "within the last day" that the watcher, rollover and the proposals share.

FM_DRIVER_ENGAGED_SECS_DEFAULT=86400
_FM_DRIVER_UNAME_S=${_FM_DRIVER_UNAME_S:-${_FM_CLASSIFY_UNAME_S:-${_FM_UNAME:-$(uname -s 2>/dev/null)}}}

fm_driver_engaged_secs() {
  case "${FM_DRIVER_ENGAGED_SECS:-}" in
    ''|*[!0-9]*|0) printf '%s' "$FM_DRIVER_ENGAGED_SECS_DEFAULT" ;;
    *) printf '%s' "$FM_DRIVER_ENGAGED_SECS" ;;
  esac
}

fm_driver_id_valid() {  # <id>
  case "${1-}" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

fm_driver_get() {  # <state> <id> <key>
  local meta line value=''
  fm_driver_id_valid "${2-}" || return 0
  meta="${1%/}/$2.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$3="*) value=${line#*=} ;;
    esac
  done < "$meta" 2>/dev/null || true
  printf '%s' "$value"
}

fm_driver_marked() {  # <state> <id>
  local meta line marked=1
  fm_driver_id_valid "${2-}" || return 1
  meta="${1%/}/$2.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      driver=captain) marked=0 ;;
      driver=*) marked=1 ;;
    esac
  done < "$meta" 2>/dev/null || true
  return "$marked"
}

fm_driver_typed_epoch() {  # <state> <id>
  local f epoch
  fm_driver_id_valid "${2-}" || return 1
  f="${1%/}/$2.captain-typed"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  if [ "$_FM_DRIVER_UNAME_S" = Darwin ]; then
    epoch=$(LC_ALL=C /usr/bin/stat -f '%m' "$f" 2>/dev/null) || return 1
  else
    epoch=$(LC_ALL=C stat -c '%Y' "$f" 2>/dev/null) || return 1
  fi
  case "$epoch" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$epoch"
}

fm_driver_engaged_epoch() {  # <state> <id>
  local typed since best=''
  typed=$(fm_driver_typed_epoch "$1" "$2" 2>/dev/null) || typed=
  since=$(fm_driver_get "$1" "$2" driver_since)
  case "$since" in ''|*[!0-9]*) since= ;; esac
  best=${typed:-}
  if [ -n "$since" ] && { [ -z "$best" ] || [ "$since" -gt "$best" ]; }; then
    best=$since
  fi
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

_fm_driver_within() {  # <epoch> <secs> [<now>]
  local epoch=$1 secs=$2 now=${3:-}
  if [ -z "$now" ]; then
    if command -v fm_epoch_seconds_to >/dev/null 2>&1; then
      fm_epoch_seconds_to now
    else
      now=$(date +%s)
    fi
  fi
  # A stamp in the future is clock skew, not engagement from tomorrow.
  [ "$epoch" -le "$now" ] || return 1
  [ $((now - epoch)) -lt "$secs" ]
}

fm_driver_engaged_within() {  # <state> <id> <secs> [<now>]
  local epoch
  epoch=$(fm_driver_engaged_epoch "$1" "$2") || return 1
  _fm_driver_within "$epoch" "$3" "${4:-}"
}

fm_driver_typed_within() {  # <state> <id> <secs> [<now>]
  local epoch
  epoch=$(fm_driver_typed_epoch "$1" "$2") || return 1
  _fm_driver_within "$epoch" "$3" "${4:-}"
}

# 0 when the crew's own status log carries its captain-driven self-report -
# `working [key=captain-driven] [at=<epoch>]: ...`, the line the generated brief
# tells a crew to append the first time a turn in its window was typed by the
# captain - stamped within <secs>. A harness the typing detector cannot read, a
# Codex crew for one, leaves only this evidence.
# The newest [at=<epoch>] stamp among the lines of <file> that carry the
# [key=captain-driven] tag, in the named variable (empty when there is none).
# Read with the shell's own loop: this runs for every task on every drain, and
# the awk it replaces was a process start per task. A stamp is the first
# well-formed [at=<digits>] in its line; a stamp too long to compare in shell
# arithmetic sends the whole file to the original awk, so such a line still
# gets the answer it always did.
_fm_driver_latest_report_at() {  # <output-variable> <file>
  local _fm_dr_line _fm_dr_rest _fm_dr_digits _fm_dr_best=0 _fm_dr_long=0
  while IFS= read -r _fm_dr_line || [ -n "$_fm_dr_line" ]; do
    case "$_fm_dr_line" in *'[key=captain-driven]'*) ;; *) continue ;; esac
    _fm_dr_rest=$_fm_dr_line
    while :; do
      case "$_fm_dr_rest" in *'[at='*) ;; *) break ;; esac
      _fm_dr_rest=${_fm_dr_rest#*'[at='}
      _fm_dr_digits=${_fm_dr_rest%%[!0-9]*}
      [ -n "$_fm_dr_digits" ] || continue
      case "${_fm_dr_rest#"$_fm_dr_digits"}" in
        ']'*)
          if [ "${#_fm_dr_digits}" -gt 15 ]; then _fm_dr_long=1; else
            _fm_dr_digits=$((10#$_fm_dr_digits))
            [ "$_fm_dr_digits" -le "$_fm_dr_best" ] || _fm_dr_best=$_fm_dr_digits
          fi
          break
          ;;
      esac
    done
  done 2>/dev/null < "$2" || return 1
  if [ "$_fm_dr_long" -eq 1 ]; then
    _fm_dr_best=$(awk '/\[key=captain-driven\]/ { if (match($0, /\[at=[0-9]+\]/)) { v = substr($0, RSTART + 4, RLENGTH - 5) + 0; if (v > m) m = v } } END { if (m > 0) printf "%d", m }' "$2" 2>/dev/null) || return 1
  elif [ "$_fm_dr_best" -le 0 ]; then
    _fm_dr_best=
  fi
  printf -v "$1" '%s' "$_fm_dr_best"
}

fm_driver_reported_within() {  # <state> <id> <secs> [<now>]
  local f at
  fm_driver_id_valid "${2-}" || return 1
  f="${1%/}/$2.status"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  _fm_driver_latest_report_at at "$f" || return 1
  [ -n "$at" ] || return 1
  _fm_driver_within "$at" "$3" "${4:-}"
}

fm_driver_proposed_ids() {  # <state>
  local state=${1%/} meta id secs
  secs=$(fm_driver_engaged_secs)
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    fm_driver_marked "$state" "$id" && continue
    [ "$(fm_driver_get "$state" "$id" kind)" != secondmate ] || continue
    fm_driver_typed_within "$state" "$id" "$secs" || fm_driver_reported_within "$state" "$id" "$secs" || continue
    printf '%s\n' "$id"
  done
}

fm_driver_marked_ids() {  # <state>
  local state=${1%/} meta id
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    fm_driver_marked "$state" "$id" || continue
    printf '%s\n' "$id"
  done
}
