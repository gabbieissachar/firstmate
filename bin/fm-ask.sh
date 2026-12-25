#!/usr/bin/env bash
# fm-ask.sh - durable peer requests between Firstmate leaders and children,
# and to plain agent sessions that registered with bin/fm-session.sh.
#
# Usage:
#   fm-ask.sh <role> [--request-id <id>] [--answer|--no-answer] [--wait <seconds>] [--keep] [--json] -- <text>
#   fm-ask.sh status <request-id> [--json]
#   fm-ask.sh wait <request-id> [--timeout <seconds>] [--json]
#   fm-ask.sh answer <request-id> -- <text>
#   fm-ask.sh overdue --home <home>
# A request that is durably recorded exits 0, even when no live target can
# read it yet. Exit 3 is reserved for a `--wait` timeout, and exit 4 for a
# refused request.
#
# A request to a leader that fm-who reads `not-running` is refused: exit 4,
# nothing written (no note, no ledger), and stderr names the other leaders that
# are open. `--keep` saves it anyway, to be read when that leader opens; it changes
# nothing for an open target. A leader that cannot be proven closed, a worker
# and a session are never refused, and replies and leader copies go through
# fm-inbox.sh directly.
#
# The first word of the output says where the message stands, in the words of
# bin/fm-message-state-lib.sh: saved, delivered, handled, answered, or `gone`
# when the receiver was cleaned up. A send prints `saved` unless the files
# already prove more. JSON carries that word as `state` (null when gone) and
# keeps `outcome` with the words other programs already read: recorded at send
# time, then unread, acknowledged or replied from status and wait, and refused.
# wait returns once `outcome` is no longer unread; for a request that needs an
# answer it returns only on replied, and on timeout names the state reached.
#
# --answer says the request needs an answer and --no-answer that it needs none;
# --wait without either means --answer. The receiver is told which: a leader in
# a last line of its note, with the command that records the reply; a worker in
# a `needs-answer=` header line and a last line naming `fm-ask answer`; a session
# in the header line only, because some sessions are programs that read the text.
# With neither, the message is delivered exactly as it is without them. JSON
# carries `needs_answer` as yes, no or null.
#
# `answer` is how a worker answers: it finds the request in its own steering
# inbox, saves `Peer reply to request <id>:` and the text as a note in the
# sender's home, and acknowledges the record. A second answer prints `already
# answered` and sends nothing. A leader answers with `fm-inbox.sh reply`, a
# session with `fm-session reply`.
#
# `overdue` looks, in one home, at every request that needs an answer and is not
# settled, and tells the sender once (bin/fm-message-tell-lib.sh) when it was
# handled 10 minutes ago with no answer, or went away with its receiver. A
# request still unread is left alone. It runs outside any session and prints one
# JSON line of counts. `sent_at`, `handled_seen_at` (epoch seconds),
# `closed_at` and `tell_failed` in a ledger record what it saw.
#
# <role> is big-boss, leader-*, a Firstmate worker (its worker label: fm-<task-id>
# or the home's configured prefix), or the name a plain session registered with
# `fm-session register` (resolved by fm-who). A name that is both a worker
# label and a registered session is reported as ambiguous, never guessed. A
# session target gets a durable record in the session registry
# (bin/fm-session-lib.sh); its per-turn hook shows the request to the agent, a
# Claude session that is idle is woken by its wake hook (bin/fm-session.sh),
# and `fm-session reply` records the answer that `status` and `wait` return. A
# Claude sender that goes idle is woken the same way when the answer lands.
# A registered plain session sends under its registered name, an unregistered
# one as session-<id>; a peer request is never the captain's approval.
#
# A leader or worker that is a Claude session in a Herdr tab and that nothing
# will wake by itself (a leader open after a restart, a worker reopened without
# its task setup, or any live worker) gets ONE wake-up line typed into its tab,
# but only after bin/fm-ring-idle-lib.sh proves it idle; a busy target, one with
# text in its input line, or one that cannot be proven idle gets nothing typed
# and the request waits in its durable inbox, as before. `ring_status` in the
# ledger and in --json says which: typed, skipped-busy, skipped-pending,
# skipped-unproven, skipped-away (nothing is ever typed into the tab of a leader
# whose home is in away mode, because a line there can read as the owner coming
# back), or failed.
set -euo pipefail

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

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-leader-label-lib.sh
. "$SCRIPT_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-worker-label-lib.sh
. "$SCRIPT_DIR/fm-worker-label-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-session-lib.sh
. "$SCRIPT_DIR/fm-session-lib.sh"
# shellcheck source=bin/fm-ring-idle-lib.sh
. "$SCRIPT_DIR/fm-ring-idle-lib.sh"
# shellcheck source=bin/fm-message-state-lib.sh
. "$SCRIPT_DIR/fm-message-state-lib.sh"
# shellcheck source=bin/fm-message-tell-lib.sh
. "$SCRIPT_DIR/fm-message-tell-lib.sh"
# Defines functions only; it owns the away-mode test.
# shellcheck source=bin/fm-roll-route-lib.sh
. "$SCRIPT_DIR/fm-roll-route-lib.sh"

die() { printf 'fm-ask: %s\n' "$*" >&2; exit 1; }

# How long after a request was handled its missing answer is reported.
ANSWER_GRACE_SECS=600

valid_request_id() {
  case "$1" in
    ''|.*|*/*|*[[:space:]]*|*[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ]
}

usage() {
  printf '%s\n' \
    'usage: fm-ask.sh <role> [--request-id <id>] [--answer|--no-answer] [--wait <seconds>] [--keep] [--json] -- <text>' \
    '       fm-ask.sh status <request-id> [--json]' \
    '       fm-ask.sh wait <request-id> [--timeout <seconds>] [--json]' \
    '       fm-ask.sh answer <request-id> -- <text>' \
    '       fm-ask.sh overdue --home <home>' >&2
  exit 1
}

meta_value() {
  local meta=$1 key=$2 line value=
  [ -f "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*) value=${line#*=} ;;
    esac
  done < "$meta"
  printf '%s' "$value"
}

root_home() {
  local root current marker
  current=$(pwd -P)
  while [ "$current" != / ]; do
    marker="$current/.fm-secondmate-parent"
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      # shellcheck source=bin/fm-wake-lib.sh
      . "$SCRIPT_DIR/fm-wake-lib.sh"
      root=$(fm_firstmate_root_home "$current") || return 1
      printf '%s' "$root"
      return 0
    fi
    [ "$current" = "$(dirname "$current")" ] && break
    current=$(dirname "$current")
  done
  if [ -n "${FM_MAIN_HOME:-}" ]; then
    root=$(CDPATH='' cd -- "$FM_MAIN_HOME" 2>/dev/null && pwd -P) || return 1
    printf '%s' "$root"
    return 0
  fi
  if [ -n "${FM_TASK_INBOX:-}" ]; then
    root=$(dirname "${FM_TASK_INBOX%/*}")
    root=$(CDPATH='' cd -- "$root" 2>/dev/null && pwd -P) || return 1
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    root=$(fm_firstmate_root_home "$root") || return 1
    printf '%s' "$root"
    return 0
  fi
  if [ -n "${FM_HOME:-}" ] && [ -d "$FM_HOME" ]; then
    root=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || return 1
    if [ -e "$root/.fm-secondmate-parent" ] || [ -L "$root/.fm-secondmate-parent" ]; then
      # shellcheck source=bin/fm-wake-lib.sh
      . "$SCRIPT_DIR/fm-wake-lib.sh"
      fm_firstmate_root_home "$root"
      return 0
    fi
    printf '%s' "$root"
    return 0
  fi
  printf '%s' "$FM_ROOT"
}

who_json() {
  local role=$1 status=0 result
  result=$(FM_MAIN_HOME="$ROOT_HOME" "$SCRIPT_DIR/fm-who.sh" --json "$role") || status=$?
  [ "$status" -eq 0 ] || return "$status"
  printf '%s' "$result"
}

who_fields() {
  printf '%s' "$1" | python3 -c '
import json, sys
data = json.load(sys.stdin)
for key in ("kind", "resolved_role", "home", "state", "task_id", "leader", "meta", "can_receive"):
    value = data.get(key)
    if isinstance(value, bool):
        value = "true" if value else "false"
    print(value if value not in (None, "") else "-")
'
}

who_line() {
  who_fields "$1" | paste -sd '\t' -
}

# The worker label of task <id>: the record's own label when a record is
# reachable from this worker's environment, else the home's rule.
worker_sender_label() {  # <task-id>
  local id=$1 state
  for state in "${FM_STATE_OVERRIDE:-}" "${FM_HOME:+$FM_HOME/state}" "${ROOT_HOME:+$ROOT_HOME/state}"; do
    [ -n "$state" ] && [ -f "$state/$id.meta" ] || continue
    fm_worker_label_of_meta "$state/$id.meta"
    return 0
  done
  fm_worker_label_of_task "${ROOT_HOME:+$ROOT_HOME/state}" "$id"
}

# The name this session registered with fm-session, when its harness session id
# (if the harness exports one) is the id the name was registered under, so
# FM_SESSION_NAME cannot borrow another session's name.
registered_session_sender() {
  local registered registered_meta registered_sid
  registered=$(fm_session_current_name "$(fm_session_registry_dir)" 2>/dev/null || true)
  [ -n "$registered" ] && fm_session_name_valid "$registered" || return 1
  registered_meta=$(fm_session_meta_path "$(fm_session_registry_dir)" "$registered")
  [ -f "$registered_meta" ] || return 1
  registered_sid=$(fm_session_current_session_id)
  [ -z "$registered_sid" ] || [ "$registered_sid" = "$(fm_session_meta_get "$registered_meta" session_id)" ] || return 1
  printf '%s' "$registered"
}

# A caller whose harness session id differs from the session recorded beside
# <home>'s lock (state/.lock-session) is not that home's leader, whatever its
# FM_HOME says: a worker that Herdr resumed without its task environment, or a
# plain tab opened in the home, sets FM_HOME by hand. No id or no record keeps
# the FM_HOME answer.
not_the_home_session() {  # <home>
  local sid recorded
  sid=$(fm_session_current_session_id)
  [ -n "$sid" ] && [ -f "$1/state/.lock-session" ] && [ ! -L "$1/state/.lock-session" ] || return 1
  recorded=$(sed -n '1p' "$1/state/.lock-session" 2>/dev/null)
  [ -n "$recorded" ] && [ "$recorded" != "$sid" ]
}

sender_role() {
  local home marker_id meta meta_home label
  if [ -n "${FM_TASK_ID:-}" ]; then
    worker_sender_label "$FM_TASK_ID"
  elif [ -n "${FM_TASK_INBOX:-}" ]; then
    worker_sender_label "$(basename "${FM_TASK_INBOX%/}" .inbox)"
  elif [ -n "${FM_HOME:-}" ] && not_the_home_session "$FM_HOME"; then
    return 1
  elif [ -n "${FM_HOME:-}" ] && [ -f "$FM_HOME/.fm-secondmate-home" ]; then
    home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || return 1
    marker_id=$(sed -n '1p' "$FM_HOME/.fm-secondmate-home")
    for meta in "$ROOT_HOME/state"/*.meta; do
      [ -f "$meta" ] || continue
      [ "$(meta_value "$meta" kind)" = secondmate ] || continue
      meta_home=$(meta_value "$meta" home)
      meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || continue
      [ "$meta_home" = "$home" ] || continue
      label=$(fm_leader_label_of_meta "$meta")
      [ -n "$label" ] || label=$(fm_leader_label_fallback "$marker_id")
      [ -n "$label" ] || return 1
      printf '%s' "$label"
      return 0
    done
    return 1
  elif [ -n "${FM_HOME:-}" ] && home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) && [ "$home" = "$ROOT_HOME" ]; then
    printf 'big-boss'
  elif [ -z "${FM_HOME:-}" ] && [ -n "${FM_MAIN_HOME:-}" ]; then
    home=$(CDPATH='' cd -- "$FM_MAIN_HOME" 2>/dev/null && pwd -P) || return 1
    [ "$home" = "$ROOT_HOME" ] || return 1
    printf 'big-boss'
  else
    return 1
  fi
}

sender_context() {
  local candidate role status=0 line session_ref registered
  role=$(sender_role || true)
  if [ -n "$role" ]; then
    candidate=$(who_json "$role") || status=$?
    if [ "$status" -eq 0 ]; then
      line=$(who_line "$candidate")
      printf '%s\n' "$line"
      return 0
    fi
  fi
  if registered=$(registered_session_sender); then
    printf 'session\t%s\t-\t-\t-\t-\t-\tunknown\n' "$registered"
    return 0
  fi
  session_ref=${CLAUDE_CODE_SESSION_ID:-$$}
  session_ref=$(printf '%s' "$session_ref" | tr -c 'A-Za-z0-9._:-' '-')
  printf 'session\tsession-%s\t-\t-\t-\t-\t-\tunknown\n' "$session_ref"
}

write_meta() {
  local path=$1; shift
  local tmp
  mkdir -p "${path%/*}"
  tmp=$(mktemp "${path%/*}/.staging.XXXXXX") || return 1
  {
    printf 'schema=fm-ask.v1\n'
    while [ "$#" -gt 1 ]; do
      printf '%s=%s\n' "$1" "$2"
      shift 2
    done
  } > "$tmp"
  if ! mv "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
}

ledger_home_from_context() {
  local sender_home=$1
  if [ "$sender_home" != - ] && [ -n "$sender_home" ]; then
    printf '%s' "$sender_home"
  elif [ -n "${FM_ASK_HOME:-}" ]; then
    printf '%s' "$FM_ASK_HOME"
  else
    printf '%s' "$ROOT_HOME"
  fi
}

ledger_path() {
  local home=$1 id=$2
  printf '%s/state/fm-ask/%s.meta' "$home" "$id"
}

sender_ledger_home() {
  local line sender_home
  line=$(sender_context)
  IFS=$'\t' read -r _sender_kind _sender_ref sender_home _sender_state _sender_task _sender_leader _sender_meta _sender_can <<<"$line"
  ledger_home_from_context "$sender_home"
}

json_status_from_meta() {
  local meta=$1 json_mode=$2 status_value=${3:-unread} reply_override_set=0 reply_override=
  local reply_file='' rc
  local notice='' state=''
  if [ "$#" -ge 4 ]; then
    reply_override_set=1
    reply_override=$4
    reply_file=$(mktemp "${TMPDIR:-/tmp}/fm-ask-reply.XXXXXX") || return 1
    printf '%s' "$reply_override" > "$reply_file" || { rm -f "$reply_file"; return 1; }
  fi
  if [ "$#" -ge 5 ]; then
    notice=$5
  fi
  if [ "$#" -ge 6 ]; then
    state=$6
  fi
  if python3 - "$meta" "$json_mode" "$status_value" "$reply_override_set" "$reply_file" "$notice" "$state" <<'PY'
import json, sys
from pathlib import Path
meta = {}
for line in Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").splitlines():
    if "=" in line:
        key, value = line.split("=", 1)
        meta[key] = value
reply = Path(sys.argv[5]).read_text(encoding="utf-8", errors="replace") if sys.argv[4] == "1" else meta.get("reply")
notice = sys.argv[6] or None
# An older ledger says `reached` for a typed line, and also for a leader that
# was only listening, where nothing was typed.
ring = meta.get("ring_status") or None
if ring == "reached":
    ring = None if meta.get("target_kind") == "leader" else "typed"
result = {
    "schema": "fm-ask-status.v2",
    "request_id": meta.get("request_id"),
    "outcome": sys.argv[3],
    "state": sys.argv[7] or None,
    "ring_status": ring,
    "ring_reason": meta.get("ring_reason") or None,
    "sender": {"kind": meta.get("sender_kind"), "role": meta.get("sender_ref")},
    "target": {"kind": meta.get("target_kind"), "role": meta.get("target_role"),
               "home": meta.get("target_home"), "task_id": meta.get("target_task") or None},
    "record": meta.get("target_record") or None,
    "note_id": meta.get("target_note_id") or None,
    "reply": reply or None,
    "notice": notice,
    "needs_answer": meta.get("needs_answer") or None,
}
if sys.argv[2] == "1":
    print(json.dumps(result, separators=(",", ":")))
else:
    target = result["target"].get("role") or "unknown"
    print("%s %s target=%s" % (result["state"] or "gone", result["request_id"], target))
    if result["notice"]:
        print("notice: " + result["notice"])
    if result["reply"]:
        print("reply: " + result["reply"])
PY
  then
    rc=0
  else
    rc=$?
  fi
  [ -z "$reply_file" ] || rm -f "$reply_file"
  return "$rc"
}

# The plain-language line a sender relays when a leader or worker request was
# recorded but will not start the target's turn by itself, from fm-who's
# presence; <ring-reason> says why no wake-up line was typed, when one was
# considered. Prints nothing for a listening target, or for a worker whose
# presence could not be told (a harness other than Claude, an unreadable
# environment), which is no news.
peer_presence_notice() {  # <fm-who-json> <role> <note-or-record> [<ring-reason>]
  printf '%s' "$1" | python3 -c '
import json, sys
role, note = sys.argv[1:3]
reason = sys.argv[3] if len(sys.argv) > 3 else ""
try:
    who = json.load(sys.stdin)
except json.JSONDecodeError:
    who = {}
presence = who.get("presence")
proc = who.get("process") or {}
worker = who.get("kind") == "child"
if presence == "listening" or (worker and presence not in ("open-not-listening", "not-running")):
    sys.exit(0)
if presence == "open-not-listening" and worker:
    text = ("%s is open (Claude pid %s, %s) but runs without its task setup (it was reopened after a restart), "
            "so nothing will start a turn for this request. It is saved in its steering inbox as %s and %s reads it "
            "on its next turn: type anything in the %s tab to start that turn now."
            % (role, proc.get("pid"), proc.get("status") or "state unknown", note, role, role))
elif presence == "open-not-listening":
    text = ("%s is open (Claude pid %s, %s) but its supervision is off, so nothing will start a turn for this request. "
            "It is saved as note %s and %s reads it on its next turn: type anything in the %s tab to start that turn now."
            % (role, proc.get("pid"), proc.get("status") or "state unknown", note, role, role))
elif presence == "not-running" and worker:
    text = ("%s is not running: no agent runs in its tab. The request is saved in its steering inbox as %s "
            "and is read when %s starts again." % (role, note, role))
elif presence == "not-running":
    text = ("%s is not running: no Claude process holds its recorded session %s. "
            "The request is saved as note %s and will be read when %s opens."
            % (role, who.get("session_id") or "unknown", note, role))
else:
    text = ("could not confirm that %s will see this soon. The request is saved as note %s and is read on its next turn."
            % (role, note))
if reason:
    text += " Nothing was typed into its tab: %s." % reason
print(text)
' "$2" "$3" "${4:-}"
}

session_wake_notice() {  # <registry> <name>
  local registry=$1 name=$2 meta pid session_id
  meta=$(fm_session_meta_path "$registry" "$name")
  [ -f "$meta" ] || return 1
  pid=$(fm_session_meta_get "$meta" pid)
  fm_session_pid_alive "$pid" || return 1
  session_id=$(fm_session_meta_get "$meta" session_id)
  fm_session_wake_armed "$registry" "$session_id" && return 1
  printf "session %s has no armed wake waiter; this request will not wake it. Type in the tab registered as '%s' to start its next turn." \
    "$name" "$name"
}

# The state word for the request a ledger names (bin/fm-message-state-lib.sh),
# or nothing when the message is gone. A worker answers through the sender's
# inbox. Looking for one reads every note there, so a caller that already knows
# whether it landed passes <answered> as yes or no.
ledger_state() {  # <ledger> [<answered>]
  local ledger=$1 answered=${2:-} record id alternate
  record=$(meta_value "$ledger" target_record)
  id=$(meta_value "$ledger" request_id)
  case "$(meta_value "$ledger" target_kind)" in
    leader)
      fm_message_state_note "$(meta_value "$ledger" target_home)/state" "$(meta_value "$ledger" target_note_id)"
      ;;
    child)
      if [ -z "$answered" ]; then
        alternate=$(meta_value "$ledger" target_copy_note_id)
        [ -n "$alternate" ] || alternate=$(meta_value "$ledger" target_copy_request_id)
        ! fm_message_find_reply "$(meta_value "$ledger" sender_home)" "$id" "$alternate" >/dev/null 2>&1 \
          || answered=yes
      fi
      if [ "$answered" = yes ]; then
        printf 'answered'
      else
        fm_message_state_task "$(meta_value "$ledger" target_state)" "$(meta_value "$ledger" target_task)" "${record##*/}"
      fi
      ;;
    session)
      fm_message_state_session "$(meta_value "$ledger" target_state)" "$(meta_value "$ledger" target_task)" "${record##*/}" "$id"
      ;;
    *) return 1 ;;
  esac
}

# The notice for a request whose message went away with its receiver.
gone_notice() {  # <ledger>
  printf '%s was cleaned up, so this request is gone with it and nothing says whether it was read.' \
    "$(meta_value "$1" target_role)"
}

status_json() {
  local id=$1 json_mode=$2 sender_home path status_value=unread reply reply_override_set=0 reply_override=
  local notice='' state answered=''
  sender_home=$(sender_ledger_home)
  path=$(ledger_path "$sender_home" "$id")
  [ -f "$path" ] || die "no request ledger for $id at $path"
  case "$(meta_value "$path" target_kind)" in
    leader)
      local target_home target_note receipts receipt_state
      target_home=$(meta_value "$path" target_home)
      target_note=$(meta_value "$path" target_note_id)
      receipts=$(FM_HOME="$target_home" FM_STATE_OVERRIDE="$target_home/state" \
        "$SCRIPT_DIR/fm-inbox.sh" receipts --all-pending --all-handled --all-replies 2>/dev/null || true)
      receipt_state=$(printf '%s' "$receipts" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin) if sys.stdin.readable() else {}
except json.JSONDecodeError:
    data = {}
for row in (data.get("pending", []) + data.get("handled", [])):
    if row.get("id") == sys.argv[1] or row.get("request_id") == sys.argv[2]:
        if row.get("reply"):
            print("replied\t" + row["reply"].get("body", ""))
        elif row.get("acknowledged"):
            print("acknowledged\t")
        else:
            print("unread\t")
        break
' "$target_note" "$id")
      if [ -n "$receipt_state" ]; then
        # Split at the first tab only: a reply keeps all its lines.
        status_value=${receipt_state%%$'\t'*}
        reply=${receipt_state#*$'\t'}
        if [ -n "$reply" ]; then
          reply_override_set=1
          reply_override=$reply
        fi
      fi
      state=$(ledger_state "$path" || true)
      if [ "$status_value" = unread ] && [ "$state" = saved ]; then
        local target_who
        target_who=$(who_json "$(meta_value "$path" target_role)" 2>/dev/null || true)
        if [ "$(who_presence "$target_who" 2>/dev/null || true)" = open-not-listening ] \
          && _fm_roll_home_away "$target_home/state"; then
          notice=$(away_notice "$(meta_value "$path" target_role)")
        else
          notice=$(peer_presence_notice "$target_who" "$(meta_value "$path" target_role)" "$target_note" 2>/dev/null || true)
        fi
      fi
      ;;
    session)
      local record state_dir task_id reply_file
      record=$(meta_value "$path" target_record)
      state_dir=$(meta_value "$path" target_state)
      task_id=$(meta_value "$path" target_task)
      reply_file="$state_dir/$task_id.replies/$id"
      if [ -f "$reply_file" ]; then
        status_value=replied
        reply_override_set=1
        reply_override=$(awk 'body { print; next } $0 == "--" { body = 1 }' "$reply_file")
      elif [ -f "$state_dir/$task_id.inbox/handled/$(basename "$record")" ]; then
        status_value=acknowledged
      elif [ -f "$record" ]; then
        status_value=unread
      fi
      # The sender has now seen the outcome: its hooks need not announce it again.
      # A question's sender is still waiting after a bare acknowledgement.
      if [ "$status_value" = replied ] || { [ "$status_value" != unread ] && [ "$(meta_value "$path" needs_answer)" != yes ]; }; then
        fm_session_awaiting_done "$state_dir" "$(fm_session_current_session_id)" "$id"
      fi
      if [ "$status_value" = unread ] && [ "$(ledger_state "$path" || true)" = saved ]; then
        notice=$(session_wake_notice "$state_dir" "$(meta_value "$path" target_role)" 2>/dev/null || true)
      fi
      ;;
    child)
      local record state_dir task_id alternate_id
      record=$(meta_value "$path" target_record)
      state_dir=$(meta_value "$path" target_state)
      task_id=$(meta_value "$path" target_task)
      if [ -f "$state_dir/$task_id.inbox/handled/$(basename "$record")" ]; then
        status_value=acknowledged
      elif [ -f "$record" ]; then
        status_value=unread
      fi
      alternate_id=$(meta_value "$path" target_copy_note_id)
      [ -n "$alternate_id" ] || alternate_id=$(meta_value "$path" target_copy_request_id)
      answered=no
      if reply=$(fm_message_find_reply "$sender_home" "$id" "$alternate_id" 2>/dev/null); then
        answered=yes
        status_value=replied
        reply_override_set=1
        reply_override=$reply
      fi
      ;;
  esac
  state=$(ledger_state "$path" "$answered" || true)
  [ -n "$state" ] || notice=$(gone_notice "$path")
  if [ "$(meta_value "$path" tell_failed)" = yes ] && [ "$status_value" != replied ]; then
    notice="${notice:+$notice }No answer came, and the notice about it could not be saved for you."
  fi
  if [ "$reply_override_set" -eq 1 ]; then
    json_status_from_meta "$path" "$json_mode" "$status_value" "$reply_override" "$notice" "$state"
  else
    json_status_from_meta "$path" "$json_mode" "$status_value" '' "$notice" "$state"
  fi
}

cmd_status() {
  local id=${1:-} json_mode=0
  shift || true
  [ -n "$id" ] || usage
  while [ "$#" -gt 0 ]; do
    [ "$1" = --json ] || usage
    json_mode=1
    shift
  done
  status_json "$id" "$json_mode"
}

cmd_wait() {
  local id=${1:-} timeout=30 json_mode=0 start now current outcome needs state ended
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --timeout) [ "$#" -ge 2 ] || usage; timeout=$2; shift 2 ;;
      --json) json_mode=1; shift ;;
      *) usage ;;
    esac
  done
  case "$timeout" in ''|*[!0-9]*) die "timeout must be a nonnegative integer" ;; esac
  start=$(date +%s)
  while :; do
    current=$(status_json "$id" 1)
    IFS=$'\t' read -r outcome needs state <<<"$(printf '%s' "$current" | python3 -c 'import json,sys
r=json.load(sys.stdin)
print(r.get("outcome", "unread"), r.get("needs_answer") or "-", r.get("state") or "gone", sep="\t")')"
    ended=0
    if [ "$needs" = yes ]; then
      [ "$outcome" != replied ] || ended=1
    else
      [ "$outcome" = unread ] || ended=1
    fi
    if [ "$ended" -eq 1 ]; then
      if [ "$json_mode" -eq 1 ]; then
        printf '%s\n' "$current"
      else
        printf '%s %s\n' "$(printf '%s' "$current" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state") or "gone")')" "$id"
        printf '%s' "$current" | python3 -c 'import json,sys; r=json.load(sys.stdin).get("reply"); print("reply: " + r) if r else None'
      fi
      return 0
    fi
    now=$(date +%s)
    [ $((now - start)) -lt "$timeout" ] || {
      if [ "$json_mode" -eq 1 ]; then
        printf '%s\n' "$current"
      elif [ "$needs" = yes ]; then
        printf 'timeout %s state=%s\n' "$id" "$state"
      else
        printf 'timeout %s\n' "$id"
      fi
      return 3
    }
    sleep 1
  done
}

# The record of <request-id> in <inbox>, unread or acknowledged. Only the first
# line of a record's text names its request id.
find_task_request() {  # <inbox> <request-id>
  local f
  for f in "$1"/*.msg "$1"/handled/*.msg; do
    [ -f "$f" ] || continue
    if awk -v want="fm-ask request-id=$2" '
        found { ok = ($0 == want); exit }
        $0 == "--" { found = 1 }
        END { exit !ok }' "$f" 2>/dev/null; then
      printf '%s' "$f"
      return 0
    fi
  done
  return 1
}

cmd_answer() {
  local id=${1:-} inbox task record reply_home label text note_json note_id note_rc=0 outcome
  [ "$#" -ge 3 ] && [ "$2" = -- ] || usage
  shift 2
  text=$*
  valid_request_id "$id" || die "invalid request id"
  [ -n "${text//[[:space:]]/}" ] || die "refusing an empty answer"
  if [ -n "${FM_TASK_INBOX:-}" ]; then
    inbox=${FM_TASK_INBOX%/}
  elif [ -n "${FM_HOME:-}" ] && [ -n "${FM_TASK_ID:-}" ]; then
    inbox="$FM_HOME/state/$FM_TASK_ID.inbox"
  else
    die "answer is for a worker (FM_TASK_INBOX, or FM_HOME with FM_TASK_ID); a leader answers with bin/fm-inbox.sh reply <note-id>, a registered session with fm-session reply <request-id>"
  fi
  task=${FM_TASK_ID:-$(basename "$inbox" .inbox)}
  record=$(find_task_request "$inbox" "$id") || die "no request $id in $inbox"
  reply_home=$(awk 'body { if ($0 == "--") exit; if (index($0, "reply-home=") == 1) { print substr($0, 12); exit } }
    $0 == "--" { body = 1 }' "$record")
  [ "$reply_home" != - ] || reply_home=$(ledger_home_from_context -)
  [ -n "$reply_home" ] && [ -d "$reply_home/state" ] \
    || die "the sender's home of request $id is not there; the answer was not saved"
  label=$(worker_sender_label "$task")
  note_json=$(printf 'Peer reply to request %s:\n%s' "$id" "$text" \
    | env -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ROOT_OVERRIDE \
      FM_HOME="$reply_home" FM_STATE_OVERRIDE="$reply_home/state" "$SCRIPT_DIR/fm-inbox.sh" note \
      --request-id "$(fm_message_id reply "$id")" --from-kind peer-reply --from-ref "$label" --json -) || note_rc=$?
  { IFS= read -r outcome && IFS= read -r note_id; } <<<"$(printf '%s' "$note_json" \
    | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r.get("outcome", "")); print(r.get("id", ""))' 2>/dev/null)"
  # 3: the note is saved and only its wake did not land.
  { [ "$note_rc" -eq 0 ] || [ "$note_rc" -eq 3 ]; } && [ -n "$note_id" ] \
    || die "could not save the answer to $id in the sender's home"
  # Also after a replay: a first answer cut off before this left the record unread.
  case "$record" in
    "$inbox"/handled/*) ;;
    *) mkdir -p "$inbox/handled" && mv "$record" "$inbox/handled/" ;;
  esac
  if [ "$outcome" = replay ]; then
    printf 'already answered %s\n' "$id"
    return 0
  fi
  [ "$note_rc" -eq 0 ] || printf 'fm-ask: the answer is saved but the sender%s home was not woken\n' "'s" >&2
  printf 'answered %s\n' "$id"
}

# Tell the sender of an unanswered request and settle its ledger. A tell that
# ran out of time is tried again on the next run; one with no way to reach the
# sender is recorded and not tried again.
overdue_tell() {  # <noanswer|gone> <ledger> <home>
  local kind=$1 ledger=$2 home=$3 id text sender_home rc=0
  id=$(meta_value "$ledger" request_id)
  sender_home=$(meta_value "$ledger" sender_home)
  text=$(fm_message_notice_text "$kind" "$id" "$(meta_value "$ledger" target_role)" "$(meta_value "$ledger" sent_at)")
  fm_message_tell "$kind" "$id" "$(meta_value "$ledger" sender_kind)" "$(meta_value "$ledger" sender_ref)" \
    "${sender_home:-$home}" "$(meta_value "$ledger" sender_task)" "$text" || rc=$?
  case "$rc" in
    0) settle_ledger "$ledger"; return 0 ;;
    2) return 1 ;;
  esac
  fm_session_meta_set "$ledger" tell_failed yes || true
  settle_ledger "$ledger"
  return 1
}

settle_ledger() {  # <ledger>
  fm_session_meta_set "$1" closed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || true
}

cmd_overdue() {
  local home='' ledger state seen now checked=0 answered=0 noanswer=0 gone=0 waiting=0 failed=0
  [ "$#" -eq 2 ] && [ "$1" = --home ] || usage
  home=$(CDPATH='' cd -- "$2" 2>/dev/null && pwd -P) || die "no home at $2"
  while IFS= read -r ledger; do
    [ -f "$ledger" ] || continue
    checked=$((checked + 1))
    state=$(ledger_state "$ledger" || true)
    case "$state" in
      saved|delivered|handled)
        # Inbox record names are reused once an inbox is gone: the record has to
        # be this request's, or the request went away with the old inbox.
        case "$(meta_value "$ledger" target_kind)" in
          child|session)
            find_task_request "$(meta_value "$ledger" target_state)/$(meta_value "$ledger" target_task).inbox" \
              "$(meta_value "$ledger" request_id)" >/dev/null || state=
            ;;
        esac
        ;;
    esac
    case "$state" in
      answered)
        settle_ledger "$ledger"
        answered=$((answered + 1))
        ;;
      handled)
        now=$(date +%s)
        seen=$(meta_value "$ledger" handled_seen_at)
        case "$seen" in
          ''|*[!0-9]*)
            fm_session_meta_set "$ledger" handled_seen_at "$now" || true
            waiting=$((waiting + 1))
            ;;
          *)
            if [ $((now - seen)) -lt "$ANSWER_GRACE_SECS" ]; then
              waiting=$((waiting + 1))
            elif overdue_tell noanswer "$ledger" "$home"; then
              noanswer=$((noanswer + 1))
            else
              failed=$((failed + 1))
            fi
            ;;
        esac
        ;;
      '')
        if overdue_tell gone "$ledger" "$home"; then gone=$((gone + 1)); else failed=$((failed + 1)); fi
        ;;
      *) waiting=$((waiting + 1)) ;;
    esac
  done < <(find "$home/state/fm-ask" -maxdepth 1 -type f -name '*.meta' -exec awk '
    FNR == 1 { if (yes && !closed) print file; file = FILENAME; yes = 0; closed = 0 }
    $0 == "needs_answer=yes" { yes = 1 }
    /^closed_at=./ { closed = 1 }
    END { if (yes && !closed) print file }' {} + 2>/dev/null)
  printf '{"schema":"fm-ask-overdue.v1","checked":%d,"waiting":%d,"answered":%d,"noanswer":%d,"gone":%d,"failed":%d}\n' \
    "$checked" "$waiting" "$answered" "$noanswer" "$gone" "$failed"
}

# What the sender relays when the target was idle and one wake-up line was typed
# into its tab (bin/fm-ring-idle-lib.sh).
ring_typed_notice() {  # <role>
  printf '%s was idle, so one wake-up line was typed into its tab; it reads this request on that turn.' "$1"
}

away_notice() {  # <role>
  printf '%s is in away mode: saved, not rung' "$1"
}

who_presence() {  # <fm-who-json>
  printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("presence") or "")'
}

# A request to a closed leader: say so and name the leaders that are open.
# Writes nothing, so the same request id works again with --keep.
refuse_closed_leader() {  # <fm-who-json> <request-id> <role> <home> <task-id|-> <json-mode> <sender-role>
  printf '%s' "$1" | python3 -c '
import json, sys
request_id, role, home, task_id, json_mode, sender = sys.argv[1:7]
who = json.load(sys.stdin)
open_leaders = who.get("open_leaders")
if open_leaders is not None:
    open_leaders = [leader for leader in open_leaders if leader != sender]
text = "refused: %s is closed (no process holds its session). Nothing was saved. " % role
if open_leaders:
    text += ("Open now: %s. Send it to one of them, or repeat with --keep to leave it for when %s opens."
             % (", ".join(open_leaders), role))
else:
    if open_leaders is not None:
        text += "No other leader is open. "
    text += "Repeat with --keep to leave it for when %s opens." % role
print(text, file=sys.stderr)
if json_mode == "1":
    print(json.dumps({
        "schema": "fm-ask-status.v2",
        "request_id": request_id,
        "outcome": "refused",
        "state": None,
        "target": {"kind": "leader", "role": role, "home": home,
                   "task_id": None if task_id == "-" else task_id},
        "open_leaders": open_leaders or [],
        "notice": text,
    }, separators=(",", ":")))
' "$2" "$3" "$4" "$5" "$6" "$7"
}

send_request() {
  local target_role=$1 request_id=$2 wait_seconds=$3 json_mode=$4 body=$5 keep=$6 needs_answer=$7
  local note_body=$5 record_body=$5 answer_header='' sent_at
  local presence='' kept='' state=''
  local target_json target_line target_kind resolved_role target_home target_state target_task target_leader target_meta target_can
  local target_session_id='' wake_armed_before=0
  local sender_line sender_kind sender_ref sender_home sender_state sender_task sender_leader _sender_meta _sender_can
  local ledger path existing outcome=recorded target_note_id='' target_record='' ring_rc=0 ring_status=not-applicable wake_notice='' ring_record='' typed=0
  local target_copy_id target_copy_note_id='' sender_copy_id copy_rc=0 copy_json='' ring_reason=''
  local -a note_args copy_args

  target_json=$(who_json "$target_role") || die "could not resolve target role $target_role"
  target_line=$(who_line "$target_json")
  IFS=$'\t' read -r target_kind resolved_role target_home target_state target_task target_leader target_meta target_can <<<"$target_line"
  sender_line=$(sender_context)
  IFS=$'\t' read -r sender_kind sender_ref sender_home sender_state sender_task sender_leader _sender_meta _sender_can <<<"$sender_line"
  ledger=$(ledger_home_from_context "$sender_home")
  path=$(ledger_path "$ledger" "$request_id")
  if [ -f "$path" ]; then
    existing=$(meta_value "$path" outcome)
    # An older ledger may say delivered or queued for what is only recorded.
    case "$existing" in ''|delivered|queued) existing=recorded ;; esac
    if [ -n "$needs_answer" ] && [ "$needs_answer" != "$(meta_value "$path" needs_answer)" ]; then
      printf 'fm-ask: request %s was already sent; a repeat does not change whether it needs an answer\n' "$request_id" >&2
    fi
    if [ "$wait_seconds" -ge 0 ]; then
      if [ "$json_mode" -eq 1 ]; then
        cmd_wait "$request_id" --timeout "$wait_seconds" --json
      else
        cmd_wait "$request_id" --timeout "$wait_seconds"
      fi
      return $?
    fi
    state=$(ledger_state "$path" || true)
    [ -n "$state" ] || wake_notice=$(gone_notice "$path")
    if [ "$json_mode" -eq 1 ]; then
      json_status_from_meta "$path" 1 "$existing" '' "$wake_notice" "$state"
    else
      printf 'replay %s\n' "$request_id"
      [ -z "$wake_notice" ] || printf 'fm-ask: %s\n' "$wake_notice" >&2
    fi
    return 0
  fi

  if [ "$target_kind" = leader ]; then
    presence=$(who_presence "$target_json")
    if [ "$presence" = not-running ]; then
      if [ "$keep" -ne 1 ]; then
        refuse_closed_leader "$target_json" "$request_id" "$resolved_role" "$target_home" "$target_task" "$json_mode" "$sender_ref"
        return 4
      fi
      kept=1
    fi
  fi

  case "$target_kind" in
    leader)
      local note_json note_rc=0
      note_args=(note --request-id "$request_id" --from-kind "$sender_kind" --from-ref "$sender_ref")
      if [ "$sender_home" != - ] && [ -n "$sender_home" ]; then
        note_args+=(--reply-home "$sender_home")
      fi
      note_args+=(--json -)
      case "$needs_answer" in
        yes) note_body="${body%$'\n'}"$'\n'"Answer needed: bin/fm-inbox.sh reply <this note's id> -- \"<text>\", before you acknowledge it." ;;
        no) note_body="${body%$'\n'}"$'\n'"No answer needed." ;;
      esac
      note_json=$(printf '%s' "$note_body" | FM_HOME="$target_home" FM_STATE_OVERRIDE="$target_home/state" \
        "$SCRIPT_DIR/fm-inbox.sh" "${note_args[@]}") || note_rc=$?
      target_note_id=$(printf '%s' "$note_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' 2>/dev/null || true)
      [ -n "$target_note_id" ] || die "target leader note did not return a note id"
      if [ "$note_rc" -eq 0 ] && [ "$presence" = listening ]; then
        wake_notice="$resolved_role is listening and will be shown this"
      elif [ -n "$kept" ]; then
        wake_notice=$(peer_presence_notice "$target_json" "$resolved_role" "$target_note_id" 2>/dev/null || true)
      elif [ "$presence" = open-not-listening ] && _fm_roll_home_away "$target_home/state"; then
        ring_status='skipped-away'
        wake_notice=$(away_notice "$resolved_role")
      else
        ring_status=failed
        # Nothing will start this leader's turn by itself. When it runs in a
        # Herdr tab and is proven idle, one wake-up line is typed into the tab
        # (bin/fm-ring-idle-lib.sh owns the proof); otherwise nothing is typed.
        ring_record=$(fm_ring_idle_leader_record "$target_meta" "$target_home")
        if [ "$note_rc" -eq 0 ] && [ -n "$ring_record" ]; then
          fm_ring_idle_wake leader "$target_json" "$ring_record" || ring_rc=$?
          [ "$FM_RING_IDLE_STATUS" = not-applicable ] || ring_status=$FM_RING_IDLE_STATUS
          ring_reason=$FM_RING_IDLE_REASON
          if [ "$ring_rc" -eq 0 ]; then
            wake_notice=$(ring_typed_notice "$resolved_role")
          fi
        fi
        [ -n "$wake_notice" ] \
          || wake_notice=$(peer_presence_notice "$target_json" "$resolved_role" "$target_note_id" "$ring_reason" 2>/dev/null || true)
      fi
      ;;
    child|session)
      local request_body
      [ "$target_kind" != session ] || target_home=$target_state
      if [ "$target_kind" = session ] && [ "$target_can" = true ]; then
        target_session_id=$(fm_session_meta_get "$(fm_session_meta_path "$target_state" "$resolved_role")" session_id)
        fm_session_wake_armed "$target_state" "$target_session_id" && wake_armed_before=1
      fi
      # A session may be a program that reads the text, so it gets the header
      # line only; a worker also gets the command.
      [ -z "$needs_answer" ] || answer_header="needs-answer=$needs_answer"$'\n'
      if [ "$target_kind" = child ]; then
        case "$needs_answer" in
          yes) record_body="${body%$'\n'}"$'\n'"Answer needed: fm-ask answer $request_id -- \"<text>\", before you acknowledge it." ;;
          no) record_body="${body%$'\n'}"$'\n'"No answer needed." ;;
        esac
      fi
      request_body=$(printf 'fm-ask request-id=%s\nfrom-kind=%s\nfrom-ref=%s\nreply-home=%s\n%s--\n%s' \
        "$request_id" "$sender_kind" "$sender_ref" "${sender_home:--}" "$answer_header" "$record_body")
      target_record=$(fm_task_inbox_write "$target_state" "$target_task" "$request_body") || die "could not write target task inbox"
      if [ "$target_kind" = child ] && [ "$target_can" = true ] \
        && [ -n "$target_meta" ] && [ -f "$target_meta" ]; then
        if fm_ring_idle_applies "$target_meta"; then
          # A Claude worker in a Herdr tab: the doorbell is typed only when the
          # worker is proven idle (bin/fm-ring-idle-lib.sh), so a worker that is
          # busy, being typed into or reopened without its setup gets the
          # durable record and whatever hooks it has, never a blind keystroke.
          fm_ring_idle_wake child "$target_json" "$target_meta" "$target_record" || ring_rc=$?
          ring_status=$FM_RING_IDLE_STATUS
          ring_reason=$FM_RING_IDLE_REASON
          typed=0
          [ "$ring_rc" -ne 0 ] || typed=1
          if fm_task_inbox_wake_armed "$target_state" "$target_task" "$target_record"; then
            ring_status=rewake-armed
          fi
          if [ "$typed" -eq 1 ]; then
            wake_notice=$(ring_typed_notice "$resolved_role")
          else
            wake_notice=$(peer_presence_notice "$target_json" "$resolved_role" "${target_record##*/}" "$ring_reason" 2>/dev/null || true)
          fi
        else
          fm_task_inbox_ring "$(fm_backend_of_meta "$target_meta")" \
            "$(fm_backend_target_of_meta "$target_meta")" "$target_record" "$target_task" || ring_rc=$?
          ring_status=$(fm_task_inbox_ring_verdict "$ring_rc")
          if fm_task_inbox_wake_armed "$target_state" "$target_task" "$target_record"; then
            ring_status=rewake-armed
          fi
          ring_status=$(fm_task_inbox_public_ring_verdict "$ring_status")
          ring_reason=${FM_TASK_INBOX_RING_REASON:-}
        fi
        case "$ring_status" in
          reached|rewake-armed) ring_reason='' ;;
          *)
            # A presence notice already says why nothing was typed.
            [ -z "$ring_reason" ] || [ -n "$wake_notice" ] || printf 'fm-ask: the doorbell to %s did not land (%s); the request is recorded and the watcher will re-ring it\n' \
              "$resolved_role" "$ring_reason" >&2
            ;;
        esac
      else
        ring_status=not-applicable
      fi
      # A listening worker of which nothing else was said: no notice above, and
      # no doorbell that failed to land.
      if [ "$target_kind" = child ] && [ -z "$wake_notice" ] && [ -z "$ring_reason" ] \
        && [ "$(who_presence "$target_json")" = listening ]; then
        wake_notice="$resolved_role is listening and will be shown this"
      fi
      ;;
    *) die "target role $target_role has an unsupported kind: $target_kind" ;;
  esac
  # The ring libraries say `reached`; here it means only that a line was typed.
  [ "$ring_status" != reached ] || ring_status=typed

  if [ "$target_kind" = child ]; then
    target_copy_id="${request_id}-target-leader"
    valid_request_id "$target_copy_id" || die "request id is too long for the leader copy"
    copy_args=(note --request-id "$target_copy_id" --from-kind "$sender_kind" --from-ref "$sender_ref")
    if [ "$sender_home" != - ] && [ -n "$sender_home" ]; then
      copy_args+=(--reply-home "$sender_home")
    fi
    copy_args+=(--json -)
    copy_json=$(printf 'Peer request %s sent to %s:\n%s' "$request_id" "$resolved_role" "$body" | \
      FM_HOME="$target_home" FM_STATE_OVERRIDE="$target_home/state" "$SCRIPT_DIR/fm-inbox.sh" "${copy_args[@]}") || copy_rc=$?
    target_copy_note_id=$(printf '%s' "$copy_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' 2>/dev/null || true)
    if [ "$sender_kind" = child ] && [ "$sender_home" != "$target_home" ]; then
      sender_copy_id="${request_id}-sender-leader"
      valid_request_id "$sender_copy_id" || die "request id is too long for the sender leader copy"
      printf 'Peer request %s sent from %s to %s:\n%s' "$request_id" "$sender_ref" "$resolved_role" "$body" | \
        FM_HOME="$sender_home" FM_STATE_OVERRIDE="$sender_home/state" "$SCRIPT_DIR/fm-inbox.sh" note \
        --request-id "$sender_copy_id" --from-kind "$target_kind" --from-ref "$resolved_role" - >/dev/null || copy_rc=$?
    fi
  fi
  [ "$copy_rc" -eq 0 ] || printf 'fm-ask: warning: a leader copy could not be queued\n' >&2

  sent_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  write_meta "$path" request_id "$request_id" outcome "$outcome" needs_answer "$needs_answer" sent_at "$sent_at" \
    sender_kind "$sender_kind" sender_ref "$sender_ref" sender_home "$ledger" \
    sender_state "$sender_state" sender_task "$sender_task" sender_leader "$sender_leader" \
    target_kind "$target_kind" target_role "$resolved_role" target_home "$target_home" target_state "$target_state" \
    target_task "$target_task" target_leader "$target_leader" target_meta "$target_meta" \
    target_copy_request_id "${target_copy_id:-}" \
    target_copy_note_id "${target_copy_note_id:-}" \
    target_note_id "$target_note_id" target_record "$target_record" ring_status "$ring_status" ring_reason "$ring_reason" \
    state saved ${kept:+kept "$kept"} || die "could not save request ledger"

  if [ "$target_kind" = session ]; then
    # Remember that this sender waits on an answer: when it is a Claude session
    # that goes idle, its hooks (bin/fm-session.sh) wake it when the answer lands.
    fm_session_awaiting_add "$target_state" "$(fm_session_current_session_id)" "$request_id" \
      "$target_state/$target_task.replies/$request_id" \
      "$target_state/$target_task.inbox/handled/$(basename "$target_record")" "$resolved_role" || true
  fi
  if { [ "$target_kind" = leader ] || [ "$target_kind" = child ]; } && [ -n "$wake_notice" ]; then
    printf 'fm-ask: %s\n' "$wake_notice" >&2
  elif [ "$target_kind" = session ] && [ "$target_can" != true ]; then
    printf 'fm-ask: session %s is not known to be running; the request is recorded and shows up when it takes its next turn\n' \
      "$resolved_role" >&2
  elif [ "$target_kind" = session ]; then
    # A running Claude session with the wake hook has a waiter armed for it.
    if [ "$wake_armed_before" -eq 1 ] || fm_session_wake_armed "$target_state" "$target_session_id"; then
      printf 'fm-ask: session %s is idle and listening; it wakes by itself to read this\n' "$resolved_role" >&2
    else
      wake_notice=$(session_wake_notice "$target_state" "$resolved_role" 2>/dev/null || true)
      [ -z "$wake_notice" ] || printf 'fm-ask: %s\n' "$wake_notice" >&2
    fi
  fi

  if [ "$wait_seconds" -ge 0 ]; then
    if [ "$json_mode" -eq 1 ]; then
      cmd_wait "$request_id" --timeout "$wait_seconds" --json
    else
      cmd_wait "$request_id" --timeout "$wait_seconds"
    fi
    return $?
  fi
  state=$(ledger_state "$path" no || true)
  if [ "$json_mode" -eq 1 ]; then
    json_status_from_meta "$path" 1 "$outcome" '' "$wake_notice" "${state:-saved}"
  else
    printf '%s %s target=%s\n' "${state:-saved}" "$request_id" "$resolved_role"
  fi
}

ROOT_HOME=$(root_home) || die "could not resolve the sender home"
COMMAND=${1:-}
case "$COMMAND" in
  status)
    shift
    cmd_status "$@"
    ;;
  wait)
    shift
    cmd_wait "$@"
    ;;
  answer)
    shift
    cmd_answer "$@"
    ;;
  overdue)
    shift
    cmd_overdue "$@"
    ;;
  ''|-h|--help)
    usage
    ;;
  *)
    target_role=$COMMAND
    shift
    request_id=
    wait_seconds=-1
    json_mode=0
    keep=0
    needs_answer=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --request-id)
          [ "$#" -ge 2 ] || usage
          request_id=$2
          shift 2
          ;;
        --wait)
          [ "$#" -ge 2 ] || usage
          wait_seconds=$2
          shift 2
          ;;
        --json) json_mode=1; shift ;;
        --keep) keep=1; shift ;;
        --answer|--no-answer)
          [ -z "$needs_answer" ] || die "give one of --answer and --no-answer"
          needs_answer=yes
          [ "$1" = --answer ] || needs_answer=no
          shift
          ;;
        --) shift; break ;;
        *) usage ;;
      esac
    done
    [ "$#" -gt 0 ] || usage
    body=$*
    [ -n "${body//[[:space:]]/}" ] || die "refusing an empty peer request"
    if [ -z "$request_id" ]; then
      request_id="ask-$(date +%s)-$$-$RANDOM"
    fi
    valid_request_id "$request_id" || die "invalid request id"
    case "$wait_seconds" in
      ''|*[!0-9]*) [ "$wait_seconds" = -1 ] || die "wait must be a nonnegative integer" ;;
    esac
    # Waiting for a request means waiting for its answer.
    [ -n "$needs_answer" ] || [ "$wait_seconds" = -1 ] || needs_answer=yes
    send_request "$target_role" "$request_id" "$wait_seconds" "$json_mode" "$body" "$keep" "$needs_answer"
    ;;
esac
