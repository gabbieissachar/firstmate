#!/usr/bin/env bash
# Behavior tests for the watcher's state-directory sweep (bin/fm-watch.sh
# state_sweep, bin/fm-wake-lib.sh fm_lock_sweep_leaked_owners).
#
# A busy home accumulated about 1540 leaked lock-owner directories and about 910
# per-window marker files for windows that no longer exist, growing without
# bound. The sweep must remove exactly what is provably dead and never touch a
# live lock owner or a live window's marker, so every case here pairs what goes
# with what must stay.

# shellcheck disable=SC2016  # the sweep script handed to bash -c is single-quoted on purpose
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-state-sweep)
DAY=86400
# The sweep compares each marker against the shared endpoint key of the recorded windows.
LIVE_KEY=$(watch_window_key test:fm-live)

age_path() {  # <path> <seconds>: set the mtime that many seconds into the past
  set_mtime "$(( $(date +%s) - $2 ))" "$1"
}

# A state directory with one live window and one entry of every kind the sweep
# decides on. Echoes the case dir.
sweep_case() {  # <name>
  local name=$1 dir state live pid
  dir=$(make_case "$name"); state="$dir/state"
  printf 'window=test:fm-live\nkind=ship\n' > "$state/live.meta"
  printf 'working: step\n' > "$state/live.status"
  printf '%s' "$(seen_sig "$state/live.status")" > "$state/.seen-live_status"

  # Per-window markers: a live window's (old but kept), an orphan's (old, gone),
  # an orphan's that is still young (kept), across the prefixes where one starts
  # with another.
  for live in .hash-$LIVE_KEY .stale-since-$LIVE_KEY .stale-status-$LIVE_KEY .paused-$LIVE_KEY .pause-verdict-$LIVE_KEY; do
    : > "$state/$live"; age_path "$state/$live" $((2 * DAY))
  done
  for live in .hash-gone_fm-x .count-gone_fm-x .stale-gone_fm-x .stale-since-gone_fm-x .stale-status-gone_fm-x \
    .paused-gone_fm-x .paused-rechecked-gone_fm-x .paused-resurfaced-gone_fm-x .wedge-escalations-gone_fm-x \
    .pause-verdict-gone_fm-x .parked-surfaced-gone_fm-x; do
    : > "$state/$live"; age_path "$state/$live" $((2 * DAY))
  done
  : > "$state/.hash-gone_fm-young"
  # A marker writer killed before its rename leaves a temp file.
  : > "$state/.seen-old_status.tmp.1.2"; age_path "$state/.seen-old_status.tmp.1.2" $((2 * DAY))
  : > "$state/.seen-new_status.tmp.1.2"

  # Lock-owner directories: leaked (dead pid, nothing points at it), live lock
  # (the lock symlink points at it), unlinked but its pid is alive, and a young
  # leak a process may still be staging.
  mkdir "$state/.meta-leak.lock.owner.AAAAAA"
  printf '99999999\n' > "$state/.meta-leak.lock.owner.AAAAAA/pid"
  mkdir "$state/.meta-live.lock.owner.BBBBBB"
  printf '99999999\n' > "$state/.meta-live.lock.owner.BBBBBB/pid"
  ln -s "$state/.meta-live.lock.owner.BBBBBB" "$state/.meta-live.lock"
  # Detached from the case's stdout, or the command substitution that builds the
  # case would wait for this process.
  sleep 600 >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" > "$dir/alive.pid"
  mkdir "$state/.meta-alive.lock.owner.CCCCCC"
  printf '%s\n' "$pid" > "$state/.meta-alive.lock.owner.CCCCCC/pid"
  mkdir "$state/.meta-young.lock.owner.DDDDDD"
  printf '99999999\n' > "$state/.meta-young.lock.owner.DDDDDD/pid"
  for live in .meta-leak.lock.owner.AAAAAA .meta-live.lock.owner.BBBBBB .meta-alive.lock.owner.CCCCCC; do
    age_path "$state/$live" $((2 * DAY))
  done
  printf '%s\n' "$dir"
}

stop_alive() {  # <dir>
  local pid
  pid=$(cat "$1/alive.pid" 2>/dev/null || true)
  [ -z "$pid" ] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
}

# Run state_sweep through the production watcher functions.
run_sweep() {  # <dir> [env assignments...]
  local dir=$1
  shift
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$dir/state" env "$@" \
    bash -c '. "$1" && state_sweep' _ "$WATCH" >/dev/null 2>&1
}

assert_present() {  # <path> <why>
  [ -e "$1" ] || [ -L "$1" ] || fail "$2: ${1##*/} is gone"
}

assert_gone() {  # <path> <why>
  [ ! -e "$1" ] && [ ! -L "$1" ] || fail "$2: ${1##*/} is still there"
}

test_the_sweep_removes_only_what_is_dead() {
  local dir state name
  dir=$(sweep_case sweep-dead); state="$dir/state"
  run_sweep "$dir"
  assert_gone "$state/.meta-leak.lock.owner.AAAAAA" "a leaked lock-owner directory must be swept"
  assert_present "$state/.meta-live.lock.owner.BBBBBB" "an owner directory a live lock points at must stay"
  assert_present "$state/.meta-live.lock" "a live lock must stay"
  assert_present "$state/.meta-alive.lock.owner.CCCCCC" "an unlinked owner directory with a live pid must stay"
  assert_present "$state/.meta-young.lock.owner.DDDDDD" "a young owner directory a process may be staging must stay"
  for name in .hash-$LIVE_KEY .stale-since-$LIVE_KEY .stale-status-$LIVE_KEY .paused-$LIVE_KEY .pause-verdict-$LIVE_KEY; do
    assert_present "$state/$name" "a live window's marker must stay however old"
  done
  for name in .hash-gone_fm-x .count-gone_fm-x .stale-gone_fm-x .stale-since-gone_fm-x .stale-status-gone_fm-x \
    .paused-gone_fm-x .paused-rechecked-gone_fm-x .paused-resurfaced-gone_fm-x .wedge-escalations-gone_fm-x \
    .pause-verdict-gone_fm-x .parked-surfaced-gone_fm-x .seen-old_status.tmp.1.2; do
    assert_gone "$state/$name" "an orphaned window marker or dead temp file must be swept"
  done
  assert_present "$state/.hash-gone_fm-young" "a young marker must stay even without a live window"
  assert_present "$state/.seen-new_status.tmp.1.2" "a young temp file a writer may still own must stay"
  assert_present "$state/live.meta" "task records are never swept"
  assert_present "$state/.seen-live_status" "the seen marker of a live status file must stay"
  grep -F "state sweep: removed 1 leaked lock owner directories and 12 orphaned window markers" "$state/.watch-triage.log" >/dev/null \
    || fail "the sweep did not log what it removed: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  stop_alive "$dir"
  pass "the sweep removes leaked owners and orphaned markers and keeps every live lock and window"
}

test_the_sweep_is_bounded_per_run() {
  local dir state n left=0
  dir=$(sweep_case sweep-bound); state="$dir/state"
  for n in 1 2 3 4 5; do
    : > "$state/.hash-bulk$n"; age_path "$state/.hash-bulk$n" $((2 * DAY))
  done
  run_sweep "$dir" FM_WATCH_SWEEP_MAX=3
  for n in 1 2 3 4 5; do [ ! -e "$state/.hash-bulk$n" ] || left=$((left + 1)); done
  [ "$left" -ge 2 ] || fail "a bounded sweep removed more markers than its bound allows (left $left of 5 bulk markers)"
  run_sweep "$dir" FM_WATCH_SWEEP_MAX=300
  for n in 1 2 3 4 5; do assert_gone "$state/.hash-bulk$n" "a later run must drain the backlog"; done
  stop_alive "$dir"
  pass "the sweep is bounded per run and drains a backlog over several runs"
}

test_a_new_watcher_sweeps_on_its_first_iteration() {
  local dir state pid
  dir=$(sweep_case sweep-watcher); state="$dir/state"
  # A real watcher also reclaims a lock whose recorded pid is gone, sweep or no
  # sweep, so the lock this case keeps must belong to a process that is alive.
  # The direct cases above isolate the "a lock points at it" rule and keep a
  # dead pid on purpose.
  cp "$dir/alive.pid" "$state/.meta-live.lock.owner.BBBBBB/pid"
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out"; pid=$!
  wait_poll_cycle "$state" "$pid" 600 || { reap "$pid"; stop_alive "$dir"; fail "the watcher exited before its first full cycle: $(cat "$dir/watch.out")"; }
  reap "$pid"
  assert_present "$state/.last-state-sweep" "the watcher never ran its sweep"
  assert_gone "$state/.meta-leak.lock.owner.AAAAAA" "the watcher's sweep must remove a leaked owner directory"
  assert_gone "$state/.hash-gone_fm-x" "the watcher's sweep must remove an orphaned marker"
  assert_present "$state/.hash-$LIVE_KEY" "the watcher's sweep must keep a live window's marker"
  assert_present "$state/.meta-live.lock.owner.BBBBBB" "the watcher's sweep must keep a live lock owner"
  stop_alive "$dir"
  pass "a new watcher sweeps leaked state on its first iteration and keeps live state"
}

test_the_sweep_removes_only_what_is_dead
test_the_sweep_is_bounded_per_run
test_a_new_watcher_sweeps_on_its_first_iteration
