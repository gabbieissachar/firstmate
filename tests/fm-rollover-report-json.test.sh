#!/usr/bin/env bash
# bin/fm-rollover.sh report --json: the roller's judgement of every Claude
# session of a home, for another program to read.
#
# What these pin, through the real command (real gauge reader, real busy-state
# records, real verdict log) against a tmux stub:
#   1. Every Claude session is listed at any size, this home's own first, a
#      finished task marked, and a non-Claude one left out.
#   2. Each verdict: eligible (dry-run and live), ineligible (with since when
#      and the next try), and skip.
#   3. An off switch makes every session it covers ineligible.
#   4. A value the records do not hold is null.
#   5. Quiet minutes belong to a home's own session only.
#   6. It writes nothing.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLLOVER="$ROOT/bin/fm-rollover.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-rollover-report-json)

KEYS='finished held_since id kind last_outcome last_outcome_at next_try_at quiet_minutes reason size_source threshold tokens verdict'

# new_home <name>: an empty home with a tmux stub.
new_home() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state/ctx" "$dir/home/data" "$dir/home/config" "$dir/fakebin"
  : > "$dir/windows"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) echo 1; exit 0 ;;
        *pane_current_command*) echo claude; exit 0 ;;
      esac
    done
    echo fakepane ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
  list-windows) cat "$FM_FAKE_WINDOWS" ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  printf '%s\n' "$dir"
}

busy_state() {  # <case-dir> <id> <idle|busy>
  "$ROOT/bin/fm-busy-event.sh" arm "$1/home/state" "$2" --state "$3" --source claude-hook --event Stop >/dev/null
}

# add_worker <case-dir> <id> <ship|scout>: an idle Claude worker with no gauge.
add_worker() {
  local dir=$1 id=$2 kind=$3 wt="$1/wt-$2"
  mkdir -p "$dir/home/data/$id"
  fm_git_worktree "$dir/proj-$id" "$wt" "task-$id"
  printf '# Task\n' > "$dir/home/data/$id/brief.md"
  printf 'fm-%s\n' "$id" >> "$dir/windows"
  fm_write_meta "$dir/home/state/$id.meta" "window=fmses:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$dir/proj-$id" "harness=claude" "kind=$kind"
  busy_state "$dir" "$id" idle
}

# add_mate <case-dir> <id>: an idle Claude second mate whose session is s-<id>.
add_mate() {
  local dir=$1 id=$2 smhome="$1/mate-$2"
  fm_git_worktree "$dir/repo-$id" "$smhome" "sm-$id"
  printf '%s\n' '/state/' '/.fm-secondmate-home' > "$smhome/.gitignore"
  git -C "$smhome" add .gitignore
  git -C "$smhome" commit -qm ignore
  mkdir -p "$smhome/state"
  printf '%s\n' "$id" > "$smhome/.fm-secondmate-home"
  printf 's-%s\n' "$id" > "$smhome/state/.lock-session"
  printf 'fm-%s\n' "$id" >> "$dir/windows"
  fm_write_secondmate_meta "$dir/home/state/$id.meta" "$smhome" "fmses:fm-$id" '' claude
  busy_state "$dir" "$id" idle
}

iso_ago() {  # <seconds>
  local at=$(( $(date +%s) - $1 ))
  date -u -d "@$at" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$at" +%Y-%m-%dT%H:%M:%S.000Z
}

# gauge <case-dir> <session-id> <tokens> [<worktree>] [<seconds-since-last-call>]
gauge() {
  local dir=$1 sid=$2 tokens=$3 wt=${4:-} ago=${5:-120} ts usage
  ts=$(( $(date +%s) - 1 ))
  usage=$(iso_ago "$ago")
  printf '{"v":1,"source":"statusline","session_id":"%s","cwd":"%s","project_dir":"%s","percent":40,"window":1000000,"input_tokens":%s,"ts":%s}\n' \
    "$sid" "$wt" "$wt" "$tokens" "$ts" > "$dir/home/state/ctx/$sid.json"
  printf '{"v":1,"source":"stop","session_id":"%s","cwd":"%s","input_tokens":%s,"background_tasks":0,"usage_ts":"%s","ts":%s}\n' \
    "$sid" "$wt" "$tokens" "$usage" "$((ts - 1))" > "$dir/home/state/ctx/$sid.stop.json"
}

rollover() {  # <case-dir> <args...>
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" HOME="$dir/user-home" CLAUDE_CONFIG_DIR="$dir/user-home/.claude" \
    FM_HOME="$dir/home" FM_FAKE_WINDOWS="$dir/windows" \
    FM_ROLLOVER_TEST_LOAD=0.5 FM_TEST_SEAM=1 "$ROLLOVER" "$@"
}

report() {  # <case-dir>
  REPORT=$(rollover "$1" report --json 2>"$1/stderr") || fail "report --json failed"$'\n'"$REPORT"$'\n'"$(cat "$1/stderr")"
  [ ! -s "$1/stderr" ] || fail "report --json wrote to stderr"$'\n'"$(cat "$1/stderr")"
}

field() {  # <id> <key>: one value of that session in REPORT, as JSON
  printf '%s' "$REPORT" | jq -c --arg id "$1" --arg key "$2" '.sessions[] | select(.id == $id) | .[$key]'
}

expect_field() {  # <id> <key> <json> <label>
  assert_equals "$3" "$(field "$1" "$2")" "$4"$'\n'"$REPORT"
}

expect_reason() {  # <id> <needle> <label>
  assert_contains "$(field "$1" reason)" "$2" "$3"$'\n'"$REPORT"
}

test_an_empty_home_reports_no_session() {
  local dir
  dir=$(new_home empty)
  report "$dir"
  assert_equals '{"schema":"fm-rollover-report.v1","off":false,"config_error":null,"sessions":[]}' \
    "$(printf '%s' "$REPORT" | jq -c 'del(.generated_at)')" "an empty home must report an empty list"
  assert_equals number "$(printf '%s' "$REPORT" | jq -r '.generated_at | type')" "the report must carry its time"
  pass "a home with no Claude session reports an empty list"
}

test_every_claude_session_is_listed_with_every_key() {
  local dir
  dir=$(new_home listed)
  add_worker "$dir" w1 ship
  add_worker "$dir" s1 scout
  add_mate "$dir" m1
  add_worker "$dir" old ship
  printf 'done [at=%s]: ready in branch x\n' "$(date +%s)" > "$dir/home/state/old.status"
  fm_write_meta "$dir/home/state/pi1.meta" "harness=pi" "kind=ship" "worktree=$dir"
  fm_write_meta "$dir/home/state/far.meta" "harness=claude" "kind=secondmate" "remote_host=elsewhere"
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  gauge "$dir" w-s1 100000 "$dir/wt-w1"
  report "$dir"

  assert_equals 'primary far m1 old s1 w1' \
    "$(printf '%s' "$REPORT" | jq -r '[.sessions[].id] | join(" ")')" \
    "this home's own session comes first, then every Claude task, and no other harness"
  assert_equals "$KEYS" \
    "$(printf '%s' "$REPORT" | jq -r '[.sessions[] | keys | join(" ")] | unique | join("|")')" \
    "every session must carry every key, and no other"
  expect_field primary kind '"primary"' "this home's own session"
  expect_field w1 kind '"crewmate"' "a ship task is a crewmate"
  expect_field s1 kind '"scout"' "a scout"
  expect_field m1 kind '"secondmate"' "a second mate"
  expect_field old finished true "a done task is finished"
  expect_field w1 finished false "a working task is not"
  expect_field primary finished false "a home's own session is never a finished task"
  expect_field w1 tokens 100000 "a session below its threshold is listed with its size"
  expect_field w1 verdict '"ineligible"' "below the threshold"
  expect_reason w1 "its context of 100000 tokens is below the 250000-token threshold" "below the threshold"
  pass "every Claude session is listed at any size with every key, and a non-Claude one is not"
}

test_eligible_dry_run_and_live() {
  local dir
  dir=$(new_home eligible)
  add_worker "$dir" w1 ship
  gauge "$dir" w-1 400000 "$dir/wt-w1"
  rollover "$dir" tick >/dev/null
  report "$dir"
  expect_field w1 verdict '"eligible"' "an idle worker past its threshold"
  expect_field w1 reason '"it is eligible, but dry-run (config/rollover-crew-live does not cover it), so nothing is sent"' \
    "a dry-run session must say so"
  expect_field w1 tokens 400000 "tokens"
  expect_field w1 threshold 250000 "threshold"
  expect_field w1 size_source '"gauge"' "a hook record is the gauge"
  expect_field w1 held_since null "an eligible session holds no blocker"
  expect_field w1 next_try_at null "a dry-run session has no next try"
  expect_field w1 last_outcome null "no attempt yet"
  expect_field w1 last_outcome_at null "no attempt yet"

  printf 'w1\n' > "$dir/home/config/rollover-crew-live"
  report "$dir"
  expect_field w1 reason '"it is eligible, and a roll starts on the next pass"' "a live session"
  expect_field w1 next_try_at null "no record holds the time of the next pass"
  pass "an eligible session reads dry-run or live, with no blocker and no clock"
}

test_ineligible_holds_since_the_pass_and_names_the_next_try() {
  local dir now
  dir=$(new_home ineligible)
  add_worker "$dir" w1 ship
  add_worker "$dir" w2 ship
  gauge "$dir" w-1 400000 "$dir/wt-w1"
  printf 'needs-decision [key=q1] [at=1]: which shape?\n' > "$dir/home/state/w2.status"
  gauge "$dir" w-2 400000 "$dir/wt-w2"
  mkdir -p "$dir/home/state/rollover"
  now=$(date +%s)
  report "$dir"
  expect_field w2 held_since null "no pass has logged the blocker yet"

  printf '%s\n' "$((now - 60))" > "$dir/home/state/rollover/w1.attempts"
  printf '%s %s 1\n' "$((now - 30))" "$((now - 60))" > "$dir/home/state/rollover/w1.retry"
  printf 'ts=%s id=w1 kind=ship outcome=held verify=skipped detail=declined\n' "$((now - 30))" \
    > "$dir/home/state/rollover/audit.log"
  rollover "$dir" tick >/dev/null
  printf '%s\n' "$((now - 3600))" > "$dir/home/state/rollover/w2.since"
  report "$dir"

  expect_field w1 verdict '"ineligible"' "the retry clock refuses"
  expect_reason w1 "its last attempt ended without a restart" "the retry clock is the reason"
  expect_field w1 next_try_at "$((now - 30 + 600))" "the next try is when the retry clock ends"
  expect_field w1 held_since "$(cat "$dir/home/state/rollover/w1.since")" "held since the pass that logged it"
  expect_field w1 last_outcome '"held"' "the last attempt's outcome"
  expect_field w1 last_outcome_at "$((now - 30))" "and its time"

  expect_field w2 verdict '"ineligible"' "an open decision refuses"
  expect_reason w2 "open decision or captain hold on its status log (key q1)" "the decision is the reason"
  expect_field w2 held_since "$((now - 3600))" "held since the logged time"
  expect_field w2 next_try_at null "no clock lifts an open decision"
  pass "an ineligible session says why, since when, and when a clock lifts it"
}

test_skip_for_an_unregistered_primary_and_a_remote_mate() {
  local dir
  dir=$(new_home skip)
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  gauge "$dir" own-1 188000
  fm_write_meta "$dir/home/state/far.meta" "harness=claude" "kind=secondmate" "remote_host=elsewhere"
  rollover "$dir" tick >/dev/null
  report "$dir"

  expect_field primary verdict '"skip"' "an unregistered primary"
  expect_reason primary "the primary is not registered for rollover" "why it is skipped"
  expect_field primary tokens 188000 "its size is on record although it is skipped"
  expect_field primary threshold 250000 "the threshold this home would apply"
  expect_field primary size_source '"gauge"' "and its source"
  expect_field primary held_since "$(cat "$dir/home/state/rollover/primary.since")" "held since the pass that logged it"

  expect_field far verdict '"skip"' "a remote mate"
  expect_reason far "a remote second mate's busy-state and gauge are not readable from this home" "why it is skipped"
  expect_field far tokens null "its records are not readable here"
  expect_field far size_source null "so it has no size source"
  expect_field far quiet_minutes null "nor quiet minutes"
  pass "an out-of-scope session is skip, with what the records hold and null for the rest"
}

test_a_leader_without_the_opt_in_is_judged_by_its_parent() {
  local dir
  dir=$(new_home leader)
  printf 'lead\n' > "$dir/home/.fm-secondmate-home"
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  gauge "$dir" own-1 300000
  rollover "$dir" tick >/dev/null
  report "$dir"
  expect_field primary verdict '"skip"' "its parent rolls it"
  expect_field primary kind '"primary"' "a leader's own session"
  expect_reason primary "rolled by its parent home" "why it is skipped"
  expect_field primary tokens 300000 "its size"
  expect_field primary threshold null "the parent's threshold is not this home's to tell"
  expect_field primary held_since "$(cat "$dir/home/state/rollover/self.since")" "held since the pass that logged it"
  : > "$dir/home/config/rollover-off"
  report "$dir"
  expect_field primary verdict '"skip"' "an off switch leaves a skipped session skipped"
  pass "a leader's own session without the opt-in is listed as its parent's to roll"
}

test_a_record_free_session_is_null_throughout() {
  local dir
  dir=$(new_home nulls)
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  add_worker "$dir" w1 ship
  report "$dir"
  local id key
  for id in primary w1; do
    for key in tokens size_source held_since next_try_at last_outcome last_outcome_at quiet_minutes; do
      expect_field "$id" "$key" null "$id has no record of $key"
    done
  done
  expect_reason w1 "no gauge record names its session, so its context is unknown" "why it is ineligible"
  pass "a value the records do not hold is null"
}

test_a_refusal_before_the_size_still_reports_the_size() {
  local dir
  dir=$(new_home early)
  add_worker "$dir" w1 ship
  mv "$dir/home/data/w1/brief.md" "$dir/brief.aside"
  gauge "$dir" w-1 123000 "$dir/wt-w1"
  report "$dir"
  expect_field w1 verdict '"ineligible"' "no brief to carry its note"
  expect_reason w1 "it has no instructions at data/w1/brief.md" "the reason is kept"
  expect_field w1 tokens 123000 "the size is on record"
  pass "a session refused before its size is read still reports it"
}

test_a_size_from_the_transcript_says_so() {
  local dir
  dir=$(new_home transcript)
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  mkdir -p "$dir/user-home/.claude/projects/-p"
  printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":299990}}}\n' \
    "$(iso_ago 5)" > "$dir/user-home/.claude/projects/-p/own-1.jsonl"
  report "$dir"
  expect_field primary tokens 300000 "the transcript's count"
  expect_field primary size_source '"transcript"' "and its source"
  pass "a size read from the transcript is marked as such"
}

test_off_switches_make_covered_sessions_ineligible() {
  local dir now
  dir=$(new_home off)
  add_worker "$dir" w1 ship
  gauge "$dir" w-1 400000 "$dir/wt-w1"
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  gauge "$dir" own-1 100000
  fm_write_meta "$dir/home/state/.primary-control" "harness=claude" "session_id=own-1" "window=fmses:%1"

  : > "$dir/home/config/rollover-primary-off"
  rollover "$dir" tick >/dev/null
  report "$dir"
  expect_field primary verdict '"ineligible"' "the primary's own off switch"
  expect_field primary reason '"config/rollover-primary-off is present, so the primary is not rolled"' "names the switch"
  expect_field primary held_since "$(cat "$dir/home/state/rollover/primary.since")" "held since the pass that logged it"
  expect_field w1 verdict '"eligible"' "the primary's switch covers nothing else"

  : > "$dir/home/config/rollover-off"
  rollover "$dir" tick >/dev/null
  now=$(date +%s)
  printf '%s\n' "$((now - 500))" > "$dir/home/state/rollover/home.since"
  report "$dir"
  assert_equals true "$(printf '%s' "$REPORT" | jq -c .off)" "the report says the home is off"
  for id in primary w1; do
    expect_field "$id" verdict '"ineligible"' "$id under the off switch"
    expect_field "$id" reason '"config/rollover-off is present, so no session is rolled"' "$id names the switch"
    expect_field "$id" held_since "$((now - 500))" "$id held since the home's off was logged"
    expect_field "$id" next_try_at null "$id has no next try"
  done
  expect_field w1 tokens 400000 "the size is still reported"
  pass "an off switch is the reason for every session it covers"
}

test_a_broken_config_reports_no_session_list() {
  local dir out rc
  dir=$(new_home broken)
  printf 'threshold-tokens many\n' > "$dir/home/config/rollover"
  out=$(rollover "$dir" report --json); rc=$?
  expect_code 1 "$rc" "a broken config must fail as the text report does"$'\n'"$out"
  assert_equals '{"off":false,"config_error":"config/rollover line 1: '"'many'"' is not a non-negative integer","sessions":null}' \
    "$(printf '%s' "$out" | jq -c '{off, config_error, sessions}')" "the error is reported, with no list to mistake for empty"
  out=$(rollover "$dir" report --json extra 2>&1); rc=$?
  expect_code 2 "$rc" "an extra argument is a usage error"$'\n'"$out"
  pass "a broken config gives the error and a null list, not an empty one"
}

test_quiet_minutes_are_a_homes_own_sessions_only() {
  local dir dead
  dir=$(new_home quiet)
  add_mate "$dir" m1
  add_worker "$dir" w1 ship
  gauge "$dir" s-m1 100000 "" 2830
  gauge "$dir" w-1 100000 "$dir/wt-w1" 2830
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  gauge "$dir" own-1 100000 "" 1530
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  report "$dir"
  expect_field m1 quiet_minutes 47 "an idle second mate"
  expect_field primary quiet_minutes 25 "this home's own session"
  expect_field w1 quiet_minutes null "a worker has none"

  busy_state "$dir" m1 busy
  fm_write_meta "$dir/home/state/.primary-control" "harness=claude" "session_id=own-1" "window=fmses:%1"
  busy_state "$dir" .primary busy
  report "$dir"
  expect_field m1 quiet_minutes 0 "a busy second mate is not quiet"
  expect_field primary quiet_minutes 0 "a busy own session is not quiet"

  # A registration of an earlier session says nothing about this one.
  fm_write_meta "$dir/home/state/.primary-control" "harness=claude" "session_id=own-0" "window=fmses:%1"
  report "$dir"
  expect_field primary quiet_minutes 25 "a stale registration's busy record is not read"

  : > "$dir/windows"
  /bin/sleep 0 & dead=$!
  wait "$dead"
  printf '%s\n' "$dead" > "$dir/home/state/.lock"
  report "$dir"
  expect_field m1 quiet_minutes null "a second mate whose endpoint is gone is not quiet"
  expect_field primary quiet_minutes null "nor an own session that is not running"
  pass "quiet minutes are a running home session's own, 0 while busy, and null otherwise"
}

# Everything under the home, with each file's checksum.
snapshot() {  # <case-dir>
  find "$1/home" -print | LC_ALL=C sort
  find "$1/home" -type f -exec cksum {} + | LC_ALL=C sort
}

test_the_json_report_writes_nothing() {
  local dir before
  dir=$(new_home readonly)
  add_worker "$dir" w1 ship
  add_mate "$dir" m1
  gauge "$dir" w-1 400000 "$dir/wt-w1"
  gauge "$dir" s-m1 400000
  : > "$dir/home/config/rollover-crew-live"
  : > "$dir/home/config/rollover-live"
  printf 'own-1\n' > "$dir/home/state/.lock-session"
  before=$(snapshot "$dir")
  rollover "$dir" report --json >/dev/null || fail "report --json failed"
  assert_equals "$before" "$(snapshot "$dir")" "report --json must change nothing in the home"
  assert_absent "$dir/home/state/rollover" "report --json must not create the roller's records"
  pass "report --json writes nothing"
}

test_an_empty_home_reports_no_session
test_every_claude_session_is_listed_with_every_key
test_eligible_dry_run_and_live
test_ineligible_holds_since_the_pass_and_names_the_next_try
test_skip_for_an_unregistered_primary_and_a_remote_mate
test_a_leader_without_the_opt_in_is_judged_by_its_parent
test_a_record_free_session_is_null_throughout
test_a_refusal_before_the_size_still_reports_the_size
test_a_size_from_the_transcript_says_so
test_off_switches_make_covered_sessions_ineligible
test_a_broken_config_reports_no_session_list
test_quiet_minutes_are_a_homes_own_sessions_only
test_the_json_report_writes_nothing

echo "# fm-rollover-report-json.test.sh: all assertions passed"
