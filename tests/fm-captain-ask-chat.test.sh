#!/usr/bin/env bash
# Tests for the chat on a card (bin/fm-captain-ask.sh chat, say and waiting):
# a question is kept once, reaches the card's author and is never an answer, and
# words settle only a plain question. Then what follows it: a new version of a
# card (revise, bring-back --card) and the steps of a message (take-text,
# drafted, sent). Every case runs in a scratch home built
# here; nothing reads or writes a real home's backlog, state or wake queue.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ASK="$ROOT/bin/fm-captain-ask.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-ask-chat)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

# chat is the captain's, and refuses to run inside an agent's session.
unset FM_TASK_ID FM_TASK_INBOX FM_SESSION_ID CLAUDE_CODE_SESSION_ID
# The send path reads the supervision actor; a case that needs one sets it.
unset FM_SUPERVISION_ACTOR

# shellcheck source=tests/captain-ask-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-ask-helpers.sh"

# A home with two held questions and a held piece of work.
chat_home() {  # <name>
  local home
  home=$(make_home "$1")
  hold "$home" ask-a
  hold "$home" ask-b
  hold_work "$home" work-row
  printf '%s\n' "$home"
}

# A compare card of two questions on ask-a; prints its id.
store_card() {  # <home> [<open args>...]
  local home=$1 out
  shift
  out=$(printf '%s\n' 'B1 | Which store? | local -- fast* | cloud -- shared' 'B2 | Which name? | short -- brief | long -- clear' \
    | compare_open "$home" --title "Store" --short "Store" --gate B1=ask-a --gate B2=ask-a "$@" 2>&1) || fail "open failed: $out"
  id_of "$out"
}

message() {  # <text>
  jq -n -c --arg t "$1" '{text: $t}'
}

send_chat() {  # <home> <id> <request> <json>
  printf '%s' "$4" | ask "$1" chat "$2" --request "$3" --json 2>/dev/null
}

say_to() {  # <home> <id> <seq> <text> [<say args>...]
  local home=$1 id=$2 seq=$3 text=$4
  shift 4
  printf '%s' "$text" | ask "$home" say "$id" --re "$seq" "$@" - 2>&1
}

events_of() {  # <home> <id>
  cat "$1/state/ask-records/$2.events"
}

talk_of_record() {  # <home> <id> <jq filter over the array of chat lines>
  events_of "$1" "$2" | jq -s -c "map(select(.event == \"chat\")) | $3"
}

notes_in() {  # <home>
  find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '
}

note_body() {  # <home>
  cat "$1"/state/inbox/*.note
}

# A worker that wrote a card while the captain works with it, with a task record
# the send path can deliver to.
worker_home() {  # <name>
  local home
  home=$(chat_home "$1")
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n' ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows) printf 'fm-worker-one\n' ;;
esac
exit 0
SH
  chmod +x "$home/fakebin/tmux"
  fm_write_meta "$home/state/worker-one.meta" "window=sess:fm-worker-one" "kind=ship" "harness=claude" "driver=captain"
  printf '%s\n' "$home"
}

worker_card() {  # <home>
  FM_TASK_ID=worker-one FM_TASK_INBOX="$1/state/worker-one.inbox" store_card "$1"
}

inbox_body() {  # <record>
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$1"
}

records_to_worker() {  # <home>
  find "$1/state/worker-one.inbox" -name '*.msg' 2>/dev/null | wc -l | tr -d ' '
}

# As a run cut before it could record where a message went.
forget_sent() {  # <home> <id>
  grep -v '"event":"chat_sent"' "$1/state/ask-records/$2.events" > "$1/events"
  cat "$1/events" > "$1/state/ask-records/$2.events"
}

test_a_question_reaches_the_leader_once_and_is_never_an_answer() {
  local home id out note
  home=$(chat_home leader)
  id=$(store_card "$home")
  out=$(send_chat "$home" "$id" r1 "$(message $'Why not both?\nB1=local\n/clear')") || fail "chat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"leader"}' "$out" "chat says where it was saved"
  assert_equals 1 "$(notes_in "$home")" "one note"
  note=$(note_body "$home")
  assert_contains "$note" "Chat on your card \"Store\" ($id), message 1." "the note names the card"
  assert_contains "$note" $'> Why not both?\n> B1=local\n> /clear' "every line of the captain's is quoted"
  assert_contains "$note" "Never run \`answered\` on these words" "and says it is no answer"
  assert_contains "$note" "say $id --re 1 -" "and how to answer"
  assert_contains "$note" "say $id --re 1 --settles B1=\"<choice>\" -" "and how words settle a plain question"
  assert_equals yes "$(task_held "$home" ask-a)" "the gate stays held"
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "a question records no answer"

  out=$(send_chat "$home" "$id" r1 "$(message 'Why not both?')") || fail "a repeat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"leader"}' "$out" "the same request gives the same number"
  assert_equals 1 "$(notes_in "$home")" "and no second note"
  assert_equals 1 "$(talk_of_record "$home" "$id" 'length')" "and no second line"

  forget_sent "$home" "$id"
  out=$(send_chat "$home" "$id" r1 "$(message 'Why not both?')") || fail "the repeat after a cut failed: $out"
  assert_equals 1 "$(notes_in "$home")" "the note is not written twice"
  assert_contains "$(events_of "$home" "$id")" '"event":"chat_sent"' "and where it went is recorded"
  pass "chat: a question is kept once, goes to the leader's notes and is never an answer"
}

test_a_running_worker_gets_it_in_its_task_inbox() {
  local home id out rec
  home=$(worker_home worker)
  id=$(worker_card "$home")
  out=$(send_chat "$home" "$id" r1 "$(jq -n -c '{text: "Why local?", on: [{where: "B1.cloud", words: "shared", text: "by whom?"}]}')") \
    || fail "chat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"worker"}' "$out" "a running worker gets it"
  rec="$home/state/worker-one.inbox/001.msg"
  assert_present "$rec" "as a record in its task inbox"
  assert_contains "$(inbox_body "$rec")" $'> Why local?\nAbout these parts of the card:\n> 1. B1.cloud, "shared": by whom?' \
    "with the comment on its part"
  assert_equals 0 "$(notes_in "$home")" "and no note to the leader"
  assert_equals '"worker-one.inbox/001.msg"' "$(events_of "$home" "$id" | jq -c 'select(.event == "chat_sent") | .note')" \
    "where it went is a path under state"

  forget_sent "$home" "$id"
  send_chat "$home" "$id" r1 "$(message 'Why local?')" >/dev/null || fail "the repeat failed"
  assert_equals 1 "$(find "$home/state/worker-one.inbox" -name '*.msg' | wc -l | tr -d ' ')" \
    "the same message again lands on the same record"

  command rm -f "$home/state/worker-one.meta"
  out=$(send_chat "$home" "$id" r2 "$(message 'Still there?')") || fail "chat failed: $out"
  assert_equals '{"seq":2,"state":"saved","to":"leader"}' "$out" "a worker that is gone is replaced by the leader"
  assert_equals 1 "$(notes_in "$home")" "through a note"
  pass "chat: a running worker gets it once in its task inbox, and the leader once it is gone"
}

test_chat_refuses_what_is_not_the_captains_to_say() {
  local home id out status var i line
  home=$(chat_home refusals)
  id=$(store_card "$home")
  out=$(printf '%s' "$(message 'x')" | ask "$home" chat ask-20000101T000000Z-0000 --request r --json 2>/dev/null); status=$?
  expect_code 1 "$status" "an unknown card"
  assert_equals '{"refused":"gone"}' "$out" "is gone"
  for bad in '' 'not json' '{} {}' '{}' '{"text":"x","on":[{"where":"nowhere","text":"y"}]}' \
    "$(jq -n -c '{text: ("x" * 2001)}')" "$(jq -n -c '{on: [{where: "title", text: ""}]}')"; do
    out=$(printf '%s' "$bad" | ask "$home" chat "$id" --request r 2>/dev/null); status=$?
    expect_code 1 "$status" "a bad message: ${bad:0:40}"
    assert_equals 'CHAT_REFUSED v1 bad_text' "$out" "is bad text: ${bad:0:40}"
  done
  for var in FM_TASK_ID FM_SESSION_ID CLAUDE_CODE_SESSION_ID; do
    out=$(printf '%s' "$(message x)" | env "$var=agent" PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      "$ASK" chat "$id" --request r 2>&1); status=$?
    expect_code 1 "$status" "an agent session ($var) is refused: $out"
    assert_contains "$out" "captain's own words" "and says why"
  done
  assert_equals 0 "$(talk_of_record "$home" "$id" 'length')" "nothing was kept"

  for i in $(seq 1 55); do
    printf '{"event":"chat","at":"2026-01-01T00:00:00Z","seq":%s,"who":"owner","text":"q","request":"old-%s"}\n' "$i" "$i"
  done >> "$home/state/ask-records/$id.events"
  out=$(send_chat "$home" "$id" r56 "$(message 'line 56')") || fail "line 56 is taken: $out"
  assert_equals '{"seq":56,"state":"saved","to":"leader"}' "$out" "the 56th line is the last"
  out=$(send_chat "$home" "$id" r57 "$(message 'one more')"); status=$?
  expect_code 1 "$status" "a full talk refuses"
  assert_equals '{"refused":"full"}' "$out" "as full"
  out=$(say_to "$home" "$id" 56 "An answer still fits.") || fail "the answer still fits: $out"

  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "Another" --short "Another" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(printf 'C1=one\n' | ask "$home" answered 2>&1) || fail "answered failed: $out"
  out=$(send_chat "$home" "$id" c1 "$(message 'Too late?')"); status=$?
  expect_code 1 "$status" "a closed card takes no question: $out"
  assert_equals '{"refused":"closed"}' "$out" "as closed"
  line=$(jq -n -c '{on: [{where: "guide", text: "the card never said the size"}]}')
  out=$(send_chat "$home" "$id" g1 "$line") || fail "a guide comment is taken on a closed card: $out"
  assert_contains "$(note_body "$home")" "For your next card. No answer needed." "and asks for no answer"
  pass "chat: refuses an agent, a bad message, a full talk and a closed card, and takes a guide comment"
}

test_messages_at_once_take_one_number_each() {
  local home id i
  home=$(chat_home at-once)
  id=$(store_card "$home")
  printf '{"event":"chat",' >> "$home/state/ask-records/$id.events"
  for i in $(seq 1 20); do
    send_chat "$home" "$id" "q$i" "$(message "question $i")" > "$home/out-$i" &
  done
  wait
  assert_equals "$(seq 1 20 | tr '\n' ' ')" \
    "$(events_of "$home" "$id" | jq -R -r 'fromjson? // empty | select(.event == "chat") | .seq' | sort -n | tr '\n' ' ')" \
    "twenty messages at once take 1 to 20, after a half line"
  pass "chat: messages at once never share a number, also after a half-written line"
}

test_say_answers_once_and_a_worker_only_its_own() {
  local home id out status
  home=$(worker_home say)
  id=$(worker_card "$home")
  send_chat "$home" "$id" r1 "$(message 'first')" >/dev/null || fail "chat failed"
  send_chat "$home" "$id" r2 "$(message 'second')" >/dev/null || fail "chat failed"
  out=$(FM_TASK_ID=other-worker FM_TASK_INBOX="$home/state/other-worker.inbox" say_to "$home" "$id" 2 "not mine"); status=$?
  expect_code 1 "$status" "another worker may not answer: $out"
  out=$(FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" say_to "$home" "$id" 2 "Because it is local.") \
    || fail "say failed: $out"
  assert_contains "$out" "seq=3 re=2" "the answer is a line of the talk"
  assert_equals '"worker"' "$(talk_of_record "$home" "$id" '.[2].who')" "by the worker"
  out=$(say_to "$home" "$id" 1 "Another answer."); status=$?
  expect_code 1 "$status" "an answer to 2 answered 1 too: $out"
  assert_contains "$out" "message 1 was already answered at " "and says when"
  out=$(FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" say_to "$home" "$id" 2 "Because it is local.") \
    || fail "the same answer again is not refused: $out"
  assert_equals 3 "$(talk_of_record "$home" "$id" 'length')" "and writes nothing"
  out=$(say_to "$home" "$id" 3 "to a non-question"); status=$?
  expect_code 1 "$status" "only the captain's messages are answered"
  pass "say: one answer covers every earlier message, once, and a worker answers only its own card"
}

test_words_settle_only_a_plain_question() {
  local home id old out status work
  home=$(chat_home settle)
  old=$(store_card "$home")
  send_chat "$home" "$old" r1 "$(message 'go with the first')" >/dev/null || fail "chat failed"
  id=$(store_card "$home" --revises "$old#B1" --revises "$old#B2")
  out=$(say_to "$home" "$old" 1 "Done." --settles B1=local); status=$?
  expect_code 1 "$status" "only the newest version: $out"
  assert_contains "$out" "newest version of the card: $id" "and names it"
  send_chat "$home" "$id" r2 "$(message 'the first one then')" >/dev/null || fail "chat failed"
  assert_equals 2 "$(talk_of_record "$home" "$old" 'length')" "a corrected card keeps its talk"
  out=$(say_to "$home" "$id" 1 "Done." --settles B1=local); status=$?
  expect_code 1 "$status" "words written on an older version settle nothing"
  assert_contains "$out" "written on another version" "and says why"
  send_chat "$home" "$id" r2b "$(message 'yes, that one')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 2 "Done." --settles B1=local); status=$?
  expect_code 1 "$status" "only the newest message"
  assert_contains "$out" "wrote again after message 2" "and says so"
  for bad in B1=nowhere B1=later B9=local; do
    out=$(say_to "$home" "$id" 3 "Done." --settles "$bad"); status=$?
    expect_code 1 "$status" "$bad is refused: $out"
  done
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded"

  out=$(say_to "$home" "$id" 3 "Local it is." --settles B1=local) || fail "settle failed: $out"
  assert_contains "$out" "card B1=local" "the answer is recorded"
  assert_contains "$out" "gate ask-a: waiting on B2" "and the gate waits for its other question"
  assert_equals yes "$(task_held "$home" ask-a)" "so it stays held"
  assert_equals '"words" 3' "$(events_of "$home" "$id" | jq -r 'select(.event == "card_answered") | "\(.by|tojson) \(.re)"')" \
    "marked as words, with the message"
  assert_equals '"Understood as B1 = local"' "$(talk_of_record "$home" "$old" '.[-1].text')" "and code says what it understood"
  out=$(say_to "$home" "$id" 3 "Local it is." --settles B1=local) || fail "a repeat failed: $out"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "a repeat records nothing twice"
  assert_equals 5 "$(talk_of_record "$home" "$old" 'length')" "and adds no line"

  send_chat "$home" "$id" r3 "$(message 'and the name short')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 6 "Short it is." --settles B2=short) || fail "settle failed: $out"
  assert_contains "$out" "gate ask-a: closed" "the second word closes the gate"
  assert_equals "done" "$(task_state "$home" ask-a)" "through the normal answer path"
  assert_contains "$(resolution_of "$home" ask-a)" "and the name short" "with the captain's words"

  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'C2 | Other? | x -- ex | y -- why' \
    | compare_open "$home" --title "Button first" --short "Button" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  printf 'C1=two\n' | ask "$home" answered >/dev/null 2>&1 || true
  send_chat "$home" "$id" b1 "$(message 'one after all')" >/dev/null || fail "chat failed: the other question is open"
  out=$(say_to "$home" "$id" 1 "Ok." --settles C1=one); status=$?
  expect_code 1 "$status" "a button answer is never replaced: $out"
  out=$(say_to "$home" "$id" 1 "Ok." --settles C2=x); status=$?
  expect_code 1 "$status" "a question with no gate needs the button: $out"
  assert_contains "$out" "has no gate" "and says so"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "the button answer stands alone"

  out=$(printf 'E1 | Start it? | yes* | no\n' | work_open "$home" --title "Work" --short "Work" --gate E1=work-row --go E1=yes 2>&1) \
    || fail "open failed: $out"
  work=$(id_of "$out")
  send_chat "$home" "$work" w1 "$(message 'no, leave it')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$work" 1 "Left." --settles E1=no); status=$?
  expect_code 1 "$status" "words never touch a piece of work: $out"
  assert_contains "$out" "only a decision or a compare card" "and says why"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  pass "say --settles: words answer only a plain, unanswered question, on the newest version and message"
}

test_waiting_lists_and_hands_over_what_was_never_handed_over() {
  local home id out
  home=$(worker_home waiting)
  id=$(worker_card "$home")
  send_chat "$home" "$id" r1 "$(jq -n -c '{on: [{where: "guide", text: "for next time"}]}')" >/dev/null || fail "chat failed"
  assert_equals '[]' "$(ask "$home" waiting --json)" "a guide comment never waits"
  send_chat "$home" "$id" r2 "$(message 'why?')" >/dev/null || fail "chat failed"
  forget_sent "$home" "$id"
  out=$(ask "$home" waiting --json --peek) || fail "waiting failed: $out"
  assert_equals 'null' "$(printf '%s' "$out" | jq -c '.[0].to')" "--peek hands nothing over"
  assert_equals 2 "$(find "$home/state/worker-one.inbox" -name '*.msg' | wc -l | tr -d ' ')" \
    "the worker already has both notes"
  out=$(ask "$home" waiting --json) || fail "waiting failed: $out"
  assert_equals "$id 2 worker worker-one false" \
    "$(printf '%s' "$out" | jq -r '.[] | "\(.card) \(.seq) \(.to) \(.worker) \(.gone)"')" "it hands it over now"
  command rm -f "$home/state/worker-one.meta"
  assert_contains "$(ask "$home" waiting)" "worker gone: answer it yourself" "and names a worker that is gone"
  say_to "$home" "$id" 2 "Because." >/dev/null || fail "say failed"
  assert_equals '[]' "$(ask "$home" waiting --json)" "an answered message waits no more"
  pass "waiting: unanswered questions, handed over if they never were, and none for guide comments"
}

test_the_drain_shows_a_question_left_fifteen_minutes() {
  local home id out
  home=$(chat_home drain)
  id=$(store_card "$home")
  FM_CAPTAIN_ASK_NOW=2026-01-01T00:00:00Z send_chat "$home" "$id" r1 "$(message 'why?')" >/dev/null || fail "chat failed"
  out=$(FM_CAPTAIN_ASK_NOW=2026-01-01T00:10:00Z env_of "$home" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain failed: $out"
  assert_not_contains "$out" "CARD QUESTIONS" "ten minutes is not yet"
  out=$(FM_CAPTAIN_ASK_NOW=2026-01-01T00:16:00Z env_of "$home" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain failed: $out"
  assert_contains "$out" "CARD QUESTIONS: 1 waiting for an answer, oldest 16 min on $id" \
    "a home with no worker sees it too"
  pass "wake drain: a question left unanswered for 15 minutes is one line"
}

test_every_version_keeps_one_talk_and_words_reach_only_their_own() {
  local home old id out status
  home=$(chat_home versions)
  old=$(store_card "$home")
  id=$(store_card "$home" --revises "$old#B1" --revises "$old#B2")
  send_chat "$home" "$id" r1 "$(message 'what does cloud cost?')" >/dev/null || fail "chat failed"
  out=$(send_chat "$home" "$old" r2 "$(message 'go with the first')") || fail "chat on the old version failed: $out"
  assert_equals '{"seq":2,"state":"saved","to":"leader"}' "$out" "a talk begun after the new version is one talk"
  assert_contains "$(note_body "$home")" "say $id --re 2 -" "the note names the newest version"
  assert_not_contains "$(note_body "$home")" "say $id --re 2 --settles" "with no settling of words said on an older one"
  assert_equals "1 2" "$(ask "$home" waiting --json | jq -r '[.[].seq] | sort | join(" ")')" "both wait in it"
  out=$(say_to "$home" "$id" 2 "Done." --settles B1=local); status=$?
  expect_code 1 "$status" "words written on an older version never settle the newer: $out"
  assert_contains "$out" "another version of the card" "and says why"
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded"
  pass "versions: one talk for every version, and words settle only what they were written on"
}

test_a_cut_settle_is_finished_by_the_same_choice() {
  local home id out before
  home=$(chat_home cut)
  id=$(store_card "$home")
  send_chat "$home" "$id" r1 "$(message 'the first one')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "Local it is." --settles B1=local >/dev/null || fail "settle failed"
  grep -v '"who":"leader"\|"kind":"understood"' "$home/state/ask-records/$id.events" > "$home/events"
  cat "$home/events" > "$home/state/ask-records/$id.events"
  out=$(say_to "$home" "$id" 1 "Other words this time." --settles B1=local) || fail "the repeat failed: $out"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "the choice stands once"
  assert_equals '"Other words this time."' "$(talk_of_record "$home" "$id" 'map(select(.who == "leader"))[0].text')" \
    "and the missing answer is written"
  printf 'B1=cloud\n' | ask "$home" answered "$id" >/dev/null 2>&1 || true
  before=$(events_of "$home" "$id" | grep -c '"replied"')
  out=$(say_to "$home" "$id" 1 "Other words this time." --settles B1=local) || fail "a repeat failed: $out"
  assert_equals "$before" "$(events_of "$home" "$id" | grep -c '"replied"')" "a finished settle adds no reply"
  pass "say --settles: the same choice finishes a cut run, and adds nothing to a finished one"
}

test_a_reader_that_was_not_woken_is_tried_again() {
  local home id out status
  home=$(chat_home unwoken)
  id=$(store_card "$home")
  mkdir -p "$home/state/.wake-queue"
  out=$(send_chat "$home" "$id" r1 "$(message 'anyone?')"); status=$?
  expect_code 3 "$status" "saved, nobody woken: $out"
  assert_equals '{"seq":1,"state":"saved","to":"leader"}' "$out" "and says where"
  out=$(send_chat "$home" "$id" r1 "$(message 'anyone?')"); status=$?
  expect_code 3 "$status" "a repeat does not call it done: $out"
  rmdir "$home/state/.wake-queue"
  out=$(send_chat "$home" "$id" r1 "$(message 'anyone?')") || fail "the repeat failed: $out"
  assert_equals 1 "$(notes_in "$home")" "still one note"
  assert_equals 2 "$(events_of "$home" "$id" | grep -c '"chat_sent"')" "one line each for saved and woken"
  pass "chat: a note that woke nobody is announced again by the next try"
}

test_a_question_shared_with_work_and_a_revised_workers_card() {
  local home id old out status
  home=$(chat_home shared)
  out=$(printf '%s\n' 'B1 | Which store? | local -- fast | cloud -- shared' \
    | compare_open "$home" --title "Shared" --short "Shared" --gate B1=ask-a --also B1=work-row --go B1=cloud 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message $'keep it \xc2\x9b31m local')" >/dev/null || fail "chat failed"
  assert_not_contains "$(events_of "$home" "$id")" $'\xc2\x9b' "a control character is not kept"
  out=$(say_to "$home" "$id" 1 "Local." --settles B1=local); status=$?
  expect_code 1 "$status" "a question that also holds work needs the button: $out"
  assert_contains "$out" "holds a piece of work" "and says why"

  home=$(worker_home revised)
  old=$(worker_card "$home")
  send_chat "$home" "$old" r1 "$(message 'why?')" >/dev/null || fail "chat failed"
  id=$(store_card "$home" --revises "$old#B1" --revises "$old#B2")
  assert_equals "$id false worker-one" \
    "$(ask "$home" waiting --json | jq -r '.[] | "\(.card) \(.gone) \(.worker)"')" \
    "a running worker is not gone after the leader revises its card"
  FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" say_to "$home" "$id" 1 "Because." >/dev/null \
    || fail "the worker answers what it was asked"
  pass "chat: work shared by --also needs the button, and a revised worker card keeps its worker"
}

test_a_repeat_hands_over_a_message_that_was_only_kept() {
  local home id out
  home=$(chat_home kept)
  id=$(store_card "$home")
  printf '{"event":"chat","at":"2026-01-01T00:00:00Z","seq":1,"who":"owner","text":"why?","request":"r1","card":"%s"}\n' \
    "$id" >> "$home/state/ask-records/$id.events"
  out=$(send_chat "$home" "$id" r1 "$(message 'why?')") || fail "the repeat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"leader"}' "$out" "it is handed over now"
  assert_equals 1 "$(notes_in "$home")" "as one note"
  assert_equals 1 "$(talk_of_record "$home" "$id" 'length')" "with no second line"
  pass "chat: a repeat after a stop before delivery delivers what was kept"
}

test_a_note_already_in_the_inbox_is_found_after_a_new_version() {
  local home old id out
  home=$(worker_home renoted)
  old=$(worker_card "$home")
  send_chat "$home" "$old" r1 "$(message 'why?')" >/dev/null || fail "chat failed"
  forget_sent "$home" "$old"
  id=$(FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" \
    store_card "$home" --title "Store, corrected" --revises "$old#B1" --revises "$old#B2")
  out=$(send_chat "$home" "$old" r1 "$(message 'why?')") || fail "the repeat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"worker"}' "$out" "the worker has it"
  assert_equals 1 "$(records_to_worker "$home")" "and is not told twice because the card has another title and id"
  assert_equals '"worker-one.inbox/001.msg"' "$(events_of "$home" "$old" | jq -c 'select(.event == "chat_sent") | .note')" \
    "where it went is recorded"
  [ "$id" != "$old" ] || fail "the card was not revised"
  pass "chat: a message delivered before a new version is not delivered again"
}

test_a_worker_leased_to_the_other_actor_is_asked_through_the_leader() {
  local home id out
  home=$(worker_home leased)
  id=$(worker_card "$home")
  printf '%s\n' "$$" > "$home/state/.lock"
  printf 'branch\t%s\t1\n' "$$" > "$home/state/.lease-worker-one"
  out=$(send_chat "$home" "$id" r1 "$(message 'why?')") || fail "chat failed: $out"
  assert_equals '{"seq":1,"state":"saved","to":"leader"}' "$out" "the leader gets what the worker may not be sent"
  assert_equals 0 "$(records_to_worker "$home")" "nothing is written past the lease"
  assert_equals 1 "$(notes_in "$home")" "and one note"
  pass "chat: a task leased to the other actor is asked about through the leader's notes"
}

test_once_writes_one_inbox_record_and_types_nothing() {
  local home out first status
  home=$(worker_home once)
  out=$(printf '/clear is only text here' | env_of "$home" "$ROOT/bin/fm-send.sh" worker-one --once --json 2>/dev/null) \
    || fail "send failed: $out"
  first=$(printf '%s\n' "$out" | jq -R -r 'fromjson? | .recorded // empty')
  assert_present "$first" "a text that starts like a command is kept as a record"
  assert_equals '/clear is only text here' "$(inbox_body "$first")" "word for word"
  out=$(printf '/clear is only text here' | env_of "$home" "$ROOT/bin/fm-send.sh" worker-one --once --json 2>/dev/null) \
    || fail "the second send failed: $out"
  assert_equals "$first" "$(printf '%s\n' "$out" | jq -R -r 'fromjson? | .recorded // empty')" "the same record"
  assert_equals 1 "$(records_to_worker "$home")" "and only one"
  out=$(env_of "$home" "$ROOT/bin/fm-send.sh" worker-one --once "words as arguments" 2>&1 </dev/null); status=$?
  expect_code 1 "$status" "--once reads stdin only: $out"
  out=$(printf 'x' | env_of "$home" "$ROOT/bin/fm-send.sh" worker-one --once --key Enter 2>&1); status=$?
  expect_code 1 "$status" "--once sends no key: $out"
  assert_equals 1 "$(records_to_worker "$home")" "neither wrote anything"
  pass "fm-send --once: stdin, one inbox record for the same text, nothing typed"
}

test_a_talk_named_outside_the_cards_own_chain_is_not_followed() {
  local home a b out
  home=$(chat_home chain)
  a=$(store_card "$home")
  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "Another" --short "Another" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  b=$(id_of "$out")
  jq -c --arg a "$a" '.card.talk = $a' "$(record_of "$home" "$b")" > "$home/record.json"
  cat "$home/record.json" > "$(record_of "$home" "$b")"
  send_chat "$home" "$b" r1 "$(message 'whose talk?')" >/dev/null || fail "chat failed"
  assert_equals 1 "$(talk_of_record "$home" "$b" 'length')" "the card keeps its own talk"
  assert_equals 0 "$(grep -c '"event":"chat"' "$home/state/ask-records/$a.events")" "and writes into no other"

  out=$(printf 'B1 | Which store now? | local -- fast | cloud -- shared\n' \
    | ask "$home" open --title "Plain" --gate B1=ask-a --revises "$a#B1" 2>&1) || fail "open failed: $out"
  b=$(id_of "$out")
  send_chat "$home" "$b" r2 "$(message 'and this one?')" >/dev/null || fail "chat failed"
  assert_equals 1 "$(talk_of_record "$home" "$b" 'length')" "a version with no card names no talk, so it has its own"
  assert_equals 0 "$(grep -c '"event":"chat"' "$home/state/ask-records/$a.events")" "as the reader finds it"
  pass "chat: card.talk is followed only inside the card's own versions, and nothing else is"
}

test_words_never_pick_a_choice_that_keeps_the_call_open() {
  local home id out status bad
  home=$(chat_home keeps-open)
  out=$(printf '%s\n' 'B1 | Which store? | local -- fast* | Later -- not now | Still-Open. -- unsure' \
    | compare_open "$home" --title "Store" --short "Store" --gate B1=ask-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'some other time')" >/dev/null || fail "chat failed"
  for bad in B1=later B1=Later B1=Still-Open.; do
    out=$(say_to "$home" "$id" 1 "Ok." --settles "$bad"); status=$?
    expect_code 1 "$status" "$bad is refused: $out"
    assert_contains "$out" "button" "and says the button is needed: $bad"
  done
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded"
  assert_equals yes "$(task_held "$home" ask-a)" "the call stays open"
  pass "say --settles: a way of saying not now is never picked by words, in any case"
}

test_a_settle_cut_before_closing_closes_on_the_repeat() {
  local home id out at=2026-01-01T00:00:00Z
  home=$(chat_home cut-close)
  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "One" --short "One" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'one')" >/dev/null || fail "chat failed"
  printf '%s\n' "{\"at\":\"$at\",\"event\":\"replied\",\"text\":\"one\"}" \
    "{\"at\":\"$at\",\"event\":\"card_answered\",\"key\":\"C1\",\"value\":\"one\",\"note\":\"\",\"by\":\"words\",\"re\":1}" \
    >> "$home/state/ask-records/$id.events"
  assert_equals yes "$(task_held "$home" ask-b)" "cut before closing"
  out=$(say_to "$home" "$id" 1 "One it is." --settles C1=one) || fail "the repeat failed: $out"
  assert_equals "done" "$(task_state "$home" ask-b)" "the repeat closes the call"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "the choice stands once"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"replied"')" "and the reply is not written again"
  assert_equals '["leader","code"]' "$(talk_of_record "$home" "$id" '.[1:] | map(.who)')" "with the answer and what was understood"
  pass "say --settles: a run cut before closing is finished by the same command"
}

test_the_write_lock_holds_answers_but_never_a_question() {
  local home id out status holder i
  home=$(chat_home lock)
  id=$(store_card "$home")
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait "$2" && : > "$3" && exec sleep 60' _ \
    "$ROOT" "$home/state/.ask-write.lock" "$home/lock-held" &
  holder=$!
  for i in $(seq 1 100); do [ -e "$home/lock-held" ] && break; sleep 0.1; done
  [ -e "$home/lock-held" ] || fail "the write lock was not taken after $i tries"
  send_chat "$home" "$id" r1 "$(message 'still there?')" >/dev/null || fail "a question never waits for the write lock"
  say_to "$home" "$id" 1 "Yes." >/dev/null || fail "a plain answer never waits for the write lock"
  out=$(ask "$home" withdraw "$id" --reason "no longer asked" 2>&1); status=$?
  expect_code 75 "$status" "a writer gives up after 20 seconds: $out"
  assert_contains "$out" "another answer is being recorded; try again" "and says why"
  local n=0 pids=''
  for out in "take-text $id" "drafted $id --link https://x.example/d" "sent $id" "revise $id --title x" \
    "bring-back $id --key B1 --card"; do
    n=$((n + 1))
    # shellcheck disable=SC2086 # The words are the command line.
    ( ask "$home" $out >/dev/null 2>&1; printf '%s' "$?" > "$home/lock-$n" ) &
    pids="$pids $!"
  done
  # shellcheck disable=SC2086 # One word per process.
  wait $pids
  assert_equals '75 75 75 75 75' "$(cat "$home"/lock-[1-5] | sed 's/75/75 /g' | sed 's/ $//')" \
    "every new version and every step of a message takes the lock too"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "write lock: answers and new versions wait, a question and its plain answer do not"
}

# --- new versions and messages ------------------------------------------------

# The last line of a command's output, as a new record's id.
new_version() {  # <home> <args...>   (stdin passes through)
  local home=$1 out
  shift
  out=$(ask "$home" "$@" 2>&1) || fail "$1 failed: $out"
  id_of "$out"
}

view_of() {  # <home> <id> <jq filter>
  ask "$1" show "$2" --json | jq -r "$3"
}

press() {  # <home> <id> <reply>
  printf '%s\n' "$3" | ask "$1" answered "$2" --choices-only 2>&1
}

change_file() {  # <home> <json>
  printf '%s\n' "$2" > "$1/changes.json"
  printf '%s' "$1/changes.json"
}

# A message card on a held question; prints its id.
message_card() {  # <home> [<task> [<key>]]
  local home=$1 task=${2:-ask-a} key=${3:-B1} out
  printf '%s\n' '{"short":"Msg","why":"w","message":{"text":"Hello team,\nWe ship Friday.\n\n","to":"team","place":"#general","readers":"all"}}' \
    > "$home/message.json"
  out=$(printf '%s | Send it?\n' "$key" | ask "$home" open --title "Msg" --form words --card-file "$home/message.json" \
    --gate "$key=$task" --checked 2>&1) || fail "open failed: $out"
  id_of "$out"
}

test_a_new_version_keeps_the_answer_that_waits_and_the_talk() {
  local home id next third out first changes
  home=$(chat_home new-version)
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B1=local') || fail "answered failed: $out"
  first=$(view_of "$home" "$id" '.cards[0].answered_at')
  changes=$(change_file "$home" '{"advice":"Take the second."}')
  next=$(new_version "$home" revise "$id" --card-file "$changes")
  assert_equals 'answered local true' "$(view_of "$home" "$next" '.cards[0] | "\(.state) \(.value) \(.copied)"')" \
    "the answer that waits for B2 goes along"
  assert_equals "$id $first" "$(view_of "$home" "$next" '.cards[0].answer_event | "\(.from) \(.at)"')" \
    "with where it was given and when"
  assert_equals "$id" "$(view_of "$home" "$next" '.card.talk')" "the talk stays with the first record"
  assert_equals '["advice"]' "$(view_of "$home" "$next" '.card.changed | tojson')" "code says what changed"
  assert_equals 'Changed: the advice' "$(talk_of_record "$home" "$id" '.[-1].text' | jq -r .)" "in the talk too"

  # A repeat writes only what a cut run left out.
  : > "$home/state/ask-records/$next.events.cut"
  grep -v -e '"event":"card_answered"' -e '"event":"opened"' "$home/state/ask-records/$next.events" \
    > "$home/state/ask-records/$next.events.cut"
  cat "$home/state/ask-records/$next.events.cut" > "$home/state/ask-records/$next.events"
  assert_equals "$next" "$(new_version "$home" revise "$id" --card-file "$changes")" "the same call finds its version"
  assert_equals 'answered local' "$(view_of "$home" "$next" '.cards[0] | "\(.state) \(.value)"')" "and writes the answer again"
  out=$(ask "$home" check "$next" 2>&1) || fail "the version was never marked as recorded: $out"
  assert_equals 1 "$(talk_of_record "$home" "$id" 'length')" "but not the line twice"
  assert_equals 2 "$(records_in "$home")" "and no third record"

  third=$(printf 'B2 | Which name now? | brief -- b | verbose -- v\n' | new_version "$home" revise "$next" -)
  assert_equals 'answered open' "$(view_of "$home" "$third" '[.cards[].state] | join(" ")')" "a replaced question opens"
  assert_equals "$id" "$(view_of "$home" "$third" '.card.talk')" "three versions, one talk"
  assert_contains "$(view_of "$home" "$third" '.card.changed | join(" ")')" "B2" "and names the question"
  out=$(press "$home" "$third" 'B2=brief') || fail "answered failed: $out"
  assert_contains "$out" "gate ask-a: closed" "the last answer closes the call"
  pass "revise: the answer that waits goes along, the talk stays, a repeat only finishes"
}

test_a_changed_question_or_a_full_gate_starts_open() {
  local home id next out
  home=$(chat_home reopened)
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B1=local') || fail "answered failed: $out"
  next=$(printf 'B1 | Which store for the logs? | local -- fast* | cloud -- shared\n' | new_version "$home" revise "$id" -)
  assert_equals 'open open' "$(view_of "$home" "$next" '[.cards[].state] | join(" ")')" \
    "an answer to other words does not go along"

  out=$(press "$home" "$next" 'B1=the old disk; B2=short') || fail "answered failed: $out"
  assert_contains "$out" "free text" "free text waits for the leader"
  next=$(new_version "$home" revise "$next" --title "Store again")
  assert_equals 'open open' "$(view_of "$home" "$next" '[.cards[].state] | join(" ")')" \
    "when every question of a gate has an answer all start open"
  pass "revise: a changed question and a fully answered gate start open"
}

test_what_revise_refuses() {
  local home id next out seq
  home=$(chat_home refused)
  id=$(store_card "$home")
  out=$(ask "$home" revise "$id" 2>&1) && fail "nothing changed is refused"
  assert_contains "$out" "nothing changed" "and says so"
  out=$(send_chat "$home" "$id" r1 "$(message 'which is cheaper?')") || fail "chat failed: $out"
  seq=$(printf '%s' "$out" | jq -r .seq)
  out=$(ask "$home" revise "$id" --title "Store choice" 2>&1) && fail "a waiting message needs its answer"
  assert_contains "$out" "answer with --re" "and says how"
  next=$(new_version "$home" revise "$id" --title "Store choice" --re "$seq" --say "Local is cheaper.")
  assert_equals 'Local is cheaper. Changed: the title' \
    "$(talk_of_record "$home" "$id" '[.[] | select(.who != "owner") | .text] | join(" ")' | jq -r .)" \
    "the answer, then what changed"
  out=$(ask "$home" revise "$id" --title "Again" 2>&1) && fail "only the newest version is revised"
  assert_contains "$out" "$next" "and the refusal names it"
  assert_equals "" "$(press "$home" "$id" 'B1=local' | grep '^card ' || true)" "an answer to the old version matches no card"

  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" unhold ask-a >/dev/null || fail "unhold failed"
  sleep 1
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold ask-a --reason "asked again" >/dev/null || fail "hold failed"
  out=$(ask "$home" revise "$next" --title "Later" 2>&1) && fail "a call held again is refused"
  assert_contains "$out" "held again since this card asked" "and says what to do"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" "done" ask-a >/dev/null || fail "done failed"
  out=$(ask "$home" revise "$next" --title "Later" 2>&1) && fail "a closed call is refused"
  assert_contains "$out" "closed" "and says why"
  assert_equals 2 "$(records_in "$home")" "no refusal wrote a record"
  pass "revise: refused when nothing changed, a message waits, the version is old or the call is gone"
}

test_a_worker_revises_only_its_own_card() {
  local home id other next
  home=$(worker_home own-revision)
  id=$(worker_card "$home")
  other=$(printf 'C1 | q | a -- x | b -- y\n' | compare_open "$home" --title "Leader" --short "Leader" --gate C1=ask-b 2>&1) \
    || fail "open failed: $other"
  other=$(id_of "$other")
  out=$(FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" ask "$home" revise "$other" --title x 2>&1) \
    && fail "a worker revises only its own"
  assert_contains "$out" "only the cards it wrote" "and says so"
  fm_write_meta "$home/state/worker-one.meta" "window=sess:fm-worker-one" "kind=ship" "harness=claude"
  next=$(FM_TASK_ID=worker-one FM_TASK_INBOX="$home/state/worker-one.inbox" new_version "$home" revise "$id" --title "Store two")
  assert_equals worker "$(view_of "$home" "$next" '.writer.role')" "without the captain-driven mark too"
  next=$(new_version "$home" revise "$next" --title "Store three")
  assert_equals worker-one "$(view_of "$home" "$next" '.origin.task')" "a leader's version keeps the worker's task"
  pass "revise: a worker its own card, and the leader keeps the worker's task"
}

test_the_approved_words_go_out_once() {
  local home id out n second
  home=$(chat_home words-once)
  id=$(message_card "$home")
  out=$(send_chat "$home" "$id" r1 '{"on":[{"where":"message","text":"say Monday"}]}') || fail "chat failed: $out"
  out=$(press "$home" "$id" 'B1=send it for me') && fail "a comment on the message blocks sending"
  assert_contains "$out" "open_remark" "and names the reason"
  out=$(say_to "$home" "$id" 1 "Noted.") || fail "say failed: $out"

  printf 'Xin ch\303\240o \360\237\232\200\nWe ship Monday.\n\n' > "$home/words"
  n=$(jq -n --rawfile w "$home/words" '$w | length')
  out=$(printf 'B1=send it for me\nWords: your version, %s characters\n' "$((n + 1))" \
    | ask "$home" answered "$id" --choices-only --words-file "$home/words" 2>&1) && fail "a wrong count is refused"
  assert_contains "$out" "do not agree" "and says so"
  for second in one two; do
    out=$(printf 'B1=send it for me\nWords: your version, %s characters\n' "$n" \
      | ask "$home" answered "$id" --choices-only --words-file "$home/words" 2>&1) || fail "answered failed: $out"
  done
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "a repeat writes no event"
  assert_contains "$(ask "$home" show "$id" --card)" "in the captain's words" "the card shows their words"
  assert_equals '> We ship Monday.' "$(ask "$home" show "$id" --card | grep '^>' | tail -1)" \
    "without empty quote lines at the end"
  out=$(ask "$home" close "$id" --gate ask-a 2>&1) && fail "close cannot stand for sending"
  assert_contains "$out" "sent $id" "and names the step"

  ask "$home" take-text "$id" > "$home/taken" 2>"$home/err" || fail "take-text failed: $(cat "$home/err")"
  cmp -s "$home/words" "$home/taken" || fail "take-text prints the words exactly: $(od -c "$home/taken")"
  out=$(ask "$home" take-text "$id" 2>&1) && fail "a second take is refused"
  assert_contains "$out" "was taken at" "with the time"
  out=$(press "$home" "$id" 'B1=save as a draft') && fail "another answer after the take is refused"
  assert_contains "$out" "the leader has the text" "and says why"
  out=$(ask "$home" revise "$id" --title x 2>&1) && fail "no new version while the text is out"
  assert_contains "$out" "When it was not" "and says how to go on"
  out=$(printf 'B9 | Again?\n' | ask "$home" open --title "Msg 2" --form words --card-file "$home/message.json" \
    --gate B9=ask-a --checked 2>&1) && fail "no new card on the call either"
  assert_contains "$out" "was taken at" "with the reason"

  out=$(FM_SESSION_ID=other ask "$home" take-text "$id" --not-sent "the channel" 2>&1) \
    && fail "another session waits 15 minutes"
  assert_contains "$out" "another session" "and says so"
  out=$(ask "$home" take-text "$id" --not-sent "the channel" 2>&1) || fail "not sent failed: $out"
  second=$(new_version "$home" revise "$id" --card-file "$(change_file "$home" '{"why":"new why"}')")
  assert_equals "$(jq -Rs . "$home/words")" "$(view_of "$home" "$second" '.card.message.text | tojson')" \
    "the captain's words are the new card's words"
  assert_contains "$(view_of "$home" "$second" '.card.changed | join(" ")')" "message" "and it says the message changed"
  out=$(press "$home" "$second" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$second" > "$home/taken" 2>"$home/err" || fail "take-text failed: $(cat "$home/err")"
  cmp -s "$home/words" "$home/taken" || fail "the new card's words come out"
  pass "take-text: the approved words come out once, exactly, and block everything until recorded"
}

test_a_saved_draft_is_asked_about_and_a_new_place_drops_it() {
  local home id draft same moved out
  home=$(chat_home draft)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=save as a draft') || fail "answered failed: $out"
  out=$(ask "$home" drafted "$id" --link https://x.example/d 2>&1) && fail "drafted needs the text taken"
  assert_contains "$out" "take-text" "and says so"
  ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  draft=$(new_version "$home" drafted "$id" --link https://x.example/d)
  grep -v '"event":"opened"' "$home/state/ask-records/$draft.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$draft.events"
  assert_equals "$draft" "$(new_version "$home" drafted "$id" --link https://x.example/d)" "a repeat finds it"
  out=$(ask "$home" check "$draft" 2>&1) || fail "and marks it as recorded: $out"
  assert_equals '["I sent it","throw it away","later"]' \
    "$(view_of "$home" "$draft" '[.cards[0].options[].value] | tojson')" "the draft asks what became of it"
  assert_equals https://x.example/d "$(view_of "$home" "$draft" '.card.message.draft')" "and names it"
  assert_equals "$id" "$(view_of "$home" "$draft" '.card.talk')" "in the same talk"

  same=$(new_version "$home" revise "$draft" --card-file "$(change_file "$home" '{"why":"other"}')")
  assert_equals https://x.example/d "$(view_of "$home" "$same" '.card.message.draft')" "another field keeps the draft"
  moved=$(new_version "$home" revise "$same" --card-file "$(change_file "$home" '{"message":{"place":"#release"}}')")
  assert_equals 'null save as a draft' "$(view_of "$home" "$moved" '"\(.card.message.draft) \(.cards[0].options[0].value)"')" \
    "another place asks for approval again"
  out=$(press "$home" "$moved" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$moved" >/dev/null || fail "approved anew, taken anew"
  out=$(ask "$home" sent "$moved" --link https://x.example/s 2>&1) || fail "sent failed: $out"
  assert_contains "$out" "gate ask-a: closed" "sent closes the call"
  pass "drafted: the card asks what became of the draft, and a new place drops it"
}

test_a_sent_message_stays_sent_when_its_close_fails() {
  local home id out
  home=$(chat_home sent-cut)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "done" ] && [ -e "$FM_HOME/refuse-done" ]; then
  echo refused >&2
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  : > "$home/refuse-done"
  out=$(ask "$home" sent "$id" --link https://x.example/s 2>&1) && fail "a failed close is reported"
  assert_equals yes "$(task_held "$home" ask-a)" "the call stays held"
  out=$(ask "$home" revise "$id" --title x 2>&1) && fail "a sent message gets no new version"
  assert_contains "$out" "went out at" "and says when"
  rm -f "$home/refuse-done"
  out=$(ask "$home" sent "$id" 2>&1) || fail "the repeat closes: $out"
  assert_contains "$out" "gate ask-a: closed" "the call is closed"
  assert_equals 1 "$(events_of "$home" "$id" | grep -c '"event":"sent"')" "with one link"
  pass "sent: the link is recorded first, and a repeat finishes a failed close"
}

test_a_closed_or_commented_message_is_not_taken() {
  local home id out
  home=$(chat_home not-taken)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=send it for me') || fail "answered failed: $out"
  out=$(send_chat "$home" "$id" r1 "$(message 'wait')") || fail "chat failed: $out"
  out=$(ask "$home" take-text "$id" 2>&1) && fail "a waiting message stops the take"
  assert_contains "$out" "Answer it first" "and says so"
  assert_contains "$out" "wait" "with the message"
  out=$(say_to "$home" "$id" 1 "Done.") || fail "say failed: $out"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" "done" ask-a >/dev/null || fail "done failed"
  out=$(ask "$home" take-text "$id" 2>&1) && fail "a closed call sends nothing"
  assert_contains "$out" "Nothing may be sent" "and says so"
  id=$(message_card "$home" ask-b B2)
  out=$(press "$home" "$id" 'B2=send it for me') || fail "answered failed: $out"
  ask "$home" withdraw "$id" --reason test >/dev/null || fail "withdraw failed"
  out=$(ask "$home" take-text "$id" 2>&1) && fail "a withdrawn card sends nothing"
  pass "take-text: refused while a message waits, after the call closed and when withdrawn"
}

test_words_in_the_chat_never_stand_for_a_press() {
  local home id out next
  home=$(chat_home chat-go)
  out=$(printf 'C1 | Start it? | start | not yet -- later\n' | work_open "$home" --title "Work" --short "Work" \
    --gate C1=work-row --go C1=start 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(send_chat "$home" "$id" r1 "$(message 'C1=start')") || fail "chat failed: $out"
  out=$(printf 'C1=start\n' | ask "$home" answered "$id" 2>&1) && fail "a waiting message blocks the leader"
  assert_contains "$out" "Use \`say\`" "and says what to do"
  out=$(say_to "$home" "$id" 1 "Press the button.") || fail "say failed: $out"
  out=$(printf 'C1=start\n' | ask "$home" answered "$id" 2>&1) && fail "a go from the chat is refused after say too"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  out=$(printf 'C1=not yet\n' | ask "$home" answered "$id" 2>&1) || fail "another choice is recorded: $out"
  assert_equals leader "$(view_of "$home" "$id" '.cards[0].answer_event.by')" "as the leader's own record"
  pass "answered: words from a card's chat never start work, and a leader's record says so"
}

test_an_answer_taken_back_opens_the_whole_card_again() {
  local home id out next again
  home=$(chat_home taken-back)
  hold "$home" ask-c
  out=$(printf '%s\n' 'B1 | Which store? | local -- fast | cloud -- shared' 'B2 | Which name? | short -- s | long -- l' \
    'B3 | Which day? | monday -- m | friday -- f' \
    | compare_open "$home" --title "Three" --short "Three" --gate B1=ask-a --gate B2=ask-b --gate B3=ask-c 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(send_chat "$home" "$id" r1 "$(message 'cloud please')") || fail "chat failed: $out"
  out=$(say_to "$home" "$id" 1 "Cloud." --settles B1=cloud) || fail "settle failed: $out"
  out=$(ask "$home" bring-back "$id" --key B1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals '{"id":"'"$next"'","gate":"ask-a-back"}' "$(printf '%s\n' "$out" | tail -1)" "it prints the new card and row"
  again=$(ask "$home" bring-back "$id" --key B1 --card --json 2>/dev/null) || fail "the repeat failed: $again"
  assert_equals "$next" "$(printf '%s\n' "$again" | tail -1 | jq -r .id)" "a repeat prints the same card"
  assert_equals 'open ask-a-back,open ask-b,open ask-c' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.state) \(.gate.task)"] | join(",")')" \
    "one live card with all three questions"
  # A run cut before its last lines: the repeat writes them, once.
  for again in "$home/state/ask-records/$id.events" "$home/state/ask-records/$next.events"; do
    grep -v -e '"brought_back".*"record"' -e '"taken-back"' -e '"event":"opened"' "$again" > "$home/cut"
    cat "$home/cut" > "$again"
  done
  again=$(ask "$home" bring-back "$id" --key B1 --card --json 2>/dev/null) || fail "the repeat failed: $again"
  assert_equals "$next" "$(printf '%s\n' "$again" | tail -1 | jq -r .id)" "still the same card"
  out=$(ask "$home" check "$next" 2>&1) || fail "the new card was never marked as recorded: $out"
  assert_equals 'Taken back: B1 = cloud' "$(talk_of_record "$home" "$id" '.[-1].text' | jq -r .)" "the talk says so"
  assert_contains "$(note_body "$home")" "Taken back: B1 = cloud was not what the captain meant. Stop acting on it." \
    "the author is told"
  assert_equals 2 "$(notes_in "$home")" "once, beside the question"
  out=$(press "$home" "$next" 'B1=local; B2=short; B3=monday') || fail "answered failed: $out"
  assert_contains "$out" "closed=ask-a-back,ask-b,ask-c" "the button answers the new card"
  pass "bring-back --card: settled by words, taken back, answered by button"
}

test_taking_back_keeps_a_pressed_answer_and_finds_a_free_key() {
  local home id out next
  home=$(chat_home pressed)
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B2=long') || fail "answered failed: $out"
  out=$(send_chat "$home" "$id" r1 "$(message 'cloud please')") || fail "chat failed: $out"
  out=$(say_to "$home" "$id" 1 "Cloud." --settles B1=cloud) || fail "settle failed: $out"
  hold "$home" ask-c
  out=$(printf 'B1 | Elsewhere? | yes -- y | no -- n\n' | compare_open "$home" --title "Else" --short "Else" --gate B1=ask-c 2>&1) \
    || fail "open failed: $out"
  ask "$home" bring-back "$id" --key B1 --card --json > "$home/one" 2>/dev/null &
  out=$!
  ask "$home" bring-back "$id" --key B1 --card --json > "$home/two" 2>/dev/null || fail "bring-back failed: $(cat "$home/two")"
  wait "$out" || fail "the other bring-back failed: $(cat "$home/one")"
  next=$(tail -1 "$home/two" | jq -r .id)
  assert_equals "$next" "$(tail -1 "$home/one" | jq -r .id)" "two calls at once make one card"
  assert_equals 3 "$(records_in "$home")" "the store card, the other card and one new version"
  assert_equals 'open null,answered long' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.state) \(.value)"] | join(",")')" \
    "the pressed answer stays, the words are gone"
  assert_equals false "$(view_of "$home" "$next" '.cards[0].key == "B1"')" "a key another card took gets a new one"
  assert_contains "$(talk_of_record "$home" "$id" '.[-1].text' | jq -r .)" "(now " "which the talk names"
  pass "bring-back --card: a pressed answer on the same call stays, and a taken key is renamed"
}

test_guide_notes_list_what_a_card_missed() {
  local home id out
  home=$(chat_home guide-notes)
  id=$(store_card "$home")
  out=$(send_chat "$home" "$id" g1 '{"on":[{"where":"guide","words":"the store","text":"say what it costs"}]}') \
    || fail "chat failed: $out"
  assert_equals "$id|Store|say what it costs" \
    "$(ask "$home" guide-notes --json | jq -r '.[0] | "\(.card)|\(.title)|\(.text)"')" "guide notes list it"
  assert_contains "$(ask "$home" guide-notes)" "say what it costs" "also as text"
  assert_contains "$(ask "$home" waiting 2>&1)" "no message" "and it never waits"
  pass "guide-notes: a comment for the next card is listed and never waits"
}

test_waiting_names_a_text_nothing_was_recorded_for() {
  local home id out
  home=$(chat_home out-text)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=send it for me') || fail "answered failed: $out"
  FM_CAPTAIN_ASK_NOW=2026-01-01T00:00:00Z ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  out=$(FM_CAPTAIN_ASK_NOW=2026-01-01T00:16:00Z ask "$home" waiting) || fail "waiting failed: $out"
  assert_contains "$out" "text taken at 2026-01-01T00:00:00Z, nothing recorded since" "waiting names it"
  out=$(FM_CAPTAIN_ASK_NOW=2026-01-01T00:16:00Z env_of "$home" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain failed: $out"
  assert_contains "$out" "message text taken with nothing recorded" "and so does the drain"
  pass "waiting and the drain show a text that was taken and left"
}

test_the_captains_own_words_are_the_words_of_that_answer_only() {
  local home id out n next
  home=$(chat_home own-words)
  id=$(message_card "$home")
  printf 'We ship Monday.' > "$home/words"
  printf 'We ship Sunday.' > "$home/other"
  n=$(jq -n --rawfile w "$home/words" '$w | length')
  for out in words other; do
    out=$(printf 'B1=send it for me\nWords: your version, %s characters\n' "$n" \
      | ask "$home" answered "$id" --choices-only --words-file "$home/$out" 2>&1) || fail "answered failed: $out"
  done
  assert_equals 2 "$(events_of "$home" "$id" | grep -c '"card_answered"')" "other words of the same length are another answer"
  ask "$home" take-text "$id" > "$home/taken" || fail "take-text failed"
  cmp -s "$home/other" "$home/taken" || fail "the newest words go out: $(cat "$home/taken")"
  ask "$home" take-text "$id" --not-sent "the channel" >/dev/null || fail "not sent failed"
  out=$(press "$home" "$id" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$id" > "$home/taken" || fail "take-text failed"
  printf 'Hello team,\nWe ship Friday.\n\n' > "$home/own"
  cmp -s "$home/own" "$home/taken" || fail "without an edit the card's own words go out: $(od -c "$home/taken")"
  ask "$home" take-text "$id" --not-sent "the channel" >/dev/null || fail "not sent failed"
  next=$(new_version "$home" revise "$id" --card-file "$(change_file "$home" '{"why":"other why"}')")
  out=$(ask "$home" take-text "$id" 2>&1) && fail "an older version gives no text"
  assert_contains "$out" "$next" "and the refusal names the newest"
  out=$(press "$home" "$next" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$next" >/dev/null || fail "take-text failed"
  ask "$home" take-text "$next" --not-sent "the channel" >/dev/null || fail "not sent failed"
  out=$(ask "$home" sent "$next" --link https://x.example/found 2>&1) || fail "it was out after all: $out"
  assert_contains "$out" "gate ask-a: closed" "a text found later is recorded and closes the call"
  pass "words: each answer has its own, and the newest answer is what goes out"
}

test_a_draft_goes_on_to_sent_or_to_a_new_draft() {
  local home id draft next second out seq
  home=$(chat_home draft-again)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=save as a draft') || fail "answered failed: $out"
  ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  draft=$(new_version "$home" drafted "$id" --link https://x.example/d)
  out=$(send_chat "$home" "$draft" r1 '{"on":[{"where":"message","text":"say Monday"}]}') || fail "chat failed: $out"
  seq=$(printf '%s' "$out" | jq -r .seq)
  next=$(new_version "$home" revise "$draft" --card-file "$(change_file "$home" '{"message":{"text":"We ship Monday."}}')" \
    --re "$seq" --say "Changed the day; the old draft is removed.")
  assert_equals null "$(view_of "$home" "$next" '.card.message.draft')" "new words ask for approval again"
  out=$(press "$home" "$next" 'B1=save as a draft') || fail "answered failed: $out"
  assert_equals 'We ship Monday.' "$(ask "$home" take-text "$next")" "the new words come out"
  second=$(new_version "$home" drafted "$next" --link https://x.example/d2)
  out=$(press "$home" "$second" 'B1=I sent it') || fail "answered failed: $out"
  assert_contains "$out" "gate ask-a: closed" "I sent it closes the call"
  assert_equals 'done' "$(task_state "$home" ask-a)" "for good"
  pass "drafted: new words make a new draft, and I sent it closes the call"
}

test_an_answer_and_a_new_version_never_lose_each_other() {
  local home id n a_status r_status newest out
  home=$(chat_home race)
  for n in 1 2 3; do
    hold "$home" "race-a$n"
    hold "$home" "race-b$n"
    out=$(printf '%s\n' "R$n | Which? | a -- x | b -- y" "S$n | What? | c -- x | d -- y" \
      | compare_open "$home" --title "Race $n" --short "Race" --gate "R$n=race-a$n" --gate "S$n=race-b$n" 2>&1) \
      || fail "open failed: $out"
    id=$(id_of "$out")
    printf 'R%s=a\n' "$n" | ask "$home" answered "$id" --choices-only > "$home/answered" 2>&1 &
    a_status=$!
    ask "$home" revise "$id" --title "Race $n again" > "$home/revised" 2>&1 &
    r_status=$!
    wait "$a_status"; a_status=$?
    wait "$r_status"; r_status=$?
    expect_code 0 "$r_status" "revise: $(cat "$home/revised")"
    newest=$(id_of "$(cat "$home/revised")")
    if [ "$a_status" = 0 ]; then
      # The answer came first (a gate of its own, so it closed) or the version did.
      assert_contains "$(cat "$home/answered")" "gate race-a$n: closed" "an accepted answer is acted on"
      assert_equals 'done' "$(task_state "$home" "race-a$n")" "and stays"
    else
      assert_equals open "$(view_of "$home" "$newest" '.cards[] | select(.key == "R'"$n"'") | .state')" \
        "a refused answer leaves the new version open"
      assert_equals yes "$(task_held "$home" "race-a$n")" "and the call held"
    fi
  done
  pass "an answer against a new version: it is recorded or refused, never lost"
}

fm_test_run \
  test_the_captains_own_words_are_the_words_of_that_answer_only \
  test_a_draft_goes_on_to_sent_or_to_a_new_draft \
  test_an_answer_and_a_new_version_never_lose_each_other \
  test_a_new_version_keeps_the_answer_that_waits_and_the_talk \
  test_a_changed_question_or_a_full_gate_starts_open \
  test_what_revise_refuses \
  test_a_worker_revises_only_its_own_card \
  test_the_approved_words_go_out_once \
  test_a_saved_draft_is_asked_about_and_a_new_place_drops_it \
  test_a_sent_message_stays_sent_when_its_close_fails \
  test_a_closed_or_commented_message_is_not_taken \
  test_words_in_the_chat_never_stand_for_a_press \
  test_an_answer_taken_back_opens_the_whole_card_again \
  test_taking_back_keeps_a_pressed_answer_and_finds_a_free_key \
  test_waiting_names_a_text_nothing_was_recorded_for \
  test_guide_notes_list_what_a_card_missed \
  test_a_question_reaches_the_leader_once_and_is_never_an_answer \
  test_a_running_worker_gets_it_in_its_task_inbox \
  test_chat_refuses_what_is_not_the_captains_to_say \
  test_messages_at_once_take_one_number_each \
  test_say_answers_once_and_a_worker_only_its_own \
  test_words_settle_only_a_plain_question \
  test_waiting_lists_and_hands_over_what_was_never_handed_over \
  test_every_version_keeps_one_talk_and_words_reach_only_their_own \
  test_a_cut_settle_is_finished_by_the_same_choice \
  test_a_reader_that_was_not_woken_is_tried_again \
  test_a_repeat_hands_over_a_message_that_was_only_kept \
  test_a_note_already_in_the_inbox_is_found_after_a_new_version \
  test_a_worker_leased_to_the_other_actor_is_asked_through_the_leader \
  test_once_writes_one_inbox_record_and_types_nothing \
  test_a_talk_named_outside_the_cards_own_chain_is_not_followed \
  test_words_never_pick_a_choice_that_keeps_the_call_open \
  test_a_settle_cut_before_closing_closes_on_the_repeat \
  test_a_question_shared_with_work_and_a_revised_workers_card \
  test_the_drain_shows_a_question_left_fifteen_minutes \
  test_the_write_lock_holds_answers_but_never_a_question
