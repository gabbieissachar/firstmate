#!/usr/bin/env bash
# fm-message-tell-lib.sh - what a sender learns when a peer request gets no
# answer. ONE owner of:
#   - the once-only notice to a sender: its words, and how it reaches each kind
#     of sender;
#   - finding a worker's answer in the sender's inbox;
#   - the report of the messages a cleaned-up task never acknowledged.
# bin/fm-ask.sh (status, answer, overdue) and bin/fm-teardown.sh use it.
#
# fm_message_tell <kind> <request-id> <sender-kind> <sender-ref> <sender-home> <sender-task> <text>
#   <kind>         late, noanswer or gone
#   <sender-kind>  leader, child or session, as the request ledger says
#   Returns 0 when the notice is saved for the sender, 1 when there is no way to
#   reach them.
#
# Where the notice goes:
#   a worker that still has <sender-home>/state/<sender-task>.meta
#                  its steering inbox, fire-and-forget
#   a leader, or a worker that is gone
#                  a note in <sender-home>'s inbox from kind `notice`, with the
#                  request id notice-<kind>-<request-id>
#   a registered session
#                  its registry inbox, fire-and-forget, as a request from kind
#                  `notice` that `fm-session ack <its id>` clears
#   an unregistered session
#                  nowhere: return 1
#
# Once only: the note's request id and the idempotent inbox write both keep the
# record already there, so the same call twice leaves one notice, also after a
# crash between telling and marking. That needs the same text both times, so a
# text names only the request id, the receiver and when the request was sent:
# never the current time and never the message's words. A notice is not a
# request: nothing tracks it, and nothing here types into a pane.
#
# Also:
#   fm_message_id <prefix> <id>      <prefix>-<id>, the id part hashed when the
#                                    whole would pass 128 characters
#   fm_message_notice_text <noanswer|gone> <request-id> <role> <sent-at>
#   fm_message_find_reply <home> <request-id> [<alternate-id>]
#   fm_message_report_unread <state> <task-id> <data> <home>
#
# Sourced, never executed.

_FM_MESSAGE_TELL_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Both are lint roots of their own; a caller that sourced them already keeps its copy.
if ! declare -F fm_task_inbox_write_idempotent >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_MESSAGE_TELL_DIR/fm-task-inbox-lib.sh"
fi
if ! declare -F fm_session_registry_dir >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_MESSAGE_TELL_DIR/fm-session-lib.sh"
fi

# Notices a single cleanup sends at most.
FM_MESSAGE_TELL_MAX=20

fm_message_id() {  # <prefix> <id>
  local joined="$1-$2" digest
  if [ "${#joined}" -gt 128 ]; then
    if command -v shasum >/dev/null 2>&1; then
      digest=$(printf '%s' "$2" | shasum -a 256) || return 1
    else
      digest=$(printf '%s' "$2" | sha256sum) || return 1
    fi
    joined="$1-${digest%% *}"
  fi
  printf '%s' "$joined"
}

fm_message_notice_text() {  # <noanswer|gone> <request-id> <role> <sent-at>
  local kind=$1 id=$2 role=$3 sent=${4:+, sent $4}
  case "$kind" in
    noanswer)
      printf 'Notice, not a request: no answer came to your request %s to %s%s. %s took it and recorded no answer. A later answer still shows in: fm-ask status %s' \
        "$id" "$role" "$sent" "$role" "$id"
      ;;
    gone)
      printf 'Notice, not a request: no answer came to your request %s to %s%s. %s was cleaned up.' \
        "$id" "$role" "$sent" "$role"
      ;;
    *) return 1 ;;
  esac
}

fm_message_tell() {  # <kind> <request-id> <sender-kind> <sender-ref> <sender-home> <sender-task> <text>
  local kind=$1 request=$2 sender_kind=$3 sender_ref=$4 home=$5 task=$6 text=$7 id registry body rc=0
  case "$kind" in late|noanswer|gone) ;; *) return 1 ;; esac
  case "$text" in 'Notice, not a request:'*) ;; *) text="Notice, not a request: $text" ;; esac
  id=$(fm_message_id "notice-$kind" "$request") || return 1
  case "$sender_kind" in
    session)
      registry=$(fm_session_registry_dir)
      fm_session_name_valid "$sender_ref" && [ -f "$(fm_session_meta_path "$registry" "$sender_ref")" ] || return 1
      body=$(printf 'fm-ask request-id=%s\nfrom-kind=notice\nfrom-ref=fm-ask\nreply-home=-\n--\n%s' "$id" "$text")
      fm_task_inbox_write_idempotent "$registry" "$sender_ref" "$body" fire-and-forget >/dev/null || return 1
      return 0
      ;;
    child)
      if [ -n "$task" ] && [ "$task" != - ] && [ -f "$home/state/$task.meta" ]; then
        fm_task_inbox_write_idempotent "$home/state" "$task" "$text" fire-and-forget >/dev/null || return 1
        return 0
      fi
      ;;
    leader) ;;
    *) return 1 ;;
  esac
  [ -d "$home/state" ] || return 1
  printf '%s' "$text" \
    | env -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ROOT_OVERRIDE \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      "$_FM_MESSAGE_TELL_DIR/fm-inbox.sh" note --request-id "$id" --from-kind notice --from-ref fm-ask - \
      >/dev/null 2>&1 || rc=$?
  # 3: the note is saved and only its wake did not land.
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]
}

# The answer a worker's request got: the note `Peer reply to request <id>:` in
# <home>'s inbox. Prints its text and returns 1 when there is none.
fm_message_find_reply() {  # <home> <request-id> [<alternate-id>]
  local home=$1 found
  local -a want
  want=(-e "^Peer reply to request $2:")
  [ -z "${3:-}" ] || want+=(-e "^Peer reply to request $3:")
  # One grep over all notes, not one per note: homes keep thousands of them.
  found=$(find "$home/state/inbox" "$home/state/inbox/handled" -maxdepth 1 -type f -name '*.note' \
    -exec grep -l "${want[@]}" {} + 2>/dev/null | sed -n '1p') || true
  [ -n "$found" ] || return 1
  awk '
    $0 == "--" && !body { body=1; next }
    body {
      if (!seen) {
        sub(/^Peer reply to request [^:]+:/, "")
        seen=1
        if ($0 == "") next
      }
      print
    }
  ' "$found"
}

# One inbox record as fields separated by \037: peer|steer, request id, sender
# kind, sender, reply home, yes when the sender is <home>'s own leader, age,
# send time, first 100 characters of the text without control characters.
# Prints `skip` for a fire-and-forget record.
_fm_message_record_fields() {  # <record-path> <home>
  python3 -I -c '
import calendar, os, sys, time, unicodedata
path, home = sys.argv[1:3]
raw = open(path, "rb").read().decode("utf-8", errors="replace")
head, sep, body = raw.partition("\n--\n")
if not sep:
    head, body = "", raw
meta = dict(line.split("=", 1) for line in head.split("\n") if "=" in line)
if meta.get("delivery") == "fire-and-forget":
    print("skip")
    sys.exit(0)
try:
    sent = calendar.timegm(time.strptime(meta["at"], "%Y-%m-%dT%H:%M:%SZ"))
except (KeyError, ValueError):
    sent = os.path.getmtime(path)
seconds = max(0, int(time.time() - sent))
if seconds >= 172800:
    age = "%dd" % (seconds // 86400)
elif seconds >= 3600:
    age = "%dh" % (seconds // 3600)
else:
    age = "%dm" % (seconds // 60)
kind, request, inner = "steer", "", {}
lines = body.split("\n")
if lines[0].startswith("fm-ask request-id=") and "--" in lines:
    kind = "peer"
    end = lines.index("--")
    for line in lines[:end]:
        line = line[len("fm-ask "):] if line.startswith("fm-ask ") else line
        key, found, value = line.partition("=")
        if found:
            inner[key] = value
    request = inner.get("request-id", "")
    body = "\n".join(lines[end + 1:])
reply_home = inner.get("reply-home", "")
own = "no"
if inner.get("from-kind") == "leader" and reply_home not in ("", "-"):
    if os.path.realpath(reply_home) == os.path.realpath(home):
        own = "yes"
def clean(text):
    text = "".join(" " if c in "\r\n\t" else c for c in text)
    return "".join(c for c in text if unicodedata.category(c)[0] != "C")
fields = [kind, request, inner.get("from-kind", ""), inner.get("from-ref", ""), reply_home, own, age,
          meta.get("at", ""), clean(body).strip()[:100]]
sys.stdout.buffer.write("\x1f".join([fields[0]] + [clean(f) for f in fields[1:]]).encode("utf-8"))
' "$1" "$2"
}

# Tell the sender of an unread peer request that its receiver is gone. Returns 1
# only when the sender should have been told and could not be.
_fm_message_tell_unread() {  # <home> <role> <request-id> <sender-kind> <sender-ref> <reply-home> <sent-at>
  local home=$1 role=$2 request=$3 kind=$4 ref=$5 sender_home=$6 sent=$7 ledger_home ledger task=- alternate=''
  fm_session_request_id_valid "$request" || return 1
  ledger_home=$sender_home
  if [ "$ledger_home" = - ]; then
    ledger_home=${FM_ASK_HOME:-$(fm_firstmate_root_home "$home")}
    sender_home=$ledger_home
  fi
  # The record does not name the sender's task; the ledger does.
  ledger="$ledger_home/state/fm-ask/$request.meta"
  if [ -f "$ledger" ]; then
    kind=$(fm_session_meta_get "$ledger" sender_kind)
    ref=$(fm_session_meta_get "$ledger" sender_ref)
    sender_home=$(fm_session_meta_get "$ledger" sender_home)
    task=$(fm_session_meta_get "$ledger" sender_task)
    role=$(fm_session_meta_get "$ledger" target_role)
    sent=$(fm_session_meta_get "$ledger" sent_at)
    alternate=$(fm_session_meta_get "$ledger" target_copy_note_id)
  fi
  # Answered without being acknowledged, as a leader answering its copy does.
  ! fm_message_find_reply "$sender_home" "$request" "$alternate" >/dev/null || return 0
  fm_message_tell gone "$request" "$kind" "$ref" "$sender_home" "$task" \
    "$(fm_message_notice_text gone "$request" "$role" "$sent")"
}

# Move every unacknowledged record of <task-id> out of its inbox into
# <data>/<task-id>/unread-messages, print one line for each, and tell the sender
# of a peer request unless it is <home>'s own leader, who reads these lines. The
# last line is `total: <count phrase>`; nothing is printed when nothing is unread.
# Every step may fail without stopping the rest.
fm_message_report_unread() {  # <state> <task-id> <data> <home>
  local state=$1 task=$2 data=$3 home=$4 keep record name dest number fields role note where word
  local kind request from_kind from_ref reply_home own age sent preview from
  local count=0 lost=0 told=0
  keep="$data/$task/unread-messages"
  role=$(fm_worker_label_of_meta "$state/$task.meta" 2>/dev/null) || role=
  [ -n "$role" ] || role=$task
  for record in "$state/$task.inbox"/*.msg; do
    [ -f "$record" ] || continue
    fields=$(_fm_message_record_fields "$record" "$home") || fields=
    [ "$fields" != skip ] || continue
    IFS=$'\037' read -r kind request from_kind from_ref reply_home own age sent preview <<<"$fields"
    count=$((count + 1))
    name=${record##*/}
    dest="$keep/$name"
    number=1
    while [ -e "$dest" ] || [ -L "$dest" ]; do
      number=$((number + 1))
      dest="$keep/${name%.msg}.$number.msg"
    done
    note=
    if ! { mkdir -p "$keep" && mv "$record" "$dest"; } 2>/dev/null; then
      lost=$((lost + 1))
      note=' (could not be kept)'
    fi
    from="sender unknown"
    [ "$kind" != steer ] || from="this home's own steer"
    if [ "$kind" = peer ]; then
      from="from $from_ref, request $request"
      if [ "$own" != yes ] && [ "$told" -lt "$FM_MESSAGE_TELL_MAX" ]; then
        told=$((told + 1))
        _fm_message_tell_unread "$home" "$role" "$request" "$from_kind" "$from_ref" "$reply_home" "$sent" \
          || note="$note (the sender could not be told)"
      fi
    fi
    printf 'unread message %s (%s old, %s)%s: %s\n' "$name" "${age:-unknown}" "$from" "$note" "$preview"
  done
  [ "$count" -gt 0 ] || return 0
  where=$keep
  [ "$data" != "$home/data" ] || where="data/$task/unread-messages"
  word=messages
  [ "$count" -ne 1 ] || word=message
  if [ "$lost" -eq 0 ]; then
    printf 'total: %s unread %s, kept in %s\n' "$count" "$word" "$where"
  else
    printf 'total: %s unread %s, %s kept in %s, %s could not be kept\n' \
      "$count" "$word" "$((count - lost))" "$where" "$lost"
  fi
}
