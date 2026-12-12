#!/usr/bin/env bash
# Token-free live guard for the Claude session listing that fm-who reads to
# tell an open leader from a stopped one (bin/fm-who.sh "presence").
#
# fm-who matches the recorded session id against `claude agents --json`. That
# listing is a vendor surface: when Claude Code once printed sessionId where
# fm-who looked for session_id, every leader silently read as not running. This
# guard starts a real interactive Claude session under a session id it chose,
# submits no prompt (so it spends no model tokens), and requires both that the
# real listing carries that session under `sessionId` with a pid and a status,
# and that the real fm-who reports a leader whose lock is stale and whose
# recorded session is that one as open-not-listening, then as not-running once
# the session has ended. A vendor rename fails here, naming the Claude version
# and the keys it saw, instead of degrading every leader's presence quietly.
#
# It runs by default wherever `claude` and `tmux` are installed and skips
# otherwise (tests/lib.sh fm_live_gate); FM_WHO_PRESENCE_LIVE=0 turns it off.
# A fresh Claude session needs the account's existing login: a host where
# Claude cannot start a session fails here rather than passing without checking.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_WHO_PRESENCE_LIVE claude tmux python3

LAB=$(fm_test_tmproot fm-who-presence-live)
SOCKET="fmwp-$$"
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)

cleanup() {
  tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup EXIT
unset FM_HOME FM_MAIN_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_TASK_ID FM_TASK_INBOX TMUX TMUX_PANE

SESSION_ID=$(python3 -c 'import uuid; print(uuid.uuid4())')
PROJECT="$LAB/project"
ROOT_HOME="$LAB/root"
LEADER_HOME="$LAB/leader"
mkdir -p "$PROJECT" "$ROOT_HOME/state" "$LEADER_HOME/state/inbox"

# A leader the way a reboot leaves it: its lock names a pid that no longer
# exists, and the session recorded beside the lock is the one under test.
printf 'kind=secondmate\nhome=%s\nleader_label=leader-live\n' "$LEADER_HOME" > "$ROOT_HOME/state/mate-live.meta"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$LEADER_HOME/.fm-secondmate-parent"
printf 'mate-live\n' > "$LEADER_HOME/.fm-secondmate-home"
( exit 0 ) &
DEAD_PID=$!
wait "$DEAD_PID"
printf '%s\n' "$DEAD_PID" > "$LEADER_HOME/state/.lock"
printf '%s\n' "$SESSION_ID" > "$LEADER_HOME/state/.lock-session"

# The listing entry for the session under test, or nothing. Reads the listing of
# the config dir this host's Claude uses by default, which is the one fm-who
# scans first.
listing_entry() {
  claude agents --json 2>/dev/null | SESSION_ID=$SESSION_ID python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    sys.exit(0)
rows = data if isinstance(data, list) else data.get("agents", []) if isinstance(data, dict) else []
for row in rows:
    if isinstance(row, dict) and os.environ["SESSION_ID"] in (row.get("sessionId"), row.get("session_id")):
        print(json.dumps(row))
        break'
}

# Run from the lab, outside any checkout, so the role lookup is not influenced by
# a Firstmate marker in the directory the suite was started from.
who_json() {
  ( cd "$LAB" || exit 1; FM_MAIN_HOME="$ROOT_HOME" "$ROOT/bin/fm-who.sh" --json leader-live 2>/dev/null )
}

who_field() {  # <json> <key> [<key>...]
  local json=$1
  shift
  printf '%s' "$json" | python3 -c 'import json, sys
value = json.load(sys.stdin)
for key in sys.argv[1:]:
    value = (value or {}).get(key)
print("null" if value is None else value)' "$@"
}

# A fresh Claude session in an unseen folder stops at the workspace-trust
# dialog; its cursor starts on "No, exit", so one Down then Enter accepts it.
tmux -L "$SOCKET" new-session -d -s live -x 200 -y 50 -c "$PROJECT" \
  "exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --session-id $SESSION_ID --model haiku" \
  || fail "claude $CLAUDE_VERSION: the tmux session did not start"

ENTRY=
i=0
while [ "$i" -lt 90 ]; do
  screen=$(tmux -L "$SOCKET" capture-pane -p -t live 2>/dev/null || true)
  case "$screen" in
    *'Yes, I trust this folder'*)
      tmux -L "$SOCKET" send-keys -t live Down
      sleep 0.5
      tmux -L "$SOCKET" send-keys -t live Enter
      sleep 3
      ;;
  esac
  ENTRY=$(listing_entry)
  [ -z "$ENTRY" ] || break
  sleep 1
  i=$((i + 1))
done
if [ -z "$ENTRY" ]; then
  # Name the keys the listing carries, never its values: they hold the names and
  # folders of every other session the account has open.
  SEEN=$(claude agents --json 2>&1 | python3 -c 'import json, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    print("not JSON")
    sys.exit(0)
rows = data if isinstance(data, list) else data.get("agents", []) if isinstance(data, dict) else []
print(sorted({key for row in rows if isinstance(row, dict) for key in row}) or "no sessions")')
  fail "claude $CLAUDE_VERSION: \`claude agents --json\` never listed the running session $SESSION_ID under \"sessionId\" (keys seen: $SEEN; screen: $(printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -n 4))"
fi

printf '%s' "$ENTRY" | python3 -c 'import json, sys
row = json.load(sys.stdin)
ok = isinstance(row.get("pid"), int) and isinstance(row.get("status"), str) and row.get("sessionId")
sys.exit(0 if ok else 1)' \
  || fail "claude $CLAUDE_VERSION: the listing entry lacks an integer pid, a string status, or sessionId: $ENTRY"
PROCESS_PID=$(who_field "$ENTRY" pid)
kill -0 "$PROCESS_PID" 2>/dev/null || fail "claude $CLAUDE_VERSION: the listed pid $PROCESS_PID is not a running process"
printf 'ok - claude %s: `claude agents --json` lists the running session under sessionId with pid and status\n' "$CLAUDE_VERSION"

WHO=$(who_json) || fail "claude $CLAUDE_VERSION: fm-who failed for the fixture leader"
[ "$(who_field "$WHO" presence)" = open-not-listening ] \
  || fail "claude $CLAUDE_VERSION: a running leader under a stale lock must read open-not-listening, got: $WHO"
[ "$(who_field "$WHO" process pid)" = "$PROCESS_PID" ] \
  || fail "claude $CLAUDE_VERSION: fm-who named a different process than the listing: $WHO"
[ "$(who_field "$WHO" can_receive)" = False ] \
  || fail "claude $CLAUDE_VERSION: a stale lock still means nothing will start the leader's turn: $WHO"
printf 'ok - claude %s: fm-who reports the running leader open-not-listening and names its process\n' "$CLAUDE_VERSION"

# The control that keeps the check above from passing vacuously: end the
# session and the same fixture must read not-running.
tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
i=0
while [ "$i" -lt 30 ] && [ -n "$(listing_entry)" ]; do
  sleep 1
  i=$((i + 1))
done
[ -z "$(listing_entry)" ] || fail "claude $CLAUDE_VERSION: the session $SESSION_ID was still listed 30 s after its terminal ended"
WHO=$(who_json) || fail "claude $CLAUDE_VERSION: fm-who failed after the session ended"
[ "$(who_field "$WHO" presence)" = not-running ] \
  || fail "claude $CLAUDE_VERSION: an ended session under a stale lock must read not-running, got: $WHO"
pass "claude $CLAUDE_VERSION: fm-who tells a running leader from a stopped one through the real session listing"
