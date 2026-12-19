#!/usr/bin/env bash
# shellcheck disable=SC2034 # Identity verdict globals are read by sourcing callers.
# fm-leader-label-lib.sh - the one rule for each persistent secondmate's leader
# label: the herdr pane and tab name that is that mate's identity in the shared
# `leader-space` workspace, and the alias `fm-send.sh` accepts for its task id.
#
# The label lives in the mate's own record as `leader_label=`, written at
# spawn. A record without that field falls back to the registered map below,
# so the five persistent mates keep their identity before any record is
# rewritten. `big-boss` is the primary's label: it is only read here, and no
# secondmate spawn ever sets it.
#
# fm_secondmate_identity_decide answers the question every secondmate spawn and
# relaunch asks first: is a live agent for this mate already running somewhere
# in its herdr session? A pane is that mate's when its label equals the leader
# label, or its cwd is the mate's home. The verdict says what to do next, and
# it never acts: callers in bin/fm-spawn.sh and bin/fm-secondmate-liveness-lib.sh
# carry out adoption, reuse, parking, or creation under their own locks.
#
# Requires the herdr adapter (bin/backends/herdr.sh) to be loaded first, because
# the identity functions read through fm_backend_herdr_cli.

set -u

FM_LEADER_PRIMARY_LABEL=big-boss

# fm_leader_label_fallback <task-id>: the registered label for a persistent mate
# whose record has no leader_label= yet. Prints nothing for any other id.
fm_leader_label_fallback() {
  case "$1" in
    secondmate-esim) printf '%s' leader-esim ;;
    secondmate-workspaceos-firstmate) printf '%s' leader-workspaceos ;;
    secondmate-nip) printf '%s' leader-nip ;;
    secondmate-fleet-watch) printf '%s' leader-fleet-watch ;;
    secondmate-personal-work) printf '%s' leader-personal-work ;;
    *) return 0 ;;
  esac
}

# fm_leader_label_of_meta <meta>: the label a record carries, else the registered
# fallback for its task id (the file's basename). Prints nothing when neither exists.
fm_leader_label_of_meta() {
  local meta=$1 label id
  label=$(awk -F= '$1 == "leader_label" { sub(/^[^=]*=/, ""); print; exit }' "$meta" 2>/dev/null)
  if [ -z "$label" ]; then
    id=${meta##*/}
    id=${id%.meta}
    label=$(fm_leader_label_fallback "$id")
  fi
  printf '%s' "$label"
}

# fm_leader_label_is_alias <raw>: true for a selector this library may resolve
# to a task id - the primary's label or any leader-* mate label.
fm_leader_label_is_alias() {
  case "$1" in
    "$FM_LEADER_PRIMARY_LABEL" | leader-*) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_leader_label_matches <label> <state-dir>: one task id per line for every
# record in <state-dir> whose leader label equals <label>. Read-only.
fm_leader_label_matches() {
  local label=$1 state=$2 meta id
  [ -n "$label" ] || return 0
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    [ "$(fm_leader_label_of_meta "$meta")" = "$label" ] || continue
    id=${meta##*/}
    printf '%s\n' "${id%.meta}"
  done
}

# fm_leader_label_task_id <raw> <state-dir>: prints the single task id that
# carries <raw> as its leader label. Returns 1 when none or more than one does.
fm_leader_label_task_id() {
  local raw=$1 state=$2 ids count
  ids=$(fm_leader_label_matches "$raw" "$state")
  count=$(printf '%s' "$ids" | grep -c '[^[:space:]]' || true)
  [ "$count" -eq 1 ] || return 1
  printf '%s' "$ids"
}

# fm_leader_real_path <dir>: the physical path of an existing directory, else
# the input unchanged, so pane cwd and home compare the same way when one of
# them goes through a symlink.
fm_leader_real_path() {
  if [ -n "$1" ] && [ -d "$1" ]; then
    (cd -P -- "$1" 2>/dev/null && pwd) || printf '%s' "$1"
  else
    printf '%s' "$1"
  fi
}

# fm_secondmate_identity_decide <task-id> <session> <leader-label> <home>
#
# Reads the herdr session's pane inventory and classifies every pane that is
# this mate's. Sets:
#
#   FM_SM_IDENT_VERDICT   none | adopt | reuse | conflict | unknown | unreadable
#   FM_SM_IDENT_SESSION   session the verdict applies to
#   FM_SM_IDENT_PANE      pane id for adopt or reuse
#   FM_SM_IDENT_TAB       tab id for adopt or reuse
#   FM_SM_IDENT_WS        workspace id for adopt or reuse
#   FM_SM_IDENT_MATCHES   one "pane(label=...,cwd=...,agent=...)" entry per match
#   FM_SM_IDENT_SIG       sorted match list, the key a parked conflict is held by
#
# none       no match: relaunch or create as today
# adopt      exactly one live match: take it over, spawn nothing
# reuse      no live match and one idle match (no agent running): relaunch into it
# conflict   two or more live matches: act on none of them
# unknown    a match whose agent state cannot be proven, or several idle matches
# unreadable the inventory could not be read, and the server is not stopped
#
# Returns 0 for a decided verdict and 1 only for unreadable.
fm_secondmate_identity_decide() {  # <task-id> <session> <leader-label> <home>
  local id=$1 session=$2 label=$3 home=$4
  local panes rows pane tab ws cwd lbl state home_real cwd_real
  local by_label by_cwd live_n=0 live_pane='' live_tab='' live_ws=''
  local idle_label_n=0 idle_label_pane='' idle_label_tab='' idle_label_ws=''
  local idle_cwd_n=0 idle_cwd_pane='' idle_cwd_tab='' idle_cwd_ws=''
  local unknown=0 matches='' sig=''
  FM_SM_IDENT_VERDICT=unreadable FM_SM_IDENT_SESSION=$session FM_SM_IDENT_PANE=''
  FM_SM_IDENT_TAB='' FM_SM_IDENT_WS='' FM_SM_IDENT_MATCHES='' FM_SM_IDENT_SIG=''

  # The adapter is sourced once per shell, and a caller that only reached it
  # through a command substitution has not loaded it here.
  declare -F fm_backend_herdr_cli >/dev/null 2>&1 || fm_backend_source herdr >/dev/null 2>&1 || true

  if ! panes=$(fm_backend_herdr_cli "$session" pane list 2>/dev/null) ||
    ! printf '%s' "$panes" | jq -e '(.result.panes | type) == "array"' >/dev/null 2>&1; then
    # A stopped server runs no agent, so there is nothing to duplicate.
    if [ "$(fm_backend_herdr_server_running_state "$session")" = stopped ]; then
      FM_SM_IDENT_VERDICT=none
      return 0
    fi
    return 1
  fi

  home_real=$(fm_leader_real_path "$home")
  rows=$(printf '%s' "$panes" | jq -r \
    '.result.panes[]? | [.pane_id // "", .tab_id // "", .workspace_id // "", .cwd // "", .label // ""] | join("\u001f")' \
    2>/dev/null)
  while IFS=$'\037' read -r pane tab ws cwd lbl; do
    [ -n "$pane" ] || continue
    by_label=0
    by_cwd=0
    [ -n "$label" ] && [ "$lbl" = "$label" ] && by_label=1
    if [ -n "$home" ] && [ -n "$cwd" ]; then
      cwd_real=$(fm_leader_real_path "$cwd")
      [ "$cwd_real" = "$home_real" ] && by_cwd=1
    fi
    { [ "$by_label" -eq 1 ] || [ "$by_cwd" -eq 1 ]; } || continue
    state=$(fm_backend_herdr_pane_agent_state "$session" "$pane")
    matches="${matches}${matches:+; }${pane}(label=${lbl:-none},cwd=${cwd:-none},agent=${state})"
    sig="${sig}${session}:${pane} "
    case "$state" in
      live)
        live_n=$((live_n + 1))
        live_pane=$pane
        live_tab=$tab
        live_ws=$ws
        ;;
      no-agent | stale-agent)
        if [ "$by_label" -eq 1 ]; then
          idle_label_n=$((idle_label_n + 1))
          idle_label_pane=$pane
          idle_label_tab=$tab
          idle_label_ws=$ws
        else
          idle_cwd_n=$((idle_cwd_n + 1))
          idle_cwd_pane=$pane
          idle_cwd_tab=$tab
          idle_cwd_ws=$ws
        fi
        ;;
      *) unknown=1 ;;
    esac
  done <<EOF
$rows
EOF
  FM_SM_IDENT_MATCHES=$matches
  FM_SM_IDENT_SIG=$(printf '%s' "$sig" | tr ' ' '\n' | sort | tr '\n' ' ')

  if [ "$unknown" -eq 1 ]; then
    FM_SM_IDENT_VERDICT=unknown
  elif [ "$live_n" -ge 2 ]; then
    FM_SM_IDENT_VERDICT=conflict
  elif [ "$live_n" -eq 1 ]; then
    FM_SM_IDENT_VERDICT=adopt
    FM_SM_IDENT_PANE=$live_pane FM_SM_IDENT_TAB=$live_tab FM_SM_IDENT_WS=$live_ws
  elif [ "$idle_label_n" -gt 1 ] || { [ "$idle_label_n" -eq 0 ] && [ "$idle_cwd_n" -gt 1 ]; }; then
    FM_SM_IDENT_VERDICT=unknown
  elif [ "$idle_label_n" -eq 1 ]; then
    FM_SM_IDENT_VERDICT=reuse
    FM_SM_IDENT_PANE=$idle_label_pane FM_SM_IDENT_TAB=$idle_label_tab FM_SM_IDENT_WS=$idle_label_ws
  elif [ "$idle_cwd_n" -eq 1 ]; then
    FM_SM_IDENT_VERDICT=reuse
    FM_SM_IDENT_PANE=$idle_cwd_pane FM_SM_IDENT_TAB=$idle_cwd_tab FM_SM_IDENT_WS=$idle_cwd_ws
  else
    FM_SM_IDENT_VERDICT=none
  fi
  return 0
}

# fm_secondmate_identity_rebind_meta <meta> <session> <workspace> <tab> <pane>
#
# Points a record's herdr endpoint at <pane>, replacing only the five endpoint
# fields and keeping every other line. The rewrite goes through a temp file and
# a rename, so a reader sees either the old record or the new one. Callers hold
# the per-home relaunch lock.
fm_secondmate_identity_rebind_meta() {
  local meta=$1 session=$2 ws=$3 tab=$4 pane=$5 tmp
  tmp="$(dirname "$meta")/.$(basename "$meta").rebind.$$"
  if awk -F= '
    $1 != "window" && $1 != "herdr_session" && $1 != "herdr_workspace_id" &&
    $1 != "herdr_tab_id" && $1 != "herdr_pane_id"
  ' "$meta" > "$tmp" 2>/dev/null &&
    printf 'window=%s:%s\nherdr_session=%s\nherdr_workspace_id=%s\nherdr_tab_id=%s\nherdr_pane_id=%s\n' \
      "$session" "$pane" "$session" "$ws" "$tab" "$pane" >> "$tmp" &&
    mv -f "$tmp" "$meta"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# fm_secondmate_identity_label <session> <pane> <tab> <label>: names the pane
# and its tab with the leader label. Returns nonzero when either rename fails.
fm_secondmate_identity_label() {
  fm_backend_herdr_cli "$1" pane rename "$2" "$4" >/dev/null 2>&1 &&
    fm_backend_herdr_cli "$1" tab rename "$3" "$4" >/dev/null 2>&1
}
