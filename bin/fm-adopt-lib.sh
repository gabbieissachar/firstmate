#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_ADOPT_* results are read by sourcing callers.
# fm-adopt-lib.sh - the ONE owner of how firstmate recognises that a task's
# agent now lives in a different Herdr pane than its record names, and of how it
# takes the task over to that pane.
#
# The shape this exists for: the captain restarts a worker's session by hand
# (from a handoff, after closing its tab), the new session runs in a new pane,
# and state/<id>.meta still names the pane that closed. Nothing then tells
# "closed for good" from "moved to a live pane": fm-crew-state reports the target
# gone, and the only sanctioned recovery, `fm-control.sh <id> relaunch`, would
# start a SECOND agent beside the live one. `fm-control.sh <id> adopt` is the
# verb that points the record at the live pane instead, and this library is what
# it, `fm-crew-state.sh` (the hint that names the verb) and `fm-who.sh` (which
# must not call one agent two targets) share.
#
# Evidence, never inference. A pane is proven to hold a registered session only
# by Herdr's own registration: the session reference Herdr bound to the pane
# (`pane list`'s agent_session) equals the session id the plain session recorded
# when it registered (bin/fm-session-lib.sh). A name, a tab label, or a working
# directory can make a pane a CANDIDATE, so the hint may name it, but none of
# them licenses a rewrite.
#
# Herdr only. The agent_session registration is Herdr's; tmux records carry no
# socket identity to prove an endpoint gone (docs/agent-control.md "Reclaiming a
# task whose endpoint is gone"), and no other adapter exposes a session reference.
#
# Sourcing has no side effects. Functions that read Herdr or the registry say so;
# only fm_adopt_rewrite_meta, fm_adopt_restore_meta and fm_adopt_mark_doorbell
# write, and only the task's own record and inbox.

_FM_ADOPT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-backend.sh
. "$_FM_ADOPT_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-worker-label-lib.sh
. "$_FM_ADOPT_LIB_DIR/fm-worker-label-lib.sh"
# shellcheck source=bin/fm-leader-label-lib.sh
. "$_FM_ADOPT_LIB_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-session-lib.sh
. "$_FM_ADOPT_LIB_DIR/fm-session-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$_FM_ADOPT_LIB_DIR/fm-control-lib.sh"

# The inbox marker fm_task_inbox_doorbell_line reads (bin/fm-task-inbox-lib.sh
# owns the line it changes).
FM_ADOPT_DOORBELL_MARKER='.doorbell-path'

FM_ADOPT_ERROR=
FM_ADOPT_PANE=
FM_ADOPT_TAB=
FM_ADOPT_WORKSPACE=
FM_ADOPT_AGENT=
FM_ADOPT_AGENT_STATUS=
FM_ADOPT_SESSION_VALUE=
FM_ADOPT_PANE_LABEL=
FM_ADOPT_CWD=
FM_ADOPT_SESSION_ID=
FM_ADOPT_SESSION_PID=
FM_ADOPT_SESSION_CWD=

# The physical path of an existing directory, else the input, so a pane cwd and a
# worktree compare equal when one of them went through a symlink.
fm_adopt_real_path() {  # <dir>
  if [ -n "$1" ] && [ -d "$1" ]; then
    (cd -P -- "$1" 2>/dev/null && pwd) || printf '%s' "$1"
  else
    printf '%s' "$1"
  fi
}

# This state dir and the state dir of every secondmate home below it, one per
# line, each once. A pane is claimed by a task of ANY home in the tree, because
# a worker of a secondmate home is as real as one of the main home.
fm_adopt_state_dirs() {  # <state-dir>
  local -a dirs=("$1")
  local i=0 state meta home seen
  while [ "$i" -lt "${#dirs[@]}" ] && [ "$i" -lt 64 ]; do
    state=${dirs[$i]}
    i=$((i + 1))
    printf '%s\n' "$state"
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      [ "$(fm_meta_get "$meta" kind)" = secondmate ] || continue
      home=$(fm_meta_get "$meta" home)
      [ -n "$home" ] && [ -d "$home/state" ] || continue
      seen=0
      for state in "${dirs[@]}"; do
        [ "$state" != "$home/state" ] || seen=1
      done
      [ "$seen" -eq 1 ] || dirs+=("$home/state")
    done
  done
}

# Whether <meta>, found in <state>, is the task being adopted: the same record
# file in the home's own state dir. A task of the same id in a secondmate's home
# is a different task and never matches.
fm_adopt_is_self() {  # <meta> <state> <self-meta> <home-state>
  [ "$2" = "$4" ] && [ "${1##*/}" = "${3##*/}" ]
}

# Every task OTHER than <self-meta> whose record names <pane> of <herdr-session>,
# one "<task-id> <state-dir>" per line. Read-only.
fm_adopt_pane_claimants() {  # <herdr-session> <pane-id> <self-meta> <state-dir>
  local session=$1 pane=$2 self=$3 root=$4 state meta id
  while IFS= read -r state; do
    [ -n "$state" ] || continue
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      fm_adopt_is_self "$meta" "$state" "$self" "$root" && continue
      [ "$(fm_backend_of_meta "$meta")" = herdr ] || continue
      [ "$(fm_meta_get "$meta" herdr_session)" = "$session" ] || continue
      [ "$(fm_meta_get "$meta" herdr_pane_id)" = "$pane" ] || continue
      id=${meta##*/}
      printf '%s %s\n' "${id%.meta}" "$state"
    done
  done < <(fm_adopt_state_dirs "$root")
}

# Whether <label> already names someone else's pane: a leader (big-boss, the
# leader-* labels) or another task's worker label, either spelling. Prints what
# claims it and returns 0; returns 1 when nothing does. Read-only.
fm_adopt_label_owner() {  # <label> <self-meta> <state-dir>
  local label=$1 self=$2 root=$3 state meta id
  [ -n "$label" ] || return 1
  if fm_leader_label_is_alias "$label"; then
    printf 'the leader %s' "$label"
    return 0
  fi
  while IFS= read -r state; do
    [ -n "$state" ] || continue
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      fm_adopt_is_self "$meta" "$state" "$self" "$root" && continue
      id=${meta##*/}
      id=${id%.meta}
      if [ "$(fm_worker_label_of_meta "$meta" "$id")" = "$label" ] \
        || [ "$FM_WORKER_LABEL_LEGACY_PREFIX$id" = "$label" ] \
        || [ "$(fm_leader_label_of_meta "$meta")" = "$label" ]; then
        printf 'task %s' "$id"
        return 0
      fi
    done
  done < <(fm_adopt_state_dirs "$root")
  return 1
}

# Read the registered plain session <name>: sets FM_ADOPT_SESSION_ID, _PID and
# _CWD. Returns 1 with FM_ADOPT_ERROR set when the name is not a usable registry
# entry. A session whose record carries no session id cannot be proven to hold
# any pane, so it is refused rather than matched on nothing.
fm_adopt_session_lookup() {  # <name>
  local name=$1 registry meta
  FM_ADOPT_ERROR=
  FM_ADOPT_SESSION_ID=
  FM_ADOPT_SESSION_PID=
  FM_ADOPT_SESSION_CWD=
  fm_session_name_valid "$name" || {
    FM_ADOPT_ERROR="'$name' is not a valid registered session name"
    return 1
  }
  registry=$(fm_session_registry_dir)
  meta=$(fm_session_meta_path "$registry" "$name")
  [ -f "$meta" ] || {
    FM_ADOPT_ERROR="no session is registered as '$name' (looked in $registry); the session registers itself with fm-session register"
    return 1
  }
  FM_ADOPT_SESSION_ID=$(fm_session_meta_get "$meta" session_id)
  FM_ADOPT_SESSION_PID=$(fm_session_meta_get "$meta" pid)
  FM_ADOPT_SESSION_CWD=$(fm_session_meta_get "$meta" cwd)
  [ -n "$FM_ADOPT_SESSION_ID" ] || {
    FM_ADOPT_ERROR="the session registered as '$name' recorded no harness session id, so no pane can be proven to hold it"
    return 1
  }
}

fm_adopt_clear_pane() {
  FM_ADOPT_PANE=''
  FM_ADOPT_TAB=''
  FM_ADOPT_WORKSPACE=''
  FM_ADOPT_AGENT=''
  FM_ADOPT_AGENT_STATUS=''
  FM_ADOPT_SESSION_VALUE=''
  FM_ADOPT_PANE_LABEL=''
  FM_ADOPT_CWD=''
}

# Find the pane to adopt from the live inventory of <herdr-session>. At least one
# of <pane> and <session-id> is given ("" for the other). Sets FM_ADOPT_PANE,
# _TAB, _WORKSPACE, _AGENT, _AGENT_STATUS, _SESSION_VALUE, _PANE_LABEL and _CWD
# for exactly one pane, or returns 1 with FM_ADOPT_ERROR:
#   - a pane id alone names that pane;
#   - a session id alone names the one pane whose Herdr registration holds it;
#   - both must agree, so a typo in either cannot pick a different agent.
# Reads Herdr (one pane list).
fm_adopt_resolve_pane() {  # <herdr-session> <pane-id|""> <session-id|"">
  local session=$1 want_pane=$2 want_sid=$3 inventory row pane tab ws pane_agent astatus svalue plabel cwd
  local count=0 listing=''
  FM_ADOPT_ERROR=
  fm_adopt_clear_pane
  fm_backend_source herdr || {
    FM_ADOPT_ERROR="the herdr adapter could not be loaded"
    return 1
  }
  inventory=$(fm_backend_herdr_pane_inventory "$session") || {
    FM_ADOPT_ERROR="the pane list of herdr session '$session' could not be read, so no pane can be proven to hold the agent"
    return 1
  }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\037' read -r pane tab ws pane_agent astatus svalue plabel cwd <<<"$row"
    if [ -n "$want_pane" ] && [ "$pane" != "$want_pane" ]; then
      continue
    fi
    if [ -n "$want_sid" ] && { [ -z "$svalue" ] || [ "$svalue" != "$want_sid" ]; }; then
      continue
    fi
    count=$((count + 1))
    listing="${listing}${listing:+, }$pane"
    FM_ADOPT_PANE=$pane FM_ADOPT_TAB=$tab FM_ADOPT_WORKSPACE=$ws FM_ADOPT_AGENT=$pane_agent
    FM_ADOPT_AGENT_STATUS=$astatus FM_ADOPT_SESSION_VALUE=$svalue FM_ADOPT_PANE_LABEL=$plabel FM_ADOPT_CWD=$cwd
  done <<EOF
$inventory
EOF
  if [ "$count" -eq 1 ]; then
    return 0
  fi
  fm_adopt_clear_pane
  if [ "$count" -gt 1 ]; then
    FM_ADOPT_ERROR="more than one pane of herdr session '$session' holds that session ($listing); naming one with --pane would choose between live agents, so nothing was changed"
  elif [ -n "$want_pane" ] && [ -n "$want_sid" ]; then
    FM_ADOPT_ERROR="pane $want_pane of herdr session '$session' does not hold the registered session (its Herdr registration is not session $want_sid), so it is not the agent that was named"
  elif [ -n "$want_pane" ]; then
    FM_ADOPT_ERROR="herdr session '$session' has no pane $want_pane"
  else
    FM_ADOPT_ERROR="no pane of herdr session '$session' registers harness session $want_sid; the session is not running there (or its Herdr integration has not reported it yet)"
  fi
  return 1
}

# Whether the Herdr agent label <live-agent> and the recorded harness belong to
# the same adapter. Returns 1 only on a POSITIVE mismatch: both name a verified
# adapter family and the families differ. A label this table cannot map proves
# nothing either way, so it passes and the caller reports it.
fm_adopt_agent_matches_harness() {  # <live-agent> <recorded-harness>
  local live recorded
  live=$(fm_control_harness_family "$1") || return 0
  recorded=$(fm_control_harness_family "$2") || return 0
  [ "$live" = "$recorded" ]
}

# Rewrite one task record in place under its record lock, atomically, keeping a
# backup first. <pairs> are key=value words: a key already in the record is
# replaced where it stands (a duplicate of it is dropped), a key it lacks is
# appended, and every other line is kept byte for byte.
# The backup is the record as it was before THIS call, copied with its mode and
# times, so restoring it is a plain publish of that file.
# Returns 1 with FM_ADOPT_ERROR set when nothing was changed.
fm_adopt_rewrite_meta() {  # <meta> <state-dir> <backup> <key=value>...
  local meta=$1 state=$2 backup=$3 lock tmp line key pair seen_keys=' ' replaced status=0
  shift 3
  FM_ADOPT_ERROR=
  if ! declare -F fm_backlog_atomic_transition >/dev/null 2>&1; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$_FM_ADOPT_LIB_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$_FM_ADOPT_LIB_DIR/fm-backlog-transition-lib.sh"
  fi
  if ! declare -F fm_meta_lock_path >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$_FM_ADOPT_LIB_DIR/fm-wake-lib.sh"
  fi
  [ -f "$meta" ] && [ ! -L "$meta" ] || {
    FM_ADOPT_ERROR="$meta is not a regular task record"
    return 1
  }
  lock=$(fm_meta_lock_path "$meta") || {
    FM_ADOPT_ERROR="the task record lock for $meta could not be resolved"
    return 1
  }
  fm_lock_acquire_wait "$lock" || {
    FM_ADOPT_ERROR="the task record lock for $meta could not be taken"
    return 1
  }
  if ! cp -p "$meta" "$backup" 2>/dev/null; then
    fm_lock_release "$lock"
    FM_ADOPT_ERROR="the task record could not be backed up to $backup, so it was not changed"
    return 1
  fi
  tmp=$(mktemp "$state/.${meta##*/}.adopt.XXXXXX") || {
    fm_lock_release "$lock"
    FM_ADOPT_ERROR="the new task record could not be staged"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    replaced=
    for pair in "$@"; do
      key=${pair%%=*}
      case "$line" in
        "$key="*)
          replaced=1
          case "$seen_keys" in
            *" $key "*) ;;
            *)
              printf '%s\n' "$pair" >> "$tmp" || status=1
              seen_keys="$seen_keys$key "
              ;;
          esac
          break
          ;;
      esac
    done
    [ -n "$replaced" ] || printf '%s\n' "$line" >> "$tmp" || status=1
  done < "$meta" || status=1
  for pair in "$@"; do
    key=${pair%%=*}
    case "$seen_keys" in
      *" $key "*) ;;
      *) printf '%s\n' "$pair" >> "$tmp" || status=1 ;;
    esac
  done
  if [ "$status" -ne 0 ]; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    FM_ADOPT_ERROR="the new task record could not be written"
    return 1
  fi
  if ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$state"; then
    FM_ADOPT_ERROR="the new task record could not be published: ${FM_BACKLOG_TRANSITION_ERROR:-unknown error}"
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# Put the record <backup> back over <meta>, atomically and under the record lock.
fm_adopt_restore_meta() {  # <meta> <state-dir> <backup>
  local meta=$1 state=$2 backup=$3 lock tmp
  [ -f "$backup" ] || return 1
  declare -F fm_backlog_atomic_transition >/dev/null 2>&1 || return 1
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_acquire_wait "$lock" || return 1
  tmp=$(mktemp "$state/.${meta##*/}.adopt.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! cp -p "$backup" "$tmp" 2>/dev/null \
    || ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$state"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

# Leave the marker that makes this task's doorbell name its inbox directory, and
# make sure the inbox exists. A session fm-spawn did not launch has no
# $FM_TASK_INBOX, so the constant line would not lead it anywhere
# (bin/fm-task-inbox-lib.sh's fm_task_inbox_doorbell_line reads the marker).
fm_adopt_mark_doorbell() {  # <state-dir> <task-id>
  local inbox="$1/$2.inbox"
  mkdir -p "$inbox/handled" || return 1
  : > "$inbox/$FM_ADOPT_DOORBELL_MARKER"
}

# Whether the plain session registered as <name> and the task recorded in
# <child-meta> are ONE agent: the record says so (adopt writes the session it took
# over), or Herdr's registration for the pane the record names holds that
# session's id. Used by fm-who so a worker label and a session name that point at
# the same pane are one target, not an ambiguity. Reads the registry and, when
# the record alone does not settle it, one Herdr pane list.
fm_adopt_same_target() {  # <child-meta> <session-name>
  local meta=$1 name=$2 registry rmeta sid session pane inventory row p svalue
  registry=$(fm_session_registry_dir)
  rmeta=$(fm_session_meta_path "$registry" "$name")
  [ -f "$rmeta" ] || return 1
  sid=$(fm_session_meta_get "$rmeta" session_id)
  [ -n "$sid" ] || return 1
  if [ "$(fm_meta_get "$meta" adopted_session)" = "$name" ] \
    && [ "$(fm_meta_get "$meta" adopted_session_id)" = "$sid" ]; then
    return 0
  fi
  [ "$(fm_backend_of_meta "$meta")" = herdr ] || return 1
  session=$(fm_meta_get "$meta" herdr_session)
  pane=$(fm_meta_get "$meta" herdr_pane_id)
  [ -n "$session" ] && [ -n "$pane" ] || return 1
  fm_backend_source herdr || return 1
  inventory=$(fm_backend_herdr_pane_inventory "$session") || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\037' read -r p _ _ _ _ svalue _ _ <<<"$row"
    [ "$p" = "$pane" ] || continue
    [ -n "$svalue" ] && [ "$svalue" = "$sid" ]
    return
  done <<EOF
$inventory
EOF
  return 1
}

# For a task whose recorded Herdr pane is gone: the registered session that most
# likely moved to a new pane, so fm-crew-state can say so and name the verb.
# Prints "<session-name> <pane-id>" and returns 0 only when EXACTLY ONE
# registered session qualifies; zero or several print nothing and return 1.
#
# A session qualifies when its registered session id is the one Herdr holds for a
# live pane of the task's own Herdr session, that pane is not claimed by any
# other task, and something ties it to THIS task: the pane's own directory or
# the session's registered directory is the task's worktree, the pane carries the
# task's worker label, or the session is registered under the task id or label.
# That tie only decides whether to MENTION the session; `adopt` proves the pane
# again before it rewrites anything. Reads Herdr (one pane list) and, of the
# registry, only the records whose session id an open agent pane reports: a host
# keeps far more records than panes, and no other record can qualify.
fm_adopt_session_hint() {  # <meta> <task-id> <state-dir>
  local meta=$1 id=$2 root=$3 session worktree wt_real label registry rmeta name sid scwd
  local inventory row pane pane_agent svalue plabel cwd found=0 hit_name='' hit_pane=''
  [ "$(fm_backend_of_meta "$meta")" = herdr ] || return 1
  session=$(fm_meta_get "$meta" herdr_session)
  [ -n "$session" ] || session=$(fm_backend_target_of_meta "$meta")
  session=${session%%:*}
  worktree=$(fm_meta_get "$meta" worktree)
  [ -n "$session" ] && [ -n "$worktree" ] || return 1
  registry=$(fm_session_registry_dir)
  [ -d "$registry" ] || return 1
  fm_backend_source herdr || return 1
  [ "$(fm_backend_herdr_server_running_state "$session")" = running ] || return 1
  inventory=$(fm_backend_herdr_pane_inventory "$session") || return 1
  label=$(fm_worker_label_of_meta "$meta" "$id")
  wt_real=$(fm_adopt_real_path "$worktree")
  # Only a session whose id a live pane reports can qualify, so read just those records.
  # SC2062 reads the glob as grep's pattern; with -f - the patterns come from stdin.
  # shellcheck disable=SC2062
  while IFS= read -r rmeta; do
    [ -f "$rmeta" ] || continue
    name=${rmeta##*/}
    name=${name%.meta}
    sid=$(fm_session_meta_get "$rmeta" session_id)
    [ -n "$sid" ] || continue
    scwd=$(fm_session_meta_get "$rmeta" cwd)
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      IFS=$'\037' read -r pane _ _ pane_agent _ svalue plabel cwd <<<"$row"
      [ -n "$pane_agent" ] && [ "$svalue" = "$sid" ] || continue
      if [ "$(fm_adopt_real_path "$cwd")" = "$wt_real" ] \
        || { [ -n "$scwd" ] && [ "$(fm_adopt_real_path "$scwd")" = "$wt_real" ]; } \
        || [ "$plabel" = "$label" ] || [ "$name" = "$id" ] || [ "$name" = "$label" ]; then
        if [ -z "$(fm_adopt_pane_claimants "$session" "$pane" "$meta" "$root")" ]; then
          found=$((found + 1))
          hit_name=$name
          hit_pane=$pane
        fi
      fi
    done <<EOF
$inventory
EOF
  done < <(printf '%s\n' "$inventory" | awk -F '\037' '$4 != "" && $6 != "" { print "session_id=" $6 }' \
    | grep -lxF -f - "$registry"/*.meta 2>/dev/null)
  [ "$found" -eq 1 ] || return 1
  printf '%s %s' "$hit_name" "$hit_pane"
}
