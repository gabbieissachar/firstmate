#!/usr/bin/env bash
# Behavior tests for the bare-stale repeat bound (bin/fm-watch.sh
# stale_status_repeat_absorbable): a finished worker whose idle pane hash keeps
# changing with its status log untouched is surfaced once, not once per hash.
#
# The audit found most of 248 actionable-stale cycle exits in 4.5 days were these
# repeats, each a 60-225 s turn: a `done`, `needs-decision` or old `paused` last
# record, a pane whose hash moved, nothing new in the log. The first sight already
# told firstmate. Each case runs the real watcher over a real status log.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-stale-repeat)
# The watcher keys every per-window marker by the shared endpoint key.
KEY=$(watch_window_key test:fm-done)

finished_worker_case() {  # <name> -> dir
  local name=$1 dir state
  dir=$(make_case "$name"); state="$dir/state"
  printf 'idle prompt, finished\n' > "$dir/pane.txt"
  printf 'window=test:fm-done\nkind=ship\n' > "$state/done.meta"
  printf 'done: shipped the change\n' > "$state/done.status"
  printf '%s' "$(seen_sig "$state/done.status")" > "$state/.seen-done_status"
  printf '%s' "$(hash_text "$(cat "$dir/pane.txt")")" > "$state/.hash-$KEY"
  printf '1\n' > "$state/.count-$KEY"
  printf '%s\n' "$dir"
}

start_finished_watcher() {  # <dir> [env assignments...]
  local dir=$1
  shift
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="test:fm-done" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 env "$@" "$WATCH" > "$dir/watch.out" &
}

wait_for_triage_line() {  # <state> <fixed-text> [limit-ticks]
  local state=$1 text=$2 limit=${3:-1200} i=0
  while [ "$i" -lt "$limit" ]; do
    grep -F "$text" "$state/.watch-triage.log" >/dev/null 2>&1 && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Surface the first sight and acknowledge it, leaving the repeat marker behind.
surface_first_sight() {  # <dir>
  local dir=$1 pid
  start_finished_watcher "$dir"; pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "the first sight of a finished idle pane did not surface"; }
  grep -Fx "stale: test:fm-done" "$dir/watch.out" >/dev/null \
    || fail "the first sight was not the plain stale wake: $(cat "$dir/watch.out")"
  ack_stopped_cycle "$dir/state" || fail "could not acknowledge the first-sight stale"
  [ -s "$dir/state/.stale-status-$KEY" ] || fail "the surfaced stale left no repeat marker"
}

test_a_new_pane_hash_with_an_unchanged_log_is_absorbed() {
  local dir state pid
  dir=$(finished_worker_case stale-repeat-absorb); state="$dir/state"
  surface_first_sight "$dir"
  printf 'idle prompt, finished (redrawn)\n' > "$dir/pane.txt"
  : > "$dir/watch.out"
  start_finished_watcher "$dir"; pid=$!
  wait_for_triage_line "$state" "absorbed bare stale" \
    || { reap "$pid"; fail "a repeat for an unchanged log was not absorbed and logged: $(cat "$state/.watch-triage.log" 2>/dev/null)"; }
  kill -0 "$pid" 2>/dev/null || fail "the watcher exited on an absorbed repeat: $(cat "$dir/watch.out")"
  [ ! -s "$dir/watch.out" ] || { reap "$pid"; fail "an absorbed repeat printed a wake: $(cat "$dir/watch.out")"; }
  reap "$pid"
  pass "a new pane hash with the status log untouched is absorbed after the first sight"
}

test_a_moved_status_log_or_the_cadence_surfaces_again() {
  local dir state pid
  dir=$(finished_worker_case stale-repeat-cadence); state="$dir/state"
  surface_first_sight "$dir"
  # The recheck cadence: with a one-second bound the same unchanged log surfaces
  # again, so a forgotten finished worker is never silenced for good.
  printf 'idle prompt, finished (redrawn twice)\n' > "$dir/pane.txt"
  sleep 2
  : > "$dir/watch.out"
  start_finished_watcher "$dir" FM_PAUSE_RESURFACE_SECS=1; pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "the repeat did not surface again once its cadence was due"; }
  grep -Fx "stale: test:fm-done" "$dir/watch.out" >/dev/null || fail "the due repeat was not a stale wake: $(cat "$dir/watch.out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the due repeat"

  # The log moved: a different status state is a new first sight.
  printf 'done: shipped a second change\n' >> "$state/done.status"
  printf '%s' "$(seen_sig "$state/done.status")" > "$state/.seen-done_status"
  printf 'idle prompt, finished again\n' > "$dir/pane.txt"
  : > "$dir/watch.out"
  start_finished_watcher "$dir"; pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "a moved status log did not surface its idle pane again"; }
  grep -Fx "stale: test:fm-done" "$dir/watch.out" >/dev/null || fail "the moved-log wake was not a stale wake: $(cat "$dir/watch.out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the moved-log stale"
  pass "an elapsed cadence or a moved status log surfaces the idle pane again"
}

test_an_unread_note_is_never_absorbed() {
  local dir state pid
  dir=$(finished_worker_case stale-repeat-note); state="$dir/state"
  surface_first_sight "$dir"
  # An informational note nobody presented is content the drain must show, so the
  # repeat bound steps aside even though no captain-relevant verb moved.
  printf 'note: something worth reading\n' >> "$state/done.status"
  printf '%s' "$(seen_sig "$state/done.status")" > "$state/.seen-done_status"
  # The repeat marker follows the log, so only the unread note can stop the bound.
  printf '%s' "$(status_observed_signature "$state/done.status")" > "$state/.stale-status-$KEY"
  printf 'idle prompt, finished (note case)\n' > "$dir/pane.txt"
  : > "$dir/watch.out"
  start_finished_watcher "$dir"; pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "an idle pane with an unread note was absorbed: $(cat "$state/.watch-triage.log" 2>/dev/null)"; }
  grep -Fx "stale: test:fm-done" "$dir/watch.out" >/dev/null || fail "the note case was not a stale wake: $(cat "$dir/watch.out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the note-case stale"
  pass "an unread note keeps the idle pane surfacing"
}

test_a_new_pane_hash_with_an_unchanged_log_is_absorbed
test_a_moved_status_log_or_the_cadence_surfaces_again
test_an_unread_note_is_never_absorbed
