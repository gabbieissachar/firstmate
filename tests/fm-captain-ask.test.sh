#!/usr/bin/env bash
# Tests for bin/fm-captain-ask.sh: typed records for keyed asks to the captain.
# Every case runs in a scratch home built here; nothing reads or writes a real
# home's backlog, state or wake queue.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ASK="$ROOT/bin/fm-captain-ask.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-ask)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-ask-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-ask-helpers.sh"

three_cards() {
  printf '%s\n' \
    'Z1 | How do cards map to tasks? | record-owns-cards* -- one task per gate | one-task-per-card' \
    'Z2 | Who closes a record? | leader-call* | hook' \
    'Z3 | Ship the marker now? | now* | later'
}

test_open_writes_a_record_and_prints_the_linkage_line() {
  local home out id last mode events
  home=$(make_home open)
  hold "$home" gate-a
  hold "$home" gate-b
  out=$(three_cards | ask "$home" open --title "Typed ask format" --gate Z1=gate-a --gate Z2=gate-a --gate Z3=gate-b \
    --origin-task typed-ask-format-scout --origin-report data/typed-ask-format-scout/report.md 2>&1) \
    || fail "open failed: $out"
  last=$(printf '%s\n' "$out" | tail -1)
  assert_contains "$(printf '%s\n' "$out" | head -1)" "recorded 3 cards (3 gated)" "the first line says what was recorded"
  assert_contains "$(printf '%s\n' "$out" | head -1)" '`ask: ask-' "the first line tells the leader to put the id in the reply footer"
  case "$last" in
    "ASK_RECORD v1 ask-"*" cards=Z1,Z2,Z3 gates=3 sha="*" home="*) ;;
    *) fail "the last line is the ASK_RECORD linkage line: $last" ;;
  esac
  printf '%s\n' "$last" | grep -Eq '^ASK_RECORD v1 ask-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4} cards=Z1,Z2,Z3 gates=3 sha=[0-9a-f]{12} home=[A-Za-z0-9._-]+$' \
    || fail "the ASK_RECORD line has the documented shape: $last"
  id=$(id_of "$out")
  assert_present "$(record_of "$home" "$id")" "the record file exists"
  assert_present "$home/state/ask-records/$id.events" "the events file exists"
  mode=$(stat -c '%a' "$home/state/ask-records" 2>/dev/null || stat -f '%Lp' "$home/state/ask-records")
  assert_equals 700 "$mode" "the records directory is private"
  mode=$(stat -c '%a' "$(record_of "$home" "$id")" 2>/dev/null || stat -f '%Lp' "$(record_of "$home" "$id")")
  assert_equals 600 "$mode" "the record file is private"
  jq -e --arg id "$id" '.schema == "fm-ask.v1" and .id == $id and .kind == "decision" and (.cards | length) == 3
    and .cards[0].key == "Z1" and .cards[0].recommended == "record-owns-cards"
    and .cards[0].options[0].note == "one task per gate" and .cards[0].gate.task == "gate-a" and .cards[0].gate.mode == "done"
    and (.cards[0].gate.identity | length) > 0 and .cards[2].gate.task == "gate-b"
    and .writer.role == "leader" and .writer.captain_driven == false
    and .origin.task == "typed-ask-format-scout" and .origin.report == "data/typed-ask-format-scout/report.md"
    and .expires_at == null' "$(record_of "$home" "$id")" >/dev/null || fail "the record carries the documented fields"
  events=$(cat "$home/state/ask-records/$id.events")
  assert_contains "$events" '"event":"opened"' "opened is the first event"
  assert_contains "$events" "$(printf '%s' "$last" | sed 's/.*sha=\([0-9a-f]*\).*/\1/')" "the opened event carries the printed sha"
  out=$(ask "$home" check "$id") || fail "check of an untouched record: $out"
  assert_contains "$out" "-> OK" "an untouched record checks OK"
  pass "open: writes a private record with its events, and ends with the ASK_RECORD linkage line"
}

test_two_card_gate_closes_once_after_a_partial_reply_and_later_keeps_its_gate_held() {
  local home out id last status
  home=$(make_home partial)
  hold "$home" gate-a
  hold "$home" gate-b
  out=$(three_cards | ask "$home" open --title "Typed ask format" --gate Z1=gate-a --gate Z2=gate-a --gate Z3=gate-b 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")

  out=$(printf 'Z1=record-owns-cards\n' | ask "$home" answered 2>&1); status=$?
  expect_code 0 "$status" "a partial reply is accepted"
  assert_contains "$out" "card Z1=record-owns-cards" "the answered card is echoed"
  assert_contains "$out" "gate gate-a: waiting on Z2" "the shared gate waits for its other card"
  last=$(printf '%s\n' "$out" | tail -1)
  assert_contains "$last" "ASK_ANSWERED v1 $id state=partial answered=Z1 open=Z2,Z3 closed=- sha=" "the last line reports a partial record"
  assert_equals yes "$(task_held "$home" gate-a)" "the gate stays held after a partial reply"
  assert_not_contains "$(task_state "$home" gate-a)" "done" "the gate stays open after a partial reply"

  out=$(printf 'Z2=leader-call; Z3=later\n' | ask "$home" answered 2>&1); status=$?
  expect_code 0 "$status" "the second reply is accepted"
  assert_contains "$out" "gate gate-a: closed" "the shared gate closes once both of its cards are answered"
  assert_contains "$out" "gate gate-b: answered \`later\`" "a later answer leaves its gate held"
  last=$(printf '%s\n' "$out" | tail -1)
  assert_contains "$last" "ASK_ANSWERED v1 $id state=answered answered=Z1,Z2,Z3 open=- closed=gate-a sha=" "the last line reports every card answered and one gate closed"
  assert_equals "done" "$(task_state "$home" gate-a)" "the closed gate went through the existing answer path"
  assert_equals yes "$(task_held "$home" gate-b)" "the later gate is still held"
  assert_not_contains "$(task_state "$home" gate-b)" "done" "the later gate is not closed"
  assert_contains "$(cd "$home" && tasks-axi show gate-a --full 2>&1)" "Z1 (How do cards map to tasks?) = record-owns-cards" "the decision text holds each answered card"
  assert_contains "$(cd "$home" && tasks-axi show gate-a --full 2>&1)" "Z1=record-owns-cards" "the decision text holds the first reply verbatim"
  assert_contains "$(cd "$home" && tasks-axi show gate-a --full 2>&1)" "Z2=leader-call; Z3=later" "the decision text holds the second reply verbatim"
  assert_contains "$(cat "$home/state/ask-records/$id.events")" '"event":"gate_closed","task":"gate-a"' "the close is an event"
  assert_contains "$(cat "$home/state/ask-records/$id.events")" '"event":"gate_later","task":"gate-b"' "the later answer is an event"
  assert_equals answered "$(ask "$home" list --json | jq -r '.[0].state')" "the derived record state is answered"
  assert_equals 0 "$(ask "$home" list --open --json | jq 'length')" "an answered record is not open"
  pass "answered: a shared gate closes once through the existing answer path after a partial reply, and later keeps its gate held"
}

test_tampering_with_the_record_is_reported_by_check() {
  local home out id file status
  home=$(make_home tamper)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "Tamper" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  file=$(record_of "$home" "$id")
  sed 's/"title":"Tamper"/"title":"Tampered"/' "$file" > "$file.new" && cat "$file.new" > "$file"
  out=$(ask "$home" check "$id" 2>&1); status=$?
  expect_code 1 "$status" "a modified record fails check"
  assert_contains "$out" "-> MODIFIED" "check reports MODIFIED"
  out=$(ask "$home" check "$id" --printed-sha 000000000000 2>&1); status=$?
  expect_code 1 "$status" "a different printed sha fails check"
  assert_contains "$out" "printed sha=000000000000 -> MODIFIED" "check compares against the printed sha it was given"
  out=$(ask "$home" check ask-20000101T000000Z-0000 2>&1); status=$?
  expect_code 2 "$status" "an unknown record is exit 2"
  pass "check: a modified record is reported MODIFIED, against the printed sha or the opened event's sha"
}

test_a_key_collision_is_refused_unless_the_new_ask_revises_it() {
  local home out first second status
  home=$(make_home collision)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\nZ1 | again | a\n' | ask "$home" open --title "Dup" 2>&1); status=$?
  expect_code 1 "$status" "a key twice in one ask is refused"
  assert_contains "$out" "a card key appears twice" "the refusal names the duplicate key"
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "First" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  first=$(id_of "$out")
  out=$(printf 'Z1 | q2 | a* | b\n' | ask "$home" open --title "Second" 2>&1); status=$?
  expect_code 1 "$status" "a key still open in another record is refused"
  assert_contains "$out" "Z1 in $first" "the refusal names the record that holds the key"
  assert_equals 1 "$(find "$home/state/ask-records" -name 'ask-*.json' | wc -l | tr -d ' ')" "the refused ask wrote nothing"
  out=$(printf 'Z1 | q2 | a* | b\n' | ask "$home" open --title "Second" --revises "$first#Z1" 2>&1) \
    || fail "a revision of the open key is accepted: $out"
  second=$(id_of "$out")
  assert_equals superseded "$(ask "$home" show "$first" --json | jq -r '.cards[0].state')" "the revised card is superseded"
  assert_equals open "$(ask "$home" show "$second" --json | jq -r '.cards[0].state')" "the revising card is open"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1) || fail "the reply matches the revising card only: $out"
  assert_contains "$out" "ASK_ANSWERED v1 $second state=answered" "the reply answered the new card"
  assert_equals superseded "$(ask "$home" show "$first" --json | jq -r '.state')" "the old record stays superseded"
  out=$(ask "$home" open --title x --revises "ask-20000101T000000Z-0000#Z1" </dev/null 2>&1); status=$?
  expect_code 1 "$status" "revising a record that is not here is refused"
  pass "open: a key already open in this home is refused unless the new ask revises it"
}

test_a_key_that_matches_no_open_card_makes_answered_fail() {
  local home out id status events_before events_after
  home=$(make_home nomatch)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "One" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  events_before=$(cat "$home/state/ask-records/$id.events")
  out=$(printf 'Z9=whatever\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a key with no open card is a nonzero exit"
  assert_contains "$out" "key Z9 matches no open card" "the message names the key"
  assert_not_contains "$out" "ASK_ANSWERED" "nothing was answered, so there is no answered line"
  events_after=$(cat "$home/state/ask-records/$id.events")
  assert_equals "$events_before" "$events_after" "no event was written"
  out=$(printf 'no keys here\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a reply with no keyed answers is refused"
  out=$(printf 'Z1=a; Z9=b\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a reply with one unmatched key still fails"
  assert_contains "$out" "card Z1=a" "the matched card was still recorded"
  assert_contains "$out" "ASK_ANSWERED v1 $id" "and its record is reported"
  assert_equals "done" "$(task_state "$home" gate-a)" "and its gate closed"
  pass "answered: a key that matches no open card exits nonzero without touching anything else"
}

test_a_gate_that_is_not_an_open_captain_call_is_refused() {
  local home out status
  home=$(make_home notheld)
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" add plain-task "Plain task" --kind ship --repo sample >/dev/null
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Bad gate" --gate Z1=plain-task 2>&1); status=$?
  expect_code 1 "$status" "a task that is not held for the captain is refused"
  assert_contains "$out" "not an open captain call" "the refusal says why"
  assert_contains "$out" "fm-captain-hold.sh hold plain-task" "and names the command that holds it"
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Missing gate" --gate Z1=no-such-task 2>&1); status=$?
  expect_code 1 "$status" "a task that does not exist is refused"
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Wrong key" --gate Z2=plain-task 2>&1); status=$?
  expect_code 1 "$status" "a gate for a key with no card is refused"
  assert_contains "$out" "Z2, which has no card" "the refusal names the key"
  [ -z "$(find "$home/state/ask-records" -name 'ask-*' 2>/dev/null)" ] || fail "a refused open wrote a record"
  pass "open: a gate that is not an open captain call is refused and nothing is written"
}

test_a_worker_needs_the_captain_driven_mark() {
  local home out status
  home=$(make_home worker)
  printf 'window=w\nkind=scout\n' > "$home/state/scout-one.meta"
  : > "$home/state/scout-one.inbox"
  out=$(printf 'Z1 | q | a*\n' | FM_TASK_ID=scout-one FM_TASK_INBOX="$home/state/scout-one.inbox" ask "$home" open --title "Worker" 2>&1); status=$?
  expect_code 1 "$status" "an unmarked worker is refused"
  assert_contains "$out" "only while the captain works with it directly" "the refusal explains the rule"
  [ -z "$(find "$home/state/ask-records" -name 'ask-*' 2>/dev/null)" ] || fail "a refused worker wrote a record"
  printf 'driver=captain\ndriver_since=1793000000\ndriver_by=leader\n' >> "$home/state/scout-one.meta"
  out=$(printf 'Z1 | q | a*\n' | FM_TASK_ID=scout-one FM_TASK_INBOX="$home/state/scout-one.inbox" ask "$home" open --title "Worker" 2>&1) \
    || fail "a captain-driven worker may open a record: $out"
  jq -e '.writer.role == "worker" and .writer.captain_driven == true and .writer.task_id == "scout-one"' \
    "$(record_of "$home" "$(id_of "$out")")" >/dev/null || fail "the record says a captain-driven worker wrote it"
  pass "open: a worker is refused unless the captain works with it directly, and its record says so"
}

test_a_reply_never_closes_a_gate_that_was_re_held_since_the_ask() {
  local home out id status
  home=$(make_home restaged)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "Restaged" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'released for other reasons\n' > "$home/answer.txt"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer gate-a --decision-file "$home/answer.txt" --release >/dev/null || fail "release failed"
  # Held again in the same words, so only the call's identity tells them apart.
  hold "$home" gate-a
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a reply to a re-held gate is not accepted as a close"
  assert_contains "$out" "no longer the open captain call these cards were asked against" "the refusal says why"
  assert_equals yes "$(task_held "$home" gate-a)" "the re-held gate stays held"
  assert_not_contains "$(task_state "$home" gate-a)" "done" "and open"
  assert_not_contains "$(cat "$home/state/ask-records/$id.events")" "gate_closed" "and no close is recorded"
  pass "answered: a gate released and re-held since the ask is not closed by the old reply"
}

test_withdraw_show_and_list() {
  local home out id status
  home=$(make_home views)
  hold "$home" gate-a
  out=$(three_cards | ask "$home" open --title "Views" --gate Z1=gate-a --expires 3d 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  jq -e '.expires_at != null' "$(record_of "$home" "$id")" >/dev/null || fail "--expires sets an expiry"
  out=$(ask "$home" show "$id" --markdown)
  assert_contains "$out" "| Z1 | How do cards map to tasks? | \`record-owns-cards\`, \`one-task-per-card\` | \`record-owns-cards\` | one task per gate |" "show --markdown renders the card table"
  assert_contains "$out" "Reply with keyed answers: Z1=...; Z2=...; Z3=..." "show --markdown ends with the reply line"
  out=$(ask "$home" show "$id")
  assert_contains "$out" "card Z2  open  Who closes a record?" "show prints each card's state"
  assert_contains "$out" "gate: gate-a (done)" "show prints the gate"
  assert_contains "$(ask "$home" list)" "$id	open	Z1,Z2,Z3" "list prints one line per record"
  out=$(ask "$home" withdraw "$id" --reason "not needed" 2>&1) || fail "withdraw failed: $out"
  assert_equals withdrawn "$(ask "$home" list --json | jq -r '.[0].state')" "a withdrawn record is withdrawn"
  assert_equals 0 "$(ask "$home" list --open --json | jq 'length')" "and no longer open"
  out=$(ask "$home" withdraw "$id" --reason "again" 2>&1); status=$?
  expect_code 1 "$status" "a second withdraw is refused"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a withdrawn card matches no reply"
  pass "show, list and withdraw: the derived views follow the events"
}

test_resolve_marks_stale_and_closed_elsewhere_cards() {
  local home out id other
  home=$(make_home resolve)
  hold "$home" gate-a
  hold "$home" gate-b
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Elsewhere" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Restaged" --gate Y1=gate-b 2>&1) || fail "open failed: $out"
  other=$(id_of "$out")
  assert_equals open "$(ask "$home" list --resolve --json | jq -r --arg i "$id" '.[] | select(.id == $i) | .cards[0].state')" "while the gate is open the card is open"
  # Closed without the record: the call is answered outside the typed path.
  printf 'the captain answered on a board\n' > "$home/answer.txt"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer gate-a --decision-file "$home/answer.txt" >/dev/null || fail "direct answer failed"
  # Released and re-held: a different lifecycle than the one the card recorded.
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer gate-b --decision-file "$home/answer.txt" --release >/dev/null || fail "release failed"
  hold "$home" gate-b "a new question on the same work"
  assert_equals open "$(ask "$home" list --json | jq -r --arg i "$id" '.[] | select(.id == $i) | .cards[0].state')" "without --resolve the backlog is not consulted"
  assert_equals closed-elsewhere "$(ask "$home" list --resolve --json | jq -r --arg i "$id" '.[] | select(.id == $i) | .cards[0].state')" "a gate answered elsewhere is closed-elsewhere"
  assert_equals closed-elsewhere "$(ask "$home" list --resolve --json | jq -r --arg i "$id" '.[] | select(.id == $i) | .state')" "and so is the record"
  assert_equals 0 "$(ask "$home" list --resolve --open --json | jq --arg i "$id" '[.[] | select(.id == $i)] | length')" "it is not counted as open"
  assert_equals stale "$(ask "$home" list --resolve --json | jq -r --arg i "$other" '.[] | select(.id == $i) | .cards[0].state')" "a gate re-held as a new call is stale"
  pass "list --resolve: a gate answered outside the record is closed-elsewhere and a re-held gate is stale, and only with --resolve"
}

test_expired_ungated_cards_and_unsupported_records() {
  local home out id
  home=$(make_home expiry)
  out=$(printf 'Z1 | q | a*\n' | FM_CAPTAIN_ASK_NOW=2026-01-01T00:00:00Z ask "$home" open --title "Old chat ask" 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  assert_equals expired "$(ask "$home" list --json | jq -r '.[0].state')" "an ungated card expires after 14 days"
  printf '{"schema":"fm-ask.v9","id":"ask-20260101T000000Z-aaaa"}\n' > "$home/state/ask-records/ask-20260101T000000Z-aaaa.json"
  printf 'not json\n' > "$home/state/ask-records/ask-20260101T000001Z-bbbb.json"
  out=$(ask "$home" list --json) || fail "list survives a bad record"
  assert_equals unsupported "$(printf '%s' "$out" | jq -r '.[] | select(.id == "ask-20260101T000000Z-aaaa") | .state')" "an unknown schema is unsupported"
  assert_equals unreadable "$(printf '%s' "$out" | jq -r '.[] | select(.id == "ask-20260101T000001Z-bbbb") | .state')" "a record that is not JSON is unreadable"
  assert_equals expired "$(printf '%s' "$out" | jq -r --arg i "$id" '.[] | select(.id == $i) | .state')" "and the good record is still read"
  pass "list: an ungated card expires, and an unknown or broken record is counted instead of failing the read"
}

test_all_homes_lists_a_registered_secondmate_home() {
  local main mate out
  main=$(make_home allmain)
  mate=$(make_home allmate)
  printf 'secondmate-sample\n' > "$mate/.fm-secondmate-home"
  printf '%s\n' "- secondmate-sample - Sample mate (home: $mate; scope: sample work; projects: sample; added 2026-11-01)" > "$main/data/secondmates.md"
  printf 'Q1 | q | a*\n' | ask "$mate" open --title "In the mate home" >/dev/null || fail "open in the mate home failed"
  printf 'Q2 | q | a*\n' | ask "$main" open --title "In the main home" >/dev/null || fail "open in the main home failed"
  out=$(ask "$main" list --all-homes --json)
  assert_equals 2 "$(printf '%s' "$out" | jq 'length')" "all homes lists both"
  assert_equals 1 "$(ask "$main" list --json | jq 'length')" "one home lists only itself"
  assert_equals "$mate" "$(printf '%s' "$out" | jq -r '.[] | select(.title == "In the mate home") | .listed_from')" "each record names the home it came from"
  assert_equals leader "$(printf '%s' "$out" | jq -r '.[] | select(.title == "In the mate home") | .home.role')" "a record from a secondmate home says leader"
  pass "list --all-homes: reads every local secondmate home the registry names"
}

test_a_card_object_is_added_only_by_card_options_and_its_limits_are_checked() {
  local home out id file status long proof
  home=$(make_home card)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "Plain" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  jq -e '(has("card") | not) and (.cards[0].gate | keys) == ["asked", "identity", "mode", "repo", "task", "title"]
    and (.cards[0].options | length) == 2' "$(record_of "$home" "$id")" >/dev/null \
    || fail "a record written without the new options gains no card and no choice"
  ask "$home" withdraw "$id" --reason "next case" >/dev/null

  proof="$home/proof.txt"
  printf 'measured\n' > "$proof"
  long=$(printf '%065d' 0)
  for args in "--short $long" "--why $(printf '%081d' 0)" "--form chart" "--form settled" "--rank 4" "--since yesterday" "--old" \
    "--proof label=relative/path" "--proof label=$home/absent.txt" "--proof $(printf '%061d' 0)=$proof"; do
    # shellcheck disable=SC2086 # each case is an option and one value without spaces
    out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" $args 2>&1); status=$?
    expect_code 1 "$status" "refused: $args"
  done
  assert_contains "$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --form live 2>&1)" "the choices of this kind are fixed" "no writer types the choices of a fixed kind"
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --fact 1 --fact 2 --fact 3 --fact 4 --fact 5 --fact 6 --fact 7 2>&1); status=$?
  expect_code 1 "$status" "a seventh fact is refused"
  printf '{"changed":["advice"]}\n' > "$home/card.json"
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --card-file "$home/card.json" 2>&1); status=$?
  expect_code 1 "$status" "a field code fills is refused in the file"
  assert_contains "$out" "code fills these" "and the refusal says so"
  assert_equals 1 "$(records_in "$home")" "no refused card wrote a record"

  printf '{"short":"Pick a store","why":"blocks the import","facts":["one","two"],"form":"returned","rank":1,"drawing":{"type":"dots","total":4,"on":3},"advice":"Take the first.","serious":{"level":"low","words":"little"},"notice":"Nothing","q":{"Y1":{"choices":{"a":{"gets":"g","gives":"h"},"b":{"gets":"g","gives":"h"}}}}}\n' > "$home/card.json"
  out=$(printf 'Y1 | q | a* | b\n' | FM_CAPTAIN_ASK_NOW=2026-02-03T04:05:06Z ask "$home" open --title "From file" \
    --card-file "$home/card.json" --old --checked --proof "Measured=$proof" --gate Y1=gate-a 2>&1) || fail "open from a file failed: $out"
  file=$(record_of "$home" "$(id_of "$out")")
  jq -e --arg p "$proof" '.card.form == "decision" and .card.back == true and .card.old == true
    and .card.checked_at == "2026-02-03T04:05:06Z" and .card.covers == ["gate-a"]
    and (.card.since | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and .card.drawing.type == "dots"
    and .card.proof == [{label: "Measured", path: $p}]' "$file" >/dev/null || fail "code fills since, checked_at and covers: $(jq -c .card "$file")"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  jq -c '{advice, serious, notice, q}' "$home/card.json" > "$home/rest.json"
  out=$(printf 'Y1 | q | a* | b\n' | FM_CAPTAIN_ASK_NOW=2026-02-03T04:05:06Z ask "$home" open --title "From options" \
    --short "Pick a store" --why "blocks the import" --fact one --fact two --form returned --rank 1 --old --checked \
    --card-file "$home/rest.json" --proof "Measured=$proof" --gate Y1=gate-a 2>&1) || fail "open from options failed: $out"
  assert_equals "$(jq -S -c '.card | del(.drawing)' "$file")" "$(jq -S -c '.card' "$(record_of "$home" "$(id_of "$out")")")" \
    "a card file and the matching options give the same object"
  pass "open: card options add the card object within its limits, and a record without them gains none"
}

test_one_answer_closes_the_duplicate_rows_and_a_retry_finishes_a_failed_close() {
  local home out id status
  home=$(make_home also)
  hold "$home" gate-a
  hold "$home" dup-a
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "done" ] && [ -f "$FM_HOME/refuse-done" ] && [ "$2" = "$(cat "$FM_HOME/refuse-done")" ]; then
  echo "refused by the test" >&2
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "Twice asked" --gate Z1=gate-a --also Z1=dup-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  jq -e '.cards[0].gate.also | length == 1 and .[0].task == "dup-a" and .[0].mode == "done"
    and (.[0].identity | length) > 0 and (.[0].asked | length) > 0' \
    "$(record_of "$home" "$id")" >/dev/null || fail "the duplicate is stored on the gate"
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Bad" --also Z1=dup-a 2>&1); status=$?
  expect_code 1 "$status" "--also without a gate on the key is refused"

  printf 'gate-a\n' > "$home/refuse-done"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a close that fails is reported"
  assert_contains "$out" "gate dup-a: closed" "the duplicate closed first"
  assert_contains "$out" "gate gate-a: not closed" "and the card's own task did not"
  assert_equals yes "$(task_held "$home" gate-a)" "which stays open for the retry"
  command rm -f "$home/refuse-done"
  out=$(printf 'Z1=a\nas I said\n' | ask "$home" answered 2>&1); status=$?
  expect_code 0 "$status" "the retry finishes, also with other words: $out"
  assert_contains "$out" "gate gate-a: closed" "the retry closed the rest"
  assert_not_contains "$out" "gate dup-a" "and left the finished duplicate alone"
  assert_equals "done" "$(task_state "$home" gate-a)" "the gate is done"
  assert_equals "done" "$(task_state "$home" dup-a)" "the duplicate is done"
  assert_contains "$(resolution_of "$home" dup-a)" "Z1=a" "the duplicate holds the owner's words"
  assert_equals 2 "$(grep -c '"event":"replied"' "$home/state/ask-records/$id.events")" "each different reply is stored"
  hold "$home" gate-b
  out=$(printf 'Y1 | q | a*\nY2 | r | b*\n' | ask "$home" open --title "Repeat" --gate Y1=gate-b --gate Y2=gate-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'Y1=a\n' | ask "$home" answered >/dev/null 2>&1
  printf 'Y1=a\n' | ask "$home" answered >/dev/null 2>&1
  assert_equals 1 "$(grep -c '"event":"replied"' "$home/state/ask-records/$id.events")" "the same reply is stored once"
  pass "--also: one answer closes both rows, and a retry finishes a close that stopped part way"
}

test_a_card_record_adds_later_and_needs_one_go_choice_for_work() {
  local home out id status
  home=$(make_home go)
  hold "$home" ask-row
  hold_work "$home" work-row
  out=$(printf 'Z1 | q | a*\n' | work_open "$home" --title "Bad" --short s --gate Z1=work-row 2>&1); status=$?
  expect_code 1 "$status" "work without a go choice is refused"
  assert_contains "$out" "say which choice starts the work: --go Z1=<choice>" "the refusal names the option"
  out=$(printf 'Z1 | q | a* | b\nZ2 | r | c* | d\n' | work_open "$home" --title "Bad" --short s \
    --gate Z1=work-row --gate Z2=work-row --go Z1=a --go Z2=c 2>&1); status=$?
  expect_code 1 "$status" "two go questions on one gate are refused"
  out=$(printf 'Z1 | q | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8\n' | ask "$home" open --title "Bad" --short s --gate Z1=ask-row 2>&1); status=$?
  expect_code 1 "$status" "eight choices of the writer's own are refused"
  out=$(printf 'Z1 | q | keep Z2=x | b\n' | ask "$home" open --title "Bad" --short s --gate Z1=ask-row 2>&1); status=$?
  expect_code 1 "$status" "a choice that holds KEY= is refused"
  out=$(printf 'Z1 | q | a\n' | ask "$home" open --title "Bad" --gate Z1=work-row:done 2>&1); status=$?
  expect_code 1 "$status" "done on a piece of work is refused"
  assert_contains "$out" "never mark it done" "and says why"
  out=$(printf 'Z1 | q | a\n' | ask "$home" open --title "Bad" --gate Z1=ask-row:release 2>&1); status=$?
  expect_code 1 "$status" "release on a question is refused"
  assert_equals 0 "$(records_in "$home")" "no refused ask wrote a record"

  out=$(printf 'Z1 | q | not now | b\nE1 | start? | yes* | no\n' | work_open "$home" --title "Good" --short s \
    --gate Z1=ask-row --gate E1=work-row --go E1=yes 2>&1) || fail "open failed: $out"
  assert_contains "$out" 'the choice "not now" on Z1 reads like a postponement' "a choice that reads like later is warned about"
  id=$(id_of "$out")
  jq -e '.cards[1].gate.mode == "release" and .cards[1].gate.computed == true
    and ([.cards[].options[] | select(.value == "later") | .note] == ["Not now", "Not now"])
    and ([.cards[1].options[] | select(.go == true) | .value] == ["yes"])' "$(record_of "$home" "$id")" >/dev/null \
    || fail "the card record carries release, later and go: $(jq -c .cards "$(record_of "$home" "$id")")"
  out=$(printf 'Z1=b; E1=no\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate ask-row: closed" "a question closes on its answer"
  assert_contains "$out" "gate work-row: waiting on the leader (not the go choice on E1)" "a no leaves the work for the leader"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  out=$(printf 'E1=yes\nNote: not before Friday\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "(note on E1)" "a go with a note waits"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held beside a note"
  out=$(printf 'E1=yes\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: closed" "the go choice releases the work"
  assert_not_contains "$(task_state "$home" work-row)" "done" "released work is never marked done"
  assert_equals no "$(task_held "$home" work-row)" "and is no longer held"
  pass "open and answered: a card record adds later, and work starts only on its one go choice"
}

test_choices_only_and_still_open_leave_the_answer_for_the_leader() {
  local home out id long status
  home=$(make_home choices)
  hold "$home" gate-a
  hold "$home" gate-b
  hold_work "$home" work-row
  out=$(printf 'Z1 | q | a* | b\nY1 | r | c* | d\nW1 | start? | yes* | no\n' | ask "$home" open --title "Picks" \
    --gate Z1=gate-a --gate Y1=gate-b --gate W1=work-row:release 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(printf 'Z1=maybe both; Y1=still-open; W1=yes\n' | ask "$home" answered "$id" --choices-only 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: waiting on the leader (free text on Z1)" "free text waits"
  assert_contains "$out" "gate gate-b: waiting on the leader (still-open on Y1)" "still-open holds the gate"
  assert_contains "$out" "gate work-row: waiting on the leader (no choice is marked as the go)" "nothing starts work without a go"
  assert_equals yes "$(task_held "$home" gate-a)" "free text closed nothing"
  assert_equals yes "$(task_held "$home" work-row)" "and started nothing"
  out=$(printf 'Z1=a\nNote: Y1=c\n' | ask "$home" answered --choices-only 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: closed" "a listed choice closes"
  assert_not_contains "$out" "card Y1=" "a key inside the note is not an answer"

  long="Y1=c; $(printf '%04500d' 0)"
  out=$(printf '%s\n' "$long" | ask "$home" answered 2>&1); status=$?
  expect_code 0 "$status" "a long reply closes: $out"
  assert_contains "$out" "gate gate-b: closed" "the gate closed"
  hold "$home" gate-c
  out=$(printf 'V1 | q | a*\nV2 | r | b*\n' | ask "$home" open --title "Long" --gate V1=gate-c --gate V2=gate-c 2>&1) || fail "open failed: $out"
  long="V1=a; $(printf '%04500d' 0)"
  printf '%s\n' "$long" | ask "$home" answered >/dev/null 2>&1
  printf '%s\n' "$long" | ask "$home" answered >/dev/null 2>&1
  out=$(printf 'V2=b; %04500d\n' 1 | ask "$home" answered 2>&1); status=$?
  expect_code 0 "$status" "two long replies are cut to fit: $out"
  assert_contains "$out" "gate gate-c: closed" "and the gate closes"
  assert_contains "$(resolution_of "$home" gate-c)" "Cut to fit. Every reply is on record" "the decision text names the record with the rest"
  pass "answered: --choices-only and still-open leave the answer for the leader, and long replies still close"
}

test_a_new_card_replaces_the_answered_older_one() {
  local home out old new talk
  home=$(make_home replace)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* -- x | b -- y\n' | compare_open "$home" --title "First" --short "First" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  old=$(id_of "$out")
  printf 'Z1=later\n' | ask "$home" answered >/dev/null 2>&1 || fail "later was not recorded"
  printf '{"at":"2026-01-01T00:00:00Z","event":"chat","seq":1,"who":"owner","text":"why"}\n' >> "$home/state/ask-records/$old.events"
  out=$(printf 'Z1 | q again | a* -- x | b -- y\n' | compare_open "$home" --title "Second" --short "Second" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  new=$(id_of "$out")
  jq -e --arg old "$old" '.revises == [{id: $old, key: "Z1"}] and .card.talk == $old' "$(record_of "$home" "$new")" >/dev/null \
    || fail "the new card replaces the answered one and keeps its talk: $(jq -c '{revises, card}' "$(record_of "$home" "$new")")"
  talk=$(ask "$home" list --open --json | jq -r 'map(.id) | join(",")')
  assert_equals "$new" "$talk" "only the new card is listed"
  pass "open: a new card replaces the older answered one on the same held call"
}

test_close_finishes_an_answer_that_waited() {
  local home out id status
  home=$(make_home close)
  hold "$home" gate-a
  hold "$home" gate-b
  hold_work "$home" work-a
  hold_work "$home" work-b
  out=$(printf 'Z1 | q | a* | b\nY1 | r | c*\nE1 | start? | yes* | no\nF1 | start? | yes* | no\n' | work_open "$home" --title "Waits" --short s \
    --gate Z1=gate-a --gate Y1=gate-b --gate E1=work-a --gate F1=work-b --go E1=yes --go F1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(ask "$home" close "$id" --gate gate-b 2>&1); status=$?
  expect_code 1 "$status" "an unanswered question cannot be closed"
  printf 'Z1=neither, do it by hand; E1=no; F1=yes please\n' | ask "$home" answered --choices-only >/dev/null 2>&1 || fail "answered failed"

  out=$(ask "$home" close "$id" --gate gate-a 2>&1) || fail "close failed: $out"
  assert_contains "$out" "ASK_ANSWERED v1 $id" "close reports the record"
  assert_equals "done" "$(task_state "$home" gate-a)" "free text then close gives Done"
  assert_contains "$(resolution_of "$home" gate-a)" "neither, do it by hand" "with the owner's words"

  out=$(ask "$home" close "$id" --gate work-a 2>&1); status=$?
  expect_code 1 "$status" "work needs --go or --no-start"
  out=$(ask "$home" close "$id" --gate work-a --go 2>&1); status=$?
  expect_code 1 "$status" "--go after a no is refused"
  assert_contains "$out" "did not press the go choice" "and says why"
  out=$(ask "$home" close "$id" --gate work-b --go 2>&1); status=$?
  expect_code 1 "$status" "--go after free text is refused"
  assert_equals yes "$(task_held "$home" work-b)" "the work stays held"
  out=$(ask "$home" close "$id" --gate work-a --no-start 2>&1) || fail "close --no-start failed: $out"
  assert_equals yes "$(task_held "$home" work-a)" "--no-start leaves the work held"
  assert_not_contains "$(ask "$home" missing 2>/dev/null)" "work-a" "and stops listing it"
  printf 'F1=yes\nNote: after lunch\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  assert_equals yes "$(task_held "$home" work-b)" "a go with a note waits"
  out=$(ask "$home" close "$id" --gate work-b --go 2>&1) || fail "close --go after the go choice failed: $out"
  assert_equals no "$(task_held "$home" work-b)" "--go releases it"
  assert_not_contains "$(task_state "$home" work-b)" "done" "without marking it done"

  # A card written before the row became a piece of work never marks it done.
  hold "$home" turned
  out=$(printf 'W1 | q | a*\n' | ask "$home" open --title "Turned" --gate W1=turned 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  (cd "$home" && tasks-axi update turned --kind ship >/dev/null)
  out=$(printf 'W1=a\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "turned is now a piece of work" "a mode that no longer fits waits for the leader"
  out=$(ask "$home" close "$id" --gate turned --no-start 2>&1) || fail "close failed: $out"
  assert_not_contains "$(task_state "$home" turned)" "done" "and the work is not marked done"
  pass "close: finishes a waiting answer, and starts work only after the go choice"
}

test_bring_back_undoes_a_wrong_close() {
  local home out id status
  home=$(make_home back)
  hold "$home" gate-a
  hold "$home" dup-a
  hold_work "$home" work-a
  out=$(printf 'Z1 | Keep the old store? | a* | b\nE1 | start? | yes* | no\n' | ask "$home" open --title "Wrong" \
    --gate Z1=gate-a --also Z1=dup-a --gate E1=work-a:release 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(ask "$home" bring-back "$id" --gate gate-a 2>&1); status=$?
  expect_code 1 "$status" "nothing was closed yet"
  printf 'Z1=a; E1=yes\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  out=$(ask "$home" bring-back "$id" --gate gate-a 2>/dev/null) || fail "bring-back failed: $out"
  assert_equals "dup-a-back
gate-a-back" "$out" "each closed question gets one new row"
  assert_equals yes "$(task_held "$home" gate-a-back)" "the new row is held"
  assert_contains "$(resolution_of "$home" gate-a-back)" "Origin: gate-a" "and names where it came from"
  assert_equals "$out" "$(ask "$home" bring-back "$id" --gate gate-a 2>/dev/null)" "a repeat makes no second row"
  out=$(ask "$home" bring-back "$id" --gate work-a 2>/dev/null) || fail "bring-back of work failed: $out"
  assert_equals work-a "$out" "released work is held again"
  assert_equals yes "$(task_held "$home" work-a)" "on its own row"
  out=$(ask "$home" missing 2>/dev/null | cut -f1,2 | sort)
  assert_equals "dup-a-back	no-card
gate-a-back	no-card
work-a	no-card" "$out" "missing lists what came back"
  pass "bring-back: a wrong close gives the question back as a held row"
}

test_a_held_call_without_a_stamp_is_listed_once() {
  local home out
  home=$(make_home unstamped)
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" add old-call "Old call" --kind ship --repo sample >/dev/null || fail "add failed"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" hold old-call --kind captain --reason "keep it or not" >/dev/null \
    || fail "hold failed"
  out=$(ask "$home" missing 2>"$home/count" | cut -f1,2)
  assert_equals "old-call	no-card" "$out" "a call with no hold stamp needs a card"
  assert_equals "fm-captain-ask: 1 listed, 0 put off, 0 skipped" "$(cat "$home/count")" "and counts as listed"
  out=$(printf 'U1 | Keep it? | yes* | no\n' | work_open "$home" --title "Old" --short s --gate U1=old-call --go U1=yes 2>&1) \
    || fail "open failed: $out"
  assert_not_contains "$(ask "$home" missing 2>/dev/null)" "old-call" "once carded it is not listed again"
  pass "missing: a held call without a hold stamp is listed until a card shows it"
}

test_missing_says_why_each_held_call_needs_a_card() {
  local home out status
  home=$(make_home missing)
  hold "$home" plain
  hold "$home" asked
  hold "$home" later-row
  hold "$home" open-row
  hold_work "$home" waiting
  hold "$home" dated
  hold "$home" future
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold dated --reason "after launch" --until 2026-01-02 >/dev/null
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold future --reason "much later" --until 2099-01-01 >/dev/null
  printf 'Z1 | q | a*\n' | ask "$home" open --title "Asked" --gate Z1=asked >/dev/null 2>&1 || fail "open failed"
  printf 'Y1 | q | a*\nX1 | q | a*\nW1 | q | a* | b\n' | ask "$home" open --title "Answered" \
    --gate Y1=later-row --gate X1=open-row --gate W1=waiting:release >/dev/null 2>&1 || fail "open failed"
  printf 'Y1=later; X1=still-open\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  printf 'W1=b\nNote: ask me\n' | ask "$home" answered --choices-only >/dev/null 2>&1 || fail "answered failed"
  out=$(ask "$home" missing 2>"$home/count" | cut -f1,2 | sort)
  assert_equals "dated	date-passed
later-row	answered-later
open-row	answered-still-open
plain	no-card
waiting	answer-waiting" "$out" "each held call without a live card says why"
  assert_equals "fm-captain-ask: 5 listed, 1 put off, 0 skipped" "$(cat "$home/count")" "the last line counts them"
  assert_equals b "$(ask "$home" missing --task waiting --json 2>/dev/null | jq -r '.[0].last_answer.value')" "--json carries the last answer"
  assert_equals "ask me" "$(ask "$home" missing --task waiting --json 2>/dev/null | jq -r '.[0].last_answer.note')" "and its note"

  out=$(ask "$home" skip plain --reason "talked in person" 2>&1) || fail "skip failed: $out"
  assert_not_contains "$(ask "$home" missing 2>/dev/null)" "plain" "a skipped call is not listed"
  printf 'go on\n' > "$home/words"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer plain --decision-file "$home/words" --release >/dev/null || fail "release failed"
  FM_CAPTAIN_HOLD_NOW=2030-01-01T00:00:00Z env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold plain --reason "again" >/dev/null || fail "re-hold failed"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "plain" "a skip ends when the call is held anew"
  out=$(ask "$home" skip plain --reason x 2>&1) || fail "skip failed: $out"
  ask "$home" skip plain --off >/dev/null 2>&1 || fail "skip --off failed"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "plain" "--off lists it again"

  out=$(ask "$home" missing --new 2>&1); status=$?
  expect_code 1 "$status" "--new needs the start date"
  printf '2029-12-31\n' > "$home/config/call-records"
  assert_equals plain "$(ask "$home" missing --new 2>/dev/null | cut -f1)" "--new keeps only calls held since the date"
  pass "missing: says why each held call needs a card, and skip hides one until it is held anew"
}

test_free_keys_and_many_records() {
  local home out i id
  home=$(make_home many)
  assert_equals "A1 A2 A3" "$(ask "$home" free-keys 3)" "an empty home starts at A"
  hold "$home" gate-a
  printf 'A1 | q | a*\n' | ask "$home" open --title "Uses A" >/dev/null 2>&1 || fail "open failed"
  assert_equals "B1 B2" "$(ask "$home" free-keys 2)" "a letter a live card uses is passed over"
  mkdir -p "$home/state/ask-records"
  i=0
  while [ "$i" -lt 200 ]; do
    id=$(printf 'ask-20260101T000000Z-%04x' "$i")
    jq -n -c --arg id "$id" --arg pad "$(printf '%0900d' 0)" '{schema: "fm-ask.v1", id: $id, created_at: "2026-01-01T00:00:00Z",
      title: "old", cards: [{key: "Z1", question: $pad, options: []}], revises: [], expires_at: "2026-01-02T00:00:00Z"}' \
      > "$home/state/ask-records/$id.json"
    i=$((i + 1))
  done
  printf '{"event":"card_answered","key":"Z1","value":"cut' > "$home/state/ask-records/ask-20260101T000000Z-0000.events"
  ln -s "$home/nothing-here" "$home/state/ask-records/ask-20260101T000000Z-0001.events"
  printf '{"event":"withdrawn","reason":"r"}\n' > "$home/state/ask-records/ask-20260101T000000Z-0002.events"
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Among many" --gate Y1=gate-a 2>&1) || fail "open with many records failed: $out"
  assert_equals withdrawn "$(ask "$home" list --json | jq -r '.[] | select(.id == "ask-20260101T000000Z-0002") | .state')" \
    "events after an unreadable file are still read"
  printf 'Y1=a\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered with many records failed"
  assert_equals "done" "$(task_state "$home" gate-a)" "the gate closed"
  assert_equals 202 "$(ask "$home" list --json | jq 'length')" "every record is read"
  assert_equals expired "$(ask "$home" list --json | jq -r '.[] | select(.id == "ask-20260101T000000Z-0000") | .state')" \
    "a half-written event line loses itself alone"
  ask "$home" withdraw ask-20260101T000000Z-0000 --reason "after the half line" >/dev/null 2>&1 || fail "withdraw failed"
  assert_equals withdrawn "$(ask "$home" list --json | jq -r '.[] | select(.id == "ask-20260101T000000Z-0000") | .state')" \
    "an event appended after a half line is read"
  pass "free-keys and reads: unused keys are offered, many records are read, and a torn line loses only itself"
}

# One card whose only go choice starts one piece of work.
open_start_card() {  # <home> <key> <task>
  printf '%s | start? | yes* | no\n' "$2" | work_open "$1" --title "Start $3" --short s \
    --gate "$2=$3" --go "$2=yes" 2>&1
}

test_words_beside_the_go_choice_leave_work_held() {
  local home out reply
  home=$(make_home words)
  hold_work "$home" work-row
  out=$(open_start_card "$home" E1 work-row) || fail "open failed: $out"
  for reply in $'E1=yes\nbut not before Friday' $'E1=yes\nnote: not before Friday' 'E1=yes; after legal says ok' $'wait\nE1=yes' '--wait E1=yes'; do
    out=$(printf '%s\n' "$reply" | ask "$home" answered 2>&1) || fail "answered failed: $out"
    assert_contains "$out" "(note on E1)" "words beside the go choice wait: $reply"
    assert_equals yes "$(task_held "$home" work-row)" "and the work stays held: $reply"
  done
  out=$(printf 'E1=yes;\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: closed" "separators alone are no words"
  pass "answered: any words beside the go choice leave the work for the leader"
}

test_later_in_any_case_and_an_empty_value() {
  local home out
  home=$(make_home casing)
  hold "$home" gate-a
  hold "$home" gate-b
  hold "$home" gate-c
  out=$(printf 'Y1 | q | a* -- x | z -- y\nX1 | q | a* -- x | z -- y\nX2 | q | a* -- x | z -- y\n' | compare_open "$home" --title "Casing" --short s \
    --gate Y1=gate-a --gate X1=gate-b --gate X2=gate-c 2>&1) || fail "open failed: $out"
  out=$(printf 'Y1=Later.\nX1=\nX2=a\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: answered \`later\`" "later is read in any case"
  assert_not_contains "$out" "card X1=" "an empty value does not take the next line"
  assert_contains "$out" "gate gate-c: closed" "which answers its own key"
  assert_equals yes "$(task_held "$home" gate-a)" "nothing closed on later"
  assert_equals yes "$(task_held "$home" gate-b)" "nothing closed on the empty value"
  pass "answered: later never closes whatever its case, and an empty value is no answer"
}

test_two_answers_at_once_never_start_work_past_a_note() {
  local home out id n
  home=$(make_home at-once)
  for n in 1 2 3 4; do
    hold_work "$home" "work-$n"
    out=$(printf 'E%s | start? | yes* | no\nF%s | colour? | red*\n' "$n" "$n" | work_open "$home" --title "Both $n" --short s \
      --gate "E$n=work-$n" --gate "F$n=work-$n" --go "E$n=yes" 2>&1) || fail "open failed: $out"
    id=$(id_of "$out")
    printf 'E%s=yes\nNote: not before Friday\n' "$n" | ask "$home" answered "$id" --choices-only >/dev/null 2>&1 &
    printf 'F%s=red\n' "$n" | ask "$home" answered "$id" --choices-only >/dev/null 2>&1 &
    wait
    assert_equals yes "$(task_held "$home" "work-$n")" "the note holds the work, whichever answer came first"
    assert_equals 2 "$(grep -c '"event":"card_answered"' "$home/state/ask-records/$id.events")" "both answers are recorded"
  done
  pass "answered: two answers at once never start work past a note"
}

test_an_answer_waits_for_the_answers_lock() {
  local home out id holder answer i
  home=$(make_home lock)
  hold "$home" gate-a
  out=$(printf 'L1 | q | a* -- n | b -- n\n' | compare_open "$home" --title "Lock" --short s --gate L1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait "$2" && : > "$3" && sleep 60' _ \
    "$ROOT" "$home/state/.ask-answers.lock" "$home/lock-held" &
  holder=$!
  for i in $(seq 1 100); do [ -e "$home/lock-held" ] && break; sleep 0.1; done
  [ -e "$home/lock-held" ] || fail "the answers lock was not taken after $i tries"
  printf 'L1=a\n' | ask "$home" answered > "$home/answer.out" 2>&1 &
  answer=$!
  sleep 5
  ! grep -q '"event":"card_answered"' "$home/state/ask-records/$id.events" \
    || fail "an answer was recorded while another one held the lock"
  # The waiting answer reclaims the dead holder's lock itself.
  pkill -P "$holder" 2>/dev/null || true
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$answer" || fail "the waiting answer failed: $(cat "$home/answer.out")"
  assert_contains "$(cat "$home/answer.out")" "gate gate-a: closed" "and then it answers"
  pass "answered: one answer at a time, under the home's answers lock"
}

test_a_task_covered_by_also_takes_no_second_card() {
  local home out id status
  home=$(make_home covered)
  hold "$home" gate-a
  hold "$home" gate-b
  out=$(printf 'G1 | q | a* -- n | b -- n\n' | compare_open "$home" --title "Both" --short s --gate G1=gate-a --also G1=gate-b 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(printf 'H1 | r | a* -- n | b -- n\n' | compare_open "$home" --title "Again" --short s --gate H1=gate-b 2>&1); status=$?
  expect_code 1 "$status" "a second card on a covered task is refused: $out"
  assert_contains "$out" "gate-b by $id#G1" "and names the card"
  out=$(printf 'H1 | r | a* -- n | b -- n\n' | compare_open "$home" --title "Again" --short s --gate H1=gate-b --revises "$id#G1" 2>&1) \
    || fail "--revises replaces it: $out"
  # Released and held again it is a new call, which the older answer would skip.
  hold "$home" gate-c
  hold "$home" gate-d
  out=$(printf 'G2 | q | a* -- n | b -- n\n' | compare_open "$home" --title "Pair" --short s --gate G2=gate-c --also G2=gate-d 2>&1) \
    || fail "open failed: $out"
  printf 'released for other reasons\n' > "$home/answer.txt"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer gate-d --decision-file "$home/answer.txt" --release >/dev/null \
    || fail "release failed"
  hold "$home" gate-d "a new question"
  out=$(printf 'J1 | s | a* -- n | b -- n\n' | compare_open "$home" --title "New" --short s --gate J1=gate-d 2>&1) \
    || fail "a call held again takes its own card: $out"
  pass "open: a task another card covers with --also takes a card only as its replacement"
}

test_a_call_re_held_with_another_question_is_left_to_the_leader() {
  local home out old new status
  home=$(make_home reworded)
  hold "$home" gate-a "which store to keep"
  out=$(printf 'R1 | Which store? | left* -- x | right -- y\n' | compare_open "$home" --title "Store" --short s --gate R1=gate-a 2>&1) \
    || fail "open failed: $out"
  old=$(id_of "$out")
  hold "$home" gate-a "may the production database be deleted"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "gate-a	no-card" "the new question has no card"
  out=$(printf 'R1=left\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate-a is now held for another reason than the card asked about" "the old answer waits"
  assert_equals yes "$(task_held "$home" gate-a)" "and closes nothing"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "gate-a	answer-waiting" "the leader is told of the answer"
  out=$(ask "$home" close "$old" --gate gate-a 2>&1); status=$?
  expect_code 1 "$status" "close does not put the old answer on the new question"
  assert_contains "$out" "another reason" "and says why"
  out=$(printf 'R2 | Delete it? | no* -- x | yes -- y\n' | compare_open "$home" --title "Delete" --short s --gate R2=gate-a 2>&1) \
    || fail "open failed: $out"
  new=$(id_of "$out")
  jq -e --arg old "$old" '.revises == [{id: $old, key: "R1"}]' "$(record_of "$home" "$new")" >/dev/null \
    || fail "the new card replaces the old one"
  out=$(printf 'R2=no\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: closed" "the new card closes it"

  hold "$home" gate-b "first question"
  out=$(printf 'S1 | First? | a* -- x | z -- y\n' | compare_open "$home" --title "First" --short s --gate S1=gate-b 2>&1) || fail "open failed: $out"
  old=$(id_of "$out")
  hold "$home" gate-b "second question"
  out=$(printf 'S2 | Second? | a* -- x | z -- y\n' | compare_open "$home" --title "Second" --short s --gate S2=gate-b 2>&1) || fail "open failed: $out"
  assert_contains "$out" "not answered yet and replaced too: $old#S1" "an unanswered card whose question changed goes too"
  pass "answered and close: a call re-held with another question is never settled by the old card"
}

# A card opened without --form is what the captain-asks steps describe first, and
# it must be as careful: one answer closes a question, the other starts work.
test_a_plain_card_never_settles_a_call_held_again_for_another_reason() {
  local home out id status
  home=$(make_home plain-reworded)
  hold "$home" gate-a "which store to keep"
  out=$(printf 'Z1 | Which store? | left* | right\n' | ask "$home" open --title "Store" --gate Z1=gate-a 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  hold "$home" gate-a "may the production database be deleted"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "gate-a	no-card" "the new question has no card"
  out=$(printf 'Z1=left\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate-a is now held for another reason than the card asked about" "the old answer waits"
  assert_equals yes "$(task_held "$home" gate-a)" "and closes nothing"
  assert_not_contains "$(task_state "$home" gate-a)" "done" "the question stays open"
  out=$(ask "$home" close "$id" --gate gate-a 2>&1); status=$?
  expect_code 1 "$status" "close does not put the old answer on the new question"
  assert_contains "$out" "another reason" "and says why"

  hold_work "$home" job-b
  out=$(printf 'Z2 | Start it? | yes* | no\n' | ask "$home" open --title "Start" --gate Z2=job-b:release 2>&1) \
    || fail "open failed: $out"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold job-b --reason "may the production database be deleted" >/dev/null \
    || fail "hold again failed"
  out=$(printf 'Z2=yes\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "job-b is now held for another reason than the card asked about" "the old go waits"
  assert_equals yes "$(task_held "$home" job-b)" "and starts nothing"
  pass "answered and close: a card opened without a form leaves a call held for another reason to the leader"
}

test_a_duplicate_row_that_cannot_be_read_stops_the_gate() {
  local home out status
  home=$(make_home unreadable)
  hold "$home" gate-a
  hold "$home" dup-a
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "show" ] && [ -f "$FM_HOME/unreadable" ] && [ "$2" = "$(cat "$FM_HOME/unreadable")" ]; then
  echo "error: refused by the test" >&2
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Twice" --gate Z1=gate-a --also Z1=dup-a 2>&1) || fail "open failed: $out"
  printf 'dup-a\n' > "$home/unreadable"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a row that cannot be read is a failure: $out"
  assert_contains "$out" "gate gate-a: not closed (the task dup-a could not be read)" "and says which"
  assert_equals yes "$(task_held "$home" gate-a)" "the card's own task stays open for the retry"
  command rm -f "$home/unreadable"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1) || fail "the retry failed: $out"
  assert_equals "done" "$(task_state "$home" dup-a)" "the retry closes the duplicate"
  assert_equals "done" "$(task_state "$home" gate-a)" "and the gate"
  pass "answered: a duplicate row that cannot be read keeps the gate open for a retry"
}

test_a_duplicate_released_and_re_held_is_skipped() {
  local home out
  home=$(make_home also-elsewhere)
  hold "$home" gate-a
  hold "$home" dup-a
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Twice" --gate Z1=gate-a --also Z1=dup-a 2>&1) || fail "open failed: $out"
  printf 'go on\n' > "$home/words"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer dup-a --decision-file "$home/words" --release >/dev/null || fail "release failed"
  # Held again in the same words, so only the call's identity tells them apart.
  hold "$home" dup-a
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate dup-a: skipped" "the other call is left alone"
  assert_contains "$out" "gate gate-a: closed" "and the card's task closes"
  assert_equals yes "$(task_held "$home" dup-a)" "the re-held duplicate stays held"
  pass "--also: a duplicate that became another call is skipped"
}

test_a_row_closed_with_an_earlier_answer_is_named() {
  local home out id events
  home=$(make_home earlier)
  hold "$home" gate-a
  out=$(printf 'H1 | q | a* | b\n' | ask "$home" open --title "Cut" --gate H1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  events="$home/state/ask-records/$id.events"
  printf 'H1=a\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  # As a run cut between the close and its event would leave it.
  grep -v '"event":"gate_closed"' "$events" > "$home/events"
  cat "$home/events" > "$events"
  out=$(printf 'H1=a\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_not_contains "$out" "earlier answer" "the same answer again says nothing"
  grep -v '"event":"gate_closed"' "$events" > "$home/events"
  cat "$home/events" > "$events"
  out=$(printf 'H1=b\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: it was closed with an earlier answer of this card" "the difference is said"

  # A reply with a blank line that holds spaces cannot be cut from the row
  # again, and the close is still this card's own.
  hold "$home" gate-b
  out=$(printf 'G1 | q | a* | b\n' | ask "$home" open --title "Blank" --gate G1=gate-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  events="$home/state/ask-records/$id.events"
  printf 'G1=a\n  \nand the rest\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  grep -v '"event":"gate_closed"' "$events" > "$home/events"
  cat "$home/events" > "$events"
  out=$(printf 'G1=a\n' | ask "$home" answered 2>&1) || fail "the cut close was not known again: $out"
  assert_contains "$out" "gate gate-b: closed" "its own close is recorded"
  assert_not_contains "$out" "earlier answer" "and the same answer says nothing"
  grep -v '"event":"gate_closed"' "$events" > "$home/events"
  cat "$home/events" > "$events"
  out=$(printf 'G1=b\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-b: it was closed with an earlier answer of this card" "the difference is said here too"
  pass "answered: a row already closed with an earlier answer is named"
}

test_the_same_go_after_no_start_says_it_stays_held() {
  local home out id status
  home=$(make_home samego)
  hold_work "$home" work-row
  out=$(open_start_card "$home" E1 work-row) || fail "open failed: $out"
  id=$(id_of "$out")
  # Away mode refuses a release, so the go is recorded and the work is not started.
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  out=$(printf 'E1=yes\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "a release refused while away is reported: $out"
  ask "$home" close "$id" --gate work-row --no-start >/dev/null 2>&1 || fail "close --no-start failed"
  command rm -f "$home/state/.afk"
  out=$(printf 'E1=yes\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: still held, because it was left not started; fm-captain-ask.sh close $id --gate work-row --go starts it" \
    "the same go again says why nothing started"
  assert_equals yes "$(task_held "$home" work-row)" "and the work stays held"
  out=$(ask "$home" close "$id" --gate work-row --go 2>&1) || fail "the command it names failed: $out"
  assert_equals no "$(task_held "$home" work-row)" "and starts the work"
  pass "answered: the same go after --no-start says the work stays held"
}

test_a_call_whose_record_cannot_be_decoded_has_no_identity() {
  local home out status
  home=$(make_home undecodable)
  hold "$home" gate-a
  # shellcheck disable=SC2016 # the stand-in expands these itself
  printf '#!/usr/bin/env bash\ncase "$*" in *JSON::PP*) [ ! -f "$FM_HOME/no-decode" ] || exit 1 ;; esac\nexec %q "$@"\n' \
    "$(command -v perl)" > "$home/fakebin/perl"
  chmod +x "$home/fakebin/perl"
  out=$(env_of "$home" "$ROOT/bin/fm-captain-hold.sh" open gate-a --identity 2>&1) || fail "open --identity failed: $out"
  assert_contains "$out" "#0" "a readable record has an identity"
  : > "$home/no-decode"
  out=$(env_of "$home" "$ROOT/bin/fm-captain-hold.sh" open gate-a --identity 2>"$home/decode.err"); status=$?
  expect_code 2 "$status" "a record that cannot be decoded is not an identity: $out"
  assert_equals "" "$out" "and nothing is printed as one"
  assert_contains "$(cat "$home/decode.err")" "could not be decoded" "and it says why"
  pass "open --identity: a record that cannot be decoded is an error, never an identity"
}

test_no_start_holds_until_the_answer_or_the_date_changes() {
  local home out id
  home=$(make_home nostart)
  hold_work "$home" work-row
  out=$(open_start_card "$home" E1 work-row) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'E1=no\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  FM_CAPTAIN_ASK_NOW=2030-01-01T00:00:00Z ask "$home" close "$id" --gate work-row --no-start >/dev/null 2>&1 \
    || fail "close --no-start failed"
  printf 'E1=no\n' | ask "$home" answered >/dev/null 2>&1 || fail "the same answer again is taken"
  assert_not_contains "$(ask "$home" missing 2>/dev/null)" "work-row" "the same answer again changes nothing"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold work-row --reason "start work-row or not" --until 2030-02-01 >/dev/null \
    || fail "re-hold failed"
  assert_contains "$(FM_CAPTAIN_ASK_NOW=2030-02-02T00:00:00Z ask "$home" missing 2>/dev/null)" "work-row	date-passed" \
    "a call put off after the close comes back on its date"
  out=$(printf 'E1=yes\n' | ask "$home" answered 2>&1) || fail "a changed answer is taken: $out"
  assert_contains "$out" "gate work-row: closed" "and the go choice starts the work"
  assert_equals no "$(task_held "$home" work-row)" "the work is released"
  pass "close --no-start: it stands until the answer changes or a later date comes"
}

test_withdrawing_a_new_card_gives_the_waiting_answer_back() {
  local home out old new
  home=$(make_home undo-replace)
  hold "$home" gate-a
  out=$(printf 'G1 | q | a* -- x | b -- y\n' | compare_open "$home" --title "First" --short s --gate G1=gate-a 2>&1) || fail "open failed: $out"
  old=$(id_of "$out")
  printf 'G1=do it by hand\n' | ask "$home" answered --choices-only >/dev/null 2>&1 || fail "answered failed"
  out=$(printf 'G2 | q | a* -- x | z -- y\n' | compare_open "$home" --title "Second" --short s --gate G2=gate-a 2>&1) || fail "open failed: $out"
  new=$(id_of "$out")
  ask "$home" withdraw "$new" --reason "not needed" >/dev/null 2>&1 || fail "withdraw failed"
  assert_contains "$(ask "$home" missing 2>/dev/null)" "gate-a	answer-waiting" "the waiting answer is back"
  ask "$home" close "$old" --gate gate-a >/dev/null 2>&1 || fail "close of the older card failed"
  assert_contains "$(resolution_of "$home" gate-a)" "do it by hand" "with the owner's words"
  pass "withdraw: the card a withdrawn one replaced keeps its waiting answer"
}

test_a_new_card_replaces_every_question_of_the_old_one_on_that_call() {
  local home out old status
  home=$(make_home whole)
  hold "$home" gate-a
  out=$(printf 'E6 | q | a* -- x | z -- y\nE7 | r | red* -- x | blue -- y\n' | compare_open "$home" --title "Two" --short s --gate E6=gate-a --gate E7=gate-a 2>&1) \
    || fail "open failed: $out"
  old=$(id_of "$out")
  printf 'E6=a\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  out=$(printf 'G6 | q | a* -- x | z -- y\n' | compare_open "$home" --title "Again" --short s --gate G6=gate-a 2>&1) || fail "open failed: $out"
  assert_contains "$out" "not answered yet and replaced too: $old#E7" "the unanswered question is said"
  assert_equals "superseded,superseded" "$(ask "$home" show "$old" --json | jq -r '[.cards[].state] | join(",")')" "the whole card is replaced"
  out=$(printf 'E7=red\n' | ask "$home" answered 2>&1); status=$?
  expect_code 1 "$status" "an answer to the replaced question is refused"
  pass "open: a new card replaces all the older card's questions on the call"
}

test_a_leader_only_close_a_wait_choice_and_brought_back_rows() {
  local home out id file status n
  home=$(make_home leader-only)
  hold "$home" gate-a
  hold_work "$home" work-a
  out=$(printf 'Z1 | q | a* -- x | b -- y\n' | compare_open "$home" --title "Wait" --short s --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  file=$(record_of "$home" "$id")
  # Only the card guide marks a choice that waits, so mark one here.
  jq -c '.cards[0].options[0].wait = true' "$file" > "$home/record" && cat "$home/record" > "$file"
  out=$(printf 'Z1=a\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate gate-a: waiting on the leader (a on Z1)" "a choice that waits closes nothing"
  : > "$home/state/scout-one.inbox"
  for n in close bring-back; do
    out=$(FM_TASK_ID=scout-one FM_TASK_INBOX="$home/state/scout-one.inbox" ask "$home" "$n" "$id" --gate gate-a 2>&1); status=$?
    expect_code 1 "$status" "a worker may not $n"
    assert_contains "$out" "leader's command" "and is told so"
  done
  ask "$home" close "$id" --gate gate-a >/dev/null 2>&1 || fail "close failed"
  # Eleven newer closed rows send the old one to the archive.
  n=0
  while [ "$n" -lt 11 ]; do
    n=$((n + 1))
    env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" add "filler-$n" "Filler $n" --kind ship --repo other >/dev/null || fail "add failed"
    env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" "done" "filler-$n" >/dev/null || fail "done failed"
  done
  assert_not_contains "$(cat "$home/data/backlog.md")" "Gate gate-a" "the closed row is archived"
  out=$(ask "$home" bring-back "$id" --gate gate-a 2>/dev/null) || fail "bring-back failed: $out"
  assert_equals gate-a-back "$out" "one new row"
  assert_contains "$(resolution_of "$home" gate-a-back)" "sample" "it keeps the project of the archived row"
  assert_contains "$(resolution_of "$home" gate-a-back)" "Gate gate-a" "and its title"
  # As a run cut between the hold and its event would leave it.
  grep -v '"event":"brought_back"' "$home/state/ask-records/$id.events" > "$home/events"
  cat "$home/events" > "$home/state/ask-records/$id.events"
  assert_equals gate-a-back "$(ask "$home" bring-back "$id" --gate gate-a 2>/dev/null)" "the row already made is found again"
  assert_not_contains "$(cat "$home/data/backlog.md")" "gate-a-back2" "and no second one is filed"

  out=$(open_start_card "$home" E1 work-a) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'E1=yes\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  printf 'window=w\n' > "$home/state/work-a.meta"
  out=$(ask "$home" bring-back "$id" --gate work-a 2>&1) || fail "bring-back failed: $out"
  assert_contains "$out" "a worker already runs work-a" "a running worker is named"
  pass "close and bring-back: leader only, a choice that waits, and brought-back rows"
}

test_non_ascii_proof_labels_and_unfilled_blanks() {
  local home out status proof
  home=$(make_home blanks)
  hold "$home" gate-a
  proof="$home/proof.txt"
  printf 'measured\n' > "$proof"
  out=$(printf 'Y1 | q | a* -- x | z -- y\n' | compare_open "$home" --title "Label" --short s --proof "Größe=$proof" 2>&1) || fail "open failed: $out"
  jq -e --arg p "$proof" '.card.proof == [{label: "Größe", path: $p}]' "$(record_of "$home" "$(id_of "$out")")" >/dev/null \
    || fail "a label with a non-ASCII letter is split at the right place"
  for out in 'W1 | <the question> | a*' 'W1 | q | <choice>* | b'; do
    printf '%s\n' "$out" | ask "$home" open --title "Blank" >/dev/null 2>&1; status=$?
    expect_code 1 "$status" "refused: $out"
  done
  printf 'W1 | q | a*\n' | ask "$home" open --title "Blank" --short '<at most 64 characters>' >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "a blank --short is refused"
  printf 'W1 | q | a*\n' | ask "$home" open --title "Blank" --why '<why now, at most 80>' >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "a blank --why is refused"
  ask "$home" skip gate-a --reason '<why no card>' >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "a blank skip reason is refused"
  assert_equals 1 "$(records_in "$home")" "no blank card was written"
  pass "open and skip: a printed command's blanks must be filled in, and any label splits right"
}

fm_test_run \
  test_open_writes_a_record_and_prints_the_linkage_line \
  test_two_card_gate_closes_once_after_a_partial_reply_and_later_keeps_its_gate_held \
  test_tampering_with_the_record_is_reported_by_check \
  test_a_key_collision_is_refused_unless_the_new_ask_revises_it \
  test_a_key_that_matches_no_open_card_makes_answered_fail \
  test_a_gate_that_is_not_an_open_captain_call_is_refused \
  test_a_worker_needs_the_captain_driven_mark \
  test_a_reply_never_closes_a_gate_that_was_re_held_since_the_ask \
  test_withdraw_show_and_list \
  test_resolve_marks_stale_and_closed_elsewhere_cards \
  test_expired_ungated_cards_and_unsupported_records \
  test_all_homes_lists_a_registered_secondmate_home \
  test_a_card_object_is_added_only_by_card_options_and_its_limits_are_checked \
  test_one_answer_closes_the_duplicate_rows_and_a_retry_finishes_a_failed_close \
  test_a_card_record_adds_later_and_needs_one_go_choice_for_work \
  test_choices_only_and_still_open_leave_the_answer_for_the_leader \
  test_a_new_card_replaces_the_answered_older_one \
  test_close_finishes_an_answer_that_waited \
  test_bring_back_undoes_a_wrong_close \
  test_a_held_call_without_a_stamp_is_listed_once \
  test_missing_says_why_each_held_call_needs_a_card \
  test_free_keys_and_many_records \
  test_words_beside_the_go_choice_leave_work_held \
  test_later_in_any_case_and_an_empty_value \
  test_two_answers_at_once_never_start_work_past_a_note \
  test_an_answer_waits_for_the_answers_lock \
  test_a_task_covered_by_also_takes_no_second_card \
  test_a_call_re_held_with_another_question_is_left_to_the_leader \
  test_a_plain_card_never_settles_a_call_held_again_for_another_reason \
  test_a_duplicate_row_that_cannot_be_read_stops_the_gate \
  test_a_duplicate_released_and_re_held_is_skipped \
  test_a_row_closed_with_an_earlier_answer_is_named \
  test_the_same_go_after_no_start_says_it_stays_held \
  test_a_call_whose_record_cannot_be_decoded_has_no_identity \
  test_no_start_holds_until_the_answer_or_the_date_changes \
  test_withdrawing_a_new_card_gives_the_waiting_answer_back \
  test_a_new_card_replaces_every_question_of_the_old_one_on_that_call \
  test_a_leader_only_close_a_wait_choice_and_brought_back_rows \
  test_non_ascii_proof_labels_and_unfilled_blanks
