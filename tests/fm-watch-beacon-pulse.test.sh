#!/usr/bin/env bash
# Behavior tests for the watcher's liveness-beacon pulses (bin/fm-watch.sh
# watcher_checkpoint): a slow but healthy cycle keeps state/.last-watcher-beat fresh,
# a killed or taken-over watcher does not.
#
# The beacon used to be touched once at the top of each loop iteration, and an
# iteration can take minutes on a loaded host, so a healthy watcher aged past
# the stall grace: arms refused to replace it, fm-inbox reported its consumer
# down, and the turn-end guard reported supervision off. Each case keeps
# the slow phase deterministic (a fake pane read that sleeps, or a long signal
# grace) and compares a pulsing watcher against a control whose pulse interval
# is so long it never fires - the pre-fix behavior - so the case cannot go
# vacuous when the phase is not actually slower than the grace.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-beacon-pulse)

# Seconds since <state>'s beacon was last touched, empty while it is absent.
beacon_age() {  # <state>
  local m
  m=$(file_mtime "$1/.last-watcher-beat") || return 0
  [ -n "$m" ] || return 0
  printf '%s\n' "$(( $(date +%s) - m ))"
}

# Wait until the watcher has read <count> panes, i.e. it is inside the
# per-window phase, past the one-off startup commands that cannot pulse.
wait_for_captures() {  # <dir> <count> [limit-ticks]
  local dir=$1 count=$2 limit=${3:-600} i=0 seen
  while [ "$i" -lt "$limit" ]; do
    seen=$(cat "$dir/captures" 2>/dev/null || true)
    case "$seen" in ''|*[!0-9]*) ;; *) [ "$seen" -lt "$count" ] || return 0 ;; esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

wait_for_beacon() {  # <state> [limit-ticks]
  local state=$1 limit=${2:-100} i=0
  while [ "$i" -lt "$limit" ]; do
    [ -z "$(beacon_age "$state")" ] || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Highest beacon age seen in <seconds> of 0.2 s samples across the given
# states, one "<max>" line per state in order.
max_beacon_ages() {  # <seconds> <state>...
  local seconds=$1 end state age
  local -a maxes=() states=("${@:2}")
  local i
  for state in "${states[@]}"; do maxes+=(0); done
  end=$(( $(date +%s) + seconds ))
  while [ "$(date +%s)" -lt "$end" ]; do
    for i in "${!states[@]}"; do
      age=$(beacon_age "${states[$i]}")
      [ -z "$age" ] || [ "$age" -le "${maxes[$i]}" ] || maxes[i]=$age
    done
    sleep 0.2
  done
  printf '%s\n' "${maxes[@]}"
}

# A home with <count> recorded windows whose pane read sleeps <sleep> seconds
# each, so one watcher iteration lasts about count * sleep seconds.
slow_windows_case() {  # <name> <count>
  local name=$1 count=$2 dir state n names=''
  dir=$(make_case "$name"); state="$dir/state"
  printf 'idle prompt\n' > "$dir/pane.txt"
  for n in $(seq 1 "$count"); do
    printf 'window=test:fm-w%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$n" > "$state/w$n.meta"
    printf 'working: step %s\n' "$n" > "$state/w$n.status"
    printf '%s' "$(seen_sig "$state/w$n.status")" > "$state/.seen-w${n}_status"
    names="${names}fm-w$n"$'\n'
  done
  printf '%s' "${names%$'\n'}" > "$dir/windows.txt"
  printf '%s\n' "$dir"
}

start_slow_watcher() {  # <dir> <pulse-secs> <capture-sleep>
  local dir=$1 pulse=$2 nap=$3
  : > "$dir/captures"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(cat "$dir/windows.txt")" \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_CAPTURE_SLEEP="$nap" \
    FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$dir/captures" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: working · source: run · fixture' \
    FM_WATCHER_CHECKPOINT_SECS="$pulse" FM_STATE_OVERRIDE="$dir/state" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$WATCH" > "$dir/watch.out" &
}

# --- a slow healthy cycle keeps the beacon fresh -----------------------------
# Eight panes at 2 s each make one iteration last 16 s or more with no
# top-of-loop touch in it. Sampling starts once two panes were read, so the
# one-off startup commands that cannot pulse are out of the window: with a 2 s
# pulse the beacon stays within a few seconds, while the control (pulses
# effectively off) ages through the rest of the iteration.
test_slow_cycle_keeps_the_beacon_fresh() {
  local pulsed control pid_a pid_b ages max_a max_b
  pulsed=$(slow_windows_case beacon-slow-pulsed 8)
  control=$(slow_windows_case beacon-slow-control 8)
  start_slow_watcher "$pulsed" 2 2; pid_a=$!
  start_slow_watcher "$control" 3600 2; pid_b=$!
  wait_for_captures "$pulsed" 2 || { reap "$pid_a"; reap "$pid_b"; fail "the pulsing watcher never reached its per-window phase"; }
  wait_for_captures "$control" 2 || { reap "$pid_a"; reap "$pid_b"; fail "the control watcher never reached its per-window phase"; }
  ages=$(max_beacon_ages 9 "$pulsed/state" "$control/state")
  max_a=$(sed -n 1p <<<"$ages"); max_b=$(sed -n 2p <<<"$ages")
  kill -0 "$pid_a" 2>/dev/null || { reap "$pid_b"; fail "the pulsing watcher exited during the slow cycle: $(cat "$pulsed/watch.out")"; }
  reap "$pid_a"; reap "$pid_b"
  [ "$max_b" -ge 9 ] || fail "the control iteration was not slower than the grace (max beacon age ${max_b}s), so the case proves nothing"
  [ "$max_a" -le 5 ] || fail "a healthy slow cycle let its beacon age to ${max_a}s despite a 2 s pulse (control ${max_b}s)"
  pass "a slow healthy watcher cycle keeps its beacon fresh (max age ${max_a}s against ${max_b}s without pulses)"
}

# --- the signal grace is not a blind spot -------------------------------------
test_signal_grace_pulses_the_beacon() {
  local pulsed control pid_a pid_b ages max_a max_b dir state
  pulsed=$(make_case beacon-grace-pulsed); control=$(make_case beacon-grace-control)
  for dir in "$pulsed" "$control"; do
    state="$dir/state"
    # An unseen status file triggers the grace sleep before classification.
    printf 'working: step\n' > "$state/g.status"
  done
  PATH="$pulsed/fakebin:$PATH" FM_WATCHER_CHECKPOINT_SECS=2 FM_STATE_OVERRIDE="$pulsed/state" \
    FM_CREW_STATE_BIN="$pulsed/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: run · fixture' \
    FM_POLL=1 FM_SIGNAL_GRACE=20 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$WATCH" > "$pulsed/watch.out" &
  pid_a=$!
  PATH="$control/fakebin:$PATH" FM_WATCHER_CHECKPOINT_SECS=3600 FM_STATE_OVERRIDE="$control/state" \
    FM_CREW_STATE_BIN="$control/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: run · fixture' \
    FM_POLL=1 FM_SIGNAL_GRACE=20 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$WATCH" > "$control/watch.out" &
  pid_b=$!
  wait_for_beacon "$pulsed/state" || { reap "$pid_a"; reap "$pid_b"; fail "the pulsing watcher never wrote a beacon"; }
  wait_for_beacon "$control/state" || { reap "$pid_a"; reap "$pid_b"; fail "the control watcher never wrote a beacon"; }
  ages=$(max_beacon_ages 21 "$pulsed/state" "$control/state")
  max_a=$(sed -n 1p <<<"$ages"); max_b=$(sed -n 2p <<<"$ages")
  reap "$pid_a"; reap "$pid_b"
  [ "$max_b" -ge 15 ] || fail "the control grace did not outlast the beacon grace (max age ${max_b}s), so the case proves nothing"
  # Both watchers share the same one-off startup cost, so the proof is the
  # difference: the grace is 20 s, and only the control ages through all of it.
  [ $((max_b - max_a)) -ge 8 ] || fail "the signal grace let the beacon age to ${max_a}s despite a 2 s pulse (control ${max_b}s)"
  pass "the signal grace pulses the beacon (max age ${max_a}s against ${max_b}s without pulses)"
}

# --- a killed loop does not pulse ---------------------------------------------
# The pulse is an in-process touch, so SIGKILL ends it. A background timer would
# keep touching the beacon of a dead watcher and hide exactly the failure the
# beacon exists to show.
test_killed_loop_stops_pulsing() {
  local dir state pid before after
  dir=$(slow_windows_case beacon-killed 5); state="$dir/state"
  start_slow_watcher "$dir" 1 2; pid=$!
  wait_for_beacon "$state" || { reap "$pid"; fail "the watcher never wrote a beacon"; }
  sleep 3
  kill -9 "$pid" 2>/dev/null || fail "could not kill the watcher"
  wait "$pid" 2>/dev/null || true
  sleep 1
  before=$(file_mtime "$state/.last-watcher-beat")
  sleep 5
  after=$(file_mtime "$state/.last-watcher-beat")
  [ "$before" = "$after" ] || fail "a killed watcher's beacon kept moving ($before -> $after)"
  [ "$(beacon_age "$state")" -ge 5 ] || fail "a killed watcher's beacon did not age"
  pass "a killed watcher stops pulsing its beacon"
}

# --- a taken-over watcher never refreshes its successor's beacon --------------
test_taken_over_watcher_does_not_pulse() {
  local dir state pid other before after
  dir=$(slow_windows_case beacon-takeover 5); state="$dir/state"
  start_slow_watcher "$dir" 1 2; pid=$!
  wait_for_beacon "$state" || { reap "$pid"; fail "the watcher never wrote a beacon"; }
  sleep 1
  sleep 60 &
  other=$!
  printf '%s\n' "$other" > "$state/.watch.lock/pid"
  sleep 1
  before=$(file_mtime "$state/.last-watcher-beat")
  sleep 5
  after=$(file_mtime "$state/.last-watcher-beat")
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  reap "$pid"
  [ "$before" = "$after" ] || fail "a watcher that no longer owns the lock kept refreshing the beacon ($before -> $after)"
  pass "a watcher that lost the singleton lock stops pulsing the beacon"
}

test_slow_cycle_keeps_the_beacon_fresh
test_signal_grace_pulses_the_beacon
test_killed_loop_stops_pulsing
test_taken_over_watcher_does_not_pulse
