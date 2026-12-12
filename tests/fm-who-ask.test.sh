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
  expect_code 0 "$rc" "a stopped leader request is recorded"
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
  expect_code 0 "$rc" "a stopped primary request from a secondmate is recorded"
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
  assert_contains "$out" "recorded presence-1 target=leader-a" "the request is still recorded"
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

fm_test_run \
  test_leader_presence_and_notice \
  test_sender_outside_lock_session_is_not_the_leader \
  test_who_resolves_roles_and_near_miss \
  test_who_refuses_duplicate_labels \
  test_leader_request_reply_and_replay \
  test_child_routing_and_both_leader_copies \
  test_failed_peer_ring_still_records_successfully \
  test_leader_to_child_and_child_to_leader \
  test_secondmate_sender_uses_leader_label \
  test_unavailable_child_can_be_handled_after_start \
  test_large_reply_survives_fm_ask_status
