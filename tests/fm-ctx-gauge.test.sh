#!/usr/bin/env bash
# Behavior tests for bin/fm-ctx-gauge.sh: the statusline and Stop writers, the
# report's resolution rules, and the gauge wiring bin/fm-spawn.sh writes into
# a Claude crewmate's and secondmate's settings. Every value a source leaves
# out must read as unknown, never as low.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-ctx-gauge)
GAUGE="$ROOT/bin/fm-ctx-gauge.sh"

usage_line() {  # <total-cache-read> [extra-json-fields]
  printf '{"type":"assistant","timestamp":"2026-10-19T00:00:00.000Z","cwd":"/w","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":1000,"cache_read_input_tokens":%s,"output_tokens":7}}%s}\n' "$1" "${2:-}"
}

# The captain's statusLine command this gauge keeps, verbatim.
# shellcheck disable=SC2016 # the command expands in its own shell, not here
CAPTAIN_STATUSLINE='input=$(cat); model=$(echo "$input" | jq -r '\''.model.display_name'\''); used=$(echo "$input" | jq -r '\''.context_window.used_percentage // empty'\''); if [ -n "$used" ]; then printf "%s | ctx: %.0f%% used" "$model" "$used"; else printf "%s" "$model"; fi'

STATUS_FULL='{"session_id":"sess-a","cwd":"/w/sub","workspace":{"current_dir":"/w/sub","project_dir":"/w"},"transcript_path":"/t.jsonl","model":{"id":"claude-opus-5-5","display_name":"Opus"},"context_window":{"context_window_size":1000000,"used_percentage":31.6,"current_usage":{"input_tokens":5,"cache_creation_input_tokens":1000,"cache_read_input_tokens":315000,"output_tokens":9}}}'
STATUS_NULL='{"session_id":"sess-b","model":{"id":"claude-opus-5-5","display_name":"Opus"},"context_window":{"context_window_size":1000000,"used_percentage":null,"current_usage":null}}'

test_statusline_keeps_display_and_records() {
  local state="$TMP_ROOT/sl/state" out want rec
  mkdir -p "$state"
  for input in "$STATUS_FULL" "$STATUS_NULL"; do
    out=$(printf '%s' "$input" | "$GAUGE" statusline "$state")
    want=$(printf '%s' "$input" | sh -c "$CAPTAIN_STATUSLINE")
    [ "$out" = "$want" ] || fail "statusline display '$out' differs from the wrapped command's '$want'"
  done
  rec="$state/ctx/sess-a.json"
  assert_present "$rec" "statusline did not record the session"
  [ "$(jq -c '[.source, .session_id, .cwd, .project_dir, .percent, .window, .input_tokens]' "$rec")" \
    = '["statusline","sess-a","/w/sub","/w",31.6,1000000,316005]' ] \
    || fail "statusline record fields wrong: $(cat "$rec")"
  [ "$(jq -c '[.percent, .input_tokens]' "$state/ctx/sess-b.json")" = '[null,null]' ] \
    || fail "a null used_percentage must stay null, not zero: $(cat "$state/ctx/sess-b.json")"
  pass "statusline prints the wrapped display and records percent, window, and input-side tokens, null as null"
}

test_writers_never_fail_the_session() {
  local state="$TMP_ROOT/safe/state" out
  mkdir -p "$state"
  out=$(printf '%s' '{"session_id":"../evil","model":{"display_name":"Opus"}}' | "$GAUGE" statusline "$state") \
    || fail "statusline failed on an unsafe session id"
  [ "$out" = Opus ] || fail "statusline lost the display on an unsafe session id: '$out'"
  printf 'not json' | "$GAUGE" stop "$state" || fail "stop failed on unparseable input"
  printf '%s' "$STATUS_FULL" | "$GAUGE" statusline "$TMP_ROOT/safe/missing" >/dev/null \
    || fail "statusline failed on a missing state dir"
  [ -z "$(find "$state" -name '*.json')" ] || fail "a writer recorded unsafe or unparseable input"
  pass "the writers never fail the session and refuse unsafe ids"
}

test_stop_reads_own_transcript_tail() {
  local dir="$TMP_ROOT/stop" t rec
  mkdir -p "$dir/state"
  t="$dir/t.jsonl"
  {
    usage_line 300000
    printf '{"type":"assistant","isSidechain":true,"message":{"model":"claude-opus-5-5","usage":{"input_tokens":9,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}\n'
    printf '{"type":"assistant","isApiErrorMessage":true,"message":{"model":"<synthetic>","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}\n'
    printf '{"type":"user","message":{"content":"x"}}\n'
  } >"$t"
  printf '{"session_id":"s1","cwd":"/w","transcript_path":"%s","background_tasks":[{"id":"a"},{"id":"b"}],"session_crons":[]}' "$t" \
    | CLAUDE_PROJECT_DIR=/w "$GAUGE" stop "$dir/state" || fail "stop failed"
  rec="$dir/state/ctx/s1.stop.json"
  [ "$(jq -c '[.source, .input_tokens, .background_tasks, .session_crons, .project_dir, .model]' "$rec")" \
    = '["stop",301010,2,0,"/w","claude-opus-5-5"]' ] \
    || fail "stop record wrong (sidechain or synthetic lines leaked in?): $(cat "$rec")"

  printf '{"type":"system","subtype":"compact_boundary"}\n' >>"$t"
  printf '{"session_id":"s1","transcript_path":"%s"}' "$t" | "$GAUGE" stop "$dir/state"
  [ "$(jq -c '[.input_tokens, .background_tasks]' "$rec")" = '[null,null]' ] \
    || fail "a compaction after the last usage, or a missing background_tasks array, must read unknown: $(cat "$rec")"

  usage_line 500000 >>"$t"
  head -c 400000 /dev/zero | tr '\0' 'x' | sed 's/.*/{"type":"user","message":{"content":"&"}}/' >>"$t"
  printf '{"session_id":"s1","transcript_path":"%s"}' "$t" | "$GAUGE" stop "$dir/state"
  [ "$(jq -c '.input_tokens' "$rec")" = 501010 ] \
    || fail "a usage line further back than the first tail window was missed: $(cat "$rec")"
  pass "stop records input-side tokens from the newest main-thread usage line and the background task count"
}

# `session` carries the time of the session's last model call as the Stop
# record saw it, as epoch seconds, for the rollover's cache clock; without a
# Stop record, or with one that has no usage_ts, it is null (unknown).
test_session_prints_the_last_model_call_time() {
  local dir="$TMP_ROOT/usage-epoch" t want out
  mkdir -p "$dir/state"
  t="$dir/t.jsonl"
  usage_line 300000 >"$t"
  printf '{"session_id":"s1","cwd":"/w","transcript_path":"%s","background_tasks":[],"session_crons":[]}' "$t" \
    | "$GAUGE" stop "$dir/state" || fail "stop failed"
  want=$(jq -n '"2026-10-19T00:00:00Z" | fromdateiso8601')
  out=$("$GAUGE" session "$dir/state" s1)
  [ "$(printf '%s' "$out" | jq -c '[.usage_epoch, .stop_ts != null, .background_tasks]')" = "[$want,true,0]" ] \
    || fail "session must print the Stop record's usage_ts as epoch seconds: $out"
  printf '{"v":1,"source":"stop","session_id":"s2","input_tokens":5,"background_tasks":0,"ts":1}\n' >"$dir/state/ctx/s2.stop.json"
  [ "$("$GAUGE" session "$dir/state" s2 | jq -c '.usage_epoch')" = null ] \
    || fail "a Stop record with no usage_ts must read unknown"
  [ "$("$GAUGE" session "$dir/state" nobody | jq -c '.usage_epoch')" = null ] \
    || fail "a session with no record must read unknown"
  pass "session prints the last model call time as epoch seconds, and null when it is not known"
}

# A home with a primary, a crewmate, a secondmate, and an older task that
# shares the crewmate's slot.
make_report_home() {  # <dir>
  local dir=$1 home="$1/home" user="$1/user"
  mkdir -p "$home/state/ctx" "$home/config" "$dir/wt-ship" "$dir/sm-home/state" "$user/.claude/projects"
  printf 'window=fm:w1\nworktree=%s\nharness=claude\nkind=ship\nspawn_gen=s100.1.1\n' "$dir/wt-ship" >"$home/state/ship-1.meta"
  printf 'window=fm:w0\nworktree=%s\nharness=claude\nkind=scout\nspawn_gen=s50.1.1\n' "$dir/wt-ship" >"$home/state/old-1.meta"
  printf 'window=fm:w2\nworktree=%s\nhome=%s\nharness=claude\nkind=secondmate\nspawn_gen=s100.1.1\n' \
    "$dir/sm-home" "$dir/sm-home" >"$home/state/sm-1.meta"
  "$ROOT/bin/fm-busy-event.sh" arm "$home/state" ship-1 >/dev/null || fail "could not arm a busy record"
  printf 'primary-sid\n' >"$home/state/.lock-session"
  printf 'sm-sid\n' >"$dir/sm-home/state/.lock-session"
  mkdir -p "$user/.claude/projects/-p" "$user/.claude/projects/-s"
  usage_line 450000 >"$user/.claude/projects/-p/primary-sid.jsonl"
  usage_line 100000 >"$user/.claude/projects/-s/sm-sid.jsonl"
}

report() {  # <dir> [args...]
  local dir=$1
  shift
  HOME="$dir/user" CLAUDE_CONFIG_DIR='' FM_HOME="$dir/home" FM_BACKEND=tmux "$GAUGE" report --json "$@"
}

row() {  # <json-lines> <map> <jq-expr>
  printf '%s\n' "$1" | jq -c --arg m "$2" "select(.map == \$m) | $3"
}

test_report_maps_sessions_and_falls_back_to_transcripts() {
  local dir="$TMP_ROOT/report" now out
  make_report_home "$dir"
  now=$(date +%s)
  printf '{"v":1,"source":"statusline","session_id":"ship-sid","cwd":"%s/sub","project_dir":"%s","percent":12.5,"window":1000000,"input_tokens":125000,"ts":%s}\n' \
    "$dir/wt-ship" "$dir/wt-ship" "$((now - 30))" >"$dir/home/state/ctx/ship-sid.json"
  printf '{"v":1,"source":"stop","session_id":"ship-sid","cwd":"%s","input_tokens":150000,"background_tasks":1,"session_crons":0,"ts":%s}\n' \
    "$dir/wt-ship" "$((now - 10))" >"$dir/home/state/ctx/ship-sid.stop.json"
  out=$(report "$dir") || fail "report failed: $out"

  [ "$(row "$out" primary '[.session_id, .input_tokens, .window, .window_inferred, .percent, .source]')" \
    = '["primary-sid",451010,1000000,true,45.101,"transcript"]' ] \
    || fail "primary must read its own transcript and infer the 1M window above 200k: $(row "$out" primary .)"
  [ "$(row "$out" ship-1 '[.session_id, .kind, .input_tokens, .window, .percent, .background_tasks, .source, .busy]')" \
    = '["ship-sid","ship",150000,1000000,15,1,"stop","busy fm-spawn"]' ] \
    || fail "a newer stop record must be sized by the session's own statusline window: $(row "$out" ship-1 .)"
  [ "$(row "$out" sm-1 '[.session_id, .input_tokens, .window, .percent, .source]')" \
    = '["sm-sid",101010,null,null,"transcript"]' ] \
    || fail "a count at or below 200k with no recorded window must leave the percent unknown: $(row "$out" sm-1 .)"
  [ "$(row "$out" old-1 '[.input_tokens, .busy, .source]')" = '[null,"unknown superseded","none"]' ] \
    || fail "an older task in a reused slot must not borrow the slot's newest transcript: $(row "$out" old-1 .)"
  pass "report maps sessions by worktree, prefers the newest record, and falls back to counts from the session's own transcript"
}

test_report_reads_null_as_unknown_and_filters_unmapped() {
  local dir="$TMP_ROOT/report-null" now out
  make_report_home "$dir"
  now=$(date +%s)
  printf '{"v":1,"source":"stop","session_id":"ship-sid","cwd":"%s","input_tokens":900000,"background_tasks":0,"ts":%s}\n' \
    "$dir/wt-ship" "$((now - 60))" >"$dir/home/state/ctx/ship-sid.stop.json"
  printf '{"v":1,"source":"statusline","session_id":"ship-sid","project_dir":"%s","percent":null,"window":1000000,"input_tokens":null,"ts":%s}\n' \
    "$dir/wt-ship" "$((now - 5))" >"$dir/home/state/ctx/ship-sid.json"
  printf '{"v":1,"source":"statusline","session_id":"fresh","cwd":"/elsewhere","percent":3,"window":200000,"ts":%s}\n' \
    "$((now - 60))" >"$dir/home/state/ctx/fresh.json"
  printf '{"v":1,"source":"statusline","session_id":"stale","cwd":"/elsewhere","percent":3,"window":200000,"ts":%s}\n' \
    "$((now - 90000))" >"$dir/home/state/ctx/stale.json"
  out=$(report "$dir") || fail "report failed: $out"
  [ "$(row "$out" ship-1 '[.percent, .input_tokens]')" = '[null,null]' ] \
    || fail "a newest statusline after /compact must read unknown, not the older count: $(row "$out" ship-1 .)"
  printf '%s\n' "$out" | jq -e 'select(.session_id == "fresh" and .map == "unmapped")' >/dev/null \
    || fail "an unmapped session from the last day is missing: $out"
  printf '%s\n' "$out" | jq -e 'select(.session_id == "stale")' >/dev/null \
    && fail "an unmapped session older than a day showed without --all"
  out=$(report "$dir" --all) || fail "report --all failed"
  printf '%s\n' "$out" | jq -e 'select(.session_id == "stale")' >/dev/null \
    || fail "--all must show every retained session"
  out=$(HOME="$dir/user" CLAUDE_CONFIG_DIR='' FM_HOME="$dir/home" FM_BACKEND=tmux "$GAUGE" report) \
    || fail "table report failed"
  printf '%s\n' "$out" | grep -E '^ship-sid +ship-1 +ship +unknown ' >/dev/null \
    || fail "table must print an unknown percent as unknown: $out"
  pass "report reads a null percent as unknown and shows unmapped sessions only from the last day"
}

test_report_empty_home_is_an_empty_answer() {
  local dir="$TMP_ROOT/report-empty" out
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/user/.claude/projects"
  printf 'window=herdr:w1\nworktree=%s\nharness=pi\nkind=ship\nspawn_gen=s100.1.1\n' "$dir/wt-pi" >"$dir/home/state/pi-1.meta"
  out=$(report "$dir") || fail "empty json report must exit 0: $out"
  [ -z "$out" ] || fail "empty json report must print nothing: $out"
  out=$(HOME="$dir/user" CLAUDE_CONFIG_DIR='' FM_HOME="$dir/home" FM_BACKEND=tmux "$GAUGE" report) \
    || fail "empty table report must exit 0: $out"
  pass "report with no sessions to map exits 0 with an empty answer"
}

# The spawner writes exactly one allow rule, for the validating ack wrapper of
# its own tree, and that rule covers the command the real Stop-hook waiter named
# in the same settings prints for a record in the task's inbox, so Claude's auto
# mode never classifies the move a hook-woken turn must make. Running the printed
# command must then acknowledge the record.
assert_ack_rule_covers_waiter() {  # <settings> <task> <state-dir>
  local settings=$1 task=$2 state=$3 rule pattern script inbox out hook line rc=0
  [ "$(jq '.permissions.allow | length' "$settings")" = 1 ] \
    || fail "settings must carry exactly one allow rule: $(jq -c .permissions "$settings")"
  rule=$(jq -r '.permissions.allow[0]' "$settings")
  case "$rule" in
    'Bash('*'/bin/fm-task-inbox-ack.sh *)') : ;;
    *) fail "the allow rule is not the ack wrapper with an argument: $rule" ;;
  esac
  pattern=${rule#Bash(}
  pattern=${pattern%)}
  script=${pattern% \*}
  [ "$script" = "$(cd "$ROOT/bin" && pwd -P)/fm-task-inbox-ack.sh" ] || fail "the allow rule names '$script', not this tree's wrapper"
  [ -x "$script" ] || fail "the allow rule names a wrapper that is not executable: $script"
  inbox="$(cd "$state" && pwd -P)/$task.inbox"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_task_inbox_write "$2" "$3" "$4"' \
    _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$task" 'ack rule check' >/dev/null \
    || fail "could not write the ack-rule probe record"
  hook=$(jq -r '.hooks.Stop[0].hooks[] | select(.asyncRewake == true) | .command' "$settings")
  out=$(FM_TASK_INBOX="$inbox" FM_SESSION_WAITER_HARNESS_PID=$$ \
    FM_TASK_INBOX_WAKE_MAX_SECS=2 FM_SESSION_WAITER_TICK_SECS=1 \
    bash -c "$hook") || rc=$?
  [ "$rc" -eq 2 ] || fail "the task-inbox waiter should wake for the probe record, got $rc"
  line=$(printf '%s\n' "$out" | grep -F "$script " | head -n 1)
  # shellcheck disable=SC2254 # the rule body is deliberately a glob pattern
  case "$line" in
    $pattern) : ;;
    *) fail "the allow rule does not cover the waiter's acknowledgement: $rule / $out" ;;
  esac
  FM_TASK_INBOX="$inbox" bash -c "$line" || fail "the waiter's acknowledging command failed: $line"
  [ -f "$inbox/handled/001.msg" ] && [ ! -e "$inbox/001.msg" ] || fail "the waiter's acknowledging command did not file the record in handled/"
}

test_spawn_wires_gauge_for_crewmate_and_secondmate() {
  local case_dir="$TMP_ROOT/spawn-ship" home proj wt fakebin settings cmd out primary sm state
  home="$case_dir/home"; proj="$case_dir/project"; wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" wt-gauge
  fm_test_spawn_brief "$home" gauge-1
  out=$(fm_test_run_spawn "$home" "$wt" "$fakebin" gauge-1 "$proj" --mode no-mistakes --yolo off 2>&1) \
    || fail "crewmate spawn failed: $out"
  settings="$wt/.claude/settings.local.json"
  jq -e '.hooks.Stop[0].hooks[1].async == true' "$settings" >/dev/null \
    || fail "crewmate Stop lacks the background gauge step after the busy hook: $(cat "$settings")"
  jq -e '.hooks.Stop[0].hooks[2].asyncRewake == true' "$settings" >/dev/null \
    || fail "crewmate Stop lacks the async task-inbox rewake step: $(cat "$settings")"
  assert_ack_rule_covers_waiter "$settings" gauge-1 "$home/state"
  cmd=$(jq -r '.statusLine.command' "$settings")
  out=$(printf '%s' "$STATUS_FULL" | sh -c "$cmd")
  [ "$out" = 'Opus | ctx: 32% used' ] || fail "crewmate statusLine display wrong: '$out'"
  assert_present "$home/state/ctx/sess-a.json" "crewmate statusLine did not record into the launching home"
  cmd=$(jq -r '.hooks.Stop[0].hooks[1].command' "$settings")
  printf '{"session_id":"sess-a","transcript_path":"/nonexistent","background_tasks":[]}' | sh -c "$cmd" \
    || fail "crewmate gauge Stop step failed"
  [ "$(jq -c '[.background_tasks, .input_tokens]' "$home/state/ctx/sess-a.stop.json")" = '[0,null]' ] \
    || fail "crewmate gauge Stop step did not record: $(cat "$home/state/ctx/sess-a.stop.json" 2>&1)"

  case_dir="$TMP_ROOT/spawn-sm"; primary="$case_dir/primary"; sm="$case_dir/sm"
  mkdir -p "$sm/bin" "$sm/data" "$sm/state" "$sm/config" "$sm/projects"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$sm/bin/fm-turnend-guard.sh"
  printf '# Firstmate\n' >"$sm/AGENTS.md"
  printf 'sm-gauge\n' >"$sm/.fm-secondmate-home"
  printf 'charter\n' >"$sm/data/charter.md"
  fm_git_init_commit "$sm"
  fakebin=$(make_spawn_fakebin "$case_dir/fake" claude)
  fm_test_spawn_home "$primary" claude
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$primary" "$sm" "$fakebin" sm-gauge "$sm" claude --secondmate 2>&1) \
    || fail "secondmate spawn failed: $out"
  state="$primary/state"
  settings="$state/sm-gauge.claude-settings.json"
  jq -e '(.hooks.Stop | length) == 1 and (.hooks.Stop[0].hooks | length) == 2 and .hooks.Stop[0].hooks[0].async == true and .hooks.Stop[0].hooks[1].asyncRewake == true' \
    "$settings" >/dev/null || fail "secondmate settings must carry the gauge and task-inbox rewake Stop steps: $(cat "$settings")"
  assert_ack_rule_covers_waiter "$settings" sm-gauge "$state"
  # A second mate rolls only idle, so it gets no mid-turn inbox step.
  jq -e '.hooks.PreToolUse | length == 1 and .[0].matcher == "SendMessage"' "$settings" >/dev/null \
    || fail "a secondmate must not carry the worker's mid-turn inbox step: $(jq -c .hooks.PreToolUse "$settings")"
  cmd=$(jq -r '.statusLine.command' "$settings")
  printf '%s' "$STATUS_FULL" | sh -c "$cmd" >/dev/null
  assert_present "$state/ctx/sess-a.json" "secondmate statusLine did not record into the parent home"
  [ ! -e "$sm/.claude/settings.local.json" ] || fail "secondmate spawn wrote the home's settings.local.json"
  pass "spawn wires the gauge statusLine and background Stop step into crewmate and secondmate settings"
}

test_statusline_keeps_display_and_records
test_writers_never_fail_the_session
test_stop_reads_own_transcript_tail
test_session_prints_the_last_model_call_time
test_report_maps_sessions_and_falls_back_to_transcripts
test_report_reads_null_as_unknown_and_filters_unmapped
test_report_empty_home_is_an_empty_answer
test_spawn_wires_gauge_for_crewmate_and_secondmate
