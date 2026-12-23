#!/usr/bin/env bash
# fm-primary-control.sh - the control plane for this home's own session, the
# PRIMARY: the captain's own interactive Claude session. The primary has no
# state/<id>.meta, so bin/fm-control.sh cannot target it. This script is its
# narrower counterpart for context rollover step D: one lifecycle action,
# typing /clear, and the records and checks that action rests on.
# bin/fm-rollover.sh drives it; nothing here runs on its own.
#
# Usage: fm-primary-control.sh register [--worktree <dir>]
#        fm-primary-control.sh wiring
#        fm-primary-control.sh hook <busy|idle> <event>
#        fm-primary-control.sh status
#        fm-primary-control.sh request --corr <corr> --handoff <path> [--percent <n>]
#        fm-primary-control.sh answer <corr> done|blocked [<note>]
#        fm-primary-control.sh note-check --corr <corr> --handoff <path>
#        fm-primary-control.sh gate --corr <corr> --handoff <path>
#        fm-primary-control.sh clear --corr <corr> --handoff <path> [--dry-run]
#        fm-primary-control.sh rebind
#
# FM_HOME must be explicit, as for bin/fm-control.sh. A secondmate home's own
# session (a leader) is rolled by its parent, so every subcommand but hook
# refuses there, unless that home opted in with config/rollover-primary-leader
# ("A leader's own session", below); the checks are then exactly the primary's.
#
# register  Run by the primary itself, from its own Claude session in a Herdr
#           pane. It proves, from the session's trusted Claude identity
#           (bin/fm-session-lock-lib.sh), that this session holds the home
#           lock and is the session state/.lock-session records; reads its
#           pane from the HERDR_* variables Herdr exports into every process
#           in that pane; and proves the lock-owning process lives in that
#           pane (below). It then writes state/.primary-control and arms the
#           primary's busy-state record (bin/fm-busy-event.sh, id .primary,
#           seeded unknown). --worktree names the session's working tree for
#           charter check 3 (default $CLAUDE_PROJECT_DIR, then the current
#           directory). Running it again re-binds everything.
# wiring    Prints the Claude settings the primary needs, as one JSON object to
#           merge into the primary's own project-local settings, never into
#           firstmate's tracked settings: the four busy-state hooks below, the
#           context gauge's statusLine and Stop step (bin/fm-ctx-gauge.sh), and
#           a SessionStart entry running bin/fm-sessionstart-run.sh, so the
#           successor of a /clear gets the digest whose first line names its
#           pointer document. Writes nothing.
# hook      The primary's Claude lifecycle hook: UserPromptSubmit writes busy,
#           and Stop, StopFailure, and SessionEnd write idle, as source
#           claude-hook under the registered gen. Only the primary's own events
#           count: the hook's session_id must be the registered one, or its
#           CLAUDE_PID the registered lock-owning process (a /clear keeps the
#           process and changes the id). Any other Claude session that shares
#           the settings writes nothing. Prints nothing and always exits 0.
# status    Read-only: whether the primary is quiet enough to be asked for a
#           roll. Prints `ready: ...` (exit 0), `wait: ...` (exit 3, a state
#           expected to clear by itself), or `refused: ...` (exit 1).
# request   Records the open rollover request in state/rollover/.primary.request
#           and its full text in state/rollover/primary-request.md, and prints
#           the one line bin/fm-rollover.sh queues as the request's check:
#           wake, which the Stop-hook rewake delivers at a turn boundary.
# note-check Read-only: the gate's checks of the pointer document alone (charter
#           checks 3 and 5 and the restart list counted at the request), for
#           bin/fm-roll-finish.sh to run before it answers. Exit 1 with the
#           reason when the gate would refuse the document.
# answer    The primary's receipt for the open request: done once the whole
#           /stow ran and its pointer document is written, or blocked with
#           what it could not persist. Only the session holding the home lock
#           may answer. Written to state/rollover/.primary.answer.
# gate      Read-only: status plus the governor charter's five compaction
#           checks for one request, with the same verdicts and exit codes.
# clear     Types /clear into the registered pane, once, only when gate reads
#           ready and the switches allow it. --dry-run runs every check and
#           types nothing. Exit 0 cleared (or would clear), 1 refused, 3 not
#           quiet yet (nothing typed), 4 typed but the submit was not
#           confirmed. The text goes through the shared verified submit
#           (bin/fm-backend.sh fm_backend_send_text_submit): typed once into an
#           empty composer, Enter only after the composer shows it, and Enter
#           alone retried.
# rebind    After a /clear, adopts the new session id state/.lock-session
#           records, when the registered process still holds the lock in the
#           registered pane. Anything else needs register.
#
# A leader's own session (docs/configuration.md "A leader's own session" owns the
# contract). A secondmate home that created config/rollover-primary-leader uses
# every subcommand above with the checks below unchanged: the identity proofs,
# the quiet state, the governor charter's five checks, the pointer-document gate,
# and /clear typed only into the registered pane. The differences are that its
# context gauge is read from its parent's state directory, where the settings
# file its parent launched it with writes the records
# (bin/fm-secondmate-parent-lib.sh fm_gauge_state_for_session), that `wiring`
# prints only the four busy-state hooks (the digest entry is in the home's
# tracked settings, and the parent's settings file owns the statusLine), and that
# bin/fm-rollover.sh keeps one owner at a time for the session (a lease on the
# home) between this home's pass and its parent's.
#
# Identity, checked before every verdict that can lead to typing:
#   - the record passes bin/fm-backend.sh's fm_backend_validate_task_endpoint,
#     the validation bin/fm-control.sh uses, bound to the id .primary, and
#     names a Herdr pane, the only backend this control supports;
#   - state/.lock-session still names the registered session, and state/.lock
#     the registered process, which is alive and Claude;
#   - Herdr reports a live Claude agent in that pane;
#   - pane proof, either one sufficient: the lock-owning process descends from
#     the pane's shell (Herdr `pane process-info`), or Herdr's registration for
#     the pane carries the registered Claude session id.
#
# Quiet state (status), every item of which must hold:
#   - never mid-turn: the .primary busy-state record reads idle from a source
#     trusted for Claude (bin/fm-busy-lib.sh; unknown is never idle), Herdr's
#     native agent status is idle or done, and the pane's rendered footer is
#     not Claude's busy signature;
#   - a known background-task count in the session's gauge Stop record (unknown
#     fails; any count above 0 is allowed, because /clear leaves those tasks
#     running and the request asks the primary to list them; gate and clear then
#     need the count read from a Stop record written since the answer, and a
#     restart list with at least that many entries);
#   - the composer is proven empty with no dialog open;
#   - no wake waits in the durable wake queue, so no rewake is about to start
#     a turn;
#   - charter check 1: no ship or scout of this home is under way (every such
#     task's latest status is done or failed). Persistent second mates are not
#     background work and do not count;
#   - charter check 4: no open decision on any task's status log other than a
#     registered captain hold, which is a decision explicitly parked, and no
#     open pending reply.
#
# gate adds, for request <corr> and its pointer document <path>:
#   - charter check 2: the primary's own answer to <corr> is done, from the
#     registered session (blocked refuses);
#   - charter check 3: every uncommitted path of the registered worktree, when
#     it is a git work tree, is named in the pointer document (the document
#     itself excepted);
#   - charter check 5: the pointer document is a non-empty regular file, and
#     every absolute path it names exists. Its content is never printed: a
#     refusal gives a count, not a line;
#   - a gauge Stop record written at or after the answer, so the background
#     task count describes the turn that answered, and a "## Restart list" with
#     at least that many non-empty entries, so the successor knows each task
#     still running after the clear;
#   - when the gauge counted background tasks as the request went out (recorded
#     in the request as bg=), a "## Restart list" heading in the pointer document
#     with at least that many non-empty entries; only that count is checked,
#     never which entry is which task (bin/fm-secondmate-restart-lib.sh owns the
#     contract).
#
# Switches (docs/configuration.md "Context rollover" owns the operator
# contract): config/rollover-off and config/rollover-primary-off each refuse
# every clear, and without config/rollover-primary-live a clear refuses unless
# --dry-run. Nothing in firstmate creates config/rollover-primary-live.
#
# Environment knobs:
#   FM_PRIMARY_CONTROL_POLL     Enter-confirmation poll, seconds (0.5)
#   FM_PRIMARY_CONTROL_SETTLE   wait after typing before Enter, seconds (1.2)
#   FM_PRIMARY_CONTROL_RETRIES  Enter attempts for one typed /clear (3)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

CMD=${1:-}
case "$CMD" in
  -h|--help) usage; exit 0 ;;
  register|wiring|hook|status|request|answer|note-check|gate|clear|rebind) shift ;;
  *) usage >&2; exit 2 ;;
esac

if [ -z "${FM_HOME:-}" ] || [ ! -d "$FM_HOME" ]; then
  # A Claude hook must never break the session's own lifecycle.
  [ "$CMD" != hook ] || exit 0
  echo "error: FM_HOME is not set to a firstmate home; fm-primary-control refuses to guess one" >&2
  exit 1
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
RDIR="$STATE/rollover"
REC="$STATE/.primary-control"
REQUEST="$RDIR/.primary.request"
ANSWER="$RDIR/.primary.answer"
# The busy-state and endpoint id. No task id starts with a dot, so the
# primary's state/.primary.* records can never collide with a task's.
ID=.primary

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-secondmate-restart-lib.sh
. "$SCRIPT_DIR/fm-secondmate-restart-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"

die() {
  echo "error: $1" >&2
  exit 1
}

one_line() {
  printf '%s' "$1" | LC_ALL=C tr '\t\r\n' '   ' | cut -c1-600
}

shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Replace <file> with <content> by rename, so a reader never sees half of it
# and a symlink planted at the path is replaced rather than followed.
publish() {  # <file> <content>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  if printf '%s\n' "$2" > "$tmp" && mv -f "$tmp" "$1"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# --- hook ------------------------------------------------------------------

cmd_hook() {  # <busy|idle> <event>
  local want=${1:-} event=${2:-} payload='' sid gen rec_sid rec_pid
  case "$want" in busy|idle) ;; *) return 0 ;; esac
  case "$event" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  [ -f "$REC" ] && [ ! -L "$REC" ] || return 0
  [ -t 0 ] || payload=$(cat 2>/dev/null || true)
  gen=$(fm_meta_get "$REC" busy_gen)
  rec_sid=$(fm_meta_get "$REC" session_id)
  rec_pid=$(fm_meta_get "$REC" lock_pid)
  [ -n "$gen" ] && [ -n "$rec_sid" ] || return 0
  sid=$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null) || sid=
  if [ "$sid" != "$rec_sid" ]; then
    [ -n "${CLAUDE_PID:-}" ] && [ "$CLAUDE_PID" = "$rec_pid" ] || return 0
    fm_harness_pid_alive "$CLAUDE_PID" && [ "$FM_HARNESS_IS_CLAUDE" = 1 ] || return 0
  fi
  "$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" "$want" --gen "$gen" \
    --source claude-hook --event "$event" >/dev/null 2>&1 || true
}

if [ "$CMD" = hook ]; then
  cmd_hook "$@"
  exit 0
fi

# A secondmate home's own session (a leader) is rolled by its parent home, so every
# subcommand but hook refuses there, unless that home opted in with a regular
# config/rollover-primary-leader file (docs/configuration.md "A leader's own
# session" owns the contract). Nothing in firstmate creates that file.
LEADER_HOME=0
if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ]; then
  if [ -f "$CONFIG/rollover-primary-leader" ] && [ ! -L "$CONFIG/rollover-primary-leader" ]; then
    LEADER_HOME=1
  else
    die "$FM_HOME is a secondmate home; its own session is rolled by its parent home unless the home opts in by creating config/rollover-primary-leader (docs/configuration.md \"A leader's own session\")"
  fi
fi

# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

POLL=${FM_PRIMARY_CONTROL_POLL:-0.5}
SETTLE=${FM_PRIMARY_CONTROL_SETTLE:-1.2}
RETRIES=${FM_PRIMARY_CONTROL_RETRIES:-3}
case "$RETRIES" in ''|*[!0-9]*|0) RETRIES=3 ;; esac

CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
FM_COMPOSER_DIALOG_SINK=$(mktemp "${TMPDIR:-/tmp}/fm-primary-dialog.XXXXXX") || die "cannot create a scratch file"
cleanup() {
  rm -f "$FM_COMPOSER_DIALOG_SINK"
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    CONTROL_LOCK_HELD=0
    fm_lock_release "$CONTROL_LOCK" || true
  fi
}
trap cleanup EXIT

# --- verdicts --------------------------------------------------------------

# A check that fails sets V_CLASS (wait: expected to clear by itself, or
# refused) and V_REASON, and returns 1.
V_CLASS='' V_REASON=''
no() {  # <wait|refused> <reason>
  V_CLASS=$1
  V_REASON=$2
  return 1
}

report_no() {
  printf '%s: %s\n' "$V_CLASS" "$V_REASON"
  [ "$V_CLASS" = wait ] && exit 3
  exit 1
}

# --- identity --------------------------------------------------------------

# The pid of the shell Herdr runs in <pane>, or nonzero.
pane_shell_pid() {  # <session> <pane>
  local info
  info=$(fm_backend_herdr_cli "$1" pane process-info --pane "$2" 2>/dev/null) || return 1
  printf '%s' "$info" | jq -er --arg pane "$2" '
    select(.result.type == "pane_process_info" and .result.process_info.pane_id == $pane)
    | .result.process_info.shell_pid | select(type == "number" and . > 1) | floor' 2>/dev/null
}

# 0 when <pid> is <ancestor> or descends from it in the real process table.
pid_descends() {  # <pid> <ancestor>
  local pid=$1 i=0
  while [ "$i" -lt 64 ]; do
    [ "$pid" = "$2" ] && return 0
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
    i=$((i + 1))
  done
  return 1
}

# Prints which proof binds <lock-pid> and <session-id> to <pane>: `process`
# when the process descends from the pane's shell, else `registration` when
# Herdr's registration for the pane carries the session id. Nonzero for none.
pane_proof() {  # <session> <pane> <lock-pid> <session-id>
  local shell ref value
  if shell=$(pane_shell_pid "$1" "$2") && pid_descends "$3" "$shell"; then
    printf 'process'
    return 0
  fi
  ref=$(fm_backend_herdr_pane_agent_session_ref "$1" "$2") || return 1
  [ "${ref%%$'\t'*}" = claude ] || return 1
  value=${ref#*$'\t'}
  value=${value##*/}
  value=${value%.jsonl}
  [ "$value" = "$4" ] || return 1
  printf 'registration'
}

# Fills T (the Herdr target), REC_SID, REC_PID, H_SESSION, and H_PANE.
# <any-session> drops the session-id binding, for rebind after a /clear.
T='' REC_SID='' REC_PID='' H_SESSION='' H_PANE=''
check_identity() {  # [any-session]
  local mode=${1:-} err cur lock agent state proof_sid
  if [ ! -f "$REC" ] || [ -L "$REC" ]; then
    no refused "the primary is not registered for rollover; run fm-primary-control.sh register from its own session"
    return 1
  fi
  if ! fm_backend_validate_task_endpoint "$REC" "$ID" 2>/dev/null; then
    err=$(fm_backend_validate_task_endpoint "$REC" "$ID" 2>&1 >/dev/null)
    no refused "its record fails the endpoint-identity check: $(one_line "${err#REFUSED: }")"
    return 1
  fi
  T=$FM_BACKEND_VALIDATED_TARGET
  if [ "$FM_BACKEND_VALIDATED_BACKEND" != herdr ]; then
    no refused "its record names a $FM_BACKEND_VALIDATED_BACKEND endpoint; the primary control supports a Herdr pane only"
    return 1
  fi
  [ "$(fm_meta_get "$REC" harness)" = claude ] || { no refused "its record names no Claude session"; return 1; }
  REC_SID=$(fm_meta_get "$REC" session_id)
  REC_PID=$(fm_meta_get "$REC" lock_pid)
  H_SESSION=$(fm_meta_get "$REC" herdr_session)
  H_PANE=$(fm_meta_get "$REC" herdr_pane_id)
  case "$REC_SID" in ''|*[!A-Za-z0-9_-]*) no refused "its record names no valid session id"; return 1 ;; esac
  case "$REC_PID" in ''|*[!0-9]*) no refused "its record names no valid process id"; return 1 ;; esac
  cur=$(fm_session_lock_recorded_session_id "$STATE" 2>/dev/null) || cur=
  if [ "$mode" != any-session ] && [ "$cur" != "$REC_SID" ]; then
    no refused "its session changed since it registered (record $REC_SID, lock ${cur:-none}); after a /clear run fm-primary-control.sh rebind, otherwise register again"
    return 1
  fi
  lock=$(cat "$STATE/.lock" 2>/dev/null || true)
  if [ "$lock" != "$REC_PID" ]; then
    no refused "the home lock is held by pid ${lock:-none}, not the registered $REC_PID; register again from the primary"
    return 1
  fi
  if ! fm_harness_pid_alive "$REC_PID" || [ "$FM_HARNESS_IS_CLAUDE" != 1 ]; then
    no refused "the registered process $REC_PID is not a live Claude process"
    return 1
  fi
  fm_backend_source herdr || { no refused "the Herdr adapter could not be loaded"; return 1; }
  agent=$(fm_backend_herdr_agent_identity_raw "$H_SESSION" "$H_PANE" 2>/dev/null) || agent=
  if [ "${agent%%$'\t'*}" != claude ]; then
    no refused "Herdr reports agent '${agent%%$'\t'*}' in pane $T, not claude"
    return 1
  fi
  state=$(fm_backend_agent_state herdr "$T")
  [ "$state" = alive ] || { no refused "its pane $T reads '$state', not a live agent"; return 1; }
  proof_sid=$REC_SID
  [ "$mode" != any-session ] || proof_sid=$cur
  if ! pane_proof "$H_SESSION" "$H_PANE" "$REC_PID" "$proof_sid" >/dev/null; then
    no refused "the registered process $REC_PID cannot be proven to live in pane $T"
    return 1
  fi
  return 0
}

# --- quiet state -----------------------------------------------------------

gauge_field() {  # <field>
  # A leader's records are in its parent's state directory (fm_gauge_state_for_session).
  "$SCRIPT_DIR/fm-ctx-gauge.sh" session "$(fm_gauge_state_for_session "$FM_HOME" "$STATE" "$REC_SID")" "$REC_SID" 2>/dev/null \
    | jq -r --arg f "$1" '.[$f] // "-" | tostring' 2>/dev/null
}

# Charter checks 1 and 4, and open pending replies.
check_crew() {
  local meta id kind line verb open dir rec
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    kind=$(fm_meta_get "$meta" kind)
    if [ "$kind" != secondmate ]; then
      line=$(last_status_line "$STATE/$id.status")
      verb=
      status_line_verb "$line" verb
      case "$verb" in
        done|failed) ;;
        *) no wait "its ${kind:-ship} task $id is still under way (latest status: ${verb:-none})"; return 1 ;;
      esac
    fi
    open=$(status_open_decisions "$STATE/$id.status" | awk -F '\t' '$1 !~ /^captain-hold-/ { print; exit }')
    if [ -n "$open" ]; then
      no wait "task $id has an open decision (key ${open%%	*})"
      return 1
    fi
  done
  dir=$(fm_pending_reply_dir "$STATE")
  for rec in "$dir"/*; do
    [ -f "$rec" ] || continue
    [ "$(fm_pending_reply_get "$rec" phase)" != resolved ] || continue
    no wait "it awaits an open pending reply from $(fm_pending_reply_get "$rec" task_id)"
    return 1
  done
  return 0
}

# A known background-task count of any size passes: /clear leaves those tasks
# running, the request asks the primary to list them, and after its answer
# (gate and clear) gate_checks needs the restart list to cover what runs.
# <any-count> only changes the wording of the refusal for an unknown count.
check_quiet() {  # [any-count]
  local verdict raw rendered bg composer
  verdict=$(fm_busy_classify herdr "$T" claude "$ID" "$STATE")
  case "$verdict" in
    idle\ *) ;;
    *) no wait "its busy-state is '$verdict', and only a trusted idle may be cleared"; return 1 ;;
  esac
  raw=$(fm_backend_herdr_agent_status_raw "$H_SESSION" "$H_PANE")
  case "$raw" in
    idle|done) ;;
    *) no wait "Herdr reports its agent status as '${raw:-unreadable}'"; return 1 ;;
  esac
  rendered=$(fm_backend_herdr_rendered_busy_state "$T" claude)
  [ "$rendered" = idle ] || { no wait "its screen reads $rendered (Claude's busy footer, or an unreadable pane)"; return 1; }
  bg=$(gauge_field background_tasks)
  case "$bg" in
    ''|*[!0-9]*)
      if [ "${1:-}" = any-count ]; then
        no wait "its background-task count is unknown (its gauge has no current Stop record)"
      else
        no wait "its background-task count is unknown (its gauge Stop record carries none)"
      fi
      return 1
      ;;
  esac
  : > "$FM_COMPOSER_DIALOG_SINK"
  composer=$(fm_backend_composer_state herdr "$T" 2>/dev/null) || composer=unknown
  if [ -s "$FM_COMPOSER_DIALOG_SINK" ]; then
    no wait "its pane shows a prompt: $(one_line "$(cat "$FM_COMPOSER_DIALOG_SINK")")"
    return 1
  fi
  case "$composer" in
    empty) ;;
    pending|pending-unproven) no wait "its composer holds pending text"; return 1 ;;
    *) no wait "its composer reads '$composer', not proven empty"; return 1 ;;
  esac
  if [ -s "$FM_WAKE_QUEUE" ]; then
    no wait "$(grep -c . "$FM_WAKE_QUEUE" 2>/dev/null || echo some) wakes wait in its wake queue, so a turn is about to start"
    return 1
  fi
  check_crew
}

# --- the request and its answer --------------------------------------------

ANSWER_TS=
check_answer() {  # <corr> <handoff>
  local verb
  if [ "$(fm_meta_get "$REQUEST" corr)" != "$1" ] || [ "$(fm_meta_get "$REQUEST" handoff)" != "$2" ]; then
    no refused "no open rollover request $1 names that pointer document"
    return 1
  fi
  if [ ! -f "$ANSWER" ] || [ "$(fm_meta_get "$ANSWER" corr)" != "$1" ]; then
    no wait "it has not answered request $1"
    return 1
  fi
  verb=$(fm_meta_get "$ANSWER" verb)
  case "$verb" in
    done) ;;
    blocked) no refused "it answered blocked: $(fm_meta_get "$ANSWER" note)"; return 1 ;;
    *) no refused "its answer to request $1 is '$verb'"; return 1 ;;
  esac
  if [ "$(fm_meta_get "$ANSWER" session)" != "$REC_SID" ]; then
    no refused "the answer to request $1 came from another session"
    return 1
  fi
  ANSWER_TS=$(fm_meta_get "$ANSWER" ts)
  case "$ANSWER_TS" in ''|*[!0-9]*) no refused "its answer carries no time"; return 1 ;; esac
  return 0
}

# Every absolute path <file> names, once each.
handoff_paths() {  # <file>
  grep -oE "(^|[[:space:]\`\"(<'])/[^[:space:]\`\"()<>']+" "$1" 2>/dev/null \
    | sed -E 's/^[^/]//; s/[.,:;!?]+$//' | sort -u
}

# Uncommitted paths of the registered worktree, one per line; empty when it is
# no git work tree. Nonzero when they cannot be read.
worktree_dirty() {
  local wt
  wt=$(fm_meta_get "$REC" worktree)
  git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git -C "$wt" status --porcelain 2>/dev/null | cut -c4-
  return "${PIPESTATUS[0]}"
}

# Charter checks 3 and 5.
check_handoff() {  # <handoff>
  local h=$1 p missing=0 dirty top path
  case "$h" in /*) ;; *) no refused "the pointer document path $h is not absolute"; return 1 ;; esac
  if [ ! -f "$h" ] || [ -L "$h" ] || [ ! -s "$h" ]; then
    no refused "it answered done but wrote no pointer document at $h"
    return 1
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -e "$p" ] || missing=$((missing + 1))
  done <<EOF
$(handoff_paths "$h")
EOF
  if [ "$missing" -gt 0 ]; then
    no refused "$missing absolute path(s) its pointer document names do not exist"
    return 1
  fi
  dirty=$(worktree_dirty) || { no refused "the uncommitted changes of its worktree cannot be read"; return 1; }
  [ -n "$dirty" ] || return 0
  top=$(git -C "$(fm_meta_get "$REC" worktree)" rev-parse --show-toplevel 2>/dev/null)
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    [ "$top/$path" != "$h" ] || continue
    grep -qF -- "$path" "$h" || { no refused "its pointer document does not name the uncommitted path $path"; return 1; }
  done <<EOF
$dirty
EOF
  return 0
}

# The restart list: when the primary had background tasks as the request went
# out, its pointer document needs as many entries under "## Restart list".
# Structural only; no entry is matched to a task.
check_restart_list() {  # <handoff>
  local want have
  want=$(fm_meta_get "$REQUEST" bg)
  case "$want" in ''|0|*[!0-9]*) return 0 ;; esac
  have=$(fm_rollover_restart_list_entries "$1")
  [ "$have" -ge "$want" ] && return 0
  no refused "its pointer document has $have entries under \"## Restart list\", but the session had $want background tasks when it was asked"
  return 1
}

gate_checks() {  # <corr> <handoff>
  local stop_ts bg have
  check_identity || return 1
  check_answer "$1" "$2" || return 1
  check_handoff "$2" || return 1
  check_restart_list "$2" || return 1
  check_quiet || return 1
  stop_ts=$(gauge_field stop_ts)
  case "$stop_ts" in ''|-|*[!0-9]*) stop_ts=0 ;; esac
  if [ "$stop_ts" -lt "$ANSWER_TS" ]; then
    no wait "no gauge Stop record since its answer, so its background-task count is not current"
    return 1
  fi
  # Each task still running needs a restart-list entry (the count is the Stop
  # record's, read at the turn that answered).
  bg=$(gauge_field background_tasks)
  if [ "$bg" -gt 0 ]; then
    have=$(fm_rollover_restart_list_entries "$2")
    [ "$have" -ge "$bg" ] || {
      no refused "$bg background tasks were still running when it answered, and its pointer document has $have entries under \"## Restart list\""
      return 1
    }
  fi
  return 0
}

parse_request_args() {  # sets CORR, HANDOFF, DRY_RUN, PERCENT
  CORR='' HANDOFF='' DRY_RUN=0 PERCENT=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --corr) CORR=${2:-}; shift 2 || shift ;;
      --handoff) HANDOFF=${2:-}; shift 2 || shift ;;
      --percent) PERCENT=${2:-}; shift 2 || shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      *) echo "error: unexpected argument '$1'" >&2; exit 2 ;;
    esac
  done
  case "$CORR" in ''|*[!A-Za-z0-9_-]*) echo "error: --corr needs a request id" >&2; exit 2 ;; esac
  case "$HANDOFF" in /*) ;; *) echo "error: --handoff needs an absolute path" >&2; exit 2 ;; esac
  case "$PERCENT" in *[!0-9]*) PERCENT='' ;; esac
}

# --- subcommands -----------------------------------------------------------

cmd_register() {
  local worktree=${CLAUDE_PROJECT_DIR:-$PWD} pids sid recorded lock_pid session pane ws tab atom agent proof gen
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --worktree) worktree=${2:-}; shift 2 || shift ;;
      *) die "unexpected argument '$1'" ;;
    esac
  done
  [ -d "$worktree" ] || die "--worktree '$worktree' is not a directory"
  worktree=$(cd "$worktree" && pwd -P)
  pids=$(fm_harness_ancestry_pids) \
    || die "register runs from the primary's own Claude session, and no harness process is in this command's ancestry"
  sid=$(fm_session_lock_trusted_session_id "$pids") \
    || die "no trusted Claude session id here (CLAUDE_CODE_SESSION_ID, with CLAUDE_PID in this command's ancestry); run register from the primary's own Claude session"
  fm_session_lock_owned_by_self "$STATE" \
    || die "this session does not hold the home lock in $STATE; only the primary that holds it can register"
  recorded=$(fm_session_lock_recorded_session_id "$STATE" 2>/dev/null) || recorded=
  [ "$recorded" = "$sid" ] \
    || die "state/.lock-session records '${recorded:-nothing}', not this session $sid; run bin/fm-lock.sh from this session first"
  lock_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
  case "$lock_pid" in ''|*[!0-9]*) die "state/.lock holds no pid" ;; esac
  if ! fm_harness_pid_alive "$lock_pid" || [ "$FM_HARNESS_IS_CLAUDE" != 1 ]; then
    die "the lock-owning pid $lock_pid is not a live Claude process"
  fi
  [ -z "${TMUX_PANE:-}" ] || die "this session runs in a tmux pane; the primary control supports a Herdr pane only"
  [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ] \
    || die "this session is not in a Herdr pane (HERDR_ENV and HERDR_PANE_ID are not set)"
  session=${HERDR_SESSION:-default}
  pane=$HERDR_PANE_ID
  ws=${HERDR_WORKSPACE_ID:-}
  tab=${HERDR_TAB_ID:-}
  [ -n "$ws" ] && [ -n "$tab" ] || die "Herdr exported no HERDR_WORKSPACE_ID or HERDR_TAB_ID into this session"
  for atom in "$session" "$ws" "${tab//:/_}" "${pane//:/_}"; do
    fm_backend_endpoint_atom_valid "$atom" || die "Herdr id '$atom' is malformed"
  done
  fm_backend_source herdr || die "the Herdr adapter could not be loaded"
  agent=$(fm_backend_herdr_agent_identity_raw "$session" "$pane" 2>/dev/null) || agent=
  [ "${agent%%$'\t'*}" = claude ] || die "Herdr reports agent '${agent%%$'\t'*}' in pane $session:$pane, not claude"
  proof=$(pane_proof "$session" "$pane" "$lock_pid" "$sid") \
    || die "cannot prove the lock-owning process $lock_pid lives in pane $session:$pane: it does not descend from the pane's shell, and Herdr's registration does not carry session $sid"
  gen=$("$SCRIPT_DIR/fm-busy-event.sh" arm "$STATE" "$ID" --state unknown --source fm-recovery --event primary-register) \
    || die "the primary's busy-state record could not be armed"
  publish "$REC" "$(printf '%s\n' \
    "v=1" \
    "endpoint_task_id=$ID" \
    "backend=herdr" \
    "window=$session:$pane" \
    "herdr_session=$session" \
    "herdr_workspace_id=$ws" \
    "herdr_tab_id=$tab" \
    "herdr_pane_id=$pane" \
    "harness=claude" \
    "project=primary" \
    "worktree=$worktree" \
    "session_id=$sid" \
    "lock_pid=$lock_pid" \
    "busy_gen=$gen" \
    "pane_proof=$proof" \
    "registered_at=$(date +%s)")" || die "cannot write $REC"
  printf 'registered: primary session %s, process %s, Herdr pane %s:%s (pane proof: %s); its busy-state reads unknown until its next hook event\n' \
    "$sid" "$lock_pid" "$session" "$pane" "$proof"
  printf 'next: merge the output of fm-primary-control.sh wiring into this session'"'"'s project-local Claude settings, unless they already carry it\n'
  [ "$LEADER_HOME" != 1 ] || printf 'this is a leader home: its own pass also needs config/rollover-primary-live, which this control never creates\n'
}

cmd_wiring() {
  local pc gauge home state ss
  pc=$(shell_quote "$FM_ROOT/bin/fm-primary-control.sh")
  gauge=$(shell_quote "$FM_ROOT/bin/fm-ctx-gauge.sh")
  ss=$(shell_quote "$FM_ROOT/bin/fm-sessionstart-run.sh")
  home=$(shell_quote "$FM_HOME")
  state=$(shell_quote "$STATE")
  # A leader (a secondmate home that opted in) already has the digest entry in
  # its home's tracked .claude/settings.json, and its statusLine and Stop gauge
  # records are written into its parent's state by the settings file its parent
  # launched it with (that statusLine outranks this one), so only the four
  # busy-state hooks are its own.
  jq -n --argjson leader "$LEADER_HOME" \
    --arg ups "FM_HOME=$home $pc hook busy user-prompt-submit 2>/dev/null || true" \
    --arg stop "FM_HOME=$home $pc hook idle stop 2>/dev/null || true" \
    --arg stopfail "FM_HOME=$home $pc hook idle stop-failure 2>/dev/null || true" \
    --arg end "FM_HOME=$home $pc hook idle session-end 2>/dev/null || true" \
    --arg gstatus "$gauge statusline $state 2>/dev/null" \
    --arg gstop "$gauge stop $state 2>/dev/null || true" \
    --arg start "FM_HOME=$home $ss" '
    def cmd($c): [{hooks: [{type: "command", command: $c}]}];
    {statusLine: {type: "command", command: $gstatus},
     hooks: {
       UserPromptSubmit: cmd($ups),
       Stop: [{hooks: [{type: "command", command: $stop}, {type: "command", command: $gstop, async: true}]}],
       StopFailure: cmd($stopfail),
       SessionEnd: cmd($end),
       SessionStart: cmd($start)}}
    | if $leader == 1 then {hooks: (.hooks | del(.SessionStart) | .Stop = [{hooks: [.Stop[0].hooks[0]]}])} else . end'
}

cmd_status() {
  check_identity || report_no
  check_quiet any-count || report_no
  printf 'ready: primary session %s in pane %s is idle, with an empty composer and nothing in flight\n' "$REC_SID" "$T"
}

cmd_request() {
  local dirty named bg
  parse_request_args "$@"
  check_identity || report_no
  mkdir -p "$RDIR" || die "cannot create $RDIR"
  dirty=$(worktree_dirty) || dirty=
  # The background-task count as the request goes out: gate needs a restart list
  # with that many entries.
  bg=$(gauge_field background_tasks)
  case "$bg" in ''|*[!0-9]*) bg=0 ;; esac
  publish "$REQUEST" "$(printf '%s\n' "corr=$CORR" "handoff=$HANDOFF" "session=$REC_SID" "ts=$(date +%s)" "bg=$bg")" \
    || die "cannot write $REQUEST"
  rm -f "$ANSWER"
  {
    printf '# Context rollover request %s\n\n' "$CORR"
    printf '%s\n\n' "Your context is at ${PERCENT:-its threshold}${PERCENT:+%} of its window, so firstmate will type /clear into this pane once you answer. That drops this conversation and keeps every durable record, and whatever you run in the background keeps running. Before anything else, do these in order. Every model call now re-reads your whole conversation, so use as few as you can: put independent commands and checks in the same turn."
    printf '%s\n' "1. Run this once: $(fm_roll_command fm-roll-facts.sh "$HANDOFF" "FM_HOME=$FM_HOME")"
    printf '%s\n' "   $(fm_roll_facts_text)"
    printf '%s\n' "2. Run the whole /stow skill: every pass, not only its open-record persistence. Count everything the captain told you directly in this conversation - instructions, preferences, decisions, and corrections - as conversation-only knowledge that must be persisted to its durable home."
    printf '%s\n' "3. Write a short pointer document for your successor at $HANDOFF: the next step; every item that existed only in this conversation, including each direct captain instruction, with where you persisted it; pointers to the records and files that hold your state; the skills your successor should load first; any recurring loop or scheduled job you run; and this session's id, $REC_SID. Put nothing sensitive in it - no secrets, credentials, tokens, or personal data. Every absolute path it names must exist; write a planned path without its leading slash."
    printf '%s\n' "   $(fm_roll_document_cases_text)"
    if [ -n "$dirty" ]; then
      named=$(printf '%s\n' "$dirty" | sed '/^$/d' | paste -sd ',' - | sed 's/,/, /g')
      printf '%s\n' "   Your working tree $(fm_meta_get "$REC" worktree) has uncommitted changes. Under a heading \"## Uncommitted changes\" in that document, name each of these paths and why it stays uncommitted: $named."
    fi
    printf '%s\n' "   $(fm_rollover_running_list_text "that document" "$bg")"
    printf '%s\n' "4. Answer or explicitly park every open decision."
    printf '%s\n' "5. Finish with this command, in the same turn as writing the document and after it: $(fm_roll_command fm-roll-finish.sh "$HANDOFF" "FM_HOME=$FM_HOME")"
    printf '%s\n' "   It checks the document and records your done answer. If it refuses, it says why and records nothing: do what it says."
    printf '%s\n' "   If a command cannot run at all (your permission mode refuses it), do its part by hand: check what it would print or check yourself, and in place of step 5 run FM_HOME=$(shell_quote "$FM_HOME") $(shell_quote "$FM_ROOT/bin/fm-primary-control.sh") answer $CORR done."
    printf '%s\n' "   If something you hold cannot be persisted, run FM_HOME=$(shell_quote "$FM_HOME") $(shell_quote "$FM_ROOT/bin/fm-primary-control.sh") answer $CORR blocked \"<what and why>\" instead, and the clear will not happen. Acknowledge this wake as usual, start no new work after answering, and end your turn."
  } > "$RDIR/primary-request.md" || die "cannot write the request text"
  printf 'rollover primary request %s: your context passed its rollover threshold - before anything else, read %s and follow it; firstmate types /clear into this pane only after your answer\n' \
    "$CORR" "$RDIR/primary-request.md"
}

cmd_answer() {  # <corr> <done|blocked> [<note>]
  local corr=${1:-} verb=${2:-} note=${3:-} sid
  case "$corr" in ''|*[!A-Za-z0-9_-]*) echo "error: answer needs the request id" >&2; exit 2 ;; esac
  case "$verb" in done|blocked) ;; *) echo "error: answer is done or blocked" >&2; exit 2 ;; esac
  fm_session_lock_owned_by_self "$STATE" \
    || die "only the session that holds this home's lock can answer a rollover request"
  [ "$(fm_meta_get "$REQUEST" corr)" = "$corr" ] \
    || die "no open rollover request $corr (the open one is '$(fm_meta_get "$REQUEST" corr)')"
  sid=$(fm_session_lock_recorded_session_id "$STATE" 2>/dev/null) || sid=
  publish "$ANSWER" "$(printf '%s\n' "corr=$corr" "verb=$verb" "session=$sid" "ts=$(date +%s)" "note=$(one_line "$note")")" \
    || die "cannot write $ANSWER"
  printf 'answered %s to rollover request %s\n' "$verb" "$corr"
}

cmd_note_check() {
  parse_request_args "$@"
  if [ "$(fm_meta_get "$REQUEST" corr)" != "$CORR" ] || [ "$(fm_meta_get "$REQUEST" handoff)" != "$HANDOFF" ]; then
    no refused "no open rollover request $CORR names that pointer document"
    report_no
  fi
  if [ ! -f "$HANDOFF" ] || [ -L "$HANDOFF" ] || [ ! -s "$HANDOFF" ]; then
    no refused "there is no pointer document at $HANDOFF (a regular, non-empty file)"
    report_no
  fi
  check_handoff "$HANDOFF" || report_no
  check_restart_list "$HANDOFF" || report_no
  printf 'ready: the pointer document for request %s checks out\n' "$CORR"
}

cmd_gate() {
  parse_request_args "$@"
  gate_checks "$CORR" "$HANDOFF" || report_no
  printf 'ready: request %s is answered, its pointer document checks out, and the primary is idle with an empty composer\n' "$CORR"
}

off_reason() {
  if [ -e "$CONFIG/rollover-off" ] || [ -L "$CONFIG/rollover-off" ]; then
    printf 'config/rollover-off is present'
  elif [ -e "$CONFIG/rollover-primary-off" ] || [ -L "$CONFIG/rollover-primary-off" ]; then
    printf 'config/rollover-primary-off is present'
  else
    return 1
  fi
}

cmd_clear() {
  local why verdict
  parse_request_args "$@"
  if why=$(off_reason); then
    no refused "$why, so nothing is typed"
    report_no
  fi
  if [ "$DRY_RUN" -eq 0 ] && { [ ! -f "$CONFIG/rollover-primary-live" ] || [ -L "$CONFIG/rollover-primary-live" ]; }; then
    no refused "dry-run: config/rollover-primary-live is absent, so nothing is typed"
    report_no
  fi
  fm_lock_try_acquire "$CONTROL_LOCK" || { no wait "another primary control action is under way"; report_no; }
  CONTROL_LOCK_HELD=1
  gate_checks "$CORR" "$HANDOFF" || report_no
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'dry-run: would type /clear into pane %s for request %s; nothing was typed\n' "$T" "$CORR"
    exit 0
  fi
  verdict=$(fm_backend_send_text_submit herdr "$T" /clear "$RETRIES" "$POLL" "$SETTLE" 2>/dev/null) || verdict=send-failed
  case "$verdict" in
    empty)
      printf 'cleared: typed /clear into pane %s for request %s\n' "$T" "$CORR"
      exit 0
      ;;
    send-failed)
      printf 'refused: /clear could not be typed into pane %s, and its composer was left empty\n' "$T"
      exit 1
      ;;
    *)
      printf 'unconfirmed: typed /clear into pane %s, but the submit was not confirmed (%s); inspect the pane\n' "$T" "$verdict"
      exit 4
      ;;
  esac
}

cmd_rebind() {
  local cur lines
  check_identity any-session || report_no
  cur=$(fm_session_lock_recorded_session_id "$STATE" 2>/dev/null) || cur=
  case "$cur" in ''|*[!A-Za-z0-9_-]*) no refused "the home lock records no session id"; report_no ;; esac
  if [ "$cur" = "$REC_SID" ]; then
    printf 'bound: the record already names session %s\n' "$cur"
    exit 0
  fi
  lines=$(grep -v -e '^session_id=' -e '^rebound_at=' "$REC")
  publish "$REC" "$(printf '%s\n' "$lines" "session_id=$cur" "rebound_at=$(date +%s)")" || die "cannot write $REC"
  printf 'rebound: the record now names session %s (was %s) in the same process and pane\n' "$cur" "$REC_SID"
}

case "$CMD" in
  register) cmd_register "$@" ;;
  wiring) cmd_wiring ;;
  status) cmd_status ;;
  request) cmd_request "$@" ;;
  answer) cmd_answer "$@" ;;
  note-check) cmd_note_check "$@" ;;
  gate) cmd_gate "$@" ;;
  clear) cmd_clear "$@" ;;
  rebind) cmd_rebind ;;
esac
