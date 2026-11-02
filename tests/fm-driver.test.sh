#!/usr/bin/env bash
# tests/fm-driver.test.sh - the captain-driven mark on a task record.
#
# Covers bin/fm-driver.sh (set, clear, show, list, the proposals), the readers in
# bin/fm-driver-lib.sh, the typing detector bin/fm-captain-typed.sh, and the
# drain's CAPTAIN-DRIVEN sections. The watcher bound, the rollover skip, the
# teardown refusal, the snapshot fields and the wake tail are tested beside the
# scripts that own them.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRIVER="$ROOT/bin/fm-driver.sh"
TYPED="$ROOT/bin/fm-captain-typed.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
OPINPUT="$ROOT/bin/fm-operational-input.sh"
TMP_ROOT=$(fm_test_tmproot fm-driver-tests)

# The drain cases run on a home that does not run the supervision host, so the
# drain's BRANCH OUTCOMES section stays out of them (the host-drain suite owns it).
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

assert_re() {  # <regex> <file> <msg>
  grep -E -- "$1" "$2" >/dev/null || fail "$3"$'\n'"--- $2 ---"$'\n'"$(cat "$2" 2>/dev/null)"
}

make_home() {  # <name>: a home with two ordinary crews, a and b
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state"
  printf 'window=fm-a\nkind=ship\nbranch=fm/a\nspawn_gen=s1.1.1\n' > "$home/state/a.meta"
  printf 'window=fm-b\nkind=scout\n' > "$home/state/b.meta"
  printf '%s\n' "$home"
}

drive() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$DRIVER" "$@"
}

typed_payload() {  # <prompt-text>
  printf '{"session_id":"s","hook_event_name":"UserPromptSubmit","prompt":%s}' "$(printf '%s' "$1" | jq -Rs .)"
}

test_set_show_list_and_clear_round_trip() {
  local home out rc
  home=$(make_home round-trip)

  out=$(drive "$home" show a) && fail "an unmarked crew must read as unmarked"
  assert_equals "a driver=leader" "$out" "an unmarked crew shows the supervisors as its driver"
  assert_equals "" "$(drive "$home" list)" "nothing is listed before any mark"

  out=$(drive "$home" set a --by captain) || fail "set must succeed on a crew with a record"
  assert_equals "marked" "$out" "set reports the mark"
  assert_equals "driver=captain" "$(grep '^driver=' "$home/state/a.meta")" "the record carries driver=captain"
  assert_equals "driver_by=captain" "$(grep '^driver_by=' "$home/state/a.meta")" "the record carries who set it"
  case "$(grep '^driver_since=' "$home/state/a.meta")" in
    driver_since=[0-9]*) ;;
    *) fail "the record must carry the epoch the mark was set: $(cat "$home/state/a.meta")" ;;
  esac

  out=$(drive "$home" show a) || fail "show must exit 0 for a marked crew"
  assert_contains "$out" "a driver=captain since=" "show names the mark"
  assert_contains "$out" " by=captain typed=-" "show names the setter and no typing evidence yet"
  out=$(drive "$home" list)
  assert_equals "1" "$(printf '%s\n' "$out" | grep -c .)" "list names exactly the marked crew"
  assert_equals "a" "$(printf '%s\n' "$out" | cut -f1)" "list starts with the id"
  assert_equals "captain" "$(printf '%s\n' "$out" | cut -f3)" "list carries the setter"

  touch "$home/state/a.captain-typed"
  assert_not_contains "$(drive "$home" show a)" "typed=-" "show carries the typing detector's last evidence"

  out=$(drive "$home" clear a) || fail "clear must succeed"
  assert_equals "cleared" "$out" "clear reports the removal"
  assert_equals "0" "$(grep -c '^driver' "$home/state/a.meta")" "clear removes all three driver lines"
  out=$(drive "$home" clear a) || fail "clearing an unmarked crew must not fail"
  assert_equals "not-marked" "$out" "clearing an unmarked crew is a no-op"
  rc=0
  drive "$home" show a >/dev/null || rc=$?
  expect_code 1 "$rc" "a cleared crew reads as unmarked again"
  pass "fm-driver: set, show, list, and clear round-trip through the task record"
}

test_set_keeps_the_first_stamp_and_every_other_line() {
  local home before out
  home=$(make_home keep-lines)
  printf 'x_request=r1\n' >> "$home/state/a.meta"
  before=$(grep -v '^driver' "$home/state/a.meta")
  drive "$home" set a --by crew >/dev/null || fail "set failed"
  sleep 1
  out=$(drive "$home" set a --by captain) || fail "a second set must succeed"
  assert_equals "already-marked" "$out" "setting a marked crew changes nothing"
  assert_equals "driver_by=crew" "$(grep '^driver_by=' "$home/state/a.meta")" "the first setter stands"
  assert_equals "1" "$(grep -c '^driver=' "$home/state/a.meta")" "the mark is written once"
  assert_equals "$before" "$(grep -v '^driver' "$home/state/a.meta")" "every other record line survives the rewrite"
  drive "$home" clear a >/dev/null || fail "clear failed"
  assert_equals "$before" "$(cat "$home/state/a.meta")" "a clear restores the record byte for byte"
  assert_equals "" "$(find "$home/state" -maxdepth 1 -name '.*.meta.driver.*' | head -1)" "no staging file is left behind"
  pass "fm-driver: a second set keeps the first stamp, and every other record line survives set and clear"
}

test_refusals_leave_the_record_alone() {
  local home before rc out
  home=$(make_home refusals)
  before=$(cat "$home/state/a.meta")

  rc=0; drive "$home" set a --by robot >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unknown --by is a usage error"
  rc=0; drive "$home" set '../a' >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an id that could escape the state directory is refused"
  rc=0; drive "$home" set >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "set needs a task id"
  rc=0; drive "$home" mark a >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unknown command is a usage error"
  rc=0; out=$(drive "$home" set ghost 2>&1) || rc=$?
  expect_code 1 "$rc" "a task with no record here is refused"
  assert_contains "$out" "no task record for ghost" "the refusal names the missing record"
  assert_absent "$home/state/ghost.meta" "a refused set never creates a record"

  rc=0; out=$(FM_SUPERVISION_ACTOR=branch drive "$home" set a 2>&1) || rc=$?
  expect_code 6 "$rc" "the supervision branch may not mark a crew"
  assert_contains "$out" "supervision branch cannot change who drives a crew" "the branch refusal says why"
  drive "$home" set a >/dev/null || fail "fixture: set failed"
  rc=0; FM_SUPERVISION_ACTOR=branch drive "$home" clear a >/dev/null 2>&1 || rc=$?
  expect_code 6 "$rc" "the supervision branch may not clear a mark either"
  assert_equals "driver=captain" "$(grep '^driver=' "$home/state/a.meta")" "a refused clear leaves the mark"
  drive "$home" clear a >/dev/null || fail "fixture: clear failed"
  assert_equals "$before" "$(cat "$home/state/a.meta")" "the refusals changed nothing"

  mv "$home/state/b.meta" "$home/state/b.real"
  ln -s "$home/state/b.real" "$home/state/b.meta"
  rc=0; drive "$home" set b >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a symlinked record is refused, never written through"
  assert_equals "0" "$(grep -c '^driver' "$home/state/b.real")" "the symlink target was left alone"
  pass "fm-driver: bad input, a missing record, the supervision branch, and a symlinked record are refused without a write"
}

test_concurrent_writers_leave_one_intact_mark() {
  local home i pids='' pid
  home=$(make_home concurrent)
  for i in 1 2 3 4 5 6; do
    drive "$home" set a --by crew >/dev/null 2>&1 &
    pids="$pids $!"
    drive "$home" set b >/dev/null 2>&1 &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || fail "a concurrent set failed"; done
  for i in a b; do
    assert_equals "1" "$(grep -c '^driver=captain$' "$home/state/$i.meta")" "task $i carries exactly one mark after concurrent sets"
    assert_equals "1" "$(grep -c '^driver_since=' "$home/state/$i.meta")" "task $i carries exactly one stamp"
  done
  assert_equals "window=fm-a" "$(grep '^window=' "$home/state/a.meta")" "the record's own lines survived the race"
  pass "fm-driver: concurrent writers serialize on the record lock and leave one intact mark"
}

test_engagement_bounds_and_proposals() {
  local home now out lib
  home=$(make_home engagement)
  now=$(date +%s)
  lib="$ROOT/bin/fm-driver-lib.sh"

  # shellcheck source=bin/fm-driver-lib.sh
  . "$lib"
  fm_driver_marked "$home/state" a && fail "an unmarked crew read as marked"
  drive "$home" set a >/dev/null || fail "fixture: set failed"
  fm_driver_marked "$home/state" a || fail "a marked crew did not read as marked"
  fm_driver_marked "$home/state" '../a' && fail "an id that escapes the state directory read as marked"
  printf 'driver=captain\ndriver=leader\n' > "$home/state/b.meta"
  fm_driver_marked "$home/state" b && fail "the last driver= line must win"

  fm_driver_engaged_within "$home/state" a 86400 || fail "a just-set mark must count as engagement"
  fm_driver_engaged_within "$home/state" a 86400 $((now + 90000)) && fail "a mark older than a day must not count"
  fm_driver_engaged_within "$home/state" a 86400 $((now - 90000)) && fail "a stamp in the future is clock skew, not engagement"
  fm_driver_typed_within "$home/state" a 86400 && fail "no evidence file means no typing"
  touch "$home/state/a.captain-typed"
  fm_driver_typed_within "$home/state" a 86400 || fail "fresh typing evidence must count"
  fm_driver_typed_within "$home/state" a 86400 $((now + 90000)) && fail "typing evidence older than a day must not count"
  assert_equals "86400" "$(fm_driver_engaged_secs)" "a day is the default engagement bound"
  assert_equals "60" "$(FM_DRIVER_ENGAGED_SECS=60 fm_driver_engaged_secs)" "FM_DRIVER_ENGAGED_SECS sets the bound"
  assert_equals "86400" "$(FM_DRIVER_ENGAGED_SECS=zero fm_driver_engaged_secs)" "a malformed bound falls back to a day"

  # Proposals: unmarked crews the captain typed to, or reported he did, within a day.
  rm -f "$home/state/a.captain-typed"
  drive "$home" clear a >/dev/null
  printf 'window=fm-b\nkind=scout\n' > "$home/state/b.meta"
  printf 'window=fm-c\nkind=ship\n' > "$home/state/c.meta"
  printf 'window=fm-d\nkind=secondmate\n' > "$home/state/d.meta"
  assert_equals "" "$(drive "$home" list --proposed)" "no evidence, no proposal"
  touch "$home/state/b.captain-typed" "$home/state/d.captain-typed"
  printf 'working [key=captain-driven] [at=%s]: the captain works with this session directly\n' "$now" > "$home/state/c.status"
  assert_equals "b
c" "$(drive "$home" list --proposed)" "typing evidence and a fresh self-report each propose a crew, and a secondmate never"
  printf 'working [key=captain-driven] [at=%s]: stale\n' $((now - 200000)) > "$home/state/c.status"
  assert_equals "b" "$(drive "$home" list --proposed)" "a self-report older than a day proposes nothing"
  drive "$home" set b >/dev/null || fail "fixture: set failed"
  assert_equals "" "$(drive "$home" list --proposed)" "a marked crew is no longer proposed"
  out=$(drive "$home" list)
  assert_equals "b" "$(printf '%s\n' "$out" | cut -f1)" "the proposal changed no record: only the explicit set marked a crew"
  pass "fm-driver: engagement is the later of typing and the mark, bounded by a day, and proposals are evidence that never marks"
}

test_detector_touches_evidence_only_for_typed_prompts() {
  local home state bell out rc before_meta
  home=$(make_home detector)
  state="$home/state"
  drive "$home" set b >/dev/null || fail "fixture: set failed"
  before_meta=$(cat "$state/b.meta")

  out=$(typed_payload 'what is the status of the sweep?' | "$TYPED" "$state" b 2>&1); rc=$?
  expect_code 0 "$rc" "the detector always exits 0"
  assert_equals "" "$out" "the detector prints nothing, because a hook's output joins the conversation"
  assert_present "$state/b.captain-typed" "a typed prompt leaves evidence"
  assert_equals "$before_meta" "$(cat "$state/b.meta")" "the detector never edits the task record"

  rm -f "$state/b.captain-typed"
  printf 'plain text that is not json' | "$TYPED" "$state" b
  assert_present "$state/b.captain-typed" "a payload that is not JSON is read as the prompt itself"

  rm -f "$state/b.captain-typed"
  # shellcheck disable=SC2016  # the doorbell's "$FM_TASK_INBOX" is literal text
  typed_payload ': Firstmate instruction waiting: list "$FM_TASK_INBOX"/*.msg in your '"'b'"' steering inbox, read and act on each in numeric order, then mv each into its handled/.' | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "the steering doorbell is Firstmate's, not the captain's"

  bell=$(printf 'wake up' | FM_STATE_OVERRIDE="$state" "$OPINPUT" record watcher) || fail "fixture: could not record an operational doorbell"
  typed_payload "$bell" | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "an operational-input doorbell whose record exists is Firstmate's"
  typed_payload ": Firstmate operational input waiting: read '$state/operational-inbox/0-ffffffffffffffff.msg' and handle its contents as Firstmate operational input." | "$TYPED" "$state" b
  assert_present "$state/b.captain-typed" "a pasted doorbell with no record behind it is typed text"
  rm -f "$state/b.captain-typed"

  typed_payload "$(printf '\xE2\x81\xA3FIRSTMATE_OP: v1 launch-brief: do the task')" | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "input carrying the operational marker is Firstmate's"
  typed_payload '<system-reminder>a background task finished</system-reminder>' | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "a system notice is not the captain typing"
  typed_payload '<task-notification>done</task-notification>' | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "a task notification is not the captain typing"
  typed_payload '   ' | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "an empty prompt is no evidence"
  printf '{"session_id":"s"}' | "$TYPED" "$state" b
  assert_absent "$state/b.captain-typed" "a payload with no prompt is no evidence, and its JSON is never typed text"
  typed_payload '/compact' | "$TYPED" "$state" b
  assert_present "$state/b.captain-typed" "a slash command typed in the window is still the captain at the window"
  rm -f "$state/b.captain-typed"

  printf 'window=fm-sm\nkind=secondmate\n' > "$state/sm.meta"
  typed_payload 'hello' | "$TYPED" "$state" sm
  assert_absent "$state/sm.captain-typed" "a secondmate is a home the captain talks to, so it gets no evidence"
  typed_payload 'hello' | "$TYPED" "$state" ghost
  assert_absent "$state/ghost.captain-typed" "a task with no record gets no evidence, so a teardown race leaks nothing"
  typed_payload 'hello' | "$TYPED" "$state" '../b'
  assert_absent "$home/b.captain-typed" "an unsafe id is refused"
  typed_payload 'hello' | "$TYPED" "$home/no-such-state" b
  rc=$?
  expect_code 0 "$rc" "a missing state directory is still a quiet exit 0"
  pass "fm-captain-typed: only a prompt that is not Firstmate's own input leaves evidence, and nothing else changes"
}

drain_out() {  # <home>
  FM_STATE_OVERRIDE="$1/state" "$DRAIN" 2>&1
}

test_drain_lists_marked_crews_with_the_rule_and_proposes_the_rest() {
  local home out now
  home=$(make_home drain)
  now=$(date +%s)
  printf 'working: starting\n' > "$home/state/a.status"
  printf 'working: starting\n' > "$home/state/b.status"
  out=$(drain_out "$home")
  assert_not_contains "$out" "CAPTAIN-DRIVEN" "a home with no mark and no evidence prints neither section"

  drive "$home" set a --by captain >/dev/null || fail "fixture: set failed"
  out=$(drain_out "$home")
  assert_contains "$out" "CAPTAIN-DRIVEN CREWS (the captain works with these crews directly in their own windows" "a marked crew prints the section"
  assert_contains "$out" "do not relay their questions, drafts, progress or waiting states" "the section carries the no-relay rule"
  assert_contains "$out" "do not forward answers into them" "the section carries the no-forward rule"
  assert_contains "$out" "tell the captain only of a failure, a window that is gone or a credential need" "the section names the three things that still reach the captain"
  assert_contains "$out" "landing and teardown wait for the captain's word" "the section carries the landing and cleanup rule"
  assert_re "a \\(since $(date -u +%Y-%m-%d), by captain\\)" <(printf '%s\n' "$out") "the section names the crew with its date and setter"
  assert_not_contains "$out" "CAPTAIN-DRIVEN PROPOSED" "no typing evidence, no proposal"

  touch "$home/state/b.captain-typed"
  out=$(drain_out "$home")
  assert_contains "$out" "CAPTAIN-DRIVEN PROPOSED (the captain typed to these unmarked crews within the last day; this is evidence, not a mark" "typing evidence on an unmarked crew prints a proposal"
  assert_re 'bin/fm-driver.sh set <id> --by leader only when the captain works with it directly\): b$' <(printf '%s\n' "$out") "the proposal names the unmarked crew and the command that marks it"
  assert_equals "" "$(drive "$home" list | grep '^b' || true)" "the drain never marks the crew it proposes"

  printf 'working [key=captain-driven] [at=%s]: the captain works with this session directly\n' "$now" >> "$home/state/b.status"
  rm -f "$home/state/b.captain-typed"
  assert_contains "$(drain_out "$home")" "CAPTAIN-DRIVEN PROPOSED" "a crew's own self-report proposes it too"

  drive "$home" clear a >/dev/null
  drive "$home" set b >/dev/null
  out=$(drain_out "$home")
  assert_not_contains "$out" "CAPTAIN-DRIVEN PROPOSED" "a marked crew is not proposed"
  assert_re 'CAPTAIN-DRIVEN CREWS .*: b \(since' <(printf '%s\n' "$out") "a cleared crew leaves the list and a newly marked one joins it"
  assert_not_contains "$out" "a (since" "the cleared crew is gone from the section"
  pass "drain: the CAPTAIN-DRIVEN CREWS section carries the rule for marked crews, and CAPTAIN-DRIVEN PROPOSED offers evidence without marking"
}

test_drain_section_is_bounded() {
  local home out i
  home="$TMP_ROOT/drain-bounded"
  mkdir -p "$home/state"
  i=0
  while [ "$i" -lt 45 ]; do
    i=$((i + 1))
    printf 'window=fm-crew-with-a-long-task-name-%s\nkind=scout\ndriver=captain\ndriver_since=1793000000\ndriver_by=crew\n' "$i" > "$home/state/crew-with-a-long-task-name-$i.meta"
    printf 'working: x\n' > "$home/state/crew-with-a-long-task-name-$i.status"
  done
  out=$(drain_out "$home")
  assert_contains "$out" "CAPTAIN-DRIVEN CREWS (" "many marked crews still print the section"
  assert_re ', and [0-9]+ more \(bin/fm-driver.sh list names them all\)$' <(printf '%s\n' "$out") "the overflow collapses into a count that names the full listing"
  [ "$(printf '%s\n' "$out" | grep '^CAPTAIN-DRIVEN CREWS' | wc -c | tr -d ' ')" -lt 2400 ] \
    || fail "the section outgrew its byte bound: $(printf '%s\n' "$out" | grep '^CAPTAIN-DRIVEN CREWS' | wc -c)"
  pass "drain: the CAPTAIN-DRIVEN CREWS section stays inside its byte bound and counts what it omits"
}

fm_test_run \
  test_set_show_list_and_clear_round_trip \
  test_set_keeps_the_first_stamp_and_every_other_line \
  test_refusals_leave_the_record_alone \
  test_concurrent_writers_leave_one_intact_mark \
  test_engagement_bounds_and_proposals \
  test_detector_touches_evidence_only_for_typed_prompts \
  test_drain_lists_marked_crews_with_the_rule_and_proposes_the_rest \
  test_drain_section_is_bounded
