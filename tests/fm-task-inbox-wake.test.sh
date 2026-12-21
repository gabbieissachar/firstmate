#!/usr/bin/env bash
# Portable checks for the Claude task-inbox Stop-hook waiter and the PreToolUse step
# that surfaces a waiting rollover request mid-turn.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WAKE="$ROOT/bin/fm-task-inbox-wake.sh"
PRETOOL="$ROOT/bin/fm-task-inbox-pretool.sh"
INBOX_LIB="$ROOT/bin/fm-task-inbox-lib.sh"
ACK="$ROOT/bin/fm-task-inbox-ack.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-task-inbox-wake.XXXXXX")

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

write_record() {
  local state=$1 task=$2 body=$3
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_task_inbox_write "$2" "$3" "$4"' \
    _ "$INBOX_LIB" "$state" "$task" "$body" >/dev/null \
    || fail "could not write the test record"
}

test_waiter_wakes_once_and_ignores_handled() {
  local state="$TMP_ROOT/once/state" inbox out rc
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'wake the worker'
  out="$TMP_ROOT/once/out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "the waiter should exit 2 after waking a new record, got $rc"
  [ "$(sed -n 1p "$out")" = ": Firstmate instruction waiting: read, act on and mv each \"\$FM_TASK_INBOX\"/*.msg to handled/." ] \
    || fail "the waiter's first line must stay the constant doorbell"
  [ "$(grep -c "^$ACK " "$out")" -eq 1 ] || fail "the waiter should print one acknowledging command for the one record: $(cat "$out")"
  [ "$(grep "^$ACK " "$out")" = "$ACK 001" ] \
    || fail "the waiter printed the wrong acknowledging command: $(grep "^$ACK " "$out")"
  [ "$(cat "$inbox/.woken")" = 001.msg ] || fail "the waiter did not record its one wake"

  mv "$inbox/001.msg" "$inbox/handled/"
  write_record "$state" t1 'already handled'
  mv "$inbox/002.msg" "$inbox/handled/"
  : > "$out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=1 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || fail "a handled-only inbox should not wake"
  [ ! -s "$out" ] || fail "a handled-only inbox emitted a doorbell"
  [ "$(cat "$inbox/.woken")" = 001.msg ] || fail "handled records should not be added to .woken"
  pass "task-inbox waiter wakes one unhandled record and ignores handled records"
}

test_waiter_claims_one_owner() {
  local state="$TMP_ROOT/claim/state" inbox out1 out2 rc1 rc2 p1 p2
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'one owner only'
  out1="$TMP_ROOT/claim/one.out"; out2="$TMP_ROOT/claim/two.out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out1" & p1=$!
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out2" & p2=$!
  wait "$p1"; rc1=$?
  wait "$p2"; rc2=$?
  if ! (( (rc1 == 2 && rc2 == 0) || (rc1 == 0 && rc2 == 2) )); then
    fail "exactly one waiter should claim the record, got $rc1 and $rc2"
  fi
  [ "$(grep -c '^001.msg$' "$inbox/.woken")" -eq 1 ] || fail "the record was claimed more than once"
  pass "task-inbox waiter uses one owner and emits one wake for a record"
}

# Each Stop hook starts a fresh waiter, so a worker's second and third steers
# must wake exactly like its first: the previous waiter's exit must not leave a
# claim that silences every later one.
test_waiter_wakes_for_every_later_record() {
  local state="$TMP_ROOT/later/state" inbox out rc n
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  out="$TMP_ROOT/later/out"
  for n in 1 2 3; do
    write_record "$state" t1 "steer $n"
    : > "$out"
    rc=0
    FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
      FM_TASK_INBOX_WAKE_MAX_SECS=3 FM_SESSION_WAITER_TICK_SECS=1 \
      bash "$WAKE" >"$out" || rc=$?
    [ "$rc" -eq 2 ] || fail "steer $n should wake its waiter (exit 2), got $rc"
    [ -s "$out" ] || fail "steer $n woke without emitting the doorbell"
    mv "$inbox/00$n.msg" "$inbox/handled/"
  done
  [ "$(grep -c '^00[123].msg$' "$inbox/.woken")" -eq 3 ] || fail "each of the three records should be woken exactly once"
  pass "task-inbox waiter wakes for the second and third record of one inbox"
}

# A waiter killed outright (the harness exits mid-wait) runs no exit handler, so
# the next waiter must recognise the dead owner and take over.
test_waiter_takes_over_from_a_killed_owner() {
  local state="$TMP_ROOT/killed/state" inbox out rc idle
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  mkdir -p "$inbox/handled"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=30 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >/dev/null 2>&1 & idle=$!
  sleep 2
  kill -KILL "$idle" 2>/dev/null || fail "the idle waiter exited before it could be killed"
  wait "$idle" 2>/dev/null || true
  write_record "$state" t1 'after a killed owner'
  out="$TMP_ROOT/killed/out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=3 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "a new waiter should take over from a killed owner and wake, got $rc"
  [ -s "$out" ] || fail "the takeover waiter woke without emitting the doorbell"
  pass "task-inbox waiter takes over from a killed owner"
}

test_waiter_stops_for_headless_and_dead_harness() {
  local state="$TMP_ROOT/stop/state" inbox out harness rc
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'headless should skip'
  out="$TMP_ROOT/stop/headless.out"
  CLAUDE_CODE_SESSION_ATTENDED=0 FM_TASK_INBOX="$inbox" \
    FM_SESSION_WAITER_HARNESS_PID=$$ FM_TASK_INBOX_WAKE_MAX_SECS=1 \
    bash "$WAKE" >"$out" || fail "headless mode should exit cleanly"
  [ ! -s "$out" ] || fail "headless mode emitted a doorbell"
  [ ! -e "$inbox/.woken" ] || fail "headless mode claimed a record"
  mv "$inbox/001.msg" "$inbox/handled/"

  out="$TMP_ROOT/stop/dead.out"
  sleep 1 & harness=$!
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID="$harness" \
    FM_TASK_INBOX_WAKE_MAX_SECS=5 FM_TASK_INBOX_WAKE_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  rc=${rc:-0}
  wait "$harness" 2>/dev/null || true
  [ "$rc" -eq 0 ] || fail "a waiter should exit cleanly when its harness dies, got $rc"
  [ ! -s "$out" ] || fail "a dead harness emitted a doorbell"
  pass "task-inbox waiter skips headless sessions and exits when the harness dies"
}

# A hook-woken turn has no typed doorbell, so the notice must carry the exact
# command that acknowledges each pending record: running it as printed has to
# move the record into handled/, and the next waiter must stay silent for it.
# Records that arrived together are listed with the claimed one first, each with
# its own command.
test_notice_commands_acknowledge_every_pending_record() {
  local state="$TMP_ROOT/notice/state" inbox out rc line
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'first steer'
  write_record "$state" t1 'second steer'
  out="$TMP_ROOT/notice/out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "the waiter should exit 2, got $rc"
  [ "$(grep -c "^$ACK " "$out")" -eq 2 ] || fail "expected one acknowledging command per pending record: $(cat "$out")"
  [ "$(grep "^$ACK " "$out" | sed -n 1p)" = "$ACK 001" ] \
    || fail "the claimed record's command must come first"
  [ "$(grep "^$ACK " "$out" | sed -n 2p)" = "$ACK 002" ] \
    || fail "the second record's command is wrong: $(cat "$out")"
  while IFS= read -r line; do
    FM_TASK_INBOX="$inbox" bash -c "$line" || fail "the printed command failed: $line"
  done < <(grep "^$ACK " "$out")
  [ ! -e "$inbox/001.msg" ] && [ ! -e "$inbox/002.msg" ] || fail "the printed commands left a record unhandled"
  [ -f "$inbox/handled/001.msg" ] && [ -f "$inbox/handled/002.msg" ] || fail "the printed commands did not file both records in handled/"
  : > "$out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=1 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || fail "an acknowledged inbox should not wake"
  [ ! -s "$out" ] || fail "an acknowledged inbox emitted a notice"
  pass "task-inbox waiter prints one runnable acknowledging command per pending record"
}

# The allow rule bin/fm-spawn.sh writes for Claude must cover the printed
# acknowledgement and only a command that runs this tree's wrapper. Claude
# matches a rule's text against the command text; bash pattern matching on the
# rule's body stands in for that here.
test_allow_rule_matches_the_printed_command_shape() {
  local state="$TMP_ROOT/rule/state" inbox out rule pattern other
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'rule check'
  out="$TMP_ROOT/rule/out"
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || [ $? -eq 2 ] || fail "the waiter should wake"
  rule=$(bash -c '. "$1"; fm_task_inbox_ack_allow_rule' _ "$INBOX_LIB") \
    || fail "a plain tree path must get an allow rule"
  [ "$rule" = "Bash($ACK *)" ] || fail "the allow rule must be the wrapper with any argument: $rule"
  pattern=${rule#Bash(}
  pattern=${pattern%)}
  # shellcheck disable=SC2254 # the rule body is deliberately a glob pattern
  case "$(grep "^$ACK " "$out")" in
    $pattern) : ;;
    *) fail "the allow rule does not cover the printed command: $rule" ;;
  esac
  for other in \
    "mv $inbox/001.msg $inbox/handled/" \
    "$ROOT/bin/fm-task-inbox-wake.sh 001" \
    "$ROOT/bin/other/fm-task-inbox-ack.sh 001" \
    "/tmp/fm-task-inbox-ack.sh 001" \
    "bash $ACK 001" \
    "${ACK}x 001"; do
    # shellcheck disable=SC2254
    case "$other" in
      $pattern) fail "the allow rule must not cover: $other" ;;
    esac
  done
  pass "the allow rule covers the printed acknowledgement and only this tree's wrapper"
}

# The wrapper is what the rule pre-approves, so it must refuse anything but one
# record number inside $FM_TASK_INBOX, and move exactly that record.
test_ack_wrapper_validates_its_argument() {
  local dir="$TMP_ROOT/wrapper" inbox victim rc arg
  inbox="$dir/state/t1.inbox"
  victim="$dir/outside/x.msg"
  mkdir -p "$dir/state" "$dir/outside" "$dir/work"
  write_record "$dir/state" t1 'one'
  write_record "$dir/state" t1 'two'
  write_record "$dir/state" t1 'three'
  printf 'keep\n' > "$victim"
  printf 'keep\n' > "$dir/outside/001"
  ln -s "$victim" "$inbox/004.msg"
  mkdir "$inbox/005.msg"

  # shellcheck disable=SC2016 # the command-substitution text is a literal hostile argument
  for arg in '../outside/x' '../x' '001 002' '001;touch marker' '001.msg.msg' '.msg' '' '-1' '/abs/001' '0*1' "$inbox/001.msg" '001
002' '$(touch marker)'; do
    rc=0
    ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" "$arg" ) >/dev/null 2>"$dir/err" || rc=$?
    [ "$rc" -eq 2 ] || fail "the wrapper must refuse '$arg' with exit 2, got $rc"
    [ "$(wc -l < "$dir/err" | tr -d ' ')" -eq 1 ] || fail "a refusal must be one stderr line for '$arg': $(cat "$dir/err")"
  done
  rc=0
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse no argument with exit 2, got $rc"
  rc=0
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 001 002 ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse two arguments with exit 2, got $rc"
  [ ! -e "$dir/work/marker" ] || fail "a refused argument was executed"
  [ -f "$inbox/001.msg" ] && [ -f "$inbox/002.msg" ] && [ -f "$inbox/003.msg" ] || fail "a refusal moved a record"
  [ -f "$victim" ] && [ -f "$dir/outside/001" ] || fail "a refusal touched a file outside the inbox"

  rc=0
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 004 ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse a symlinked record with exit 2, got $rc"
  [ -L "$inbox/004.msg" ] && [ -f "$victim" ] || fail "a symlinked record was moved or followed"
  rc=0
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 005.msg ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse a non-regular record with exit 2, got $rc"
  rc=0
  ( cd "$dir/work" && env -u FM_TASK_INBOX "$ACK" 001 ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse an unset FM_TASK_INBOX with exit 2, got $rc"
  rc=0
  ( cd "$dir/work" && FM_TASK_INBOX="$dir/no-such-inbox" "$ACK" 001 ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "the wrapper must refuse a missing inbox directory with exit 2, got $rc"
  [ -f "$inbox/001.msg" ] || fail "a refused call moved a record"

  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 001 ) >/dev/null 2>&1 || fail "the wrapper must accept 001"
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 002.msg ) >/dev/null 2>&1 || fail "the wrapper must accept 002.msg"
  [ ! -e "$inbox/001.msg" ] && [ -f "$inbox/handled/001.msg" ] || fail "001 was not filed in handled/"
  [ ! -e "$inbox/002.msg" ] && [ -f "$inbox/handled/002.msg" ] || fail "002.msg was not filed in handled/"
  [ -f "$inbox/003.msg" ] || fail "an unnamed record was moved"
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 001 ) >/dev/null 2>&1 || fail "a repeated acknowledgement must succeed"
  ( cd "$dir/work" && FM_TASK_INBOX="$inbox" "$ACK" 099 ) >/dev/null 2>&1 || fail "an acknowledgement for a record that is gone must succeed"
  pass "the ack wrapper refuses anything but one record number and moves only that record"
}

# The command names this tree's wrapper by its real path and the record by
# number, so an inbox path with spaces still works, while a tree path that needs
# shell quoting gets a quoted runnable command and no allow rule.
test_spaced_paths() {
  local state="$TMP_ROOT/spaced inbox/state" inbox out rc line spaced="$TMP_ROOT/spaced root"
  mkdir -p "$state" "$spaced"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'spaced inbox'
  out="$TMP_ROOT/spaced-inbox.out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "the waiter should exit 2 for a spaced inbox, got $rc"
  line=$(grep "^$ACK " "$out") || fail "no acknowledging command for a spaced inbox: $(cat "$out")"
  FM_TASK_INBOX="$inbox" bash -c "$line" || fail "the command failed for a spaced inbox: $line"
  [ -f "$inbox/handled/001.msg" ] || fail "the command did not acknowledge the record in a spaced inbox"

  cp -R "$ROOT/bin" "$spaced/bin"
  spaced=$(cd "$spaced" && pwd -P)
  state="$TMP_ROOT/spaced-root/state"
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  write_record "$state" t1 'spaced tree'
  out="$TMP_ROOT/spaced-root.out"
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$spaced/bin/fm-task-inbox-wake.sh" >"$out" || rc=$?
  [ "$rc" -eq 2 ] || fail "the waiter should exit 2 from a spaced tree, got $rc"
  line=$(sed -n 3p "$out")
  case "$line" in
    "'$spaced/bin/fm-task-inbox-ack.sh' 001") : ;;
    *) fail "a tree path needing quotes must be single-quoted: $line" ;;
  esac
  FM_TASK_INBOX="$inbox" bash -c "$line" || fail "the quoted command failed: $line"
  [ -f "$inbox/handled/001.msg" ] || fail "the quoted command did not acknowledge the record"
  if bash -c '. "$1"; fm_task_inbox_ack_allow_rule' _ "$spaced/bin/fm-task-inbox-lib.sh" >"$TMP_ROOT/spaced.rule" 2>/dev/null; then
    fail "a tree path that needs quoting must not get an allow rule"
  fi
  [ ! -s "$TMP_ROOT/spaced.rule" ] || fail "a refused allow rule must print nothing"
  pass "a spaced inbox works as is, and a tree path needing quotes gets a quoted command and no allow rule"
}

# The mid-turn step: a worker held in one long turn never reaches the Stop-hook
# waiter, so a PreToolUse step surfaces a waiting context-rollover request at its
# next tool call, once, and leaves every other record to the turn boundary.
test_pretool_surfaces_a_rollover_request_once() {
  local state="$TMP_ROOT/pretool/state" inbox out head rc
  head='Context rollover: your session has passed its context threshold, so firstmate will restart you to save tokens.'
  mkdir -p "$state"
  inbox="$state/t1.inbox"
  : | FM_TASK_INBOX="$inbox" bash "$PRETOOL" || fail "a missing inbox must exit 0"
  mkdir -p "$inbox"
  out=$(: | FM_TASK_INBOX="$inbox" bash "$PRETOOL") || fail "an empty inbox must exit 0"
  [ -z "$out" ] || fail "an empty inbox printed something: $out"
  out=$(: | FM_TASK_INBOX='' bash "$PRETOOL") || fail "no inbox named must exit 0"
  [ -z "$out" ] || fail "no inbox named printed something: $out"

  write_record "$state" t1 'please also check Y'
  out=$(printf '{"tool_name":"Bash"}' | FM_TASK_INBOX="$inbox" bash "$PRETOOL") || fail "an ordinary steer must exit 0"
  [ -z "$out" ] || fail "an ordinary steer must wait for the turn boundary, not be surfaced mid-turn: $out"
  [ "$(cat "$inbox/.pretool-seen")" = 001.msg ] || fail "the ordinary steer must be recorded as looked at"

  write_record "$state" t1 "$head
Finish the step you are on, then do these in order."
  out=$(printf '{"tool_name":"Bash"}' | FM_TASK_INBOX="$inbox" bash "$PRETOOL"); rc=$?
  [ "$rc" -eq 0 ] || fail "surfacing a request must exit 0, got $rc"
  [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" = PreToolUse ] || fail "the output must be PreToolUse hook output: $out"
  printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext' > "$TMP_ROOT/pretool/ctx"
  grep -qF 'reached your inbox while you were in the middle of a turn' "$TMP_ROOT/pretool/ctx" || fail "the notice must say it arrived mid-turn: $out"
  # shellcheck disable=SC2016 # the doorbell line carries the literal $FM_TASK_INBOX
  grep -qxF ': Firstmate instruction waiting: read, act on and mv each "$FM_TASK_INBOX"/*.msg to handled/.' "$TMP_ROOT/pretool/ctx" \
    || fail "the notice must carry the constant doorbell line: $out"
  [ "$(grep -c "^$ACK " "$TMP_ROOT/pretool/ctx")" -eq 1 ] || fail "the notice must name one acknowledging command, for the request only: $out"
  [ "$(grep "^$ACK " "$TMP_ROOT/pretool/ctx")" = "$ACK 002" ] || fail "the notice named the wrong record: $(cat "$TMP_ROOT/pretool/ctx")"
  [ -f "$inbox/002.msg" ] || fail "the hook must never move a record"

  out=$(printf '{"tool_name":"Bash"}' | FM_TASK_INBOX="$inbox" bash "$PRETOOL") || fail "a second call must exit 0"
  [ -z "$out" ] || fail "a request already surfaced must not be surfaced again: $out"
  [ "$(grep -c . "$inbox/.pretool-seen")" -eq 2 ] || fail "each record must be recorded once: $(cat "$inbox/.pretool-seen")"

  # The Stop waiter is unchanged: it still wakes for the record the step surfaced.
  rc=0
  FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash "$WAKE" >"$TMP_ROOT/pretool/wake" || rc=$?
  [ "$rc" -eq 2 ] || fail "the Stop waiter must still wake for an unacknowledged record, got $rc"

  # A request acknowledged before the next tool call is not surfaced.
  write_record "$state" t1 "$head again"
  mv "$inbox/003.msg" "$inbox/handled/"
  out=$(: | FM_TASK_INBOX="$inbox" bash "$PRETOOL") || fail "a handled request must exit 0"
  [ -z "$out" ] || fail "a handled request was surfaced: $out"
  pass "a waiting rollover request is surfaced once at a tool call, any other record waits for the turn boundary, and nothing is moved"
}

test_waiter_wakes_once_and_ignores_handled
test_notice_commands_acknowledge_every_pending_record
test_pretool_surfaces_a_rollover_request_once
test_allow_rule_matches_the_printed_command_shape
test_ack_wrapper_validates_its_argument
test_spaced_paths
test_waiter_claims_one_owner
test_waiter_wakes_for_every_later_record
test_waiter_takes_over_from_a_killed_owner
test_waiter_stops_for_headless_and_dead_harness
printf 'FM_TEST_COMPLETE\n'
# End of tests.
