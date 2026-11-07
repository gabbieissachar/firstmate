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

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# The scratch home's own environment, with a pinned clock so ids are readable.
env_of() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$@"
}

ask() {  # <home> <args...>   (stdin passes through)
  local home=$1
  shift
  env_of "$home" "$ASK" "$@"
}

hold() {  # <home> <task> [reason]
  local home=$1 task=$2
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold "$task" --title "Gate $task" \
    --reason "${3:-the captain must decide $task}" --repo sample >/dev/null
}

task_state() {  # <home> <task>
  (cd "$1" && tasks-axi show "$2" 2>/dev/null) | sed -n 's/^ *state: *//p' | head -1
}

task_held() {  # <home> <task> -> yes|no
  (cd "$1" && tasks-axi show "$2" 2>/dev/null) | sed -n 's/^ *held: *//p' | head -1
}

record_of() {  # <home> <ask-id>
  printf '%s/state/ask-records/%s.json' "$1" "$2"
}

id_of() {  # <open output>: the id on the ASK_RECORD last line
  printf '%s\n' "$1" | tail -1 | awk '{print $3}'
}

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
  mode=$(stat -f '%Lp' "$home/state/ask-records" 2>/dev/null || stat -c '%a' "$home/state/ask-records")
  assert_equals 700 "$mode" "the records directory is private"
  mode=$(stat -f '%Lp' "$(record_of "$home" "$id")" 2>/dev/null || stat -c '%a' "$(record_of "$home" "$id")")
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
  hold "$home" gate-a "a different question on the same work"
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
  test_all_homes_lists_a_registered_secondmate_home
