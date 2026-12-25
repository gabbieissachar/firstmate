#!/usr/bin/env bash
# fm-who/fm-ask behavior tests: role identity, peer routing, replay, queueing,
# acknowledgement, and reply return paths.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "$(type -t fm_test_tmproot 2>/dev/null || true)" != function ]; then
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  FALLBACK_TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-who-ask.XXXXXX")
  trap ':' EXIT
  fm_test_tmproot() { printf '%s\n' "$FALLBACK_TMP_ROOT"; }
  pass() { printf 'ok - %s\n' "$1"; }
  fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
  assert_equals() { [ "$1" = "$2" ] || fail "$3 (expected '$1', got '$2')"; }
  assert_contains() { case "$1" in *"$2"*) ;; *) fail "$3" ;; esac; }
  assert_grep() { grep -q -- "$1" "$2" || fail "$3"; }
  assert_present() { [ -e "$1" ] || fail "$2"; }
  expect_code() { [ "$1" = "$2" ] || fail "$3 (expected $1, got $2)"; }
  fm_test_run() {
    local name
    printf '1..%s\n' "$#"
    for name in "$@"; do "$name"; done
    printf 'FM_TEST_COMPLETE\n'
  }
fi

ROOT_BIN="$ROOT/bin"
TMP_ROOT=$(fm_test_tmproot fm-who-ask)
# Keep these fixture lookups independent of the checkout's optional
# .fm-secondmate-parent marker.
cd "$TMP_ROOT"
FLEET_SEQ=0
FLEET_DIR=$TMP_ROOT

make_home() {
  local home="$FLEET_DIR/$1"
  mkdir -p "$home/state/inbox" "$home/data" "$home/config"
  (cd "$home" && pwd -P)
}

json_get() {
  python3 -c 'import json,sys
value=json.load(sys.stdin)
for key in sys.argv[1:]:
    value=value[int(key)] if isinstance(value,list) else value[key]
print(value)' "$@"
}

setup_fleet() {
  unset FM_MAIN_HOME
  FLEET_SEQ=$((FLEET_SEQ + 1))
  FLEET_DIR="$TMP_ROOT/fleet-$FLEET_SEQ"
  ROOT_HOME=$(make_home root)
  A_HOME=$(make_home leader-a)
  B_HOME=$(make_home leader-b)
  mkdir -p "$A_HOME/task-worktree" "$B_HOME/task-worktree"
  printf 'kind=secondmate\nhome=%s\nleader_label=leader-a\n' "$A_HOME" > "$ROOT_HOME/state/mate-a.meta"
  printf 'kind=secondmate\nhome=%s\nleader_label=leader-b\n' "$B_HOME" > "$ROOT_HOME/state/mate-b.meta"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$A_HOME/.fm-secondmate-parent"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$B_HOME/.fm-secondmate-parent"
  printf 'mate-a\n' > "$A_HOME/.fm-secondmate-home"
  printf 'mate-b\n' > "$B_HOME/.fm-secondmate-home"
  printf 'kind=ship\nwindow=none\nhome=%s\n' "$A_HOME/task-worktree" > "$A_HOME/state/task-a.meta"
  printf 'kind=ship\nwindow=none\nhome=%s\n' "$B_HOME/task-worktree" > "$B_HOME/state/task-b.meta"
}

test_who_resolves_roles_and_near_miss() {
  setup_fleet
  out=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-who.sh" --json big-boss 2>/dev/null)
  assert_equals leader "$(printf '%s' "$out" | json_get kind)" "big-boss resolves as a leader"
  assert_equals "$ROOT_HOME" "$(printf '%s' "$out" | json_get home)" "big-boss resolves to the main home"
  out=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-who.sh" --json leader-a 2>/dev/null)
  assert_equals leader "$(printf '%s' "$out" | json_get kind)" "leader-a resolves as a leader"
  assert_equals "$A_HOME" "$(printf '%s' "$out" | json_get home)" "leader-a resolves to its home"
  out=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-who.sh" --json fm-task-a 2>/dev/null)
  assert_equals child "$(printf '%s' "$out" | json_get kind)" "fm-task-a resolves as a child"
  assert_equals "$A_HOME" "$(printf '%s' "$out" | json_get home)" "child lookup reports the owning Firstmate home"
  assert_equals leader-a "$(printf '%s' "$out" | json_get leader)" "child identity carries its leader"
  assert_equals False "$(printf '%s' "$out" | json_get can_receive)" "child readiness follows its own endpoint"
  set +e
  unknown=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-who.sh" --json leader_a 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "an unknown role exits one"
  assert_contains "$unknown" "near match: leader-a" "unknown role suggests the hyphenated label"
  pass "fm-who resolves primary, leader, child, and near-miss roles"
}

test_who_refuses_duplicate_labels() {
  setup_fleet
  printf 'kind=secondmate\nhome=%s\nleader_label=leader-a\n' "$B_HOME" > "$ROOT_HOME/state/mate-duplicate.meta"
  set +e
  out=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-who.sh" --json leader-a 2>&1)
  rc=$?
  set -e
  expect_code 2 "$rc" "duplicate leader labels exit two"
  assert_contains "$out" "ambiguous" "duplicate labels are reported as ambiguous"
  assert_contains "$out" "$A_HOME" "ambiguity lists the first candidate home"
  assert_contains "$out" "$B_HOME" "ambiguity lists the second candidate home"
  pass "fm-who refuses duplicate leader labels and lists every candidate"
}

test_leader_request_reply_and_replay() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  set +e
  out=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" leader-a --request-id leader-1 --json -- 'please answer' 2>/dev/null)
  rc=$?
  set -e
  expect_code 0 "$rc" "a request to a leader that cannot be proven closed is recorded"
  note=$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' -print -quit)
  note_id=$(basename "$note" .note)
  assert_grep 'from_kind=leader' "$note" "leader request records the sender kind"
  assert_grep 'from_ref=big-boss' "$note" "leader request records the sender role"
  assert_grep "reply_home=$ROOT_HOME" "$note" "leader request records the return home"
  set +e
  replay=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" leader-a --request-id leader-1 --json -- 'please answer' 2>/dev/null)
  replay_rc=$?
  set -e
  expect_code 0 "$replay_rc" "a recorded request replay keeps a successful result"
  assert_contains "$replay" '"request_id":"leader-1"' "replay retains the request id"
  assert_equals 1 "$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "replay creates one leader note"
  FM_HOME="$A_HOME" FM_STATE_OVERRIDE="$A_HOME/state" "$ROOT_BIN/fm-inbox.sh" reply "$note_id" 'answer returned'
  status=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" status leader-1 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" "status reports a leader reply"
  assert_equals 'answer returned' "$(printf '%s' "$status" | json_get reply)" "status returns the reply body"
  assert_equals 1 "$(find "$ROOT_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the reply returns to the sender home"
  pass "leader requests queue durably, replay once, and return replies"
}

test_child_routing_and_both_leader_copies() {
  setup_fleet
  set +e
  out=$(FM_HOME="$A_HOME/task-worktree" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" fm-task-b \
    --request-id child-1 --json -- 'child request' 2>/dev/null)
  rc=$?
  set -e
  expect_code 0 "$rc" "a child request to another unavailable child is recorded"
  target_record=$(find "$B_HOME/state/task-b.inbox" -maxdepth 1 -name '*.msg' -print -quit)
  assert_present "$target_record" "the target child receives a direct task record"
  assert_grep 'fm-ask request-id=child-1' "$target_record" "the direct child record carries the request id"
  assert_equals 1 "$(find "$B_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the target leader receives a copy"
  assert_equals 1 "$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "the sender leader receives a copy"
  pass "child-to-child requests reach the child and both leaders"
}

test_failed_peer_ring_still_records_successfully() {
  local fakebin out rc
  setup_fleet
  fakebin="$TMP_ROOT/ring-fail/bin"
  mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-windows)
    printf '%s\n' 'win'
    ;;
  display-message)
    case "$*" in
      *pane_current_command*) printf '%s\n' 'claude' ;;
      *pane_tty*) ;;
      *) ;;
    esac
    ;;
  capture-pane)
    ;;
  send-keys)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/tmux"
  printf 'kind=ship\nwindow=ring-session:win\nbackend=tmux\nhome=%s\n' "$B_HOME/task-worktree" > "$B_HOME/state/task-b.meta"
  set +e
  out=$(PATH="$fakebin:$PATH" FM_HOME="$A_HOME/task-worktree" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" fm-task-b \
    --request-id ring-fail --json -- 'ring this peer' 2>&1)
  rc=$?
  set -e
  expect_code 0 "$rc" "a failed peer ring still exits successfully after recording"
  assert_contains "$out" '"outcome":"recorded"' "a failed peer ring reports recorded"
  assert_contains "$out" '"ring_status":"failed"' "a failed peer ring is visible in status"
  assert_present "$B_HOME/state/task-b.inbox/001.msg" "a failed peer ring leaves the durable child record"
  pass "a failed peer ring records the request and keeps fm-ask successful"
}

test_leader_to_child_and_child_to_leader() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  set +e
  FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" fm-task-b \
    --request-id leader-child --json -- 'leader to child' >/dev/null 2>/dev/null
  rc=$?
  set -e
  expect_code 0 "$rc" "leader-to-child requests are recorded when unavailable"
  assert_equals 1 "$(find "$B_HOME/state/task-b.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" "leader-to-child writes the direct child record"
  assert_equals 1 "$(find "$B_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "leader-to-child writes the leader copy"
  leader_copy=$(find "$B_HOME/state/inbox" -maxdepth 1 -name '*.note' -print -quit)
  leader_copy_id=$(basename "$leader_copy" .note)
  assert_grep "reply_home=$ROOT_HOME" "$leader_copy" "leader copy records the return home"
  FM_HOME="$B_HOME" FM_STATE_OVERRIDE="$B_HOME/state" "$ROOT_BIN/fm-inbox.sh" \
    reply "$leader_copy_id" 'child answer' >/dev/null
  status=$(FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" status leader-child --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" "a leader copy can return a child reply"
  assert_equals 'child answer' "$(printf '%s' "$status" | json_get reply)" "child reply text returns to the sender"
  set +e
  FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" leader-b \
    --request-id child-leader --json -- 'child to leader' >/dev/null 2>/dev/null
  rc=$?
  set -e
  expect_code 0 "$rc" "child-to-leader requests are recorded when unavailable"
  assert_equals 2 "$(find "$B_HOME/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" "child-to-leader writes one leader note"
  pass "leader-to-child and child-to-leader routes use the owning home"
}

test_secondmate_sender_uses_leader_label() {
  setup_fleet
  set +e
  out=$(FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" big-boss \
    --request-id secondmate-sender --json -- 'secondmate sender identity' 2>/dev/null)
  rc=$?
  set -e
  expect_code 0 "$rc" "a primary request from a secondmate is recorded"
  note=$(find "$ROOT_HOME/state/inbox" -maxdepth 1 -name '*.note' -print -quit)
  assert_grep 'from_kind=leader' "$note" "a secondmate request records a leader sender kind"
  assert_grep 'from_ref=leader-a' "$note" "a secondmate request records its leader label"
  pass "secondmate senders use their durable leader label"
}

test_unavailable_child_can_be_handled_after_start() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  set +e
  FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" fm-task-b \
    --request-id deferred-1 --json -- 'handle later' >/dev/null 2>/dev/null
  rc=$?
  set -e
  expect_code 0 "$rc" "an unavailable child request is recorded"
  record=$(find "$B_HOME/state/task-b.inbox" -maxdepth 1 -name '*.msg' -print -quit)
  mkdir -p "$B_HOME/state/task-b.inbox/handled"
  mv "$record" "$B_HOME/state/task-b.inbox/handled/"
  status=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" status deferred-1 --json 2>/dev/null)
  assert_equals acknowledged "$(printf '%s' "$status" | json_get outcome)" "status sees the later acknowledgement"
  assert_equals handled "$(printf '%s' "$status" | json_get state)" "and the record reads handled"
  FM_HOME="$ROOT_HOME" FM_STATE_OVERRIDE="$ROOT_HOME/state" "$ROOT_BIN/fm-inbox.sh" note \
    'Peer reply to request deferred-1: done' >/dev/null || fail "the worker's answer lands in the sender's inbox"
  rm -rf "$B_HOME/state/task-b.inbox"
  status=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" status deferred-1 --json 2>/dev/null)
  assert_equals answered "$(printf '%s' "$status" | json_get state)" "an answer outlives the worker's inbox"
  status=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" fm-task-b \
    --request-id deferred-1 --json -- 'handle later' 2>/dev/null)
  assert_equals answered "$(printf '%s' "$status" | json_get state)" "and a repeat of the request says so too"
  pass "queued child work remains durable until the target handles it"
}

test_large_reply_survives_fm_ask_status() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  set +e
  FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" leader-a \
    --request-id large-reply --json -- 'large reply request' >/dev/null 2>/dev/null
  rc=$?
  set -e
  expect_code 0 "$rc" "the large-reply request is recorded"
  note=$(find "$A_HOME/state/inbox" -maxdepth 1 -name '*.note' -print -quit)
  note_id=$(basename "$note" .note)
  large_reply=$(printf '%*s' 8192 '' | tr ' ' r)
  printf '%s' "$large_reply" | FM_HOME="$A_HOME" FM_STATE_OVERRIDE="$A_HOME/state" \
    "$ROOT_BIN/fm-inbox.sh" reply "$note_id" - >/dev/null \
    || fail "a large reply should be recorded"
  status=$(FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-ask.sh" status large-reply --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" \
    "status reports a large reply"
  assert_equals "$large_reply" "$(printf '%s' "$status" | json_get reply)" \
    "status returns the complete large reply without argv truncation"
  pass "fm-ask status reads large receipts and replies through files and stdin"
}

# A leader that Herdr resumed after a reboot runs under its recorded session
# while state/.lock still names the pre-reboot pid and no watcher runs: fm-who
# must report it open but not listening, and fm-ask must say so and name the
# tab, instead of a bare "recorded" a sender reads as "not running".
test_leader_presence_and_notice() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local fake cfg dead sid who out status
  fake="$FLEET_DIR/fakecli"
  cfg="$FLEET_DIR/claude-config"
  mkdir -p "$fake" "$cfg"
  cat > "$fake/claude" <<'EOF'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
cat "${CLAUDE_CONFIG_DIR:?}/agents.json"
EOF
  chmod +x "$fake/claude"
  ( exit 0 ) &
  dead=$!
  wait "$dead"
  sid=1b2c3d4e-0000-4000-8000-0000000000aa
  printf '%s\n' "$dead" > "$A_HOME/state/.lock"
  printf '%s\n' "$sid" > "$A_HOME/state/.lock-session"
  # Claude Code's own shape: camelCase sessionId.
  printf '[{"pid":4242,"sessionId":"%s","kind":"interactive","status":"idle","name":"leader a"}]\n' "$sid" > "$cfg/agents.json"
  who=$(PATH="$fake:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$cfg" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-who.sh" --json leader-a 2>/dev/null)
  assert_equals open-not-listening "$(printf '%s' "$who" | json_get presence)" \
    "a running leader under a stale lock is open but not listening"
  assert_equals 4242 "$(printf '%s' "$who" | json_get process pid)" "presence names the running process"
  assert_equals "leader a" "$(printf '%s' "$who" | json_get session_name)" "a camelCase sessionId matches the recorded session"
  assert_equals False "$(printf '%s' "$who" | json_get can_receive)" "can_receive still says nothing will start its turn"
  out=$(PATH="$fake:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$cfg" FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-ask.sh" leader-a --request-id presence-1 -- 'please read' 2>&1)
  assert_contains "$out" "leader-a is open (Claude pid 4242, idle)" "fm-ask names the open leader"
  assert_contains "$out" "type anything in the leader-a tab" "fm-ask says how to start its turn"
  assert_contains "$out" "saved presence-1 target=leader-a" "the request is still saved"
  printf '[]\n' > "$cfg/agents.json"
  who=$(PATH="$fake:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$cfg" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-who.sh" --json leader-a 2>/dev/null)
  assert_equals not-running "$(printf '%s' "$who" | json_get presence)" \
    "no process holding the recorded session means not running"
  mkdir -p "$cfg-unreadable"
  who=$(PATH="$fake:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$cfg:$cfg-unreadable" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-who.sh" --json leader-a 2>/dev/null)
  assert_equals unknown "$(printf '%s' "$who" | json_get presence)" \
    "a config dir that could not be listed never reads as not running"
  status=$(PATH="$fake:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$cfg" FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-ask.sh" status presence-1 --json 2>/dev/null)
  assert_equals unread "$(printf '%s' "$status" | json_get outcome)" "the request is still unread"
  assert_contains "$(printf '%s' "$status" | json_get notice)" "leader-a is not running" \
    "status explains why the request is unread"
  pass "fm-who and fm-ask tell an open-but-unsupervised leader from a stopped one"
}

# A session whose harness session id is not the one recorded beside a home's
# lock is not that home's leader, even with the home's FM_HOME.
test_sender_outside_lock_session_is_not_the_leader() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX FM_SESSION_NAME FM_SESSION_ID
  local note
  printf 'aaaa-leader-session\n' > "$A_HOME/state/.lock-session"
  CLAUDE_CODE_SESSION_ID=bbbb-other-session FM_SESSIONS_DIR="$FLEET_DIR/sessions" FM_HOME="$A_HOME" \
    FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" leader-b --request-id ident-1 -- 'from a tab in home a' \
    >/dev/null 2>&1 || fail "a request from a non-leader session is recorded"
  note=$(grep -l 'request_id=ident-1' "$B_HOME"/state/inbox/*.note)
  assert_grep 'from_ref=session-bbbb-other-session' "$note" "a non-leader session sends as itself"
  CLAUDE_CODE_SESSION_ID=aaaa-leader-session FM_SESSIONS_DIR="$FLEET_DIR/sessions" FM_HOME="$A_HOME" \
    FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" leader-b --request-id ident-2 -- 'from the leader' \
    >/dev/null 2>&1 || fail "a request from the leader session is recorded"
  note=$(grep -l 'request_id=ident-2' "$B_HOME"/state/inbox/*.note)
  assert_grep 'from_ref=leader-a' "$note" "the lock's own session still sends as the leader"
  pass "only the session recorded beside a home's lock speaks as that home's leader"
}

# A leader whose lock is held by a live process named claude, for the cases that
# turn on whether anything would start its turn. The fixture is a heartbeat, one
# task to watch, and Claude's own listing; the Stop hook's claim is added by hand.
LIVE_PIDS=''
stop_live_processes() {
  local pid
  for pid in $LIVE_PIDS; do kill "$pid" 2>/dev/null || true; done
}
trap 'stop_live_processes; fm_test_cleanup' EXIT

# claude_world: the stand-in Claude CLI and process for the current fleet.
claude_world() {
  FAKE="$FLEET_DIR/fakecli"
  CFG="$FLEET_DIR/claude-config"
  mkdir -p "$FAKE" "$CFG" "$FLEET_DIR/harness"
  cat > "$FAKE/claude" <<'EOF'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
cat "${CLAUDE_CONFIG_DIR:?}/agents.json"
EOF
  chmod +x "$FAKE/claude"
  ln -s "$(command -v bash)" "$FLEET_DIR/harness/claude"
  mkfifo "$FLEET_DIR/hold"
  printf '[]\n' > "$CFG/agents.json"
}

# start_claude: LEAD_PID holds nothing and starts no child; it waits on a pipe.
start_claude() {
  # shellcheck disable=SC2016 # the stand-in shell expands "$1"
  "$FLEET_DIR/harness/claude" -c 'read -r -t 90 _ <> "$1"' _ "$FLEET_DIR/hold" >/dev/null 2>&1 &
  LEAD_PID=$!
  LIVE_PIDS="$LIVE_PIDS $LEAD_PID"
}

dead_pid() {
  ( exit 0 ) &
  local pid=$!
  wait "$pid"
  printf '%s' "$pid"
}

fleet_who() { # <role>
  PATH="$FAKE:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$CFG" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-who.sh" --json "$1" 2>/dev/null
}

fleet_ask() { # <sender-home> <fm-ask args...>
  local home=$1
  shift
  env -u CLAUDE_CODE_SESSION_ID PATH="$FAKE:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$CFG" \
    FM_HOME="$home" FM_MAIN_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" "$@"
}

notes_in() { # <home>
  find "$1/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' '
}

test_leader_is_listening_only_when_something_would_start_its_turn() {
  command -v jq >/dev/null 2>&1 || { pass "leader presence skipped: jq not found"; return 0; }
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local sid who out identity
  claude_world
  start_claude
  sid=1b2c3d4e-0000-4000-8000-0000000000bb
  printf '%s\n' "$LEAD_PID" > "$A_HOME/state/.lock"
  printf '%s\n' "$sid" > "$A_HOME/state/.lock-session"
  : > "$A_HOME/state/.last-watcher-beat"
  printf '[{"pid":%s,"sessionId":"%s","kind":"interactive","status":"idle","name":"a"}]\n' "$LEAD_PID" "$sid" > "$CFG/agents.json"

  who=$(fleet_who leader-a)
  assert_equals True "$(printf '%s' "$who" | json_get can_receive)" "the lock is held and the heartbeat fresh"
  assert_equals off "$(printf '%s' "$who" | json_get loop state)" "no Stop hook is waiting"
  assert_equals open-not-listening "$(printf '%s' "$who" | json_get presence)" \
    "a fresh heartbeat alone does not make a leader listening"
  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id deaf-1 -- 'please read' 2>&1)
  assert_contains "$out" "its supervision is off" "the sender is told nothing will start its turn"
  assert_contains "$out" "saved deaf-1 target=leader-a" "and that the request is only saved"
  assert_not_contains "$out" "delivered" "nothing showed it to the agent"

  printf '[{"pid":%s,"sessionId":"%s","kind":"interactive","status":"busy","name":"a"}]\n' "$LEAD_PID" "$sid" > "$CFG/agents.json"
  who=$(fleet_who leader-a)
  assert_equals mid-turn "$(printf '%s' "$who" | json_get loop state)" "a busy leader arms its loop when the turn ends"
  assert_equals listening "$(printf '%s' "$who" | json_get presence)" "a busy leader stays listening"

  printf '[{"pid":%s,"sessionId":"%s","kind":"interactive","status":"idle","name":"a"}]\n' "$LEAD_PID" "$sid" > "$CFG/agents.json"
  identity=$(FM_HOME="$A_HOME" FM_STATE_OVERRIDE="$A_HOME/state" \
    bash -c '. "$1/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT_BIN" "$LEAD_PID")
  printf 'epoch=1 owner_pid=%s outcome=arming session_pid=%s owner_session_id=%s claude_session=%s\n%s\n\n' \
    "$LEAD_PID" "$LEAD_PID" "$sid" "$sid" "$identity" > "$A_HOME/state/.claude-autoarm-epoch"
  who=$(fleet_who leader-a)
  assert_equals on "$(printf '%s' "$who" | json_get loop state)" "a waiting Stop hook is a live loop"
  assert_equals listening "$(printf '%s' "$who" | json_get presence)" "with it the leader is listening"
  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id claimed-1 -- 'please read' 2>&1)
  assert_contains "$out" "leader-a is listening and will be shown this" "the sender is told so"
  assert_contains "$out" "saved claimed-1 target=leader-a" "the request is saved until it is shown"
  pass "a leader reads listening only when something would start its turn"
}

test_closed_leader_is_refused_unless_kept() {
  command -v jq >/dev/null 2>&1 || { pass "closed-leader refusal skipped: jq not found"; return 0; }
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local who out err rc ledger
  claude_world
  printf '%s\n' "$(dead_pid)" > "$A_HOME/state/.lock"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000aa > "$A_HOME/state/.lock-session"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000bb > "$B_HOME/state/.lock-session"
  printf '[{"pid":4343,"sessionId":"1b2c3d4e-0000-4000-8000-0000000000bb","kind":"interactive","status":"idle","name":"b"}]\n' > "$CFG/agents.json"
  ledger="$ROOT_HOME/state/fm-ask/closed-1.meta"
  err="$FLEET_DIR/refusal.err"

  who=$(fleet_who leader-a)
  assert_equals not-running "$(printf '%s' "$who" | json_get presence)" "no process holds the recorded session"
  assert_equals "['leader-b']" "$(printf '%s' "$who" | json_get open_leaders)" "the open leader is listed"

  set +e
  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id closed-1 -- 'hi' 2>"$err")
  rc=$?
  set -e
  expect_code 4 "$rc" "a request to a closed leader is refused"
  assert_equals '' "$out" "a refusal prints nothing on stdout"
  assert_grep 'refused: leader-a is closed (no process holds its session). Nothing was saved. Open now: leader-b. Send it to one of them, or repeat with --keep to leave it for when leader-a opens.' \
    "$err" "the refusal names the open leader and the way out"
  set +e
  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id closed-1 --json -- 'hi' 2>/dev/null)
  rc=$?
  set -e
  expect_code 4 "$rc" "the refusal keeps its exit code with --json"
  assert_equals refused "$(printf '%s' "$out" | json_get outcome)" "the outcome says refused"
  assert_equals None "$(printf '%s' "$out" | json_get state)" "a refused request has no state"
  assert_equals "['leader-b']" "$(printf '%s' "$out" | json_get open_leaders)" "the open leader is in the JSON"
  assert_equals leader-a "$(printf '%s' "$out" | json_get target role)" "so is the target"
  assert_equals 0 "$(notes_in "$A_HOME")" "a refusal writes no note"
  assert_absent "$ledger" "and no ledger"

  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id closed-1 --keep -- 'hi' 2>&1) \
    || fail "--keep saves a request for a closed leader: $out"
  assert_contains "$out" "saved closed-1 target=leader-a" "the same request id works with --keep"
  assert_contains "$out" "will be read when leader-a opens" "the sender is told when it will be read"
  assert_equals 1 "$(notes_in "$A_HOME")" "one note is saved"
  assert_grep 'kept=1' "$ledger" "the ledger says it was kept"
  out=$(fleet_ask "$ROOT_HOME" leader-a --request-id closed-1 -- 'hi' 2>/dev/null) \
    || fail "a saved request replays without --keep"
  assert_equals 'replay closed-1' "$out" "the replay is not refused"

  set +e
  out=$(fleet_ask "$B_HOME" leader-a --request-id self-1 -- 'hi' 2>&1)
  rc=$?
  set -e
  expect_code 4 "$rc" "the only open leader is refused too"
  assert_contains "$out" "No other leader is open." "the sender is never suggested to itself"
  assert_not_contains "$out" "Open now" "so no leader is offered"

  fleet_ask "$ROOT_HOME" leader-b --request-id open-1 --keep -- 'hi' >/dev/null 2>&1 \
    || fail "--keep does not change a request to an open leader"
  assert_no_grep 'kept=' "$ROOT_HOME/state/fm-ask/open-1.meta" "an open target is not marked kept"

  fleet_ask "$ROOT_HOME" fm-task-a --request-id worker-1 -- 'hi' >/dev/null 2>&1 \
    || fail "a closed leader's worker is not refused"
  assert_equals 2 "$(notes_in "$A_HOME")" "and the closed leader still gets its copy"
  pass "a closed leader is refused with the open leaders named, and --keep saves the request"
}

# The listing is one line per Claude config dir, and a lookup that stops at the
# first line must not lose it because a large line follows.
test_an_open_leader_is_found_ahead_of_a_large_listing() {
  command -v jq >/dev/null 2>&1 || { pass "large listing skipped: jq not found"; return 0; }
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local who
  claude_world
  printf '%s\n' "$(dead_pid)" > "$A_HOME/state/.lock"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000aa > "$A_HOME/state/.lock-session"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000bb > "$B_HOME/state/.lock-session"
  printf '[{"pid":4343,"sessionId":"1b2c3d4e-0000-4000-8000-0000000000bb","kind":"interactive","status":"idle","name":"b"}]\n' > "$CFG/agents.json"
  mkdir -p "$FLEET_DIR/claude-config-2"
  python3 -c 'import json
print(json.dumps([{"pid": 10000 + n, "sessionId": "filler-%040d" % n, "status": "idle"} for n in range(9000)]))' \
    > "$FLEET_DIR/claude-config-2/agents.json"
  who=$(PATH="$FAKE:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$CFG:$FLEET_DIR/claude-config-2" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-who.sh" --json leader-a 2>/dev/null)
  assert_equals "['leader-b']" "$(printf '%s' "$who" | json_get open_leaders)" "the open leader on the first line is listed"
  pass "an open leader is found however large the rest of the listing is"
}

# A leader on another harness is not in Claude's listing: it is open when the
# process holding its lock is alive.
test_an_open_leader_on_another_harness_is_listed() {
  command -v jq >/dev/null 2>&1 || { pass "other-harness leader skipped: jq not found"; return 0; }
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  claude_world
  start_claude
  printf 'harness=codex\n' >> "$ROOT_HOME/state/mate-b.meta"
  printf '%s\n' "$LEAD_PID" > "$B_HOME/state/.lock"
  printf '%s\n' "$(dead_pid)" > "$A_HOME/state/.lock"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000aa > "$A_HOME/state/.lock-session"
  assert_equals "['leader-b']" "$(fleet_who leader-a | json_get open_leaders)" "its live lock holder makes it open"
  printf '%s\n' "$(dead_pid)" > "$B_HOME/state/.lock"
  assert_equals '[]' "$(fleet_who leader-a | json_get open_leaders)" "and a dead one does not"
  pass "a leader on another harness is listed as open by its lock holder"
}

# Both ways a message goes away with its receiver: the leader's note, and a
# worker's inbox. A repeated request says so, as status does.
test_a_repeat_says_the_receiver_was_cleaned_up() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local out id target
  claude_world
  for target in leader-b fm-task-a; do
    id="gone-$target"
    fleet_ask "$ROOT_HOME" "$target" --request-id "$id" -- 'hi' >/dev/null 2>&1 || fail "the request to $target is saved"
    out=$(fleet_ask "$ROOT_HOME" "$target" --request-id "$id" --json -- 'hi' 2>/dev/null)
    assert_equals saved "$(printf '%s' "$out" | json_get state)" "a repeat names the state ($target)"
    assert_equals None "$(printf '%s' "$out" | json_get notice)" "with nothing to add ($target)"
    case "$target" in
      leader-b) rm -f "$B_HOME"/state/inbox/*.note ;;
      *) rm -rf "$A_HOME/state/task-a.inbox" ;;
    esac
    out=$(fleet_ask "$ROOT_HOME" "$target" --request-id "$id" --json -- 'hi' 2>/dev/null) || fail "the repeat succeeds"
    assert_equals recorded "$(printf '%s' "$out" | json_get outcome)" "outcome keeps its word ($target)"
    assert_equals None "$(printf '%s' "$out" | json_get state)" "a gone message has no state ($target)"
    assert_contains "$(printf '%s' "$out" | json_get notice)" "$target was cleaned up" "and the repeat says why ($target)"
    out=$(fleet_ask "$ROOT_HOME" "$target" --request-id "$id" -- 'hi' 2>&1)
    assert_contains "$out" "replay $id" "the text repeat keeps its line ($target)"
    assert_contains "$out" "$target was cleaned up" "and adds the reason ($target)"
    out=$(fleet_ask "$ROOT_HOME" status "$id" 2>/dev/null)
    assert_contains "$out" "gone $id target=$target" "status says gone ($target)"
    assert_contains "$out" "$target was cleaned up" "with the same reason ($target)"
  done
  pass "a repeated request and status both say the receiver was cleaned up"
}

# Ledgers the previous version wrote say delivered and reached.
test_an_older_ledger_is_read_in_the_new_words() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local out ledger target
  claude_world
  for target in leader-b fm-task-a; do
    fleet_ask "$ROOT_HOME" "$target" --request-id "old-$target" -- 'hi' >/dev/null 2>&1 || fail "the request is saved"
    ledger="$ROOT_HOME/state/fm-ask/old-$target.meta"
    grep -vE '^(outcome|ring_status|state)=' "$ledger" > "$ledger.old"
    printf 'outcome=delivered\nring_status=reached\n' >> "$ledger.old"
    mv "$ledger.old" "$ledger"
    out=$(fleet_ask "$ROOT_HOME" "$target" --request-id "old-$target" --json -- 'hi' 2>/dev/null)
    assert_equals recorded "$(printf '%s' "$out" | json_get outcome)" "an older delivered was only recorded ($target)"
    assert_equals saved "$(printf '%s' "$out" | json_get state)" "the state comes from the files ($target)"
    case "$target" in
      leader-b) assert_equals None "$(printf '%s' "$out" | json_get ring_status)" "a leader's reached typed nothing" ;;
      *) assert_equals typed "$(printf '%s' "$out" | json_get ring_status)" "a worker's reached was a typed line" ;;
    esac
  done
  pass "an older ledger is read in the new words"
}

test_reply_reaches_a_sender_that_has_closed() {
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local note_id status
  claude_world
  fleet_ask "$A_HOME" big-boss --request-id back-1 -- 'answer me' >/dev/null 2>&1 \
    || fail "the request is saved"
  note_id=$(basename "$(find "$ROOT_HOME/state/inbox" -maxdepth 1 -name '*.note' -print -quit)" .note)
  printf '%s\n' "$(dead_pid)" > "$A_HOME/state/.lock"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000aa > "$A_HOME/state/.lock-session"
  FM_HOME="$ROOT_HOME" FM_STATE_OVERRIDE="$ROOT_HOME/state" "$ROOT_BIN/fm-inbox.sh" reply "$note_id" 'here it is' >/dev/null \
    || fail "a reply to a closed sender is recorded"
  assert_equals 1 "$(notes_in "$A_HOME")" "the reply lands in the closed sender's inbox"
  status=$(fleet_ask "$A_HOME" status back-1 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" "the sender finds it"
  assert_equals answered "$(printf '%s' "$status" | json_get state)" "and it reads answered"
  pass "a reply still reaches a sender that has since closed"
}

test_a_leader_that_cannot_be_proven_closed_is_saved() {
  command -v jq >/dev/null 2>&1 || { pass "unproven-closed leader skipped: jq not found"; return 0; }
  setup_fleet
  unset FM_TASK_ID FM_TASK_INBOX
  local who out
  claude_world
  printf 'harness=codex\n' >> "$ROOT_HOME/state/mate-b.meta"
  printf '%s\n' "$(dead_pid)" > "$B_HOME/state/.lock"
  printf '%s\n' 1b2c3d4e-0000-4000-8000-0000000000cc > "$B_HOME/state/.lock-session"
  who=$(fleet_who leader-b)
  assert_equals unknown "$(printf '%s' "$who" | json_get presence)" \
    "a leader on another harness with a dead lock is not proven closed"
  out=$(fleet_ask "$ROOT_HOME" leader-b --request-id unproven-1 -- 'hi' 2>&1) \
    || fail "an unproven leader is not refused: $out"
  assert_contains "$out" "could not confirm" "the sender is told it could not be confirmed"
  assert_equals 1 "$(notes_in "$B_HOME")" "the request is saved"
  pass "a leader that cannot be proven closed is saved, not refused"
}

# The text below a record's first `--` line.
body_of() { # <record>
  awk 'body { print; next } $0 == "--" { body=1 }' "$1"
}

# The text a child or session record carries, below its own request header.
request_text_of() { # <record>
  body_of "$1" | awk 'body { print; next } $0 == "--" { body=1 }'
}

only_note() { # <home>
  find "$1/state/inbox" -maxdepth 1 -name '*.note' -print -quit
}

boss_ask() { # <fm-ask args...>
  env -u FM_TASK_ID -u FM_TASK_INBOX -u CLAUDE_CODE_SESSION_ID FM_HOME="$ROOT_HOME" FM_MAIN_HOME="$ROOT_HOME" \
    "$ROOT_BIN/fm-ask.sh" "$@"
}

worker_b() { # <fm-ask args...>: as fm-task-b
  env -u CLAUDE_CODE_SESSION_ID FM_HOME="$B_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-b \
    FM_TASK_INBOX="$B_HOME/state/task-b.inbox" "$ROOT_BIN/fm-ask.sh" "$@"
}

test_a_leader_is_told_whether_an_answer_is_needed() {
  setup_fleet
  local note ledger status rc
  boss_ask leader-a --request-id need-1 --answer -- 'which colour' >/dev/null 2>&1 || fail "saved"
  note=$(only_note "$A_HOME")
  assert_equals "which colour
Answer needed: bin/fm-inbox.sh reply <this note's id> -- \"<text>\", before you acknowledge it." \
    "$(body_of "$note")" "the last line names the command that records the reply"
  ledger="$ROOT_HOME/state/fm-ask/need-1.meta"
  grep -qx 'needs_answer=yes' "$ledger" || fail "the ledger records that an answer is needed"
  grep -q '^sent_at=20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:]*Z$' "$ledger" || fail "and when it was sent"
  status=$(boss_ask status need-1 --json 2>/dev/null)
  assert_equals yes "$(printf '%s' "$status" | json_get needs_answer)" "status carries it"

  setup_fleet
  boss_ask leader-a --request-id need-2 --no-answer -- 'the build is green' >/dev/null 2>&1 || fail "saved"
  assert_equals "the build is green
No answer needed." "$(body_of "$(only_note "$A_HOME")")" "a notice says that no answer is needed"

  setup_fleet
  boss_ask leader-a --request-id need-3 -- 'as before' >/dev/null 2>&1 || fail "saved"
  assert_equals 'as before' "$(body_of "$(only_note "$A_HOME")")" "with neither option the text is untouched"
  grep -qx 'needs_answer=' "$ROOT_HOME/state/fm-ask/need-3.meta" || fail "and nothing is marked"
  status=$(boss_ask status need-3 --json 2>/dev/null)
  assert_equals None "$(printf '%s' "$status" | json_get needs_answer)" "status says so"

  rc=0
  boss_ask leader-a --request-id need-4 --answer --no-answer -- 'x' >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "the two options cannot be combined"
  pass "a leader is told whether an answer is needed, and only when the sender says"
}

test_a_worker_is_told_the_command_and_an_unmarked_record_is_unchanged() {
  setup_fleet
  local record
  boss_ask fm-task-b --request-id cmd-1 --answer -- 'which colour' >/dev/null 2>&1 || fail "saved"
  record="$B_HOME/state/task-b.inbox/001.msg"
  assert_equals "fm-ask request-id=cmd-1
from-kind=leader
from-ref=big-boss
reply-home=$ROOT_HOME
needs-answer=yes
--
which colour
Answer needed: fm-ask answer cmd-1 -- \"<text>\", before you acknowledge it." "$(body_of "$record")" \
    "a worker gets the header line and the command"
  boss_ask fm-task-b --request-id cmd-2 --no-answer -- 'fyi' >/dev/null 2>&1 || fail "saved"
  assert_contains "$(body_of "$B_HOME/state/task-b.inbox/002.msg")" 'needs-answer=no' "a notice is marked too"
  assert_contains "$(body_of "$B_HOME/state/task-b.inbox/002.msg")" 'No answer needed.' "and says so"
  boss_ask fm-task-b --request-id cmd-3 -- 'as before' >/dev/null 2>&1 || fail "saved"
  assert_equals "fm-ask request-id=cmd-3
from-kind=leader
from-ref=big-boss
reply-home=$ROOT_HOME
--
as before" "$(body_of "$B_HOME/state/task-b.inbox/003.msg")" "with neither option the record is as before"
  assert_equals 'which colour' "$(body_of "$(grep -l 'request cmd-1 sent to' "$B_HOME/state/inbox"/*.note)" | sed -n '2,$p')" \
    "the leader copy keeps the plain text"
  pass "a worker is told the answer command; an unmarked request is delivered as before"
}

test_a_session_gets_the_mark_in_the_header_only() {
  setup_fleet
  local registry record
  registry="$FLEET_DIR/sessions"
  mkdir -p "$registry"
  printf 'schema=fm-session.v1\nname=docs-bot\npid=%s\nharness=claude\n' "$$" > "$registry/docs-bot.meta"
  FM_SESSIONS_DIR="$registry" boss_ask docs-bot --request-id ses-1 --answer -- '{"do":"this"}' >/dev/null 2>&1 \
    || fail "saved"
  record=$(find "$registry/docs-bot.inbox" -maxdepth 1 -name '*.msg' -print -quit)
  assert_present "$record" "the session has a record"
  assert_contains "$(body_of "$record")" 'needs-answer=yes' "the header carries the mark"
  assert_equals '{"do":"this"}' "$(request_text_of "$record")" "a program reading the text gets it unchanged"
  pass "a session is marked in the header only"
}

test_wait_for_an_answer_ignores_a_bare_acknowledgement() {
  setup_fleet
  local rc out
  boss_ask fm-task-b --request-id wait-1 --answer -- 'colour?' >/dev/null 2>&1 || fail "saved"
  boss_ask fm-task-b --request-id wait-2 -- 'fyi' >/dev/null 2>&1 || fail "saved"
  mkdir -p "$B_HOME/state/task-b.inbox/handled"
  mv "$B_HOME/state/task-b.inbox"/*.msg "$B_HOME/state/task-b.inbox/handled/"
  rc=0
  out=$(boss_ask wait wait-1 --timeout 1 2>/dev/null) || rc=$?
  expect_code 3 "$rc" "an acknowledgement is not an answer"
  assert_equals 'timeout wait-1 state=handled' "$out" "the timeout names the state reached"
  rc=0
  boss_ask wait wait-2 --timeout 1 >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "without the mark an acknowledgement still ends the wait"

  rc=0
  out=$(boss_ask leader-a --request-id wait-3 --wait 1 -- 'colour?' 2>/dev/null) || rc=$?
  expect_code 3 "$rc" "sending with --wait waits for the answer"
  assert_contains "$out" 'timeout wait-3 state=' "and times out naming the state"
  grep -qx 'needs_answer=yes' "$ROOT_HOME/state/fm-ask/wait-3.meta" || fail "--wait alone means an answer is needed"
  assert_contains "$(body_of "$(grep -l 'colour' "$A_HOME/state/inbox"/*.note)")" 'Answer needed:' "and the receiver is told"
  pass "waiting for an answer is not ended by a bare acknowledgement"
}

test_a_long_reply_keeps_its_lines_and_status_keeps_the_ledger() {
  setup_fleet
  local note ledger before status reply
  boss_ask leader-a --request-id lines-1 -- 'three lines please' >/dev/null 2>&1 || fail "saved"
  note=$(only_note "$A_HOME")
  reply='line one
line two	with a tab
line three'
  FM_HOME="$A_HOME" FM_STATE_OVERRIDE="$A_HOME/state" "$ROOT_BIN/fm-inbox.sh" \
    reply "$(basename "$note" .note)" "$reply" >/dev/null || fail "replied"
  ledger="$ROOT_HOME/state/fm-ask/lines-1.meta"
  before=$(cat "$ledger")
  status=$(boss_ask status lines-1 --json 2>/dev/null)
  assert_equals "$reply" "$(printf '%s' "$status" | json_get reply)" "status returns every line of the reply"
  assert_equals "$before" "$(cat "$ledger")" "reading the status rewrites nothing in the ledger"
  pass "a reply keeps all its lines and status leaves the ledger alone"
}

test_a_worker_answers_and_the_sender_reads_the_whole_answer() {
  setup_fleet
  local status out rc answer
  boss_ask fm-task-b --request-id ans-1 --answer -- 'which colour' >/dev/null 2>&1 || fail "saved"
  answer='blue
and a second line'
  out=$(worker_b answer ans-1 -- "$answer" 2>/dev/null) || fail "the worker can answer"
  assert_equals 'answered ans-1' "$out" "it says so"
  assert_present "$B_HOME/state/task-b.inbox/handled/001.msg" "answering acknowledges the request"
  [ ! -e "$B_HOME/state/task-b.inbox/001.msg" ] || fail "no unread copy stays behind"
  assert_grep 'from_kind=peer-reply' "$(only_note "$ROOT_HOME")" "the answer is a note in the sender's home"
  assert_grep 'from_ref=fm-task-b' "$(only_note "$ROOT_HOME")" "from the worker"
  status=$(boss_ask status ans-1 --json 2>/dev/null)
  assert_equals answered "$(printf '%s' "$status" | json_get state)" "the request reads answered"
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" "and replied"
  assert_equals "$answer" "$(printf '%s' "$status" | json_get reply)" "with the whole answer"
  out=$(boss_ask wait ans-1 --timeout 1 2>/dev/null) || fail "wait ends on the answer"
  assert_contains "$out" 'and a second line' "and prints it"

  out=$(worker_b answer ans-1 -- 'green' 2>/dev/null) || fail "a second answer is no error"
  assert_equals 'already answered ans-1' "$out" "it says it was answered"
  assert_equals 1 "$(notes_in "$ROOT_HOME")" "and sends nothing"
  status=$(boss_ask status ans-1 --json 2>/dev/null)
  assert_equals "$answer" "$(printf '%s' "$status" | json_get reply)" "the first answer stands"

  rc=0
  worker_b answer no-such-request -- 'x' >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an unknown request is refused"
  rc=0
  worker_b answer ans-1 -- '   ' >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an empty answer is refused"
  rc=0
  out=$(env -u FM_TASK_ID -u FM_TASK_INBOX FM_HOME="$ROOT_HOME" "$ROOT_BIN/fm-ask.sh" answer ans-1 -- 'x' 2>&1) || rc=$?
  expect_code 1 "$rc" "outside a worker it is refused"
  assert_contains "$out" "fm-inbox.sh reply" "and says what to use instead"
  pass "a worker answers once and the sender reads the whole answer"
}

test_an_answer_reaches_a_worker_that_asked() {
  setup_fleet
  local status
  env -u CLAUDE_CODE_SESSION_ID FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" fm-task-b --request-id w2w-1 --answer -- 'colour?' \
    >/dev/null 2>&1 || fail "saved"
  worker_b answer w2w-1 -- 'blue' >/dev/null 2>&1 || fail "answered"
  status=$(env -u CLAUDE_CODE_SESSION_ID FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" status w2w-1 --json 2>/dev/null)
  assert_equals blue "$(printf '%s' "$status" | json_get reply)" "the asking worker reads the answer"
  pass "a worker's answer reaches a worker that asked"
}

test_answer_and_overdue_are_not_role_names() {
  setup_fleet
  local name rc
  for name in answer overdue; do
    rc=0
    env -u FM_TASK_ID -u FM_TASK_INBOX -u FM_HOME FM_MAIN_HOME="$ROOT_HOME" FM_SESSIONS_DIR="$FLEET_DIR/sessions" \
      CLAUDE_CODE_SESSION_ID=res-1 CLAUDE_PID="$$" "$ROOT_BIN/fm-session.sh" register "$name" >/dev/null 2>&1 || rc=$?
    expect_code 1 "$rc" "$name is refused as a session name"
  done
  pass "answer and overdue cannot be taken as names"
}

test_a_copy_reply_answers_a_worker_of_the_same_home() {
  setup_fleet
  local copy status
  printf 'kind=ship\nwindow=none\n' > "$A_HOME/state/task-c.meta"
  env -u CLAUDE_CODE_SESSION_ID FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" fm-task-c --request-id same-1 --answer -- 'colour?' \
    >/dev/null 2>&1 || fail "saved"
  copy=$(basename "$(grep -l 'request same-1 sent to' "$A_HOME/state/inbox"/*.note | head -n 1)" .note)
  # The leader answers its copy; the reply stays in this home.
  FM_HOME="$A_HOME" FM_STATE_OVERRIDE="$A_HOME/state" "$ROOT_BIN/fm-inbox.sh" reply "$copy" 'blue' >/dev/null \
    || fail "the leader replies"
  status=$(env -u CLAUDE_CODE_SESSION_ID FM_HOME="$A_HOME" FM_MAIN_HOME="$ROOT_HOME" FM_TASK_ID=task-a \
    FM_TASK_INBOX="$A_HOME/state/task-a.inbox" "$ROOT_BIN/fm-ask.sh" status same-1 --json 2>/dev/null)
  assert_equals replied "$(printf '%s' "$status" | json_get outcome)" "the sender sees an answer"
  assert_equals blue "$(printf '%s' "$status" | json_get reply)" "and reads it"
  pass "a reply to the leader's copy answers a worker of the same home"
}

test_a_bare_acknowledgement_keeps_the_sender_waiting_for_its_answer() {
  setup_fleet
  local registry
  registry="$FLEET_DIR/sessions"
  mkdir -p "$registry"
  printf 'schema=fm-session.v1\nname=docs-bot\npid=%s\nharness=claude\n' "$$" > "$registry/docs-bot.meta"
  ses_ask() {
    env -u FM_HOME -u FM_TASK_ID -u FM_TASK_INBOX FM_MAIN_HOME="$ROOT_HOME" FM_SESSIONS_DIR="$registry" \
      CLAUDE_CODE_SESSION_ID=send-1 "$ROOT_BIN/fm-ask.sh" "$@"
  }
  ses_ask docs-bot --request-id keep-1 --answer -- 'colour?' >/dev/null 2>&1 || fail "saved"
  mkdir -p "$registry/docs-bot.inbox/handled"
  mv "$registry/docs-bot.inbox"/001.msg "$registry/docs-bot.inbox/handled/"
  ses_ask status keep-1 >/dev/null 2>&1 || fail "status runs"
  assert_present "$registry/.awaiting/send-1/keep-1" "the sender still waits for the answer"
  mkdir -p "$registry/docs-bot.replies"
  printf 'id=keep-1\n--\nblue\n' > "$registry/docs-bot.replies/keep-1"
  ses_ask status keep-1 >/dev/null 2>&1 || fail "status runs"
  assert_present "$registry/.awaiting/send-1/.done/keep-1" "seeing the answer ends the wait"
  pass "a bare acknowledgement keeps the sender waiting for its answer"
}

fm_test_run \
  test_leader_presence_and_notice \
  test_leader_is_listening_only_when_something_would_start_its_turn \
  test_closed_leader_is_refused_unless_kept \
  test_an_open_leader_is_found_ahead_of_a_large_listing \
  test_an_open_leader_on_another_harness_is_listed \
  test_a_repeat_says_the_receiver_was_cleaned_up \
  test_an_older_ledger_is_read_in_the_new_words \
  test_reply_reaches_a_sender_that_has_closed \
  test_a_leader_that_cannot_be_proven_closed_is_saved \
  test_sender_outside_lock_session_is_not_the_leader \
  test_who_resolves_roles_and_near_miss \
  test_who_refuses_duplicate_labels \
  test_leader_request_reply_and_replay \
  test_child_routing_and_both_leader_copies \
  test_failed_peer_ring_still_records_successfully \
  test_leader_to_child_and_child_to_leader \
  test_secondmate_sender_uses_leader_label \
  test_unavailable_child_can_be_handled_after_start \
  test_large_reply_survives_fm_ask_status \
  test_a_leader_is_told_whether_an_answer_is_needed \
  test_a_worker_is_told_the_command_and_an_unmarked_record_is_unchanged \
  test_a_session_gets_the_mark_in_the_header_only \
  test_wait_for_an_answer_ignores_a_bare_acknowledgement \
  test_a_long_reply_keeps_its_lines_and_status_keeps_the_ledger \
  test_a_worker_answers_and_the_sender_reads_the_whole_answer \
  test_an_answer_reaches_a_worker_that_asked \
  test_answer_and_overdue_are_not_role_names \
  test_a_copy_reply_answers_a_worker_of_the_same_home \
  test_a_bare_acknowledgement_keeps_the_sender_waiting_for_its_answer
