#!/usr/bin/env bash
# Tests for the chat on a card (bin/fm-captain-ask.sh chat, say and waiting):
# a question is kept once, reaches the card's author and is never an answer, and
# words settle only a plain question. Every case runs in a scratch home built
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
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "write lock: answers and new versions wait, a question and its plain answer do not"
}

fm_test_run \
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
