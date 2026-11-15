#!/usr/bin/env bash
# Portable checks for the Claude task-inbox Stop-hook waiter.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WAKE="$ROOT/bin/fm-task-inbox-wake.sh"
INBOX_LIB="$ROOT/bin/fm-task-inbox-lib.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-task-inbox-wake.XXXXXX")

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

write_record() {
  local state=$1 task=$2 body=$3
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_task_inbox_write "$2" "$3" "$4"' \
    _ "$INBOX_LIB" "$state" "$task" "$body" >/dev/null \
    || fail "could not write the test record"
}

test_waiter_wakes_once_and_ignores_handled() {
  local state="$TMP_ROOT/once/state" inbox out rc
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'wake the worker'
  out="$TMP_ROOT/once/out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "the waiter should exit 2 after waking a new record, got $rc"
  [ "$(cat "$out")" = ": Firstmate instruction waiting: read, act on and mv each \"\$FM_TASK_INBOX\"/*.msg to handled/." ] \
    || fail "the waiter emitted the wrong short doorbell"
  [ "$(cat "$inbox/.woken")" = 001.msg ] || fail "the waiter did not record its one wake"

  mv "$inbox/001.msg" "$inbox/handled/"
  write_record "$state" t1 'already handled'
  mv "$inbox/002.msg" "$inbox/handled/"
  : > "$out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=1 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || fail "a handled-only inbox should not wake"
  [ ! -s "$out" ] || fail "a handled-only inbox emitted a doorbell"
  [ "$(cat "$inbox/.woken")" = 001.msg ] || fail "handled records should not be added to .woken"
  pass "task-inbox waiter wakes one unhandled record and ignores handled records"
}

test_waiter_claims_one_owner() {
  local state="$TMP_ROOT/claim/state" inbox out1 out2 rc1 rc2 p1 p2
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'one owner only'
  out1="$TMP_ROOT/claim/one.out"; out2="$TMP_ROOT/claim/two.out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out1" & p1=$!
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out2" & p2=$!
  wait "$p1"; rc1=$?
  wait "$p2"; rc2=$?
  if ! (( (rc1 == 2 && rc2 == 0) || (rc1 == 0 && rc2 == 2) )); then
    fail "exactly one waiter should claim the record, got $rc1 and $rc2"
  fi
  [ "$(grep -c '^001.msg$' "$inbox/.woken")" -eq 1 ] || fail "the record was claimed more than once"
  pass "task-inbox waiter uses one owner and emits one wake for a record"
}

# Each Stop hook starts a fresh waiter, so a worker's second and third steers
# must wake exactly like its first: the previous waiter's exit must not leave a
# claim that silences every later one.
test_waiter_wakes_for_every_later_record() {
  local state="$TMP_ROOT/later/state" inbox out rc n
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  out="$TMP_ROOT/later/out"
  for n in 1 2 3; do
    write_record "$state" t1 "steer $n"
    : > "$out"
    rc=0
    FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
      FM_TASK_INBOX_WAKE_MAX_SECS=3 FM_SESSION_WAITER_TICK_SECS=1 \
      bash "$WAKE" >"$out" || rc=$?
    [ "$rc" -eq 2 ] || fail "steer $n should wake its waiter (exit 2), got $rc"
    [ -s "$out" ] || fail "steer $n woke without emitting the doorbell"
    mv "$inbox/00$n.msg" "$inbox/handled/"
  done
  [ "$(grep -c '^00[123].msg$' "$inbox/.woken")" -eq 3 ] || fail "each of the three records should be woken exactly once"
  pass "task-inbox waiter wakes for the second and third record of one inbox"
}

# A waiter killed outright (the harness exits mid-wait) runs no exit handler, so
# the next waiter must recognise the dead owner and take over.
test_waiter_takes_over_from_a_killed_owner() {
  local state="$TMP_ROOT/killed/state" inbox out rc idle
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  mkdir -p "$inbox/handled"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=30 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >/dev/null 2>&1 & idle=$!
  sleep 2
  kill -KILL "$idle" 2>/dev/null || fail "the idle waiter exited before it could be killed"
  wait "$idle" 2>/dev/null || true
  write_record "$state" t1 'after a killed owner'
  out="$TMP_ROOT/killed/out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=3 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "a new waiter should take over from a killed owner and wake, got $rc"
  [ -s "$out" ] || fail "the takeover waiter woke without emitting the doorbell"
  pass "task-inbox waiter takes over from a killed owner"
}

test_waiter_stops_for_headless_and_dead_harness() {
  local state="$TMP_ROOT/stop/state" inbox out harness rc
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'headless should skip'
  out="$TMP_ROOT/stop/headless.out"
  CLAUDE_CODE_SESSION_ATTENDED=0 FM_TASK_INBOX="$inbox" \
    FM_SESSION_WAITER_HARNESS_PID=$$ FM_TASK_INBOX_WAKE_MAX_SECS=1 \
    bash "$WAKE" >"$out" || fail "headless mode should exit cleanly"
  [ ! -s "$out" ] || fail "headless mode emitted a doorbell"
  [ ! -e "$inbox/.woken" ] || fail "headless mode claimed a record"
  mv "$inbox/001.msg" "$inbox/handled/"

  out="$TMP_ROOT/stop/dead.out"
  sleep 1 & harness=$!
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID="$harness" \
    FM_TASK_INBOX_WAKE_MAX_SECS=5 FM_TASK_INBOX_WAKE_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  rc=${rc:-0}
  wait "$harness" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "a waiter should exit cleanly when its harness dies, got $rc"
  [ ! -s "$out" ] || fail "a dead harness emitted a doorbell"
  pass "task-inbox waiter skips headless sessions and exits when the harness dies"
}

test_waiter_wakes_once_and_ignores_handled
test_waiter_claims_one_owner
test_waiter_wakes_for_every_later_record
test_waiter_takes_over_from_a_killed_owner
test_waiter_stops_for_headless_and_dead_harness
printf 'FM_TEST_COMPLETE\n'
# End of tests.
