#!/usr/bin/env bash
# fm-message-check.sh - one check over every home's message inboxes, run from
# outside all of them.
#
# A message can sit unread because the loop that would show it is not running,
# and that loop lives inside the home that is stuck. This check lives outside:
# launchd runs it every 5 minutes. One pass
#   1. lists the Firstmate homes on this machine and reads the headers of the
#      unread records in their note inboxes, their task inboxes and the session
#      registry, in one scan;
#   2. types one wake-up line for a receiver whose own loop will not, when its
#      tab is proven idle (bin/fm-ring-idle-lib.sh owns the proof);
#   3. tells the sender of a peer request that is still unread after an hour
#      (bin/fm-message-tell-lib.sh), then runs `fm-ask overdue` for each home
#      that has an answer it still waits for;
#   4. writes the list of stuck messages.
#
# Usage:
#   fm-message-check.sh run [--dry-run] [--json]
#   fm-message-check.sh install [--print]     macOS: register the 5-minute job
#   fm-message-check.sh uninstall             remove the job; memory and list stay
#   fm-message-check.sh status                exit 1 when no pass ran for 15 min
#
# Off until `install`, which only the owner runs. `touch
# ~/.config/firstmate/message-check.off` stops it at its next pass.
#
# Who rings what, so no message is rung by two loops:
#   a worker inbox   the home's watcher; this check only when that watcher's
#                    heartbeat (state/.last-watcher-beat) is over 300 s old
#   a leader's notes the leader's own loop; this check only when the leader reads
#                    open-not-listening, and never while its home is away
#   a second mate's task inbox in its parent, a session inbox, a closed or
#   unknown receiver nobody: listed, and the sender told
# A message is rung once, between 10 and 60 minutes old. A pass looks up at most
# 3 receivers and starts no lookup after 45 seconds: first for the one-time
# notices, then for the rings, the receiver looked at longest ago first, so one
# that cannot be rung starves no other. The rest wait for the next pass.
#
# Never rung, told or listed: a message from before the install (the baseline), a
# fire-and-forget record, a notice, a leader's copy of a worker's request, and a
# request sent with --keep to a closed leader. `status` counts them.
#
# Memory: ${XDG_STATE_HOME:-~/.local/state}/firstmate/message-check/state.json
# holds the baseline, when each message was rung and told, and the last pass. A
# pass that finds no baseline sets it to now and leaves everything older alone.
#
# The stuck list, for Conn: ~/.config/firstmate/stuck-messages.json (folder 0700,
# file 0600; FM_STUCK_FILE moves it), written whole on every pass:
#   {"schema":"stuck.v1","at":"<UTC>","stuck":[{"to","from","id","since","state"}]}
# A message is stuck when it has been unread for over an hour. `to` is the role,
# `from` the sender's role or null, `id` the request id, else the note id or
# record name, `state` saved or delivered (bin/fm-message-state-lib.sh). Oldest
# first, at most 200. It holds no message text, path or person. A READER MUST
# TREAT A FILE OLDER THAN 15 MINUTES AS "THE CHECK IS NOT RUNNING", NEVER AS
# "ALL FINE".
#
# Remote homes and a second root home are not checked.
#
# Environment: FM_HOME (any home of the fleet; its root is used), FM_SESSIONS_DIR,
# XDG_STATE_HOME, FM_STUCK_FILE, FM_MESSAGE_TELL_TIMEOUT.
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# A pass speaks for no task and reads each home's own records.
unset FM_TASK_ID FM_TASK_INBOX FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE

LABEL=dev.firstmate.message-check
INTERVAL=300
STALE_SECS=900
RING_AFTER=600
TELL_AFTER=3600
HEARTBEAT_SECS=300
LOOKUP_MAX=3
LOOKUP_BUDGET_SECS=45
SEP=$'\037'

die() {
  printf 'fm-message-check: %s\n' "$*" >&2
  exit 1
}

usage() {
  printf '%s\n' \
    'usage: fm-message-check.sh run [--dry-run] [--json]' \
    '       fm-message-check.sh install [--print]' \
    '       fm-message-check.sh uninstall' \
    '       fm-message-check.sh status' >&2
  exit 2
}

: "${HOME:?HOME is required}"
CONFIG_DIR="$HOME/.config/firstmate"
OFF_FILE="$CONFIG_DIR/message-check.off"
STUCK_FILE=${FM_STUCK_FILE:-$CONFIG_DIR/stuck-messages.json}
MEM_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/message-check"
MEM_FILE="$MEM_DIR/state.json"

# --- homes ------------------------------------------------------------------

load_libs() {
  local lib
  for lib in wake secondmate-registry leader-label worker-label ring-idle \
    message-state message-tell roll-route; do
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-$lib-lib.sh" || die "cannot load fm-$lib-lib.sh"
  done
}

add_home() {  # <state-dir>
  HSTATE+=("$1")
  HLABEL+=("")
  HMETA+=(-)
}

# The shared home list stops at the first registry line it cannot use and drops
# the homes it had only queued. Read the registries again, line by line, and add
# every home that can be used.
add_registered_homes() {
  local i=0 home line child state known
  while [ "$i" -lt "${#HSTATE[@]}" ]; do
    home=${HSTATE[i]%/state}
    i=$((i + 1))
    [ -f "$home/data/secondmates.md" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "- "*) ;; *) continue ;; esac
      secondmate_registry_parse_line "$line" && [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
      [ -d "$SECONDMATE_REGISTRY_HOME/state" ] || continue
      child=$(CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" && pwd -P) || continue
      known=0
      for state in "${HSTATE[@]}"; do
        [ ! "$state" -ef "$child/state" ] || known=1
      done
      [ "$known" -eq 1 ] || add_home "$child/state"
    done < "$home/data/secondmates.md"
  done
}

# Sets ROOT, HSTATE (the root's state directory first) and HOMES_ERROR. A home
# list that fails half way still gives every home that can be read.
list_homes() {
  local state
  ROOT=$(fm_firstmate_root_home "$FM_HOME") || die "cannot resolve the root Firstmate home"
  FM_HOME=$ROOT
  HOMES_ERROR=
  fm_local_firstmate_state_dirs "$ROOT/state" || HOMES_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
  HSTATE=()
  HLABEL=()
  HMETA=()
  for state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    [ ! -d "$state" ] || add_home "$state"
  done
  [ "${#HSTATE[@]}" -gt 0 ] || die "no Firstmate home has a state directory"
  [ -z "$HOMES_ERROR" ] || add_registered_homes
}

# The leader label of home <index>, and the parent's record of it (HMETA). The
# labels come from the records in the listed homes, without asking Herdr.
resolve_home() {  # <index>
  local i=$1 home state meta where id label=
  [ -z "${HLABEL[i]}" ] || return 0
  home=${HSTATE[i]%/state}
  if [ "$home" -ef "$ROOT" ]; then
    HLABEL[i]=$FM_LEADER_PRIMARY_LABEL
    return 0
  fi
  for state in "${HSTATE[@]}"; do
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] || continue
      grep -qx 'kind=secondmate' "$meta" 2>/dev/null || continue
      where=$(fm_meta_get "$meta" home)
      [ -n "$where" ] && [ "$where" -ef "$home" ] || continue
      HLABEL[i]=$(fm_leader_label_of_meta "$meta")
      HMETA[i]=$meta
      [ -z "${HLABEL[i]}" ] || return 0
    done
  done
  id=$(sed -n '1p' "$home/.fm-secondmate-home" 2>/dev/null) || id=
  [ -z "$id" ] || label=$(fm_leader_label_fallback "$id")
  HLABEL[i]=${label:-${id:-leader}}
}

# The label of the home at <path>, or nothing.
home_label_of_path() {  # <path>
  local i=0
  LABEL_OUT=
  while [ "$i" -lt "${#HSTATE[@]}" ]; do
    if [ "${HSTATE[i]%/state}" -ef "$1" ]; then
      resolve_home "$i"
      LABEL_OUT=${HLABEL[i]}
      return 0
    fi
    i=$((i + 1))
  done
}

# Sets ROLE to the role label of one receiver.
receiver_role() {  # <leader|child|mate|session> <home-index> <receiver>
  local meta
  case "$1" in
    session) ROLE=$3 ;;
    leader)
      resolve_home "$2"
      ROLE=${HLABEL[$2]}
      ;;
    mate)
      meta="${HSTATE[$2]}/$3.meta"
      ROLE=$(fm_leader_label_of_meta "$meta")
      [ -n "$ROLE" ] || ROLE=$3
      ;;
    child)
      meta="${HSTATE[$2]}/$3.meta"
      ROLE=$(fm_worker_label_of_meta "$meta" 2>/dev/null) || ROLE=
      [ -n "$ROLE" ] || ROLE="fm-$3"
      ;;
  esac
}

# --- the scan ----------------------------------------------------------------

# One process reads every inbox. It prints, separated by \037:
#   base <epoch> <new: yes|no>
#   skip <reason> <count>
#   overdue <home-index>        a ledger there still waits for an answer
#   msg <kind> <home-index> <receiver> <path> <record> <age> <at> <from-kind>
#       <from-ref> <request-id> <key> <rung> <told> <sender-kind> <sender-ref>
#       <sender-home> <sender-task> <copy-note-id>
# for each unread message older than <min-age>: receivers never looked up first,
# then the one looked up longest ago, each oldest first.
scan() {  # <now> <min-age> <registry> <state-dir>...
  # shellcheck disable=SC2016 # Python, not the shell, reads the quoted text.
  python3 -I -c '
import calendar, json, os, sys, time

now, min_age = int(sys.argv[1]), int(sys.argv[2])
mem_path, root, registry, states = sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6:]
try:
    memory = json.load(open(mem_path))
    assert isinstance(memory, dict)
except Exception:
    memory = {}
baseline = memory.get("baseline")
fresh = not isinstance(baseline, int)
if fresh:
    baseline = now
seen = memory.get("messages") if isinstance(memory.get("messages"), dict) else {}
skipped, rows, looked = {}, [], {}

def clean(value):
    return "".join(c for c in str(value) if c >= " " and c != "\x7f")

def out(*fields):
    sys.stdout.write("\x1f".join(clean(f) for f in fields) + "\n")

def pairs(lines):
    found = {}
    for line in lines:
        key, eq, value = line.partition("=")
        if eq:
            found.setdefault(key, value)
    return found

# A ledger or a task record: its owners take the last value of a key.
def read_pairs(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read(16384).split("\n")
    except OSError:
        return None
    return dict(line.split("=", 1) for line in lines if "=" in line)

def entries(path):
    try:
        return list(os.scandir(path))
    except OSError:
        return []

def skip(reason):
    skipped[reason] = skipped.get(reason, 0) + 1

# A plain session has no home (`-`): its ledger and its replies are kept where
# bin/fm-ask.sh keeps them.
def sender_home_of(value):
    return value if value not in (None, "", "-") else os.environ.get("FM_ASK_HOME") or root

def message(entry, kind, index, receiver, record):
    try:
        with open(entry.path, "rb") as handle:
            raw = handle.read(8192).decode("utf-8", errors="replace")
        mtime = entry.stat().st_mtime
    except OSError:
        return
    head, _, body = raw.partition("\n--\n")
    meta = pairs(head.split("\n"))
    from_kind, from_ref = meta.get("from_kind", ""), meta.get("from_ref", "")
    reply_home, request = meta.get("reply_home", ""), meta.get("request_id", "")
    lines = body.split("\n")
    if kind != "leader" and lines[0].startswith("fm-ask request-id="):
        end = lines.index("--") if "--" in lines else len(lines)
        inner = pairs([l[len("fm-ask "):] if l.startswith("fm-ask ") else l for l in lines[:end]])
        from_kind, from_ref = inner.get("from-kind", ""), inner.get("from-ref", "")
        reply_home, request = inner.get("reply-home", ""), inner.get("request-id", "")
    if meta.get("delivery") == "fire-and-forget":
        return skip("fire-and-forget")
    if from_kind == "notice":
        return skip("notice")
    if request.endswith("-target-leader") or request.endswith("-sender-leader"):
        return skip("leader-copy")
    try:
        sent = calendar.timegm(time.strptime(meta["at"], "%Y-%m-%dT%H:%M:%SZ"))
    except (KeyError, ValueError):
        sent = int(mtime)
    at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(sent))
    if sent < baseline:
        return skip("before-install")
    peer = from_kind in ("leader", "child", "session") and request not in ("", ".", "..") and "/" not in request
    ledger = None
    if peer:
        ledger = read_pairs(os.path.join(sender_home_of(reply_home), "state", "fm-ask", request + ".meta"))
        if ledger is not None and ledger.get("kept") == "1":
            return skip("kept")
    age = now - sent
    if age <= min_age:
        return
    ledger = ledger or {}
    sender = ["", "", "", "-", ""]
    if peer:
        sender = [ledger.get("sender_kind") or from_kind,
                  ledger.get("sender_ref") or from_ref,
                  sender_home_of(ledger.get("sender_home") or reply_home),
                  ledger.get("sender_task") or "-",
                  ledger.get("target_copy_note_id", "")]
    key = "%s|%s" % (entry.path, at)
    was = seen.get(key) if isinstance(seen.get(key), dict) else {}
    who = (kind, index, receiver)
    looked[who] = max(looked.get(who, 0), int(was.get("looked_at") or 0))
    rows.append((who, sent, ["msg", kind, index, receiver, entry.path, record, age, at, from_kind, from_ref,
                             request, key, 1 if was.get("rung_at") else 0, 1 if was.get("told_at") else 0] + sender))

def records(directory, kind, index, receiver):
    for entry in entries(directory):
        if entry.name.endswith(".msg") and not entry.name.startswith(".") and entry.is_file(follow_symlinks=False):
            message(entry, kind, index, receiver, entry.name)

for index, state in enumerate(states):
    for entry in entries(os.path.join(state, "inbox")):
        if entry.name.endswith(".note") and not entry.name.startswith(".") and entry.is_file(follow_symlinks=False):
            message(entry, "leader", index, "-", entry.name[:-len(".note")])
    for entry in entries(state):
        if entry.name.endswith(".inbox") and entry.is_dir(follow_symlinks=False):
            task = entry.name[:-len(".inbox")]
            meta = read_pairs(os.path.join(state, task + ".meta")) or {}
            records(entry.path, "mate" if meta.get("kind") == "secondmate" else "child", index, task)
    for entry in entries(os.path.join(state, "fm-ask")):
        if not entry.name.endswith(".meta"):
            continue
        ledger = read_pairs(entry.path) or {}
        if ledger.get("needs_answer") == "yes" and not ledger.get("closed_at"):
            out("overdue", index)
            break
for entry in entries(registry):
    if entry.name.endswith(".inbox") and entry.is_dir(follow_symlinks=False):
        records(entry.path, "session", -1, entry.name[:-len(".inbox")])

out("base", baseline, "yes" if fresh else "no")
for reason in sorted(skipped):
    out("skip", reason, skipped[reason])
for _, _, fields in sorted(rows, key=lambda row: (looked[row[0]], row[1], row[2][4])):
    out(*fields)
' "$1" "$2" "$MEM_FILE" "$ROOT" "$3" "${@:4}"
}

# --- writing -----------------------------------------------------------------

# Publish the memory and the stuck list from the pass's event lines, separated by
# \037: rung <key> | told <key> | looked <key> |
# stuck <to> <from> <id> <since> <state> | skip <reason> <count> | ring <status>
publish() {  # <now> <baseline> <seconds> <homes> <homes-error> <events-file>
  python3 -I -c '
import json, os, sys, tempfile, time

now, baseline, seconds, homes = (int(v) for v in sys.argv[1:5])
error, events, mem_path, stuck_path, default_dir = sys.argv[5:10]
try:
    memory = json.load(open(mem_path))
    assert isinstance(memory, dict)
except Exception:
    memory = {}
messages = memory.get("messages") if isinstance(memory.get("messages"), dict) else {}
# A row goes with its message, never only because a home was not listed.
messages = {key: value for key, value in messages.items() if os.path.exists(key.rsplit("|", 1)[0])}
stuck, skipped, rings = [], {}, {}
for line in open(events, encoding="utf-8", errors="replace"):
    fields = line.rstrip("\n").split("\x1f")
    if fields[0] in ("rung", "told", "looked"):
        messages.setdefault(fields[1], {})[fields[0] + "_at"] = now
    elif fields[0] == "stuck":
        stuck.append({"to": fields[1], "from": fields[2] or None, "id": fields[3],
                      "since": fields[4], "state": fields[5]})
    elif fields[0] == "skip":
        skipped[fields[1]] = int(fields[2])
    elif fields[0] == "ring":
        rings[fields[1]] = rings.get(fields[1], 0) + 1

def publish(path, data, private_dir):
    folder = os.path.dirname(os.path.abspath(path))
    if not os.path.isdir(folder):
        os.makedirs(folder, mode=0o700, exist_ok=True)
        os.chmod(folder, 0o700)
    elif private_dir:
        os.chmod(folder, 0o700)
    handle, staging = tempfile.mkstemp(prefix=".staging.", dir=folder)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        json.dump(data, out, separators=(",", ":"))
        out.write("\n")
    os.chmod(staging, 0o600)
    os.replace(staging, path)

stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
shown = sorted(stuck, key=lambda row: row["since"])[:200]
publish(stuck_path, {"schema": "stuck.v1", "at": stamp, "stuck": shown},
        os.path.dirname(os.path.abspath(stuck_path)) == default_dir)
publish(mem_path, {"schema": "message-check.v1", "baseline": baseline, "messages": messages,
                   "last": {"at": now, "seconds": seconds, "homes": homes, "homes_error": error or None,
                            "stuck": len(stuck), "skipped": skipped, "rings": rings}}, True)
' "$1" "$2" "$3" "$4" "$5" "$6" "$MEM_FILE" "$STUCK_FILE" "$CONFIG_DIR"
}

# --- looking up a receiver ---------------------------------------------------

# Sets LK to where this pass keeps its lookup of one receiver, or returns 1.
cached_lookup() {  # <leader|child> <home-index> <receiver>
  local key="$1$SEP$2$SEP$3"
  LK=0
  while [ "$LK" -lt "$LOOKUPS" ]; do
    [ "${LK_KEY[LK]}" != "$key" ] || return 0
    LK=$((LK + 1))
  done
  return 1
}

# Whether this pass can still say something about one receiver.
may_look() {  # <leader|child> <home-index> <receiver>
  cached_lookup "$@" \
    || { [ "$LOOKUPS" -lt "$LOOKUP_MAX" ] && [ "$SECONDS" -lt "$LOOKUP_BUDGET_SECS" ]; }
}

# Sets WHO to fm-who's answer for one receiver. Returns 1 when this pass may not
# look it up any more or fm-who cannot say.
lookup() {  # <leader|child> <home-index> <receiver>
  local home
  WHO=
  if cached_lookup "$@"; then
    WHO=${LK_WHO[LK]}
    [ -n "$WHO" ]
    return
  fi
  may_look "$@" || return 1
  home=${HSTATE[$2]%/state}
  receiver_role "$1" "$2" "$3"
  WHO=$(cd / && FM_HOME="$home" FM_MAIN_HOME="$ROOT" "$SCRIPT_DIR/fm-who.sh" --json --no-sessions "$ROLE" 2>/dev/null) \
    || WHO=
  LK_KEY[LOOKUPS]="$1$SEP$2$SEP$3"
  LK_WHO[LOOKUPS]=$WHO
  LOOKUPS=$((LOOKUPS + 1))
  [ -n "$WHO" ]
}

# The words a sender reads about a receiver that has not read its request.
receiver_state() {  # <kind> <home-index> <receiver>
  local word='busy or unknown' pid
  case "$1" in
    session)
      pid=$(fm_session_meta_get "$(fm_session_meta_path "$REGISTRY" "$3")" pid)
      [ -z "$pid" ] || fm_session_pid_alive "$pid" || word=closed
      ;;
    child|leader)
      if [ "$1" = child ] && [ ! -f "${HSTATE[$2]}/$3.meta" ]; then
        word=closed
      elif lookup "$1" "$2" "$3"; then
        word=$(printf '%s' "$WHO" | python3 -I -c '
import json, sys
try:
    who = json.load(sys.stdin)
except ValueError:
    who = {}
presence = who.get("presence")
if presence == "not-running" or (not presence and who.get("can_receive") is False):
    print("closed")
elif presence == "open-not-listening":
    print("open but not listening")
else:
    print("busy or unknown")
')
      fi
      ;;
  esac
  printf -v STATE_WORD '%s' "$word"
}

watcher_dead() {  # <state-dir>
  [ "$(fm_path_age "$1/.last-watcher-beat")" -gt "$HEARTBEAT_SECS" ]
}

# --- the pass ----------------------------------------------------------------

split_row() {  # <row>
  IFS=$SEP read -r _ M_KIND M_HOME M_WHO M_PATH M_RECORD M_AGE M_AT M_FROM_KIND M_FROM_REF \
    M_REQUEST M_KEY M_RUNG M_TOLD M_S_KIND M_S_REF M_S_HOME M_S_TASK M_S_COPY <<<"$1"
}

say() {
  [ "$JSON" -eq 1 ] || printf 'message-check: %s\n' "$*"
}

# Record <event> for every waiting message of one receiver.
mark_receiver() {  # <event> <kind:home:receiver>
  local j=0
  while [ "$j" -lt "$ROW_COUNT" ]; do
    split_row "${ROWS[j]}"
    j=$((j + 1))
    [ "$M_KIND:$M_HOME:$M_WHO" = "$2" ] || continue
    printf '%s%s%s\n' "$1" "$SEP" "$M_KEY" >> "$EVENTS"
  done
}

# Ring each receiver that has a message between 10 and 60 minutes old and no ring
# yet, once, when its own loop will not.
ring_pass() {
  local i=0 done_keys='|' receiver state meta record ring_record oldest rc verdict
  while [ "$i" -lt "$ROW_COUNT" ]; do
    split_row "${ROWS[i]}"
    i=$((i + 1))
    case "$M_KIND" in leader|child) ;; *) continue ;; esac
    [ "$M_AGE" -gt "$RING_AFTER" ] && [ "$M_AGE" -le "$TELL_AFTER" ] && [ "$M_RUNG" -eq 0 ] || continue
    receiver="$M_KIND:$M_HOME:$M_WHO"
    case "$done_keys" in *"|$receiver|"*) continue ;; esac
    state=${HSTATE[M_HOME]}
    record=$M_PATH
    if [ "$M_KIND" = leader ]; then
      # A typed line in an away leader's tab reads as the owner coming back.
      if _fm_roll_home_away "$state"; then
        done_keys="$done_keys$receiver|"
        continue
      fi
    else
      meta="$state/$M_WHO.meta"
      { [ -f "$meta" ] && watcher_dead "$state"; } || continue
      # The watcher gave up on this record.
      [ "$(cat "$state/$M_WHO.inbox/.escalated" 2>/dev/null || true)" != "$M_RECORD" ] || continue
    fi
    done_keys="$done_keys$receiver|"
    receiver_role "$M_KIND" "$M_HOME" "$M_WHO"
    if [ "$DRY" -eq 1 ]; then
      say "would check $ROLE for a wake-up line"
      continue
    fi
    may_look "$M_KIND" "$M_HOME" "$M_WHO" || continue
    if ! lookup "$M_KIND" "$M_HOME" "$M_WHO"; then
      mark_receiver looked "$receiver"
      continue
    fi
    if [ "$M_KIND" = leader ]; then
      resolve_home "$M_HOME"
      ring_record=$(fm_ring_idle_leader_record "${HMETA[M_HOME]}" "${state%/state}")
    else
      ring_record=$meta
      # The watcher may be back since the scan.
      watcher_dead "$state" || continue
    fi
    [ -n "$ring_record" ] || continue
    rc=0
    FM_HOME="${state%/state}" fm_ring_idle_wake "$M_KIND" "$WHO" "$ring_record" "$record" || rc=$?
    printf 'ring%s%s\n' "$SEP" "$FM_RING_IDLE_STATUS" >> "$EVENTS"
    mark_receiver looked "$receiver"
    split_row "${ROWS[i - 1]}"
    receiver_role "$M_KIND" "$M_HOME" "$M_WHO"
    say "ring $ROLE: $FM_RING_IDLE_STATUS"
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || continue
    printf '%s\n' "$ROLE" >> "$RUNG_LIST"
    if [ "$M_KIND" = child ]; then
      verdict=reached
      [ "$rc" -eq 0 ] || verdict=failed
      oldest=$(fm_task_inbox_oldest_unhandled "$state" "$M_WHO") || oldest=$record
      fm_task_inbox_record_ring "$state" "$M_WHO" "$oldest" "$verdict" \
        || say "ring $ROLE: the ring count could not be recorded"
    fi
    # One line names the whole inbox: every waiting message of it is rung.
    mark_receiver rung "$receiver"
  done
}

# Tell the sender of each peer request that is still unread after an hour, once.
tell_pass() {
  local i=0 text rc
  while [ "$i" -lt "$ROW_COUNT" ]; do
    split_row "${ROWS[i]}"
    i=$((i + 1))
    [ "$M_AGE" -gt "$TELL_AFTER" ] && [ "$M_TOLD" -eq 0 ] && [ -n "$M_S_KIND" ] || continue
    # An answer recorded without an acknowledgement is an answer.
    if fm_message_find_reply "$M_S_HOME" "$M_REQUEST" "$M_S_COPY" >/dev/null; then
      [ "$DRY" -eq 1 ] || printf 'told%s%s\n' "$SEP" "$M_KEY" >> "$EVENTS"
      continue
    fi
    receiver_role "$M_KIND" "$M_HOME" "$M_WHO"
    if [ "$DRY" -eq 1 ]; then
      say "would tell $M_S_REF that request $M_REQUEST to $ROLE is unread"
      continue
    fi
    # The notice is written once, so it waits for a pass that can name the state.
    case "$M_KIND" in
      leader) may_look "$M_KIND" "$M_HOME" "$M_WHO" || continue ;;
      child)
        [ ! -f "${HSTATE[M_HOME]}/$M_WHO.meta" ] || may_look "$M_KIND" "$M_HOME" "$M_WHO" || continue
        ;;
    esac
    receiver_state "$M_KIND" "$M_HOME" "$M_WHO"
    receiver_role "$M_KIND" "$M_HOME" "$M_WHO"
    text="Notice, not a request: your request $M_REQUEST to $ROLE is still unread after 1 hour. $ROLE is $STATE_WORD. It stays saved; do not send it again."
    rc=0
    fm_message_tell late "$M_REQUEST" "$M_S_KIND" "$M_S_REF" "$M_S_HOME" "$M_S_TASK" "$text" || rc=$?
    # 2: the sender's home did not answer in time, so the next pass tries again.
    [ "$rc" -ne 2 ] || { say "request $M_REQUEST: its sender could not be told yet"; continue; }
    if [ "$rc" -eq 0 ]; then
      say "told $M_S_REF that request $M_REQUEST to $ROLE is unread"
      printf '%s\n' "$M_REQUEST" >> "$TOLD_LIST"
    else
      say "request $M_REQUEST: there is no way to reach its sender"
    fi
    printf 'told%s%s\n' "$SEP" "$M_KEY" >> "$EVENTS"
  done
}

# One event per stuck message; publish sorts them and keeps the oldest 200.
stuck_pass() {
  local i=0 word from state id
  while [ "$i" -lt "$ROW_COUNT" ]; do
    split_row "${ROWS[i]}"
    i=$((i + 1))
    [ "$M_AGE" -gt "$TELL_AFTER" ] || continue
    case "$M_KIND" in
      leader) word=$(fm_message_state_note "${HSTATE[M_HOME]}" "$M_RECORD") || continue ;;
      child|mate) word=$(fm_message_state_task "${HSTATE[M_HOME]}" "$M_WHO" "$M_RECORD") || continue ;;
      session) word=$(fm_message_state_session "$REGISTRY" "$M_WHO" "$M_RECORD" "$M_REQUEST") || continue ;;
    esac
    case "$word" in saved|delivered) ;; *) continue ;; esac
    from=
    # A reply copy names the home that answered, not a role: any path is turned
    # into that home's label, or dropped.
    case "$M_FROM_KIND" in
      leader|child|session|peer-reply) from=$M_FROM_REF ;;
    esac
    case "$from" in
      */*)
        home_label_of_path "$from"
        from=$LABEL_OUT
        ;;
    esac
    receiver_role "$M_KIND" "$M_HOME" "$M_WHO"
    id=${M_REQUEST:-$M_RECORD}
    printf 'stuck%s%s%s%s%s%s%s%s%s%s\n' "$SEP" "$ROLE" "$SEP" "$from" "$SEP" "$id" "$SEP" "$M_AT" "$SEP" "$word" >> "$EVENTS"
  done
}

# `fm-ask overdue` for each home that still waits for an answer.
overdue_pass() {
  local i counts
  for i in $OVERDUE_HOMES; do
    counts=$(FM_HOME="${HSTATE[i]%/state}" "$SCRIPT_DIR/fm-ask.sh" overdue --home "${HSTATE[i]%/state}" 2>/dev/null </dev/null) || counts=
    resolve_home "$i"
    case "$counts" in
      '') say "overdue: ${HLABEL[i]} could not be checked" ;;
      *'"answered":0,"noanswer":0,"gone":0,"failed":0}') ;;
      *) say "overdue ${HLABEL[i]}: $counts" ;;
    esac
  done
}

WORK=
cleanup() {
  if [ -n "$WORK" ]; then
    rm -f "$WORK/scan" "$WORK/events" "$WORK/rung" "$WORK/told"
    rmdir "$WORK" 2>/dev/null || true
  fi
  [ "$LOCKED" -eq 0 ] || fm_lock_release "$MEM_DIR/.lock"
}

cmd_run() {
  local now line tag a b base_new homes_word
  DRY=0
  JSON=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) DRY=1 ;;
      --json) JSON=1 ;;
      *) usage ;;
    esac
    shift
  done
  [ ! -e "$OFF_FILE" ] || return 0
  command -v python3 >/dev/null 2>&1 || die "python3 is not installed"
  load_libs
  list_homes
  REGISTRY=$(fm_session_registry_dir)

  LOCKED=0
  trap cleanup EXIT
  if [ "$DRY" -eq 0 ]; then
    (umask 077 && mkdir -p "$MEM_DIR") || die "cannot create $MEM_DIR"
    fm_lock_try_acquire "$MEM_DIR/.lock" || return 0
    LOCKED=1
  fi
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-message-check.XXXXXX") || die "cannot make a temporary folder"
  EVENTS="$WORK/events"
  RUNG_LIST="$WORK/rung"
  TOLD_LIST="$WORK/told"
  : > "$EVENTS"
  : > "$RUNG_LIST"
  : > "$TOLD_LIST"
  [ -z "$HOMES_ERROR" ] || printf 'message-check: home list is incomplete: %s\n' "$HOMES_ERROR" >&2

  now=$(date +%s)
  scan "$now" "$RING_AFTER" "$REGISTRY" "${HSTATE[@]}" > "$WORK/scan" || die "the scan failed"
  ROWS=()
  ROW_COUNT=0
  OVERDUE_HOMES=
  BASELINE=$now
  while IFS= read -r line; do
    IFS=$SEP read -r tag a b <<<"$line"
    case "$tag" in
      msg)
        ROWS[ROW_COUNT]=$line
        ROW_COUNT=$((ROW_COUNT + 1))
        ;;
      overdue) OVERDUE_HOMES="$OVERDUE_HOMES $a" ;;
      base)
        BASELINE=$a
        base_new=$b
        [ "$base_new" != yes ] || say "no baseline yet: messages from before now are left alone"
        ;;
      skip) printf '%s\n' "$line" >> "$EVENTS" ;;
    esac
  done < "$WORK/scan"

  LOOKUPS=0
  LK_KEY=()
  LK_WHO=()
  # A notice is written once, so it gets the lookups first.
  tell_pass
  ring_pass
  if [ "$DRY" -eq 0 ]; then
    overdue_pass
  fi
  stuck_pass
  if [ "$DRY" -eq 0 ]; then
    publish "$(date +%s)" "$BASELINE" "$SECONDS" "${#HSTATE[@]}" "$HOMES_ERROR" "$EVENTS" \
      || die "the memory or the stuck list could not be written"
  fi
  homes_word=${#HSTATE[@]}
  if [ "$JSON" -eq 1 ]; then
    python3 -I -c '
import json, sys
events, rung, told = sys.argv[1:4]
rows = [line.rstrip("\n").split("\x1f") for line in open(events, encoding="utf-8", errors="replace")]
print(json.dumps({
    "schema": "message-check.v1",
    "dry_run": sys.argv[4] == "1",
    "homes": int(sys.argv[5]),
    "homes_error": sys.argv[6] or None,
    "waiting": int(sys.argv[7]),
    "rung": open(rung, encoding="utf-8").read().split(),
    "told": open(told, encoding="utf-8").read().split(),
    "stuck": sum(1 for row in rows if row[0] == "stuck"),
    "skipped": {row[1]: int(row[2]) for row in rows if row[0] == "skip"},
}, separators=(",", ":")))
' "$EVENTS" "$RUNG_LIST" "$TOLD_LIST" "$DRY" "$homes_word" "$HOMES_ERROR" "$ROW_COUNT"
  elif [ "$DRY" -eq 1 ]; then
    printf 'message-check: dry run: %s homes, %s unread over 10 minutes, %s stuck\n' \
      "$homes_word" "$ROW_COUNT" "$(grep -c "^stuck$SEP" "$EVENTS" || true)"
    awk -F "$SEP" '$1 == "skip" { printf "message-check: left alone: %s %s\n", $3, $2 }' "$EVENTS"
  fi
}

# --- the job -----------------------------------------------------------------

job_paths() {
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST="$PLIST_DIR/$LABEL.plist"
  LOG_DIR="$HOME/Library/Logs"
  LOG="$LOG_DIR/$LABEL.log"
}

render_plist() {  # <script> <root> <path-variable>
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$1</string>
		<string>run</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>$HOME</string>
		<key>FM_HOME</key>
		<string>$2</string>
		<key>PATH</key>
		<string>$3</string>
	</dict>
	<key>StartInterval</key>
	<integer>$INTERVAL</integer>
	<key>RunAtLoad</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>StandardOutPath</key>
	<string>$LOG</string>
	<key>StandardErrorPath</key>
	<string>$LOG</string>
</dict>
</plist>
XML
}

cmd_install() {
  local print=0 tool missing='' script plist old now i=0 uid out staging
  case "$#:${1:-}" in
    0:) ;;
    1:--print) print=1 ;;
    *) usage ;;
  esac
  for tool in claude herdr jq python3 launchctl; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  [ -z "$missing" ] || die "not found on PATH:$missing"
  load_libs
  list_homes
  REGISTRY=$(fm_session_registry_dir)
  job_paths
  script="$SCRIPT_DIR/fm-message-check.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/fm-remote-job-lib.sh" || die "cannot load fm-remote-job-lib.sh"
  for tool in "$script" "$ROOT" "$HOME" "$PATH" "$LOG"; do
    fm_remote_job_plist_safe_path "$tool" || die "cannot put this safely in a property list: $tool"
  done
  plist=$(render_plist "$script" "$ROOT" "$PATH")
  now=$(date +%s)
  old=$(scan "$now" "$RING_AFTER" "$REGISTRY" "${HSTATE[@]}" \
    | awk -F "$SEP" '$1 == "skip" && $2 == "before-install" { n = $3 } END { print n + 0 }') \
    || die "the scan failed"

  printf '%s\n\n' "$plist"
  printf 'plist: %s\n' "$PLIST"
  printf 'homes:\n'
  for i in "${HSTATE[@]}"; do
    printf '  %s\n' "${i%/state}"
  done
  [ -z "$HOMES_ERROR" ] || printf 'home list is incomplete: %s\n' "$HOMES_ERROR"
  printf 'unread messages from before the install, left alone: %s\n' "$old"
  [ "$print" -eq 0 ] || return 0

  (umask 077 && mkdir -p "$MEM_DIR") || die "cannot create $MEM_DIR"
  python3 -I -c '
import json, os, sys, tempfile
path, now = sys.argv[1], int(sys.argv[2])
try:
    memory = json.load(open(path))
    assert isinstance(memory, dict)
except Exception:
    memory = {}
if not isinstance(memory.get("baseline"), int):
    memory.update({"schema": "message-check.v1", "baseline": now})
    handle, staging = tempfile.mkstemp(prefix=".staging.", dir=os.path.dirname(path))
    with os.fdopen(handle, "w") as out:
        json.dump(memory, out, separators=(",", ":"))
    os.replace(staging, path)
' "$MEM_FILE" "$now" || die "could not record the baseline"

  mkdir -p "$PLIST_DIR" "$LOG_DIR" || die "cannot create $PLIST_DIR"
  [ ! -L "$PLIST_DIR" ] || die "$PLIST_DIR is a link"
  staging="$PLIST_DIR/.$LABEL.plist.tmp.$$"
  printf '%s\n' "$plist" > "$staging" || die "cannot write $staging"
  chmod 0644 "$staging"
  mv -f "$staging" "$PLIST" || die "cannot publish $PLIST"

  uid=$(id -u)
  launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  i=0
  while launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1; do
    [ "$i" -lt 100 ] || die "launchd did not finish removing $LABEL"
    i=$((i + 1))
    sleep 0.1
  done
  out=$(launchctl bootstrap "gui/$uid" "$PLIST" 2>&1) || die "launchctl bootstrap refused: ${out:-no diagnostic}"
  out=$(launchctl kickstart -k "gui/$uid/$LABEL" 2>&1) || die "launchctl kickstart refused: ${out:-no diagnostic}"
  printf 'installed: %s runs every %s seconds\n' "$LABEL" "$INTERVAL"
}

cmd_uninstall() {
  [ "$#" -eq 0 ] || usage
  job_paths
  command -v launchctl >/dev/null 2>&1 || die "not found on PATH: launchctl"
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  rm -f "$PLIST" || die "cannot remove $PLIST"
  printf 'uninstalled: %s; the memory and the stuck list stay\n' "$LABEL"
}

cmd_status() {
  local installed=no loaded=unknown off=no
  [ "$#" -eq 0 ] || usage
  job_paths
  [ ! -f "$PLIST" ] || installed=yes
  if command -v launchctl >/dev/null 2>&1; then
    loaded=no
    ! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || loaded=yes
  fi
  [ ! -e "$OFF_FILE" ] || off=yes
  printf 'installed: %s\nloaded: %s\nswitched off: %s\n' "$installed" "$loaded" "$off"
  command -v python3 >/dev/null 2>&1 || die "python3 is not installed"
  python3 -I -c '
import json, sys, time
path, limit = sys.argv[1], int(sys.argv[2])
try:
    last = json.load(open(path))["last"]
    at = int(last["at"])
except Exception:
    print("last pass: never")
    sys.exit(1)
age = int(time.time()) - at
print("last pass: %s (%ds ago), took %ds, %d homes"
      % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at)), age, last.get("seconds", 0), last.get("homes", 0)))
if last.get("homes_error"):
    print("home list was incomplete: %s" % last["homes_error"])
def counts(value):
    return ", ".join("%s %d" % (k, v) for k, v in sorted(value.items())) or "none"
print("stuck: %d" % last.get("stuck", 0))
print("left alone: %s" % counts(last.get("skipped", {})))
print("wake-up lines in the last pass: %s" % counts(last.get("rings", {})))
sys.exit(0 if age <= limit else 1)
' "$MEM_FILE" "$STALE_SECS"
}

[ "$#" -ge 1 ] || usage
command=$1
shift
case "$command" in
  run) cmd_run "$@" ;;
  install) cmd_install "$@" ;;
  uninstall) cmd_uninstall "$@" ;;
  status) cmd_status "$@" ;;
  *) usage ;;
esac
