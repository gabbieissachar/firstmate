#!/usr/bin/env bash
# fm-roll-facts.sh - print, in one result, everything a context-rollover note
# needs and which note case applies, so the session writing the note does not
# check each thing with its own model call.
#
# Usage: fm-roll-facts.sh <note>
# <note> is the path the rollover request names for the note or pointer
# document; bin/fm-roll-request-lib.sh owns how the request is found from it.
# It makes one change: it acknowledges that request in the steering inbox, which
# is how the roll knows the session has read it and starts its wait for the
# answer. It prints no facts when no roll waits for the request any more, so
# the session does not write a note nobody will use.
#
# Prints the git state of the session's working copy (a worker's worktree, a
# second mate's home, or the registered worktree of this home's own session),
# the status log tail and, for a home, each task's newest status line, the open
# decisions, the unread steering messages and captain notes, the open pending
# replies, the background tasks and cron jobs, and the note case. Lists are
# capped.
#
# Background tasks and cron jobs are those of the session's last gauge Stop
# record (bin/fm-ctx-gauge.sh), so they are as of the end of its last turn.
#
# For a second mate, and for this home's own session, it also prints what that
# session did since its last roll and what its /stow pass would look up;
# bin/fm-roll-done-lib.sh owns both blocks. A crewmate or scout gets neither.
#
# Note case (this header owns the rule): a second mate and this home's own
# session always write the full note. A crewmate or scout writes the lean one
# when the working copy has no uncommitted change, that Stop record counts no
# background task and no cron job, and no decision or pending reply is open;
# full otherwise, and full whenever one of these cannot be read. A captain hold,
# which is a decision parked on purpose, does not count. An unread message does
# not change the case: it stays in its inbox for the successor.
#
# Exit codes: 0 printed; 1 no rollover request names <note>, or no roll waits
# for it any more; 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
[ "$#" -eq 1 ] && [ -n "$1" ] || { usage >&2; exit 2; }
NOTE=$1

# The wake library the inbox library loads takes its state directory from here.
if [ -n "${FM_HOME:-}" ]; then
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
else
  STATE=${FM_TASK_INBOX:-}
  STATE=${FM_STATE_OVERRIDE:-${STATE%/*}}
fi
[ -d "$STATE" ] || { echo "error: no state directory to read (set FM_HOME)" >&2; exit 1; }

# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-roll-request-lib.sh
. "$SCRIPT_DIR/fm-roll-request-lib.sh"
# shellcheck source=bin/fm-roll-done-lib.sh
. "$SCRIPT_DIR/fm-roll-done-lib.sh"

fm_roll_find "$NOTE" || { echo "error: $FM_ROLL_ERROR" >&2; exit 1; }
KIND=$FM_ROLL_KIND CORR=$FM_ROLL_CORR
fm_roll_ack "$NOTE" || echo 'note: the request could not be acknowledged' >&2
fm_roll_waiting "$FM_ROLL_STATE" "${FM_ROLL_ID:-.primary}" "$NOTE" \
  || { echo "stop: $(fm_roll_gone_text "$KIND")" >&2; exit 1; }

# The inbox this session is steered through, and the task it is in the home that
# supervises it (none for a primary).
INBOX=${FM_TASK_INBOX:-}
INBOX=${INBOX%/}
TASK_STATE='' TASK_ID=''
case "$INBOX" in
  /*.inbox) TASK_STATE=${INBOX%/*} TASK_ID=${INBOX##*/} TASK_ID=${TASK_ID%.inbox} ;;
  *) INBOX='' ;;
esac

WORK='' HOME_STATE='' META=/dev/null
case "$KIND" in
  primary)
    HOME_STATE=$FM_ROLL_STATE
    WORK=$(fm_meta_get "$FM_ROLL_STATE/.primary-control" worktree 2>/dev/null)
    WORK=${WORK:-${FM_HOME:-}}
    ;;
  secondmate)
    META="$FM_ROLL_STATE/$FM_ROLL_ID.meta"
    WORK=$(fm_meta_get "$META" home)
    HOME_STATE=$WORK/state
    ;;
  *)
    META="$FM_ROLL_STATE/$FM_ROLL_ID.meta"
    WORK=$(fm_meta_get "$META" worktree)
    ;;
esac

WHY=''
full_because() { WHY="${WHY:+$WHY, }$1"; }

# Lines of stdin indented, cut to 240 bytes, and capped at <n> with a count of
# the rest; "none" for no line.
listed() {  # <n>
  awk -v max="$1" '
    NF { n++; if (n <= max) print "  " substr($0, 1, 240) }
    END { if (n == 0) print "  none"; else if (n > max) print "  ... and " (n - max) " more" }'
}

# A home session's facts so far are held in a file until their size is known, so
# the two blocks below get what is left of one tool result.
HELD='' USED=0
release_held() {
  [ -n "$HELD" ] || return 0
  exec >&3 3>&-
  cat "$HELD"
  rm -f "$HELD"
  HELD=''
}
case "$KIND" in
  primary|secondmate)
    HELD=$(mktemp "${TMPDIR:-/tmp}/fm-roll-facts.XXXXXX") || HELD=''
    if [ -n "$HELD" ]; then
      trap release_held EXIT
      exec 3>&1 >"$HELD"
    fi
    ;;
esac

printf 'roll facts for %s (%s, read %s)\n' "$NOTE" "$KIND" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# --- working copy ---------------------------------------------------------------

printf 'working copy: %s\n' "${WORK:-unknown}"
if [ -z "$WORK" ] || ! git -C "$WORK" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo '  not a git work tree that can be read'
  full_because 'uncommitted changes unreadable'
else
  printf '  branch %s at %s\n' "$(git -C "$WORK" rev-parse --abbrev-ref HEAD 2>/dev/null)" \
    "$(git -C "$WORK" rev-parse --short=12 HEAD 2>/dev/null)"
  if BASE=$(fm_roll_base_ref "$WORK" "$META"); then
    printf 'commits not on %s (%s):\n' "$BASE" "$(git -C "$WORK" rev-list --count "$BASE..HEAD" 2>/dev/null || echo '?')"
    git -C "$WORK" log --format='%h %s' -n 10 "$BASE..HEAD" 2>/dev/null | listed 10
  else
    echo 'commits not landed: no base branch resolves'
  fi
  echo 'uncommitted:'
  if DIRTY=$(git -C "$WORK" status --porcelain 2>/dev/null); then
    printf '%s\n' "$DIRTY" | listed 40
    [ -z "$DIRTY" ] || full_because 'uncommitted changes'
  else
    echo '  unreadable'
    full_because 'uncommitted changes unreadable'
  fi
fi

# --- status and decisions -------------------------------------------------------

# Each task record of the home whose tasks this session supervises.
home_tasks() {
  local meta
  [ -n "$HOME_STATE" ] || return 0
  for meta in "$HOME_STATE"/*.meta; do
    [ -f "$meta" ] || continue
    meta=${meta##*/}
    printf '%s\n' "${meta%.meta}"
  done
}

if [ -n "$TASK_ID" ]; then
  printf 'status log of %s (last 5 lines):\n' "$TASK_ID"
  tail -n 5 "$TASK_STATE/$TASK_ID.status" 2>/dev/null | listed 5
fi
if [ -n "$HOME_STATE" ]; then
  echo 'your tasks (newest status line of each):'
  home_tasks | while IFS= read -r task; do
    printf '%s: %s\n' "$task" "$(last_status_line "$HOME_STATE/$task.status")"
  done | listed 25
fi

DECISIONS=''
add_decisions() {  # <status-file> <task-id>
  local key verb summary
  while IFS=$'\t' read -r key verb summary; do
    [ -n "$key" ] || continue
    DECISIONS="$DECISIONS$2 $verb [key=$key]: $summary"$'\n'
    case "$key" in captain-hold-*) ;; *) OPEN_DECISION=1 ;; esac
  done <<<"$(status_open_decisions "$1")"
}
OPEN_DECISION=0
[ -z "$TASK_ID" ] || add_decisions "$TASK_STATE/$TASK_ID.status" "$TASK_ID"
while IFS= read -r task; do
  [ -z "$task" ] || add_decisions "$HOME_STATE/$task.status" "$task"
done <<<"$(home_tasks)"
echo 'open decisions:'
printf '%s' "$DECISIONS" | listed 20
[ "$OPEN_DECISION" -eq 0 ] || full_because 'an open decision'

# --- messages and replies -------------------------------------------------------

unread() {
  local f body
  if [ -n "$INBOX" ]; then
    for f in "$INBOX"/*.msg; do
      [ -f "$f" ] || continue
      body=$(fm_task_inbox_body "$f" 2>/dev/null)
      case "$body" in *'Context rollover: your session has passed'*) continue ;; esac
      printf '%s: %s\n' "$f" "$(printf '%s\n' "$body" | sed -n '/./{p;q;}')"
    done
  fi
  if [ -n "$HOME_STATE" ]; then
    for f in "$HOME_STATE"/inbox/*.note; do
      [ -f "$f" ] || continue
      printf '%s: %s\n' "$f" "$(awk 'found && NF { print; exit } /^--$/ { found = 1 }' "$f")"
    done
  fi
}
echo 'unread messages and captain notes:'
unread | listed 15

REPLIES=''
# The open pending replies of <state>: those this home waits for, or, with
# <task-id>, those that task owes.
add_replies() {  # <state-dir> <label> [<task-id>]
  local rec task corr
  for rec in "$(fm_pending_reply_dir "$1")"/*; do
    [ -f "$rec" ] || continue
    [ "$(fm_pending_reply_get "$rec" phase)" != resolved ] || continue
    task=$(fm_pending_reply_get "$rec" task_id)
    [ -z "${3:-}" ] || [ "$task" = "$3" ] || continue
    corr=$(fm_pending_reply_get "$rec" corr_id)
    # The rollover request itself is what the note answers.
    [ -n "$corr" ] && [ "$corr" != "$CORR" ] || continue
    [ -n "${3:-}" ] || corr="$corr to $task"
    REPLIES="$REPLIES$2 corr=$corr: $(fm_pending_reply_get "$rec" request_summary)"$'\n'
  done
}
[ -z "$TASK_ID" ] || add_replies "$TASK_STATE" 'you owe a reply,' "$TASK_ID"
[ -z "$HOME_STATE" ] || add_replies "$HOME_STATE" 'you wait for a reply from'
echo 'open pending replies:'
printf '%s' "$REPLIES" | listed 15
[ -z "$REPLIES" ] || full_because 'an open pending reply'

# --- background tasks and cron jobs ---------------------------------------------

SID=''
case "$KIND" in
  primary|secondmate) SID=$(sed -n '1p' "$HOME_STATE/.lock-session" 2>/dev/null) ;;
esac
SID=${SID:-${CLAUDE_CODE_SESSION_ID:-}}
if [ -z "$SID" ] && [ "$KIND" != primary ] && [ "$KIND" != secondmate ]; then
  SID=$("$SCRIPT_DIR/fm-ctx-gauge.sh" task "$FM_ROLL_STATE" "$FM_ROLL_ID" 2>/dev/null | jq -r '.session_id // empty' 2>/dev/null)
fi
GAUGE_STATE=$FM_ROLL_STATE
case "$SID" in
  *[!A-Za-z0-9_-]*) SID='' ;;
esac
if [ "$KIND" = primary ] && [ -n "$SID" ]; then
  GAUGE_STATE=$(fm_gauge_state_for_session "${FM_HOME:-}" "$FM_ROLL_STATE" "$SID")
fi
REC="$GAUGE_STATE/ctx/$SID.stop.json"
BG=unknown CRONS=unknown
if [ -n "$SID" ] && [ -f "$REC" ]; then
  BG=$(jq -r '.background_tasks // "unknown"' "$REC" 2>/dev/null) || BG=unknown
  CRONS=$(jq -r '.session_crons // "unknown"' "$REC" 2>/dev/null) || CRONS=unknown
  STOP_TS=$(jq -r '.ts // empty' "$REC" 2>/dev/null)
  case "$STOP_TS" in
    ''|*[!0-9]*) AGE=unknown ;;
    *) AGE="$(( $(date +%s) - STOP_TS ))s ago" ;;
  esac
  printf 'background tasks (as your last turn ended, %s; newer ones and newer cron jobs are not shown): %s\n' "$AGE" "${BG:-unknown}"
  jq -r '
    def text: if type == "string" then gsub("\\s+"; " ") else "" end;
    (.background_task_list // [])[]
    | "  - " + ([.type, .status | text | select(. != "")] | join(" ")) + ": " + (.description | text)
      + (if (.command | text) != "" then " | " + (.command | text) else "" end)' "$REC" 2>/dev/null
  printf 'cron jobs: %s\n' "${CRONS:-unknown}"
  jq -r '
    def text: if type == "string" then gsub("\\s+"; " ") else "" end;
    (.session_cron_list // [])[]
    | "  - " + (.schedule | text) + (if .loop == true then " wake-up" elif .recurring == true then " recurring" else " once" end)
      + ": " + (.prompt | text)' "$REC" 2>/dev/null
else
  echo 'background tasks and cron jobs: unknown (no gauge Stop record for this session)'
fi
case "$BG" in
  0) ;;
  ''|*[!0-9]*) full_because 'an unknown number of background tasks' ;;
  *) full_because "$BG background tasks" ;;
esac
case "$CRONS" in
  0) ;;
  ''|*[!0-9]*) full_because 'an unknown number of cron jobs' ;;
  *) full_because "$CRONS cron jobs" ;;
esac

# --- what a home's own session did, and what its /stow needs --------------------

# The session's own home, and where it is supervised: a main session is
# supervised nowhere.
OWN_HOME='' OWN_DATA='' OWN_CONFIG='' UP_STATE='' UP_ID=''
case "$KIND" in
  secondmate)
    OWN_HOME=$WORK OWN_DATA=$WORK/data OWN_CONFIG=$WORK/config
    UP_STATE=$FM_ROLL_STATE UP_ID=$FM_ROLL_ID
    ;;
  primary)
    OWN_HOME=${FM_HOME:-}
    OWN_DATA=${FM_DATA_OVERRIDE:-$OWN_HOME/data}
    OWN_CONFIG=${FM_CONFIG_OVERRIDE:-$OWN_HOME/config}
    # A leader rolling itself is also supervised in its parent home.
    LEADER_ID=$(sed -n '1p' "$OWN_HOME/.fm-secondmate-home" 2>/dev/null)
    case "$LEADER_ID" in ''|*[!A-Za-z0-9._-]*) LEADER_ID='' ;; esac
    if [ -n "$LEADER_ID" ] && fm_secondmate_parent_record_parse "$OWN_HOME/.fm-secondmate-parent" \
      && [ "$FM_SECONDMATE_PARENT_ROUTE" = local ]; then
      UP_STATE=$FM_SECONDMATE_PARENT_HOME/state UP_ID=$LEADER_ID
    fi
    ;;
esac
[ -z "$HELD" ] || USED=$(wc -c <"$HELD")
release_held
if [ -n "$OWN_HOME" ] && [ -d "$OWN_HOME" ]; then
  fm_roll_home_blocks "$USED" "$OWN_HOME" "$HOME_STATE" "$OWN_DATA" "$OWN_CONFIG" "$WORK" "$UP_STATE" "$UP_ID"
fi

case "$KIND" in
  primary|secondmate)
    printf 'note case: full (%s)\n' "${WHY:-a home session always writes the full note}"
    ;;
  *)
    if [ -z "$WHY" ]; then
      echo 'note case: lean (clean working copy, nothing running, no open decision or reply)'
    else
      printf 'note case: full (%s)\n' "$WHY"
    fi
    ;;
esac
