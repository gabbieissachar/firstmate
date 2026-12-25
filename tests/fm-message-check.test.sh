#!/usr/bin/env bash
# bin/fm-message-check.sh: one check over every home's message inboxes.
#
# Made-up homes under a temporary HOME, the real fm-who, ring-idle proof, tell
# and inbox scripts, and stand-ins for Herdr, Claude and launchctl. Times are set
# by writing `at=`; nothing sleeps to age a message, and every stand-in is checked
# to be the tool that would run, so no real one is ever reached.
#
#   1. The scan. Only messages over 10 minutes old wait; each skip rule leaves
#      its message alone; a broken home list checks the homes it found; a second
#      run, the off file and a dry run write nothing.
#   2. The ring. One line for a deaf idle leader and for a worker whose watcher
#      is dead, never for a busy, listening or away one, at most 3 lookups a pass.
#   3. The tell. One notice to the sender after an hour, however often it runs.
#   4. The stuck list and its modes.
#   5. install, uninstall and status.
# shellcheck disable=SC2016 # the doorbell text contains a literal "$FM_TASK_INBOX"
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-claude-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/herdr-claude-helpers.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the Herdr adapter)"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-message-check)
HSESSION="fm-test-message-check-$$"
STOPPED_SESSION="fm-test-message-check-stopped-$$"
SID='3f1c9a52-7d2e-4b8a-9c10-5e6d7a8b9c01'
ROOT_BIN="$ROOT/bin"
unset FM_HOME FM_MAIN_HOME FM_TASK_ID FM_TASK_INBOX FM_STATE_OVERRIDE FM_ROOT_OVERRIDE XDG_STATE_HOME \
  FM_STUCK_FILE FM_ASK_HOME HERDR_SESSION HERDR_PANE_ID HERDR_ENV HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH

LIVE_PIDS=''
stop_processes() {
  local pid
  for pid in $LIVE_PIDS; do kill "$pid" 2>/dev/null || true; done
}
trap 'stop_processes; fm_test_cleanup' EXIT

# --- the made-up fleet -------------------------------------------------------

CASE_SEQ=0
D='' CFG='' ROOT_HOME='' A_HOME='' HOME_DIR='' MEM='' LIST=''

# set_listing <status> <pid> [session-id]: what Claude's own listing shows.
set_listing() {
  printf '[{"pid":%s,"sessionId":"%s","kind":"interactive","status":"%s","name":"t"}]\n' \
    "$2" "${3:-$SID}" "$1" > "$CFG/agents.json"
}

dead_pid() {
  ( exit 0 ) &
  local pid=$!
  wait "$pid"
  printf '%s' "$pid"
}

# add_leader <name> <mate-id>: a second mate home recorded by the root home.
add_leader() {
  local home="$D/$1"
  mkdir -p "$home/state/inbox" "$home/data" "$home/config"
  fm_write_meta "$ROOT_HOME/state/$2.meta" \
    "kind=secondmate" "home=$home" "leader_label=$1" "backend=herdr" "harness=claude" \
    "herdr_session=$HSESSION" "window=$HSESSION:w1:p9" "herdr_pane_id=w1:p9"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$home/.fm-secondmate-parent"
  printf '%s\n' "$2" > "$home/.fm-secondmate-home"
  printf -- '- %s - test mate (home: %s; scope: test; projects: alpha; added 2026-01-01)\n' "$2" "$home" \
    >> "$ROOT_HOME/data/secondmates.md"
}

# A root home, leader-a, the stand-ins, and a memory whose baseline is a day
# back. One pane holds a Claude agent that is idle by every reading.
new_fleet() {  # <name> [agent-pid]
  local name=$1 pid=${2:-424242}
  CASE_SEQ=$((CASE_SEQ + 1))
  D="$TMP_ROOT/case-$CASE_SEQ-$name"
  CFG="$D/claude-config"
  ROOT_HOME="$D/root"
  A_HOME="$D/leader-a"
  HOME_DIR="$D/home"
  MEM="$HOME_DIR/.local/state/firstmate/message-check/state.json"
  LIST="$HOME_DIR/.config/firstmate/stuck-messages.json"
  mkdir -p "$CFG" "$ROOT_HOME/state/inbox" "$ROOT_HOME/data" "$ROOT_HOME/config" "$D/sessions" \
    "$HOME_DIR/.local/state/firstmate/message-check"
  : > "$ROOT_HOME/data/secondmates.md"
  add_leader leader-a mate-a
  make_herdr "$D"
  printf 'w1:p1' > "$D/pane-id"
  printf 'claude' > "$D/agent"
  printf 'idle' > "$D/agent-status"
  printf '%s' "$SID" > "$D/agent-session"
  printf '%s' "$pid" > "$D/agent-pid"
  printf '99999' > "$D/shell-pid"
  printf '120' > "$D/width"
  : > "$D/composer"
  set_listing idle "$pid"
  set_baseline 86400
}

# The leader's lock names a dead pid and Claude lists its session as running:
# the shape a restart leaves, open but not listening.
deaf_leader() {  # <leader-home>
  printf '%s\n' "$(dead_pid)" > "$1/state/.lock"
  printf '%s\n' "$SID" > "$1/state/.lock-session"
}

set_baseline() {  # <seconds-ago>
  printf '{"baseline":%s}\n' "$(($(date +%s) - $1))" > "$MEM"
}

ago() {  # <seconds> -> the at= form of that moment
  python3 -I -c 'import sys, time
print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - int(sys.argv[1]))))' "$1"
}

# note <home> <note-id> <age-seconds> [header-line...]
note() {
  local home=$1 id=$2 age=$3 line
  shift 3
  {
    printf 'id=%s\nat=%s\nsource=test\n' "$id" "$(ago "$age")"
    for line in "$@"; do printf '%s\n' "$line"; done
    printf -- '--\nprivate words of %s\n' "$id"
  } > "$home/state/inbox/$id.note"
}

# A peer request to leader <home> from the root's leader.
request_note() {  # <home> <request-id> <age-seconds>
  note "$1" "note-$2" "$3" "request_id=$2" "from_kind=leader" "from_ref=big-boss" "reply_home=$ROOT_HOME"
}

# record <inbox-dir> <name> <age-seconds> <body> [header-line]
record() {
  mkdir -p "$1"
  {
    printf 'schema=fm-task-inbox.v1\nat=%s\n' "$(ago "$3")"
    [ -z "${5:-}" ] || printf '%s\n' "$5"
    printf -- '--\n%s\n' "$4"
  } > "$1/$2"
}

peer_body() {  # <request-id> <sender-home>
  printf 'fm-ask request-id=%s\nfrom-kind=leader\nfrom-ref=big-boss\nreply-home=%s\n--\nprivate words of %s' "$1" "$2" "$1"
}

# ledger <home> <request-id> [key=value...]
ledger() {
  local home=$1 id=$2 line
  shift 2
  mkdir -p "$home/state/fm-ask"
  {
    printf 'request_id=%s\nsender_kind=leader\nsender_ref=big-boss\nsender_home=%s\nsender_task=-\n' "$id" "$home"
    for line in "$@"; do printf '%s\n' "$line"; done
  } > "$home/state/fm-ask/$id.meta"
}

# Run the check as launchd would, with the stand-ins first on PATH.
check() {  # [args...]
  local tool
  for tool in herdr claude launchctl; do
    [ -x "$D/fakebin/$tool" ] || fail "the $tool stand-in is missing"
  done
  (
    cd "$D" || exit 1
    env -u CLAUDE_CODE_SESSION_ID FM_FAKE_DIR="$D" FM_FAKE_SESSION="$HSESSION" \
      FM_FAKE_STOPPED_SESSION="$STOPPED_SESSION" PATH="$D/fakebin:$PATH" FM_WHO_CLAUDE_CONFIG_DIRS="$CFG" \
      HOME="$HOME_DIR" FM_HOME="$ROOT_HOME" FM_SESSIONS_DIR="$D/sessions" \
      "$ROOT_BIN/fm-message-check.sh" "$@" 2>&1
  )
}

# The launchctl stand-in keeps one loaded flag and logs every call.
make_launchctl() {
  cat > "$D/fakebin/launchctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_DIR/launchctl-calls"
case "$1" in
  print) [ -f "$FM_FAKE_DIR/loaded" ] ;;
  bootstrap) : > "$FM_FAKE_DIR/loaded" ;;
  bootout) rm -f "$FM_FAKE_DIR/loaded" ;;
  kickstart) exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$D/fakebin/launchctl"
}

fleet() {  # <name> [agent-pid]
  new_fleet "$@"
  make_launchctl
}

json() {  # <file-or-text-on-stdin> <python-expression on d>
  python3 -I -c 'import json, sys
d = json.load(sys.stdin)
print(eval(sys.argv[1]))' "$1"
}

typed_count() {
  if [ -f "$D/typed" ]; then wc -l < "$D/typed" | tr -d ' '; else printf 0; fi
}

count_files() {  # <directory> <pattern>
  find "$1" -maxdepth 1 -name "$2" 2>/dev/null | wc -l | tr -d ' '
}

notices_in() {  # <home>
  grep -l '^from_kind=notice$' "$1"/state/inbox/*.note 2>/dev/null | wc -l | tr -d ' '
}

tree_print() {
  find "$ROOT_HOME" "$A_HOME" "$HOME_DIR" "$D/sessions" -type f | LC_ALL=C sort | xargs cksum
}

# --- 1. the scan -------------------------------------------------------------

test_only_a_message_over_ten_minutes_old_waits() {
  fleet ages
  local out
  note "$A_HOME" young 60
  note "$A_HOME" nearly 560
  note "$A_HOME" waiting 660
  out=$(check run --json) || fail "the check runs: $out"
  assert_equals 1 "$(printf '%s' "$out" | json 'd["waiting"]')" "one message is over 10 minutes"
  assert_equals 0 "$(printf '%s' "$out" | json 'd["stuck"]')" "none is over an hour"
  assert_equals 2 "$(printf '%s' "$out" | json 'd["homes"]')" "both homes are listed"
  pass "only a message over ten minutes old waits"
}

test_each_skip_rule_leaves_its_message_alone() {
  fleet skips
  local out
  note "$A_HOME" from-before 100000 "request_id=old-1" "from_kind=leader" "from_ref=big-boss" "reply_home=$ROOT_HOME"
  note "$A_HOME" a-notice 7200 "from_kind=notice" "from_ref=fm-ask"
  note "$A_HOME" a-copy 7200 "request_id=r-1-target-leader" "from_kind=leader" "from_ref=big-boss"
  note "$A_HOME" kept-one 7200 "request_id=kept-1" "from_kind=leader" "from_ref=big-boss" "reply_home=$ROOT_HOME"
  ledger "$ROOT_HOME" kept-1 kept=1
  record "$A_HOME/state/task-a.inbox" 001.msg 7200 'a steer' delivery=fire-and-forget
  out=$(check run --json) || fail "the check runs: $out"
  assert_equals "[('before-install', 1), ('fire-and-forget', 1), ('kept', 1), ('leader-copy', 1), ('notice', 1)]" \
    "$(printf '%s' "$out" | json 'sorted(d["skipped"].items())')" "each rule counts its message"
  assert_equals 0 "$(printf '%s' "$out" | json 'd["stuck"]')" "none is listed"
  assert_equals 0 "$(count_files "$ROOT_HOME/state/inbox" '*.note')" "and nobody is told"
  pass "each skip rule leaves its message alone"
}

test_a_pass_without_a_baseline_leaves_older_messages_alone() {
  fleet no-baseline
  local out
  rm -f "$MEM"
  request_note "$A_HOME" old-2 7200
  out=$(check run --json) || fail "the check runs: $out"
  assert_equals 1 "$(printf '%s' "$out" | json 'd["skipped"]["before-install"]')" "the old message is left alone"
  assert_equals 0 "$(count_files "$ROOT_HOME/state/inbox" '*.note')" "nobody is told"
  [ "$(json 'd["baseline"] > 0' < "$MEM")" = True ] || fail "the baseline is recorded"
  pass "a pass without a baseline sets one and writes to nobody"
}

test_a_broken_home_list_checks_the_homes_it_found() {
  fleet broken
  local out
  printf -- '- gone - test mate (home: %s; scope: test; projects: alpha; added 2026-01-01)\n' "$D/not-there" \
    >> "$ROOT_HOME/data/secondmates.md"
  request_note "$A_HOME" half-1 7200
  out=$(check run --json) || fail "the check still runs: $out"
  assert_contains "$out" 'home list is incomplete' "the reason is logged"
  assert_equals 1 "$(printf '%s' "$out" | tail -n 1 | json 'd["stuck"]')" "the found home is checked"
  pass "a broken home list still checks the homes it found"
}

test_a_second_run_does_nothing_while_one_holds_the_lock() {
  fleet locked
  local holder held="$D/held"
  request_note "$A_HOME" lock-1 7200
  bash -c 'FM_HOME="$3" . "$1/fm-wake-lib.sh" && fm_lock_try_acquire "$2" && : > "$4" && exec sleep 60' \
    _ "$ROOT_BIN" "${MEM%/*}/.lock" "$ROOT_HOME" "$held" >/dev/null 2>&1 &
  holder=$!
  LIVE_PIDS="$LIVE_PIDS $holder"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$held" ] && break; sleep 1; done
  [ -e "$held" ] || fail "the lock was not taken"
  check run >/dev/null || fail "the second run exits 0"
  assert_absent "$LIST" "it wrote no list"
  assert_equals 0 "$(count_files "$ROOT_HOME/state/inbox" '*.note')" "and told nobody"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  check run >/dev/null || fail "the next run runs"
  assert_present "$LIST" "once the lock is free it works"
  pass "a second run does nothing while one holds the lock"
}

test_a_dry_run_changes_no_file_and_the_off_file_stops_the_check() {
  fleet dry
  local out before
  deaf_leader "$A_HOME"
  request_note "$A_HOME" dry-1 1200
  request_note "$A_HOME" dry-2 7200
  before=$(tree_print)
  out=$(check run --dry-run) || fail "a dry run runs: $out"
  assert_contains "$out" 'would check leader-a for a wake-up line' "it says what it would ring"
  assert_contains "$out" 'would tell big-boss that request dry-2 to leader-a is unread' "and whom it would tell"
  assert_equals "$before" "$(tree_print)" "no file changed"
  assert_equals 0 "$(typed_count)" "nothing was typed"

  mkdir -p "$HOME_DIR/.config/firstmate"
  : > "$HOME_DIR/.config/firstmate/message-check.off"
  before=$(tree_print)
  out=$(check run) || fail "a switched-off check exits 0"
  assert_equals '' "$out" "it says nothing"
  assert_equals "$before" "$(tree_print)" "and does nothing"
  pass "a dry run changes no file, and the off file stops the check"
}

# --- 2. the ring -------------------------------------------------------------

test_a_deaf_idle_leader_gets_one_line_over_three_passes() {
  fleet deaf 4242
  local out
  deaf_leader "$A_HOME"
  request_note "$A_HOME" deaf-1 1200
  out=$(check run --json) || fail "pass one: $out"
  assert_equals "['leader-a']" "$(printf '%s' "$out" | json 'd["rung"]')" "it is rung"
  assert_equals 1 "$(typed_count)" "one line was typed"
  assert_contains "$(cat "$D/submitted")" 'bin/fm-session-start.sh' "the leader is sent to session start"
  set_listing idle 4242
  printf 'idle' > "$D/agent-status"
  check run >/dev/null || fail "pass two"
  check run >/dev/null || fail "pass three"
  assert_equals 1 "$(typed_count)" "and never again"
  pass "a deaf, idle leader gets one extra line over three passes"
}

test_a_busy_leader_is_rung_only_once_it_is_idle() {
  fleet busy 4242
  deaf_leader "$A_HOME"
  request_note "$A_HOME" busy-1 1200
  set_listing busy 4242
  check run >/dev/null || fail "pass while busy"
  assert_equals 0 "$(typed_count)" "a busy leader gets nothing"
  set_listing idle 4242
  check run >/dev/null || fail "pass while idle"
  assert_equals 1 "$(typed_count)" "once idle it gets one line"
  pass "a busy leader is rung only once it is idle"
}

test_a_listening_leader_is_not_rung() {
  command -v mkfifo >/dev/null 2>&1 || { pass "listening leader skipped: mkfifo not found"; return 0; }
  local lead identity
  fleet listening
  mkdir -p "$D/harness"
  ln -s "$(command -v bash)" "$D/harness/claude"
  mkfifo "$D/hold"
  "$D/harness/claude" -c 'read -r -t 90 _ <> "$1"' _ "$D/hold" >/dev/null 2>&1 &
  lead=$!
  LIVE_PIDS="$LIVE_PIDS $lead"
  printf '%s' "$lead" > "$D/agent-pid"
  set_listing idle "$lead"
  printf '%s\n' "$lead" > "$A_HOME/state/.lock"
  printf '%s\n' "$SID" > "$A_HOME/state/.lock-session"
  : > "$A_HOME/state/.last-watcher-beat"
  identity=$(FM_HOME="$A_HOME" bash -c '. "$1/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT_BIN" "$lead")
  printf 'epoch=1 owner_pid=%s outcome=arming session_pid=%s owner_session_id=%s claude_session=%s\n%s\n\n' \
    "$lead" "$lead" "$SID" "$SID" "$identity" > "$A_HOME/state/.claude-autoarm-epoch"
  request_note "$A_HOME" listen-1 1200
  check run >/dev/null || fail "the check runs"
  assert_equals 0 "$(typed_count)" "its own loop shows it the note"
  pass "a listening leader is not rung"
}

test_an_away_leader_is_never_rung() {
  local mark
  for mark in afk contract; do
    fleet "away-$mark" 4242
    deaf_leader "$A_HOME"
    case "$mark" in
      afk) : > "$A_HOME/state/.afk" ;;
      contract) printf 'schema=2\nmode: away\n' > "$A_HOME/state/.afk-contract" ;;
    esac
    request_note "$A_HOME" "away-$mark" 1200
    check run >/dev/null || fail "the check runs"
    assert_equals 0 "$(typed_count)" "nothing is typed into an away leader's tab ($mark)"
  done
  pass "an away leader's tab never gets a line"
}

test_the_leaders_own_registration_beats_a_stopped_parent_record() {
  fleet moved 4242
  deaf_leader "$A_HOME"
  fm_write_meta "$ROOT_HOME/state/mate-a.meta" \
    "kind=secondmate" "home=$A_HOME" "leader_label=leader-a" "backend=herdr" "harness=claude" \
    "herdr_session=$STOPPED_SESSION" "window=$STOPPED_SESSION:w1:p9"
  request_note "$A_HOME" moved-1 1200
  check run >/dev/null || fail "pass with the stale record only"
  assert_equals 0 "$(typed_count)" "a record of a stopped session reaches nothing"
  fm_write_meta "$A_HOME/state/.primary-control" \
    "backend=herdr" "harness=claude" "herdr_session=$HSESSION" "window=$HSESSION:w1:p1"
  check run >/dev/null || fail "pass with the registration"
  assert_equals 1 "$(typed_count)" "the registration reaches the tab"
  pass "a leader's own registration is used when the parent's record names a stopped session"
}

# A worker of leader-a whose pane holds a Claude process carrying its setup.
start_worker() {  # -> pid on stdout; 1 when no stand-in survives a foreign name
  local standin
  standin=$(fm_agent_standin "$TMP_ROOT/standin") || return 1
  env -i PATH="$PATH" HOME="$HOME" FM_TASK_INBOX=/x/inbox "$standin" 120 >/dev/null 2>&1 &
  printf '%s' "$!"
}

add_worker() {  # <task-id>
  fm_write_meta "$A_HOME/state/$1.meta" \
    "kind=ship" "backend=herdr" "harness=claude" "herdr_session=$HSESSION" \
    "window=$HSESSION:w1:p1" "herdr_pane_id=w1:p1" "endpoint_task_id=$1"
}

beat() {  # <seconds-ago>: the home's watcher heartbeat
  : > "$A_HOME/state/.last-watcher-beat"
  python3 -I -c 'import os, sys, time
then = time.time() - int(sys.argv[2])
os.utime(sys.argv[1], (then, then))' "$A_HOME/state/.last-watcher-beat" "$1"
}

test_a_worker_is_rung_only_when_its_watcher_is_dead() {
  local pid
  if ! pid=$(start_worker); then
    pass "worker ring skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  LIVE_PIDS="$LIVE_PIDS $pid"
  fleet worker "$pid"
  add_worker task-a
  record "$A_HOME/state/task-a.inbox" 001.msg 1200 "$(peer_body work-1 "$ROOT_HOME")"
  beat 5
  check run >/dev/null || fail "pass with a live watcher"
  assert_equals 0 "$(typed_count)" "the watcher rings, not this check"
  beat 900
  check run >/dev/null || fail "pass with a dead watcher"
  assert_equals 1 "$(typed_count)" "a dead watcher's worker is rung"
  assert_equals 1 "$(cut -f 2 "$A_HOME/state/task-a.inbox/.ring-state")" "and the ring is counted for the watcher"
  check run >/dev/null || fail "a later pass"
  assert_equals 1 "$(typed_count)" "once"
  pass "a worker is rung only when its watcher is dead, and the ring is counted"
}

test_an_escalated_record_and_a_second_mates_inbox_are_not_rung() {
  local pid
  if ! pid=$(start_worker); then
    pass "escalated ring skipped: no stand-in process survives a foreign name on this host"
    return 0
  fi
  LIVE_PIDS="$LIVE_PIDS $pid"
  fleet escalated "$pid"
  add_worker task-a
  record "$A_HOME/state/task-a.inbox" 001.msg 1200 'a steer'
  printf '001.msg\n' > "$A_HOME/state/task-a.inbox/.escalated"
  record "$ROOT_HOME/state/mate-a.inbox" 001.msg 1200 'a steer to the second mate'
  check run >/dev/null || fail "the check runs"
  assert_equals 0 "$(typed_count)" "neither gets a line"
  assert_absent "$A_HOME/state/task-a.inbox/.ring-state" "no ring is counted"
  pass "a record the watcher gave up on, and a second mate's inbox in its parent, are not rung"
}

test_five_stuck_receivers_get_three_lookups_a_pass_and_none_starves() {
  fleet five
  local name out n=1
  for name in leader-b leader-c leader-d leader-e; do
    add_leader "$name" "mate-$name"
  done
  for name in leader-a leader-b leader-c leader-d leader-e; do
    # Each one older than the next, so the order of the first pass is known.
    note "$D/$name" "wait-$name" $((1800 - n * 60))
    n=$((n + 1))
  done
  out=$(check run) || fail "pass one: $out"
  assert_equals 'leader-a leader-b leader-c' \
    "$(printf '%s\n' "$out" | sed -n 's/^message-check: ring \(leader-[a-e]\):.*/\1/p' | tr '\n' ' ' | sed 's/ $//')" \
    "three lookups, oldest first"
  out=$(check run) || fail "pass two: $out"
  assert_equals 'leader-d leader-e leader-a' \
    "$(printf '%s\n' "$out" | sed -n 's/^message-check: ring \(leader-[a-e]\):.*/\1/p' | tr '\n' ' ' | sed 's/ $//')" \
    "the two left over come next"
  pass "at most three lookups a pass, and a receiver that cannot be rung starves no other"
}

# --- 3. the tell -------------------------------------------------------------

test_a_sender_is_told_once_after_an_hour() {
  fleet told
  local out
  request_note "$A_HOME" hour-1 3700
  out=$(check run --json) || fail "pass one: $out"
  assert_equals "['hour-1']" "$(printf '%s' "$out" | json 'd["told"]')" "the sender is told"
  assert_grep 'your request hour-1 to leader-a is still unread after 1 hour' "$ROOT_HOME"/state/inbox/*.note "in these words"
  assert_grep 'It stays saved; do not send it again.' "$ROOT_HOME"/state/inbox/*.note "and what to do"
  assert_no_grep 'private words' "$ROOT_HOME"/state/inbox/*.note "without the message"
  check run >/dev/null || fail "pass two"
  check run >/dev/null || fail "pass three"
  assert_equals 1 "$(notices_in "$ROOT_HOME")" "once over three passes"
  set_baseline 86400
  out=$(check run --json) || fail "pass after the memory is lost: $out"
  assert_equals "['hour-1']" "$(printf '%s' "$out" | json 'd["told"]')" "the check tries again"
  assert_equals 1 "$(notices_in "$ROOT_HOME")" "and there is still one notice"
  pass "a sender is told once after an hour"
}

test_a_closed_receiver_is_named_closed() {
  fleet closed
  printf '%s\n' "$(dead_pid)" > "$A_HOME/state/.lock"
  printf '%s\n' "$SID" > "$A_HOME/state/.lock-session"
  printf '[]\n' > "$CFG/agents.json"
  request_note "$A_HOME" shut-1 3700
  check run >/dev/null || fail "the check runs"
  assert_grep 'leader-a is closed' "$ROOT_HOME"/state/inbox/*.note "a closed leader is named closed"
  pass "a closed receiver is named closed"
}

test_reply_copies_answered_requests_and_plain_notes_tell_nobody() {
  fleet quiet
  local out
  note "$ROOT_HOME" copy-1 7200 "request_id=reply-x" "from_kind=peer-reply" "from_ref=$A_HOME"
  note "$A_HOME" plain-1 7200
  request_note "$A_HOME" done-1 7200
  # The answer to done-1 is already in the sender's inbox.
  printf 'id=answer-1\nat=%s\nfrom_kind=peer-reply\nfrom_ref=%s\n--\nPeer reply to request done-1:\nblue\n' \
    "$(ago 60)" "$A_HOME" > "$ROOT_HOME/state/inbox/answer-1.note"
  out=$(check run --json) || fail "the check runs: $out"
  assert_equals "[]" "$(printf '%s' "$out" | json 'd["told"]')" "nobody is told"
  assert_equals 0 "$(notices_in "$ROOT_HOME")" "no notice is written"
  assert_equals "['done-1', 'plain-1', 'reply-x']" "$(json 'sorted(s["id"] for s in d["stuck"])' < "$LIST")" \
    "all three are still unread, so all three are listed"
  pass "a reply copy, an answered request and a plain note tell nobody"
}

# A plain session has no home of its own: its ledger names `-`, and its answer
# is kept in the root home.
test_a_plain_sessions_request_is_told_only_while_it_is_unanswered() {
  fleet session-sender
  local out
  mkdir -p "$D/sessions/docs-bot.inbox"
  printf 'schema=fm-session.v1\nname=docs-bot\n' > "$D/sessions/docs-bot.meta"
  note "$A_HOME" from-session 7200 "request_id=sess-1" "from_kind=session" "from_ref=docs-bot"
  note "$A_HOME" from-session-2 7200 "request_id=sess-2" "from_kind=session" "from_ref=docs-bot"
  ledger "$ROOT_HOME" sess-1 sender_home=- sender_kind=session sender_ref=docs-bot
  ledger "$ROOT_HOME" sess-2 sender_home=- sender_kind=session sender_ref=docs-bot
  printf 'id=answer-2\nat=%s\nfrom_kind=peer-reply\nfrom_ref=%s\n--\nPeer reply to request sess-2:\nblue\n' \
    "$(ago 60)" "$A_HOME" > "$ROOT_HOME/state/inbox/answer-2.note"
  out=$(check run --json) || fail "the check runs: $out"
  assert_equals "['sess-1']" "$(printf '%s' "$out" | json 'd["told"]')" "only the unanswered one is told"
  assert_grep 'your request sess-1 to leader-a is still unread' "$D"/sessions/docs-bot.inbox/*.msg "in the session's inbox"
  assert_no_grep 'sess-2' "$D"/sessions/docs-bot.inbox/*.msg "and nothing about the answered one"
  pass "a plain session is told about its own request only while it has no answer"
}

# --- 4. the stuck list -------------------------------------------------------

test_the_stuck_list_is_exact_private_and_written_every_pass() {
  fleet list
  local at1 at2 at3 want
  check run >/dev/null || fail "a pass with nothing waiting"
  assert_equals '[]' "$(json 'd["stuck"]' < "$LIST")" "the empty list is written"
  assert_equals 'stuck.v1' "$(json 'd["schema"]' < "$LIST")" "with its schema"

  request_note "$A_HOME" list-1 9000
  record "$A_HOME/state/task-a.inbox" 001.msg 8000 'a steer'
  fm_write_meta "$A_HOME/state/task-a.meta" "kind=ship"
  note "$ROOT_HOME" list-copy 7000 "from_kind=peer-reply" "from_ref=$A_HOME"
  mkdir -p "$D/sessions/docs-bot.inbox"
  printf 'schema=fm-session.v1\nname=docs-bot\n' > "$D/sessions/docs-bot.meta"
  record "$D/sessions/docs-bot.inbox" 001.msg 6000 "$(peer_body list-s "$ROOT_HOME")"
  check run >/dev/null || fail "a pass over the mixed fixture"
  at1=$(sed -n 's/^at=//p' "$A_HOME/state/inbox/note-list-1.note")
  at2=$(sed -n 's/^at=//p' "$A_HOME/state/task-a.inbox/001.msg")
  at3=$(sed -n 's/^at=//p' "$ROOT_HOME/state/inbox/list-copy.note")
  want="[('leader-a', 'big-boss', 'list-1', '$at1', 'saved'), ('fm-task-a', None, '001.msg', '$at2', 'saved'), ('big-boss', 'leader-a', 'list-copy', '$at3', 'saved')]"
  assert_equals "$want" \
    "$(json '[(s["to"], s["from"], s["id"], s["since"], s["state"]) for s in d["stuck"][:3]]' < "$LIST")" \
    "who, from whom, which, since when, and where it stands, oldest first"
  assert_equals "('docs-bot', 'big-boss', 'list-s')" \
    "$(json '(d["stuck"][3]["to"], d["stuck"][3]["from"], d["stuck"][3]["id"])' < "$LIST")" "a session is listed by name"
  assert_no_grep 'private words' "$LIST" "no message text"
  assert_no_grep "$TMP_ROOT" "$LIST" "and no path"
  assert_equals '0o700 0o600' "$(python3 -I -c 'import os, sys
print(*(oct(os.stat(p).st_mode & 0o777) for p in sys.argv[1:]))' "${LIST%/*}" "$LIST")" "only the owner reads it"
  pass "the stuck list is exact, private and written on every pass"
}

# --- 5. the job --------------------------------------------------------------

test_install_status_and_uninstall() {
  fleet job
  local out plist="$HOME_DIR/Library/LaunchAgents/dev.firstmate.message-check.plist" baseline
  rm -f "$MEM"
  out=$(check status); expect_code 1 $? "status before any pass"
  assert_contains "$out" 'last pass: never' "it says so"
  request_note "$A_HOME" before-1 7200

  out=$(check install --print) || fail "print: $out"
  assert_contains "$out" 'unread messages from before the install, left alone: 1' "the old messages are counted"
  assert_absent "$plist" "--print writes no plist"
  assert_absent "$MEM" "and no memory"
  assert_no_grep 'bootstrap' "$D/launchctl-calls" "and loads nothing"

  out=$(check install) || fail "install: $out"
  assert_equals "('dev.firstmate.message-check', 300, True, 'Background', 'Aqua', ['run'], '$ROOT_HOME', '$HOME_DIR')" \
    "$(python3 -I -c 'import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
print((p["Label"], p["StartInterval"], p["RunAtLoad"], p["ProcessType"], p["LimitLoadToSessionType"],
       p["ProgramArguments"][1:], p["EnvironmentVariables"]["FM_HOME"], p["EnvironmentVariables"]["HOME"]))' "$plist")" \
    "the job is what the plan says"
  assert_grep 'bootstrap gui/' "$D/launchctl-calls" "it is loaded"
  assert_grep 'kickstart -k gui/' "$D/launchctl-calls" "and started"
  baseline=$(json 'd["baseline"]' < "$MEM")
  check install >/dev/null || fail "a second install"
  assert_equals "$baseline" "$(json 'd["baseline"]' < "$MEM")" "keeps the baseline"

  check run >/dev/null || fail "a pass"
  out=$(check status); expect_code 0 $? "status after a pass"
  assert_contains "$out" 'installed: yes' "installed"
  assert_contains "$out" 'loaded: yes' "loaded"
  assert_contains "$out" 'left alone: before-install 1' "what was skipped and why"
  python3 -I -c 'import json, sys
d = json.load(open(sys.argv[1])); d["last"]["at"] -= 1000
json.dump(d, open(sys.argv[1], "w"))' "$MEM"
  check status >/dev/null; expect_code 1 $? "a pass older than 15 minutes"

  check uninstall >/dev/null || fail "uninstall"
  assert_absent "$plist" "the plist is gone"
  assert_present "$MEM" "the memory stays"
  assert_present "$LIST" "so does the list"
  pass "install, status and uninstall do what they say, against a stand-in launchctl"
}

fm_test_run \
  test_only_a_message_over_ten_minutes_old_waits \
  test_each_skip_rule_leaves_its_message_alone \
  test_a_pass_without_a_baseline_leaves_older_messages_alone \
  test_a_broken_home_list_checks_the_homes_it_found \
  test_a_second_run_does_nothing_while_one_holds_the_lock \
  test_a_dry_run_changes_no_file_and_the_off_file_stops_the_check \
  test_a_deaf_idle_leader_gets_one_line_over_three_passes \
  test_a_busy_leader_is_rung_only_once_it_is_idle \
  test_a_listening_leader_is_not_rung \
  test_an_away_leader_is_never_rung \
  test_the_leaders_own_registration_beats_a_stopped_parent_record \
  test_a_worker_is_rung_only_when_its_watcher_is_dead \
  test_an_escalated_record_and_a_second_mates_inbox_are_not_rung \
  test_five_stuck_receivers_get_three_lookups_a_pass_and_none_starves \
  test_a_sender_is_told_once_after_an_hour \
  test_a_closed_receiver_is_named_closed \
  test_reply_copies_answered_requests_and_plain_notes_tell_nobody \
  test_a_plain_sessions_request_is_told_only_while_it_is_unanswered \
  test_the_stuck_list_is_exact_private_and_written_every_pass \
  test_install_status_and_uninstall
