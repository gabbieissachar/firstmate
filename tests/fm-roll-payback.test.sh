#!/usr/bin/env bash
# bin/fm-roll-cost-lib.sh and bin/fm-roll-payback.sh: what a context rollover
# cost and whether it paid back, from fixture Claude session logs and audit
# records.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-roll-cost-lib.sh
. "$ROOT/bin/fm-roll-cost-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-roll-payback)
PAYBACK="$ROOT/bin/fm-roll-payback.sh"
T0=1797000000
RING="$FM_TASK_INBOX_DOORBELL_HEAD read, act on and mv each record"

iso() { jq -nr --argjson t "$1" '$t | todate | sub("Z$"; ".250Z")'; }

# One model call as Claude logs it: <epoch> <message-id> <read> <write> <write-5m> <output> [model] [tool-input]
call() {
  jq -nc --arg ts "$(iso "$1")" --arg id "$2" --argjson r "$3" --argjson w "$4" --argjson s "$5" --argjson o "$6" \
    --arg m "${7:-claude-sonnet-5-6}" --arg in "${8:-git status}" \
    '{type: "assistant", timestamp: $ts, message: {id: $id, model: $m,
      content: [{type: "tool_use", name: "Bash", input: {command: $in}}],
      usage: {input_tokens: 0, cache_read_input_tokens: $r, cache_creation_input_tokens: $w, output_tokens: $o,
        cache_creation: {ephemeral_5m_input_tokens: $s, ephemeral_1h_input_tokens: ($w - $s)}}}}'
}
prompt() { jq -nc --arg ts "$(iso "$1")" --arg t "$2" '{type: "user", timestamp: $ts, message: {content: $t}}'; }
result() {
  jq -nc --arg ts "$(iso "$1")" --arg t "$2" \
    '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", content: $t}]}}'
}
attachment() {  # <epoch> <type> <text>
  jq -nc --arg ts "$(iso "$1")" --arg k "$2" --arg t "$3" \
    '{type: "attachment", timestamp: $ts, attachment: {type: $k, prompt: $t}}'
}

DOC_NAME=20261223T000000Z.md

# The old session of one roll that started at T0: a turn under way, the
# request's doorbell, the note calls, and noise that must not be counted.
idle_log() {  # <file> <document>
  {
    call $((T0 - 100)) before 90000 10 0 5
    prompt $((T0 + 1)) "$RING"
    call $((T0 + 2)) m1 100000 1000 0 50
    call $((T0 + 2)) m1 100000 1000 0 50
    result $((T0 + 3)) "Write the note for your successor at $2"
    call $((T0 + 4)) side 5000000 5000 0 5 | jq -c '.isSidechain = true'
    call $((T0 + 4)) fake 7000000 0 0 0 '<synthetic>'
    call $((T0 + 5)) m2 101000 500 500 70
    call $((T0 + 500)) later 500000 1 0 1
  } > "$1"
}

cost_of() {  # <log> <document> <start-size> <outcome>
  fm_roll_cost_fields "$1" "$T0" $((T0 + 60)) "$2" "$3" "$4"
}

test_note_calls_are_counted_once_and_priced() {
  local dir="$TMP_ROOT/count" doc got
  mkdir -p "$dir"
  doc="$dir/$DOC_NAME"
  idle_log "$dir/old.jsonl" "$doc"
  got=$(cost_of "$dir/old.jsonl" "$doc" 90000 restarted)
  # 201000 read + (500 five-minute x 1.25 + 1000 one-hour x 2 + 90000 start x 2) / 0.05
  assert_equals "note_calls=2 note_read_tokens=201000 note_write_tokens=1500 note_output_tokens=120 model=claude-sonnet-5-6 units_spent=3853500" \
    "$got" "a restarted roll's note cost"
  got=$(cost_of "$dir/old.jsonl" "$doc" 90000 held)
  assert_contains "$got" "note_calls=2 " "a held roll still counts the calls it spent"
  assert_contains "$got" "units_spent=253500" "a held roll has no successor to add"
  got=$(cost_of "$dir/old.jsonl" "$doc" - restarted)
  assert_contains "$got" "note_calls=2 " "an unknown successor size keeps the counts"
  assert_contains "$got" "units_spent=-" "an unknown successor size leaves the total unknown"
  pass "note calls are counted once per message, from the request's arrival to the roll's end, and priced by cache kind"
}

test_prices_follow_the_model() {
  local model want
  # 1000 read + 1000 one-hour write + 1000 successor start, at each model's read price.
  for model in claude-sonnet-5-6:81000 claude-opus-5-5:81000 claude-sonnet-4-6:41000 claude-opus-5:41000 claude-fable-5-2:161000; do
    want=${model#*:}
    model=${model%:*}
    assert_equals "$want" "$(fm_roll_cost_units "$model" 1000 1000 0 1000)" "units at $model"
  done
  pass "units use each model's published cache read and write prices"
}

test_the_request_arrives_by_hook_or_by_wake() {
  local dir="$TMP_ROOT/arrive" doc
  mkdir -p "$dir"
  doc="$dir/$DOC_NAME"
  # A busy worker: the request is surfaced at a tool boundary, mid-turn.
  {
    prompt $((T0 + 1)) "go on with the task"
    call $((T0 + 2)) work 1000 1 0 1
    attachment $((T0 + 3)) hook_success "$RING"
    attachment $((T0 + 3)) hook_additional_context "$RING"
    call $((T0 + 4)) cat 2000 0 0 1
    result $((T0 + 5)) "Write the note at $doc"
    call $((T0 + 6)) note 3000 0 0 1
  } > "$dir/busy.jsonl"
  assert_contains "$(cost_of "$dir/busy.jsonl" "$doc" 0 held)" "note_calls=2 note_read_tokens=5000 " \
    "the calls before the notice belong to the old work"
  # A primary: a wake starts the turn, with no doorbell, and the request is read from a file.
  {
    call $((T0 + 1)) work 1000 1 0 1
    attachment $((T0 + 2)) queued_command "Stop hook feedback"
    call $((T0 + 3)) drain 2000 0 0 1
    result $((T0 + 4)) "rollover primary request p1: read the request file"
    call $((T0 + 5)) read 3000 0 0 1
    result $((T0 + 6)) "Write a pointer document at $doc"
    call $((T0 + 7)) write 4000 0 0 1
  } > "$dir/primary.jsonl"
  assert_contains "$(cost_of "$dir/primary.jsonl" "$doc" 0 held)" "note_calls=3 note_read_tokens=9000 " \
    "the wake's first call belongs to the roll"
  pass "a request surfaced by a tool hook or a wake is counted from where it was delivered"
}

test_unread_and_unreadable_requests() {
  local dir="$TMP_ROOT/unread" doc zero unknown
  mkdir -p "$dir"
  doc="$dir/$DOC_NAME"
  zero="note_calls=0 note_read_tokens=0 note_write_tokens=0 note_output_tokens=0 model=- units_spent=0"
  unknown="note_calls=- note_read_tokens=- note_write_tokens=- note_output_tokens=- model=- units_spent=-"
  { prompt $((T0 + 1)) "carry on"; call $((T0 + 2)) work 1000 1 0 1; } > "$dir/busy.jsonl"
  call $((T0 - 900000)) old 1000 1 0 1 > "$dir/stale.jsonl"
  assert_equals "$zero" "$(cost_of "$dir/busy.jsonl" "$doc" - held)" "a request never read cost nothing"
  assert_equals "$zero" "$(cost_of "$dir/busy.jsonl" "$doc" - unanswered)" "an unanswered request never read cost nothing"
  assert_equals "$unknown" "$(cost_of "$dir/busy.jsonl" "$doc" 90000 restarted)" "a restarted roll whose log never names the document is unmeasured"
  assert_equals "$unknown" "$(cost_of "$dir/stale.jsonl" "$doc" - held)" "a log silent for the whole roll is not proof of no cost"
  assert_equals "$unknown" "$(cost_of "$dir/absent.jsonl" "$doc" - held)" "a missing log is unmeasured"
  : > "$dir/unrelated"
  printf 'a note\n' > "$doc"
  assert_equals "$unknown" "$(cost_of "$dir/busy.jsonl" "$doc" - held)" "a written note means some session was asked"
  pass "a request never read counts zero, and anything unprovable counts unknown"
}

# --- payback -------------------------------------------------------------------

# A home with no real logs in reach: HOME and CLAUDE_CONFIG_DIR are throwaways.
new_home() {  # <name>
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state/rollover" "$dir/home/state/ctx" "$dir/home/config" "$dir/home/data" "$dir/logs" "$dir/user-home"
  printf '%s\n' "$dir"
}

payback() {  # <case-dir>
  env HOME="$1/user-home" CLAUDE_CONFIG_DIR='' FM_HOME="$1/home" "$PAYBACK" 2>&1
}

# A session's gauge record naming its log, written <ts> in task <id>'s worktree.
gauge() {  # <case-dir> <session-id> <ts> <id>
  jq -nc --arg sid "$2" --arg wt "$1/wt-$4" --arg log "$1/logs/$2.jsonl" --argjson ts "$3" \
    '{v: 1, source: "statusline", session_id: $sid, cwd: $wt, project_dir: $wt, transcript_path: $log, ts: $ts}' \
    > "$1/home/state/ctx/$2.json"
}

# A successor's log: one call per size.
successor() {  # <case-dir> <session-id> <ts> <id> <size>...
  local dir=$1 sid=$2 ts=$3 id=$4 n=0 size
  shift 4
  gauge "$dir" "$sid" "$ts" "$id"
  for size in "$@"; do
    n=$((n + 1))
    call $((ts + n)) "$sid-$n" 0 "$size" 0 1
    call $((ts + n)) "$sid-$n" 0 "$size" 0 1
  done > "$dir/logs/$sid.jsonl"
}

# One audit record in today's shape. <units> "" writes the shape from before the cost fields.
audit() {  # <case-dir> <ts> <id> <kind> <outcome> <old> <new> <tokens> <new-tokens> <units> [detail]
  local cost='' kind=" kind=$4"
  [ "$4" != primary ] || kind=''
  [ -z "${10}" ] || cost=" note_calls=4 note_read_tokens=1 note_write_tokens=1 note_output_tokens=1 model=claude-sonnet-5-6 units_spent=${10}"
  printf 'ts=%s id=%s%s outcome=%s verify=pass pct=30 tokens=%s window=1000000 old_session=%s new_session=%s new_tokens=%s cache=warm cache_age=5 secs=60 handoff=%s%s detail=%s\n' \
    "$2" "$3" "$kind" "$5" "$8" "$6" "$7" "$9" "$1/home/data/$DOC_NAME" "$cost" "${11:-ok}" >> "$1/home/state/rollover/audit.log"
}

worker() {  # <case-dir> <id>
  mkdir -p "$1/wt-$2"
  fm_write_meta "$1/home/state/$2.meta" "kind=ship" "harness=claude" "worktree=$1/wt-$2" "spawn_gen=s$T0.1.1"
}

# The <key> of <id>'s newest payback line.
line_of() {  # <case-dir> <id> <old-session> <jq-expression>
  jq -r --arg id "$2" --arg old "$3" "select(.id == \$id and .old_session == \$old) | $4" "$1/home/state/rollover/payback.jsonl"
}

test_paid_back_yes_no_and_not_yet() {
  local dir out
  dir=$(new_home payback)
  worker "$dir" w-yes
  worker "$dir" w-two
  # Saves 190000, 180000, 170000 per later call against 500000 spent.
  successor "$dir" yes-new $((T0 + 10)) w-yes 100000 110000 120000 130000
  audit "$dir" $((T0 + 10)) w-yes ship restarted yes-old yes-new 300000 100000 500000 'fine units_spent=9 handoff=/x'
  # Rolled twice: the first successor was replaced unpaid, the second still runs.
  successor "$dir" two-b $((T0 + 20)) w-two 100000 110000
  successor "$dir" two-c $((T0 + 30)) w-two 100000 110000
  audit "$dir" $((T0 + 20)) w-two ship restarted two-a two-b 300000 100000 900000
  audit "$dir" $((T0 + 30)) w-two ship restarted two-b two-c 300000 100000 900000
  # Its task record is gone, so the successor has ended.
  successor "$dir" gone-new $((T0 + 40)) w-gone 100000
  audit "$dir" $((T0 + 40)) w-gone ship restarted gone-old gone-new 300000 100000 900000
  # Its successor left no log, and a held roll restarted nothing.
  audit "$dir" $((T0 + 50)) w-lost ship restarted lost-old lost-new 300000 100000 900000
  audit "$dir" $((T0 + 60)) w-held ship held held-old - 300000 - 1000
  # The old session's size was never read, so there is nothing to compare with.
  successor "$dir" blind-new $((T0 + 70)) w-blind 100000 110000
  audit "$dir" $((T0 + 70)) w-blind ship restarted blind-old blind-new - 100000 900000
  out=$(payback "$dir") || fail "payback failed: $out"

  assert_equals "yes 3 3 40000 180000 540000" \
    "$(line_of "$dir" w-yes yes-old '"\(.paid_back) \(.calls_to_payback) \(.later_calls) \(.net_units) \(.units_saved_per_call) \(.units_saved)"')" \
    "a roll that paid back"
  assert_equals "no 1 -710000" "$(line_of "$dir" w-two two-a '"\(.paid_back) \(.later_calls) \(.net_units)"')" \
    "a successor a later roll replaced has ended"
  assert_equals "not-yet null" "$(line_of "$dir" w-two two-b '"\(.paid_back) \(.calls_to_payback)"')" \
    "the running successor has not paid back yet"
  assert_equals "no 0 -900000 null" "$(line_of "$dir" w-gone gone-old '"\(.paid_back) \(.later_calls) \(.net_units) \(.units_saved_per_call)"')" \
    "a torn-down task's successor has ended"
  assert_equals "unknown null null" "$(line_of "$dir" w-lost lost-old '"\(.paid_back) \(.net_units) \(.later_calls)"')" \
    "a roll with no successor log is unmeasured"
  assert_equals "unknown null 900000" "$(line_of "$dir" w-blind blind-old '"\(.paid_back) \(.old_tokens) \(.units_spent)"')" \
    "a roll with no old size is listed as unmeasured, not dropped"
  assert_equals 6 "$(grep -c . "$dir/home/state/rollover/payback.jsonl")" "one line per restarted roll, none for a held one"
  assert_contains "$out" "totals: rolls 4, paid back 1 (not yet 1, no 2), median calls to pay back 3, net units -2280k" "the totals"
  assert_contains "$out" "not measured: 2 " "the unmeasured count"
  assert_contains "$out" "yes, call 3" "the table"

  cp "$dir/home/state/rollover/payback.jsonl" "$dir/first.jsonl"
  assert_equals "$out" "$(payback "$dir")" "a second run prints the same report"
  cmp -s "$dir/first.jsonl" "$dir/home/state/rollover/payback.jsonl" || fail "a second run changed payback.jsonl"

  # Claude deletes old logs; what was measured stays, and a task that has since ended is closed.
  mv "$dir/logs/yes-new.jsonl" "$dir/logs/yes-new.gone"
  mv "$dir/logs/two-c.jsonl" "$dir/logs/two-c.gone"
  mv "$dir/home/state/w-two.meta" "$dir/w-two.meta.gone"
  payback "$dir" >/dev/null || fail "payback failed with deleted logs"
  assert_equals "yes 40000" "$(line_of "$dir" w-yes yes-old '"\(.paid_back) \(.net_units)"')" "a measured roll is kept"
  assert_equals "no null" "$(line_of "$dir" w-two two-b '"\(.paid_back) \(.calls_to_payback)"')" \
    "a kept not-yet line closes when its successor has ended"
  assert_equals 6 "$(grep -c . "$dir/home/state/rollover/payback.jsonl")" "the rewrite keeps one line per roll"
  pass "payback reads yes, no, not-yet, and unmeasured, rewrites the same file, and keeps a line whose logs are gone"
}

test_an_earlier_record_and_the_primary_are_measured_from_their_logs() {
  local dir out
  dir=$(new_home backfill)
  worker "$dir" w-old
  printf 'a note\n' > "$dir/home/data/$DOC_NAME"
  gauge "$dir" old-a $((T0 - 100)) w-old
  idle_log "$dir/logs/old-a.jsonl" "$dir/home/data/$DOC_NAME"
  successor "$dir" old-b $((T0 + 70)) w-old 90000 100000
  # Records from before the cost fields: ts - secs is the roll's start, T0.
  audit "$dir" $((T0 + 60)) w-old ship restarted old-a old-b 300000 90000 ''
  gauge "$dir" prim-a $((T0 - 100)) primary
  idle_log "$dir/logs/prim-a.jsonl" "$dir/home/data/$DOC_NAME"
  successor "$dir" prim-b $((T0 + 70)) primary 90000 100000
  # The successor's size was not yet known when the clear was recorded.
  audit "$dir" $((T0 + 60)) primary primary cleared prim-a prim-b 300000 - ''
  printf 'prim-b\n' > "$dir/home/state/.lock-session"
  out=$(payback "$dir") || fail "payback failed: $out"
  assert_equals "ship 2 3853500 claude-sonnet-5-6" \
    "$(line_of "$dir" w-old old-a '"\(.kind) \(.note_calls) \(.units_spent) \(.model)"')" "cost counted from the old session's log"
  assert_equals "primary 90000 3853500 not-yet" \
    "$(line_of "$dir" primary prim-a '"\(.kind) \(.new_tokens) \(.units_spent) \(.paid_back)"')" "the primary's cleared roll"
  pass "a record without cost fields, and the primary's clear, are measured from the session logs"
}

test_a_log_is_found_under_any_claude_account_directory() {
  local dir="$TMP_ROOT/accounts" log got
  log="$dir/user-home/.claude-second/projects/p/sid-a.jsonl"
  mkdir -p "${log%/*}" "$dir/config"
  : > "$log"
  got=$(HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' fm_roll_cost_transcript sid-a "$dir/config" "$dir/state") \
    || fail "a log under another account directory must be found"
  assert_equals "$log" "$got" "the log of a session reopened under another account"
  pass "a session log is found under any Claude account directory when no gauge record names it"
}

test_no_audit_log_and_bad_usage() {
  local dir out rc
  dir=$(new_home empty)
  out=$(payback "$dir") || fail "a home with no rolls must succeed: $out"
  assert_contains "$out" "no rolls to measure" "a home with no rolls says so"
  assert_absent "$dir/home/state/rollover/payback.jsonl" "nothing is written without an audit log"
  out=$("$PAYBACK" --bogus 2>&1)
  rc=$?
  expect_code 2 "$rc" "an unknown argument"
  assert_contains "$("$PAYBACK" --help)" "Usage: fm-roll-payback.sh" "help"
  pass "no rolls, help, and a bad argument"
}

fm_test_run test_note_calls_are_counted_once_and_priced test_prices_follow_the_model \
  test_the_request_arrives_by_hook_or_by_wake test_unread_and_unreadable_requests \
  test_paid_back_yes_no_and_not_yet test_an_earlier_record_and_the_primary_are_measured_from_their_logs \
  test_a_log_is_found_under_any_claude_account_directory test_no_audit_log_and_bad_usage
