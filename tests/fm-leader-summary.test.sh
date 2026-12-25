#!/usr/bin/env bash
# Behavior tests for the opt-in Claude PreCompact hook that adds a leader's own
# instructions to the compaction summary (bin/fm-leader-summary.sh).
# Whether Claude Code uses them is proven by the opt-in live guard,
# tests/fm-leader-summary-live-e2e.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"

HOOK="$ROOT/bin/fm-leader-summary.sh"
SETTINGS="$ROOT/.claude/settings.json"
TMP_ROOT=$(fm_test_tmproot fm-leader-summary)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
CONFIG="$PRIMARY/config"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
LEADER=11111111-2222-3333-4444-555555555555

fm_git_init_commit "$PRIMARY"
mkdir -p "$PRIMARY/bin" "$STATE" "$CONFIG"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"

# payload [session-id] [extra-json-object]
payload() {
  local extra=${2-}
  [ -n "$extra" ] || extra='{}'
  jq -nc --arg sid "${1:-$LEADER}" --argjson extra "$extra" \
    '{session_id:$sid, hook_event_name:"PreCompact", trigger:"manual", custom_instructions:null} + $extra'
}

# The leading session in a home that switched the hook on.
reset_home() {
  rm -rf "$STATE" "$CONFIG"
  mkdir -p "$STATE" "$CONFIG"
  printf '%s\n' "$LEADER" > "$STATE/.lock-session"
  : > "$CONFIG/leader-summary"
}

# invoke [env assignments...] [-- hook arguments...]
# The hook payload is on stdin. The exit status is the hook's.
invoke() {
  local -a vars=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    vars+=("$1")
    shift
  done
  [ "$#" -eq 0 ] || shift
  : > "$OUT"
  : > "$ERR"
  env -u GROK_AGENT -u GROK_HOOK_EVENT \
    FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" \
    FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    ${vars[@]+"${vars[@]}"} \
    "$HOOK" "$@" >"$OUT" 2>"$ERR"
}

assert_silent() { # <label> <exit status>
  [ "$2" -eq 0 ] || fail "$1 exited $2, and only 0 is safe for a PreCompact hook: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$1 wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$1 wrote stderr: $(cat "$ERR")"
}

assert_instructions() { # <label> <exit status>
  local chars
  [ "$2" -eq 0 ] || fail "$1 exited $2: $(cat "$ERR")"
  [ ! -s "$ERR" ] || fail "$1 wrote stderr: $(cat "$ERR")"
  # Every byte of stdout joins the summary prompt, so nothing may surround the
  # block.
  [ "$(head -n 1 "$OUT")" = 'Added by the Firstmate home this session leads. These instructions add to your own summary. They replace no part of it.' ] \
    || fail "$1 printed something before the instructions: $(head -n 1 "$OUT")"
  [ "$(tail -n 1 "$OUT")" = '- Put no secret, credential or token in the summary, also not inside a quote: write [redacted] in its place.' ] \
    || fail "$1 printed something after the instructions: $(tail -n 1 "$OUT")"
  assert_grep 'Open asks' "$OUT" "$1 printed no instructions about open asks"
  assert_grep '[redacted]' "$OUT" "$1 printed no instruction to keep secrets out"
  chars=$(wc -c < "$OUT" | tr -d '[:space:]')
  [ "$chars" -lt 4000 ] || fail "$1 printed $chars characters, not under 4000"
  # Claude Code reads a lone JSON object as hook fields, not as instructions.
  ! jq -e 'type == "object"' "$OUT" >/dev/null 2>&1 || fail "$1 printed a JSON object"
}

test_leading_session_gets_the_instructions() {
  local rc=0 manual
  reset_home
  payload | invoke || rc=$?
  assert_instructions "typed compaction" "$rc"
  manual=$(cat "$OUT")
  payload "$LEADER" '{"trigger":"auto"}' | invoke || rc=$?
  assert_instructions "automatic compaction" "$rc"
  [ "$(cat "$OUT")" = "$manual" ] || fail "typed and automatic compaction got different instructions"
  pass "the leading session gets the same instructions for a typed and an automatic compaction"
}

test_marked_secondmate_home_in_a_linked_worktree_is_a_leader_home() {
  local rc=0 home="$TMP_ROOT/mate"
  reset_home
  git -C "$PRIMARY" worktree add -q "$home" -b mate
  printf '# fixture\n' > "$home/AGENTS.md"
  mkdir -p "$home/bin"
  payload | invoke FM_ROOT_OVERRIDE="$home" FM_HOME="$home" || rc=$?
  assert_silent "unmarked linked worktree" "$rc"
  printf 'mate-a\n' > "$home/.fm-secondmate-home"
  payload | invoke FM_ROOT_OVERRIDE="$home" FM_HOME="$home" || rc=$?
  assert_instructions "marked secondmate home" "$rc"
  pass "a marked secondmate home leads its own session, and an unmarked linked worktree does not"
}

test_off_until_the_file_exists() {
  local rc=0
  reset_home
  rm "$CONFIG/leader-summary"
  payload | invoke || rc=$?
  assert_silent "absent config/leader-summary" "$rc"
  : > "$CONFIG/leader-summary"
  payload | invoke || rc=$?
  assert_instructions "present config/leader-summary" "$rc"
  rm "$CONFIG/leader-summary"
  payload | invoke || rc=$?
  assert_silent "removed config/leader-summary" "$rc"
  pass "config/leader-summary switches the instructions on and off at the next compaction"
}

test_only_the_leading_session_is_addressed() {
  local rc=0
  reset_home
  payload 99999999-2222-3333-4444-555555555555 | invoke || rc=$?
  assert_silent "a second session in the same home" "$rc"
  payload "$LEADER" '{"agent_id":"a1b2c3","agent_type":"general-purpose"}' | invoke || rc=$?
  assert_silent "a subagent of the leading session" "$rc"
  : > "$STATE/.lock-session"
  payload | invoke || rc=$?
  assert_silent "empty .lock-session" "$rc"
  rm "$STATE/.lock-session"
  payload | invoke || rc=$?
  assert_silent "no .lock-session" "$rc"
  pass "a second session, a subagent and a home with no recorded session get nothing"
}

test_workers_and_foreign_hosts_get_nothing() {
  local rc=0
  reset_home
  payload | invoke FM_TASK_ID=task-probe || rc=$?
  assert_silent "a task worker" "$rc"
  payload "$LEADER" '{"cursor_version":"2026.08.11"}' | invoke || rc=$?
  assert_silent "a Cursor payload" "$rc"
  payload | invoke GROK_AGENT=1 || rc=$?
  assert_silent "a Grok child environment" "$rc"
  payload | invoke GROK_HOOK_EVENT=pre_compact || rc=$?
  assert_silent "a Grok hook environment" "$rc"
  pass "a task worker, Cursor and Grok get nothing"
}

test_bad_input_is_silent_and_never_blocks() {
  local rc=0 nojq lone="$TMP_ROOT/lone"
  reset_home
  printf '{"session_id":"%s"' "$LEADER" | invoke || rc=$?
  assert_silent "broken JSON" "$rc"
  printf '' | invoke || rc=$?
  assert_silent "empty input" "$rc"
  printf '["%s"]\n' "$LEADER" | invoke || rc=$?
  assert_silent "input that is not an object" "$rc"
  printf '{"session_id":null}\n' | invoke || rc=$?
  assert_silent "input with no session id" "$rc"
  payload | invoke -- --nope || rc=$?
  assert_silent "an unknown argument" "$rc"
  nojq=$(fm_test_base_path_sans "$PATH" jq)
  payload | invoke PATH="$nojq" || rc=$?
  assert_silent "a host with no jq" "$rc"
  mkdir -p "$lone"
  cp "$HOOK" "$lone/fm-leader-summary.sh"
  payload | env -u GROK_AGENT -u GROK_HOOK_EVENT \
    FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" \
    FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$lone/fm-leader-summary.sh" >"$OUT" 2>"$ERR" || rc=$?
  assert_silent "a missing library" "$rc"
  # A broken library that ends the shell itself must not pass its status on.
  printf 'exit 2\n' > "$lone/fm-primary-scope-lib.sh"
  payload | env -u GROK_AGENT -u GROK_HOOK_EVENT \
    FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" \
    FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$lone/fm-leader-summary.sh" >"$OUT" 2>"$ERR" || rc=$?
  assert_silent "a library that exits 2" "$rc"
  invoke -- --help </dev/null || rc=$?
  [ "$rc" -eq 0 ] || fail "--help exited $rc"
  assert_grep 'Usage: fm-leader-summary.sh' "$OUT" "--help did not print the header"
  pass "bad input, a missing tool or library and a wrong argument are silent and exit 0"
}

# run_tracked <project-dir> [env assignments...]: run the tracked entry's own
# command string the way Claude Code does, with the payload on stdin.
run_tracked() {
  local project=$1 command
  shift
  command=$(jq -r '.hooks.PreCompact[0].hooks[0].command' "$SETTINGS")
  : > "$OUT"
  : > "$ERR"
  env -u GROK_AGENT -u GROK_HOOK_EVENT -u FM_TASK_ID \
    FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" \
    FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    CLAUDE_PROJECT_DIR="$project" "$@" \
    sh -c "$command" >"$OUT" 2>"$ERR"
}

test_tracked_entry_runs_the_hook_and_cannot_block() {
  local rc=0 broken="$TMP_ROOT/broken"
  reset_home
  jq -e '.hooks.PreCompact | length == 1 and (.[0] | (has("matcher") | not)
      and (.hooks | length == 1 and .[0].timeout == 10))' "$SETTINGS" >/dev/null \
    || fail "expected one PreCompact entry with no matcher and a 10 second timeout"
  payload | run_tracked "$ROOT" || rc=$?
  assert_instructions "the tracked PreCompact entry" "$rc"
  payload | run_tracked "$ROOT" FM_TASK_ID=task-probe || rc=$?
  assert_silent "the tracked entry in a task worker" "$rc"
  payload | run_tracked "$ROOT" GROK_HOOK_EVENT=pre_compact || rc=$?
  assert_silent "the tracked entry under Grok" "$rc"
  # A half-updated or conflicted checkout leaves a script bash rejects with
  # status 2, which from this hook would block compaction.
  mkdir -p "$broken/bin"
  printf '#!/usr/bin/env bash\n<<<<<<< ours\n' > "$broken/bin/fm-leader-summary.sh"
  chmod +x "$broken/bin/fm-leader-summary.sh"
  payload | run_tracked "$broken" || rc=$?
  [ "$rc" -eq 0 ] || fail "the tracked entry passed a broken script's status $rc to Claude Code"
  [ ! -s "$OUT" ] || fail "a broken script added instructions: $(cat "$OUT")"
  pass "the tracked entry reaches the hook, stays inert for workers and Grok, and never exits 2"
}

# The live guard cleans up inside the signed-in account folder, so it must stop
# before that when it has no temporary folder of its own. Both ways it can have
# none are run here, against a stand-in claude and a made-up account folder.
test_live_guard_without_a_temporary_folder_removes_nothing() {
  local guard="$ROOT/tests/fm-leader-summary-live-e2e.test.sh"
  local box="$TMP_ROOT/no-tmp" real_mktemp broken rc
  real_mktemp=$(command -v mktemp)
  mkdir -p "$box/home" "$box/cwd" "$box/account/projects/-tmp"
  for broken in every-mktemp mktemp-d; do
    mkdir -p "$box/$broken"
    printf '#!/bin/sh\nexit 1\n' > "$box/$broken/claude"
    if [ "$broken" = every-mktemp ]; then
      printf '#!/bin/sh\nexit 1\n' > "$box/$broken/mktemp"
    else
      cat > "$box/$broken/mktemp" <<'SH'
#!/bin/sh
case "$1" in -d) exit 1 ;; esac
exec "$REAL_MKTEMP" "$@"
SH
    fi
    chmod +x "$box/$broken/claude" "$box/$broken/mktemp"
    rc=0
    (cd "$box/cwd" && env HOME="$box/home" CLAUDE_CONFIG_DIR="$box/account" \
      PATH="$box/$broken:$PATH" REAL_MKTEMP="$real_mktemp" FM_LEADER_SUMMARY_LIVE_E2E=1 \
      bash "$guard") >"$OUT" 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "the live guard passed with a failing $broken: $(cat "$OUT")"
    [ -d "$box/account/projects/-tmp" ] \
      || fail "the live guard removed another session's logs with a failing $broken: $(cat "$OUT")"
  done
  pass "a live guard with no temporary folder stops and removes nothing from the account folder"
}

fm_test_run \
  test_leading_session_gets_the_instructions \
  test_marked_secondmate_home_in_a_linked_worktree_is_a_leader_home \
  test_off_until_the_file_exists \
  test_only_the_leading_session_is_addressed \
  test_workers_and_foreign_hosts_get_nothing \
  test_bad_input_is_silent_and_never_blocks \
  test_tracked_entry_runs_the_hook_and_cannot_block \
  test_live_guard_without_a_temporary_folder_removes_nothing
