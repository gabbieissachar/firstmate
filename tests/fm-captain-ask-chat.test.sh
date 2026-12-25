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
message_card() {  # <home> [<task> [<key> [<open args>...]]]
  local home=$1 task=${2:-ask-a} key=${3:-B1} out
  shift "$(($# < 3 ? $# : 3))"
  printf '%s\n' '{"short":"Msg","why":"w","message":{"text":"Hello team,\nWe ship Friday.\n\n","to":"team","place":"#general","readers":"all"}}' \
    > "$home/message.json"
  out=$(printf '%s | Send it?\n' "$key" | ask "$home" open --title "Msg" --form words --card-file "$home/message.json" \
    --gate "$key=$task" --checked "$@" 2>&1) || fail "open failed: $out"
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
  out=$(printf 'F1 | Send more? | yes | no\n' | ask "$home" open --title "More" --gate F1=ask-a 2>&1) \
    && fail "no card on a call that still asks what the message asked: $out"
  assert_contains "$out" "went out at" "and says why"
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
  out=$(printf 'C1=not yet\n' | ask "$home" answered "$id" 2>&1) && fail "nor is another choice of a work card: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded"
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

test_a_taken_back_card_keeps_each_answer_on_its_own_question() {
  local home id out next
  home=$(chat_home own-question)
  # The questions are not in the order of their letters.
  out=$(printf '%s\n' 'E1 | Which store? | local -- fast | cloud -- shared' \
    'E2 | Which name? | short -- brief | long -- clear' 'C1 | Which day? | monday -- m | friday -- f' \
    | compare_open "$home" --title "Three" --short "Three" --gate E1=ask-a --gate E2=ask-a --gate C1=ask-b 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'E1=cloud; C1=monday') || fail "answered failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'E1=cloud,E2=null,C1=null' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.key)=\(.value)"] | join(",")')" \
    "the answer stays on the question it was given on"
  pass "bring-back --card: each answer stays on its own question"
}

test_a_taken_back_question_never_gets_a_key_its_card_had() {
  local home id next out
  home=$(chat_home had-key)
  hold "$home" ask-c
  # A closed question of the card holds A1, and another card took C1 since.
  out=$(printf '%s\n' 'A1 | Delete the archive? | yes -- y | no -- n' 'C1 | Delete the store? | yes -- y | no -- n' \
    | compare_open "$home" --title "Two" --short "Two" --gate A1=ask-a --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'A1=yes; C1=no') || fail "answered failed: $out"
  out=$(printf 'C1 | Elsewhere? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Else" --short "Else" --gate C1=ask-c 2>&1) || fail "open failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'Delete the store?=null' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.question)=\(.value)"] | join(",")')" \
    "the question taken back is open, without another question's answer"

  # The same on work: the go taken back is not pressed by any other answer.
  home=$(chat_home had-key-work)
  hold "$home" ask-c
  out=$(printf '%s\n' 'A1 | Keep a backup? | yes | no' 'C1 | Start the deletion? | yes* | no' 'C2 | Which day? | mo | tu' \
    | work_open "$home" --title "Del" --short "Del" --gate A1=ask-a --gate C1=work-row --gate C2=work-row \
      --go C1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'A1=yes; C1=yes; C2=mo') || fail "answered failed: $out"
  out=$(printf 'C1 | Elsewhere? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Else" --short "Else" --gate C1=ask-c 2>&1) || fail "open failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  out=$(press "$home" "$next" 'C2=tu') || fail "answered failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "the go taken back starts nothing: $out"

  # Nor a key of a question an earlier version has already dropped.
  home=$(chat_home had-key-dropped)
  hold "$home" ask-c
  out=$(printf '%s\n' 'A1 | Delete the archive? | yes -- y | no -- n' 'C1 | Delete the store? | yes -- y | no -- n' \
    'C2 | Which day? | mo -- m | tu -- t' \
    | compare_open "$home" --title "Three" --short "Three" --gate A1=ask-a --gate C1=ask-b --gate C2=ask-b 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'A1=yes') || fail "answered failed: $out"
  next=$(new_version "$home" revise "$id" --title "Two")
  out=$(press "$home" "$next" 'C1=no; C2=mo') || fail "answered failed: $out"
  out=$(printf 'C1 | Elsewhere? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Else" --short "Else" --gate C1=ask-c 2>&1) || fail "open failed: $out"
  out=$(ask "$home" bring-back "$next" --key C2 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'false' "$(view_of "$home" "$next" 'any(.cards[]; .key == "A1")')" "A1 stays its first question's key"
  pass "bring-back --card: a renamed question never takes a key its card had"
}

test_chat_words_never_complete_the_answers_that_start_work() {
  local home id out
  # The other answer on the work itself.
  home=$(chat_home words-complete)
  out=$(printf '%s\n' 'E1 | Start it? | yes -- now* | no -- wait' 'E2 | How long? | short -- s | long -- l' \
    | compare_open "$home" --title "Work" --short "Work" --gate E1=work-row --gate E2=work-row --go E1=yes 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'E1=yes') || fail "answered failed: $out"
  send_chat "$home" "$id" r1 "$(message 'would E2=short cost less?')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "A little." >/dev/null || fail "say failed"
  out=$(printf 'E2=short\n' | ask "$home" answered "$id" 2>&1) && fail "words start no work: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"

  # A second question on a call whose first one names the work.
  home=$(chat_home words-complete-also)
  out=$(printf '%s\n' 'F1 | Start it? | yes -- now* | no -- wait' 'F2 | How long? | short -- s | long -- l' \
    | compare_open "$home" --title "Also" --short "Also" --gate F1=ask-b --also F1=work-row --gate F2=ask-b \
      --go F1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'F1=yes') || fail "answered failed: $out"
  send_chat "$home" "$id" r1 "$(message 'would F2=short cost less?')" >/dev/null || fail "chat failed"
  assert_not_contains "$(note_body "$home")" "--settles F2" "the note offers no settling of it"
  out=$(say_to "$home" "$id" 1 "Short." --settles F2=short) && fail "nor do words settle it: $out"
  assert_contains "$out" "needs the button" "and says why"
  say_to "$home" "$id" 1 "A little." >/dev/null || fail "say failed"
  out=$(printf 'F2=short\n' | ask "$home" answered "$id" 2>&1) && fail "words start no work through --also: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  pass "answered: words from a card's chat never complete the answers that start work"
}

test_taking_back_refuses_when_the_work_it_released_asks_something_else() {
  local home id out before
  home=$(chat_home also-changed)
  out=$(printf 'B1 | Drop the old table? | yes* | no\n' \
    | work_open "$home" --title "Drop" --short "Drop" --gate B1=ask-a --also B1=work-row --go B1=yes 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'B1=yes') || fail "answered failed: $out"
  assert_equals no "$(task_held "$home" work-row)" "the work is released"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold work-row --reason "may we drop the old table" >/dev/null \
    || fail "hold failed"
  before=$(records_in "$home")
  out=$(ask "$home" bring-back "$id" --key B1 --card 2>&1) && fail "the old question cannot release it: $out"
  assert_contains "$out" "work-row is now held for another reason" "and names the call"
  assert_equals "$before" "$(records_in "$home")" "no new card"
  assert_equals "done" "$(task_state "$home" ask-a)" "and nothing else was held again"
  pass "bring-back --card: refused when work named by --also asks something else now"
}

# Two cards, one a question and one that starts work, then one card that asks
# all of it again in their place. Prints "<question card> <work card> <new card>".
two_cards_become_one() {  # <home> <values for the new card>
  local home=$1 out one two
  out=$(printf 'A1 | Keep a backup? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Backup" --short "Backup" --gate A1=ask-a 2>&1) || fail "open failed: $out"
  one=$(id_of "$out")
  out=$(printf '%s\n' 'C1 | Start the deletion? | yes* | no' 'C2 | Which day? | mo | tu' \
    | work_open "$home" --title "Del" --short "Del" --gate C1=work-row --gate C2=work-row --go C1=yes 2>&1) \
    || fail "open failed: $out"
  two=$(id_of "$out")
  press "$home" "$two" 'C1=yes' >/dev/null || fail "answered failed"
  out=$(printf '%s\n' 'A1 | Keep a backup? | yes | no' 'C1 | Start the deletion? | yes* | no' 'C2 | Which day? | mo | tu' \
    | work_open "$home" --title "All" --short "All" --gate A1=ask-a --gate C1=work-row --gate C2=work-row \
      --go C1=yes --revises "$one#A1" --revises "$two#C1" --revises "$two#C2" 2>&1) || fail "open failed: $out"
  out=$(id_of "$out")
  press "$home" "$out" "$2" >/dev/null || fail "answered failed"
  printf '%s %s %s\n' "$one" "$two" "$out"
}

test_taking_back_a_card_that_replaced_two_moves_no_answer() {
  local home one two id out next day
  home=$(chat_home merged)
  read -r one two id <<< "$(two_cards_become_one "$home" 'A1=yes; C1=yes')"
  out=$(ask "$home" bring-back "$two" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'Start the deletion?=null,Which day?=null' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.question)=\(.value)"] | join(",")')" \
    "the go taken back comes with no other question's answer"
  assert_equals false "$(view_of "$home" "$next" 'any(.cards[]; .key == "A1")')" \
    "nor under the key of a question the card had"
  day=$(view_of "$home" "$next" '.cards[] | select(.question == "Which day?") | .key')
  out=$(press "$home" "$next" "$day=tu") || fail "answered failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "so the day alone starts nothing"
  pass "bring-back --card: after two cards became one, no answer moves to another question"
}

test_taking_back_opens_the_question_answered_not_the_one_under_its_key() {
  local home id out next
  home=$(chat_home reused-key)
  hold "$home" ask-c
  out=$(printf '%s\n' 'A1 | Keep a backup? | yes -- y | no -- n' 'C1 | Delete the store? | yes -- y | no -- n' \
    | compare_open "$home" --title "Two" --short "Two" --gate A1=ask-a --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'C1=no') || fail "answered failed: $out"
  # The next card asks another question under the key that is free again.
  out=$(printf '%s\n' 'A1 | Keep a backup? | yes -- y | no -- n' 'C1 | Delete the archive now? | yes -- y | no -- n' \
    | compare_open "$home" --title "Next" --short "Next" --gate A1=ask-a --gate C1=ask-c --revises "$id#A1" 2>&1) \
    || fail "open failed: $out"
  next=$(id_of "$out")
  out=$(press "$home" "$next" 'C1=yes') || fail "answered failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'Delete the store?=null@ask-b-back' \
    "$(view_of "$home" "$next" '[.cards[] | select(.question != "Keep a backup?") | "\(.question)=\(.value)@\(.gate.task)"] | join(",")')" \
    "the question whose answer was taken back is open again"
  assert_equals "done" "$(task_state "$home" ask-c)" "and the other call stays closed"

  # The other question still waits for an answer: two questions, one key.
  home=$(chat_home reused-key-live)
  hold "$home" ask-c
  out=$(printf '%s\n' 'A1 | Keep a backup? | yes -- y | no -- n' 'C1 | Delete the store? | yes -- y | no -- n' \
    | compare_open "$home" --title "Two" --short "Two" --gate A1=ask-a --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'C1=no') || fail "answered failed: $out"
  out=$(printf '%s\n' 'C1 | Delete the archive now? | yes -- y | no -- n' \
    | compare_open "$home" --title "Next" --short "Next" --gate C1=ask-c --revises "$id#A1" 2>&1) \
    || fail "open failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card 2>&1) && fail "one card cannot hold both: $out"
  assert_contains "$out" "bring-back $id --gate ask-b" "and the way on is named"
  assert_equals "done" "$(task_state "$home" ask-b)" "nothing was held again"
  pass "bring-back --card: the question taken back is the one answered, not one that reused its key"
}

test_taking_back_follows_a_question_to_its_new_key() {
  local home id out again
  home=$(chat_home moved-key)
  hold "$home" ask-c
  out=$(printf '%s\n' 'C1 | Delete the store? | yes -- y | no -- n' 'C2 | Which day? | mo -- m | tu -- t' \
    | compare_open "$home" --title "Two" --short "Two" --gate C1=ask-a --gate C2=ask-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'C1=yes; C2=mo') || fail "answered failed: $out"
  out=$(printf 'C1 | Elsewhere? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Else" --short "Else" --gate C1=ask-c 2>&1) || fail "open failed: $out"
  # Taking the day back reopens the call, and the other question takes a new key.
  out=$(ask "$home" bring-back "$id" --key C2 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  again=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'Delete the store?=null,Which day?=null' \
    "$(view_of "$home" "$again" '[.cards[] | "\(.question)=\(.value)"] | sort | join(",")')" \
    "each question is asked once"
  pass "bring-back --card: a question that moved to another key is not asked twice"
}

test_a_brought_back_row_held_for_something_else_takes_no_old_question() {
  local home id out before next
  home=$(chat_home reheld)
  out=$(printf 'B1 | Keep the store? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "One" --short "One" --gate B1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'B1=yes') || fail "answered failed: $out"
  out=$(ask "$home" bring-back "$id" --gate ask-b 2>&1) || fail "bring-back failed: $out"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold ask-b-back --reason "may we drop the old table" >/dev/null \
    || fail "hold failed"
  before=$(records_in "$home")
  out=$(ask "$home" bring-back "$id" --key B1 --card 2>&1) && fail "the old question cannot close it: $out"
  assert_contains "$out" "ask-b-back is now held for another reason" "and names the row"
  assert_equals "$before" "$(records_in "$home")" "no new card"
  assert_equals yes "$(task_held "$home" ask-b-back)" "the new question stays held"

  # The same for a row a run cut before its event left behind.
  grep -v '"event":"brought_back"' "$home/state/ask-records/$id.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$id.events"
  out=$(ask "$home" bring-back "$id" --key B1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'ask-b-back2' "$(view_of "$home" "$next" '.cards[0].gate.task')" "the old question takes a row of its own"
  pass "bring-back --card: a row held again for something else never takes the old question"
}

test_words_close_no_call_past_what_the_captain_said_since() {
  local home id out
  home=$(chat_home words-stale)
  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'C2 | Which day? | mo -- m | tu -- t' \
    | compare_open "$home" --title "One" --short "One" --gate C1=ask-b --gate C2=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'one')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "One." --settles C1=one >/dev/null || fail "settle failed"
  send_chat "$home" "$id" r2 "$(message 'no wait, not one, the second')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 4 "Press it, then." ) || fail "say failed: $out"
  send_chat "$home" "$id" r3 "$(message 'and monday')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 6 "Monday." --settles C2=mo) && fail "words close nothing past what was said: $out"
  assert_contains "$out" "presses the button" "and says the way on"
  out=$(say_to "$home" "$id" 6 "Monday, press both.") || fail "a plain answer goes on: $out"
  out=$(printf 'C2=mo\n' | ask "$home" answered "$id" 2>&1) && fail "nor does a keyed reply: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  out=$(printf 'C1=two; C2=mo\n' | ask "$home" answered "$id" 2>&1) || fail "a reply naming both is taken: $out"
  assert_contains "$out" "gate ask-b: closed" "and closes it"

  # Each message picking one question still closes the call, also over three.
  home=$(chat_home words-in-turn)
  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'C2 | Which day? | mo -- m | tu -- t' \
    'C3 | How long? | short -- s | long -- l' \
    | compare_open "$home" --title "All" --short "All" --gate C1=ask-b --gate C2=ask-b --gate C3=ask-b 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'one')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "One." --settles C1=one >/dev/null || fail "settle failed"
  send_chat "$home" "$id" r2 "$(message 'and monday')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 4 "Monday." --settles C2=mo >/dev/null || fail "settle failed"
  send_chat "$home" "$id" r3 "$(message 'long, please')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 7 "Long." --settles C3=long) || fail "settle failed: $out"
  assert_contains "$out" "gate ask-b: closed" "the call closes"
  pass "words: a call is never closed with a choice the captain wrote again after"
}

test_close_waits_while_the_captain_wrote_after_the_words() {
  local home id out
  home=$(chat_home close-stale)
  id=$(cut_settle "$home")
  send_chat "$home" "$id" r2 "$(message 'no wait, not one, two')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 2 "Press two, then." >/dev/null || fail "say failed"
  out=$(ask "$home" close "$id" --gate ask-b 2>&1) && fail "close finishes nothing the captain took back: $out"
  assert_contains "$out" "presses the button" "and says the way on"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  # With nothing said since, the leader's close still finishes it.
  home=$(chat_home close-fresh)
  id=$(cut_settle "$home")
  out=$(ask "$home" close "$id" --gate ask-b 2>&1) || fail "close failed: $out"
  assert_equals "done" "$(task_state "$home" ask-b)" "the call is closed"
  pass "close: an answer by words the captain wrote after is left to the button"
}

test_a_repeat_closes_no_call_on_words_the_captain_wrote_after() {
  local home id out next changes seq
  home=$(chat_home cut-carry-stale)
  id=$(store_card "$home")
  out=$(send_chat "$home" "$id" r1 "$(message 'the local one')") || fail "chat failed: $out"
  seq=$(printf '%s' "$out" | jq -r .seq)
  say_to "$home" "$id" "$seq" "Local." --settles B1=local >/dev/null || fail "settle failed"
  out=$(send_chat "$home" "$id" r2 "$(message 'no wait, not local')") || fail "chat failed: $out"
  seq=$(printf '%s' "$out" | jq -r .seq)
  say_to "$home" "$id" "$seq" "Press it, then." >/dev/null || fail "say failed"
  changes=$(change_file "$home" '{"advice":"Take the second."}')
  next=$(new_version "$home" revise "$id" --card-file "$changes")
  grep -v -e '"event":"card_answered"' -e '"event":"replied"' "$home/state/ask-records/$next.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$next.events"
  out=$(press "$home" "$next" 'B2=short') || fail "answered failed: $out"
  out=$(ask "$home" revise "$id" --card-file "$changes" 2>&1) || fail "the repeat failed: $out"
  assert_not_contains "$out" "gate ask-a: closed" "the copy completes nothing the captain took back"
  assert_equals yes "$(task_held "$home" ask-a)" "the call stays held"
  out=$(press "$home" "$next" 'B1=cloud') || fail "answered failed: $out"
  assert_contains "$out" "gate ask-a: closed" "and the captain's own press closes it"
  pass "revise: a repeat closes no call on words the captain wrote after"
}

test_words_naming_a_questions_earlier_key_never_stand_for_a_press() {
  local home id out next key
  home=$(chat_home renamed-guard)
  hold "$home" ask-c
  out=$(printf 'E1 | Start it? | yes* | no\n' | work_open "$home" --title "Work" --short "Work" --gate E1=work-row \
    --go E1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'would E1=yes cost much?')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "A little." >/dev/null || fail "say failed"
  out=$(press "$home" "$id" 'E1=yes') || fail "answered failed: $out"
  out=$(printf 'E1 | Elsewhere? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Else" --short "Else" --gate E1=ask-c 2>&1) || fail "open failed: $out"
  out=$(ask "$home" bring-back "$id" --key E1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  key=$(view_of "$home" "$next" '.cards[0].key')
  assert_equals false "$([ "$key" = E1 ] && echo true || echo false)" "the question has a new key"
  out=$(printf '%s=yes\n' "$key" | ask "$home" answered "$next" 2>&1) && fail "the old words start nothing: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  pass "answered: words naming the key a question had before never stand for a press"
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

# A card of one question of a fixed kind; prints its id.
fixed_card() {  # <home> <form> <key> <task> <card-json>
  local home=$1 out
  printf '%s\n' "$5" > "$home/fixed.json"
  out=$(printf '%s | Go?\n' "$3" | ask "$home" open --title "Card $3" --form "$2" --card-file "$home/fixed.json" \
    --gate "$3=$4" --checked 2>&1) || fail "open failed: $out"
  id_of "$out"
}

test_words_from_the_chat_never_stand_for_a_choice_code_wrote() {
  local home msg low settled mine id line typed out
  home=$(chat_home fixed-words)
  hold "$home" ask-c
  hold "$home" ask-d
  msg=$(message_card "$home" ask-a B1)
  settled=$(fixed_card "$home" settled C1 ask-b '{"short":"Done","why":"w","q":{"C1":{"because":"merged"}}}')
  mine=$(fixed_card "$home" you D1 ask-c '{"short":"You","why":"w","steps":[{"text":"sign in"}],"check":"you see it"}')
  low=$(message_card "$home" ask-d E1)
  for line in "$msg|B1=send it for me|B1=send it for me" "$settled|C1=close it|C1=close it" \
    "$mine|D1=done|D1=done" "$low|e1 = send it for me|E1=send it for me"; do
    IFS='|' read -r id line typed <<< "$line"
    send_chat "$home" "$id" "r-${typed%%=*}" "$(message "$line")" >/dev/null || fail "chat failed"
    say_to "$home" "$id" 1 "Please press the button." >/dev/null || fail "say failed"
    out=$(printf '%s\n' "$typed" | ask "$home" answered "$id" 2>&1) && fail "words from the chat are refused: $out"
    assert_contains "$out" "presses the button" "and says why: $typed"
    assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded for $typed"
  done
  assert_equals yes "$(task_held "$home" ask-b)" "the settled call stays held"
  out=$(ask "$home" take-text "$msg" 2>&1) && fail "nothing was approved"
  out=$(press "$home" "$msg" 'B1=send it for me') || fail "the button still answers: $out"
  ask "$home" take-text "$msg" >/dev/null || fail "and then the text comes out"
  pass "answered: words from a card's chat never stand for a choice code wrote"
}

test_a_repeat_of_not_what_i_meant_keeps_the_press_that_followed() {
  local home id next out
  home=$(chat_home repeat-back)
  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "One" --short "One" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'two')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 1 "Two." --settles C1=two) || fail "settle failed: $out"
  next=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null | tail -1 | jq -r .id)
  out=$(press "$home" "$next" 'C1=one') || fail "answered failed: $out"
  assert_contains "$out" "gate ask-b-back: closed" "the captain's press closes the new call"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "the repeat failed: $out"
  assert_equals "$next" "$(printf '%s\n' "$out" | tail -1 | jq -r .id)" "a repeat prints the same card"
  assert_equals 2 "$(records_in "$home")" "and makes no third version"
  assert_equals "" "$(task_state "$home" ask-b-back-back)" "and holds no new row"
  assert_equals 'answered one' "$(view_of "$home" "$next" '.cards[0] | "\(.state) \(.value)"')" "the press stands"
  assert_equals 1 "$(talk_of_record "$home" "$id" 'map(select(.kind == "taken-back")) | length')" \
    "and the talk says it once"
  pass "bring-back --card: a late repeat leaves the answer that followed"
}

test_a_call_held_for_another_reason_takes_no_new_version() {
  local home id back draft out
  home=$(chat_home reworded)
  hold "$home" ask-c
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B1=cloud') || fail "answered failed: $out"
  hold "$home" ask-a "may the production database be deleted"
  out=$(ask "$home" revise "$id" --title "Store two" 2>&1) && fail "no version of a call that asks something else: $out"
  assert_contains "$out" "held for another reason" "and says why"
  assert_equals 1 "$(records_in "$home")" "no record was made"
  assert_equals yes "$(task_held "$home" ask-a)" "the call stays held"

  out=$(printf '%s\n' 'C1 | Which store? | local -- fast | cloud -- shared' 'C2 | Which name? | short -- s | long -- l' \
    | compare_open "$home" --title "Two" --short "Two" --gate C1=ask-b --gate C2=ask-b 2>&1) || fail "open failed: $out"
  back=$(id_of "$out")
  send_chat "$home" "$back" r1 "$(message 'cloud please')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$back" 1 "Cloud." --settles C1=cloud) || fail "settle failed: $out"
  hold "$home" ask-b "may the archive be deleted"
  out=$(ask "$home" bring-back "$back" --key C1 --card 2>&1) && fail "nor through bring-back: $out"
  assert_contains "$out" "held for another reason" "with the same reason"
  assert_equals 2 "$(records_in "$home")" "no record was made"

  draft=$(message_card "$home" ask-c D1)
  out=$(press "$home" "$draft" 'D1=save as a draft') || fail "answered failed: $out"
  ask "$home" take-text "$draft" >/dev/null || fail "take-text failed"
  hold "$home" ask-c "may the branch be deleted"
  out=$(ask "$home" drafted "$draft" --link https://x.example/d 2>&1) && fail "nor through drafted: $out"
  assert_contains "$out" "held for another reason" "with the same reason again"
  assert_equals 3 "$(records_in "$home")" "no record was made"
  pass "a new version: refused when the call is now held for another reason"
}

test_sent_leaves_a_call_that_changed_since_the_card() {
  local home first second third out status
  home=$(chat_home sent-changed)
  hold "$home" ask-c
  first=$(message_card "$home" ask-a B1)
  out=$(press "$home" "$first" 'B1=send it for me') || fail "answered failed: $out"
  hold "$home" ask-a "may we delete the archive"
  out=$(ask "$home" take-text "$first" 2>&1) && fail "nothing goes out for a call that asks something else: $out"
  assert_contains "$out" "held for another reason" "and says why"
  assert_not_contains "$(events_of "$home" "$first")" '"text_taken"' "nothing was taken"

  second=$(message_card "$home" ask-b C1)
  out=$(press "$home" "$second" 'C1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$second" >/dev/null || fail "take-text failed"
  hold "$home" ask-b "may we delete the archive"
  out=$(ask "$home" sent "$second" --link https://x.example/s 2>&1); status=$?
  expect_code 1 "$status" "the call was not closed: $out"
  assert_contains "$out" "gate ask-b: not closed" "and says so"
  assert_contains "$(events_of "$home" "$second")" '"event":"sent"' "the link is recorded"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"

  third=$(message_card "$home" ask-c D1)
  out=$(press "$home" "$third" 'D1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$third" >/dev/null || fail "take-text failed"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" update ask-c --kind ship >/dev/null || fail "update failed"
  out=$(ask "$home" sent "$third" --link https://x.example/t 2>&1); status=$?
  expect_code 1 "$status" "work is not released by sent: $out"
  assert_contains "$out" "gate ask-c: not closed" "and says so"
  assert_equals yes "$(task_held "$home" ask-c)" "the work stays held"
  pass "sent: the link is recorded, and a call that changed since is left alone"
}

# The states of a new version's first two cards, after pressing the first.
press_then_revise() {  # <home> <id> <reply> <revise args...>   (stdin passes through)
  local home=$1 id=$2 out next
  out=$(press "$home" "$id" "$3" </dev/null) || fail "answered failed: $out"
  shift 3
  next=$(new_version "$home" revise "$id" "$@")
  view_of "$home" "$next" '[.cards[].state] | join(" ")'
}

# A compare card of two questions on one call, with a table row under the first.
table_card() {  # <home> <key1> <key2> <task> [<extra json for the row of cloud>]
  local home=$1 out
  jq -n -c --arg k "$2" --argjson more "${5:-{\}}" \
    '{why: "w", advice: "Take the first.", q: {($k): {choices: {cloud: ({gets: "shared", gives: "a fee"} + $more)}}}}' \
    > "$home/table.json"
  out=$(printf '%s\n' "$2 | Which store? | local -- fast* | cloud -- shared" "$3 | Which name? | short -- s | long -- l" \
    | ask "$home" open --form compare --card-file "$home/table.json" --title "Store $2" --short "Store" \
      --gate "$2=$4" --gate "$3=$4" 2>&1) || fail "open failed: $out"
  id_of "$out"
}

test_an_answer_stays_behind_when_what_it_stands_for_changed() {
  local home id out
  home=$(chat_home stands-for)
  for out in ask-c ask-d ask-e ask-f; do hold "$home" "$out"; done
  printf '%s\n' '{"short":"Done","why":"w","q":{"C1":{"because":"merged on Monday"},"C2":{"because":"released"}}}' \
    > "$home/done.json"
  out=$(printf 'C1 | Close it?\nC2 | And this?\n' | ask "$home" open --title "Done" --form settled \
    --card-file "$home/done.json" --gate C1=ask-a --gate C2=ask-a --checked 2>&1) || fail "open failed: $out"
  assert_equals 'open open' "$(press_then_revise "$home" "$(id_of "$out")" 'C1=close it' --card-file \
    "$(change_file "$home" '{"q":{"C1":{"because":"nothing was merged, but the branch is old"}}}')")" \
    "another proof asks again"

  id=$(table_card "$home" B1 B2 ask-b)
  assert_equals 'open open' "$(press_then_revise "$home" "$id" 'B1=cloud' --card-file \
    "$(change_file "$home" '{"q":{"B1":{"choices":{"cloud":{"gives":"the local copies and 500 a month"}}}}}')")" \
    "another row for the picked choice asks again"

  id=$(table_card "$home" D1 D2 ask-c)
  assert_equals 'open open' "$(printf 'D1 | Which store? | local -- fast* | cloud -- deletes the local copies\n' \
    | press_then_revise "$home" "$id" 'D1=cloud' -)" "another note on the picked choice asks again"

  printf '\211PNG\r\n\032\nfirst' > "$home/one.png"
  cp "$home/one.png" "$home/same.png"
  printf '\211PNG\r\n\032\nother' > "$home/two.png"
  id=$(table_card "$home" E1 E2 ask-d "{\"picture\":\"$home/one.png\"}")
  assert_equals 'answered open' "$(press_then_revise "$home" "$id" 'E1=cloud' --card-file \
    "$(change_file "$home" '{"why":"other"}')")" "the same picture, kept again, takes the answer along"
  id=$(table_card "$home" F1 F2 ask-e "{\"picture\":\"$home/one.png\"}")
  assert_equals 'answered open' "$(press_then_revise "$home" "$id" 'F1=cloud' --card-file \
    "$(change_file "$home" "{\"q\":{\"F1\":{\"choices\":{\"cloud\":{\"picture\":\"$home/same.png\"}}}}}")")" \
    "so does the same picture under another name"
  id=$(table_card "$home" G1 G2 ask-f "{\"picture\":\"$home/one.png\"}")
  assert_equals 'open open' "$(press_then_revise "$home" "$id" 'G1=cloud' --card-file \
    "$(change_file "$home" "{\"q\":{\"G1\":{\"choices\":{\"cloud\":{\"picture\":\"$home/two.png\"}}}}}")")" \
    "another picture asks again"

  hold "$home" ask-g
  printf '%s\n' '{"why":"w","advice":"Take the first.","q":{"H1":{"trade":["Save cost","Keep copies"],
    "choices":{"local":{"gets":"a","gives":"b","levels":["low","high"],"words":["x","y"]},
               "cloud":{"gets":"c","gives":"d","levels":["high","low"],"words":["z","w"]}}}}}' > "$home/trade.json"
  out=$(printf '%s\n' 'H1 | Which store? | local -- fast* | cloud -- shared' 'H2 | Which name? | short -- s | long -- l' \
    | ask "$home" open --form compare --card-file "$home/trade.json" --title "Trade" --short "Trade" \
      --gate H1=ask-g --gate H2=ask-g 2>&1) || fail "open failed: $out"
  assert_equals 'open open' "$(press_then_revise "$home" "$(id_of "$out")" 'H1=cloud' --card-file \
    "$(change_file "$home" '{"q":{"H1":{"trade":["Save cost","Lose copies"]}}}')")" \
    "other names on its table ask again"
  pass "revise: an answer goes along only while what it stands for is the same"
}

test_take_text_shows_the_note_and_takes_only_a_choice_the_card_offers() {
  local home id draft out
  home=$(chat_home take-note)
  id=$(message_card "$home")
  out=$(press "$home" "$id" $'B1=send it for me\nNote: but only after you change Friday to Monday') \
    || fail "answered failed: $out"
  ask "$home" take-text "$id" > "$home/taken" 2> "$home/err" || fail "take-text failed: $(cat "$home/err")"
  printf 'Hello team,\nWe ship Friday.\n\n' > "$home/own"
  cmp -s "$home/own" "$home/taken" || fail "stdout is the text and nothing else: $(od -c "$home/taken")"
  assert_contains "$(cat "$home/err")" "only after you change Friday to Monday" "the note is shown beside it"

  id=$(message_card "$home" ask-b C1)
  out=$(press "$home" "$id" 'C1=save as a draft') || fail "answered failed: $out"
  ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  draft=$(new_version "$home" drafted "$id" --link https://x.example/d)
  out=$(press "$home" "$draft" 'C1=send it for me') || fail "answered failed: $out"
  out=$(ask "$home" take-text "$draft" 2>&1) && fail "a choice the card does not offer approves nothing: $out"
  assert_contains "$out" "has not approved" "and says so"
  pass "take-text: the note comes with the text, and only an offered choice approves it"
}

test_a_cut_revision_closes_what_its_repeat_completes() {
  local home id next changes out
  home=$(chat_home cut-carry)
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B1=local') || fail "answered failed: $out"
  changes=$(change_file "$home" '{"advice":"Take the second."}')
  next=$(new_version "$home" revise "$id" --card-file "$changes")
  grep -v -e '"event":"card_answered"' -e '"event":"replied"' "$home/state/ask-records/$next.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$next.events"
  out=$(press "$home" "$next" 'B2=short') || fail "answered failed: $out"
  assert_contains "$out" "gate ask-a: waiting on B1" "the answer that goes along is not there yet"
  out=$(ask "$home" revise "$id" --card-file "$changes" 2>&1) || fail "the repeat failed: $out"
  assert_equals "$next" "$(id_of "$out")" "the same version"
  assert_contains "$out" "gate ask-a: closed" "both answers are there, so the call closes"
  assert_equals "done" "$(task_state "$home" ask-a)" "for good"
  pass "revise: a repeat closes the call its copy completes"
}

test_a_copy_never_starts_work_the_leader_left_waiting() {
  local home id out
  home=$(chat_home left-waiting)
  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'E1 | Start it? | yes* | no' \
    | work_open "$home" --title "Two" --short "Two" --gate C1=ask-b --gate E1=work-row --go E1=yes 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  : > "$home/state/.afk"
  out=$(press "$home" "$id" 'C1=one; E1=yes') && fail "no work is released while the captain is away: $out"
  assert_equals yes "$(task_held "$home" work-row)" "it stays held"
  out=$(ask "$home" close "$id" --gate work-row --no-start 2>&1) || fail "close failed: $out"
  rm "$home/state/.afk"
  out=$(ask "$home" bring-back "$id" --key C1 --card 2>&1) || fail "bring-back failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "taking another answer back starts nothing"
  out=$(ask "$home" bring-back "$id" --key C1 --card 2>&1) || fail "the repeat failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "nor does its repeat"
  pass "bring-back --card: a copied answer starts no work the leader left waiting"
}

test_a_cut_take_back_of_released_work_is_finished_by_its_repeat() {
  local home id next out
  home=$(chat_home cut-release)
  out=$(printf 'E1 | Start it? | yes* | no\n' \
    | work_open "$home" --title "Work" --short "Work" --gate E1=work-row --go E1=yes 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'E1=yes') || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: closed" "the work is released"
  cat > "$home/fakebin/jq" <<SH
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" != next-card ] || exit 1; done
exec $(command -v jq) "\$@"
SH
  chmod +x "$home/fakebin/jq"
  out=$(ask "$home" bring-back "$id" --key E1 --card 2>&1) && fail "the cut run writes no new card: $out"
  assert_equals yes "$(task_held "$home" work-row)" "the work is held again"
  assert_equals 1 "$(records_in "$home")" "and the card has no new version yet"
  rm "$home/fakebin/jq"
  out=$(ask "$home" bring-back "$id" --key E1 --card --json 2>/dev/null) || fail "the repeat failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'open' "$(view_of "$home" "$next" '.cards[0].state')" "the question is open again"
  assert_equals yes "$(task_held "$home" work-row)" "and the work stays held for it"
  pass "bring-back --card: a repeat finishes what a cut run left"
}

test_a_taken_back_card_leaves_out_a_call_that_asks_something_else() {
  local home id out next again
  home=$(chat_home leaves-out)
  hold "$home" ask-c
  hold "$home" ask-d
  out=$(printf '%s\n' 'B1 | Which store? | local -- fast | cloud -- shared' 'C1 | Which name? | short -- s | long -- l' \
    'D1 | Which day? | monday -- m | friday -- f' 'E1 | Which size? | small -- s | large -- l' \
    | compare_open "$home" --title "Four" --short "Four" --gate B1=ask-a --gate C1=ask-b --gate D1=ask-c \
      --gate E1=ask-d 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'C1=later') || fail "answered failed: $out"
  # Put off with a reason, closed and held again, and turned into work.
  hold "$home" ask-b "the name waits for the store"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" unhold ask-c >/dev/null || fail "unhold failed"
  sleep 1
  hold "$home" ask-c "asked again"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" update ask-d --kind ship >/dev/null || fail "update failed"
  out=$(send_chat "$home" "$id" r1 "$(message 'cloud please')") || fail "chat failed: $out"
  out=$(say_to "$home" "$id" 1 "Cloud." --settles B1=cloud) || fail "settle failed: $out"
  out=$(ask "$home" bring-back "$id" --key B1 --card --json 2>"$home/err") || fail "bring-back failed: $(cat "$home/err")"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'B1 open ask-a-back' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.key) \(.state) \(.gate.task)"] | join(",")')" \
    "the new card asks the question taken back, alone"
  for out in C1 D1 E1; do
    assert_contains "$(cat "$home/err")" "$out is left off the new card" "the leader is told about $out"
  done
  assert_equals 'Taken back: B1 = cloud' "$(talk_of_record "$home" "$id" '.[-1].text' | jq -r .)" "the talk says so"
  assert_contains "$(note_body "$home")" "was not what the captain meant" "the author is told"
  again=$(ask "$home" bring-back "$id" --key B1 --card --json 2>/dev/null) || fail "the repeat failed: $again"
  assert_equals "$next" "$(printf '%s\n' "$again" | tail -1 | jq -r .id)" "a repeat prints the same card"
  pass "bring-back --card: a call that asks something else now is left off the new card"
}

test_a_taken_back_work_card_is_written_when_no_work_is_left_on_it() {
  local home id out next
  home=$(chat_home no-work-left)
  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'E1 | Start it? | yes* | no' \
    | work_open "$home" --title "Two" --short "Two" --gate C1=ask-b --gate E1=work-row --go E1=yes 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'C1=one; E1=yes') || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: closed" "the work is released"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>"$home/err") || fail "bring-back failed: $(cat "$home/err")"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  assert_equals 'C1 open ask-b-back' \
    "$(view_of "$home" "$next" '[.cards[] | "\(.key) \(.state) \(.gate.task)"] | join(",")')" \
    "the question is open on a new card"
  assert_equals no "$(task_held "$home" work-row)" "the released work stays released"
  pass "bring-back --card: a work card whose work is done still takes a question back"
}

test_a_call_that_changed_after_its_message_takes_a_new_card() {
  local home first work also out status
  home=$(chat_home sent-new)
  hold "$home" ask-c
  hold "$home" ask-d
  hold "$home" ask-e
  first=$(message_card "$home" ask-a B1)
  out=$(press "$home" "$first" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$first" >/dev/null || fail "take-text failed"
  hold "$home" ask-a "may we delete the archive"
  out=$(ask "$home" sent "$first" --link https://x.example/s 2>&1); status=$?
  expect_code 1 "$status" "the call was not closed: $out"
  assert_contains "$out" "--revises $first#B1" "sent names the way on"
  out=$(ask "$home" revise "$first" --title x 2>&1) && fail "a sent message gets no new version"
  assert_contains "$out" "--revises $first#" "and names the way on"
  out=$(ask "$home" close "$first" --gate ask-a 2>&1) && fail "close does not stand for a new card: $out"
  assert_contains "$out" "open a new card on it" "close names the way on"
  assert_not_contains "$out" "take-text" "not a step that refuses"
  out=$(printf 'F1 | Delete it? | yes | no\n' | ask "$home" open --title "Archive" --gate F1=ask-a 2>&1) \
    || fail "a card without a card file opens: $out"

  work=$(message_card "$home" ask-b C1)
  out=$(press "$home" "$work" 'C1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$work" >/dev/null || fail "take-text failed"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" update ask-b --kind ship >/dev/null || fail "update failed"
  out=$(ask "$home" sent "$work" --link https://x.example/t 2>&1) && fail "work is not released by sent: $out"
  out=$(printf 'G1 | Start it? | yes* | no\n' \
    | work_open "$home" --title "Start" --short "Start" --gate G1=ask-b --go G1=yes 2>&1) \
    || fail "a call that became work takes a new card: $out"

  also=$(message_card "$home" ask-c D1 --also D1=ask-d)
  out=$(press "$home" "$also" 'D1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$also" >/dev/null || fail "take-text failed"
  hold "$home" ask-d "may we delete the archive"
  out=$(ask "$home" sent "$also" --link https://x.example/u 2>&1); status=$?
  expect_code 1 "$status" "one call was left held: $out"
  assert_contains "$out" "gate ask-d: not closed" "and it is named"
  assert_equals "done" "$(task_state "$home" ask-c)" "the call that still asks what was sent is closed"
  assert_equals yes "$(task_held "$home" ask-d)" "the changed one stays held"
  out=$(printf 'H1 | Delete it? | yes -- y | no -- n\n' \
    | compare_open "$home" --title "Also" --short "Also" --gate H1=ask-d 2>&1) || fail "and takes a new card: $out"

  also=$(message_card "$home" ask-e J1)
  out=$(press "$home" "$also" 'J1=send it for me') || fail "answered failed: $out"
  env_of "$home" "$ROOT/bin/fm-tasks-axi.sh" update ask-e --kind ship >/dev/null || fail "update failed"
  out=$(ask "$home" take-text "$also" 2>&1) && fail "nothing goes out for a call that became work: $out"
  assert_contains "$out" "piece of work" "and says why"
  assert_not_contains "$(events_of "$home" "$also")" '"text_taken"' "nothing was taken"
  pass "sent: a call that asks something else than the message did takes a new card"
}

# A work card of two questions on the work and one on another call.
left_card() {  # <home>
  local out
  out=$(printf '%s\n' 'E1 | Start it? | yes* | no' 'E2 | How long? | short -- s | long -- l' \
    'C1 | Which one? | one -- first | two -- second' \
    | work_open "$1" --title "Two" --short "Two" --gate E1=work-row --gate E2=work-row --go E1=yes --gate C1=ask-b 2>&1) \
    || fail "open failed: $out"
  id_of "$out"
}

test_work_left_not_started_stays_so_on_the_next_version() {
  local home id next out
  home=$(chat_home stays-left)
  id=$(left_card "$home")
  : > "$home/state/.afk"
  out=$(press "$home" "$id" 'E1=yes; E2=short; C1=one') && fail "no work is released while the captain is away: $out"
  out=$(ask "$home" close "$id" --gate work-row --no-start 2>&1) || fail "close failed: $out"
  rm "$home/state/.afk"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  out=$(press "$home" "$next" 'E2=short') || fail "answered failed: $out"
  assert_contains "$out" "still held, because it was left not started" "the same answer changes nothing"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  out=$(press "$home" "$next" 'E2=long') || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: closed" "a changed answer counts, as on the card before"

  # A run cut before its copies, with a press in between.
  home=$(chat_home stays-left-cut)
  id=$(left_card "$home")
  : > "$home/state/.afk"
  out=$(press "$home" "$id" 'E1=yes; E2=short; C1=one') && fail "no work is released while the captain is away: $out"
  out=$(ask "$home" close "$id" --gate work-row --no-start 2>&1) || fail "close failed: $out"
  rm "$home/state/.afk"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  grep -v -e '"card_answered"' -e '"gate_closed"' -e '"replied"' "$home/state/ask-records/$next.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$next.events"
  out=$(press "$home" "$next" 'E2=short') || fail "answered failed: $out"
  assert_contains "$out" "gate work-row: waiting on E1" "the answer that goes along is not there yet"
  out=$(ask "$home" bring-back "$id" --key C1 --card 2>&1) || fail "the repeat failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "the repeat starts nothing"
  out=$(press "$home" "$next" 'E2=short') || fail "answered failed: $out"
  assert_contains "$out" "still held, because it was left not started" "and it says so"
  assert_equals yes "$(task_held "$home" work-row)" "the work stays held"
  pass "bring-back --card: work left not started stays so until an answer on it changes"
}

test_a_late_copy_leaves_work_to_the_leader() {
  local home id next out
  home=$(chat_home late-copy)
  id=$(left_card "$home")
  out=$(press "$home" "$id" 'E1=yes; C1=one') || fail "answered failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card --json 2>/dev/null) || fail "bring-back failed: $out"
  next=$(printf '%s\n' "$out" | tail -1 | jq -r .id)
  grep -v -e '"card_answered"' -e '"replied"' "$home/state/ask-records/$next.events" > "$home/cut"
  cat "$home/cut" > "$home/state/ask-records/$next.events"
  out=$(press "$home" "$next" 'E2=short') || fail "answered failed: $out"
  out=$(ask "$home" bring-back "$id" --key C1 --card 2>&1) || fail "the repeat failed: $out"
  assert_equals yes "$(task_held "$home" work-row)" "a repeat starts no work"
  assert_contains "$(ask "$home" missing 2>/dev/null)" $'work-row\tanswer-waiting' "the leader is told it waits"
  pass "bring-back --card: a call that holds work is never closed by a repeat"
}

test_chat_words_close_no_question_of_a_work_card() {
  local home id out typed
  home=$(chat_home work-words)
  out=$(printf '%s\n' 'C1 | Which one? | one -- first | two -- second' 'E1 | Start it? | yes* | no' \
    | work_open "$home" --title "Two" --short "Two" --gate C1=ask-b --gate E1=work-row --go E1=yes 2>&1) \
    || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'C1=one')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "Please press the button." >/dev/null || fail "say failed"
  for typed in C1=one C1=two; do
    out=$(printf '%s\n' "$typed" | ask "$home" answered "$id" 2>&1) && fail "words from the chat are refused: $out"
    assert_contains "$out" "presses the button" "and says why: $typed"
  done
  assert_not_contains "$(events_of "$home" "$id")" '"card_answered"' "nothing was recorded"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  pass "answered: words from a work card's chat close none of its questions"
}

test_chat_words_never_replace_an_answer_given_by_button() {
  local home id out
  home=$(chat_home replace-press)
  id=$(store_card "$home")
  out=$(press "$home" "$id" 'B1=local') || fail "answered failed: $out"
  send_chat "$home" "$id" r1 "$(message 'would B1=cloud cost more?')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 1 "Yes, a fee." >/dev/null || fail "say failed"
  out=$(printf 'B1=cloud\n' | ask "$home" answered "$id" 2>&1) && fail "words replace no press: $out"
  assert_contains "$out" "presses the button" "and says why"
  assert_equals local "$(view_of "$home" "$id" '.cards[0].value')" "the press stands"
  out=$(printf 'B1=local; B2=short\n' | ask "$home" answered "$id" 2>&1) || fail "the same answer again is taken: $out"
  assert_equals leader "$(view_of "$home" "$id" '.cards[1].answer_event.by')" "as the leader's own record"
  assert_contains "$out" "gate ask-a: closed" "and closes the call"
  pass "answered: words from a card's chat never replace an answer given by button"
}

test_words_in_another_chat_never_stand_for_a_press() {
  local home other old settled out
  home=$(chat_home other-talk)
  hold "$home" ask-c
  other=$(store_card "$home")
  # A line written before a card was opened cannot be about it.
  FM_CAPTAIN_ASK_NOW=2026-01-01T00:00:00Z send_chat "$home" "$other" r0 "$(message 'E1=close it was the last one')" \
    >/dev/null || fail "chat failed"
  settled=$(fixed_card "$home" settled C1 ask-b '{"short":"Done","why":"w","q":{"C1":{"because":"merged"}}}')
  old=$(fixed_card "$home" settled E1 ask-c '{"short":"Done","why":"w","q":{"E1":{"because":"merged"}}}')
  send_chat "$home" "$other" r1 "$(message 'and on the other card C1=close it')" >/dev/null || fail "chat failed"
  out=$(printf 'C1=close it\n' | ask "$home" answered "$settled" 2>&1) && fail "words waiting on another card: $out"
  assert_contains "$out" "presses the button" "and says why"
  say_to "$home" "$other" 2 "Press the button there." >/dev/null || fail "say failed"
  out=$(printf 'C1=close it\n' | ask "$home" answered "$settled" 2>&1) && fail "nor once answered: $out"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  out=$(printf 'E1=close it\n' | ask "$home" answered "$old" 2>&1) || fail "an older line holds nothing back: $out"
  assert_contains "$out" "gate ask-c: closed" "the reply is taken"
  pass "answered: words from another card's chat never stand for a press"
}

# A card whose settling of C1 = one was cut before it closed; prints its id.
cut_settle() {  # <home>
  local home=$1 out id at=2026-01-01T00:00:00Z
  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "One" --short "One" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'one')" >/dev/null || fail "chat failed"
  printf '%s\n' "{\"at\":\"$at\",\"event\":\"replied\",\"text\":\"one\"}" \
    "{\"at\":\"$at\",\"event\":\"card_answered\",\"key\":\"C1\",\"value\":\"one\",\"note\":\"\",\"by\":\"words\",\"re\":1}" \
    >> "$home/state/ask-records/$id.events"
  printf '%s\n' "$id"
}

test_a_cut_settle_is_not_finished_past_what_the_captain_said_since() {
  local home id out
  # A comment for the next card takes nothing back.
  home=$(chat_home cut-comment)
  id=$(cut_settle "$home")
  send_chat "$home" "$id" r2 '{"on":[{"where":"guide","text":"say more"}]}' >/dev/null || fail "comment failed"
  out=$(say_to "$home" "$id" 1 "One it is." --settles C1=one) || fail "the repeat failed: $out"
  assert_equals "done" "$(task_state "$home" ask-b)" "the repeat closes the call"

  # Words that did take it back hold it, also once they are answered.
  home=$(chat_home cut-taken-back)
  id=$(cut_settle "$home")
  send_chat "$home" "$id" r2 "$(message 'no wait, not one, two')" >/dev/null || fail "chat failed"
  say_to "$home" "$id" 2 "Press two, then." >/dev/null || fail "say failed"
  out=$(say_to "$home" "$id" 1 "One it is." --settles C1=one) && fail "the repeat closes nothing: $out"
  assert_contains "$out" "presses the button" "and says the way on"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  out=$(press "$home" "$id" 'C1=two') || fail "answered failed: $out"
  assert_equals "done" "$(task_state "$home" ask-b)" "the button closes it"
  pass "say --settles: a cut run is not finished past what the captain said since"
}

test_close_names_a_working_step_for_words_typed_on_a_draft_card() {
  local home id draft out next
  home=$(chat_home typed-on-draft)
  id=$(message_card "$home")
  out=$(press "$home" "$id" 'B1=save as a draft') || fail "answered failed: $out"
  ask "$home" take-text "$id" >/dev/null || fail "take-text failed"
  draft=$(new_version "$home" drafted "$id" --link https://x.example/d)
  out=$(press "$home" "$draft" 'B1=send it for me') || fail "answered failed: $out"
  out=$(ask "$home" close "$draft" --gate ask-a 2>&1) && fail "close cannot stand for sending: $out"
  assert_contains "$out" "--revises $draft#B1" "it names a step that works"
  assert_not_contains "$out" "take-text" "not one that refuses"
  out=$(printf 'B1 | Send it?\n' | ask "$home" open --title "Msg" --form words --card-file "$home/message.json" \
    --gate B1=ask-a --revises "$draft#B1" --checked 2>&1) || fail "and that step works: $out"
  next=$(id_of "$out")
  out=$(press "$home" "$next" 'B1=send it for me') || fail "answered failed: $out"
  ask "$home" take-text "$next" >/dev/null || fail "and the text comes out"
  pass "close: words typed on a draft card are sent on a new card"
}

test_an_answer_stays_behind_when_the_drawing_changed() {
  local home id next out
  home=$(chat_home drawing)
  printf '\211PNG\r\n\032\nfirst' > "$home/one.png"
  printf '\211PNG\r\n\032\nsecond' > "$home/two.png"
  jq -n -c --arg p "$home/one.png" \
    '{why: "w", advice: "Yes.", drawing: {type: "picture", path: $p, words: "as drawn"}}' > "$home/drawing.json"
  out=$(printf '%s\n' 'B1 | Build this layout? | yes -- as drawn* | no -- not so' 'B2 | Which name? | short -- s | long -- l' \
    | ask "$home" open --form compare --card-file "$home/drawing.json" --title "Layout" --short "Layout" \
      --gate B1=ask-a --gate B2=ask-a 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  out=$(press "$home" "$id" 'B1=yes') || fail "answered failed: $out"
  next=$(new_version "$home" revise "$id" --card-file "$(change_file "$home" '{"why":"other why"}')")
  assert_equals 'answered open' "$(view_of "$home" "$next" '[.cards[].state] | join(" ")')" \
    "the same picture, kept anew, keeps the answer"
  next=$(new_version "$home" revise "$next" --card-file \
    "$(change_file "$home" "$(jq -n -c --arg p "$home/two.png" '{drawing: {path: $p}}')")")
  assert_equals 'open open' "$(view_of "$home" "$next" '[.cards[].state] | join(" ")')" "another picture asks again"
  pass "revise: an answer stays behind when the card's drawing changed"
}

test_a_refusal_names_the_card_it_is_about() {
  local home asked other out
  home=$(chat_home names)
  asked=$(store_card "$home")
  out=$(printf 'D1 | Which? | a -- x | b -- y\n' | compare_open "$home" --title "Other" --short "Other" --gate D1=ask-b 2>&1) \
    || fail "open failed: $out"
  other=$(id_of "$out")
  send_chat "$home" "$asked" r1 "$(message 'why?')" >/dev/null || fail "chat failed"
  out=$(printf 'D1=a; B1=cloud\n' | ask "$home" answered 2>&1) && fail "the whole reply is refused"
  assert_contains "$out" "$asked" "and names the card that was asked about"
  assert_not_contains "$out" "$other" "not the other"
  pass "answered: a refusal names its card"
}

test_a_cut_settle_waits_while_the_captain_wrote_again() {
  local home id out at=2026-01-01T00:00:00Z
  home=$(chat_home cut-newer)
  out=$(printf 'C1 | Which one? | one -- first | two -- second\n' \
    | compare_open "$home" --title "One" --short "One" --gate C1=ask-b 2>&1) || fail "open failed: $out"
  id=$(id_of "$out")
  send_chat "$home" "$id" r1 "$(message 'one')" >/dev/null || fail "chat failed"
  printf '%s\n' "{\"at\":\"$at\",\"event\":\"replied\",\"text\":\"one\"}" \
    "{\"at\":\"$at\",\"event\":\"card_answered\",\"key\":\"C1\",\"value\":\"one\",\"note\":\"\",\"by\":\"words\",\"re\":1}" \
    >> "$home/state/ask-records/$id.events"
  send_chat "$home" "$id" r2 "$(message 'no wait, not one, two')" >/dev/null || fail "chat failed"
  out=$(say_to "$home" "$id" 1 "One it is." --settles C1=one) && fail "the captain has said more since: $out"
  assert_contains "$out" "wrote again after message 1" "and says so"
  assert_equals yes "$(task_held "$home" ask-b)" "the call stays held"
  pass "say --settles: a cut run is not finished past a newer message"
}

test_the_drain_says_when_it_could_not_check_the_questions() {
  local home id out
  home=$(chat_home drain-slow)
  id=$(store_card "$home")
  send_chat "$home" "$id" r1 "$(message 'why?')" >/dev/null || fail "chat failed"
  cat > "$home/fakebin/jq" <<SH
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" != talk-waiting ] || exec sleep 60; done
exec $(command -v jq) "\$@"
SH
  chmod +x "$home/fakebin/jq"
  out=$(env_of "$home" "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain failed: $out"
  assert_contains "$out" "CARD QUESTIONS: not checked" "a reminder that could not be made says so"
  pass "wake drain: questions that could not be read in time are not passed over in silence"
}

test_line_and_direction_marks_do_not_reach_the_note() {
  local home id note kept mark
  home=$(chat_home marks)
  id=$(store_card "$home")
  send_chat "$home" "$id" r1 "$(message "$(printf 'one\342\200\250two\342\200\251three\342\200\256four')")" >/dev/null \
    || fail "chat failed"
  note=$(note_body "$home")
  kept=$(events_of "$home" "$id")
  for mark in $'\342\200\250' $'\342\200\251' $'\342\200\256'; do
    assert_not_contains "$kept" "$mark" "a mark that breaks a line or turns it around is not kept"
    assert_not_contains "$note" "$mark" "and reaches no note"
  done
  assert_contains "$note" "one two three four" "the words stay"
  pass "chat: line separators and direction marks are dropped from the captain's words"
}

fm_test_run \
  test_words_naming_a_questions_earlier_key_never_stand_for_a_press \
  test_taking_back_a_card_that_replaced_two_moves_no_answer \
  test_taking_back_opens_the_question_answered_not_the_one_under_its_key \
  test_taking_back_follows_a_question_to_its_new_key \
  test_a_brought_back_row_held_for_something_else_takes_no_old_question \
  test_words_close_no_call_past_what_the_captain_said_since \
  test_close_waits_while_the_captain_wrote_after_the_words \
  test_a_repeat_closes_no_call_on_words_the_captain_wrote_after \
  test_a_taken_back_question_never_gets_a_key_its_card_had \
  test_chat_words_never_complete_the_answers_that_start_work \
  test_taking_back_refuses_when_the_work_it_released_asks_something_else \
  test_a_taken_back_card_keeps_each_answer_on_its_own_question \
  test_a_taken_back_card_leaves_out_a_call_that_asks_something_else \
  test_a_taken_back_work_card_is_written_when_no_work_is_left_on_it \
  test_a_call_that_changed_after_its_message_takes_a_new_card \
  test_work_left_not_started_stays_so_on_the_next_version \
  test_a_late_copy_leaves_work_to_the_leader \
  test_chat_words_close_no_question_of_a_work_card \
  test_chat_words_never_replace_an_answer_given_by_button \
  test_words_in_another_chat_never_stand_for_a_press \
  test_a_cut_settle_is_not_finished_past_what_the_captain_said_since \
  test_close_names_a_working_step_for_words_typed_on_a_draft_card \
  test_an_answer_stays_behind_when_the_drawing_changed \
  test_words_from_the_chat_never_stand_for_a_choice_code_wrote \
  test_a_repeat_of_not_what_i_meant_keeps_the_press_that_followed \
  test_a_call_held_for_another_reason_takes_no_new_version \
  test_sent_leaves_a_call_that_changed_since_the_card \
  test_an_answer_stays_behind_when_what_it_stands_for_changed \
  test_take_text_shows_the_note_and_takes_only_a_choice_the_card_offers \
  test_a_cut_revision_closes_what_its_repeat_completes \
  test_a_copy_never_starts_work_the_leader_left_waiting \
  test_a_cut_take_back_of_released_work_is_finished_by_its_repeat \
  test_a_refusal_names_the_card_it_is_about \
  test_a_cut_settle_waits_while_the_captain_wrote_again \
  test_the_drain_says_when_it_could_not_check_the_questions \
  test_line_and_direction_marks_do_not_reach_the_note \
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
