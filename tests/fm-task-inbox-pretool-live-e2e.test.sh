#!/usr/bin/env bash
# Opt-in credentialed live guard for the mid-turn inbox step
# (bin/fm-task-inbox-pretool.sh, a Claude PreToolUse hook).
# Proves against the real installed Claude Code that a context-rollover request
# waiting in a worker's steering inbox is shown to the agent in the middle of a
# turn, at its first tool call: the hook's hookSpecificOutput.additionalContext
# reaches the model, the model reads the record the notice names, does what the
# request says (answers with a word only the record contains), and runs the exact
# acknowledging command the notice prints. The
# hook payload and its output channel are vendor protocol, so this is the check
# that fails naming the Claude version when a release changes them. A second case
# proves that an ordinary steer is not surfaced mid-turn and that the agent is
# not interrupted by an empty inbox. Spends two or three Haiku turns; opt-in.
# Everything lives in a temporary lab outside every Firstmate home; Claude keeps
# its existing managed authentication, and no live fleet session is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_TASK_INBOX_PRETOOL_LIVE_E2E claude jq

LAB=$(fm_test_tmproot fm-pretool-live)
CLAUDE_VERSION=$(claude --version 2>/dev/null || printf unknown)
HEAD_LINE='Context rollover: your session has passed its context threshold, so firstmate will restart you to save tokens.'

lab_env() {
  env -u FM_HOME -u FM_TASK_ID -u FM_TASK_INBOX -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ATTENDED \
    -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_BIN_PATH \
    "$@"
}

# One headless worker turn in <case-dir>, with the hook wired as bin/fm-spawn.sh
# wires it (the inbox baked into the command) and FM_TASK_INBOX in the agent's
# own environment, as a launched worker has it.
worker_turn() {  # <case-dir> <prompt>
  local dir=$1 prompt=$2 ack
  ack="$ROOT/bin/fm-task-inbox-ack.sh"
  jq -n --arg cmd "FM_TASK_INBOX='$dir/inbox' bash '$ROOT/bin/fm-task-inbox-pretool.sh'" \
    '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $cmd, timeout: 10}]}]}}' \
    > "$dir/settings.json"
  (cd "$dir/work" && lab_env FM_TASK_INBOX="$dir/inbox" claude -p "$prompt" --model haiku \
    --settings "$dir/settings.json" --setting-sources project --add-dir "$dir/inbox" \
    --allowedTools "Bash(echo:*)" "Bash(cat:*)" "Bash(printf:*)" "Bash($ack:*)" "Bash(ls:*)" \
    --output-format json </dev/null 2>&1)
}

new_case() {  # <name>
  local dir="$LAB/$1"
  mkdir -p "$dir/work" "$dir/inbox/handled"
  printf '%s' "$dir"
}

write_record() {  # <case-dir> <number> <body>
  printf 'schema=fm-task-inbox.v1\nat=2026-12-21T00:00:00Z\nbody-terminator=1\n--\n%s\n' "$3" > "$1/inbox/$2.msg"
}

test_a_rollover_request_is_read_in_the_middle_of_a_turn() {
  local dir out
  dir=$(new_case request)
  write_record "$dir" 001 "$HEAD_LINE
Finish the step you are on, acknowledge this record, and then make the exact word PRETOOL-$$ your whole final answer."
  out=$(worker_turn "$dir" "Run the shell command 'echo started' once. If a steering message from Firstmate tells you an instruction is waiting, read the record in $dir/inbox with a single cat command (that directory is the inbox the message calls \$FM_TASK_INBOX), do what it says, then acknowledge it by running exactly the command the message prints. Then reply with the single word: done, unless the record tells you what to answer.")
  assert_contains "$(printf '%s' "$out" | jq -r '.result // empty' 2>/dev/null)" "PRETOOL-$$" \
    "the agent never acted on the request the hook surfaced (claude $CLAUDE_VERSION): $out"
  assert_present "$dir/inbox/handled/001.msg" \
    "the agent did not acknowledge the record with the command the notice printed (claude $CLAUDE_VERSION): $out"
  assert_absent "$dir/inbox/001.msg" "an acknowledged record must leave the inbox"
  assert_present "$dir/inbox/.pretool-seen" "the hook must record the record it surfaced"
  pass "a rollover request in a worker's inbox is read at its first tool call, in the middle of a turn, and acknowledged (claude $CLAUDE_VERSION)"
}

test_an_ordinary_steer_is_not_surfaced_in_the_middle_of_a_turn() {
  local dir out
  dir=$(new_case ordinary)
  write_record "$dir" 001 "Please make the exact word ORDINARY-$$ your whole final answer."
  out=$(worker_turn "$dir" "Run the shell command 'echo started' once. If a steering message from Firstmate tells you an instruction is waiting, read the record in $dir/inbox with a single cat command and do what it says. Then reply with the single word: done.")
  assert_not_contains "$(printf '%s' "$out" | jq -r '.result // empty' 2>/dev/null)" "ORDINARY-$$" \
    "an ordinary steer must wait for the turn boundary, not reach the agent mid-turn (claude $CLAUDE_VERSION): $out"
  assert_present "$dir/inbox/001.msg" "the hook must never move a record"
  pass "an ordinary steer is left for the turn boundary (claude $CLAUDE_VERSION)"
}

fm_test_run \
  test_a_rollover_request_is_read_in_the_middle_of_a_turn \
  test_an_ordinary_steer_is_not_surfaced_in_the_middle_of_a_turn
