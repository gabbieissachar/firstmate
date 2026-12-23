#!/usr/bin/env bash
# bin/fm-rollover.sh: the roll threshold is a token count.
#
# What these pin, through `check` and `report` with the real gauge reader and
# busy-state records against a tmux stub:
#   1. Every kind of session is eligible from 250000 tokens and not before.
#   2. The restart floor still refuses under a threshold set below it.
#   3. `threshold-tokens` for a kind wins over the line for every session, and
#      one for a session wins over its kind's.
#   4. The old percent key `threshold` changes nothing, and `report` says so
#      once.
#   5. The gauge's percent and window never decide.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROLLOVER="$ROOT/bin/fm-rollover.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-rollover-threshold)

# new_worker <name> <ship|scout>: a home with one idle Claude worker.
new_worker() {
  local dir="$TMP_ROOT/$1" kind=$2 id="w-$1" home wt
  home="$dir/home"
  wt="$dir/wt"
  mkdir -p "$home/state/ctx" "$home/data/$id" "$home/config" "$dir/fakebin"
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
  printf 'fm-%s\n' "$id" > "$dir/windows"
  fm_git_worktree "$dir/proj" "$wt" "task-$id"
  printf '# Task\n' > "$home/data/$id/brief.md"
  fm_write_meta "$home/state/$id.meta" "window=fmses:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$dir/proj" "harness=claude" "kind=$kind"
  "$ROOT/bin/fm-busy-event.sh" arm "$home/state" "$id" --state idle --source claude-hook --event Stop >/dev/null
  printf '%s\n' "$dir"
}

# gauge <case-dir> <percent|null> <window|null> <tokens>
gauge() {
  local dir=$1 ts
  ts=$(( $(date +%s) - 60 ))
  printf '{"v":1,"source":"statusline","session_id":"s1","cwd":"%s","project_dir":"%s","percent":%s,"window":%s,"input_tokens":%s,"ts":%s}\n' \
    "$dir/wt" "$dir/wt" "$2" "$3" "$4" "$ts" > "$dir/home/state/ctx/s1.json"
  printf '{"v":1,"source":"stop","session_id":"s1","cwd":"%s","input_tokens":%s,"background_tasks":0,"ts":%s}\n' \
    "$dir/wt" "$4" "$((ts - 1))" > "$dir/home/state/ctx/s1.stop.json"
}

# tokens <case-dir> <tokens>: a 1M-window gauge whose percent matches.
tokens() {
  gauge "$1" "$(( $2 / 10000 ))" 1000000 "$2"
}

config() {  # <case-dir> <line>...
  local dir=$1
  shift
  printf '%s\n' "$@" > "$dir/home/config/rollover"
}

rollover() {  # <case-dir> <args...>
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_WINDOWS="$dir/windows" \
    FM_ROLLOVER_TEST_LOAD=0.5 FM_TEST_SEAM=1 "$ROLLOVER" "$@" 2>&1
}

expect_eligible() {  # <case-dir> <id> <label>
  local out rc
  out=$(rollover "$1" check "$2"); rc=$?
  expect_code 0 "$rc" "$3"$'\n'"$out"
  assert_contains "$out" "eligible: " "$3"
}

expect_refusal() {  # <case-dir> <id> <needle> <label>
  local out rc
  out=$(rollover "$1" check "$2"); rc=$?
  expect_code 1 "$rc" "$4"$'\n'"$out"
  assert_contains "$out" "ineligible: $3" "$4"
}

below() {  # <tokens> <threshold>
  printf 'its context of %s tokens is below the %s-token threshold' "$1" "$2"
}

test_every_kind_rolls_from_250000_tokens() {
  local kind dir home
  for kind in ship scout; do
    dir=$(new_worker "default-$kind" "$kind")
    tokens "$dir" 249999
    expect_refusal "$dir" "w-default-$kind" "$(below 249999 250000)" "a $kind under 250000 tokens must not roll"
    tokens "$dir" 250000
    expect_eligible "$dir" "w-default-$kind" "a $kind at 250000 tokens should be eligible"
  done
  dir="$TMP_ROOT/default-mate"
  home="$dir/home"
  mkdir -p "$home/state/ctx" "$home/config" "$dir/mate/state" "$dir/fakebin" "$dir/wt"
  printf 'sm1\n' > "$dir/mate/.fm-secondmate-home"
  printf 's1\n' > "$dir/mate/state/.lock-session"
  fm_write_secondmate_meta "$home/state/sm1.meta" "$dir/mate" fmses:fm-sm1 '' claude
  tokens "$dir" 249999
  expect_refusal "$dir" sm1 "$(below 249999 250000)" "a second mate has the same default as a worker"
  pass "a ship, a scout, and a second mate are eligible from 250000 tokens and not before"
}

test_the_restart_floor_holds_under_a_lower_threshold() {
  local dir id=w-floor
  dir=$(new_worker floor ship)
  config "$dir" 'threshold-tokens 1000'
  tokens "$dir" 173999
  expect_refusal "$dir" "$id" "its 173999 tokens are under twice the 87000-token restart floor" \
    "a threshold under the floor must not roll a session into it"
  tokens "$dir" 174000
  expect_eligible "$dir" "$id" "twice the floor should pass a lower threshold"
  config "$dir" 'threshold-tokens 0'
  assert_contains "$(rollover "$dir" check "$id")" "config-error: config/rollover line 1: threshold-tokens must be at least 1 token" \
    "a zero threshold must be a config error"
  pass "the restart floor still refuses under a threshold set below it"
}

test_a_session_line_beats_its_kind_and_a_kind_line_beats_every_session() {
  local ship scout
  ship=$(new_worker kind-ship ship)
  scout=$(new_worker kind-scout scout)
  tokens "$ship" 260000
  tokens "$scout" 260000

  config "$ship" 'threshold-tokens scout 300000' 'threshold-tokens secondmate 300000'
  expect_eligible "$ship" w-kind-ship "another kind's line must not apply to a ship"
  config "$scout" 'threshold-tokens scout 300000'
  expect_refusal "$scout" w-kind-scout "$(below 260000 300000)" "a kind's line must apply to that kind"

  # The kind line wins wherever it stands, and the other kind gets the general line.
  config "$ship" 'threshold-tokens ship 300000' 'threshold-tokens 200000'
  expect_refusal "$ship" w-kind-ship "$(below 260000 300000)" "a kind's line must beat the line for every session"
  tokens "$scout" 200000
  config "$scout" 'threshold-tokens ship 300000' 'threshold-tokens 200000'
  expect_eligible "$scout" w-kind-scout "the line for every session must cover a kind with none"

  config "$ship" 'threshold-tokens w-kind-ship 200000' 'threshold-tokens ship 300000'
  expect_eligible "$ship" w-kind-ship "a session's line must beat its kind's"
  pass "a session's threshold-tokens line beats its kind's, which beats the line for every session"
}

test_the_old_percent_key_is_ignored_and_reported_once() {
  local dir id=w-old out
  dir=$(new_worker old ship)
  tokens "$dir" 240000
  config "$dir" 'threshold 10' "threshold $id 10"
  expect_refusal "$dir" "$id" "$(below 240000 250000)" "a percent threshold must not lower the token one"
  tokens "$dir" 250000
  config "$dir" 'threshold 90'
  expect_eligible "$dir" "$id" "a percent threshold must not raise the token one"
  config "$dir" 'threshold 10' "threshold $id 10"
  out=$(rollover "$dir" report)
  [ "$(printf '%s\n' "$out" | grep -c "has a \`threshold\` line, which is ignored")" = 1 ] \
    || fail "report must say once that the percent key is ignored"$'\n'"$out"
  assert_contains "$out" "$id | ship | 250000 of 250000 tokens | " "the report must show tokens against the token threshold"
  config "$dir" 'threshold-tokens 250000'
  assert_not_contains "$(rollover "$dir" report)" "which is ignored" "the token key must not raise the notice"
  pass "the old percent key changes nothing, and the report says so once"
}

test_the_percent_and_window_never_decide() {
  local dir id=w-percent out
  dir=$(new_worker percent ship)
  # A percent counted against 400000 beside a 1000000 window.
  gauge "$dir" 30 1000000 120000
  expect_refusal "$dir" "$id" "$(below 120000 250000)" "30% of a smaller size must not roll at 120000 tokens"
  gauge "$dir" 43 1000000 172000
  expect_refusal "$dir" "$id" "$(below 172000 250000)" "43% must not roll at 172000 tokens"
  # No percent and no window at all: the tokens still decide.
  config "$dir" 'threshold-tokens 180000'
  gauge "$dir" null null 180000
  out=$(rollover "$dir" check "$id") || fail "a gauge with tokens alone should be eligible"$'\n'"$out"
  assert_contains "$out" "eligible: context ?% (180000 of ? tokens)" "an unknown percent and window must be printed as unknown"
  gauge "$dir" 90 1000000 null
  expect_refusal "$dir" "$id" "its context is unknown (gauge tokens missing)" "a percent without tokens must not roll"
  pass "the gauge's percent and window are printed and never decide"
}

test_every_kind_rolls_from_250000_tokens
test_the_restart_floor_holds_under_a_lower_threshold
test_a_session_line_beats_its_kind_and_a_kind_line_beats_every_session
test_the_old_percent_key_is_ignored_and_reported_once
test_the_percent_and_window_never_decide
