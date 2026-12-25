#!/usr/bin/env bash
# fm-progress-sweep.sh - which of this home's backlog items are orphaned.
#
# Every backlog item that should be progressing - In flight, or Queued and
# dispatchable now - must at every moment carry exactly one typed reason it is
# not progressing. An item with none is an orphan, and firstmate must act on it.
# This command is the single owner of that predicate. bin/fm-watch.sh consumes it
# twice, each behind its own opt-in flag: the heartbeat turns each orphan into a
# `check: progress-orphan` wake (config/progress-sweep), and a daily tick counts
# them into one `check: idle work` wake (config/idle-work).
#
# It is a pure read of structured state only, and never parses prose:
#   - this home's backlog rows, through bin/fm-tasks-axi.sh `list` and `ready`
#     (state, kind, repo, blocked, held, hold_kind - never a title or body);
#   - state/<id>.meta (kind, yolo, remote_host, the recorded endpoint, and the
#     captain-driven mark bin/fm-driver-lib.sh reads);
#   - whether a park record stands, state/<id>.review-park or
#     state/<id>.control-parked;
#   - the current-state verb from bin/fm-crew-state.sh (FM_CREW_STATE_BIN
#     overrides it, as for bin/fm-classify-lib.sh);
#   - the status-log folds bin/fm-classify-lib.sh owns (the declared-wait line
#     and the folded current declaration, where a still-open needs-decision or
#     blocked outranks any later unrelated event);
#   - the backend's agent-state probe (fm_backend_agent_state), since a pane
#     that still exists can hold a worker that exited to its shell;
#   - captain holds, which are backlog holds of kind captain;
#   - the project-capacity declaration (bin/fm-project-capacity-lib.sh), the
#     away-posture spend cap (bin/fm-afk-contract.sh), and, only when
#     config/lane-capacity exists, the lane count and host headroom from
#     bin/fm-capacity.sh's plain report. That report never reads the
#     quota-provider perspective, so the sweep makes no network call;
#   - file modification times of the status log, task record, and steering
#     inbox, which bound the grace window.
# It writes nothing.
#
# Typed reasons an In-flight row is progressing, checked in this order:
#   blocked-by      an open blocked-by edge on an open item
#   hold-<kind>     an active backlog hold (hold-captain for a captain hold;
#                   plain hold for a dated hold with no kind)
#   captain-held    the status log's verified captain-held transfer
#   captain-driven  the record is captain-driven and its worker is still at
#                   the endpoint
#   paused          the status log's current declared paused: wait, while someone
#                   will still end it (the rule below)
#   grace           under FM_PROGRESS_GRACE_SECS (default 600) since the newest
#                   of the status log, the task record, or a steering-inbox
#                   message - so a just-answered worker has time to restart
#   working         bin/fm-crew-state.sh reports the worker working from a
#                   run step or the pane (never from the status log alone)
#   paused          bin/fm-crew-state.sh reports a paused run step or pane
#   endpoint-unreadable
#                   the backend cannot answer the recorded endpoint's read
#                   (such as a failed tmux window inventory), so the next
#                   sweep looks again rather than calling the worker dead
#                   (also for a captain-driven or paused record)
#   idle-watched    a live, idle worker whose current declaration is not
#                   terminal; stale-pane supervision in bin/fm-watch.sh owns it
# A declared pause is a typed reason only while someone will end it: a live
# worker, a park record, or a wait the line itself states - `until <UTC>` still
# ahead, `[on=<date>]` not passed (UTC day), or `[on=stakeholder|partner|system]`
# written in the last 14 days. A `[wait=job]` line states no wait once the worker
# is gone, since the job went with it. The 14 days only bring the question back;
# nothing is closed by age. A paused row with no task record is judged like any
# other (grace, then no-task-record).
# Orphan reasons for an In-flight row, past every typed reason above:
#   captain-driven-no-window
#                   the record is captain-driven and its endpoint is gone, or
#                   remains while the backend reports its agent dead or missing
#                   (a parked one whose declared wait is a pause is paused)
#   wait-no-worker  the declared pause has no live worker, park record, or
#                   stated wait
#   no-task-record  the backlog says In flight but state/<id>.meta is absent
#   worker-dead     the recorded endpoint is gone, or none is recorded
#                   (worker-dead-after-done when its current declaration is
#                   done: finished work nobody has landed); also a pane that
#                   remains while the backend reports its agent dead or missing
#   ready-to-land   the finished work is within firstmate's merge authority
#                   (the task record says yolo=on)
#   finished-needs-landing-call
#                   finished work whose landing needs the captain's word
#   terminal-<verb> the worker is idle on a done, blocked, needs-decision, or
#                   failed declaration that nobody answered within the grace
#                   window (an open keyed question or blocker counts even after
#                   a later unrelated event)
#   stopped-<verb>  bin/fm-crew-state.sh reports the worker parked, blocked,
#                   or failed
# A Queued row that `tasks-axi ready` lists (unblocked, unheld, no active date
# gate) and that still carries a captain hold is the orphan captain-date-passed:
# the date the call was put off to has come, so it is owed a word whatever the
# capacity. Any other ready row is progressing only while capacity is genuinely
# full:
#   away-capacity-full     the away-posture spend cap is reached
#   lane-capacity-full     bin/fm-capacity.sh reports free_lanes=0: the
#                          config/lane-capacity cap is reached or a host
#                          headroom constraint holds
#   project-capacity-full  the project's declared capacity is reached
# otherwise it is the orphan queued-ready. A capacity read that fails or
# cannot be determined never counts as full.
# A ship or scout task record with no In-flight row is the orphan
# record-not-in-flight once it is older than the grace window (grace before
# that), so a record the backlog no longer runs is still named. A captain-driven
# one is judged by its window alone, as an In-flight row is.
#
# Rows owned by secondmate homes are out of scope: only this home's backlog is
# read, and a row or task record of kind secondmate, or a task record naming a
# remote_host, is skipped. A teardown or merge refusal is never an orphan to
# clear by force; the wake text says so, and the clearing action for
# it is a captain hold.
#
# Home resolution: FM_STATE_OVERRIDE, else $FM_HOME/state. The data and config
# directories are FM_DATA_OVERRIDE and FM_CONFIG_OVERRIDE, else the state
# directory's siblings, so a caller that names only a state directory never
# reads another home's backlog. A home with no data directory, or whose
# config/backlog-backend selects manual editing, has no structured rows.
#
# Usage: fm-progress-sweep.sh [--all]
# Output: one TAB-separated line per row, `orphan<TAB><id><TAB><reason>`; with
# --all, progressing rows are also printed as `progressing<TAB><id><TAB><reason>`.
# Exit 0 when the sweep completed (orphans or not), 1 when a structured source
# could not be read (the reason is on stderr), 2 on bad usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
HOME_DIR=$(dirname "$STATE")
DATA="${FM_DATA_OVERRIDE:-$HOME_DIR/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$HOME_DIR/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$HOME_DIR/projects}"
GRACE=${FM_PROGRESS_GRACE_SECS:-600}
case "$GRACE" in ''|*[!0-9]*) GRACE=600 ;; esac
ALL=0

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"
}

for arg in "$@"; do
  case "$arg" in
    --all) ALL=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'usage: %s [--all]\n' "$(basename "$0")" >&2; exit 2 ;;
  esac
done

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"

emit() {  # <orphan|progressing> <id> <reason>
  [ "$1" = orphan ] || [ "$ALL" -eq 1 ] || return 0
  printf '%s\t%s\t%s\n' "$1" "$2" "$3"
}

# Seconds since the newest grace anchor: the status log, the task record, or
# any steering-inbox message (pending or handled). 999999 when none exists.
newest_anchor_age() {  # <id>
  local id=$1 path age best=999999
  for path in "$STATE/$id.status" "$STATE/$id.meta" "$STATE/$id.inbox"/*.msg "$STATE/$id.inbox"/handled/*.msg; do
    [ -e "$path" ] || continue
    age=$(fm_path_age "$path")
    [ "$age" -lt "$best" ] && best=$age
  done
  printf '%s\n' "$best"
}

# The current-state verb from bin/fm-crew-state.sh, or unknown. Only the
# leading `state: <verb> · source: <source>` tokens are read; the detail prose
# never is. working and paused count only from a live source (run-step or
# pane): a status-log working or paused is the last event, not the current
# state.
crew_state_verb() {  # <id>
  local line verb src
  line=$(FM_STATE_OVERRIDE="$STATE" FM_CREW_STATE_NO_FORGE=1 "${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}" "$1" 2>/dev/null) || true
  case "$line" in state:\ *) ;; *) printf 'unknown\n'; return ;; esac
  verb=${line#state: }; verb=${verb%% *}
  src=${line#* · source: }; src=${src%% *}
  case "$verb:$src" in
    working:run-step|working:pane|paused:run-step|paused:pane) printf '%s\n' "$verb" ;;
    working:*|paused:*) printf 'unknown\n' ;;
    parked:*|done:*|blocked:*|failed:*|unknown:*) printf '%s\n' "$verb" ;;
    *) printf 'unknown\n' ;;
  esac
}

endpoint_alive() {  # <meta>
  local meta=$1 backend target id
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || return 1
  id=$(basename "$meta" .meta)
  fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1
}

# For an endpoint that was not found: 0 when the backend says the read itself
# failed (tmux or its server briefly cannot answer), so nothing says the worker
# is gone. A bare tmux pane id is answered by the pane list itself, so there a
# failed lookup stays the authoritative "gone".
endpoint_unreadable() {  # <meta>
  local target
  target=$(fm_backend_target_of_meta "$1")
  [ -n "$target" ] && [ "${target#%}" = "$target" ] \
    && [ "$(fm_backend_agent_state "$(fm_backend_of_meta "$1")" "$target")" = unreadable ]
}

# 0 when the backend reports the agent at a present endpoint dead or missing,
# such as a worker that exited to its shell.
agent_exited() {  # <meta>
  case "$(fm_backend_agent_state "$(fm_backend_of_meta "$1")" "$(fm_backend_target_of_meta "$1")")" in
    dead|missing) return 0 ;;
  esac
  return 1
}

# How long a stakeholder, partner, or system wait stands before the sweep asks
# about it again.
ON_WAIT_SECS=$((14 * 86400))

# 0 when a pause line states, by itself, when the wait ends or whom it is on.
wait_stated() {  # <pause-line>
  local until on at now
  ! status_is_job_wait "$1" || return 1
  fm_epoch_seconds_to now
  if until=$(status_paused_until "$1") && [ "$until" -gt "$now" ]; then return 0; fi
  on=$(status_line_wait_on "$1") || return 1
  case "$on" in
    stakeholder|partner|system)
      at=$(status_line_at_epoch "$1") && [ "$((now - at))" -le "$ON_WAIT_SECS" ] ;;
    *) [[ ! "$on" < "$(date -u +%Y-%m-%d)" ]] ;;
  esac
}

# Emit the row for a captain-driven record: the captain works in its window, so
# only a worker that is gone is anyone else's business, whether its window went
# with it or is left at a shell. A parked worker whose last word is still a pause
# was stopped on purpose and is not gone.
emit_driven() {  # <id> <meta>
  if { [ -e "$STATE/$1.review-park" ] || [ -e "$STATE/$1.control-parked" ]; } \
    && status_is_paused "$(status_declared_wait_line "$STATE/$1.status")"; then emit progressing "$1" paused
  elif endpoint_alive "$2" && ! agent_exited "$2"; then emit progressing "$1" captain-driven
  elif endpoint_unreadable "$2"; then emit progressing "$1" endpoint-unreadable
  else emit orphan "$1" captain-driven-no-window
  fi
}

# Emit the row for a task record whose declared wait is a pause.
emit_paused() {  # <id> <meta> <pause-line>
  local id=$1 meta=$2
  if [ -e "$STATE/$id.review-park" ] || [ -e "$STATE/$id.control-parked" ]; then
    emit progressing "$id" paused; return
  fi
  if endpoint_alive "$meta"; then
    agent_exited "$meta" || { emit progressing "$id" paused; return; }
  elif endpoint_unreadable "$meta"; then
    emit progressing "$id" endpoint-unreadable; return
  fi
  if wait_stated "$3"; then emit progressing "$id" paused; else emit orphan "$id" wait-no-worker; fi
}

# Read the rows of the one tasks-axi table labelled <label>; any other table in
# the listing (such as `ready`'s never-dispatchable ready_public_followups) is
# skipped. Prints `<id>\t<kind>\t<repo>\t<tail...>` where <tail> is the last
# <n> comma-separated fields; the title in between is never read. A field the
# listing quotes (a repo or title holding a comma, as in "demo,tools") is one
# field: commas inside its quotes do not split it, and a backslash escapes the
# next character inside the quotes.
listing_rows() {  # <label> <tail-field-count>
  awk -v label="$1" -v n="$2" '
    function split_fields(s, out,    i, ch, cur, q, k) {
      k = 0; cur = ""; q = 0
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (q && ch == "\\") { i++; cur = cur substr(s, i, 1); continue }
        if (ch == "\"") { q = !q; continue }
        if (!q && ch == ",") { out[++k] = cur; cur = ""; continue }
        cur = cur ch
      }
      out[++k] = cur
      return k
    }
    index($0, label "[") == 1 { inrows = 1; next }
    inrows && /^  [^ ]/ {
      line = substr($0, 3)
      c = split_fields(line, f)
      if (c < 4 + n) next
      out = f[1] "\t" f[3] "\t" f[4]
      for (i = c - n + 1; i <= c; i++) out = out "\t" f[i]
      print out
      next
    }
    { inrows = 0 }
  '
}

tasks_axi() {
  FM_DATA_OVERRIDE="$DATA" FM_HOME="$HOME_DIR" "$SCRIPT_DIR/fm-tasks-axi.sh" "$@"
}

[ -d "$DATA" ] || exit 0
fm_backlog_backend_manual "$CONFIG" && exit 0

if ! inflight_out=$(tasks_axi list --state in_flight --fields blocked,held,hold_kind --limit 100000 2>&1); then
  printf 'fm-progress-sweep: cannot read In-flight backlog rows: %s\n' "$(printf '%s\n' "$inflight_out" | sed -n '1p')" >&2
  exit 1
fi
if ! ready_out=$(tasks_axi ready 2>&1); then
  printf 'fm-progress-sweep: cannot read dispatchable Queued rows: %s\n' "$(printf '%s\n' "$ready_out" | sed -n '1p')" >&2
  exit 1
fi
# `ready` does not say how a row was held, and a passed date leaves hold_kind on.
if ! queued_out=$(tasks_axi list --state queued --fields hold_kind --limit 100000 2>&1); then
  printf 'fm-progress-sweep: cannot read Queued backlog rows: %s\n' "$(printf '%s\n' "$queued_out" | sed -n '1p')" >&2
  exit 1
fi
captain_queued=$'\n'"$(printf '%s\n' "$queued_out" | listing_rows tasks 1 | awk -F '\t' '$4 == "captain" { print $1 }')"$'\n'

# --- In flight ----------------------------------------------------------------
inflight_ids=$'\n'
while IFS=$'\t' read -r id kind _repo blocked held hold_kind; do
  [ -n "$id" ] || continue
  inflight_ids="$inflight_ids$id"$'\n'
  [ "$kind" != secondmate ] || continue
  meta="$STATE/$id.meta"
  if [ -f "$meta" ]; then
    [ "$(fm_meta_get "$meta" kind)" != secondmate ] || continue
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  fi
  if [ "$blocked" = yes ]; then emit progressing "$id" blocked-by; continue; fi
  if [ "$held" = yes ]; then
    case "$hold_kind" in ''|-) emit progressing "$id" hold ;; *) emit progressing "$id" "hold-$hold_kind" ;; esac
    continue
  fi
  wait_line=$(status_declared_wait_line "$STATE/$id.status")
  if status_is_captain_held "$wait_line"; then emit progressing "$id" captain-held; continue; fi
  if fm_driver_marked "$STATE" "$id"; then emit_driven "$id" "$meta"; continue; fi
  if [ -f "$meta" ] && status_is_paused "$wait_line"; then
    emit_paused "$id" "$meta" "$wait_line"
    continue
  fi
  if [ "$(newest_anchor_age "$id")" -lt "$GRACE" ]; then emit progressing "$id" grace; continue; fi
  if [ ! -f "$meta" ]; then emit orphan "$id" no-task-record; continue; fi
  verb=$(crew_state_verb "$id")
  case "$verb" in
    working) emit progressing "$id" working; continue ;;
    paused) emit progressing "$id" paused; continue ;;
  esac
  last=$(status_current_line "$STATE/$id.status" "$(fm_meta_get "$meta" kind)")
  if ! endpoint_alive "$meta"; then
    # A failed read is not a death: report it and let the next sweep look again
    # instead of claiming the worker died.
    if endpoint_unreadable "$meta"; then
      emit progressing "$id" endpoint-unreadable
      continue
    fi
    if [ "$(status_line_verb "$last")" = "done" ]; then
      emit orphan "$id" worker-dead-after-done
    else
      emit orphan "$id" worker-dead
    fi
    continue
  fi
  if [ "$verb" = "done" ]; then
    if [ "$(fm_meta_get "$meta" yolo)" = on ]; then
      emit orphan "$id" ready-to-land
    else
      emit orphan "$id" finished-needs-landing-call
    fi
    continue
  fi
  if status_is_terminal_verb "$last"; then
    emit orphan "$id" "terminal-$(status_line_verb "$last")"
    continue
  fi
  case "$verb" in
    parked|blocked|failed) emit orphan "$id" "stopped-$verb"; continue ;;
  esac
  if agent_exited "$meta"; then emit orphan "$id" worker-dead; continue; fi
  emit progressing "$id" idle-watched
done < <(printf '%s\n' "$inflight_out" | listing_rows tasks 3)

# --- Task records with no In-flight row -----------------------------------------
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  id=${meta##*/}; id=${id%.meta}
  case "$inflight_ids" in *$'\n'"$id"$'\n'*) continue ;; esac
  kind=$(fm_meta_get "$meta" kind)
  case "${kind:-ship}" in ship|scout) ;; *) continue ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  if fm_driver_marked "$STATE" "$id"; then emit_driven "$id" "$meta"; continue; fi
  if [ "$(newest_anchor_age "$id")" -lt "$GRACE" ]; then emit progressing "$id" grace
  else emit orphan "$id" record-not-in-flight
  fi
done

# --- Queued and dispatchable now ------------------------------------------------
away_full=0
if [ -f "$STATE/.afk-contract" ] \
  && FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1 \
  && [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = away ]; then
  cap=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" field spend_max_concurrent_workers 2>/dev/null || true)
  live=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" live-workers 2>/dev/null || true)
  case "$cap:$live" in
    *[!0-9:]*|:*|*:) ;;
    *) [ "$cap" -gt 0 ] && [ "$live" -ge "$cap" ] && away_full=1 ;;
  esac
fi

lane_full=0
if [ -e "$CONFIG/lane-capacity" ] \
  && cap_out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" "$SCRIPT_DIR/fm-capacity.sh" 2>/dev/null); then
  case "${cap_out%%$'\n'*}" in "capacity: free_lanes=0 "*) lane_full=1 ;; esac
fi

# 0 when <repo>'s declared machine capacity is reached. An undeclared,
# unreadable, or unmatched declaration is not "full": an unreadable one refuses
# every spawn, which firstmate must hear about rather than have masked here.
project_full() {  # <repo>
  local repo=$1 cfg dir lock
  [ -n "$repo" ] && [ "$repo" != - ] || return 1
  cfg=$(fm_project_capacity_config_dir "$HOME_DIR" "$CONFIG" 2>/dev/null) || return 1
  fm_project_capacity_lookup "$cfg" "$repo" || return 1
  [ -n "$FM_PROJECT_CAPACITY" ] || return 1
  dir="$PROJECTS/$repo"
  [ -d "$dir" ] || return 1
  dir=$(CDPATH='' cd -- "$dir" && pwd -P) || return 1
  lock=$(fm_treehouse_project_lock_path "$dir" 2>/dev/null) || return 1
  fm_project_capacity_occupants "$lock" "$dir" "$STATE" "" || return 1
  [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_PROJECT_CAPACITY" ]
}

while IFS=$'\t' read -r id kind repo _title; do
  [ -n "$id" ] || continue
  [ "$kind" != secondmate ] || continue
  case "$captain_queued" in *$'\n'"$id"$'\n'*) emit orphan "$id" captain-date-passed; continue ;; esac
  if [ "$away_full" -eq 1 ]; then emit progressing "$id" away-capacity-full; continue; fi
  if [ "$lane_full" -eq 1 ]; then emit progressing "$id" lane-capacity-full; continue; fi
  if project_full "$repo"; then emit progressing "$id" project-capacity-full; continue; fi
  emit orphan "$id" queued-ready
done < <(printf '%s\n' "$ready_out" | listing_rows ready 1)

exit 0
