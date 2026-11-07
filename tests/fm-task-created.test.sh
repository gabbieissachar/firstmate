#!/usr/bin/env bash
# Tests for the creation time a new backlog task records (bin/fm-task-created-lib.sh):
# `bin/fm-tasks-axi.sh add|create` and the create path of `fm-captain-hold.sh hold`
# lead the new task's body with `Created: <UTC>`, the hold-set stamp stays the first
# line of a held task, an answer keeps the line, and tasks created any other way
# stay untouched.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-task-created-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-task-created-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-task-created)
PINNED=2026-11-07T10:00:00Z

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

in_home() {  # <home> <script> <args...>
  local home=$1 script=$2
  shift 2
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_TASK_CREATED_NOW="$PINNED" \
    FM_CAPTAIN_HOLD_NOW=2026-11-07T11:00:00Z "$ROOT/bin/$script" "$@"
}

body_of() {  # <home> <id> -> the task's shown body line
  in_home "$1" fm-tasks-axi.sh show "$2" | sed -n 's/^  body: //p'
}

test_reader_finds_the_line_wherever_the_stamp_sits() {
  local body found
  body=$(printf 'Captain hold set: 2026-11-07T11:00:00Z\n\nCreated: %s\n\nOrigin: x' "$PINNED")
  found=$(fm_task_created_from_body "$body") || fail "reader missed the line below a hold stamp"
  assert_equals "$PINNED" "$found" "reader returned the wrong stamp"
  fm_task_created_from_body $'Origin: x\nCreated: yesterday' && fail "reader accepted a malformed stamp"
  fm_task_created_from_body '' && fail "reader invented a stamp for an empty body"
  pass "fm_task_created_from_body reads the line and reports unknown otherwise"
}

test_add_leads_the_body_with_the_created_line() {
  local home
  home=$(make_home add-plain)
  in_home "$home" fm-tasks-axi.sh add plain-task "Plain task" --repo sample >/dev/null \
    || fail "add failed"
  assert_equals '"Created: 2026-11-07T10:00:00Z"' "$(body_of "$home" plain-task)" \
    "a task added without a body did not carry just the created line"
  pass "fm-tasks-axi.sh add records the creation time on a bodiless task"
}

test_add_keeps_the_callers_body_and_body_file_text() {
  local home
  home=$(make_home add-body)
  printf 'from file\nsecond line\n' > "$home/body.txt"
  in_home "$home" fm-tasks-axi.sh add inline-task "Inline" --repo sample --body "inline text" >/dev/null \
    || fail "add --body failed"
  in_home "$home" fm-tasks-axi.sh create file-task "File" --repo sample --body-file "$home/body.txt" >/dev/null \
    || fail "create --body-file failed"
  assert_equals '"Created: 2026-11-07T10:00:00Z\n\ninline text"' "$(body_of "$home" inline-task)" \
    "--body text was lost or reordered"
  assert_equals '"Created: 2026-11-07T10:00:00Z\n\nfrom file\nsecond line"' "$(body_of "$home" file-task)" \
    "--body-file text was lost or reordered"
  pass "fm-tasks-axi.sh add and create keep the caller's body text behind the created line"
}

test_add_help_and_unreadable_body_file_pass_through() {
  local home out
  home=$(make_home add-help)
  out=$(in_home "$home" fm-tasks-axi.sh add --help 2>&1) || fail "add --help failed"
  assert_contains "$out" "tasks-axi add" "add --help did not reach tasks-axi"
  if in_home "$home" fm-tasks-axi.sh add gone-task "Gone" --repo sample --body-file "$home/missing.txt" >/dev/null 2>&1; then
    fail "an unreadable --body-file was accepted"
  fi
  pass "fm-tasks-axi.sh add leaves help and unreadable body files to tasks-axi"
}

test_tasks_created_without_the_wrapper_carry_no_line() {
  local home
  home=$(make_home bare)
  (cd "$home" && tasks-axi add bare-task "Bare" --repo sample) >/dev/null || fail "bare add failed"
  assert_not_contains "$(in_home "$home" fm-tasks-axi.sh show bare-task)" "Created:" \
    "a task created by a bare tasks-axi gained a created line"
  pass "tasks created without the wrapper stay unstamped"
}

test_hold_create_keeps_the_stamp_first_and_the_created_line_below() {
  local home body
  home=$(make_home hold-create)
  in_home "$home" fm-captain-hold.sh hold held-task --title "Held" --reason "captain decides" \
    --origin origin-task >/dev/null || fail "hold failed to create the task"
  body=$(body_of "$home" held-task)
  case "$body" in
    '"Captain hold set: 2026-11-07T11:00:00Z\n'*) ;;
    *) fail "the hold-set stamp is not the first body line: $body" ;;
  esac
  assert_contains "$body" 'Created: 2026-11-07T10:00:00Z' "the held task lost its created line"
  assert_contains "$body" 'Captain hold origin: origin-task' "the held task lost its origin line"
  in_home "$home" fm-captain-hold.sh open held-task || fail "the created task is not an open captain call"
  pass "fm-captain-hold.sh hold creates a task with the created line below its hold-set stamp"
}

test_hold_on_an_existing_task_adds_no_created_line() {
  local home
  home=$(make_home hold-existing)
  (cd "$home" && tasks-axi add old-task "Old" --repo sample) >/dev/null || fail "bare add failed"
  in_home "$home" fm-captain-hold.sh hold old-task --reason "captain decides" >/dev/null \
    || fail "hold failed on an existing task"
  assert_not_contains "$(body_of "$home" old-task)" "Created:" "holding an old task stamped a creation time"
  pass "fm-captain-hold.sh hold leaves an existing task without a created line"
}

test_answer_keeps_the_created_line() {
  local home
  home=$(make_home answer)
  in_home "$home" fm-captain-hold.sh hold answered-task --title "Answered" --reason "captain decides" \
    >/dev/null || fail "hold failed"
  printf 'go ahead\n' > "$home/decision.txt"
  in_home "$home" fm-captain-hold.sh answer answered-task --decision-file "$home/decision.txt" >/dev/null \
    || fail "answer failed"
  assert_contains "$(body_of "$home" answered-task)" 'Created: 2026-11-07T10:00:00Z' \
    "the answered task lost its created line"
  in_home "$home" fm-captain-hold.sh open answered-task && fail "the answered task is still an open call"
  pass "fm-captain-hold.sh answer keeps the created line and still closes the call"
}

fm_test_run \
  test_reader_finds_the_line_wherever_the_stamp_sits \
  test_add_leads_the_body_with_the_created_line \
  test_add_keeps_the_callers_body_and_body_file_text \
  test_add_help_and_unreadable_body_file_pass_through \
  test_tasks_created_without_the_wrapper_carry_no_line \
  test_hold_create_keeps_the_stamp_first_and_the_created_line_below \
  test_hold_on_an_existing_task_adds_no_created_line \
  test_answer_keeps_the_created_line
