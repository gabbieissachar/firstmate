#!/usr/bin/env bash
# Tests for bin/fm-answer-authority-lib.sh: who may record the captain's answer,
# seen through the commands that record one. Every case runs in a scratch home
# built here, with invented calls; nothing reads or writes a real home.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-answer-authority)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# The suite inherits the shell that started it; a case names its own actor.
unset FM_SUPERVISION_ACTOR

WORKER_REFUSAL="only the home's supervisor records the captain's answer"
BRANCH_REFUSAL="the supervision branch never performs this action"

run_ask() {  # <home> <command args...>   (stdin passes through)
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-ask.sh" "$@"
}

hold_call() {  # <home> <task>
  run_captain "$1" hold "$2" --title "Invented call $2" \
    --reason "captain must decide $2" --repo sample >/dev/null \
    || fail "could not hold the invented call $2"
}

open_card() {  # <home> <key> <task>
  printf '%s | Which way? | north* | south\n' "$2" \
    | run_ask "$1" open --title "Invented ask" --gate "$2=$3" >/dev/null \
    || fail "could not open the card for $3"
}

decision_file() {  # <home>
  printf 'Go north.\n' > "$1/decision.txt"
  printf '%s/decision.txt\n' "$1"
}

assert_still_held() {  # <home> <task> <message>
  local show
  show=$(tasks_in "$1" show "$2" --full)
  assert_contains "$show" "held: yes" "$3: $2 is no longer held"
  assert_not_contains "$show" "Resolution recorded" "$3: $2 carries an answer"
}

assert_answered() {  # <home> <task> <message>
  local show
  show=$(tasks_in "$1" show "$2" --full)
  assert_contains "$show" "state: done" "$3: $2 was not closed"
  assert_contains "$show" "Resolution recorded by fm-captain-hold." "$3: $2 carries no answer"
}

# Runs one command that must be refused with <status> and <text>.
expect_refusal() {  # <status> <text> <label> <command...>
  local want=$1 text=$2 label=$3 out status
  shift 3
  out=$("$@" 2>&1)
  status=$?
  [ "$status" -eq "$want" ] || fail "$label: expected exit $want, got $status: $out"
  assert_contains "$out" "$text" "$label did not say why it refused"
}

mark_worker() {  # <home> <task-id> <ship|scout> [captain-driven]
  fm_write_meta "$1/state/$2.meta" "kind=$3"
  [ -z "${4:-}" ] || printf 'driver=captain\ndriver_since=1793000000\ndriver_by=crew\n' >> "$1/state/$2.meta"
}

test_a_task_worker_cannot_record_an_answer() {
  local home decision worker
  home=$(make_home worker-answer)
  decision=$(decision_file "$home")
  hold_call "$home" gate-a
  mark_worker "$home" ship-one ship
  mark_worker "$home" scout-one scout captain-driven
  for worker in ship-one scout-one; do
    FM_TASK_ID=$worker expect_refusal 1 "$WORKER_REFUSAL" "$worker answer" \
      run_captain "$home" answer gate-a --decision-file "$decision"
    FM_TASK_ID=$worker expect_refusal 1 "$WORKER_REFUSAL" "$worker answer --release" \
      run_captain "$home" answer gate-a --decision-file "$decision" --release
    assert_still_held "$home" gate-a "$worker"
  done
  pass "a ship or scout worker, captain-driven or not, cannot answer or release a held call"
}

test_a_task_worker_cannot_feed_the_keyed_answer_intake() {
  local home
  home=$(make_home worker-intake)
  hold_call "$home" gate-a
  printf 'gate-a\tnorth\tNorth\n' > "$home/rows"
  FM_TASK_ID=ship-one expect_refusal 1 "$WORKER_REFUSAL" "worker answers" \
    run_captain "$home" answers --source "invented chat" < "$home/rows"
  assert_still_held "$home" gate-a "worker answers"
  pass "a task worker cannot feed the keyed-answer intake"
}

test_a_task_worker_cannot_record_a_card_reply() {
  local home events before
  home=$(make_home worker-card)
  hold_call "$home" gate-b
  open_card "$home" Z1 gate-b
  events=$(printf '%s\n' "$home"/state/ask-records/*.events)
  before=$(cat "$events")
  mark_worker "$home" ship-one ship
  mark_worker "$home" scout-one scout captain-driven
  printf 'Z1=south\n' > "$home/reply"
  FM_TASK_ID=ship-one expect_refusal 1 "$WORKER_REFUSAL" "worker answered" \
    run_ask "$home" answered < "$home/reply"
  # A captain-driven worker reaches its dispatching home through its inbox path.
  FM_TASK_ID=scout-one FM_TASK_INBOX="$home/state/scout-one.inbox" \
    expect_refusal 1 "$WORKER_REFUSAL" "captain-driven worker answered" \
    run_ask "$home" answered < "$home/reply"
  assert_equals "$before" "$(cat "$events")" "a refused reply was written on the record"
  assert_still_held "$home" gate-b "worker answered"
  pass "a task worker cannot record a card reply, and nothing is written when it tries"
}

test_a_task_worker_cannot_bind_an_answer_source() {
  local home
  home=$(make_home worker-bind)
  FM_TASK_ID=ship-one expect_refusal 1 "$WORKER_REFUSAL" "worker bind" \
    run_captain "$home" bind worker-made-source
  [ -z "$(run_captain "$home" binding worker-made-source)" ] \
    || fail "a refused bind left a binding behind"
  pass "a task worker cannot mark a source as carrying the captain's answers"
}

# Closing or noting a call the captain asked to have re-checked is the
# supervisor's work too. Each call here has the captain's request pending.
test_a_worker_or_gate_agent_cannot_reconcile_a_call() {
  local home words id pending
  home=$(make_home reconcile)
  words="$home/evidence.txt"
  printf 'The plan was dropped.\n' > "$words"
  run_captain "$home" bind board-source >/dev/null || fail "could not bind the invented board"
  for id in gate-a gate-b gate-c; do
    hold_call "$home" "$id"
    printf '%s\n' "$id" | run_captain "$home" reconcile-requests \
      --source-id board-source --source "an invented board" >/dev/null \
      || fail "could not file the request for $id"
  done
  FM_TASK_ID=ship-one expect_refusal 1 "fm-captain-hold.sh reconcile close refused" "worker reconcile close" \
    run_captain "$home" reconcile close gate-a --evidence-file "$words"
  FM_TASK_ID=ship-one expect_refusal 1 "fm-captain-hold.sh reconcile note refused" "worker reconcile note" \
    run_captain "$home" reconcile note gate-a --note-file "$words"
  FM_GATE_REFUSE_BYPASS=0 NO_MISTAKES_GATE=1 \
    expect_refusal 3 "gate agent must not drive the fleet" "gate agent reconcile close" \
    run_captain "$home" reconcile close gate-a --evidence-file "$words"
  FM_GATE_REFUSE_BYPASS=0 NO_MISTAKES_GATE=1 \
    expect_refusal 3 "gate agent must not drive the fleet" "gate agent reconcile note" \
    run_captain "$home" reconcile note gate-a --note-file "$words"
  assert_still_held "$home" gate-a "refused reconcile"
  assert_not_contains "$(tasks_in "$home" show gate-a --full)" "The plan was dropped." \
    "a refused note was written on the call"
  pending=$(run_captain "$home" reconcile list) || fail "could not list the requests"
  assert_contains "$pending" "gate-a" "a refused command used up the captain's request"
  run_captain "$home" reconcile note gate-a --note-file "$words" >/dev/null \
    || fail "the supervisor could not note a call"
  run_captain "$home" reconcile close gate-b --evidence-file "$words" >/dev/null \
    || fail "the supervisor could not close a call"
  # The attended supervision branch may have to work off a request.
  FM_SUPERVISION_ACTOR=branch run_captain "$home" reconcile close gate-c --evidence-file "$words" >/dev/null \
    || fail "the supervision branch could not work off a request"
  assert_contains "$(tasks_in "$home" show gate-b --full)" "state: done" "the supervisor's close did not close"
  assert_contains "$(tasks_in "$home" show gate-c --full)" "state: done" "the branch's close did not close"
  pass "a worker or gate agent cannot reconcile a call; the supervisor and its branch can"
}

test_the_attended_supervision_branch_cannot_record_an_answer() {
  local home decision
  home=$(make_home branch-attended)
  decision=$(decision_file "$home")
  hold_call "$home" gate-a
  hold_call "$home" gate-b
  open_card "$home" Z1 gate-b
  printf 'gate-a\tnorth\tNorth\n' > "$home/rows"
  printf 'Z1=south\n' > "$home/reply"
  FM_SUPERVISION_ACTOR=branch expect_refusal 6 "$BRANCH_REFUSAL" "branch answer" \
    run_captain "$home" answer gate-a --decision-file "$decision"
  FM_SUPERVISION_ACTOR=branch expect_refusal 6 "$BRANCH_REFUSAL" "branch answers" \
    run_captain "$home" answers --source "invented chat" < "$home/rows"
  FM_SUPERVISION_ACTOR=branch expect_refusal 6 "$BRANCH_REFUSAL" "branch answered" \
    run_ask "$home" answered < "$home/reply"
  FM_SUPERVISION_ACTOR=someone-else expect_refusal 6 "unknown FM_SUPERVISION_ACTOR" "unknown actor answer" \
    run_captain "$home" answer gate-a --decision-file "$decision"
  assert_still_held "$home" gate-a "attended branch"
  assert_still_held "$home" gate-b "attended branch"
  FM_SUPERVISION_ACTOR=branch run_captain "$home" bind board-source >/dev/null \
    || fail "arming a board records no answer, so the branch may still bind"
  pass "the attended supervision branch cannot record an answer, and an unknown actor cannot either"
}

test_the_supervision_branch_answers_under_the_away_record() {
  local home decision
  home=$(make_home branch-away)
  decision=$(decision_file "$home")
  hold_call "$home" gate-a
  hold_call "$home" gate-b
  open_card "$home" Z1 gate-b
  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null || fail "away entry failed"
  FM_SUPERVISION_ACTOR=branch run_captain "$home" answer gate-a --decision-file "$decision" >/dev/null \
    || fail "the away branch could not answer"
  printf 'Z1=south\n' | FM_SUPERVISION_ACTOR=branch run_ask "$home" answered >/dev/null \
    || fail "the away branch could not record a card reply"
  assert_answered "$home" gate-a "away branch answer"
  assert_answered "$home" gate-b "away branch answered"
  pass "under the away record the supervision branch records answers, as for any decision answer"
}

test_a_gate_agent_cannot_record_an_answer() {
  local home decision
  home=$(make_home gate-agent)
  decision=$(decision_file "$home")
  hold_call "$home" gate-a
  FM_GATE_REFUSE_BYPASS=0 NO_MISTAKES_GATE=1 \
    expect_refusal 3 "gate agent must not drive the fleet" "gate agent answer" \
    run_captain "$home" answer gate-a --decision-file "$decision"
  assert_still_held "$home" gate-a "gate agent"
  pass "a no-mistakes gate agent cannot record an answer"
}

test_the_supervisor_records_answers_and_card_replies() {
  local home decision
  home=$(make_home supervisor)
  decision=$(decision_file "$home")
  hold_call "$home" gate-a
  hold_call "$home" gate-b
  hold_call "$home" gate-c
  open_card "$home" Z1 gate-b
  run_captain "$home" answer gate-a --decision-file "$decision" >/dev/null \
    || fail "the supervisor could not answer"
  printf 'Z1=south\n' | run_ask "$home" answered >/dev/null \
    || fail "the supervisor could not record a card reply"
  printf 'gate-c\tnorth\tNorth\n' | run_captain "$home" answers --source "invented chat" >/dev/null \
    || fail "the supervisor could not feed the keyed-answer intake"
  assert_answered "$home" gate-a "supervisor answer"
  assert_answered "$home" gate-b "supervisor answered"
  assert_answered "$home" gate-c "supervisor answers"
  pass "the home's supervisor answers directly, through a card reply and through the keyed intake"
}

test_a_second_mate_answers_in_its_own_home() {
  local parent mate decision channel
  parent=$(make_home mate-parent)
  mate=$(make_home mate-own)
  printf 'sample-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  channel="$parent/state/sample-mate.status"
  decision=$(decision_file "$mate")
  hold_call "$mate" gate-a
  hold_call "$mate" gate-b
  open_card "$mate" Z1 gate-b
  run_captain "$mate" answer gate-a --decision-file "$decision" >/dev/null \
    || fail "a second mate could not answer in its own home"
  printf 'Z1=south\n' | run_ask "$mate" answered >/dev/null \
    || fail "a second mate could not record a card reply in its own home"
  assert_answered "$mate" gate-a "second mate answer"
  assert_answered "$mate" gate-b "second mate answered"
  assert_grep "resolved [key=captain-hold-gate-a-1]" "$channel" "the answer did not reach the parent"
  assert_grep "resolved [key=captain-hold-gate-b-1]" "$channel" "the card reply did not reach the parent"
  pass "a second mate answers and records card replies in its own home"
}

# The drain records nothing itself: its divergence section tells the supervisor
# which command records the captain's words.
test_the_command_the_drain_names_still_records_the_answer() {
  local home decision drain
  home=$(make_home drain-path)
  decision=$(decision_file "$home")
  tasks_in "$home" add sample-review "Invented review" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the origin"
  fm_write_meta "$home/state/sample-review.meta" "kind=scout"
  run_captain "$home" hold route-call --title "North or south" \
    --reason "captain route choice pending" --repo sample --origin sample-review >/dev/null \
    || fail "could not hold the diverging call"
  printf 'needs-decision [key=route-call]: north or south\nresolved [key=route-call]: answered: north\n' \
    > "$home/state/sample-review.status"
  drain=$(PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null) || fail "the drain failed"
  assert_contains "$drain" "bin/fm-captain-hold.sh answer <task> --decision-file <path>" \
    "the drain no longer names the answering command"
  FM_TASK_ID=sample-review expect_refusal 1 "$WORKER_REFUSAL" "worker following the drain" \
    run_captain "$home" answer route-call --decision-file "$decision"
  assert_still_held "$home" route-call "worker following the drain"
  run_captain "$home" answer route-call --decision-file "$decision" >/dev/null \
    || fail "the supervisor could not record the answer the drain asked for"
  assert_answered "$home" route-call "drain path"
  pass "the supervisor records the answer the drain asks for, and a worker cannot"
}

# One captured board answer, polled by a runner started under <env assignment>.
# With <owner> the board is one that task hosts.
board_answer() {  # <home> <source-id> <task> [VAR=value] [owner]
  local home=$1 sid=$2 task=$3 assignment=${4:-FM_BOARD_PLAIN=1} owner=${5:-} stub
  stub="$home/$sid.sh"
  cat > "$stub" <<SH
#!/usr/bin/env bash
cat <<'OUT'
session:
  status: feedback
  session_ended: false
prompts[1]{tag,text,prompt}:
  "choice","Take the north route","Context data: {\"schema\":\"fm-bearings-answer.v1\",\"question\":\"$task\",\"selection\":\"north\",\"note\":\"\"}"
OUT
SH
  chmod +x "$stub"
  hold_call "$home" "$task"
  if [ -n "$owner" ]; then
    run_procevent "$home" register-task lavish "$sid" "$owner" -- "$stub" >/dev/null \
      || fail "could not register the board source $sid for $owner"
  else
    run_procevent "$home" register lavish "$sid" -- "$stub" >/dev/null \
      || fail "could not register the board source $sid"
  fi
  run_captain "$home" bind "$sid" >/dev/null || fail "could not bind the board source $sid"
  (export "${assignment?}"; run_procevent "$home" start "$sid" 2>&1)
}

test_a_captured_board_answer_still_reaches_the_intake() {
  local home out
  home=$(make_home board-path)
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  out=$(board_answer "$home" lavish-000000000000aa01 board-call-a) || fail "the runner failed: $out"
  assert_contains "$out" "answers-fed: lavish-000000000000aa01" "a board answer was not fed: $out"
  assert_answered "$home" board-call-a "board answer"
  # The captain's selection is the captain's, whichever actor's shell started the poll.
  out=$(board_answer "$home" lavish-000000000000aa02 board-call-b FM_SUPERVISION_ACTOR=branch) \
    || fail "the branch-started runner failed: $out"
  assert_contains "$out" "answers-fed: lavish-000000000000aa02" \
    "a board answer polled by a branch-started runner was not fed: $out"
  assert_answered "$home" board-call-b "branch-started board answer"
  pass "a captured board answer still reaches the intake, even from a runner the branch started"
}

# Binding is what makes a source's answers the captain's, and a worker cannot
# bind. Who started the poll therefore does not decide whether they are recorded.
test_a_worker_started_poll_still_records_the_captains_answer() {
  local home out sid=lavish-000000000000aa03
  home=$(make_home board-worker)
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  out=$(board_answer "$home" "$sid" board-call-c FM_TASK_ID=ship-one) || fail "the runner failed: $out"
  assert_contains "$out" "answers-fed: $sid" "a worker-started poll dropped the captain's answer: $out"
  assert_answered "$home" board-call-c "worker-started poll"
  pass "a poll a worker started still records the captain's selection on a bound source"
}

# The captured round of a board a worker hosts goes to that worker alone, so
# nobody else would notice an answer that was not recorded.
test_a_worker_hosted_board_records_the_captains_answer() {
  local home out sid=lavish-000000000000aa04
  home=$(make_home board-hosted)
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  # A task hosts a board only when its record names a whole endpoint.
  fm_write_meta "$home/state/ship-one.meta" "kind=ship" "window=fmtest:fm-ship-one" \
    "worktree=$home/worktree-ship-one" "project=fmtest"
  out=$(board_answer "$home" "$sid" board-call-d FM_TASK_ID=ship-one ship-one) \
    || fail "the worker's runner failed: $out"
  assert_contains "$out" "answers-fed: $sid" "an answer on a worker-hosted board was dropped: $out"
  assert_answered "$home" board-call-d "worker-hosted board"
  assert_present "$home/state/ship-one.inbox/001.msg" "the board was not hosted by the worker"
  pass "the captain's selection on a worker-hosted board is recorded"
}

fm_test_run \
  test_a_task_worker_cannot_record_an_answer \
  test_a_task_worker_cannot_feed_the_keyed_answer_intake \
  test_a_task_worker_cannot_record_a_card_reply \
  test_a_task_worker_cannot_bind_an_answer_source \
  test_a_worker_or_gate_agent_cannot_reconcile_a_call \
  test_the_attended_supervision_branch_cannot_record_an_answer \
  test_the_supervision_branch_answers_under_the_away_record \
  test_a_gate_agent_cannot_record_an_answer \
  test_the_supervisor_records_answers_and_card_replies \
  test_a_second_mate_answers_in_its_own_home \
  test_the_command_the_drain_names_still_records_the_answer \
  test_a_captured_board_answer_still_reaches_the_intake \
  test_a_worker_started_poll_still_records_the_captains_answer \
  test_a_worker_hosted_board_records_the_captains_answer
