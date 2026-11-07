#!/usr/bin/env bash
# tests/fm-wake-drain-ack-marker.test.sh - the WAKE_ACK marker: the last stdout
# line of `fm-wake-drain.sh --ack-through`, saying what the drain it follows
# found. A reader folds a wake turn only on `nothing-new`, so the verdict must
# never be nothing-new when anything was news, and an unknown verdict prints
# nothing. Real drain and wake library over crafted queues, scratch homes only.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-ack-marker-tests)

# No supervision-host section: the explicit off file pins that posture.
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Drain once, then acknowledge from the printed boundary. Leaves the drain's
# stdout in <dir>/drain.out, its stderr in <dir>/drain.err and the ack's stdout
# in <dir>/ack.out.
drain_and_ack() {  # <dir> [<actor>]
  local dir=$1 actor=${2:-main}
  FM_SUPERVISION_ACTOR=$actor FM_STATE_OVERRIDE="$dir/state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "drain failed: $(cat "$dir/drain.err")"
  ACK_SEQ=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*$/\1/p' "$dir/drain.err")
  ACK_GEN=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain.err")
  [ -n "$ACK_SEQ" ] && [ -n "$ACK_GEN" ] || fail "the drain printed no acknowledgement boundary: $(cat "$dir/drain.err")"
  FM_SUPERVISION_ACTOR=$actor FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$ACK_SEQ" --recovery-generation "$ACK_GEN" \
    > "$dir/ack.out" 2> "$dir/ack.err" || fail "acknowledgement failed: $(cat "$dir/ack.err")"
}

ack_last_line() {  # <dir>
  tail -n 1 "$1/ack.out"
}

test_stale_and_heartbeat_rows_alone_are_nothing_new() {
  local dir
  dir=$(make_case marker-quiet)
  append_wake "$dir/state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  append_wake "$dir/state" heartbeat "tick" "heartbeat" || fail "append failed"
  drain_and_ack "$dir"
  assert_equals "WAKE_ACK: nothing-new through=$ACK_SEQ" "$(ack_last_line "$dir")" "stale and heartbeat rows are nothing-new"
  assert_equals 1 "$(wc -l < "$dir/ack.out" | tr -d ' ')" "the marker is the only stdout line"
  pass "ack marker: stale and heartbeat rows alone end with nothing-new"
}

test_a_signal_or_a_check_row_is_news() {
  local dir
  dir=$(make_case marker-signal)
  append_wake "$dir/state" signal "task-a.status" "signal: task-a" || fail "append failed"
  drain_and_ack "$dir"
  assert_equals "WAKE_ACK: news through=$ACK_SEQ" "$(ack_last_line "$dir")" "a signal row is news"
  dir=$(make_case marker-check)
  append_wake "$dir/state" check "inbox:note-1" "check: inbox note-1 - captain note" || fail "append failed"
  drain_and_ack "$dir"
  assert_equals "WAKE_ACK: news through=$ACK_SEQ" "$(ack_last_line "$dir")" "a captain inbox note is news"
  dir=$(make_case marker-resurface)
  append_wake "$dir/state" check "rearm-resurface" "check: rearm-resurface" || fail "append failed"
  drain_and_ack "$dir"
  assert_equals "WAKE_ACK: nothing-new through=$ACK_SEQ" "$(ack_last_line "$dir")" "a rearm-resurface check alone is nothing-new"
  pass "ack marker: a signal row and a check row are news, a rearm-resurface check is not"
}

test_unread_status_makes_the_drain_news() {
  local dir state
  dir=$(make_case marker-unread)
  state="$dir/state"
  printf 'note: bootstrap cursor line\n' > "$state/task1.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>/dev/null || fail "priming drain failed"
  printf 'note: the captain said use REST\n' >> "$state/task1.status"
  append_wake "$state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  drain_and_ack "$dir"
  assert_contains "$(cat "$dir/drain.out")" "UNREAD STATUS" "setup: the drain presented an unread status line"
  assert_equals "WAKE_ACK: news through=$ACK_SEQ" "$(ack_last_line "$dir")" "an UNREAD STATUS section makes the verdict news"
  append_wake "$state" stale "fm-window" "stale: fm-window idle again" || fail "append failed"
  drain_and_ack "$dir"
  assert_not_contains "$(cat "$dir/drain.out")" "UNREAD STATUS" "setup: the second drain has nothing unread"
  assert_equals "WAKE_ACK: nothing-new through=$ACK_SEQ" "$(ack_last_line "$dir")" "once presented, the same status is not news again"
  pass "ack marker: an UNREAD STATUS section is news, and only once"
}

test_a_row_that_arrived_after_the_drain_withholds_nothing_new() {
  local dir state
  dir=$(make_case marker-newer)
  state="$dir/state"
  append_wake "$state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ACK_SEQ=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*$/\1/p' "$dir/drain.err")
  ACK_GEN=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain.err")
  append_wake "$state" stale "other-window" "stale: other-window idle" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ACK_SEQ" --recovery-generation "$ACK_GEN" > "$dir/ack.out" 2> "$dir/ack.err" \
    || fail "acknowledgement failed"
  assert_equals "" "$(cat "$dir/ack.out")" "a wake that arrived after the drain is unseen, so the ack cannot call the turn nothing-new"
  pass "ack marker: a row newer than the drain withholds nothing-new"
}

test_an_unknown_generation_or_a_premature_cutoff_prints_nothing() {
  local dir state
  dir=$(make_case marker-unknown)
  state="$dir/state"
  append_wake "$state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ACK_SEQ=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*$/\1/p' "$dir/drain.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ACK_SEQ" --recovery-generation some-other-generation \
    > "$dir/ack.out" 2> "$dir/ack.err" || fail "acknowledgement failed"
  assert_equals "" "$(cat "$dir/ack.out")" "a generation with no verdict prints no marker"
  append_wake "$state" stale "second-window" "stale: second-window idle" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain2.out" 2> "$dir/drain2.err" || fail "second drain failed"
  ACK_GEN=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain2.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 0 --recovery-generation "$ACK_GEN" \
    > "$dir/ack.out" 2> "$dir/ack.err" || fail "premature acknowledgement failed"
  assert_equals "" "$(cat "$dir/ack.out")" "a cutoff below the presented rows consumes nothing and prints no marker"
  pass "ack marker: an unknown generation or a cutoff below the presented rows prints nothing"
}

test_branch_actor_marker_is_scoped_to_its_own_rows() {
  local dir state
  dir=$(make_case marker-branch)
  state="$dir/state"
  append_wake "$state" check "some-poll.check.sh" "check: some-poll.check.sh: merged" || fail "append failed"
  append_wake "$state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" marker-branch || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish marker-branch 2 || fail "branch grant publication failed"
  drain_and_ack "$dir" branch
  assert_equals "WAKE_ACK: nothing-new through=2" "$(ack_last_line "$dir")" "the branch's own stale row is nothing-new even while main's check row waits"
  assert_contains "$(cat "$state/.wake-queue")" "some-poll.check.sh" "main's row is untouched"
  drain_and_ack "$dir" main
  assert_equals "WAKE_ACK: news through=$ACK_SEQ" "$(ack_last_line "$dir")" "main's own check row is news"
  pass "ack marker: the branch and main each get a verdict over only their own rows"
}

test_the_marker_is_the_last_stdout_line_and_the_verdict_files_stay_per_actor() {
  local dir state
  dir=$(make_case marker-files)
  state="$dir/state"
  append_wake "$state" stale "fm-window" "stale: fm-window idle" || fail "append failed"
  drain_and_ack "$dir"
  [ "$(find "$state" -maxdepth 1 -name '.wake-drain-verdict.main.*' | wc -l | tr -d ' ')" = 1 ] \
    || fail "one verdict file exists for main"
  append_wake "$state" stale "fm-window" "stale: fm-window idle again" || fail "append failed"
  drain_and_ack "$dir"
  [ "$(find "$state" -maxdepth 1 -name '.wake-drain-verdict.main.*' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a new drain replaces main's verdict file instead of piling up"
  pass "ack marker: a new drain replaces the actor's verdict file"
}

fm_test_run \
  test_stale_and_heartbeat_rows_alone_are_nothing_new \
  test_a_signal_or_a_check_row_is_news \
  test_unread_status_makes_the_drain_news \
  test_a_row_that_arrived_after_the_drain_withholds_nothing_new \
  test_an_unknown_generation_or_a_premature_cutoff_prints_nothing \
  test_branch_actor_marker_is_scoped_to_its_own_rows \
  test_the_marker_is_the_last_stdout_line_and_the_verdict_files_stay_per_actor
