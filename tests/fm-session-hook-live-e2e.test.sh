#!/usr/bin/env bash
# Opt-in credentialed live guard for the plain-session hook (bin/fm-session.sh).
# Proves against the real installed Claude Code: a headless session registers
# itself with fm-session, another plain session sends it a request with fm-ask,
# the UserPromptSubmit hook installed by bin/fm-install-agent-tools.sh shows the
# request to the resumed session on its next turn, the agent answers it, and
# `fm-ask status` shows the answer. The hook payload and context field are
# vendor protocol, so this is the check that fails naming the Claude version
# when a release changes them. A second case proves the tab-label path: in a
# Herdr tab (a stub client stands in for Herdr, so no real tab is queried) a
# session nobody registered is named by the hook from the tab label, and the
# name follows a rename. A third case proves the wake: a registered session that
# is idle starts a turn by itself when fm-ask leaves it a request (the Stop hook
# with asyncRewake, nothing typed anywhere), answers it, and the sending session,
# also idle, is woken by the answer. Spends a few Haiku turns; opt-in.
# Everything lives in a temporary lab outside every Firstmate home; Claude keeps
# its existing managed authentication, and no live fleet session is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_SESSION_LIVE_E2E claude jq

ROOT_BIN="$ROOT/bin"
LAB=$(fm_test_tmproot fm-session-live)
CLAUDE_VERSION=$(claude --version 2>/dev/null || printf unknown)
mkdir -p "$LAB/recv" "$LAB/send" "$LAB/home" "$LAB/root/state/inbox" "$LAB/tab" "$LAB/stub"
# A stand-in for `herdr tab get <tab-id>` that reads the label from a file.
cat > "$LAB/stub/herdr" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "tab get" ] || exit 2
[ -f "$STUB_LABEL_FILE" ] || exit 1
printf '{"id":"cli:tab:get","result":{"tab":{"agent_status":"idle","focused":false,"label":"%s","number":1,"pane_count":1,"tab_id":"%s","workspace_id":"w1"},"type":"tab_info"}}\n' \
  "$(cat "$STUB_LABEL_FILE")" "$3"
STUB
chmod +x "$LAB/stub/herdr"
# fm-ask resolves its home by walking up from the working directory first, so
# stay in the lab: from inside a checkout that sits under a real home it would
# write its sender ledger there.
cd "$LAB/send" || fail "cannot enter the lab"

lab_env() {
  env -u FM_HOME -u FM_TASK_ID -u FM_TASK_INBOX -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID \
    -u CLAUDE_CODE_MESSAGING_SOCKET -u CLAUDE_CODE_MESSAGING_TOKEN -u CLAUDE_CODE_CHILD_SESSION \
    -u CLAUDE_CODE_SESSION_ATTENDED -u FM_SESSION_NAME -u FM_SESSION_ID \
    -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_BIN_PATH \
    -u HERDR_WORKSPACE_ID \
    PATH="$LAB/bin:$PATH" FM_SESSIONS_DIR="$LAB/registry" FM_MAIN_HOME="$LAB/root" FM_ASK_HOME="$LAB/root" "$@"
}

claude_turn() {  # <dir> <prompt> [--resume <id>]  -> prints the JSON result
  local dir=$1 prompt=$2
  shift 2
  (cd "$dir" && lab_env claude -p "$prompt" "$@" --model haiku --settings "$LAB/settings.json" \
    --setting-sources project --allowedTools "Bash(fm-session:*)" "Bash(fm-ask:*)" --output-format json 2>&1)
}

install_tools() {
  HOME="$LAB/home" FM_INSTALL_BIN="$LAB/bin" FM_INSTALL_CLAUDE_SKILLS="$LAB/skills" \
    FM_INSTALL_CLAUDE_SETTINGS="$LAB/settings.json" FM_INSTALL_PROFILE="$LAB/profile" \
    "$ROOT_BIN/fm-install-agent-tools.sh" >/dev/null || fail "installer failed (claude $CLAUDE_VERSION)"
}

test_hook_delivers_a_request_to_a_resumed_claude_session() {
  local out session_id status reply
  install_tools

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

test_hook_names_a_tab_session_by_its_label_and_follows_a_rename() {
  local out session_id status
  install_tools
  printf '%s' live-tab > "$LAB/label"
  out=$(cd "$LAB/tab" && lab_env HERDR_ENV=1 HERDR_TAB_ID=w1:t1 HERDR_BIN_PATH="$LAB/stub/herdr" STUB_LABEL_FILE="$LAB/label" \
    claude -p "Answer with the single word: ok" --model haiku --settings "$LAB/settings.json" \
    --setting-sources project --output-format json 2>&1)
  session_id=$(printf '%s' "$out" | jq -r '.session_id // empty')
  [ -n "$session_id" ] || fail "claude $CLAUDE_VERSION returned no session id: $out"
  assert_equals live-tab "$(cat "$LAB/registry/.by-session/$session_id" 2>/dev/null)" \
    "the UserPromptSubmit hook must name an unregistered tab session by its label (claude $CLAUDE_VERSION): $out"
  assert_contains "$(cat "$LAB/registry/live-tab.meta")" "name_source=label" "the name must be recorded as label-derived"

  printf '%s' live-tab-renamed > "$LAB/label"
  out=$(cd "$LAB/tab" && lab_env HERDR_ENV=1 HERDR_TAB_ID=w1:t1 HERDR_BIN_PATH="$LAB/stub/herdr" STUB_LABEL_FILE="$LAB/label" \
    claude -p "Answer with the single word: ok" --resume "$session_id" --model haiku --settings "$LAB/settings.json" \
    --setting-sources project --output-format json 2>&1)
  assert_equals live-tab-renamed "$(cat "$LAB/registry/.by-session/$session_id" 2>/dev/null)" \
    "the hook must move the name when the tab is renamed (claude $CLAUDE_VERSION): $out"
  assert_absent "$LAB/registry/live-tab.meta" "the old label-derived name must be released"

  lab_env CLAUDE_CODE_SESSION_ID=plain-sender "$ROOT_BIN/fm-ask.sh" live-tab-renamed --request-id live-2 -- \
    'What is the capital of Italy? Answer in one word.' >/dev/null 2>&1
  out=$(cd "$LAB/tab" && lab_env HERDR_ENV=1 HERDR_TAB_ID=w1:t1 HERDR_BIN_PATH="$LAB/stub/herdr" STUB_LABEL_FILE="$LAB/label" \
    claude -p "Anything new for you? Do what is needed, then say what you did in one short sentence." --resume "$session_id" \
    --model haiku --settings "$LAB/settings.json" --setting-sources project \
    --allowedTools "Bash(fm-session:*)" "Bash(fm-ask:*)" --output-format json 2>&1)
  assert_present "$LAB/registry/live-tab-renamed.replies/live-2" \
    "a request sent to the label-derived name must reach the session and be answered (claude $CLAUDE_VERSION): $out"
  status=$(lab_env CLAUDE_CODE_SESSION_ID=plain-sender "$ROOT_BIN/fm-ask.sh" status live-2 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | jq -r .outcome)" "fm-ask status must report the reply"
  pass "a Claude session in a Herdr tab is named by its label, follows a rename and receives requests (claude $CLAUDE_VERSION)"
}

wait_for() {  # <seconds> <command...>  -> 0 when the command succeeds within the time
  local seconds=$1 n=0
  shift
  while ! "$@" 2>/dev/null; do
    [ "$n" -lt "$seconds" ] || return 1
    sleep 1
    n=$((n + 1))
  done
}

file_exists() { [ -f "$1" ]; }
waiter_armed() { [ -f "$LAB/registry/live-wake.meta" ] && compgen -G "$LAB/registry/.wake/*.pid" >/dev/null; }

# A headless session that stays alive while its Stop hook waits in the
# background (the hook skips headless sessions unless FM_SESSION_WAKE_HEADLESS
# is set, so the other cases end with their turn); it ends by itself when the
# waiter reaches its (shortened) limit.
claude_background() {  # <dir> <prompt> <output-file>
  (cd "$1" && lab_env FM_SESSION_WAKE_HEADLESS=1 FM_SESSION_WAKE_POLL_SECONDS=1 FM_SESSION_WAKE_MAX_SECONDS=75 \
    claude -p "$2" --model haiku --settings "$LAB/settings.json" --setting-sources project \
    --allowedTools "Bash(fm-session:*)" "Bash(fm-ask:*)" "Write" --output-format stream-json --verbose > "$3" 2>&1) &
}

test_idle_sessions_wake_for_a_request_and_for_its_answer() {
  local recv_prompt send_prompt recv_pid send_pid status armed
  install_tools
  mkdir -p "$LAB/send2"
  recv_prompt="Run the shell command 'fm-session register live-wake' and reply with the single word: registered. After that, whenever a message tells you a peer request woke you, answer it with the exact fm-session reply command that message names, then reply with the single word: answered. Use no other tool and do nothing else."
  claude_background "$LAB/recv" "$recv_prompt" "$LAB/recv.out"
  recv_pid=$!
  wait_for 150 waiter_armed || fail "the receiving session never registered and armed its waiter (claude $CLAUDE_VERSION): registry=$(find "$LAB/registry" | tr '\n' ' ') out=$(grep -o '"type":"result"[^}]*"result":"[^"]*"' "$LAB/recv.out" | tail -c 400)"
  # Nobody types into the receiver from here on: it is idle at its prompt.
  send_prompt="Run exactly this shell command once, without --wait: fm-ask live-wake --request-id live-w1 -- 'What is the capital of France? Answer in one word.'  Then reply with the single word: sent. After that, whenever a message tells you a session answered, use the Write tool to create the file $LAB/sender-got.txt containing just the answer word, then reply with the single word: noted. Use no other tool."
  claude_background "$LAB/send2" "$send_prompt" "$LAB/send.out"
  send_pid=$!
  wait_for 150 file_exists "$LAB/registry/live-wake.replies/live-w1" ||
    fail "the idle receiver was not woken by the request and did not answer it (claude $CLAUDE_VERSION): $(tail -c 600 "$LAB/recv.out")"
  wait_for 150 file_exists "$LAB/sender-got.txt" ||
    fail "the idle sender was not woken by the answer (claude $CLAUDE_VERSION): $(tail -c 600 "$LAB/send.out")"
  assert_contains "$(tr '[:upper:]' '[:lower:]' < "$LAB/sender-got.txt")" "paris" "the sender must learn the answer it was woken with"
  status=$(lab_env CLAUDE_CODE_SESSION_ID=plain-sender "$ROOT_BIN/fm-ask.sh" status live-w1 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | jq -r .outcome)" "fm-ask status must report the reply"
  wait "$recv_pid" "$send_pid" 2>/dev/null
  armed=$(find "$LAB/registry/.wake" -name '*.pid' 2>/dev/null | wc -l | tr -d ' ')
  assert_equals 0 "$armed" "no waiter claim may outlive the sessions"
  pass "an idle Claude session is woken by an fm-ask request and its idle sender by the answer, with nobody typing (claude $CLAUDE_VERSION)"
}

fm_test_run \
  test_hook_delivers_a_request_to_a_resumed_claude_session \
  test_hook_names_a_tab_session_by_its_label_and_follows_a_rename \
  test_idle_sessions_wake_for_a_request_and_for_its_answer
