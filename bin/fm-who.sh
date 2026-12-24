#!/usr/bin/env bash
# fm-who.sh - resolve a Firstmate role to its durable home and live identity.
#
# This is a read-only role lookup. It reads task records, lock/readiness state,
# and, when available, the lock holder's own Claude session metadata. It never
# searches a peer list or changes a home.
#
# Usage:
#   fm-who.sh [--json] [--no-sessions] <big-boss|leader-*|fm-<task-id>|<task-id>|<session-name>>
#
# A role that no Firstmate record names is looked up in the registry of plain
# agent sessions (bin/fm-session-lib.sh), and resolves as kind "session" when
# one registered under that name. --no-sessions skips that lookup. For a
# session, can_receive is true when its recorded harness process is running,
# false when it is not, and "unknown" when no process was recorded.
#
# A registered session and a worker are ONE target when they are the same agent:
# the worker's record names the session it adopted (bin/fm-control.sh adopt), or
# Herdr's registration for the pane the record names holds the session's id
# (bin/fm-adopt-lib.sh owns the test). A name that two different agents answer to
# stays ambiguous.
#
# For a leader, `live` and `pid` describe the home's session lock, and
# `can_receive` says the lock is held and the wake consumer's heartbeat is
# healthy. That alone does not prove anything would start the leader's turn: a
# watcher left over from an earlier turn keeps the heartbeat fresh. So `loop`
# carries the judgement of bin/fm-rollover-coverage-lib.sh ({state, reason};
# state is on, off, mid-turn or not-needed), and `presence` is `listening` only
# when can_receive is true AND the loop is on or mid-turn. `process` is the
# running Claude session that holds the session id recorded beside the lock
# (state/.lock-session), found with `claude agents --json` in every Claude
# config dir in use. The other presence values are `open-not-listening`
# (running, but nothing will start its turn: a leader resumed after a restart
# that has not taken a turn yet, or one whose Stop hook no longer waits),
# `not-running` (no Claude process holds the recorded session and the lock is
# not held), and `unknown` (everything else, so a leader on another harness with
# a free lock too). A `not-running` leader also carries `open_leaders`, one role
# name for each other home whose leader is open: its recorded session is in the
# same listing, or, on another harness, its lock holder is alive. Without jq, or
# when the judgement cannot be made, `loop` and `open_leaders` are left out and
# `presence` follows can_receive alone.
#
# For a worker, `process` is the Claude session found by the agent pid in its
# endpoint, and `task_setup` says whether that process carries the worker's task
# environment (FM_TASK_INBOX, by name only, never a value). A worker that runs
# without it, the shape Herdr leaves after reopening a plain `claude --resume`,
# reads `open-not-listening` like a resumed leader; one that carries it reads
# `listening`; a worker whose process or environment cannot be read is `unknown`.
#
# Exit status is 0 for one resolved role, 1 for unknown roles, and 2 for an
# ambiguous selector. The JSON object goes to stdout and the human summary to
# stderr so callers can consume either surface without losing the other.
set -euo pipefail
# The role lookup is intentionally read-only.

SCRIPT_PATH=${BASH_SOURCE[0]}
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 1
  SCRIPT_TARGET=$(readlink "$SCRIPT_PATH") || exit 1
  case "$SCRIPT_TARGET" in
    /*) SCRIPT_PATH=$SCRIPT_TARGET ;;
    *) SCRIPT_PATH="$SCRIPT_DIR/$SCRIPT_TARGET" ;;
  esac
done
SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 1
FM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=bin/fm-leader-label-lib.sh
. "$SCRIPT_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-worker-label-lib.sh
. "$SCRIPT_DIR/fm-worker-label-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-session-lib.sh
. "$SCRIPT_DIR/fm-session-lib.sh"
# shellcheck source=bin/fm-adopt-lib.sh
. "$SCRIPT_DIR/fm-adopt-lib.sh"

die() { printf 'fm-who: %s\n' "$*" >&2; exit 1; }

usage() {
  cat >&2 <<'EOF'
usage: fm-who.sh [--json] [--no-sessions] <big-boss|leader-*|fm-<task-id>|<task-id>|<session-name>>
EOF
  exit 1
}

real_dir() {
  CDPATH='' cd -- "$1" 2>/dev/null && pwd -P
}

state_home_from_task_inbox() {
  local inbox=${1%/}
  case "$inbox" in
    */state/*.inbox) real_dir "${inbox%/*}"/.. ;;
    *) return 1 ;;
  esac
}

root_from_parent() {
  local home=$1 marker parent depth=0 seen='|'
  home=$(real_dir "$home") || return 1
  while [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; do
    marker="$home/.fm-secondmate-parent"
    fm_secondmate_parent_record_parse "$marker" || return 1
    case "$FM_SECONDMATE_PARENT_ROUTE" in
      remote) break ;;
      local)
        parent=$(real_dir "$FM_SECONDMATE_PARENT_HOME") || return 1
        case "|$seen|" in *"|$parent|"*) return 1 ;; esac
        seen="${seen}${parent}|"
        home=$parent
        depth=$((depth + 1))
        [ "$depth" -le 32 ] || return 1
        ;;
      *) return 1 ;;
    esac
  done
  printf '%s\n' "$home"
}

resolve_root() {
  local candidate current marker
  current=$(pwd -P)
  while [ "$current" != / ]; do
    marker="$current/.fm-secondmate-parent"
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      fm_secondmate_parent_record_parse "$marker" || return 1
      case "$FM_SECONDMATE_PARENT_ROUTE" in
        local) root_from_parent "$current"; return 0 ;;
        remote) printf '%s\n' "$current"; return 0 ;;
      esac
    fi
    [ "$current" = "$(dirname "$current")" ] && break
    current=$(dirname "$current")
  done
  if [ -n "${FM_MAIN_HOME:-}" ]; then
    real_dir "$FM_MAIN_HOME" || return 1
    return 0
  fi
  if [ -n "${FM_TASK_INBOX:-}" ] && candidate=$(state_home_from_task_inbox "$FM_TASK_INBOX"); then
    root_from_parent "$candidate"
    return 0
  fi
  if [ -n "${FM_HOME:-}" ] && [ -d "$FM_HOME" ]; then
    candidate=$(real_dir "$FM_HOME") || return 1
    FM_HOME="$candidate"
    root_from_parent "$candidate"
    return 0
  fi
  real_dir "$FM_ROOT"
}

add_state() {
  local candidate=$1 existing
  [ -d "$candidate" ] || return 0
  candidate=$(real_dir "$candidate") || return 0
  for existing in ${STATE_DIRS[@]+"${STATE_DIRS[@]}"}; do
    [ "$existing" = "$candidate" ] && return 0
  done
  STATE_DIRS+=("$candidate")
}

meta_value() {
  local meta=$1 key=$2 line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*) value=${line#*=} ;;
    esac
  done < "$meta"
  printf '%s' "$value"
}

discover_states() {
  local root=$1 state meta kind home i=0
  STATE_DIRS=()
  add_state "$root/state"
  while [ "$i" -lt "${#STATE_DIRS[@]}" ]; do
    state=${STATE_DIRS[$i]}
    i=$((i + 1))
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      kind=$(meta_value "$meta" kind)
      [ "$kind" = secondmate ] || continue
      home=$(meta_value "$meta" home)
      [ -n "$home" ] || continue
      add_state "$home/state"
    done
  done
}

herdr_live_label() {
  local meta=$1 backend session workspace tab
  [ -f "$meta" ] || return 1
  backend=$(meta_value "$meta" backend)
  [ "$backend" = herdr ] || return 1
  type -t fm_backend_herdr_tab_label >/dev/null 2>&1 || fm_backend_source herdr >/dev/null 2>&1 || return 1
  session=$(meta_value "$meta" herdr_session)
  workspace=$(meta_value "$meta" herdr_workspace_id)
  tab=$(meta_value "$meta" herdr_tab_id)
  [ -n "$session" ] && [ -n "$workspace" ] && [ -n "$tab" ] || return 1
  fm_backend_herdr_tab_label "$session" "$workspace" "$tab"
}

candidate_lines() {
  local root=$1 state meta id kind home label owner_home live_label
  printf 'leader\tbig-boss\t%s\t%s\t-\t-\n' "$root" "$root/state"
  printf 'leader\tfirstmate\t%s\t%s\t-\t-\n' "$root" "$root/state"
  for state in ${STATE_DIRS[@]+"${STATE_DIRS[@]}"}; do
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      id=${meta##*/}
      id=${id%.meta}
      kind=$(meta_value "$meta" kind)
      home=$(meta_value "$meta" home)
      [ -n "$home" ] || home=${state%/state}
      home=$(real_dir "$home" 2>/dev/null || printf '%s' "$home")
      if [ "$kind" = secondmate ]; then
        label=$(fm_leader_label_of_meta "$meta")
        [ -n "$label" ] || continue
        printf 'leader\t%s\t%s\t%s\t%s\t%s\n' "$label" "$home" "$home/state" "$id" "$meta"
        [ "$label" = "$id" ] || printf 'leader\t%s\t%s\t%s\t%s\t%s\n' "$id" "$home" "$home/state" "$id" "$meta"
        live_label=$(herdr_live_label "$meta" 2>/dev/null || true)
        if [ -n "$live_label" ] && [ "$live_label" != "$label" ] && [ "$live_label" != "$id" ]; then
          printf 'leader\t%s\t%s\t%s\t%s\t%s\n' "$live_label" "$home" "$home/state" "$id" "$meta"
        fi
      else
        owner_home=${state%/state}
        # The label the worker was launched with, the legacy fm-<id> spelling
        # (accepted for every worker), and the bare task id.
        label=$(fm_worker_label_of_meta "$meta")
        printf 'child\t%s\t%s\t%s\t%s\t%s\n' "$label" "$owner_home" "$state" "$id" "$meta"
        [ "$label" = "$FM_WORKER_LABEL_LEGACY_PREFIX$id" ] || printf 'child\t%s%s\t%s\t%s\t%s\t%s\n' "$FM_WORKER_LABEL_LEGACY_PREFIX" "$id" "$owner_home" "$state" "$id" "$meta"
        printf 'child\t%s\t%s\t%s\t%s\t%s\n' "$id" "$owner_home" "$state" "$id" "$meta"
        live_label=$(herdr_live_label "$meta" 2>/dev/null || true)
        if [ -n "$live_label" ] && [ "$live_label" != "$label" ] && [ "$live_label" != "$FM_WORKER_LABEL_LEGACY_PREFIX$id" ] && [ "$live_label" != "$id" ]; then
          printf 'child\t%s\t%s\t%s\t%s\t%s\n' "$live_label" "$owner_home" "$state" "$id" "$meta"
        fi
      fi
    done
  done
}

# A plain agent session that registered itself with fm-session. Prints the same
# JSON shape as emit_json and the human line on stderr; fails when no session
# is registered under <name>.
resolve_session() {  # <name>
  local name=$1 registry meta pid can session_id harness cwd
  fm_session_name_valid "$name" || return 1
  registry=$(fm_session_registry_dir)
  meta=$(fm_session_meta_path "$registry" "$name")
  [ -f "$meta" ] || return 1
  pid=$(fm_session_meta_get "$meta" pid)
  session_id=$(fm_session_meta_get "$meta" session_id)
  harness=$(fm_session_meta_get "$meta" harness)
  cwd=$(fm_session_meta_get "$meta" cwd)
  case "$pid" in
    ''|*[!0-9]*) can=unknown; pid= ;;
    *) if fm_session_pid_alive "$pid"; then can=true; else can=false; fi ;;
  esac
  python3 -c '
import json, sys
name, state, meta, pid, can, session_id, harness, cwd = sys.argv[1:9]
json.dump({
    "schema": "fm-who.v1", "role": name, "resolved_role": name, "kind": "session",
    "task_id": name, "leader": None, "home": None, "state": state, "meta": meta,
    "pid": int(pid) if pid.isdigit() else None,
    "live": None if can == "unknown" else can == "true",
    "session_id": session_id or None, "harness": harness or None, "cwd": cwd or None,
    "can_receive": "unknown" if can == "unknown" else can == "true",
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
' "$name" "$registry" "$meta" "$pid" "$can" "$session_id" "$harness" "$cwd"
  printf 'fm-who: session %s harness=%s pid=%s session=%s cwd=%s can_receive=%s\n' \
    "$name" "${harness:-unknown}" "${pid:-unknown}" "${session_id:-unknown}" "${cwd:-unknown}" "$can" >&2
}

# Every Claude config dir in use: ~/.claude, $CLAUDE_CONFIG_DIR, and each
# ~/.claude-<suffix> that holds a settings.json - the set
# bin/fm-install-agent-tools.sh installs hooks into. FM_WHO_CLAUDE_CONFIG_DIRS
# (colon-separated; tests and labs) replaces the discovery.
claude_config_dirs() {
  local dir seen='|'
  if [ -n "${FM_WHO_CLAUDE_CONFIG_DIRS:-}" ]; then
    printf '%s\n' "$FM_WHO_CLAUDE_CONFIG_DIRS" | tr ':' '\n'
    return 0
  fi
  for dir in "$HOME/.claude" "${CLAUDE_CONFIG_DIR:-}" "$HOME"/.claude-*; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    [ "$dir" = "$HOME/.claude" ] || [ "$dir" = "${CLAUDE_CONFIG_DIR:-}" ] || [ -f "$dir/settings.json" ] || continue
    dir=$(real_dir "$dir") || continue
    case "$seen" in *"|$dir|"*) continue ;; esac
    seen="$seen$dir|"
    printf '%s\n' "$dir"
  done
}

# The running Claude sessions of every config dir in use, one
# "<config-dir><TAB><claude agents --json>" line per dir. `claude agents --json`
# lists only the sessions of the config dir it runs with, so a leader on
# another account (CLAUDE_CONFIG_DIR=~/.claude-personal-2) is invisible to a
# single call.
claude_agents_lines() {
  local dir
  # Each listing is bounded so one hung call cannot hang a status read. A dir
  # that gives no answer is still emitted, with an empty listing, so emit_json
  # can tell "no session holds it" from "a dir could not be checked".
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    printf '%s\t%s\n' "$dir" "$(fm_session_claude_agents_json "$dir" "${FM_WHO_CLAUDE_AGENTS_TIMEOUT:-10}")"
  done < <(claude_config_dirs)
}

# Whether the listing lines carry the session (or, without one, the pid) this
# lookup is about.
agents_hold_target() {  # <agents-lines> <session-id> <pid>
  # Not a pipe: grep -q stops at its first match, and under pipefail a writer
  # cut off by that would turn a match in a large listing into a miss.
  if [ -n "$2" ]; then
    grep -qF -- "$2" <<<"$1"
  else
    grep -Eq "\"pid\" *: *$3([^0-9]|\$)" <<<"$1"
  fi
}

emit_json() {
  local status=${1-} role=${2-} kind=${3-} resolved=${4-} task_id=${5-} leader=${6-} home=${7-} state=${8-} meta=${9-} readiness=${10-} session_id=${11-} agents=${12-} record_label=${13-} herdr_label=${14-} task_setup=${15-}
  local payload_file rc
  payload_file=$(mktemp "${TMPDIR:-/tmp}/fm-who-payload.XXXXXX") || return 1
  if ! printf '%s\0%s' "$readiness" "$agents" > "$payload_file"; then
    rm -f "$payload_file"
    return 1
  fi
  if python3 - "$status" "$role" "$kind" "$resolved" "$task_id" "$leader" "$home" "$state" "$meta" "$session_id" "$record_label" "$herdr_label" "$payload_file" "$task_setup" <<'PY'
import json
import sys
from pathlib import Path

status, role, kind, resolved, task_id, leader, home, state, meta, session_id, record_label, herdr_label, payload_path, task_setup = sys.argv[1:15]
ready_raw, agents_raw = Path(payload_path).read_bytes().split(b"\0", 1)
ready_raw = ready_raw.decode("utf-8", errors="replace")
agents_raw = agents_raw.decode("utf-8", errors="replace")
try:
    readiness = json.loads(ready_raw) if ready_raw else None
except json.JSONDecodeError:
    readiness = None

pid = None
can_receive = "unknown"
live = None
if isinstance(readiness, dict):
    lock = readiness.get("lock") or {}
    pid = lock.get("pid")
    lock_state = lock.get("state")
    live = True if lock_state == "held" else False if lock_state in {"free", "stale"} else None
    can_receive = readiness.get("can_receive", "unknown")

session_name = None
matched_session_id = None
process = None
scanned = False

def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)

# One "<config-dir>\t<claude agents --json>" line per Claude config dir.
# Claude Code prints the session id as "sessionId"; the snake_case spellings
# are kept for older or other producers.
rows = []
incomplete = False
for line in agents_raw.splitlines():
    config_dir, _, payload = line.partition("\t")
    try:
        parsed = json.loads(payload)
    except json.JSONDecodeError:
        # A config dir that gave no usable listing: its sessions are unknown.
        incomplete = True
        continue
    scanned = True
    for item in walk(parsed):
        if "pid" in item or "process_id" in item:
            rows.append((config_dir, item))

def item_session_of(item):
    return item.get("sessionId") or item.get("session_id") or item.get("id")

# The recorded session id is the stronger identity: a lock pid can be stale or
# reused, a running process that still holds the recorded session cannot.
match = None
for config_dir, item in rows:
    if session_id and str(item_session_of(item)) == str(session_id):
        match = (config_dir, item)
        break
if match is None:
    for config_dir, item in rows:
        if pid is not None and str(item.get("pid") or item.get("process_id")) == str(pid):
            match = (config_dir, item)
            break
if match is not None:
    config_dir, item = match
    matched_session_id = item_session_of(item)
    session_name = (item.get("session_name") or item.get("name") or
                    item.get("display_name") or item.get("title"))
    process = {
        "pid": item.get("pid") or item.get("process_id"),
        "session_id": matched_session_id,
        "status": item.get("status"),
        "config_dir": config_dir or None,
    }

# presence answers "is the leader there, and will a request start its turn":
#   listening           the home's wake consumer is healthy (can_receive true);
#                       honest_leader lowers this when nothing would wake it
#   open-not-listening  a Claude process holds the recorded session, but nothing
#                       will start its turn (lock stale or watcher down)
#   not-running         every Claude config dir answered and none holds the
#                       recorded session, and the lock is not held
#   unknown             anything else, including a non-Claude leader and a
#                       config dir that could not be checked
presence = None
if kind == "leader" and status == "ok":
    lock_state = ((readiness or {}).get("lock") or {}).get("state") if isinstance(readiness, dict) else None
    if can_receive is True:
        presence = "listening"
    elif process is not None:
        presence = "open-not-listening"
    elif session_id and scanned and not incomplete and lock_state in {"free", "stale"}:
        presence = "not-running"
    else:
        presence = "unknown"
elif kind == "child" and status == "ok":
    # A worker's turn starts by itself only when it runs with its task setup
    # (FM_TASK_INBOX in its environment, and with it the per-task hooks): a
    # worker Herdr reopened with a plain `claude --resume` runs without it, so a
    # steering record waits for someone to type in its tab.
    agent_state = readiness.get("agent_state") if isinstance(readiness, dict) else None
    if agent_state in {"dead", "missing"}:
        presence = "not-running"
    elif process is not None and task_setup == "true":
        presence = "listening"
    elif process is not None and task_setup == "false":
        presence = "open-not-listening"
    else:
        presence = "unknown"

if status == "ok":
    result = {
        "schema": "fm-who.v1",
        "role": role,
        "resolved_role": resolved,
        "kind": kind,
        "task_id": task_id or None,
        "leader": leader or None,
        "home": home,
        "state": state,
        "meta": meta or None,
        "pid": pid,
        "live": live,
        "session_id": session_id or matched_session_id,
        "session_name": session_name,
        "can_receive": can_receive,
        "presence": presence,
        "process": process,
        "task_setup": {"true": True, "false": False}.get(task_setup) if kind == "child" else None,
        "readiness": readiness,
        "identity": {
            "record_label": record_label or None,
            "herdr_label": herdr_label or None,
            "status": "disagreement" if record_label and herdr_label and record_label != herdr_label else "match",
        },
    }
else:
    result = {
        "schema": "fm-who.v1",
        "role": role,
        "outcome": status,
        "candidates": json.loads(resolved) if resolved else [],
    }
json.dump(result, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
  then
    rc=0
  else
    rc=$?
  fi
  rm -f "$payload_file"
  return "$rc"
}

# The harness a leader runs: Claude when a Claude process holds its session,
# else what its record, its lock holder or its primary registration says.
# Prints nothing when none of them does.
leader_harness() {  # <has-process> <meta> <state> <lock-state> <lock-pid>
  local harness=''
  if [ "$1" = true ]; then
    printf 'claude'
    return 0
  fi
  [ -z "$2" ] || harness=$(fm_meta_get "$2" harness)
  if [ -z "$harness" ] && [ "$4" = held ] && [ -n "$5" ]; then
    harness=$("$SCRIPT_DIR/fm-harness.sh" ancestry "$5" 2>/dev/null || true)
    harness=${harness#* }
    [ "$harness" != unknown ] || harness=''
  fi
  [ -n "$harness" ] || harness=$(fm_meta_get "$3/.primary-control" harness)
  printf '%s' "$harness"
}

# bin/fm-rollover-coverage-lib.sh's judgement of one home, as
# "<loop><TAB><reason>". In a subshell, because the libraries it loads set
# globals and replace fm_session_pid_alive, and only for a home that has its
# state directory, because loading them would create a missing one.
leader_coverage() {  # <home> <session-status> <harness> <session-id> <readiness-json>
  (
    set +e
    [ -d "$1/state" ] || exit 1
    unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE CONFIG
    # shellcheck disable=SC2030 # this subshell judges another home
    export FM_HOME="$1"
    STATE="$1/state"
    # shellcheck source=bin/fm-rollover-coverage-lib.sh
    . "$SCRIPT_DIR/fm-rollover-coverage-lib.sh" || exit 1
    fm_coverage_loop "$1" "$2" "$3" "$4" "$5"
    [ -n "$FM_COVERAGE_LOOP" ] || exit 1
    printf '%s\t%s' "$FM_COVERAGE_LOOP" "$FM_COVERAGE_LOOP_REASON"
  )
}

# The other leaders that are open, one role name per home: its first row. A
# Claude home is read from the listing this run already has; a home on another
# harness by its lock holder.
open_leaders() {  # <agents-lines> <home-asked-about>
  local kind role home state _task meta sid pid harness seen="|$2|"
  while IFS=$'\t' read -r kind role home state _task meta; do
    [ "$kind" = leader ] || continue
    case "$seen" in *"|$home|"*) continue ;; esac
    seen="$seen$home|"
    [ "$meta" != - ] || meta=''
    sid=''
    if [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ]; then
      sid=$(sed -n '1p' "$state/.lock-session" 2>/dev/null || true)
    fi
    if [ -n "$sid" ] && agents_hold_target "$1" "$sid" ''; then
      printf '%s\n' "$role"
      continue
    fi
    pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
    fm_session_pid_alive "$pid" || continue
    harness=$(leader_harness false "$meta" "$state" held "$pid")
    case "$harness" in
      ''|claude) ;;
      *) printf '%s\n' "$role" ;;
    esac
  done <<<"$CANDIDATES"
}

# A leader's JSON with `loop` added and `presence` made to match it, plus
# `open_leaders` when it is not running. Prints the JSON unchanged without jq or
# when the loop cannot be judged.
honest_leader() {  # <who-json> <home> <state> <meta> <agents-lines>
  local who=$1 has_process status sid lock lock_pid harness ready judged out open
  if ! command -v jq >/dev/null 2>&1; then
    printf '%s' "$who"
    return 0
  fi
  IFS=$'\t' read -r has_process status sid lock lock_pid <<EOF
$(printf '%s' "$who" | jq -r '
  [(.process != null), .process.status, .session_id, .readiness.lock.state, .readiness.lock.pid]
  | map(if . == null or . == "" then "-" else tostring end) | @tsv' 2>/dev/null)
EOF
  [ "$sid" != - ] || sid=''
  [ "$lock_pid" != - ] || lock_pid=''
  case "$status" in idle|busy) ;; *) status=unknown ;; esac
  harness=$(leader_harness "$has_process" "$4" "$3" "$lock" "$lock_pid")
  ready=$(printf '%s' "$who" | jq -c '.readiness // null' 2>/dev/null || true)
  judged=$(leader_coverage "$2" "$status" "$harness" "$sid" "$ready" 2>/dev/null || true)
  if [ -z "$judged" ] || ! out=$(printf '%s' "$who" | jq -c \
    --arg loop "${judged%%$'\t'*}" --arg reason "${judged#*$'\t'}" --arg harness "$harness" '
      .loop = {state: $loop, reason: $reason}
      | if .presence == "listening" and $loop != "on" and $loop != "mid-turn" then
          .presence = (if .process != null then "open-not-listening" else "unknown" end)
        elif .presence == "not-running" and $harness != "" and $harness != "claude" then
          .presence = "unknown"
        else . end' 2>/dev/null); then
    printf '%s' "$who"
    return 0
  fi
  if [ "$(printf '%s' "$out" | jq -r '.presence // empty' 2>/dev/null)" = not-running ]; then
    open=$(open_leaders "$5" "$2")
    out=$(printf '%s' "$out" | jq -c --arg open "$open" \
      '.open_leaders = ($open | split("\n") | map(select(length > 0)))' 2>/dev/null || printf '%s' "$out")
  fi
  printf '%s' "$out"
}

NO_SESSIONS=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) shift ;;
    --no-sessions) NO_SESSIONS=1; shift ;;
    -h|--help) usage ;;
    --*) usage ;;
    *) break ;;
  esac
done
[ "$#" -eq 1 ] || usage
ROLE=$1

ROOT=$(resolve_root) || die "could not resolve a Firstmate home"
ROOT=$(real_dir "$ROOT") || die "Firstmate home is unavailable: $ROOT"
discover_states "$ROOT"

matches=()
# Kept for open_leaders: candidate_lines asks Herdr once per task record.
CANDIDATES=$(candidate_lines "$ROOT")
while IFS=$'\t' read -r kind resolved home state task_id meta; do
  [ -n "$resolved" ] || continue
  case "$resolved" in
    "$ROLE") matches+=("$kind"$'\t'"$resolved"$'\t'"$home"$'\t'"$state"$'\t'"$task_id"$'\t'"$meta") ;;
  esac
done <<<"$CANDIDATES"

if [ "${#matches[@]}" -eq 0 ] && [ "$NO_SESSIONS" -eq 0 ] && resolve_session "$ROLE"; then
  exit 0
fi

# Whether every fleet candidate that matched $ROLE is the very agent the plain
# session registered under that name: each is a worker whose record says it took
# that session over, or whose Herdr pane holds that session's id
# (bin/fm-adopt-lib.sh owns the test). A name that two DIFFERENT agents answer to
# stays a collision.
matches_are_the_registered_session() {
  local m kind _resolved _home _state _task meta
  for m in "${matches[@]}"; do
    IFS=$'\t' read -r kind _resolved _home _state _task meta <<<"$m"
    [ "$kind" = child ] && [ -n "$meta" ] && [ "$meta" != - ] || return 1
    fm_adopt_same_target "$meta" "$ROLE" || return 1
  done
}

# A registered session that shares a name with a fleet role or worker label is
# a collision, never a quiet win for either side: a custom worker prefix
# (config/worker-name-prefix) puts worker labels in the session name space, and
# fm-ask would otherwise deliver a request to whichever it found first. The one
# exception is a worker and a session that are the same agent: a session the
# captain restarted in a new pane and a task adopted onto it answer to both names
# (tab label, session name, worker label) and are ONE target.
COLLAPSED_SESSION_ID=
if [ "${#matches[@]}" -ge 1 ] && [ "$NO_SESSIONS" -eq 0 ] && fm_session_name_valid "$ROLE" &&
  [ -f "$(fm_session_meta_path "$(fm_session_registry_dir)" "$ROLE")" ]; then
  if matches_are_the_registered_session; then
    COLLAPSED_SESSION_ID=$(fm_session_meta_get "$(fm_session_meta_path "$(fm_session_registry_dir)" "$ROLE")" session_id)
  else
    matches+=("session"$'\t'"$ROLE"$'\t'"-"$'\t'"-"$'\t'"-"$'\t'"-")
  fi
fi

if [ "${#matches[@]}" -eq 0 ]; then
  suggestions=()
  while IFS=$'\t' read -r kind resolved home state task_id meta; do
    [ -n "$resolved" ] || continue
    role_normalized=${ROLE//_/-}
    role_lower=$(printf '%s' "$ROLE" | tr '[:upper:]' '[:lower:]')
    resolved_lower=$(printf '%s' "$resolved" | tr '[:upper:]' '[:lower:]')
    if [ "$role_normalized" = "$resolved" ] || [ "$role_lower" = "$resolved_lower" ]; then
      suggestions+=("$resolved")
    fi
  done < <(candidate_lines "$ROOT")
  suggestion_text=
  if [ "${#suggestions[@]}" -gt 0 ]; then
    suggestion_text="; near match: ${suggestions[*]}"
  fi
  emit_json unknown "$ROLE" "" "[]" "" "" "" "" "" "" ""
  printf 'fm-who: unknown role %s%s\n' "$ROLE" "$suggestion_text" >&2
  exit 1
fi

if [ "${#matches[@]}" -gt 1 ]; then
  candidate_json=$(printf '%s\n' "${matches[@]}" | python3 -c 'import json,sys
rows=[]
for line in sys.stdin:
    fields=line.rstrip("\n").split("\t")
    rows.append({"kind":fields[0],"role":fields[1],"home":fields[2],"state":fields[3],"task_id":fields[4] or None})
print(json.dumps(rows,separators=(",",":")))')
  emit_json ambiguous "$ROLE" "" "$candidate_json" "" "" "" "" "" "" ""
  printf 'fm-who: role %s is ambiguous:\n' "$ROLE" >&2
  printf '%s\n' "${matches[@]}" | while IFS=$'\t' read -r kind resolved home state task_id meta; do
    printf '  %s %s home=%s task=%s\n' "$kind" "$resolved" "$home" "${task_id:-none}"
  done
  exit 2
fi

# The matched record's firstmate home goes in TARGET_HOME, never HOME: HOME is
# the environment's own variable, and every child this script starts (the herdr
# client locates its session socket under it) would inherit the record's home.
IFS=$'\t' read -r KIND RESOLVED TARGET_HOME STATE TASK_ID META <<<"${matches[0]}"
[ "$TASK_ID" = - ] && TASK_ID=
[ "$META" = - ] && META=
SESSION_ID=
if [ "$KIND" = child ]; then
  CHILD_BACKEND=$(fm_backend_of_meta "$META")
  CHILD_TARGET=$(fm_backend_target_of_meta "$META")
  CHILD_AGENT_STATE=missing
  CHILD_CAN_RECEIVE=false
  if [ -n "$CHILD_TARGET" ] &&
    fm_backend_target_exists "$CHILD_BACKEND" "$CHILD_TARGET" "$RESOLVED" 2>/dev/null; then
    CHILD_AGENT_STATE=$(fm_backend_agent_state "$CHILD_BACKEND" "$CHILD_TARGET" 2>/dev/null || printf 'unknown')
    case "$CHILD_AGENT_STATE" in
      alive|unverified) CHILD_CAN_RECEIVE=true ;;
    esac
  fi
  CHILD_PID=
  if [ -n "$CHILD_TARGET" ]; then
    CHILD_PID=$(fm_backend_agent_pids "$CHILD_BACKEND" "$CHILD_TARGET" 2>/dev/null | sed -n '1p' || true)
  fi
  READY=$(python3 - "$CHILD_BACKEND" "$CHILD_TARGET" "$CHILD_AGENT_STATE" "$CHILD_CAN_RECEIVE" "$CHILD_PID" <<'PY'
import json
import sys

backend, target, agent_state, can_receive, pid = sys.argv[1:]
lock = {"state": "held" if pid else "free"}
if pid.isdigit():
    lock["pid"] = int(pid)
print(json.dumps({
    "schema": "fm-who-readiness.v1",
    "can_receive": can_receive == "true",
    "agent_state": agent_state,
    "backend": backend,
    "target": target or None,
    "lock": lock,
}, separators=(",", ":")))
PY
  )
else
  READY=$(FM_HOME="$TARGET_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-inbox.sh" ready 2>/dev/null || true)
  if [ -f "$STATE/.lock-session" ] && [ ! -L "$STATE/.lock-session" ]; then
    SESSION_ID=$(sed -n '1p' "$STATE/.lock-session")
  fi
fi
[ -z "$COLLAPSED_SESSION_ID" ] || SESSION_ID=$COLLAPSED_SESSION_ID
AGENTS_JSON=
READY_PID=$(printf '%s' "$READY" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("lock", {}).get("pid") or "")
except json.JSONDecodeError:
    print("")' 2>/dev/null || true)
if { [ -n "$READY_PID" ] || { [ "$KIND" = leader ] && [ -n "$SESSION_ID" ]; }; } && command -v claude >/dev/null 2>&1; then
  agents_started=$SECONDS
  AGENTS_JSON=$(claude_agents_lines)
  # The listing is a snapshot of Claude's own session files while the sessions
  # rewrite them: a live lab run once read a running worker's process as absent
  # for one call and present for the next. A miss is therefore asked once more
  # before it can read as "no such process", unless the first pass was already
  # slow, so a hung listing is never paid for twice.
  if ! agents_hold_target "$AGENTS_JSON" "$SESSION_ID" "$READY_PID" && [ $((SECONDS - agents_started)) -le 3 ]; then
    sleep 1
    AGENTS_JSON=$(claude_agents_lines)
  fi
fi
LEADER=
if [ "$KIND" = child ]; then
  if [ "$TARGET_HOME" = "$ROOT" ]; then
    LEADER=big-boss
  else
    while IFS=$'\t' read -r _leader_kind _leader_role _leader_home _leader_state _leader_id _leader_meta; do
      if [ "$_leader_home" = "$TARGET_HOME" ]; then
        LEADER=$_leader_role
        break
      fi
    done < <(candidate_lines "$ROOT" | awk -F '\t' '$1 == "leader" {print $0}')
  fi
fi
RECORD_LABEL=
HERDR_LABEL=
if [ "$KIND" = child ]; then
  RECORD_LABEL=$(fm_worker_label_of_meta "$META")
elif [ -n "$META" ]; then
  RECORD_LABEL=$(fm_leader_label_of_meta "$META")
fi
[ -z "$META" ] || HERDR_LABEL=$(herdr_live_label "$META" 2>/dev/null || true)
TASK_SETUP=unknown
if [ "$KIND" = child ] && [ -n "${CHILD_PID:-}" ]; then
  # Sourced here, not at the top: bin/fm-agent-process-lib.sh pulls in the
  # session-lock library, whose fm_session_pid_alive would replace the registry
  # library's for the plain-session lookup above.
  declare -F fm_agent_process_task_setup >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-agent-process-lib.sh
    . "$SCRIPT_DIR/fm-agent-process-lib.sh"
  }
  TASK_SETUP=$(fm_agent_process_task_setup "$CHILD_PID")
fi
WHO_JSON=$(emit_json ok "$ROLE" "$KIND" "$RESOLVED" "$TASK_ID" "$LEADER" "$TARGET_HOME" "$STATE" "$META" "$READY" "$SESSION_ID" "$AGENTS_JSON" "$RECORD_LABEL" "$HERDR_LABEL" "$TASK_SETUP")
if [ "$KIND" = leader ]; then
  WHO_JSON=$(honest_leader "$WHO_JSON" "$TARGET_HOME" "$STATE" "$META" "$AGENTS_JSON")
fi
printf '%s\n' "$WHO_JSON"
printf '%s' "$WHO_JSON" | python3 -c 'import json, sys
kind, role, home, task_id, session_id, record_label, herdr_label = sys.argv[1:8]
raw = sys.stdin.read()
try:
    who = json.loads(raw) if raw else {}
except json.JSONDecodeError:
    who = {}
ready = who.get("readiness") or {}
lock = ready.get("lock") or {}
pid = lock.get("pid")
identity = "match"
if record_label and herdr_label and record_label != herdr_label:
    identity = "disagreement(record=%s herdr=%s)" % (record_label, herdr_label)
presence = ""
if who.get("presence"):
    presence = " presence=%s" % who["presence"]
    proc = who.get("process") or {}
    if proc.get("pid"):
        presence += " process=%s(%s)" % (proc["pid"], proc.get("status") or "unknown")
if who.get("loop"):
    presence += " loop=%s" % who["loop"].get("state")
print("fm-who: %s %s home=%s pid=%s session=%s can_receive=%s%s identity=%s" %
      (kind, role, home, pid if pid is not None else "unknown",
       session_id or "unknown", ready.get("can_receive", "unknown"), presence, identity))
if identity.startswith("disagreement"):
    print("fm-who: running Claude session rename command: /rename %s" % record_label)
' "$KIND" "$RESOLVED" "$TARGET_HOME" "$TASK_ID" "$SESSION_ID" "$RECORD_LABEL" "$HERDR_LABEL" >&2
