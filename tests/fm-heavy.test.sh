#!/usr/bin/env bash
# fm-heavy.test.sh - behavior tests for bin/fm-heavy.sh, the two queues for
# heavy commands. The turn tests use real processes and the real lockf in a
# scratch folder, so they run only where lockf exists (macOS). Elsewhere the
# suite reports a skip after checking the refusal and the argument handling.
# Order is asserted from the marks jobs write, never from elapsed time.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# A turn that wraps this suite must not reach into its cases.
unset FM_HEAVY_HELD FM_HEAVY_HELD_PID \
  FM_HEAVY_TEST_LIMIT_SECONDS FM_HEAVY_TEST_WAIT_SECONDS

HEAVY="$ROOT/bin/fm-heavy.sh"
TMP_ROOT=$(fm_test_tmproot fm-heavy)
# No case may reach the live queues of this machine.
export FM_HEAVY_DIR="$TMP_ROOT/no-case"
D=''
JOB_PID=''

# job <dir> <name>: marks its start, waits for <dir>/release.<name>, marks its end.
JOB="$TMP_ROOT/job.sh"
cat >"$JOB" <<'SH'
#!/usr/bin/env bash
dir=$1 name=$2
printf '%s\n' "$$" >"$dir/pid.$name"
printf 'start %s\n' "$name" >>"$dir/marks"
i=0
while [ ! -e "$dir/release.$name" ] && [ "$i" -lt 2400 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf 'end %s\n' "$name" >>"$dir/marks"
SH

new_case() {  # <name>: sets D and the scratch queue folder
  D="$TMP_ROOT/$1"
  mkdir -p "$D"
  : >"$D/marks"
  export FM_HEAVY_DIR="$D/q"
}

# Polls for a condition. The bound is generous so a loaded machine does not fail.
wait_until() {  # <what> <command...>
  local what=$1 i=0
  shift
  while ! "$@" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 1200 ] || fail "timed out waiting for $what"
    sleep 0.05
  done
}

marked() { grep -qx -- "$1" "$D/marks"; }
release() { : >"$D/release.$1"; }
gone() { ! kill -0 "$1" 2>/dev/null; }
listed_waiting() { "$HEAVY" status | grep -q "^  waiting [^:]*: \"$1\" "; }

# The tool's perl child is asleep, that is in the kernel's queue for the lock.
queued() {  # <tool-pid>
  ps -axo ppid=,stat=,comm= |
    awk -v parent="$1" '$1 == parent && $2 ~ /^[SI]/ && $3 ~ /perl$/ { found = 1 } END { exit !found }'
}

# Hundredths of a processor second used by the children of a process.
child_cpu_centiseconds() {  # <parent-pid>
  ps -axo ppid=,time= | awk -v parent="$1" '
    $1 == parent {
      count = split($2, part, /[:-]/)
      seconds = 0
      for (i = 1; i <= count; i++) seconds = seconds * 60 + part[i]
      total += seconds
    }
    END { printf "%d", total * 100 }'
}

# Starts a marker job in the background; JOB_PID is the tool's process.
start_job() {  # <queue> <name> [tool options...]
  local queue=$1 name=$2
  shift 2
  "$HEAVY" run "$queue" --label "$name" "$@" -- bash "$JOB" "$D" "$name" >"$D/out.$name" 2>&1 &
  JOB_PID=$!
}

finish_job() {  # <pid> <expected-status> <label>
  local status=0
  wait "$1" 2>/dev/null || status=$?
  expect_code "$2" "$status" "$3"
}

assert_marks() {  # <expected> <message>
  assert_equals "$1" "$(cat "$D/marks")" "$2"
}

# --- portable: these need no lockf ------------------------------------------

test_refuses_without_lockf() {
  new_case no-lockf
  local path out status=0
  path=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lockf)
  out=$(PATH="$path" "$HEAVY" run heavy -- touch "$D/ran" 2>&1) || status=$?
  expect_code 2 "$status" "run without lockf"
  assert_contains "$out" "no lockf" "the refusal names what is missing"
  assert_contains "$out" "nothing was run" "the refusal says nothing ran"
  assert_absent "$D/ran" "a command ran although no turn could be taken"
  assert_absent "$FM_HEAVY_DIR" "a refused run made the queue folder"
  status=0
  out=$(PATH="$path" "$HEAVY" status 2>&1) || status=$?
  expect_code 2 "$status" "status without lockf"
  assert_contains "$out" "no lockf" "status refuses the same way"
  pass "without lockf, run and status refuse and run nothing"
}

test_refuses_bad_arguments() {
  new_case arguments
  local status out bad
  for bad in 0 91 100 abc 1.5 -3 ''; do
    status=0
    out=$("$HEAVY" run heavy --limit "$bad" -- touch "$D/ran" 2>&1) || status=$?
    expect_code 2 "$status" "--limit '$bad'"
    assert_contains "$out" "--limit takes a whole number" "--limit '$bad' is named"
  done
  for bad in 1441 soon; do
    status=0
    out=$("$HEAVY" run heavy --wait "$bad" -- touch "$D/ran" 2>&1) || status=$?
    expect_code 2 "$status" "--wait '$bad'"
    assert_contains "$out" "--wait takes a whole number" "--wait '$bad' is named"
  done
  for bad in "" "run" "run build -- true" "run heavy" "run heavy --" "run heavy true" \
    "run heavy --limit" "run heavy --fast -- true" "status now" "stop"; do
    status=0
    # shellcheck disable=SC2086 # each word is one argument
    out=$("$HEAVY" $bad 2>&1) || status=$?
    expect_code 2 "$status" "fm-heavy $bad"
    assert_contains "$out" "usage: fm-heavy run" "fm-heavy $bad shows the usage"
  done
  assert_absent "$D/ran" "a refused call ran its command"
  pass "a wrong call exits 2 and runs nothing"
}

test_a_link_finds_the_tool() {
  new_case link
  local out
  mkdir -p "$D/bin" "$D/other"
  ln -s "$HEAVY" "$D/bin/fm-heavy"
  ln -s ../bin/fm-heavy "$D/other/fm-heavy"
  out=$("$D/other/fm-heavy" --help 2>&1) || fail "--help through a chain of links failed: $out"
  assert_contains "$out" "fm-heavy.sh run <swift|heavy>" "--help prints the header"
  pass "the tool finds its own folder through links"
}

# --- turns: the real lockf --------------------------------------------------

test_one_queue_never_overlaps() {
  new_case one-queue
  local a b
  start_job swift a
  a=$JOB_PID
  wait_until "a to start" marked "start a"
  start_job swift b
  b=$JOB_PID
  wait_until "b to queue" queued "$b"
  sleep 0.3
  release b
  release a
  finish_job "$a" 0 "first job"
  finish_job "$b" 0 "second job"
  assert_marks $'start a\nend a\nstart b\nend b' "two jobs of one queue overlapped"
  assert_equals 1 "$(grep -c '^fm-heavy: swift turn started for "a" after [0-9.]* min of waiting, load ' "$D/out.a")" \
    "one line at the start"
  assert_equals 1 "$(grep -c '^fm-heavy: swift turn ended for "a": waited [0-9.]* min, ran [0-9.]* min, exit 0, load ' "$D/out.a")" \
    "one line at the end"
  pass "two jobs in one queue never overlap"
}

test_two_queues_run_together() {
  new_case two-queues
  local s h
  start_job swift s
  s=$JOB_PID
  start_job heavy h
  h=$JOB_PID
  wait_until "the swift job to start" marked "start s"
  wait_until "the heavy job to start" marked "start h"
  release s
  release h
  finish_job "$s" 0 "swift job"
  finish_job "$h" 0 "heavy job"
  pass "one job in each queue runs at the same time"
}

test_waiters_run_in_the_order_they_came() {
  new_case order
  local holder name pids=''
  start_job heavy h
  holder=$JOB_PID
  wait_until "the holder to start" marked "start h"
  for name in w1 w2 w3; do
    release "$name"
    start_job heavy "$name"
    pids="$pids $JOB_PID"
    wait_until "$name to queue" queued "$JOB_PID"
    sleep 0.5
  done
  release h
  finish_job "$holder" 0 "holder"
  for name in $pids; do
    finish_job "$name" 0 "waiter"
  done
  assert_marks $'start h\nend h\nstart w1\nend w1\nstart w2\nend w2\nstart w3\nend w3' \
    "waiters did not run in the order they came"
  pass "three waiters run in the order they came"
}

test_a_waiter_sleeps_in_the_kernel() {
  new_case idle-waiter
  local holder waiter used
  start_job heavy h
  holder=$JOB_PID
  wait_until "the holder to start" marked "start h"
  release w
  start_job heavy w
  waiter=$JOB_PID
  wait_until "the waiter to queue" queued "$waiter"
  sleep 4
  # Asleep it uses next to nothing; a retry loop gets far more than this even
  # when the machine is several times overloaded.
  used=$(child_cpu_centiseconds "$waiter")
  [ "$used" -le 20 ] || fail "a waiter used $used hundredths of a processor second in 4 seconds of waiting"
  queued "$waiter" || fail "the waiter is no longer asleep in the queue"
  release h
  finish_job "$holder" 0 "holder"
  finish_job "$waiter" 0 "waiter"
  pass "a waiter waits in the kernel, not in a loop"
}

test_the_limit_stops_the_command_and_its_children() {
  new_case limit
  local slow next status=0
  cat >"$D/slow.sh" <<'SH'
#!/usr/bin/env bash
sleep 300 &
printf '%s\n' "$!" >"$1/child"
wait
SH
  FM_HEAVY_TEST_LIMIT_SECONDS=8 "$HEAVY" run heavy --label slow -- bash "$D/slow.sh" "$D" >"$D/out.slow" 2>&1 &
  slow=$!
  wait_until "the slow job's child" test -s "$D/child"
  release next
  start_job heavy next
  next=$JOB_PID
  wait_until "the next job to queue" queued "$next"
  wait "$slow" 2>/dev/null || status=$?
  expect_code 124 "$status" "a job over its limit"
  finish_job "$next" 0 "the next waiter"
  marked "start next" || fail "the next waiter did not run"
  wait_until "the slow job's child to end" gone "$(cat "$D/child")"
  assert_grep "exit 124" "$D/out.slow" "the end line carries the status"
  assert_grep "ask for more with --limit <minutes>, up to 90" "$D/out.slow" \
    "the line says how to ask for more"
  pass "a job over its limit is stopped with its child, and the next one runs"
}

test_a_long_wait_runs_nothing() {
  new_case long-wait
  local holder status=0 out
  start_job heavy h
  holder=$JOB_PID
  wait_until "the holder to start" marked "start h"
  out=$(FM_HEAVY_TEST_WAIT_SECONDS=1 "$HEAVY" run heavy -- touch "$D/ran" 2>&1) || status=$?
  expect_code 75 "$status" "a wait that is too long"
  assert_contains "$out" "nothing was run" "the line says nothing ran"
  assert_equals 1 "$(printf '%s\n' "$out" | grep -c .)" "a wait that ran out prints one line only"
  status=0
  "$HEAVY" run heavy --wait 0 -- touch "$D/ran" >/dev/null 2>&1 || status=$?
  expect_code 75 "$status" "--wait 0 on a held queue"
  assert_absent "$D/ran" "a job that got no turn ran its command"
  assert_not_contains "$("$HEAVY" status)" "waiting" "a job that gave up is still listed"
  release h
  finish_job "$holder" 0 "holder"
  pass "a wait that is too long exits 75 and runs nothing"
}

test_a_killed_tool_frees_the_turn() {
  new_case killed
  local tool command
  start_job heavy k
  tool=$JOB_PID
  wait_until "the job to start" marked "start k"
  command=$(cat "$D/pid.k")
  kill -9 "$tool"
  wait "$tool" 2>/dev/null
  assert_contains "$("$HEAVY" status)" "heavy: free" "status after a killed holder"
  "$HEAVY" run heavy --wait 0 -- true >/dev/null 2>&1 || fail "the turn of a killed tool was not free"
  wait_until "the killed tool's command to end" gone "$command"
  pass "kill -9 on the tool frees the turn and ends the command"
}

test_a_killed_process_group_still_ends_the_command() {
  new_case killed-group
  local tool command group
  set -m
  start_job heavy g
  set +m
  tool=$JOB_PID
  wait_until "the job to start" marked "start g"
  command=$(cat "$D/pid.g")
  group=$(ps -o pgid= -p "$tool" | tr -d ' ')
  assert_equals "$tool" "$group" "fixture: the tool leads its own process group"
  kill -9 -- "-$tool"
  wait "$tool" 2>/dev/null
  wait_until "the command to end" gone "$command"
  pass "kill -9 on the tool's whole process group still ends the command"
}

test_term_ends_the_command_before_the_turn_is_free() {
  new_case term
  local tool next status=0
  cat >"$D/slow-exit.sh" <<'SH'
#!/usr/bin/env bash
exec 2>/dev/null # its own notice for the sleep that the TERM also ends
trap 'sleep 1; printf "cleaned a\n" >>"$1/marks"; exit 0' TERM
printf 'start a\n' >>"$1/marks"
while :; do sleep 0.05; done
SH
  "$HEAVY" run heavy -- bash "$D/slow-exit.sh" "$D" >"$D/out.a" 2>&1 &
  tool=$!
  wait_until "the job to start" marked "start a"
  release b
  start_job heavy b
  next=$JOB_PID
  wait_until "b to queue" queued "$next"
  kill -TERM "$tool"
  wait "$tool" 2>/dev/null || status=$?
  expect_code 143 "$status" "a tool that got TERM"
  finish_job "$next" 0 "the next job"
  assert_marks $'start a\ncleaned a\nstart b\nend b' "the next job started before the stopped command ended"
  assert_equals 2 "$(grep -c . "$D/out.a")" "the tool printed more than its start and end lines"
  pass "TERM on the tool ends the command before the turn is free"
}

test_term_on_a_waiting_tool_runs_nothing() {
  new_case term-waiting
  local holder waiter status=0
  start_job heavy h
  holder=$JOB_PID
  wait_until "the holder to start" marked "start h"
  start_job heavy w
  waiter=$JOB_PID
  wait_until "the waiter to queue" queued "$waiter"
  kill -TERM "$waiter"
  wait "$waiter" 2>/dev/null || status=$?
  expect_code 143 "$status" "a waiting tool that got TERM"
  assert_equals 'fm-heavy: stopped while waiting for the heavy turn, nothing was run' "$(cat "$D/out.w")" \
    "a stopped waiter prints one line"
  assert_not_contains "$("$HEAVY" status)" "waiting" "a stopped waiter is still listed"
  release h
  finish_job "$holder" 0 "holder"
  assert_marks $'start h\nend h' "a stopped waiter ran its command"
  pass "TERM on a waiting tool runs nothing"
}

# Also the caller's streams: a killed waiter stays in line until its turn, so it
# must not keep the caller's output open until then.
test_a_killed_waiter_holds_up_nobody() {
  new_case killed-waiter
  local holder dead next reader
  start_job heavy h
  holder=$JOB_PID
  wait_until "the holder to start" marked "start h"
  mkfifo "$D/stream"
  cat "$D/stream" >"$D/stream.out" &
  reader=$!
  "$HEAVY" run heavy --label dead -- bash "$JOB" "$D" dead >"$D/stream" 2>&1 &
  dead=$!
  wait_until "the waiter to queue" queued "$dead"
  kill -9 "$dead"
  wait "$dead" 2>/dev/null
  wait_until "the killed waiter's output to close" gone "$reader"
  assert_not_contains "$("$HEAVY" status)" "waiting" "a killed waiter is still listed"
  release w
  start_job heavy w
  next=$JOB_PID
  wait_until "the next waiter to queue" queued "$next"
  release h
  finish_job "$holder" 0 "holder"
  finish_job "$next" 0 "the waiter behind the killed one"
  assert_marks $'start h\nend h\nstart w\nend w' "the killed waiter ran its command or blocked the queue"
  pass "a killed waiter runs nothing and holds up nobody"
}

test_nested_calls() {
  new_case nested
  local out status=0 ended
  "$HEAVY" run heavy -- "$HEAVY" run heavy --wait 0 -- touch "$D/inner" >"$D/out" 2>&1 ||
    fail "a nested call for the same queue did not run: $(cat "$D/out")"
  assert_present "$D/inner" "the nested command did not run"
  out=$("$HEAVY" run heavy -- "$HEAVY" run swift -- touch "$D/other" 2>&1) || status=$?
  expect_code 2 "$status" "a nested call for the other queue"
  assert_contains "$out" "refused" "the refusal is said"
  assert_absent "$D/other" "a refused nested command ran"
  sleep 0 &
  ended=$!
  wait "$ended"
  out=$(FM_HEAVY_HELD=swift FM_HEAVY_HELD_PID=$ended "$HEAVY" run heavy -- true 2>&1) ||
    fail "a value left over from an ended turn refused the call: $out"
  assert_contains "$out" "heavy turn started" "a left-over value must not skip the turn"
  pass "a nested call runs for the same queue and is refused for the other"
}

test_the_commands_status_and_input_come_through() {
  new_case status-codes
  local status out code
  for code in 7 75 124; do
    status=0
    out=$("$HEAVY" run heavy -- sh -c "exit $code" 2>&1) || status=$?
    expect_code "$code" "$status" "the command's own status"
    assert_not_contains "$out" "stopped at the" "status $code of the command is not the limit"
  done
  status=0
  "$HEAVY" run swift -- "$D/no-such-command" >/dev/null 2>&1 || status=$?
  expect_code 127 "$status" "a command that does not exist"
  "$HEAVY" run swift --wait 0 -- true >/dev/null 2>&1 || fail "a command that did not exist kept the turn"
  out=$(printf 'typed\n' | "$HEAVY" run heavy -- cat 2>/dev/null)
  assert_equals typed "$out" "the command reads the tool's input"
  pass "the command's status and input come through"
}

test_a_command_path_with_a_space_runs() {
  new_case spaced
  local out
  printf '#!/bin/sh\nprintf ran\n' >"$D/my check.sh"
  chmod +x "$D/my check.sh"
  out=$("$HEAVY" run heavy -- "$D/my check.sh" 2>/dev/null) || fail "a path with a space did not run"
  assert_equals ran "$out" "the path was run as one program"
  pass "a command path with a space and no arguments runs as a program"
}

test_the_folder_is_the_machine_wide_state_folder() {
  new_case folder
  env -u FM_HEAVY_DIR HOME="$D/home" XDG_STATE_HOME= "$HEAVY" run heavy -- true >/dev/null 2>&1 ||
    fail "a run with the default folder failed"
  assert_present "$D/home/.local/state/firstmate/heavy/heavy.lock" "the default folder is under HOME"
  env -u FM_HEAVY_DIR HOME="$D/home" XDG_STATE_HOME="$D/state" "$HEAVY" run swift -- true >/dev/null 2>&1 ||
    fail "a run with XDG_STATE_HOME failed"
  assert_present "$D/state/firstmate/heavy/swift.lock" "XDG_STATE_HOME moves the folder"
  pass "the queues live in the machine-wide state folder"
}

test_a_helper_left_running_does_not_keep_the_turn() {
  new_case helper
  local helper
  # shellcheck disable=SC2016 # expanded by the command's own shell
  "$HEAVY" run heavy -- bash -c 'sleep 60 >/dev/null 2>&1 & printf "%s\n" "$!" >"$1"' _ "$D/helper" \
    >/dev/null 2>&1 || fail "the command with a helper failed"
  helper=$(cat "$D/helper")
  kill -0 "$helper" 2>/dev/null || fail "fixture: the helper is not running"
  "$HEAVY" run heavy --wait 0 -- true >/dev/null 2>&1 || fail "a helper left running kept the turn"
  kill "$helper"
  pass "a helper left running does not keep the turn"
}

test_status_names_the_holder_and_the_waiters() {
  new_case status
  local holder waiter out secret=made-up-secret-value
  mkdir -p "$D/work dir"
  assert_equals $'swift: free\nheavy: free' "$("$HEAVY" status)" "status before any job"
  (
    cd "$D/work dir" || exit 1
    FM_HOME="$D/home-x" FM_TASK_ID=task-7 exec "$HEAVY" run heavy --label 'the build' -- \
      bash "$JOB" "$D" h "$secret"
  ) >"$D/out.h" 2>&1 &
  holder=$!
  wait_until "the holder to start" marked "start h"
  start_job heavy w --label $'next\njob'
  waiter=$JOB_PID
  wait_until "the waiter to be listed" listed_waiting "next job"
  out=$("$HEAVY" status)
  printf '%s\n' "$out" | grep -q '^swift: free$' || fail "status: the other queue: $out"
  printf '%s\n' "$out" |
    grep -q "^heavy: held [0-9]*m[0-9]*s of 30 min by \"the build\" (home home-x, task task-7, process $holder, folder .*/work dir)$" ||
    fail "status does not name the holder: $out"
  printf '%s\n' "$out" | grep -q "^  waiting [0-9]*m[0-9]*s: \"next job\" (home -, task -, process $waiter, " ||
    fail "status does not list the waiter: $out"
  assert_equals 3 "$(printf '%s\n' "$out" | grep -c .)" "status prints one line for each job"
  if grep -rq "$secret" "$FM_HEAVY_DIR"; then
    fail "a record holds the command line"
  fi
  release h
  release w
  finish_job "$holder" 0 "holder"
  finish_job "$waiter" 0 "waiter"
  assert_equals $'swift: free\nheavy: free' "$("$HEAVY" status)" "status after both jobs"
  assert_equals $'heavy.lock' "$(ls -A "$FM_HEAVY_DIR")" "a finished job left a record"
  pass "status names the holder and the waiters, and free after them"
}

test_status_shows_each_turns_limit() {
  new_case limits
  local s h out
  start_job swift s
  s=$JOB_PID
  start_job heavy h --limit 90
  h=$JOB_PID
  wait_until "the swift job to start" marked "start s"
  wait_until "the heavy job to start" marked "start h"
  out=$("$HEAVY" status)
  assert_contains "$out" "of 20 min by \"s\"" "swift's default limit"
  assert_contains "$out" "of 90 min by \"h\"" "a limit asked for"
  release s
  release h
  finish_job "$s" 0 "swift job"
  finish_job "$h" 0 "heavy job"
  pass "status shows the limit of each turn"
}

test_plain_lockf_users_and_the_tool_exclude_each_other() {
  new_case plain
  local plain tool out status=0
  # An old hand-made lock file, given to the tool as a second name by a hard link.
  mkdir -p "$FM_HEAVY_DIR"
  : >"$D/old.lock"
  ln "$D/old.lock" "$FM_HEAVY_DIR/swift.lock"
  lockf -k "$D/old.lock" bash "$JOB" "$D" plain &
  plain=$!
  wait_until "the plain holder to start" marked "start plain"
  start_job swift tool
  tool=$JOB_PID
  wait_until "the tool to queue" queued "$tool"
  out=$("$HEAVY" status)
  assert_contains "$out" "swift: held by a plain lockf - process " "status names a plain holder"
  if command -v lsof >/dev/null 2>&1 || [ -x /usr/sbin/lsof ]; then
    assert_contains "$out" "process $plain (" "status names the plain holder's process"
    assert_contains "$out" "), running 0m" "status gives the plain holder's age"
  fi
  if marked "start tool"; then
    fail "the tool ran while a plain lockf held the file"
  fi
  release plain
  wait "$plain" || fail "the plain lockf job failed"
  wait_until "the tool's job to start" marked "start tool"
  lockf -k -s -t 0 "$D/old.lock" true || status=$?
  expect_code 75 "$status" "a plain lockf while the tool holds the turn"
  release tool
  finish_job "$tool" 0 "the tool"
  assert_marks $'start plain\nend plain\nstart tool\nend tool' "the two users overlapped"
  pass "plain lockf -k users and the tool exclude each other"
}

test_a_broken_record_does_no_harm() {
  new_case broken
  local plain out
  mkdir -p "$FM_HEAVY_DIR"
  printf 'pid=abc\n\001\002\003 junk\nsince=\n' >"$FM_HEAVY_DIR/heavy.holder"
  printf 'garbage' >"$FM_HEAVY_DIR/heavy.waiter.1"
  : >"$FM_HEAVY_DIR/heavy.lock"
  assert_equals $'swift: free\nheavy: free' "$("$HEAVY" status)" "broken records with a free lock"
  lockf -k "$FM_HEAVY_DIR/heavy.lock" bash "$JOB" "$D" plain &
  plain=$!
  wait_until "the plain holder to start" marked "start plain"
  out=$("$HEAVY" status)
  assert_contains "$out" "heavy: held by a plain lockf" "a broken record is not a holder"
  assert_not_contains "$out" "waiting" "a broken record is not a waiter"
  release plain
  wait "$plain" || fail "the plain lockf job failed"
  "$HEAVY" run heavy --wait 0 -- true >/dev/null 2>&1 || fail "broken records stopped a run"
  pass "a broken record file does no harm"
}

test_a_folder_that_cannot_be_written_refuses() {
  new_case read-only
  local status out folder
  if [ "$(id -u)" -eq 0 ]; then
    pass "not run as root: a folder that cannot be written cannot be made"
    return 0
  fi
  mkdir -p "$D/closed"
  chmod 500 "$D/closed"
  for folder in "$D/closed" "$D/closed/q"; do
    status=0
    out=$(FM_HEAVY_DIR=$folder "$HEAVY" run heavy -- touch "$D/ran" 2>&1) || status=$?
    expect_code 2 "$status" "a folder that cannot be written"
    assert_contains "$out" "nothing was run" "the refusal says nothing ran"
  done
  chmod 700 "$D/closed"
  mkdir -p "$FM_HEAVY_DIR"
  : >"$FM_HEAVY_DIR/heavy.lock"
  chmod 400 "$FM_HEAVY_DIR/heavy.lock"
  status=0
  out=$("$HEAVY" run heavy -- touch "$D/ran" 2>&1) || status=$?
  expect_code 2 "$status" "a lock file that cannot be opened"
  assert_contains "$out" "cannot open" "the refusal names the lock file"
  assert_absent "$D/ran" "a command ran without a turn"
  pass "a folder that cannot be written refuses and runs nothing"
}

if command -v lockf >/dev/null 2>&1; then
  fm_test_run \
    test_refuses_without_lockf \
    test_refuses_bad_arguments \
    test_a_link_finds_the_tool \
    test_one_queue_never_overlaps \
    test_two_queues_run_together \
    test_waiters_run_in_the_order_they_came \
    test_a_waiter_sleeps_in_the_kernel \
    test_status_shows_each_turns_limit \
    test_the_limit_stops_the_command_and_its_children \
    test_a_long_wait_runs_nothing \
    test_a_killed_tool_frees_the_turn \
    test_a_killed_process_group_still_ends_the_command \
    test_term_ends_the_command_before_the_turn_is_free \
    test_term_on_a_waiting_tool_runs_nothing \
    test_a_killed_waiter_holds_up_nobody \
    test_nested_calls \
    test_the_commands_status_and_input_come_through \
    test_a_command_path_with_a_space_runs \
    test_the_folder_is_the_machine_wide_state_folder \
    test_a_helper_left_running_does_not_keep_the_turn \
    test_status_names_the_holder_and_the_waiters \
    test_plain_lockf_users_and_the_tool_exclude_each_other \
    test_a_broken_record_does_no_harm \
    test_a_folder_that_cannot_be_written_refuses
else
  # First line of output, so the test runner counts this as a skip, not a pass.
  echo "skip: lockf not found, so the turn tests did not run"
  fm_test_run \
    test_refuses_without_lockf \
    test_refuses_bad_arguments \
    test_a_link_finds_the_tool
fi
