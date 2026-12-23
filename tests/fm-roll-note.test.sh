#!/usr/bin/env bash
# bin/fm-roll-facts.sh, bin/fm-roll-finish.sh, and the request text that names
# them, for a crewmate and a second mate. The primary's path is in
# tests/fm-primary-control.test.sh, and each kind's live roll through these
# commands is in the three rollover tests.
#
# What these pin, through the real commands (real steering inbox records, real
# context gauge Stop step, real status logs and git repositories):
#   1. facts: a clean session with nothing running and nothing open is the lean
#      case; uncommitted work, a background task, a cron job, an open decision,
#      an open pending reply, or no Stop record makes it full, and each is
#      listed. A parked captain hold and an unread message do not. Reading the
#      facts acknowledges the request.
#   2. finish: a note the gate would refuse changes nothing; a note it accepts
#      acknowledges the request and appends the ready answer in one call, on
#      the worker's status log or the second mate's parent channel. A scout
#      with no report written since the request is refused.
#   3. Once no roll waits for the request, neither command acts on it.
#   4. The second mate's request names both commands, and the in-place restart
#      list asks to stop nothing. Its done-since and /stow blocks and the whole
#      request text are in tests/fm-roll-done.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

unset CLAUDE_CODE_SESSION_ID FM_TASK_INBOX FM_HOME FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE \
  FM_DATA_OVERRIDE FM_ROLLOVER_NOTE_MAX FM_PENDING_REPLY_DIR_OVERRIDE
fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-roll-note)

FACTS="$ROOT/bin/fm-roll-facts.sh"
FINISH="$ROOT/bin/fm-roll-finish.sh"
CORR=0123456789abcdef
SID=roll-note-session

# new_case <name> <kind>: a supervising home holding one task, t1, of <kind>,
# whose steering inbox holds one rollover request naming NOTE, with a roll
# waiting for it. A worker's
# working copy is a clean git worktree one commit ahead of main; a second
# mate's is its seeded home. Sets DIR, HOME_DIR, STATE, WORK, and NOTE.
new_case() {
  DIR="$TMP_ROOT/$1"
  HOME_DIR="$DIR/home"
  STATE="$HOME_DIR/state"
  WORK="$DIR/work"
  mkdir -p "$STATE/ctx" "$HOME_DIR/config" "$HOME_DIR/data/t1"
  fm_git_worktree "$DIR/repo" "$WORK" fm/task
  if [ "$2" = secondmate ]; then
    NOTE="$WORK/data/handoffs/20261223T000000Z.md"
    mkdir -p "$WORK/state" "$WORK/data/handoffs"
    printf 't1\n' > "$WORK/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$HOME_DIR" > "$WORK/.fm-secondmate-parent"
    printf '%s\n' '/state/' '/data/' '/.fm-secondmate-home' '/.fm-secondmate-parent' >> "$(git -C "$WORK" rev-parse --git-path info/exclude)"
    printf '%s\n' "$SID" > "$WORK/state/.lock-session"
    fm_write_secondmate_meta "$STATE/t1.meta" "$WORK" fmses:fm-t1 '' claude
  else
    NOTE="$HOME_DIR/data/t1/handoffs/20261223T000000Z.md"
    mkdir -p "$HOME_DIR/data/t1/handoffs"
    git -C "$WORK" commit -q --allow-empty -m 'add the fixture'
    fm_write_meta "$STATE/t1.meta" "kind=$2" "worktree=$WORK" harness=claude
  fi
  printf 'working [at=1]: started\n' > "$STATE/t1.status"
  send_message "Context rollover: your session has passed its context threshold, so write the note for your successor at $NOTE, then stop. corr=$CORR"
  roll_waits 1
}

roll_waits() {  # <asked-epoch>
  bash -c '. "$1/bin/fm-roll-request-lib.sh"; fm_roll_wait_begin "$2" t1 "$3" "$4"' \
    _ "$ROOT" "$STATE" "$NOTE" "$1" || fail "fixture: could not record the waiting roll"
}

send_message() {  # <text>
  FM_HOME="$HOME_DIR" bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" t1 "$3" >/dev/null' \
    _ "$ROOT" "$STATE" "$1" || fail "fixture: could not write the steering record"
}

# The gauge's Stop record, written by the gauge's own Stop step.
stop_record() {  # <background-tasks-json> <session-crons-json>
  printf '{"session_id":"%s","transcript_path":"/nonexistent","background_tasks":%s,"session_crons":%s}' \
    "$SID" "$1" "$2" | "$ROOT/bin/fm-ctx-gauge.sh" stop "$STATE"
}

as_session() {  # <command> [<arg>...]
  local home=$HOME_DIR
  [ ! -f "$WORK/.fm-secondmate-home" ] || home=$WORK
  FM_HOME="$home" FM_TASK_INBOX="$STATE/t1.inbox" CLAUDE_CODE_SESSION_ID="$SID" "$@" 2>&1
}

good_note() {
  cat > "$NOTE" <<'NOTE'
# Hand-off: t1, the fixture

## Pending asks

- none

## Done

- none

## In progress

none

## Next

1. rerun the fixture

## Constraints

- none

## Exact ids

- none

## Unverified

- none
NOTE
}

unread_count() { find "$STATE/t1.inbox" -maxdepth 1 -name '*.msg' | grep -c .; }

test_facts_lean_for_a_quiet_clean_worker() {
  local out
  new_case lean ship
  stop_record '[]' '[]'
  send_message 'Please also check the other branch.'
  printf 'needs-decision [key=captain-hold-t1-1]: captain hold t1: which plan?\n' >> "$STATE/t1.status"
  out=$(as_session "$FACTS" "$NOTE") || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "note case: lean (clean working copy, nothing running, no open decision or reply)" \
    "a clean quiet session is the lean case, with a parked hold and an unread message"
  assert_contains "$out" "branch fm/task at $(git -C "$WORK" rev-parse --short=12 HEAD)" "facts must give the branch and head"
  assert_contains "$out" "commits not on main (1):" "facts must count the commits not landed"
  assert_contains "$out" "add the fixture" "facts must name the commits not landed"
  assert_contains "$out" "working [at=1]: started" "facts must show the status log tail"
  assert_contains "$out" "captain hold t1: which plan?" "a parked hold is still listed"
  assert_contains "$out" "002.msg: Please also check the other branch." "an unread message is listed"
  assert_not_contains "$out" "001.msg" "the rollover request itself is not an unread message"
  assert_contains "$out" "background tasks (as your last turn ended" "facts must say how old the counts are"
  assert_present "$STATE/t1.inbox/handled/001.msg" "reading the facts must acknowledge the request"
  assert_equals 1 "$(unread_count)" "facts must leave every other message unread"
  pass "facts: a clean, quiet worker is the lean case"
}

test_facts_full_lists_what_is_running_and_open() {
  local out
  new_case full ship
  printf 'draft\n' > "$WORK/notes.txt"
  stop_record '[{"id":"b1","type":"shell","status":"running","description":"watch CI","command":"watch-ci --pr 7"}]' \
    '[{"id":"c1","schedule":"*/10 * * * *","recurring":true,"prompt":"check the deploy"}]'
  printf 'needs-decision [key=plan]: which plan?\n' >> "$STATE/t1.status"
  FM_HOME="$HOME_DIR" bash -c '. "$1/bin/fm-pending-reply-lib.sh"; fm_pending_reply_create "$2" "$3" t1 "report the flake" >/dev/null' \
    _ "$ROOT" "$HOME_DIR" "$STATE" || fail "fixture: could not create the pending reply"
  out=$(as_session "$FACTS" "$NOTE") || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "?? notes.txt" "facts must list the uncommitted path"
  assert_contains "$out" "- shell running: watch CI | watch-ci --pr 7" "facts must list the running task and its command"
  assert_contains "$out" "- */10 * * * * recurring: check the deploy" "facts must list the cron job"
  assert_contains "$out" "which plan?" "facts must list the open decision"
  assert_contains "$out" "report the flake" "facts must list the reply it owes"
  assert_contains "$out" "note case: full (uncommitted changes, an open decision, an open pending reply, 1 background tasks, 1 cron jobs)" \
    "each reason must make the case full"

  new_case unknown ship
  out=$(as_session "$FACTS" "$NOTE") || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "background tasks and cron jobs: unknown (no gauge Stop record for this session)" \
    "a missing Stop record must be said"
  assert_contains "$out" "note case: full (" "an unknown count must not read as lean"
  pass "facts: uncommitted, running and open work is listed and makes the case full"
}

test_finish_refuses_a_note_the_gate_would_refuse() {
  local out rc before
  new_case refuse ship
  before=$(cat "$STATE/t1.status")
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "a missing note must be refused"$'\n'"$out"
  assert_contains "$out" "there is no document at $NOTE" "the refusal must name the missing note"
  good_note
  sed -i.bak '/^## Unverified/,$d' "$NOTE"
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "a note with a missing section must be refused"$'\n'"$out"
  assert_contains "$out" 'refused: the note has no "## Unverified" heading' "the refusal must name the section"
  mkdir -p "$STATE/rollover"
  printf '2\n' > "$STATE/rollover/t1.bg"
  good_note
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "a short restart list must be refused"$'\n'"$out"
  assert_contains "$out" 'the document has 0 entries under "## Restart list", but 2 background tasks ran when it was asked' \
    "the refusal must name the shortfall"
  assert_equals "$before" "$(cat "$STATE/t1.status")" "a refused finish must append no status line"
  assert_equals 1 "$(unread_count)" "a refused finish must leave the request unacknowledged"
  pass "finish: a note the gate would refuse changes nothing"
}

test_finish_acknowledges_and_answers_for_a_worker() {
  local out
  new_case finish ship
  good_note
  out=$(as_session "$FINISH" "$NOTE") || fail "finish failed"$'\n'"$out"
  assert_equals 0 "$(unread_count)" "finish must acknowledge the request"
  assert_present "$STATE/t1.inbox/handled/001.msg" "the request must be in handled/"
  tail -n 1 "$STATE/t1.status" | grep -Eq "^paused \[corr=$CORR\] \[at=[0-9]+\]: ready for the context rollover; note at $NOTE\$" \
    || fail "the ready line must be the newest status line: $(cat "$STATE/t1.status")"
  pass "finish: a worker's note is checked, its request acknowledged, and its answer appended"
}

test_finish_answers_on_the_parent_channel_for_a_mate() {
  local out rc
  new_case mate secondmate
  printf '# Handoff\n\nNext step: keep watching.\n' > "$NOTE"
  printf 'x\n' > "$WORK/scratch.txt"
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "an unnamed uncommitted path must be refused"$'\n'"$out"
  assert_contains "$out" "the document does not name the uncommitted path" "the refusal must say why"
  assert_equals 1 "$(unread_count)" "a refused finish must leave the request unacknowledged"
  printf '\n## Uncommitted changes\n\n- scratch.txt: a note kept\n' >> "$NOTE"
  out=$(as_session "$FINISH" "$NOTE" "the old tab was left open") || fail "finish failed"$'\n'"$out"
  assert_equals 0 "$(unread_count)" "finish must acknowledge the request"
  assert_grep "done [corr=$CORR]" "$STATE/t1.status" "the done line must reach the parent channel"
  assert_grep "ready for the context rollover; note at $NOTE; left out: the old tab was left open" "$STATE/t1.status" \
    "the done line must carry what was left out"
  pass "finish: a second mate's document is checked and its done line sent in one call"
}

test_finish_without_a_request_does_nothing() {
  local out rc
  new_case norequest ship
  good_note
  out=$(as_session "$FINISH" "${NOTE%.md}-other.md"); rc=$?
  expect_code 1 "$rc" "a note no request names must be refused"$'\n'"$out"
  assert_contains "$out" "no rollover request in $STATE/t1.inbox names" "the refusal must say so"
  assert_equals 1 "$(unread_count)" "nothing may be acknowledged"
  pass "finish: a note no request names is refused"
}

test_a_scout_without_its_report_is_refused() {
  local out rc
  new_case scout scout
  good_note
  roll_waits "$(date +%s)"
  printf 'old findings\n' > "$HOME_DIR/data/t1/report.md"
  touch -t 202001010000 "$HOME_DIR/data/t1/report.md"
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "a report older than the request must be refused"$'\n'"$out"
  assert_contains "$out" "report.md was not written since the request" "the refusal must name the report"
  printf 'findings\n' > "$HOME_DIR/data/t1/report.md"
  out=$(as_session "$FINISH" "$NOTE") || fail "finish failed with a fresh report"$'\n'"$out"
  pass "finish: a scout is refused until its report is written"
}

test_a_request_no_roll_waits_for_is_not_acted_on() {
  local out rc before
  new_case gone ship
  good_note
  before=$(cat "$STATE/t1.status")
  bash -c '. "$1/bin/fm-roll-request-lib.sh"; fm_roll_wait_end "$2" t1' _ "$ROOT" "$STATE"
  out=$(as_session "$FACTS" "$NOTE"); rc=$?
  expect_code 1 "$rc" "facts must stop a session whose roll is gone"$'\n'"$out"
  assert_contains "$out" "no roll waits for this note any more" "facts must say the roll is gone"
  assert_not_contains "$out" "note case:" "facts must not invite a note nobody will use"
  assert_equals 0 "$(unread_count)" "a late request is still acknowledged, so it stops ringing"
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "finish must refuse a roll that is gone"$'\n'"$out"
  assert_contains "$out" "Nothing was changed; do not run this again." "the refusal must end the attempt"
  assert_not_contains "$out" "parent channel" "a worker has no parent channel to tell"
  assert_equals "$before" "$(cat "$STATE/t1.status")" "no ready line may be appended"

  new_case gone-mate secondmate
  printf '# Handoff\n\nNext step: keep watching.\n' > "$NOTE"
  bash -c '. "$1/bin/fm-roll-request-lib.sh"; fm_roll_wait_end "$2" t1' _ "$ROOT" "$STATE"
  out=$(as_session "$FINISH" "$NOTE"); rc=$?
  expect_code 1 "$rc" "finish must refuse a mate whose roll is gone"$'\n'"$out"
  assert_contains "$out" "Tell your parent channel" "a mate still owes its parent a line"
  assert_no_grep "done [corr=$CORR]" "$STATE/t1.status" "no done line may be sent"
  pass "a request no roll waits for gets no note and no ready answer"
}

test_mate_and_in_place_request_text() {
  local text running
  text=$(bash -c '. "$1/bin/fm-secondmate-restart-lib.sh"; fm_secondmate_rollover_request /m/data/handoffs/n.md "" 2' _ "$ROOT")
  assert_contains "$text" "1. Run this once: '$ROOT/bin/fm-roll-facts.sh' '/m/data/handoffs/n.md'" "the mate must read the facts in one call"
  assert_contains "$text" "'$ROOT/bin/fm-roll-finish.sh' '/m/data/handoffs/n.md'" "the mate must finish in one call"
  assert_contains "$text" "Write it in full every time" "a mate always writes the full document"
  assert_contains "$text" "put independent commands and checks in the same turn" "the mate must be asked to batch"
  assert_contains "$text" "Stop the background tasks and monitors you can stop" "a restarted mate still stops its tasks"
  text=$(bash -c '. "$1/bin/fm-secondmate-restart-lib.sh"; fm_secondmate_rollover_request /m/data/handoffs/n.md "" 0 /s/t1.inbox' _ "$ROOT")
  assert_contains "$text" "Run this once: FM_TASK_INBOX='/s/t1.inbox' '$ROOT/bin/fm-roll-facts.sh'" \
    "the facts command must carry the inbox that finds the request"
  assert_contains "$text" "FM_TASK_INBOX='/s/t1.inbox' '$ROOT/bin/fm-roll-finish.sh'" \
    "the finish command must carry it too"
  running=$(bash -c '. "$1/bin/fm-secondmate-restart-lib.sh"; fm_rollover_running_list_text "that document" 2' _ "$ROOT")
  assert_contains "$running" "Stop no background task, monitor or cron job" "an in-place roll must stop nothing"
  assert_contains "$running" "not needed: survives the clear - <what it is for>" "each running job must say what it is for"
  assert_contains "$running" "list at least 2 entries" "the count must still be named"
  pass "request text: a mate stops its tasks, an in-place roll lists them"
}

test_facts_lean_for_a_quiet_clean_worker
test_facts_full_lists_what_is_running_and_open
test_finish_refuses_a_note_the_gate_would_refuse
test_finish_acknowledges_and_answers_for_a_worker
test_finish_answers_on_the_parent_channel_for_a_mate
test_finish_without_a_request_does_nothing
test_a_scout_without_its_report_is_refused
test_a_request_no_roll_waits_for_is_not_acted_on
test_mate_and_in_place_request_text
