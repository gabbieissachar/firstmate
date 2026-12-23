#!/usr/bin/env bash
# fm-roll-request-lib.sh - what bin/fm-roll-facts.sh, bin/fm-roll-finish.sh, and
# the context-rollover requests share: how a request is found from its note, the
# command a request names, and a working copy's base branch.
#
# Every rollover request names its note (a worker's note, a second mate's or the
# primary's pointer document) by absolute path, and that path is how the two
# scripts find the request again:
#   - this home's own session (the primary, or a leader rolling itself) when
#     $FM_HOME's state/rollover/.primary.request records the path as handoff=;
#   - otherwise the steering inbox $FM_TASK_INBOX, state/<id>.inbox in the home
#     that supervises the session, when one of its records, read or not, is a
#     rollover request naming the path.
#
# A roll that waits for a note records the note's path, and when it asked, in
# state/rollover/<id>.waiting (<id> is .primary for this home's own session),
# and removes the record when it stops waiting. A request with no such record
# was withdrawn or is finished, and neither script acts on it.
#
# Functions only, with no side effect when sourced. fm_roll_find and
# fm_roll_base_ref need fm_meta_get (bin/fm-backend.sh) from the caller.

# The FM_ROLL_* results are read by the scripts that source this.
# shellcheck disable=SC2034
FM_ROLL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fm_roll_quote() {  # <value>
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# The command a request names: <script> of this tree with <note>, behind any
# <NAME=value> settings the session needs.
fm_roll_command() {  # <script> <note> [<NAME=value>...]
  local script=$1 note=$2 word out=''
  shift 2
  for word in "$@"; do
    out="$out${word%%=*}=$(fm_roll_quote "${word#*=}") "
  done
  printf '%s%s %s' "$out" "$(fm_roll_quote "$FM_ROLL_LIB_DIR/$script")" "$(fm_roll_quote "$note")"
}

# Finds the request that names <note> and sets FM_ROLL_KIND (primary,
# secondmate, ship, or scout), FM_ROLL_CORR, FM_ROLL_STATE (the state directory
# the request is recorded in), and FM_ROLL_ID (the task id; empty for this
# home's own session). Returns 1 with the reason in FM_ROLL_ERROR.
fm_roll_find() {  # <note>
  local note=$1 state req inbox rec found=''
  FM_ROLL_KIND='' FM_ROLL_CORR='' FM_ROLL_STATE='' FM_ROLL_ID='' FM_ROLL_ERROR=''
  if [ -n "${FM_HOME:-}" ]; then
    state=${FM_STATE_OVERRIDE:-$FM_HOME/state}
    req="$state/rollover/.primary.request"
    if [ -f "$req" ] && [ "$(fm_meta_get "$req" handoff)" = "$note" ]; then
      FM_ROLL_KIND=primary FM_ROLL_CORR=$(fm_meta_get "$req" corr) FM_ROLL_STATE=$state
      return 0
    fi
  fi
  inbox=${FM_TASK_INBOX:-}
  inbox=${inbox%/}
  case "$inbox" in
    /*.inbox) ;;
    *)
      FM_ROLL_ERROR="no rollover request names $note (no open request of this home's own session does, and FM_TASK_INBOX names no steering inbox)"
      return 1
      ;;
  esac
  for rec in "$inbox"/handled/*.msg "$inbox"/*.msg; do
    [ -f "$rec" ] || continue
    grep -qF -- 'Context rollover: your session has passed' "$rec" 2>/dev/null || continue
    grep -qF -- "$note" "$rec" 2>/dev/null || continue
    found=$rec
  done
  if [ -z "$found" ]; then
    FM_ROLL_ERROR="no rollover request in $inbox names $note"
    return 1
  fi
  FM_ROLL_STATE=${inbox%/*}
  FM_ROLL_ID=${inbox##*/}
  FM_ROLL_ID=${FM_ROLL_ID%.inbox}
  FM_ROLL_CORR=$(grep -oE 'corr=[0-9a-f]{16}' "$found" 2>/dev/null | head -1)
  FM_ROLL_CORR=${FM_ROLL_CORR#corr=}
  if [ -z "$FM_ROLL_CORR" ]; then
    FM_ROLL_ERROR="the rollover request ${found##*/} in $inbox carries no correlation id"
    return 1
  fi
  if [ ! -f "$FM_ROLL_STATE/$FM_ROLL_ID.meta" ]; then
    FM_ROLL_ERROR="there is no task record $FM_ROLL_STATE/$FM_ROLL_ID.meta"
    return 1
  fi
  FM_ROLL_KIND=$(fm_meta_get "$FM_ROLL_STATE/$FM_ROLL_ID.meta" kind)
  case "$FM_ROLL_KIND" in
    secondmate|ship|scout) ;;
    '') FM_ROLL_KIND=ship ;;
    *) FM_ROLL_ERROR="a task of kind '$FM_ROLL_KIND' is not rolled"; return 1 ;;
  esac
}

fm_roll_wait_begin() {  # <state-dir> <id> <note> <asked-epoch>
  mkdir -p "$1/rollover" && printf '%s\n%s\n' "$3" "$4" > "$1/rollover/$2.waiting"
}

fm_roll_wait_end() {  # <state-dir> <id>
  rm -f "$1/rollover/$2.waiting"
}

# 0 when a roll waits for <note>.
fm_roll_waiting() {  # <state-dir> <id> <note>
  [ "$(sed -n '1p' "$1/rollover/$2.waiting" 2>/dev/null)" = "$3" ]
}

# What a session is told when fm_roll_find found its request and no roll waits.
fm_roll_gone_text() {  # <kind>
  printf 'no roll waits for this note any more (it was withdrawn, or it ended), so do not write the note, the ready line or a done answer for it. Carry on with your work, and start again anything you stopped for the restart.'
  [ "$1" != secondmate ] || printf ' Tell your parent channel in one line that the request arrived too late.'
}

# Acknowledges the unread rollover request that names <note> in the steering
# inbox, which is how the roll knows the session has read it. This home's own
# session has no inbox record for its request.
fm_roll_ack() {  # <note>
  local rec inbox=${FM_TASK_INBOX:-}
  [ -n "$inbox" ] || return 0
  for rec in "${inbox%/}"/*.msg; do
    [ -f "$rec" ] || continue
    grep -qF -- 'Context rollover: your session has passed' "$rec" || continue
    grep -qF -- "$1" "$rec" || continue
    "$FM_ROLL_LIB_DIR/fm-task-inbox-ack.sh" "${rec##*/}" || return 1
  done
}

# The first of <worktree>'s candidate base refs that resolves: its recorded base
# branch, the remote's default branch, then main or master.
fm_roll_base_ref() {  # <worktree> <meta>
  local wt=$1 b cand
  local -a cands=()
  b=$(fm_meta_get "$2" base_branch)
  [ -z "$b" ] || cands+=("origin/$b" "$b")
  cands+=("$(git -C "$wt" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)" origin/main main origin/master master)
  for cand in "${cands[@]}"; do
    [ -n "$cand" ] || continue
    git -C "$wt" rev-parse --verify --quiet "$cand^{commit}" >/dev/null 2>&1 || continue
    printf '%s' "$cand"
    return 0
  done
  return 1
}
