#!/usr/bin/env bash
# Tests for the card guide of bin/fm-captain-ask.sh: the seven kinds, what each
# must hold, the fixed choices, earlier answers, pictures and the card as text.
# Every case runs in a scratch home built here; nothing reads or writes a real
# home's backlog, state or wake queue.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ASK="$ROOT/bin/fm-captain-ask.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-ask-card)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-ask-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-ask-helpers.sh"

# A home with one question and one piece of work, both held.
card_home() {  # <name>
  local home
  home=$(make_home "$1")
  hold "$home" ask-row
  hold_work "$home" work-row
  printf '%s\n' "$home"
}

# The template of one kind with a short word in every blank. Writes
# <home>/<form>.line and <home>/<form>.json.
filled() {  # <home> <form>
  local home=$1 form=$2 out
  out=$(ask "$home" template "$form") || fail "template $form failed"
  printf '%s\n' "$out" | sed -n '1p' \
    | sed -e 's/<the question, up to 400>/Which one?/' -e 's/<choice>/one/' -e 's/<another choice>/two/' \
          -e 's/<up to 200>/a note/g' > "$home/$form.line"
  printf '%s\n' "$out" | sed -n '2p' | jq -c '
    def name: if . == "<choice>" then "one" elif . == "<another choice>" then "two" else . end;
    def fill:
      if type == "string" then
        (if . == "<up to 25 words>" then "Take the first one."
         elif . == "<low, medium or high>" then "low"
         elif . == "<high, medium or low>" then "high"
         elif . == "<task id>" then "worker-task"
         elif startswith("<up to") then "words"
         else . end)
      elif type == "array" then map(fill)
      elif type == "object" then with_entries(.key |= name | .value |= fill)
      else . end;
    # One word in every blank would name each quality of a table twice.
    fill | if .q then .q[] |= (if .trade then .trade |= [to_entries[] | "\(.value)\(.key)"] else . end) else . end' \
    > "$home/$form.json" || fail "template $form is not JSON"
}

# The options each kind needs beside its card line and file.
kind_args() {  # <form>
  case "$1" in
    decision|compare|settled) echo "--gate B1=ask-row" ;;
    words) echo "--gate B1=ask-row --checked" ;;
    work) echo "--gate B1=work-row --go B1=one" ;;
    live|you) echo "--gate B1=work-row" ;;
  esac
}

# `open` of one filled template, the file changed by a jq filter.
open_kind() {  # <home> <form> <jq filter> [<open args>...]
  local home=$1 form=$2 filter=$3
  shift 3
  jq -c "$filter" "$home/$form.json" > "$home/changed.json" || fail "bad filter $filter"
  # shellcheck disable=SC2046 # one word per option
  ask "$home" open --title "Which one?" --form "$form" --card-file "$home/changed.json" $(kind_args "$form") "$@" \
    < "$home/$form.line" 2>&1
}

refused() {  # <home> <form> <jq filter> <expected words> [<open args>...]
  local home=$1 form=$2 filter=$3 expected=$4 out status
  shift 4
  out=$(open_kind "$home" "$form" "$filter" "$@"); status=$?
  expect_code 1 "$status" "$form refused for $filter: $out"
  assert_contains "$out" "$expected" "$form says why for $filter"
}

test_the_guide_and_every_template() {
  local home out form last
  home=$(card_home guide)
  out=$(ask "$home" guide) || fail "guide failed"
  assert_contains "$out" "# Writing a card" "the guide is printed"
  assert_not_contains "$out" "name: card-guide" "without its front matter"
  [ "$(printf '%s\n' "$out" | wc -l)" -le 60 ] || fail "the guide is longer than a page"
  for form in decision compare work settled words live you; do
    filled "$home" "$form"
    out=$(open_kind "$home" "$form" . --dry-run) || fail "the filled $form template is refused: $out"
    last=$(printf '%s\n' "$out" | grep -v '^fm-captain-ask:' | tail -n 1)
    case "$form" in
      decision|compare|settled) assert_equals "Closes the call" "$last" "$form says what an answer does" ;;
      work) assert_equals "Starts the work" "$last" "$form says what an answer does" ;;
      *) assert_equals "Waits for you" "$last" "$form says what an answer does" ;;
    esac
    assert_contains "$out" "Which one?" "$form shows the question"
    assert_not_contains "$out" "ASK_RECORD" "a dry run records nothing"
  done
  assert_equals 0 "$(records_in "$home")" "no dry run wrote a record"
  out=$(printf 'B1 | q\n' | ask "$home" open --title "Unfilled" --form you --gate B1=work-row --short '<up to 64>' 2>&1) \
    && fail "an unfilled blank is refused"
  assert_contains "$out" "fm-captain-ask.sh guide" "and the refusal names the guide"
  pass "guide and template: every kind's template, filled with short words, passes"
}

test_each_kind_is_refused_for_what_it_lacks() {
  local home form out long
  home=$(card_home lacks)
  for form in decision compare work settled words live you; do filled "$home" "$form"; done

  refused "$home" decision 'del(.short)' "a card needs short"
  refused "$home" decision 'del(.why)' "a card needs why"
  refused "$home" decision 'del(.advice)' "needs advice"
  refused "$home" decision 'del(.serious)' "needs serious"
  refused "$home" decision 'del(.notice)' "needs notice"
  refused "$home" decision 'del(.q.B1.choices.one.gets)' "needs gets and gives, or a picture"
  refused "$home" decision '.q.B1.choices.one.wait = true' "has no field wait"
  refused "$home" decision '.nope = 1' "a card has no field nope"
  refused "$home" decision '.changed = ["advice"]' "code fills these"
  refused "$home" decision '.advice = ([range(26) | "w"] | join(" "))' "at most 25 words"
  refused "$home" decision '.q.B1.trade = ["Cost", "Speed"]' "high must be good"
  refused "$home" decision '.q.B1.trade = ["Speed"]' "needs 2 to 5 qualities"
  refused "$home" decision '.q.B1.choices.one.levels = ["high"]' "one level and a few words"
  refused "$home" decision '.q.B1.choices.one.levels = ["high", "huge"]' "must be low, medium or high"
  refused "$home" decision '.q.B1.choices.two.levels = ["high", "high"]' "does not tell the choices apart"
  refused "$home" decision '.q.B1.choices.three = {gets: "g"}' "which is no choice of that card"
  refused "$home" decision '.q.B1.choices.later = {gets: "g"}' "which is no choice of that card"
  refused "$home" decision '.q.Z9 = {}' "which is no card of this record"
  refused "$home" decision '.q.B1.choices.one.now = true' "only one choice of B1 can be marked now"
  refused "$home" decision '.drawing = [{type: "dots"}]' "a card has one drawing"
  refused "$home" decision '.drawing = {type: "dots", total: 90, on: 1}' "from 0 to 60"

  printf 'B1 | q | one\n' > "$home/decision.line"
  refused "$home" decision 'del(.q.B1.choices.two)' "takes 2 to 7 choices"
  printf 'B1 | q | one | two\nB2 | r | one | two\n' > "$home/decision.line"
  refused "$home" decision . "asks one question: use --form compare" --gate B2=ask-row

  printf 'B1 | q | one* | two\n' > "$home/compare.line"
  refused "$home" compare 'del(.q)' "needs gets and gives, or a picture"
  refused "$home" compare 'del(.advice)' "needs advice"

  refused "$home" work 'del(.work.builds)' "a work card needs work.builds"
  refused "$home" work 'del(.advice)' "a recommended go needs advice"
  out=$(jq -c . "$home/work.json" > "$home/changed.json"; ask "$home" open --title "q" --form work \
    --card-file "$home/changed.json" --gate B1=work-row < "$home/work.line" 2>&1) && fail "work without a go is refused"
  assert_contains "$out" "say which choice starts the work" "and says which option is missing"
  out=$(ask "$home" open --title "q" --form work --card-file "$home/changed.json" --gate B1=ask-row \
    < "$home/work.line" 2>&1) && fail "work on a question is refused"
  assert_contains "$out" "starts a piece of work" "and says why"
  filled "$home" decision
  out=$(ask "$home" open --title "q" --form decision --card-file "$home/decision.json" --gate B1=work-row \
    < "$home/decision.line" 2>&1) && fail "a decision on a piece of work is refused"
  assert_contains "$out" "work-row is a piece of work: use --form work" "and names the right kind"

  refused "$home" settled 'del(.q)' "needs because"
  refused "$home" settled . "--go is not used on a settled card" --go "B1=close it"
  out=$(ask "$home" open --title "q" --form settled --card-file "$home/settled.json" --gate B1=work-row \
    < "$home/settled.line" 2>&1) && fail "settled on work is refused"
  assert_contains "$out" "is a piece of work" "and says why"
  out=$(ask "$home" open --title "q" --form settled --card-file "$home/settled.json" \
    < "$home/settled.line" 2>&1) && fail "settled without a gate is refused"
  assert_contains "$out" "needs --gate on every key" "and says why"
  printf 'B1 | Which one? | yes\n' > "$home/settled.line"
  refused "$home" settled . "the choices of this kind are fixed"
  printf '%s\n' 'B1 | q' 'B2 | q' 'B3 | q' 'B4 | q' 'B5 | q' 'B6 | q' 'B7 | q' > "$home/settled.line"
  refused "$home" settled 'del(.q)' "at most 6 keys"

  out=$(jq -c . "$home/words.json" > "$home/changed.json"; ask "$home" open --title "q" --form words \
    --card-file "$home/changed.json" --gate B1=ask-row < "$home/words.line" 2>&1) && fail "words without --checked is refused"
  assert_contains "$out" "a words card needs --checked" "and says so"
  refused "$home" words 'del(.message.to)' "a words card needs message.to"
  refused "$home" words . "needs the steps of a message, F12"

  refused "$home" live 'del(.live.task)' "a live card needs live.task"
  refused "$home" live '.live.task = "not a task"' "must be a task id"
  refused "$home" live . "--go is not used on a live card" --go "B1=drop it"
  refused "$home" you 'del(.steps)' "needs steps"
  refused "$home" you 'del(.check)' "a you card needs check"

  assert_equals 0 "$(records_in "$home")" "no refused card wrote a record"

  long=$(open_kind "$home" work 'del(.folds)') || fail "work without fits opens: $long"
  assert_contains "$long" "warning: no folds.fits" "a missing fits is a warning, never a refusal"
  pass "open: each kind is refused for what it lacks, with the fix, and nothing is written"
}

test_code_writes_the_fixed_choices_and_the_waiting_ones_wait() {
  local home out id later
  home=$(card_home fixed)
  hold_work "$home" you-row
  hold_work "$home" stuck-row
  later='{"value":"later","note":"Not now","recommended":false}'

  filled "$home" settled
  out=$(open_kind "$home" settled .) || fail "settled: $out"
  id=$(id_of "$out")
  assert_equals "[{\"value\":\"close it\",\"note\":\"\",\"recommended\":false},{\"value\":\"still-open\",\"note\":\"\",\"recommended\":false,\"wait\":true},$later]" \
    "$(jq -c '.cards[0].options' "$(record_of "$home" "$id")")" "the choices of a settled card"
  out=$(printf 'B1=still-open\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate ask-row: waiting on the leader (still-open on B1)" "still-open keeps the call"
  out=$(printf 'B1=close it\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate ask-row: closed" "close it closes the row"

  filled "$home" live
  out=$(open_kind "$home" live .) || fail "live: $out"
  id=$(id_of "$out")
  assert_equals "[{\"value\":\"drop it\",\"note\":\"\",\"recommended\":false,\"wait\":true},$later]" \
    "$(jq -c '.cards[0].options' "$(record_of "$home" "$id")")" "the one choice of a live card"
  out=$(printf 'B1=drop it\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: waiting on the leader (drop it on B1)" "drop it waits"
  out=$(ask "$home" close "$id" --gate work-row --go 2>&1) && fail "a live card never starts work"
  ask "$home" close "$id" --gate work-row --no-start >/dev/null 2>&1 || fail "close --no-start failed"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"

  filled "$home" you
  # B1 stays taken: the live card above can still take another answer.
  printf 'E1 | Do this thing\n' > "$home/you.line"
  out=$(jq -c . "$home/you.json" > "$home/changed.json"; ask "$home" open --title "Do it" --form you \
    --card-file "$home/changed.json" --gate E1=you-row < "$home/you.line" 2>&1) || fail "you: $out"
  id=$(id_of "$out")
  assert_equals "[{\"value\":\"done\",\"note\":\"\",\"recommended\":false,\"wait\":true,\"go\":true},{\"value\":\"I am stuck\",\"note\":\"\",\"recommended\":false,\"wait\":true},$later]" \
    "$(jq -c '.cards[0].options' "$(record_of "$home" "$id")")" "the choices of a you card on work"
  out=$(printf 'E1=done\n' | ask "$home" answered --choices-only 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate you-row: waiting on the leader (done on E1)" "done waits for the leader's check"
  assert_equals yes "$(task_held "$home" you-row)" "and starts nothing yet"
  out=$(ask "$home" close "$id" --gate you-row --go 2>&1) || fail "close --go failed: $out"
  assert_equals no "$(task_held "$home" you-row)" "the leader's close --go starts the work"

  printf 'C1 | Do the other thing\n' > "$home/you.line"
  out=$(ask "$home" open --title "Do more" --form you --card-file "$home/changed.json" --gate C1=stuck-row \
    < "$home/you.line" 2>&1) || fail "you: $out"
  id=$(id_of "$out")
  printf 'C1=I am stuck\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  out=$(ask "$home" close "$id" --gate stuck-row --no-start 2>&1) && fail "a stuck captain's card is not closed"
  assert_contains "$out" "help, then open the next version" "and says what to do"
  assert_equals yes "$(task_held "$home" stuck-row)" "the work stays held"
  pass "fixed kinds: code writes their choices, and a waiting one never closes a call"
}

test_only_code_writes_its_choices_and_shapes_conn_can_draw() {
  local home out id
  home=$(card_home reserved)
  hold "$home" other-row
  filled "$home" decision
  printf 'B1 | Which one? | one | send it for me*\n' > "$home/decision.line"
  refused "$home" decision 'del(.q)' "is a choice only code writes"
  printf 'B1 | Which one? | Done | two\n' > "$home/decision.line"
  refused "$home" decision 'del(.q)' "is a choice only code writes"
  printf 'B1 | Which one? | one | two | later*\n' > "$home/decision.line"
  refused "$home" decision . "which answers nothing"
  filled "$home" decision

  refused "$home" decision 'del(.q.B1.trade)' "has levels but no trade"
  refused "$home" decision '.q.B1.trade = ["Speed", "speed "]' "names one quality twice"
  refused "$home" decision '.drawing = {type: "dots", total: 10, on: 50}' "more than its total"
  refused "$home" decision '.drawing = {type: 5}' "type must be dots, bars or picture"
  refused "$home" decision '.asked = {words: "w", at: "2026-99-99"}' "must be a YYYY-MM-DD date"
  refused "$home" decision '.short = ([range(65) | "\u1ed9"] | join(""))' "must be 1 to 64 characters"
  out=$(LC_ALL=C open_kind "$home" decision '.short = ([range(64) | "\u1ed9"] | join(""))' --dry-run) \
    || fail "64 characters of any script fit: $out"
  refused "$home" decision . "--expires must be" --dry-run --expires never
  filled "$home" words
  refused "$home" words '.message.link = "javascript:alert(1)"' "must be an https:// address" --dry-run

  out=$(ask "$home" open --title "q" --form decision --card-file "$home/decision.json" --gate B1=ask-row \
    --also B1=work-row < "$home/decision.line" 2>&1) && fail "a decision whose duplicate is work is refused"
  assert_contains "$out" "work-row is a piece of work" "and names the piece of work"

  printf 'B1 | q | v1.2 | say "new"\n' > "$home/compare.line"
  printf '%s\n' '{"short":"s","why":"w","q":{"B1":{"choices":{"v1.2":{"gets":"g","gives":"h"},"say \"new\"":{"gets":"g","gives":"h"}}}}}' \
    > "$home/compare.json"
  out=$(open_kind "$home" compare . --dry-run) || fail "a choice with quotes or a dot keys its row: $out"
  assert_contains "$out" 'say "new"' "and is shown"

  printf 'D1 | What now?\n' | ask "$home" open --title "Free" --gate D1=other-row >/dev/null 2>&1 || fail "open failed"
  id=$(ask "$home" list --json | jq -r 'map(select(.title == "Free")) | .[0].id')
  printf 'D1=I am stuck\n' | ask "$home" answered --choices-only >/dev/null 2>&1 || fail "answered failed"
  out=$(ask "$home" close "$id" --gate other-row 2>&1) || fail "the leader closes words of its own: $out"
  pass "open: code's choices stay code's, and a shape Conn cannot draw is refused"
}

test_a_fixed_kind_waits_for_any_other_words() {
  local home out
  home=$(card_home words-back)
  hold_work "$home" you-row
  filled "$home" settled
  out=$(open_kind "$home" settled .) || fail "settled: $out"
  out=$(printf 'B1=no, it still fails\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate ask-row: waiting on the leader (free text on B1)" "other words never close a settled call"
  assert_equals yes "$(task_held "$home" ask-row)" "and the call stays held"
  out=$(printf 'B1=Close It.\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate ask-row: closed" "the fixed choice is read in any case"

  filled "$home" you
  printf 'E1 | Do this thing\n' > "$home/you.line"
  out=$(jq -c . "$home/you.json" > "$home/changed.json"; ask "$home" open --title "Do it" --form you \
    --card-file "$home/changed.json" --gate E1=you-row < "$home/you.line" 2>&1) || fail "you: $out"
  out=$(printf 'E1=I am stuck, the page is gone\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate you-row: waiting on the leader (free text on E1)" "a stuck captain closes nothing"
  out=$(printf 'E1=Done\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  assert_contains "$out" "gate you-row: waiting on the leader (done on E1)" "Done is done, and waits"
  assert_equals yes "$(task_held "$home" you-row)" "the work stays held"
  pass "answered: on a fixed kind, words that are no choice wait for the leader"
}

test_pictures_are_kept_beside_the_record() {
  local home out id file kept status
  home=$(card_home pictures)
  filled "$home" decision
  printf '\211PNG\r\n\032\nsample' > "$home/a.png"
  printf '\377\330\377sample' > "$home/b.jpg"
  out=$(open_kind "$home" decision ".q.B1.choices.one.picture = \"$home/a.png\" | .drawing = {type: \"picture\", path: \"$home/b.jpg\"}") \
    || fail "open with pictures failed: $out"
  id=$(id_of "$out")
  file=$(record_of "$home" "$id")
  command rm -f "$home/a.png" "$home/b.jpg"
  kept=$(jq -r '.card.drawing.path' "$file")
  assert_equals "$home/state/ask-records/$id.files/1.jpg" "$kept" "the record names the copy"
  assert_equals "$home/state/ask-records/$id.files/2.png" "$(jq -r '.card.q.B1.choices.one.picture' "$file")" "both of them"
  [ -f "$kept" ] || fail "the copy is gone with its source"
  # shellcheck disable=SC2012 # the mode column of one known name
  assert_equals "-rw-------" "$(ls -l "$kept" | cut -c1-10)" "the copy is private"
  # shellcheck disable=SC2012
  assert_equals "drwx------" "$(ls -ld "${kept%/*}" | cut -c1-10)" "and so is its folder"
  assert_contains "$(ask "$home" show "$id" --card)" "Drawing: picture $kept" "the card text names it"
  assert_equals "$id" "$(ask "$home" list --json | jq -r '.[].id')" "the folder is not read as a record"
  ask "$home" withdraw "$id" --reason "next case" >/dev/null

  printf 'plain text' > "$home/text.png"
  refused "$home" decision ".q.B1.choices.one.picture = \"$home/text.png\"" "neither a PNG nor a JPEG"
  printf '\211PNG\r\n\032\n' > "$home/real.png"
  ln -s "$home/real.png" "$home/link.png"
  refused "$home" decision ".q.B1.choices.one.picture = \"$home/link.png\"" "is not a regular file"
  { printf '\211PNG\r\n\032\n'; head -c 5242880 /dev/zero; } > "$home/big.png"
  refused "$home" decision ".q.B1.choices.one.picture = \"$home/big.png\"" "larger than 5 MB"
  assert_equals 1 "$(records_in "$home")" "a refused picture writes nothing"
  out=$(find "$home/state/ask-records" -type d -name '*.files' | wc -l | tr -d ' ')
  assert_equals 1 "$out" "and leaves no folder"
  pass "open: a picture is checked and copied before the record is written"
}

test_a_card_record_may_be_twice_as_large() {
  local home cards filter out n status
  home=$(card_home size)
  long() { printf '%*s' "$1" '' | tr ' ' x; }
  cards=''
  n=0
  while [ "$n" -lt 12 ]; do
    n=$((n + 1))
    cards="$cards""L$n | $(long 390) | a -- $(long 200) | b -- $(long 200) | c -- $(long 200) | d -- $(long 200)"$'\n'
  done
  jq -n -c --arg t "$(long 120)" '{why: "w", q: ([range(1; 13) | {("L\(.)"): {choices:
    ([ "a", "b", "c", "d" | {(.): {gets: $t, gives: $t}}] | add)}}] | add)}' > "$home/big.json"
  out=$(printf '%s' "$cards" | ask "$home" open --title "Large" --form compare --short s --card-file "$home/big.json" 2>&1) \
    || fail "a card record past 16 KB is taken: $(printf '%s' "$out" | tail -n 3)"
  [ "$(wc -c < "$(record_of "$home" "$(id_of "$out")")")" -gt 16384 ] || fail "the case is not past 16 KB"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  filter=$(jq -n -c --arg t "$(long 300)" '{fits: [range(8) | $t], wrong: [range(8) | $t], undo: [range(8) | $t], source: [range(8) | $t]}')
  jq -c --argjson f "$filter" '.folds = $f' "$home/big.json" > "$home/bigger.json"
  out=$(printf '%s' "$cards" | ask "$home" open --title "Larger" --form compare --short s --card-file "$home/bigger.json" 2>&1); status=$?
  expect_code 1 "$status" "a card record past 32 KB is refused"
  assert_contains "$out" "larger than 32 KB; its largest parts are" "and names them"
  assert_contains "$out" "card.q (" "largest first"
  out=$(printf '%s' "$cards" | ask "$home" open --title "Larger" --form compare --short s --card-file "$home/bigger.json" --dry-run 2>&1); status=$?
  expect_code 1 "$status" "a dry run refuses it too"
  assert_contains "$out" "larger than 32 KB" "for the same reason"
  pass "open: a record with a card may be 32 KB, and the refusal names its largest parts"
}

# A decision card on one task, its choices described.
open_store() {  # <home> <key> <task> <question> [<extra jq>] [<open args>...]
  local home=$1 key=$2 task=$3 question=$4 extra=${5:-.}
  shift 5
  jq -n -c --arg k "$key" '{short: "s", why: "w", advice: "Keep the first.",
    serious: {level: "low", words: "little"}, notice: "Nothing",
    q: {($k): {choices: {left: {gets: "g", gives: "h"}, right: {gets: "g", gives: "h"}}}}}' \
    | jq -c "$extra" > "$home/store.json"
  printf '%s | %s | left* | right\n' "$key" "$question" \
    | ask "$home" open --title "$question" --form decision --card-file "$home/store.json" --gate "$key=$task" "$@" 2>&1
}

test_an_answered_question_is_not_asked_again_without_a_reason() {
  local home out id new
  home=$(make_home before)
  hold "$home" store
  hold "$home" store-two
  hold "$home" store-old
  hold "$home" other
  out=$(open_store "$home" A1 store "Which store do we keep?" .) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'A1=right\nNote: the left one is slow\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  printf 'Keep the old one.\n' > "$home/words"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer store-old --decision-file "$home/words" >/dev/null || fail "answer failed"

  out=$(ask "$home" before store-two) || fail "before failed: $out"
  assert_contains "$out" "$id A1 " "the answer on the parent task is found"
  assert_contains "$out" "Which store do we keep? = right" "with question and answer"
  assert_contains "$out" "Their words: the left one is slow" "and the note"
  assert_not_contains "$out" "no card store-old" "a row outside the family is not"
  assert_contains "$(ask "$home" before store-old)" "no card store-old: Keep the old one." "an answer without a card is shown"
  hold "$home" store-new
  printf 'Not yet.\n' > "$home/words.txt"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer store-new --decision-file "$home/words.txt" --release >/dev/null \
    || fail "release failed"
  hold "$home" store-new "ask again"
  assert_contains "$(ask "$home" before store-new)" \
    "no card store-new (the row is held now, so these words may answer an earlier question): Not yet." \
    "a call held again shows the answer its own row holds"
  assert_not_contains "$(ask "$home" before store-two)" "no card store-new" "another call that is held again is not read"
  assert_equals right "$(ask "$home" before store --json | jq -r '.answers[0].value')" "as JSON too"
  assert_equals "" "$(ask "$home" before other)" "other work has none"

  out=$(open_store "$home" B1 store-two "Which store do we keep??" .) && fail "the same question is not asked again"
  assert_contains "$out" "B1 was answered on " "the refusal says when"
  assert_contains "$out" "right" "and what"
  out=$(open_store "$home" C1 other "Which store do we keep?" .) || fail "other work may ask the same words: $out"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null

  out=$(open_store "$home" B1 store-two "Which store do we keep?" . --again "B1=the price changed") \
    || fail "--again lets it through: $out"
  new=$(id_of "$out")
  jq -e --arg id "$id" '.card.earlier | length == 1 and .[0].ask == $id and .[0].key == "A1" and .[0].fit == "changes"
    and .[0].words == "the price changed" and .[0].value == "right"' "$(record_of "$home" "$new")" >/dev/null \
    || fail "code writes the earlier answer: $(jq -c .card.earlier "$(record_of "$home" "$new")")"
  assert_contains "$(ask "$home" show "$new" --card)" "Your earlier answer (changes)" "and the card shows it"
  ask "$home" withdraw "$new" --reason "next case" >/dev/null

  out=$(open_store "$home" D1 store-two "Where does it live?" .) || fail "another question opens: $out"
  assert_contains "$out" "also answered on this work: $id A1" "an earlier answer the card does not name is hinted"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  out=$(open_store "$home" E1 store-two "Where does it live?" \
    ".earlier = [{ask: \"$id\", key: \"A1\", fit: \"keeps\", words: \"same reason\"}]") || fail "open failed: $out"
  assert_not_contains "$out" "also answered" "a named answer is not hinted"
  assert_equals right "$(jq -r '.card.earlier[0].value' "$(record_of "$home" "$(id_of "$out")")")" "code fills the value"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  out=$(open_store "$home" F1 store-two "Where does it live?" \
    ".earlier = [{ask: \"$id\", key: \"Z9\", fit: \"keeps\", words: \"w\"}]") && fail "an answer that is not there is refused"
  assert_contains "$out" "has no recorded answer" "and says so"
  pass "before and open: an earlier answer is shown, filled in, and not asked again without a reason"
}

test_a_yes_on_one_piece_of_work_answers_no_other() {
  local home out id
  home=$(make_home parts)
  hold_work "$home" imp-part1
  hold_work "$home" imp-part2
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold imp-part2 --reason "start it after imp-part1 or not" >/dev/null \
    || fail "hold failed"
  out=$(printf 'P1 | Start this work? | start* | no\n' \
    | work_open "$home" --title "Part one" --short s --gate P1=imp-part1 --go P1=start 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'P1=start\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  out=$(printf 'P2 | Start this work? | start* | no\n' \
    | work_open "$home" --title "Part two" --short s --gate P2=imp-part2 --go P2=start 2>&1) \
    || fail "the sibling's question is asked: $out"
  assert_contains "$out" "also answered on this work: $id P1" "and the leader is told of the sibling's answer"
  assert_not_contains "$(ask "$home" show "$(id_of "$out")" --card)" "Your earlier answer" \
    "the card shows no answer that was never given for this work"
  pass "before and open: an answer on one piece of work does not stop the question for another"
}

test_a_record_with_a_card_of_the_wrong_shape_stops_no_command() {
  local home out id shape n=0
  for shape in '.card = "text"' '.card = ["a"]' '.card.form = 5' '.card.form = ["a"]'; do
    n=$((n + 1))
    home=$(make_home "shape$n")
    hold "$home" store-two
    out=$(open_store "$home" A1 store-two "Which store do we keep?" .) || fail "open failed: $out"
    id=$(id_of "$out")
    jq -c "$shape" "$(record_of "$home" "$id")" > "$home/bad.json" || fail "jq failed"
    cp "$home/bad.json" "$(record_of "$home" "$id")"
    ask "$home" list >/dev/null 2>"$home/err" || fail "list failed on $shape: $(cat "$home/err")"
    assert_not_contains "$(cat "$home/err")" "jq: error" "list reads $shape"
    ask "$home" missing >/dev/null 2>"$home/err" || fail "missing failed on $shape: $(cat "$home/err")"
    ask "$home" before store-two >/dev/null 2>"$home/err" || fail "before failed on $shape: $(cat "$home/err")"
    printf 'A1=left\n' | ask "$home" answered >/dev/null 2>"$home/err" || fail "answered failed on $shape: $(cat "$home/err")"
  done
  pass "list, missing, before and answered: a card of the wrong shape stops none"
}

test_what_counts_as_answered() {
  local home out id new reason
  home=$(make_home counts)
  hold "$home" store
  hold "$home" store-two
  hold_work "$home" importer
  hold "$home" shop

  # Taken back: the answer was wrong, so the question is asked again.
  out=$(open_store "$home" A1 store "Which store do we keep?" .) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'A1=right\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  reason=$(printf '\341\273\231%.0s' $(seq 1 150))
  out=$(open_store "$home" B1 store-two "Which store do we keep?" . --again "B1=<reason>") && fail "a blank is no reason"
  assert_contains "$out" "--again B1 needs a reason" "and says so"
  out=$(open_store "$home" B1 store-two "Which store do we keep?" . --again "B1=   ") && fail "spaces are no reason"
  out=$(LC_ALL=C open_store "$home" B1 store-two "Which store do we keep?" \
    ".earlier = [{ask: \"$id\", key: \"A1\", fit: \"keeps\", words: \"w\"}]" --again "B1=$reason") \
    || fail "a long reason in any script is taken: $out"
  jq -e --arg r "$reason" '.card.earlier == [.card.earlier[0]] and .card.earlier[0].fit == "changes"
    and .card.earlier[0].words == $r' "$(record_of "$home" "$(id_of "$out")")" >/dev/null \
    || fail "the reason is shown on the named answer"
  ask "$home" withdraw "$(id_of "$out")" --reason "next case" >/dev/null
  new=$(ask "$home" bring-back "$id" --gate store 2>/dev/null) || fail "bring-back failed"
  assert_not_contains "$(ask "$home" before "$new" 2>/dev/null)" "= right" "a taken-back answer is not shown"
  out=$(open_store "$home" C1 "$new" "Which store do we keep?" .) || fail "and its question opens again: $out"

  # Left held with --no-start: the captain did answer.
  printf 'S1 | Start the importer? | start* | no\n' \
    | work_open "$home" --title "Start the importer?" --short s --gate S1=importer --go S1=start >/dev/null 2>&1 \
    || fail "open failed"
  id=$(ask "$home" list --json | jq -r 'map(select(.title == "Start the importer?")) | .[0].id')
  printf 'S1=no\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  ask "$home" close "$id" --gate importer --no-start >/dev/null 2>&1 || fail "close --no-start failed"
  out=$(printf 'S2 | Start the importer? | start* | no\n' \
    | work_open "$home" --title "Again" --short s --gate S2=importer --go S2=start 2>&1) \
    && fail "a no is an answer"
  assert_contains "$out" "S2 was answered on" "and is not asked again without a reason"
  assert_contains "$out" "$id S1, task importer" "naming the card and the task"

  # The same words in another script.
  out=$(open_store "$home" V1 shop "$(printf '\304\220\303\263ng c\341\273\255a h\303\240ng?')" .) || fail "open failed: $out"
  printf 'V1=left\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  hold "$home" shop-two
  out=$(open_store "$home" W1 shop-two "$(printf '\304\221\303\263ng C\341\273\254A h\303\240ng')" .) \
    && fail "the same words in capitals are the same question"
  assert_contains "$out" "W1 was answered on" "and are refused"
  pass "open: taken back asks again, --no-start stays answered, and case never hides a repeat"
}

test_before_shows_a_call_answered_by_hand_in_full() {
  local home out expected
  home=$(make_home by-hand)
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" add rollout "Roll it out" --kind ship --repo sample \
    --body 'Build the sample rollout.' >/dev/null || fail "add failed"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold rollout --reason "go or not" >/dev/null || fail "hold failed"
  filled "$home" live
  out=$(jq -c . "$home/live.json" > "$home/changed.json"; ask "$home" open --title "Live" --form live \
    --card-file "$home/changed.json" --gate B1=rollout < "$home/live.line" 2>&1) || fail "live: $out"
  expected=$(printf 'Yes, start.\n\nBut not before Friday.')
  printf '%s\n' "$expected" > "$home/words"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer rollout --decision-file "$home/words" --release >/dev/null \
    || fail "answer failed"
  assert_equals "$expected" "$(env_of "$home" "$ROOT/bin/fm-captain-hold.sh" resolution rollout)" \
    "resolution prints the words and nothing after them"
  out=$(ask "$home" before rollout) || fail "before failed: $out"
  assert_contains "$out" "no card rollout: Yes, start. But not before Friday." "a card with no answer hides nothing"
  assert_not_contains "$out" "Build the sample rollout" "and the task's own text is not the captain's"
  pass "before: a call answered by hand is shown with all of the captain's words"
}

# The captain's own words on a held row, which stays open.
release_with() {  # <home> <task> <words>
  printf '%s\n' "$3" > "$1/words"
  env_of "$1" "$ROOT/bin/fm-captain-hold.sh" answer "$2" --decision-file "$1/words" --release >/dev/null \
    || fail "release of $2 failed"
}

add_row() {  # <home> <task> <kind> <notes>
  env_of "$1" "$ROOT/bin/fm-tasks-axi.sh" add "$2" "Row $2" --kind "$3" --repo sample --body "$4" >/dev/null \
    || fail "add of $2 failed"
}

# Hold a row that exists, keeping its title.
hold_row() {  # <home> <task> <reason>
  env_of "$1" "$ROOT/bin/fm-captain-hold.sh" hold "$2" --reason "$3" >/dev/null || fail "hold of $2 failed"
}

test_before_never_prints_a_rows_own_text_as_an_answer() {
  local home out row status
  home=$(make_home uncut)
  # The store drops a carriage return and the spaces of a blank line, so the
  # record's digest no longer says where the words end.
  for row in pump tap; do
    add_row "$home" "$row" captain 'Leader note: refuse, too dear.'
    hold_row "$home" "$row" "yes or no"
  done
  release_with "$home" pump $'Yes.\n  \nAfter May.'
  release_with "$home" tap $'Yes.\r\nAfter May.\r'
  for row in pump tap; do
    out=$(ask "$home" before "$row") || fail "before $row failed: $out"
    assert_equals "no card $row: (not readable: bin/fm-tasks-axi.sh show $row --full)" "$out" \
      "words that cannot be cut from the row are not printed"
    out=$(env_of "$home" "$ROOT/bin/fm-captain-hold.sh" resolution "$row"); status=$?
    expect_code 3 "$status" "resolution says it could not cut the words of $row"
    assert_contains "$out" "After May." "and still prints what it read, for the check of an interrupted close"
  done
  out=$(env_of "$home" "$ROOT/bin/fm-call-cards.sh" settled) || fail "settled failed: $out"
  assert_not_contains "$out" "Leader note" "settled puts no note in the captain's mouth"
  assert_contains "$out" "their answer: (not readable: bin/fm-tasks-axi.sh show pump --full)" "and says so"

  # A record with nothing after it is read back as it is.
  home=$(make_home at-the-end)
  printf '## In flight\n\n## Queued\n- [ ] typed - Red or blue (kind: captain) (since 2026-11-01) (hold: which) (hold-kind: captain)\n\n## Done\n' \
    > "$home/data/backlog.md"
  release_with "$home" typed 'Keep the red one.'
  out=$(env_of "$home" "$ROOT/bin/fm-captain-hold.sh" resolution typed); status=$?
  expect_code 0 "$status" "a record at the very end of a row is cut exactly"
  assert_equals 'Keep the red one.' "$out" "to the captain's words"
  pass "before and settled: a row's own notes are never printed as the captain's words"
}

test_before_shows_what_was_said_after_a_card_answered_the_row() {
  local home out id
  home=$(make_home newest)
  # Notes long enough that the listing cuts the row.
  add_row "$home" tank ship "$(printf 'A note. %.0s' $(seq 1 120))"
  hold_row "$home" tank "start the tank or not"
  out=$(printf 'S1 | Start the tank? | yes* | no\n' \
    | work_open "$home" --title "Start the tank?" --short s --gate S1=tank:release --go S1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'S1=yes\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  out=$(ask "$home" before tank) || fail "before failed: $out"
  assert_contains "$out" "$id S1 " "the card's answer is listed"
  assert_not_contains "$out" "no card tank" "and the card's own text on the row is not listed again"

  hold_row "$home" tank "and the paint"
  release_with "$home" tank 'No, use the old tank and only paint it.'
  hold_row "$home" tank "paint colour"
  out=$(ask "$home" before tank) || fail "before failed: $out"
  assert_contains "$out" "Start the tank? = yes" "the card's answer stays"
  assert_contains "$out" "No, use the old tank and only paint it." "and the newer, opposite words are not hidden"
  pass "before: a later answer on a row is shown beside the card that answered it once"
}

# A record that no longer reads prints no answer, so its row must.
test_before_shows_the_answer_when_its_card_record_cannot_be_read() {
  local home out id record events damage
  home=$(make_home damaged)
  hold "$home" tank "start the tank or not"
  out=$(printf 'B1 | Start the tank? | yes | no\n' | ask "$home" open --title "Start the tank?" --gate B1=tank 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'B1=no\n' | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  record=$(record_of "$home" "$id")
  events="$home/state/ask-records/$id.events"
  cp "$record" "$home/record" || fail "fixture: copy failed"
  cp "$events" "$home/events" || fail "fixture: copy failed"
  assert_not_contains "$(ask "$home" before tank)" "no card tank" "a record that reads prints the answer itself"

  for damage in cut schema events; do
    case "$damage" in
      cut) head -c 40 "$home/record" > "$record" ;;
      schema) jq -c '.schema = "fm-ask.v2"' "$home/record" > "$record" ;;
      events) rm -- "$events" ;;
    esac || fail "fixture: could not damage the record ($damage)"
    out=$(ask "$home" before tank 2>&1) || fail "before failed ($damage): $out"
    assert_contains "$out" "no card tank: Typed ask $id: " "the row shows the answer ($damage)"
    assert_contains "$out" "(Start the tank?) = no" "with what was answered ($damage)"
    cp "$home/record" "$record" || fail "fixture: restore failed"
    cp "$home/events" "$events" || fail "fixture: restore failed"
  done

  ask "$home" bring-back "$id" --gate tank >/dev/null 2>&1 || fail "bring-back failed"
  out=$(ask "$home" before tank 2>&1) || fail "before failed: $out"
  assert_not_contains "$out" "= no" "a taken-back answer is shown neither from its record nor from the row"
  pass "before: an answer whose card record cannot be read is shown from the row"
}

# A tank card on work, answered with <reply> on a row held for the captain.
tank_card() {  # <home> <reply>
  local home=$1 out
  out=$(printf 'S1 | Start the tank? | yes* | no\n' \
    | work_open "$home" --title "Start the tank?" --short s --gate S1=tank:release --go S1=yes 2>&1) || fail "open failed: $out"
  printf '%b\n' "$2" | ask "$home" answered >/dev/null 2>&1 || fail "answered failed"
  id_of "$out"
}

# The card line and the row line carry no order of their own, so the row's says
# when its words came after the card closed it, and only then.
test_before_says_a_rows_words_came_after_the_card_that_closed_it() {
  local home out id after held='the row is held now, so these words may answer an earlier question'
  home=$(make_home after-card)
  add_row "$home" tank ship 'Notes.'
  hold_row "$home" tank "start the tank or not"
  id=$(tank_card "$home" 'S1=yes') || exit 1
  after="said after $id closed this row"
  hold_row "$home" tank "and the paint"
  release_with "$home" tank 'No, never.'
  assert_contains "$(ask "$home" before tank)" "no card tank ($after): No, never." "the newer words say so"
  assert_equals "$id" "$(ask "$home" before tank --json | jq -r '.resolutions[0].said_after')" "as JSON too"
  hold_row "$home" tank "paint colour"
  assert_contains "$(ask "$home" before tank)" "no card tank ($after; $held): No, never." "also on a row held again"

  # The other way round: the words first, then a card that waits for the leader.
  home=$(make_home before-card)
  add_row "$home" tank ship 'Notes.'
  hold_row "$home" tank "start the tank or not"
  release_with "$home" tank 'No, never.'
  hold_row "$home" tank "start the tank after all"
  id=$(tank_card "$home" 'S1=yes\nwhen the paint is dry') || exit 1
  out=$(ask "$home" before tank) || fail "before failed: $out"
  assert_contains "$out" "Start the tank? = yes" "the newer card answer is listed"
  assert_contains "$out" "no card tank ($held): No, never." "and the older words claim no order"
  assert_equals null "$(ask "$home" before tank --json | jq -r '.resolutions[0].said_after')" "as JSON too"
  # Left held, the card counts the row as dealt with but wrote nothing on it.
  ask "$home" close "$id" --gate tank --no-start >/dev/null 2>&1 || fail "close --no-start failed"
  assert_contains "$(ask "$home" before tank)" "no card tank ($held): No, never." \
    "a close that wrote nothing puts no words after it"
  pass "before: a row's words are marked as said after a card only when that card had closed the row"
}

test_an_answer_from_before_a_new_hold_is_marked_as_such() {
  local home held='(the row is held now, so these words may answer an earlier question)'
  home=$(make_home held-again)
  hold "$home" pump "May we test the pump on the bench?"
  release_with "$home" pump 'Yes, go ahead.'
  assert_equals "no card pump: Yes, go ahead." "$(ask "$home" before pump)" "an answer on a row that is not held"
  assert_equals false "$(ask "$home" before pump --json | jq -r '.resolutions[0].held_now')" "as JSON too"
  hold "$home" pump "May we delete the customer database before the pump test?"
  assert_equals "no card pump $held: Yes, go ahead." "$(ask "$home" before pump)" \
    "an old yes is not shown as the answer to the new question"
  assert_equals true "$(ask "$home" before pump --json | jq -r '.resolutions[0].held_now')" "as JSON too"
  pass "before: an answer on a row held again says it may be to an earlier question"
}

test_before_lists_the_asked_tasks_own_answer_first() {
  local home row
  home=$(make_home own-first)
  for row in note-a note-b note-c note-d note-e job; do
    add_row "$home" "$row" captain "After note-a note-b note-c note-d note-e."
    hold_row "$home" "$row" "yes or no"
    release_with "$home" "$row" "Answer of $row."
  done
  assert_equals "no card job: Answer of job." "$(ask "$home" before job | sed -n 1p)" \
    "five other answered rows do not push out the task's own"
  pass "before: the task's own answer comes first"
}

test_before_reads_an_answer_recorded_by_the_retired_script() {
  local home digest words='Keep the red one.'
  home=$(make_home retired)
  digest=$(printf '%s' "$words" | { shasum -a 256 2>/dev/null || sha256sum; } | awk '{print $1}')
  add_row "$home" keep-red captain "$(printf 'Resolution recorded by fm-decision-hold.\nDecision digest: %s\nRouted identities: none\nResolution mode: released\n\nCaptain decision:\n%s' \
    "$digest" "$words")"
  assert_equals "no card keep-red: $words" "$(ask "$home" before keep-red)" "the old record is read like the new one"
  pass "before: an answer in the retired record format is shown"
}

test_the_card_reads_as_text_before_it_exists() {
  local home dry out id status
  home=$(card_home text)
  filled "$home" decision
  dry=$(open_kind "$home" decision '.asked = {words: "look at this", at: "2026-01-02"} | .facts = ["one fact"]' --dry-run) \
    || fail "dry run failed: $dry"
  assert_equals 0 "$(records_in "$home")" "a dry run writes nothing"
  [ ! -e "$home/state/ask-records" ] || fail "a dry run makes no folder"
  out=$(open_kind "$home" decision '.asked = {words: "look at this", at: "2026-01-02"} | .facts = ["one fact"]') \
    || fail "open failed: $out"
  case "$(printf '%s\n' "$out" | tail -n 1)" in "ASK_RECORD v1 "*) ;; *) fail "the last line is still the record" ;; esac
  id=$(id_of "$out")
  assert_equals "$(printf '%s\n' "$dry" | grep -v '^fm-captain-ask:')" "$(ask "$home" show "$id" --card)" \
    "the dry run is the card that was written"
  out=$(ask "$home" show "$id" --card)
  assert_contains "$out" "look at this (2026-01-02)" "the captain's words come first"
  assert_contains "$out" "( ) one  [Recommended]" "choices carry their marks"
  assert_contains "$out" "Gives up: words" "what each gives up"
  assert_contains "$out" "choice | words0 | words1" "the trade-off table as columns"
  assert_contains "$out" "Answer line: B1=one   (Not now: KEY=later)" "and the exact answer line"

  printf 'Z1 | q | a\n' | ask "$home" open --title "Plain" >/dev/null 2>&1 || fail "open failed"
  id=$(ask "$home" list --json | jq -r 'map(select(.title == "Plain")) | .[0].id')
  out=$(ask "$home" show "$id" --card 2>&1); status=$?
  expect_code 1 "$status" "a record without a card has no card text"
  pass "open --dry-run and show --card: the whole card as text"
}

fm_test_run \
  test_the_guide_and_every_template \
  test_each_kind_is_refused_for_what_it_lacks \
  test_code_writes_the_fixed_choices_and_the_waiting_ones_wait \
  test_only_code_writes_its_choices_and_shapes_conn_can_draw \
  test_a_fixed_kind_waits_for_any_other_words \
  test_what_counts_as_answered \
  test_before_shows_a_call_answered_by_hand_in_full \
  test_before_never_prints_a_rows_own_text_as_an_answer \
  test_before_shows_what_was_said_after_a_card_answered_the_row \
  test_before_shows_the_answer_when_its_card_record_cannot_be_read \
  test_before_says_a_rows_words_came_after_the_card_that_closed_it \
  test_an_answer_from_before_a_new_hold_is_marked_as_such \
  test_before_lists_the_asked_tasks_own_answer_first \
  test_before_reads_an_answer_recorded_by_the_retired_script \
  test_pictures_are_kept_beside_the_record \
  test_a_card_record_may_be_twice_as_large \
  test_an_answered_question_is_not_asked_again_without_a_reason \
  test_a_yes_on_one_piece_of_work_answers_no_other \
  test_a_record_with_a_card_of_the_wrong_shape_stops_no_command \
  test_the_card_reads_as_text_before_it_exists
