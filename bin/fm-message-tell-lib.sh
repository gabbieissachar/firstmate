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
#   reach them, and 2 when it was not done within FM_MESSAGE_TELL_TIMEOUT
#   seconds (default 20): call it again later. The bound is for another home's
#   lock, which must never hang a cleanup or a check.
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
# Once only: a note keeps its request id, and an inbox keeps the words of the
# first call for a notice id in <inbox>/.notices/, so a second call leaves one
# notice even when its words differ, also after a crash between telling and
# marking. A text names the request id, the receiver and when the request was
# sent, never the message's own words. A notice is not a request: nothing tracks
# it, and nothing here types into a pane. The words come from records anyone on
# this account can write, so only a path-safe request id is told at all, and a
# role or a time that is not a plain name or a time stamp is left out.
#
# Also:
#   fm_message_id <prefix> <id>      <prefix>-<id>, the id part hashed when the
#                                    whole would pass 128 characters
#   fm_message_notice_text <noanswer|gone|unread> <request-id> <role> <sent-at>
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
if ! declare -F fm_run_timed >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_MESSAGE_TELL_DIR/fm-timeout-lib.sh"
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

fm_message_notice_text() {  # <noanswer|gone|unread> <request-id> <role> <sent-at>
  local kind=$1 id=$2 role=$3 sent=
  case "$role" in ''|*[!A-Za-z0-9._:-]*) role='the receiver' ;; esac
  case "${4:-}" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) sent=", sent $4" ;;
  esac
  case "$kind" in
    noanswer)
      printf 'Notice, not a request: no answer came to your request %s to %s%s. %s took it and recorded no answer. A later answer still shows in: fm-ask status %s' \
        "$id" "$role" "$sent" "$role" "$id"
      ;;
    gone)
      printf 'Notice, not a request: no answer came to your request %s to %s%s. %s was cleaned up.' \
        "$id" "$role" "$sent" "$role"
      ;;
    unread)
      printf 'Notice, not a request: %s was cleaned up before it read your request %s%s.' "$role" "$id" "$sent"
      ;;
    *) return 1 ;;
  esac
}

# The words the first call used for <notice-id> in <inbox>, claiming <text> when
# there are none yet. A hard link, so two calls at once agree.
_fm_message_first_text() {  # <inbox> <notice-id> <text>
  local dir="$1/.notices" staging
  mkdir -p "$dir" || return 1
  if [ ! -f "$dir/$2" ]; then
    staging=$(mktemp "$dir/.staging.XXXXXX") || return 1
    printf '%s' "$3" > "$staging" || { rm -f "$staging"; return 1; }
    ln "$staging" "$dir/$2" 2>/dev/null || true
    rm -f "$staging"
  fi
  cat "$dir/$2"
}

# The delivery itself, without the bound fm_message_tell puts around it.
_fm_message_tell_now() {  # <kind> <request-id> <sender-kind> <sender-ref> <sender-home> <sender-task> <text>
  local kind=$1 request=$2 sender_kind=$3 sender_ref=$4 home=$5 task=$6 text=$7 id registry body rc=0
  case "$text" in 'Notice, not a request:'*) ;; *) text="Notice, not a request: $text" ;; esac
  id=$(fm_message_id "notice-$kind" "$request") || return 1
  case "$sender_kind" in
    session)
      registry=$(fm_session_registry_dir)
      fm_session_name_valid "$sender_ref" && [ -f "$(fm_session_meta_path "$registry" "$sender_ref")" ] || return 1
      text=$(_fm_message_first_text "$registry/$sender_ref.inbox" "$id" "$text") || return 1
      body=$(printf 'fm-ask request-id=%s\nfrom-kind=notice\nfrom-ref=fm-ask\nreply-home=-\n--\n%s' "$id" "$text")
      fm_task_inbox_write_idempotent "$registry" "$sender_ref" "$body" fire-and-forget >/dev/null || return 1
      return 0
      ;;
    child)
      if [ -n "$task" ] && [ "$task" != - ] && [ -f "$home/state/$task.meta" ]; then
        text=$(_fm_message_first_text "$home/state/$task.inbox" "$id" "$text") || return 1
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
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || return 1
}

fm_message_tell() {  # <kind> <request-id> <sender-kind> <sender-ref> <sender-home> <sender-task> <text>
  local rc=0
  case "$1" in late|noanswer|gone) ;; *) return 1 ;; esac
  fm_session_request_id_valid "$2" || return 1
  # shellcheck disable=SC2016 # the child shell expands its own arguments
  fm_run_timed "${FM_MESSAGE_TELL_TIMEOUT:-20}" "$BASH" -c \
    '. "$1/fm-message-tell-lib.sh" && shift && _fm_message_tell_now "$@"' \
    fm-message-tell "$_FM_MESSAGE_TELL_DIR" "$@" </dev/null >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# The answer a request got: a note in <home>'s inbox whose first line is `Peer
# reply to request <id>:`, or the reply <home>'s own leader recorded on its copy
# (the alternate id), which is not copied when sender and receiver share a home.
# Prints its text and returns 1 when there is none.
fm_message_find_reply() {  # <home> <request-id> [<alternate-id>]
  local home=$1 request=$2 alternate=${3:-} file
  local -a want
  want=(-e "Peer reply to request $request:")
  [ -z "$alternate" ] || want+=(-e "Peer reply to request $alternate:")
  # One grep over all notes, not one per note: homes keep thousands of them.
  while IFS= read -r file; do
    # An id is matched whole: `a` is not answered by a reply to `a:b`.
    if awk -v first="Peer reply to request $request:" -v second="Peer reply to request ${alternate:-$request}:" '
      !body { if ($0 == "--") body = 1; next }
      !seen {
        if (index($0, first) == 1) rest = substr($0, length(first) + 1)
        else if (index($0, second) == 1) rest = substr($0, length(second) + 1)
        else exit
        if (rest != "" && rest !~ /^[ \t]/) exit
        seen = 1
        if (rest != "") print rest
        next
      }
      { print }
      END { exit !seen }
    ' "$file"; then
      return 0
    fi
  done < <(find "$home/state/inbox" "$home/state/inbox/handled" -maxdepth 1 -type f -name '*.note' \
    -exec grep -l -F "${want[@]}" {} + 2>/dev/null)
  [ -n "$alternate" ] && [ -f "$home/state/inbox/.replies/$alternate" ] || return 1
  awk 'body { print; next } $0 == "--" { body = 1 }' "$home/state/inbox/.replies/$alternate"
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
' "$1" "$2" 2>/dev/null
}

# The sender of an unread peer request learns that its receiver is gone, unless
# it is <home>'s own leader (<own> yes), who reads the cleanup lines, or has an
# answer already. Then the request's ledger is settled, so `fm-ask overdue` does
# not report it again. Returns fm_message_tell's status; on 1 or 2 the ledger
# stays open.
_fm_message_tell_unread() {  # <home> <role> <request-id> <sender-kind> <sender-ref> <reply-home> <sent-at> <own>
  local home=$1 role=$2 request=$3 kind=$4 ref=$5 sender_home=$6 sent=$7 own=$8
  local ledger_home ledger task=- alternate='' rc=0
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
  if [ "$own" != yes ] && ! fm_message_find_reply "$sender_home" "$request" "$alternate" >/dev/null; then
    fm_message_tell gone "$request" "$kind" "$ref" "$sender_home" "$task" \
      "$(fm_message_notice_text unread "$request" "$role" "$sent")" || rc=$?
  fi
  if [ "$rc" -eq 0 ] && [ -f "$ledger" ]; then
    fm_session_meta_set "$ledger" closed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || true
  fi
  return "$rc"
}

# Move every unacknowledged record of <task-id> out of its inbox into
# <data>/<task-id>/unread-messages, print one line for each, and tell the sender
# of each peer request. All records are moved before anyone is told, and the
# inbox is read again until nothing new is there. The last line is `total: <count
# phrase>`; nothing is printed when nothing is unread. Every step may fail
# without stopping the rest.
fm_message_report_unread() {  # <state> <task-id> <data> <home>
  local state=$1 task=$2 data=$3 home=$4 keep role record name dest number fields note where word
  local kind request from_kind from_ref reply_home own age sent preview from stuck='|' round=0
  local count=0 lost=0 told=0 slow=0 index rc
  local -a lines senders
  keep="$data/$task/unread-messages"
  role=$(fm_worker_label_of_meta "$state/$task.meta" 2>/dev/null) || role=
  [ -n "$role" ] || role=$task
  while [ "$round" -lt 5 ]; do
    round=$((round + 1))
    index=0
    lines=()
    senders=()
    for record in "$state/$task.inbox"/*.msg; do
      [ -f "$record" ] || continue
      name=${record##*/}
      case "$stuck" in *"|$name|"*) continue ;; esac
      fields=$(_fm_message_record_fields "$record" "$home") || fields=
      [ "$fields" != skip ] || continue
      IFS=$'\037' read -r kind request from_kind from_ref reply_home own age sent preview <<<"$fields"
      count=$((count + 1))
      dest="$keep/$name"
      number=1
      while [ -e "$dest" ] || [ -L "$dest" ]; do
        number=$((number + 1))
        dest="$keep/${name%.msg}.$number.msg"
      done
      note=
      if ! { mkdir -p "$keep" && mv "$record" "$dest"; } 2>/dev/null; then
        lost=$((lost + 1))
        stuck="$stuck$name|"
        note=' (could not be kept)'
      fi
      from="sender unknown"
      [ "$kind" != steer ] || from="this home's own steer"
      senders[index]=
      if [ "$kind" = peer ]; then
        from="from $from_ref, request $request"
        senders[index]=$(printf '%s\037%s\037%s\037%s\037%s\037%s' \
          "$request" "$from_kind" "$from_ref" "$reply_home" "$sent" "$own")
      fi
      # Name, age and sender, then what could not be done, then the first words.
      lines[index]=$(printf 'unread message %s (%s old, %s)%s\037%s' "$name" "${age:-unknown}" "$from" "$note" "$preview")
      index=$((index + 1))
    done
    [ "$index" -gt 0 ] || break
    number=0
    while [ "$number" -lt "$index" ]; do
      note=
      if [ -n "${senders[number]}" ]; then
        IFS=$'\037' read -r request from_kind from_ref reply_home sent own <<<"${senders[number]}"
        rc=0
        # Two senders whose home did not answer in time are enough waiting;
        # `fm-ask overdue` tells the rest.
        if [ "$own" != yes ] && { [ "$told" -ge "$FM_MESSAGE_TELL_MAX" ] || [ "$slow" -ge 2 ]; }; then
          rc=1
        else
          [ "$own" = yes ] || told=$((told + 1))
          _fm_message_tell_unread "$home" "$role" "$request" "$from_kind" "$from_ref" "$reply_home" "$sent" "$own" || rc=$?
          [ "$rc" -ne 2 ] || slow=$((slow + 1))
        fi
        [ "$rc" -eq 0 ] || note=' (the sender could not be told)'
      fi
      printf '%s%s: %s\n' "${lines[number]%%$'\037'*}" "$note" "${lines[number]#*$'\037'}"
      number=$((number + 1))
    done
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
