#!/usr/bin/env bash
# bin/fm-message-state-lib.sh behavior tests: every state word for a leader's
# note, a worker's record and a plain session's request, a message that is gone,
# and a wake queue with unreadable lines. The note cases run the real inbox and
# wake-drain commands over a fixture home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-message-state)
cd "$TMP_ROOT" || exit 1
CASE_SEQ=0
HOME_DIR=
STATE_DIR=

new_home() {
  CASE_SEQ=$((CASE_SEQ + 1))
  HOME_DIR="$TMP_ROOT/home-$CASE_SEQ"
  STATE_DIR="$HOME_DIR/state"
  mkdir -p "$STATE_DIR" "$HOME_DIR/config" "$HOME_DIR/data"
}

# word <function> <args...>: what a caller gets, as "<word>/<exit>".
word() {
  (
    # shellcheck source=bin/fm-message-state-lib.sh
    . "$ROOT/bin/fm-message-state-lib.sh"
    out=$("$@")
    printf '%s/%s' "$out" "$?"
  )
}

in_home() { # <command> <args...>
  env -u CLAUDE_CODE_SESSION_ID FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" "$@"
}

new_note() { # <text> -> note id
  in_home "$ROOT/bin/fm-inbox.sh" note --json "$1" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'
}

test_note_moves_through_every_word() {
  local id drain ack
  new_home
  id=$(new_note 'please look')
  assert_equals saved/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "an announced, undrained note is saved"
  drain=$(in_home "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  assert_contains "$drain" "WAKE_ACK_REQUIRED" "the drain showed the queued note"
  assert_equals delivered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "a drained note is delivered"
  ack=$(printf '%s\n' "$drain" | sed -n 's/.*\(--ack-through [0-9]* --recovery-generation [^ ]*\).*/\1/p' | head -n 1)
  [ -n "$ack" ] || fail "the drain printed no acknowledgement command: $drain"
  # shellcheck disable=SC2086 # The printed flags and values are separate words.
  in_home "$ROOT/bin/fm-wake-drain.sh" $ack >/dev/null 2>&1 || fail "the drain acknowledgement failed"
  assert_equals delivered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "an acknowledged drain leaves it delivered"
  in_home "$ROOT/bin/fm-inbox.sh" drain --ack "$id" >/dev/null 2>&1 || fail "the note could not be acknowledged"
  assert_equals handled/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "a note in handled/ is handled"
  in_home "$ROOT/bin/fm-inbox.sh" reply "$id" 'looked' >/dev/null || fail "the note could not be answered"
  assert_equals answered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "a recorded reply is answered"
  pass "a leader note reads saved, delivered, handled and answered"
}

# The away daemon drains the queue before anything reaches the agent.
test_an_away_home_drain_does_not_deliver() {
  local id drain
  new_home
  id=$(new_note 'while away')
  : > "$STATE_DIR/.afk"
  drain=$(in_home "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  assert_contains "$drain" "WAKE_ACK_REQUIRED" "the drain showed the queued note"
  [ -s "$STATE_DIR/.main-presented-rows" ] || fail "the drain marked the row as presented"
  assert_equals saved/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "an away drain proves nothing was shown"
  rm -f "$STATE_DIR/.afk"
  assert_equals delivered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" "back from away, the same record counts"
  pass "a note drained while the home is away reads saved"
}

test_note_with_no_queued_row_needs_its_announced_marker() {
  local id
  new_home
  id=$(new_note 'row removed')
  # An older acknowledgement removed the row but left the note pending.
  : > "$STATE_DIR/.wake-queue"
  assert_equals delivered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" \
    "an announced note whose row is gone was consumed"
  rm -f "$STATE_DIR/inbox/.announced/$id"
  assert_equals saved/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" \
    "a note that was never announced is only saved"
  pass "a missing wake row counts only for a note that was announced"
}

test_unreadable_queue_lines_are_ignored() {
  local id row seq
  new_home
  id=$(new_note 'among rubbish')
  row=$(grep "inbox:$id" "$STATE_DIR/.wake-queue")
  seq=$(printf '%s\n' "$row" | cut -f2)
  {
    printf 'not a queue line\n'
    printf '1\tNaN\tcheck\tinbox:%s\tbroken sequence\n' "$id"
    printf '1\t999\tcheck\n'
    printf '%s\n' "$row"
  } > "$STATE_DIR/.wake-queue"
  printf '999\n' > "$STATE_DIR/.main-presented-rows"
  assert_equals saved/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" \
    "another row's presented sequence does not deliver this note"
  printf '%s\n' "$seq" >> "$STATE_DIR/.main-presented-rows"
  assert_equals delivered/0 "$(word fm_message_state_note "$STATE_DIR" "$id")" \
    "its own row is found among unreadable lines"
  pass "unreadable wake queue lines do not change a note's word"
}

test_task_record_words() {
  local record name
  new_home
  record=$(
    # shellcheck source=bin/fm-task-inbox-lib.sh
    . "$ROOT/bin/fm-task-inbox-lib.sh"
    fm_task_inbox_write "$STATE_DIR" job 'do the thing'
  )
  name=${record##*/}
  assert_equals saved/0 "$(word fm_message_state_task "$STATE_DIR" job "$name")" "a waiting record is saved"
  printf '%s\n' "$name" > "$STATE_DIR/job.inbox/.woken"
  assert_equals delivered/0 "$(word fm_message_state_task "$STATE_DIR" job "$name")" \
    "a record its Stop hook showed is delivered"
  mv "$record" "$STATE_DIR/job.inbox/handled/"
  assert_equals handled/0 "$(word fm_message_state_task "$STATE_DIR" job "$name")" "a record in handled/ is handled"
  rm -rf "$STATE_DIR/job.inbox"
  assert_equals /1 "$(word fm_message_state_task "$STATE_DIR" job "$name")" "a cleaned-up worker's record is gone"
  pass "a worker record reads saved, delivered and handled, and gone with its inbox"
}

test_session_request_words() {
  local reg inbox
  new_home
  reg="$HOME_DIR/sessions"
  inbox="$reg/docs-bot.inbox"
  mkdir -p "$inbox/handled" "$inbox/.shown" "$reg/docs-bot.replies"
  printf 'x\n' > "$inbox/001.msg"
  assert_equals saved/0 "$(word fm_message_state_session "$reg" docs-bot 001.msg req-1)" "a waiting request is saved"
  : > "$inbox/.shown/001.msg"
  assert_equals delivered/0 "$(word fm_message_state_session "$reg" docs-bot 001.msg req-1)" \
    "a request its hook showed is delivered"
  mv "$inbox/001.msg" "$inbox/handled/"
  assert_equals handled/0 "$(word fm_message_state_session "$reg" docs-bot 001.msg req-1)" \
    "a request in handled/ is handled"
  printf 'answer\n' > "$reg/docs-bot.replies/req-1"
  assert_equals answered/0 "$(word fm_message_state_session "$reg" docs-bot 001.msg req-1)" "a reply is answered"
  rm -rf "$inbox" "$reg/docs-bot.replies"
  assert_equals /1 "$(word fm_message_state_session "$reg" docs-bot 001.msg req-1)" \
    "a removed session's request is gone"
  pass "a session request reads saved, delivered, handled and answered, and gone with its inbox"
}

test_a_message_that_is_gone_prints_nothing() {
  new_home
  assert_equals /1 "$(word fm_message_state_note "$STATE_DIR" no-such-note)" "an unknown note is gone"
  assert_equals /1 "$(word fm_message_state_note "$STATE_DIR" '')" "an empty note id is gone"
  assert_equals /1 "$(word fm_message_state_task "$STATE_DIR" job '')" "an empty record name is gone"
  mkdir -p "$STATE_DIR/inbox"
  printf 'x\n' > "$STATE_DIR/outside.note"
  assert_equals /1 "$(word fm_message_state_note "$STATE_DIR" ../outside)" "an id is one file name, never a path"
  pass "a message that is gone prints nothing and returns 1"
}

fm_test_run \
  test_note_moves_through_every_word \
  test_an_away_home_drain_does_not_deliver \
  test_note_with_no_queued_row_needs_its_announced_marker \
  test_unreadable_queue_lines_are_ignored \
  test_task_record_words \
  test_session_request_words \
  test_a_message_that_is_gone_prints_nothing
