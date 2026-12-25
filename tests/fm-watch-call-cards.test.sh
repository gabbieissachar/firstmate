#!/usr/bin/env bash
# The watcher's once-a-day wake while held calls still need a card
# (call_cards_tick, opt-in config/call-cards), through its real queue interface.
# No endpoint, harness process, model call, or remote host is needed.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-watch-call-cards)
export FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"
mkdir -p "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE" "$TMP_ROOT/data"
fm_test_tasks_toml "$TMP_ROOT/.tasks.toml"
# shellcheck source=bin/fm-watch.sh
. "$ROOT/bin/fm-watch.sh"

# Noon UTC.
DAY_ONE=1794657600   # 2026-11-14
DAY_TWO=$((DAY_ONE + 86400))
WAKE='check: call cards due: prepare 1: 1 has no card - load the call-cards skill'

backlog() {  # <queued-line>...
  { printf '## In flight\n\n## Queued\n'; printf '%s\n' "$@"; printf '\n## Done\n'; } > "$TMP_ROOT/data/backlog.md"
}

reset_case() {
  find "${STATE:?}" "${CONFIG:?}" -maxdepth 1 -type f -delete
  backlog '- [ ] one-call - Pick a colour (kind: captain) (since 2026-11-01) (hold: which) (hold-kind: captain)'
}

count_wakes() {
  if [ -f "$FM_WAKE_QUEUE" ]; then wc -l < "$FM_WAKE_QUEUE" | tr -d ' '; else printf 0; fi
}

test_without_the_flag_nothing_happens() {
  reset_case
  call_cards_tick "$DAY_ONE" || fail "the tick failed without the flag"
  [ "$(count_wakes)" = 0 ] || fail "a home without config/call-cards got a wake"
  [ ! -e "$STATE/.call-cards-checked" ] || fail "a home without config/call-cards read its calls"
  pass "without config/call-cards nothing is read or queued"
}

test_one_wake_a_day_that_a_restart_does_not_repeat() {
  reset_case
  : > "$CONFIG/call-cards"
  call_cards_tick "$DAY_ONE" || fail "the tick failed"
  [ "$CALL_CARDS_REMINDER" = "$WAKE" ] || fail "unexpected wake reason: $CALL_CARDS_REMINDER"
  [ "$(count_wakes)" = 1 ] || fail "one wake was not queued: $(count_wakes)"
  call_cards_tick "$((DAY_ONE + 600))" || fail "the second tick failed"
  [ -z "$CALL_CARDS_REMINDER" ] || fail "the same day woke twice"
  # A restarted watcher has only the state directory to go by.
  CALL_CARDS_REMINDER=
  rm -f -- "$STATE/.call-cards-checked"
  call_cards_tick "$((DAY_ONE + 900))" || fail "the tick after a restart failed"
  [ "$(count_wakes)" = 1 ] || fail "a restart repeated the day's wake"
  call_cards_tick "$DAY_TWO" || fail "the next day's tick failed"
  [ "$(count_wakes)" = 2 ] || fail "the next day did not wake"
  pass "held calls without a card wake once a day, also across a restart"
}

test_nothing_due_is_silent_and_ends_the_day() {
  reset_case
  : > "$CONFIG/call-cards"
  backlog '- [ ] later-call - Ask later (kind: captain) (since 2026-11-01) (hold: later) (hold-kind: captain) (hold-until: 2999-01-01)'
  call_cards_tick "$DAY_ONE" || fail "the tick failed"
  [ "$(count_wakes)" = 0 ] || fail "a home with nothing due got a wake"
  [ -e "$STATE/.call-cards-day" ] || fail "a day with nothing due was not stored"
  pass "a day with nothing due queues nothing and is not read again"
}

test_a_failed_due_is_tried_again_and_stores_no_day() {
  reset_case
  printf 'ten\n' > "$CONFIG/call-cards"
  call_cards_tick "$DAY_ONE" || fail "a refused config ended the watcher"
  [ "$(count_wakes)" = 0 ] || fail "a refused config queued a wake"
  [ ! -e "$STATE/.call-cards-day" ] || fail "a failure was stored as a done day"
  : > "$CONFIG/call-cards"
  call_cards_tick "$((DAY_ONE + 100))" || fail "the tick failed"
  [ "$(count_wakes)" = 0 ] || fail "a failure was retried before 5 minutes"
  call_cards_tick "$((DAY_ONE + 301))" || fail "the retry failed"
  [ "$(count_wakes)" = 1 ] || fail "the failure was not tried again after 5 minutes"
  pass "a day's number that cannot be worked out is tried again after 5 minutes, without a wake loop"
}

# The count of due calls runs on the UTC day, so the once-a-day mark must too.
test_the_day_is_the_utc_day_east_of_utc() {
  reset_case
  : > "$CONFIG/call-cards"
  backlog '- [ ] later-call - Ask later (kind: captain) (since 2026-11-01) (hold: later) (hold-kind: captain) (hold-until: 2026-11-15)'
  # Seven hours east: 00:05 on the 15th there is still the 14th in UTC, and the
  # call is not due yet.
  TZ='<+07>-7' FM_CAPTAIN_ASK_NOW=2026-11-14T17:05:00Z call_cards_tick "$((DAY_ONE + 18300))" || fail "the tick failed"
  [ "$(count_wakes)" = 0 ] || fail "a call not yet due woke"
  TZ='<+07>-7' FM_CAPTAIN_ASK_NOW=2026-11-15T01:00:00Z call_cards_tick "$((DAY_ONE + 46800))" || fail "the tick failed"
  [ "$(count_wakes)" = 1 ] || fail "the call did not wake on the day it came back"
  pass "the day's wake follows the UTC day, so a call that comes back wakes that day"
}

test_no_wake_while_away() {
  reset_case
  : > "$CONFIG/call-cards"
  : > "$STATE/.afk-contract"
  call_cards_tick "$DAY_ONE" || fail "the tick failed while away"
  [ "$(count_wakes)" = 0 ] || fail "an away home got a wake"
  [ ! -e "$STATE/.call-cards-day" ] || fail "an away day was stored as done"
  rm -f -- "$STATE/.afk-contract"
  call_cards_tick "$((DAY_ONE + 600))" || fail "the tick after the return failed"
  [ "$(count_wakes)" = 1 ] || fail "the return did not wake the same day"
  pass "nothing wakes while an away record exists"
}

test_the_real_watcher_wakes_and_exits() {
  local dir="$TMP_ROOT/watcher-loop" pid i=0
  mkdir -p "$dir/state" "$dir/config" "$dir/data"
  fm_test_track_watcher_state "$dir/state"
  touch "$dir/config/call-cards" "$dir/state/home-summary.json"
  fm_test_tasks_toml "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n- [ ] one-call - Pick (kind: captain) (since 2026-01-01) (hold: which) (hold-kind: captain)\n\n## Done\n' \
    > "$dir/data/backlog.md"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    bash "$ROOT/bin/fm-watch.sh" > "$dir/out" 2> "$dir/err" &
  pid=$!
  while [ "$i" -lt 300 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "the real watcher did not wake: $(cat "$dir/err")"
  fi
  wait "$pid" || fail "the real watcher exited unsuccessfully: $(cat "$dir/err")"
  grep -F "$WAKE" "$dir/out" >/dev/null || fail "the real watcher did not print the wake: $(cat "$dir/out")"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "the real watcher did not queue exactly one wake"
  pass "the actual watcher queues the day's wake and exits"
}

fm_test_run \
  test_without_the_flag_nothing_happens \
  test_one_wake_a_day_that_a_restart_does_not_repeat \
  test_nothing_due_is_silent_and_ends_the_day \
  test_a_failed_due_is_tried_again_and_stores_no_day \
  test_the_day_is_the_utc_day_east_of_utc \
  test_no_wake_while_away \
  test_the_real_watcher_wakes_and_exits
