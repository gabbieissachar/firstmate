#!/usr/bin/env bash
# Behavior tests for bin/fm-ctx-gauge.sh's third source, the session's own
# transcript: a session reopened without the launcher's hooks still has a size,
# a current hook record always wins, and nothing the transcript cannot know
# (the window, the background-task count) is claimed.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-ctx-gauge-transcript)
GAUGE="$ROOT/bin/fm-ctx-gauge.sh"

# An epoch <seconds> before now, and the same moment as a transcript timestamp.
ago() { printf '%s' "$(($(date +%s) - $1))"; }
stamp() { jq -rn --argjson t "$1" '$t | strftime("%Y-%m-%dT%H:%M:%S.000Z")'; }

# A transcript line of one model call made at <epoch>: its cache read, and what
# it wrote to the 1-hour and 5-minute caches.
call() {  # <epoch> <cache-read> [<1h-write>] [<5m-write>]
  local h=${3:-0} m=${4:-0}
  printf '{"type":"assistant","timestamp":"%s","cwd":"/w","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation":{"ephemeral_1h_input_tokens":%s,"ephemeral_5m_input_tokens":%s},"output_tokens":7}}}\n' \
    "$(stamp "$1")" "$((h + m))" "$2" "$h" "$m"
}

# new_case <name>: sets STATE, CFG (the Claude config dir), and LOG, the
# transcript path of session s1 (not yet written).
new_case() {
  local dir="$TMP_ROOT/$1"
  STATE="$dir/home/state"
  CFG="$dir/claude"
  LOG="$CFG/projects/-w/s1.jsonl"
  mkdir -p "$STATE/ctx" "$dir/home/config" "$dir/user" "$CFG/projects/-w"
}

gauge() {  # <args...>
  HOME="${STATE%/home/state}/user" CLAUDE_CONFIG_DIR="$CFG" FM_HOME="${STATE%/state}" FM_BACKEND=tmux "$GAUGE" "$@"
}

read_s1() { gauge session "$STATE" s1; }

expect() {  # <json> <jq-array> <expected> <label>
  local got
  got=$(printf '%s' "$1" | jq -c "$2")
  [ "$got" = "$3" ] || fail "$4: got $got, want $3 from $1"
}

statusline_record() {  # <epoch> <tokens> [<transcript>]
  printf '{"v":1,"source":"statusline","session_id":"s1","transcript_path":"%s","percent":%s,"window":1000000,"input_tokens":%s,"ts":%s}\n' \
    "${3:-$LOG}" "$(($2 / 10000))" "$2" "$1" >"$STATE/ctx/s1.json"
}

stop_record() {  # <epoch> <tokens> <background-tasks>
  printf '{"v":1,"source":"stop","session_id":"s1","transcript_path":"%s","input_tokens":%s,"usage_ts":"%s","background_tasks":%s,"ts":%s}\n' \
    "$LOG" "$2" "$(stamp "$1")" "$3" "$1" >"$STATE/ctx/s1.stop.json"
}

test_reopened_session_without_a_record_reads_its_transcript() {
  local out t
  new_case reopened
  t=$(ago 120)
  call "$t" 300000 1000 >"$LOG"
  out=$(read_s1) || fail "session failed: $out"
  expect "$out" '[.session_id, .source, .input_tokens, .window, .window_inferred, .ts, .usage_epoch]' \
    "[\"s1\",\"transcript\",301010,1000000,true,$t,$t]" "a session with no record must read its own transcript"
  expect "$out" '[.percent > 30 and .percent < 31, .cache_kind, .cache_age_s >= 120 and .cache_age_s < 300]' \
    '[true,"1h",true]' "the reading must carry the percent of the inferred window and the last write's kind and age"
  expect "$out" '[.background_tasks, .stop_ts]' '[null,null]' "a transcript holds no background-task count"
  pass "a reopened session with no gauge record gets its size from its own transcript"
}

test_transcript_never_claims_a_window_it_cannot_know() {
  local out wrote
  new_case small
  wrote=$(ago 900)
  # The last call only read; the last write, earlier, was the 5-minute kind.
  { call "$wrote" 90000 0 500; call "$(ago 60)" 150000; } >"$LOG"
  out=$(read_s1)
  expect "$out" '[.source, .input_tokens, .window, .window_inferred, .percent]' \
    '["transcript",150010,null,false,null]' "at or below 200000 tokens the window is unknown"
  expect "$out" '[.cache_kind, .cache_age_s >= 900]' '["5m",true]' "the cache fields must describe the last write"
  call "$(ago 30)" 160000 >"$LOG"
  expect "$(read_s1)" '[.cache_kind, .cache_age_s]' '[null,null]' "with no write in the transcript the cache is unknown"
  pass "a transcript reading claims no window and no cache kind it cannot know"
}

test_a_current_hook_reading_wins() {
  local out
  new_case wired
  # The calls are older than the record; lines written since carry no usage.
  call "$(ago 40)" 500000 1000 >"$LOG"
  statusline_record "$(ago 20)" 310000
  stop_record "$(ago 30)" 305000 2
  printf '{"type":"user","message":{"content":"x"}}\n' >>"$LOG"
  out=$(read_s1)
  expect "$out" '[.source, .input_tokens, .background_tasks, .cache_kind, .cache_age_s]' \
    '["statusline",310000,2,null,null]' "a current record must win over the transcript"

  # A call a few seconds after the record is the record lagging, not stopped.
  call "$(ago 5)" 500000 1000 >>"$LOG"
  expect "$(read_s1)" '[.source, .background_tasks]' '["statusline",2]' "a call within the slack must not override the record"

  # Records written after the last call: the file need not even be read.
  statusline_record "$(ago -5)" 320000
  chmod 000 "$LOG"
  expect "$(read_s1)" '[.source, .input_tokens]' '["statusline",320000]' "a record newer than the file must win"
  chmod 600 "$LOG"
  pass "a current hook reading always wins over the transcript"
}

test_stale_records_give_way_and_lose_their_background_count() {
  local out t old
  new_case stale
  old=$(ago 7200)
  t=$(ago 100)
  statusline_record "$old" 120000
  stop_record "$old" 118000 0
  call "$t" 400000 1000 >"$LOG"
  out=$(read_s1)
  expect "$out" '[.source, .input_tokens, .ts, .usage_epoch, .background_tasks, .stop_ts]' \
    "[\"transcript\",401010,$t,$t,null,$old]" "records that stopped being written must give way to the transcript"

  # A compaction after the records makes the older count wrong, not current.
  printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s"}\n' "$(stamp "$(ago 50)")" >>"$LOG"
  expect "$(read_s1)" '[.source, .input_tokens, .window, .usage_epoch, .background_tasks]' \
    '["transcript",null,null,null,null]' "a compaction newer than the records must read unknown"

  # The path a record names is read even when it is under no known config root.
  mkdir -p "$TMP_ROOT/elsewhere"
  call "$t" 260000 >"$TMP_ROOT/elsewhere/s1.jsonl"
  mv "$STATE/ctx/s1.stop.json" "$STATE/s1.stop.spare"
  statusline_record "$old" 120000 "$TMP_ROOT/elsewhere/s1.jsonl"
  expect "$(read_s1)" '[.source, .input_tokens]' '["transcript",260010]' "the record's own transcript path must be read"
  pass "stale records give way to the transcript and their background-task count reads unknown"
}

test_missing_or_unreadable_transcript_stays_unknown() {
  local out unknown='[null,null,null,null]' q='[.source, .input_tokens, .window, .percent]'
  new_case missing
  expect "$(read_s1)" "$q" "$unknown" "no record and no transcript must read unknown"
  printf '{"type":"user","message":{"content":"x"}}\nnot json\n' >"$LOG"
  expect "$(read_s1)" "$q" "$unknown" "a transcript with no usage line must read unknown"
  call "$(ago 10)" 400000 >"$LOG"
  chmod 000 "$LOG"
  if [ ! -r "$LOG" ]; then
    out=$(read_s1) || fail "an unreadable transcript must not fail the reader: $out"
    expect "$out" "$q" "$unknown" "an unreadable transcript must read unknown"
    statusline_record "$(ago 7200)" 120000
    expect "$(read_s1)" '[.source, .input_tokens]' '["statusline",120000]' "an unreadable transcript must leave the record alone"
  fi
  chmod 600 "$LOG"
  pass "a missing, empty, or unreadable transcript reads unknown"
}

test_other_claude_accounts_are_searched() {
  local out
  new_case account
  LOG="${STATE%/home/state}/user/.claude-second/projects/-w/s1.jsonl"
  mkdir -p "${LOG%/*}"
  call "$(ago 10)" 400000 >"$LOG"
  out=$(read_s1)
  expect "$out" '[.source, .input_tokens]' '["transcript",400010]' "a session under another ~/.claude-* account must be found"
  pass "a session reopened under another Claude account is still found"
}

test_report_labels_a_transcript_reading() {
  local out t old
  new_case report
  old=$(ago 7200)
  t=$(ago 100)
  printf 's1\n' >"$STATE/.lock-session"
  statusline_record "$old" 120000
  stop_record "$old" 118000 3
  call "$t" 400000 1000 >"$LOG"
  out=$(gauge report --json) || fail "report failed: $out"
  expect "$out" '[.map, .source, .input_tokens, .ts, .background_tasks, .cache_kind]' \
    "[\"primary\",\"transcript\",401010,$t,null,\"1h\"]" "report must apply the same source rule and label it"
  out=$(gauge report) || fail "table report failed: $out"
  printf '%s\n' "$out" | grep -E '^s1 +primary +primary +40%~ .* transcript$' >/dev/null \
    || fail "the table must name transcript as the source: $out"
  pass "report labels a transcript reading and applies the same source rule"
}

test_reopened_session_without_a_record_reads_its_transcript
test_transcript_never_claims_a_window_it_cannot_know
test_a_current_hook_reading_wins
test_stale_records_give_way_and_lose_their_background_count
test_missing_or_unreadable_transcript_stays_unknown
test_other_claude_accounts_are_searched
test_report_labels_a_transcript_reading
