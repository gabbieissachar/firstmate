#!/usr/bin/env bash
# Tests for bin/fm-reply-mark.sh: one JSON line per mark on the task's own
# record (data/<task-id>/reply-marks.jsonl), never reply text, only for a task
# this home's backlog holds, serialized per task, and refused for the
# supervision branch.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-reply-mark)
MARK="$ROOT/bin/fm-reply-mark.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name> [<task-id>...]
  local home="$TMP_ROOT/$1" id
  shift
  mkdir -p "$home/data" "$home/state" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  for id in "$@"; do
    (cd "$home" && tasks-axi add "$id" "Task $id" --repo sample) >/dev/null || fail "could not add $id"
  done
  printf '%s\n' "$home"
}

mark() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$MARK" "$@"
}

test_in_out_clear_append_one_line_each_and_the_last_line_wins() {
  local home file out
  home=$(make_home append card-task)
  file="$home/data/card-task/reply-marks.jsonl"
  out=$(mark "$home" card-task in 2d824621:6ba04dfa:reply --source card) || fail "mark in failed"
  assert_equals 'in' "$(printf '%s' "$out" | jq -r .mark)" "the printed line did not carry the mark"
  assert_equals 'card' "$(printf '%s' "$out" | jq -r .by)" "the printed line did not carry the source"
  mark "$home" card-task out 2d824621:6ba04dfa:reply --source reader >/dev/null || fail "mark out failed"
  mark "$home" card-task clear 2d824621:9f9f9f9f:in --source reader >/dev/null || fail "mark clear failed"
  assert_equals 3 "$(wc -l < "$file" | tr -d ' ')" "three marks did not leave three lines"
  jq -e -s 'all(.[]; has("turn") and has("mark") and has("at") and has("by") and (.at | type == "number") and (keys | length == 4))' \
    "$file" >/dev/null || fail "a mark line is not the fixed record shape"
  assert_equals 'out' "$(jq -rs '[.[] | select(.turn == "2d824621:6ba04dfa:reply")] | last | .mark' "$file")" \
    "the last line for a turn did not win by file order"
  assert_equals 'clear' "$(jq -rs 'last | .mark' "$file")" "the file order was not append order"
  pass "fm-reply-mark.sh appends one fixed-shape line per mark, in order"
}

test_a_missing_task_is_refused_and_writes_nothing() {
  local home
  home=$(make_home missing real-task)
  if mark "$home" ghost-task in 2d824621:6ba04dfa:reply --source card 2>"$home/err"; then
    fail "a mark for a task this home does not hold was accepted"
  fi
  assert_contains "$(cat "$home/err")" "no task ghost-task" "the refusal did not name the missing task"
  [ ! -e "$home/data/ghost-task" ] || fail "a refused mark created data/<id>/"
  pass "fm-reply-mark.sh refuses a task the backlog does not hold and writes nothing"
}

test_bad_arguments_are_refused_before_anything_is_written() {
  local home status
  home=$(make_home bad bad-task)
  mark "$home" bad-task maybe 2d824621:6ba04dfa:reply --source card 2>/dev/null; status=$?
  assert_equals 2 "$status" "a bad mark was not a usage error"
  mark "$home" bad-task in 'two words' --source card 2>/dev/null; status=$?
  assert_equals 2 "$status" "a turn with whitespace was accepted"
  mark "$home" bad-task in 'a"b' --source card 2>/dev/null; status=$?
  assert_equals 2 "$status" "a turn with a quote was accepted"
  mark "$home" bad-task in "$(printf 'x%.0s' $(seq 1 81))" --source card 2>/dev/null; status=$?
  assert_equals 2 "$status" "an 81 character turn was accepted"
  mark "$home" bad-task in 2d824621:6ba04dfa:reply --source typed 2>/dev/null; status=$?
  assert_equals 2 "$status" "an unknown source was accepted"
  mark "$home" '../escape' in 2d824621:6ba04dfa:reply --source card 2>/dev/null; status=$?
  assert_equals 2 "$status" "a path-like task id was accepted"
  [ ! -e "$home/data/bad-task" ] || fail "a refused call created data/<id>/"
  pass "fm-reply-mark.sh validates mark, turn, source and task id before writing"
}

test_no_reply_text_can_be_passed() {
  local home status
  home=$(make_home notext text-task)
  mark "$home" text-task in 2d824621:6ba04dfa:reply --source card "some reply text" 2>/dev/null; status=$?
  assert_equals 2 "$status" "an extra reply-text argument was accepted"
  mark "$home" text-task in 2d824621:6ba04dfa:reply --source card --text "some reply text" 2>/dev/null; status=$?
  assert_equals 2 "$status" "a --text option was accepted"
  [ ! -e "$home/data/text-task/reply-marks.jsonl" ] || fail "a refused call wrote a mark"
  pass "fm-reply-mark.sh accepts no reply text"
}

test_the_task_directory_is_created_or_kept() {
  local home
  home=$(make_home dirs fresh-task kept-task)
  mkdir -p "$home/data/kept-task"
  printf '# Report\n' > "$home/data/kept-task/report.md"
  mark "$home" fresh-task in 2d824621:6ba04dfa:reply --source reader >/dev/null || fail "mark on a task with no directory failed"
  mark "$home" kept-task in 2d824621:6ba04dfa:reply --source reader >/dev/null || fail "mark on a task with a directory failed"
  [ -s "$home/data/fresh-task/reply-marks.jsonl" ] || fail "data/<id>/ was not created for a task without one"
  assert_equals '# Report' "$(cat "$home/data/kept-task/report.md")" "an existing task directory was disturbed"
  [ -s "$home/data/kept-task/reply-marks.jsonl" ] || fail "the mark was not written beside the report"
  pass "fm-reply-mark.sh creates data/<id>/ when absent and keeps it when present"
}

test_concurrent_marks_each_leave_one_whole_line() {
  local home file i pids=''
  home=$(make_home concurrent busy-task)
  file="$home/data/busy-task/reply-marks.jsonl"
  for i in 1 2 3 4 5 6 7 8; do
    mark "$home" busy-task in "aaaaaaaa:0000000$i:reply" --source reader >/dev/null &
    pids="$pids $!"
  done
  for i in $pids; do wait "$i" || fail "a concurrent mark failed"; done
  assert_equals 8 "$(wc -l < "$file" | tr -d ' ')" "concurrent marks did not leave eight lines"
  assert_equals 8 "$(jq -s 'map(.turn) | unique | length' "$file")" "a concurrent mark was lost or torn"
  pass "fm-reply-mark.sh keeps one whole line per concurrent mark"
}

test_the_supervision_branch_is_refused() {
  local home status
  home=$(make_home branch branch-task)
  FM_SUPERVISION_ACTOR=branch mark "$home" branch-task in 2d824621:6ba04dfa:reply --source card 2>/dev/null; status=$?
  assert_equals 6 "$status" "the supervision branch was not refused with the role-partition status"
  [ ! -e "$home/data/branch-task" ] || fail "a refused branch call created data/<id>/"
  pass "fm-reply-mark.sh refuses the supervision branch"
}

fm_test_run \
  test_in_out_clear_append_one_line_each_and_the_last_line_wins \
  test_a_missing_task_is_refused_and_writes_nothing \
  test_bad_arguments_are_refused_before_anything_is_written \
  test_no_reply_text_can_be_passed \
  test_the_task_directory_is_created_or_kept \
  test_concurrent_marks_each_leave_one_whole_line \
  test_the_supervision_branch_is_refused
