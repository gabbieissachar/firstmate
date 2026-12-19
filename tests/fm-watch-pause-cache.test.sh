#!/usr/bin/env bash
# Behavior tests for the watcher's declared-pause verdict cache
# (bin/fm-watch.sh pause_verdict_cached / pause_verdict_record).
#
# A worker that declared a wait was evaluated again on every poll only to be
# absorbed again: the same five paused workers cost 10-35 s of every iteration in
# one home, one "absorbed stale (paused, awaiting external ...)" line each, every
# poll. The cache lets the following polls skip that evaluation until the pane
# hash or the status log moves or the recheck cadence comes due. Each triage line
# is one evaluation, so counting them through the real watcher counts the work.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-pause-cache)

paused_evaluations() {  # <state>
  grep -c "absorbed stale (paused, awaiting external" "$1/.watch-triage.log" 2>/dev/null || true
}

# Wait until the triage log holds at least <count> paused evaluations.
wait_for_evaluations() {  # <state> <count> [limit-ticks]
  local state=$1 count=$2 limit=${3:-900} i=0 seen
  while [ "$i" -lt "$limit" ]; do
    seen=$(paused_evaluations "$state")
    [ "${seen:-0}" -lt "$count" ] || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# A paused worker whose pane is already stably stale, so the first poll after
# startup reaches the declared-pause evaluation.
paused_worker_case() {  # <name> -> dir
  local name=$1 dir state window key pane_hash
  dir=$(make_case "$name"); state="$dir/state"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  printf 'paused: holding for the upstream tool release\n' > "$state/held.status"
  printf '%s' "$(seen_sig "$state/held.status")" > "$state/.seen-held_status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

start_paused_watcher() {  # <dir> [extra env assignments...]
  local dir=$1
  shift
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="test:fm-held" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release' \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 env "$@" "$WATCH" > "$dir/watch.out" &
}

# Poll cycles that leave the evaluation count where it is, proving the skip
# rather than a watcher that simply stopped looping.
quiet_cycles() {  # <state> <pid> <cycles> <expected-evaluations>
  local state=$1 pid=$2 cycles=$3 expected=$4 n=0
  while [ "$n" -lt "$cycles" ]; do
    wait_poll_cycle "$state" "$pid" 600 || return 1
    n=$((n + 1))
  done
  [ "$(paused_evaluations "$state")" -eq "$expected" ]
}

test_declared_pause_is_evaluated_once_then_cached() {
  local dir state pid
  dir=$(paused_worker_case pause-cache-once); state="$dir/state"
  start_paused_watcher "$dir"; pid=$!
  wait_for_evaluations "$state" 1 || { reap "$pid"; fail "the watcher never evaluated the declared pause"; }
  quiet_cycles "$state" "$pid" 6 1 \
    || { reap "$pid"; fail "a declared pause was evaluated again on later polls ($(paused_evaluations "$state") evaluations): $(cat "$state/.watch-triage.log")"; }
  [ -s "$state/.pause-verdict-$(watch_window_key test:fm-held)" ] || { reap "$pid"; fail "no verdict was cached for the declared pause"; }
  [ ! -s "$dir/watch.out" ] || { reap "$pid"; fail "the cached pause woke firstmate: $(cat "$dir/watch.out")"; }
  reap "$pid"
  pass "a declared pause is evaluated once and then skipped while nothing moves"
}

test_cache_is_dropped_when_the_status_log_or_the_pane_moves() {
  local dir state pid
  dir=$(paused_worker_case pause-cache-moves); state="$dir/state"
  start_paused_watcher "$dir"; pid=$!
  wait_for_evaluations "$state" 1 || { reap "$pid"; fail "the watcher never evaluated the declared pause"; }
  quiet_cycles "$state" "$pid" 3 1 || { reap "$pid"; fail "the pause was not cached before the invalidation cases"; }
  # The status log moved (mtime only, so no signal wake): evaluate again.
  sleep 1
  touch "$state/held.status"
  wait_for_evaluations "$state" 2 || { reap "$pid"; fail "a moved status log did not invalidate the cached verdict"; }
  quiet_cycles "$state" "$pid" 3 2 || { reap "$pid"; fail "the pause was not re-cached after the status log moved: $(cat "$state/.watch-triage.log")"; }
  # The pane moved: a new hash is a new first sight.
  printf 'idle, holding for upstream (token 2)' > "$dir/pane.txt"
  wait_for_evaluations "$state" 3 || { reap "$pid"; fail "a moved pane hash did not invalidate the cached verdict"; }
  reap "$pid"
  pass "a moved status log or pane hash drops the cached verdict and the pause is evaluated again"
}

test_cache_expires_at_the_recheck_cadence() {
  local dir state pid
  dir=$(paused_worker_case pause-cache-cadence); state="$dir/state"
  # The cadence pause_state_class re-reads crew state on bounds the cache: with a
  # 3 s cadence the verdict must be decided again without anything else moving.
  start_paused_watcher "$dir" FM_STALE_ESCALATE_SECS=3; pid=$!
  wait_for_evaluations "$state" 1 || { reap "$pid"; fail "the watcher never evaluated the declared pause"; }
  wait_for_evaluations "$state" 2 || { reap "$pid"; fail "the cached verdict never came due again at its cadence"; }
  reap "$pid"
  pass "the cached verdict comes due again at the existing recheck cadence"
}

# The verdict is stored in the state directory, so it outlives the watcher that
# wrote it. A watcher restarted with a different backstop interval, or with the
# parked-wait gate switched, decides the window under different rules and must not
# honor a verdict whose due time was computed under the old ones. Each start is a
# handling successor, so the downtime a kill leaves behind is not announced as a
# wake that would end the run before it could be observed.
test_cache_is_dropped_when_the_cadence_settings_change_across_a_restart() {
  local dir state pid
  dir=$(paused_worker_case pause-cache-settings); state="$dir/state"
  mkdir -p "$dir/config" "$dir/data"
  start_paused_watcher "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"; pid=$!
  wait_for_evaluations "$state" 1 || { reap "$pid"; fail "the watcher never evaluated the declared pause"; }
  quiet_cycles "$state" "$pid" 3 1 || { reap "$pid"; fail "the pause was not cached before the restart cases"; }
  reap "$pid"
  # Control: the same settings after a restart keep honoring the cached verdict.
  start_paused_watcher "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"; pid=$!
  quiet_cycles "$state" "$pid" 4 1 \
    || { reap "$pid"; fail "a restart with unchanged settings evaluated the cached pause again: $(cat "$state/.watch-triage.log")"; }
  reap "$pid"
  # A different backstop interval is a different rule.
  start_paused_watcher "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
    FM_PARKED_BACKSTOP_SECS=3600; pid=$!
  wait_for_evaluations "$state" 2 || { reap "$pid"; fail "a changed backstop interval did not drop the cached verdict"; }
  quiet_cycles "$state" "$pid" 3 2 || { reap "$pid"; fail "the pause was not re-cached under the new backstop interval"; }
  reap "$pid"
  # So is the gate switched off.
  : > "$dir/config/parked-wake-gate-off"
  start_paused_watcher "$dir" FM_WATCH_HANDLING_SUCCESSOR=1 FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
    FM_PARKED_BACKSTOP_SECS=3600; pid=$!
  wait_for_evaluations "$state" 3 || { reap "$pid"; fail "switching the parked-wait gate did not drop the cached verdict"; }
  reap "$pid"
  pass "a restart with a changed backstop interval or gate switch evaluates the cached pause again"
}

test_declared_pause_is_evaluated_once_then_cached
test_cache_is_dropped_when_the_status_log_or_the_pane_moves
test_cache_expires_at_the_recheck_cadence
test_cache_is_dropped_when_the_cadence_settings_change_across_a_restart
