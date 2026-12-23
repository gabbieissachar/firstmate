#!/usr/bin/env bash
# bin/fm-roll-route-lib.sh: which route a session's own roll request takes, what
# the roll is told about it, and what the read-only reachability answer says.
#
# The tab proof and the role lookup are stubs here, so every outcome can be
# driven directly: tests/fm-ring-idle.test.sh pins the proof itself, and
# tests/fm-primary-control.test.sh drives the route through a real roll.
# shellcheck disable=SC2030,SC2031,SC2329 # Stubs are called by the library, in its subshells.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-roll-route-lib.sh
. "$ROOT/bin/fm-roll-route-lib.sh"
unset FM_HOME FM_MAIN_HOME FM_STATE_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-roll-route)
SID='roll-route-session-1'

# The stubbed session lookup: logs the home it was asked about and answers for
# STUB_SID.
_fm_roll_who() {
  printf '%s\n' "$1" >> "$CASE/who.calls"
  [ -z "$STUB_WHO_FAILS" ] || return 1
  printf '{"session_id":"%s","process":{"config_dir":"/nowhere"}}\n' "$STUB_SID"
}

# The stubbed tab proof: logs "<kind> <record>" and answers as STUB_* say.
fm_ring_idle_wake() {
  printf '%s %s\n' "$1" "$3" >> "$CASE/ring.calls"
  FM_RING_IDLE_STATUS=$STUB_STATUS
  FM_RING_IDLE_REASON=$STUB_REASON
  FM_RING_IDLE_LOCATED=$STUB_LOCATED
  [ "$STUB_STATUS" = reached ]
}

fm_ring_idle_locate() {
  printf '%s %s\n' "$1" "$3" >> "$CASE/locate.calls"
  FM_RING_IDLE_REASON=$STUB_REASON
  [ -n "$STUB_LOCATED" ]
}

# new_case <name> [<harness> [<backend>]]: CASE is a main home whose primary
# registration names SID.
new_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  STATE_DIR="$HOME_DIR/state"
  mkdir -p "$STATE_DIR"
  fm_write_meta "$STATE_DIR/.primary-control" \
    "harness=${2:-claude}" "backend=${3:-herdr}" "herdr_session=none" "session_id=$SID"
  : > "$CASE/who.calls"
  : > "$CASE/ring.calls"
  : > "$CASE/locate.calls"
  STUB_WHO_FAILS='' STUB_SID=$SID STUB_STATUS=reached STUB_REASON='' STUB_LOCATED=1
}

ring() {  # sets RC, FM_ROLL_RING_STATUS, FM_ROLL_RING_REASON, NOTE
  RC=0
  fm_roll_ring "$HOME_DIR" "$STATE_DIR" || RC=$?
  NOTE=$(fm_roll_ring_note)
}

reach() {  # sets RC and OUT
  RC=0
  OUT=$(fm_roll_reachable "$HOME_DIR") || RC=$?
}

test_an_idle_tab_is_reached() {
  new_case reached
  ring
  expect_code 0 "$RC" "a reached ring succeeds"
  assert_equals reached "$FM_ROLL_RING_STATUS" "the status is reached"
  assert_equals "typed line reached" "$NOTE" "the log phrase for a reached ring"
  assert_equals "$HOME_DIR" "$(cat "$CASE/who.calls")" "the home looks its own session up"
  assert_equals "rollover $STATE_DIR/.primary-control" "$(cat "$CASE/ring.calls")" \
    "the ring runs once, as a rollover ring, on the primary registration"
  pass "an idle tab is reached"
}

test_each_skip_is_reported_with_its_reason() {
  local status
  for status in skipped-busy skipped-pending skipped-unproven failed; do
    new_case "skip-$status"
    STUB_STATUS=$status STUB_REASON="stub reason for $status"
    ring
    expect_code 1 "$RC" "$status is not a success"
    assert_equals "$status" "$FM_ROLL_RING_STATUS" "$status is reported as it is"
    assert_equals "typed line $status: stub reason for $status" "$NOTE" "the log phrase for $status"
    assert_equals 1 "$(grep -c . "$CASE/ring.calls")" "$status is not retried"
  done
  pass "a skipped or failed ring keeps its word and reason, and is tried once"
}

test_a_tab_that_cannot_be_found_is_unreachable() {
  new_case no-tab
  STUB_STATUS=skipped-unproven STUB_LOCATED='' STUB_REASON='Herdr session none is not running, so its tab cannot be read'
  ring
  expect_code 1 "$RC" "an unreachable session is not a success"
  assert_equals unreachable "$FM_ROLL_RING_STATUS" "a tab the proof never found is unreachable"
  assert_equals "unreachable by typed line: Herdr session none is not running, so its tab cannot be read" "$NOTE" \
    "the log phrase names the reason"
  reach
  expect_code 1 "$RC" "the reachability answer agrees"
  assert_equals "unreachable by typed line: Herdr session none is not running, so its tab cannot be read" "$OUT" \
    "the reachability answer names the reason"
  pass "a tab that cannot be found is reported as unreachable by typed line, with the reason"
}

test_another_sessions_answer_types_nothing() {
  new_case other-session
  STUB_SID=someone-else
  ring
  assert_equals unreachable "$FM_ROLL_RING_STATUS" "a lookup naming another session is unreachable"
  assert_contains "$FM_ROLL_RING_REASON" "not the registered session $SID" "the reason names the registered session"
  assert_equals '' "$(cat "$CASE/ring.calls")" "nothing may be rung for another session"

  new_case who-fails
  STUB_WHO_FAILS=1
  ring
  assert_equals unreachable "$FM_ROLL_RING_STATUS" "a failed lookup is unreachable"
  assert_equals "fm-who could not look up this home's session" "$FM_ROLL_RING_REASON" "the reason names the lookup"
  assert_equals '' "$(cat "$CASE/ring.calls")" "nothing may be rung after a failed lookup"
  pass "only the registered session is ever rung"
}

test_a_session_without_a_route_uses_the_queue() {
  local row
  for row in 'pi herdr' 'claude tmux' 'codex herdr'; do
    new_case "no-route-${row// /-}" "${row% *}" "${row#* }"
    ring
    expect_code 1 "$RC" "$row is not rung"
    assert_equals queued "$FM_ROLL_RING_STATUS" "$row uses the queued request"
    assert_equals "no typed line: there is no typed-line route for harness ${row% *} on ${row#* }" "$NOTE" \
      "the log phrase names the harness and backend"
    assert_equals '' "$(cat "$CASE/who.calls" "$CASE/ring.calls")" "$row is neither looked up nor rung"
    reach
    expect_code 1 "$RC" "$row is not reachable by typed line"
    assert_equals "unreachable by typed line: there is no typed-line route for harness ${row% *} on ${row#* }" "$OUT" \
      "the reachability answer says why"
  done

  new_case unregistered
  rm -f "$STATE_DIR/.primary-control"
  ring
  assert_equals queued "$FM_ROLL_RING_STATUS" "an unregistered home uses the queued request"
  reach
  assert_equals "unreachable by typed line: nothing records where its session runs (no state/.primary-control, and no parent record on this host)" \
    "$OUT" "the reachability answer names what is missing"
  pass "a session with no row in the route table uses the queued request"
}

# An unregistered leader is never rung, but the reachability answer still says
# why its tab could or could not be found, from the record its parent holds.
test_an_unregistered_leader_is_answered_from_its_parents_record() {
  local meta
  new_case parent-record
  rm -f "$STATE_DIR/.primary-control"
  meta="$CASE/parent/state/leader-sm.meta"
  mkdir -p "$CASE/parent/state"
  printf 'leader-sm\n' > "$HOME_DIR/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$CASE/parent" > "$HOME_DIR/.fm-secondmate-parent"
  fm_write_meta "$meta" "kind=secondmate" "harness=claude" "backend=herdr" "herdr_session=none"

  ring
  assert_equals queued "$FM_ROLL_RING_STATUS" "an unregistered leader is not rung"
  assert_equals '' "$(cat "$CASE/ring.calls")" "nothing is typed without a registration"

  STUB_LOCATED='' STUB_REASON='Herdr session none is not running, so its tab cannot be read'
  reach
  expect_code 1 "$RC" "a tab that cannot be found is not reachable"
  assert_equals "unreachable by typed line: Herdr session none is not running, so its tab cannot be read" "$OUT" \
    "the reason is the tab's, not the missing registration"
  assert_equals "rollover $meta" "$(cat "$CASE/locate.calls")" "the parent's record says where the leader runs"

  fm_write_meta "$meta" "kind=secondmate" "harness=pi" "backend=herdr"
  reach
  assert_equals "unreachable by typed line: there is no typed-line route for harness pi on herdr" "$OUT" \
    "a leader on another harness is answered by the route table"
  pass "an unregistered leader's reachability comes from its parent's record, and it is never rung"
}

test_an_away_home_is_not_typed_into() {
  local record
  for record in contract flag; do
    new_case "away-$record"
    if [ "$record" = contract ]; then
      printf 'schema=2\nmode: away\n' > "$STATE_DIR/.afk-contract"
    else
      : > "$STATE_DIR/.afk"
    fi
    ring
    assert_equals skipped-away "$FM_ROLL_RING_STATUS" "an away home ($record) is not typed into"
    assert_equals '' "$(cat "$CASE/who.calls" "$CASE/ring.calls")" "nothing is looked up or rung while away ($record)"
    reach
    assert_equals "reachable by typed line" "$OUT" "being away does not change what can be reached ($record)"
  done

  new_case quiet
  printf 'quiet\n' > "$STATE_DIR/.afk"
  printf 'schema=2\nmode: quiet\n' > "$STATE_DIR/.afk-contract"
  ring
  assert_equals reached "$FM_ROLL_RING_STATUS" "a quiet home has its captain present, so it is rung"
  pass "an away home waits for the queued request, and a quiet one does not"
}

test_reachability_reads_and_types_nothing() {
  new_case probe
  reach
  expect_code 0 "$RC" "a findable tab is reachable"
  assert_equals "reachable by typed line" "$OUT" "the reachable answer"
  assert_equals "rollover $STATE_DIR/.primary-control" "$(cat "$CASE/locate.calls")" "only the tab lookup runs"
  assert_equals '' "$(cat "$CASE/ring.calls")" "the reachability answer never rings"
  pass "the reachability answer looks the tab up and types nothing"
}

test_an_idle_tab_is_reached
test_each_skip_is_reported_with_its_reason
test_a_tab_that_cannot_be_found_is_unreachable
test_another_sessions_answer_types_nothing
test_a_session_without_a_route_uses_the_queue
test_an_unregistered_leader_is_answered_from_its_parents_record
test_an_away_home_is_not_typed_into
test_reachability_reads_and_types_nothing

echo "# fm-roll-route.test.sh: all assertions passed"
