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

# A piece of work (a row that is not kind captain) held for the captain.
hold_work() {  # <home> <task>
  env_of "$1" "$ROOT/bin/fm-tasks-axi.sh" add "$2" "Work $2" --kind ship --repo sample >/dev/null
  env_of "$1" "$ROOT/bin/fm-captain-hold.sh" hold "$2" --reason "start $2 or not" >/dev/null
}

resolution_of() {  # <home> <task>: the whole row text
  (cd "$1" && tasks-axi show "$2" --full 2>&1)
}

records_in() {  # <home>
  find "$1/state/ask-records" -name 'ask-*.json' 2>/dev/null | wc -l | tr -d ' '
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

test_a_card_object_is_added_only_by_card_options_and_its_limits_are_checked() {
  local home out id file status long proof
  home=$(make_home card)
  hold "$home" gate-a
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "Plain" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  jq -e '(has("card") | not) and (.cards[0].gate | keys) == ["identity", "mode", "task"] and (.cards[0].options | length) == 2' \
    "$(record_of "$home" "$id")" >/dev/null || fail "a record written without the new options is unchanged"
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
  assert_contains "$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --form live 2>&1)" "needs the card guide (F11)" "the later kinds say which slice they need"
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --fact 1 --fact 2 --fact 3 --fact 4 --fact 5 --fact 6 --fact 7 2>&1); status=$?
  expect_code 1 "$status" "a seventh fact is refused"
  printf '{"changed":["advice"]}\n' > "$home/card.json"
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Refused" --card-file "$home/card.json" 2>&1); status=$?
  expect_code 1 "$status" "a field code fills is refused in the file"
  assert_contains "$out" "code fills these" "and the refusal says so"
  assert_equals 1 "$(records_in "$home")" "no refused card wrote a record"

  printf '{"short":"Pick a store","why":"blocks the import","facts":["one","two"],"form":"returned","rank":1,"drawing":{"type":"dots"}}\n' > "$home/card.json"
  out=$(printf 'Y1 | q | a* | b\n' | FM_CAPTAIN_ASK_NOW=2026-02-03T04:05:06Z ask "$home" open --title "From file" \
    --card-file "$home/card.json" --old --checked --proof "Measured=$proof" --gate Y1=gate-a 2>&1) || fail "open from a file failed: $out"
  file=$(record_of "$home" "$(id_of "$out")")
  jq -e --arg p "$proof" '.card.form == "decision" and .card.back == true and .card.old == true
    and .card.checked_at == "2026-02-03T04:05:06Z" and .card.covers == ["gate-a"]
    and (.card.since | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and .card.drawing.type == "dots"
    and .card.proof == [{label: "Measured", path: $p}]' "$file" >/dev/null || fail "code fills since, checked_at and covers: $(jq -c .card "$file")"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  out=$(printf 'X1 | q | a* | b\n' | FM_CAPTAIN_ASK_NOW=2026-02-03T04:05:06Z ask "$home" open --title "From options" \
    --short "Pick a store" --why "blocks the import" --fact one --fact two --form returned --rank 1 --old --checked \
    --proof "Measured=$proof" --gate X1=gate-a 2>&1) || fail "open from options failed: $out"
  assert_equals "$(jq -S -c '.card | del(.drawing)' "$file")" "$(jq -S -c '.card' "$(record_of "$home" "$(id_of "$out")")")" \
    "a card file and the matching options give the same object"
  pass "open: card options add the card object within its limits, and a record without them is unchanged"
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
  jq -e '.cards[0].gate.also == [{task: "dup-a", identity: .cards[0].gate.also[0].identity, mode: "done"}]' \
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
  out=$(printf 'Z1 | q | a*\n' | ask "$home" open --title "Bad" --short s --gate Z1=work-row 2>&1); status=$?
  expect_code 1 "$status" "work without a go choice is refused"
  assert_contains "$out" "say which choice starts the work: --go Z1=<choice>" "the refusal names the option"
  out=$(printf 'Z1 | q | a* | b\nZ2 | r | c* | d\n' | ask "$home" open --title "Bad" --short s --form work \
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

  out=$(printf 'Z1 | q | not now | b\nE1 | start? | yes* | no\n' | ask "$home" open --title "Good" --form work \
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
  out=$(printf 'Z1 | q | a* | b\n' | ask "$home" open --title "First" --short "First" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
  old=$(id_of "$out")
  printf 'Z1=later\n' | ask "$home" answered >/dev/null 2>&1 || fail "later was not recorded"
  printf '{"at":"2026-01-01T00:00:00Z","event":"chat","seq":1,"who":"owner","text":"why"}\n' >> "$home/state/ask-records/$old.events"
  out=$(printf 'Z1 | q again | a* | b\n' | ask "$home" open --title "Second" --short "Second" --gate Z1=gate-a 2>&1) || fail "open failed: $out"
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
  out=$(printf 'Z1 | q | a* | b\nY1 | r | c*\nE1 | start? | yes* | no\nF1 | start? | yes* | no\n' | ask "$home" open --title "Waits" --form work \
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
  out=$(printf 'Y1 | q | a*\n' | ask "$home" open --title "Among many" --gate Y1=gate-a 2>&1) || fail "open with many records failed: $out"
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
  test_missing_says_why_each_held_call_needs_a_card \
  test_free_keys_and_many_records
