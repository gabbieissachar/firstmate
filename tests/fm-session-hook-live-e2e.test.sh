#!/usr/bin/env bash
# Opt-in credentialed live guard for the plain-session hook (bin/fm-session.sh).
# Proves against the real installed Claude Code: a headless session registers
# itself with fm-session, another plain session sends it a request with fm-ask,
# the UserPromptSubmit hook installed by bin/fm-install-agent-tools.sh shows the
# request to the resumed session on its next turn, the agent answers it, and
# `fm-ask status` shows the answer. The hook payload and context field are
# vendor protocol, so this is the check that fails naming the Claude version
# when a release changes them. Spends a few Haiku turns; opt-in.
# Everything lives in a temporary lab outside every Firstmate home; Claude keeps
# its existing managed authentication, and no live fleet session is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_SESSION_LIVE_E2E claude jq

ROOT_BIN="$ROOT/bin"
LAB=$(fm_test_tmproot fm-session-live)
CLAUDE_VERSION=$(claude --version 2>/dev/null || printf unknown)
mkdir -p "$LAB/recv" "$LAB/send" "$LAB/home" "$LAB/root/state/inbox"
# fm-ask resolves its home by walking up from the working directory first, so
# stay in the lab: from inside a checkout that sits under a real home it would
# write its sender ledger there.
cd "$LAB/send" || fail "cannot enter the lab"

lab_env() {
  env -u FM_HOME -u FM_TASK_ID -u FM_TASK_INBOX -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    -u CLAUDE_CODE_MESSAGING_SOCKET -u CLAUDE_CODE_MESSAGING_TOKEN -u CLAUDE_CODE_CHILD_SESSION \
    -u CLAUDE_CODE_SESSION_ATTENDED -u FM_SESSION_NAME -u FM_SESSION_ID \
    PATH="$LAB/bin:$PATH" FM_SESSIONS_DIR="$LAB/registry" FM_MAIN_HOME="$LAB/root" FM_ASK_HOME="$LAB/root" "$@"
}

claude_turn() {  # <dir> <prompt> [--resume <id>]  -> prints the JSON result
  local dir=$1 prompt=$2
  shift 2
  (cd "$dir" && lab_env claude -p "$prompt" "$@" --model haiku --settings "$LAB/settings.json" \
    --setting-sources project --allowedTools "Bash(fm-session:*)" "Bash(fm-ask:*)" --output-format json 2>&1)
}

test_hook_delivers_a_request_to_a_resumed_claude_session() {
  local out session_id status reply
  HOME="$LAB/home" FM_INSTALL_BIN="$LAB/bin" FM_INSTALL_CLAUDE_SKILLS="$LAB/skills" \
    FM_INSTALL_CLAUDE_SETTINGS="$LAB/settings.json" FM_INSTALL_PROFILE="$LAB/profile" \
    "$ROOT_BIN/fm-install-agent-tools.sh" >/dev/null || fail "installer failed (claude $CLAUDE_VERSION)"

  out=$(claude_turn "$LAB/recv" "Run the shell command 'fm-session register live-recv', then answer with the single word: registered.")
  session_id=$(printf '%s' "$out" | jq -r '.session_id // empty')
  [ -n "$session_id" ] || fail "claude $CLAUDE_VERSION returned no session id: $out"
  assert_equals "$session_id" "$(sed -n 's/^session_id=//p' "$LAB/registry/live-recv.meta")" \
    "register must bind the session id the harness exports to its Bash tool (claude $CLAUDE_VERSION)"

  ask_out=$(lab_env CLAUDE_CODE_SESSION_ID=plain-sender "$ROOT_BIN/fm-ask.sh" live-recv --request-id live-1 -- \
    'What is the capital of France? Answer in one word.' 2>&1)
  assert_present "$LAB/registry/live-recv.inbox/001.msg" \
    "fm-ask must write the request into the session inbox: $ask_out; registry: $(find "$LAB/registry" 2>&1 | tr '\n' ' ')"

  out=$(claude_turn "$LAB/recv" "Anything new for you? Do what is needed, then say what you did in one short sentence." --resume "$session_id")
  assert_present "$LAB/registry/live-recv.replies/live-1" \
    "the UserPromptSubmit hook must show the request and the agent must answer it (claude $CLAUDE_VERSION): $out"

  status=$(lab_env CLAUDE_CODE_SESSION_ID=plain-sender "$ROOT_BIN/fm-ask.sh" status live-1 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | jq -r .outcome)" "fm-ask status must report the reply"
  reply=$(printf '%s' "$status" | jq -r .reply)
  assert_contains "$reply" "Paris" "the reply text must reach the sender"
  pass "a registered Claude session sees an fm-ask request on its next turn and the reply returns (claude $CLAUDE_VERSION)"
}

fm_test_run test_hook_delivers_a_request_to_a_resumed_claude_session
