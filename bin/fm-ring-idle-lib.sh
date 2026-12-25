#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_RING_IDLE_* results are read by the sourcing caller.
# fm-ring-idle-lib.sh - type ONE wake-up line into an idle Claude target's Herdr
# tab, and only when the target is proven idle.
#
# ONE owner of that decision and of the line's wording for a leader. Its callers
# are bin/fm-ask.sh and bin/fm-roll-route-lib.sh, which types the primary's or a
# leader's own roll request on top of the queued wake (kind `rollover` below).
# A request that fm-ask records durably reaches a target that is idle at its
# prompt only when something starts that target's turn: its
# watcher (a listening leader), or its Stop-hook waiter (a worker with its task
# setup). A leader Herdr reopened after a restart runs with no watcher, and a
# worker Herdr reopened with a plain `claude --resume` has neither its
# environment nor its hooks, so the record waits until someone types in the tab
# (data/fm-ask-leader-unreachable/report.md, data/herdr-resume-worker-env/
# report.md section 7). Typing the line for them is only safe when the target is
# provably idle, so this library proves that first and types nothing otherwise.
# Today's behaviour (the durable record, the waker hooks, the watcher's
# re-ring ladder) is untouched either way.
#
# Scope: a target whose record names a Herdr pane (backend=herdr) and a Claude
# session (harness=claude) and no remote host. Everything else is not
# applicable and the caller keeps its existing path. A leader is in scope only
# while fm-who reads it open-not-listening (open, but nothing will start its
# turn): a listening leader's watcher wakes it, and a leader no Claude process
# holds has no tab to type into. A worker is in scope whenever its endpoint is
# alive, which is when fm-ask has always rung it. A rollover ring is for the
# rolling session's own tab, listening or not: its queued request may wait long
# for the watcher to hand it over, and the line makes it drain at once.
#
# The proof, every item of which must hold, in this order:
#   1. The target's session id is known: the one recorded beside a leader's lock
#      (state/.lock-session), or the one Claude's own listing shows for the
#      worker's agent process. fm-who's JSON carries both, with the process.
#   2. The tab is found BY THAT SESSION ID: exactly one pane of the record's
#      running Herdr session holds a registration for it (bin/fm-adopt-lib.sh
#      fm_adopt_resolve_pane). The recorded pane id is never trusted: Herdr
#      reopened panes and the record goes stale (fm-ask-leader-unreachable
#      report section 2.2). The pane's agent must be claude.
#   3. The Claude process holding that session, read fresh from `claude agents
#      --json` (bin/fm-session-lib.sh), is one of the verified agent processes
#      in that pane's foreground (Herdr `pane process-info`).
#   4. Idle, from three independent readings of the same tab, any of which
#      refuses: Claude's own listing says the session is idle, Herdr's native
#      agent status is idle or done, and the rendered screen shows no busy
#      footer. state/<id>.busy-state is never consulted: it freezes for a worker
#      Herdr reopened outside its worktree (herdr-resume-worker-env report
#      section 7).
#   5. The input line is proven empty and no dialog is open: text a person is
#      typing is never typed over, and a permission or choice prompt is never
#      answered by an Enter.
#   6. The line fits ONE row of the tab (the pane's width from Herdr `pane
#      layout`, less a margin). Claude's titled composer box defeats the shared
#      submit proof for a wrapped draft (fleet-messaging-fixes-design report
#      section 2.2), so a line wider than the tab is replaced by the shorter
#      candidate or, when none fits, nothing is typed.
#   7. The line goes through the shared verified submit (bin/fm-backend.sh
#      fm_backend_send_text_submit): typed once into an empty input line, Enter
#      only after the input line shows exactly it, Enter alone retried.
#
# What is typed. Every line opens with the Firstmate doorbell prefix `: Firstmate
# instruction waiting:`, which a worker's brief and bin/fm-captain-typed.sh
# recognise as Firstmate's own input rather than the captain's typing, and whose
# leading `: ` is the shell no-op if the line ever lands in a bare shell.
#   leader  `... peer request in your inbox, run bin/fm-session-start.sh`
#           (the first action a reopened leader's SessionStart nudge asks for,
#           and the digest it prints lists the unread notes), or the shorter
#           `... run bin/fm-session-start.sh`.
#   rollover `... run bin/fm-wake-drain.sh`: the roll request is a queued wake,
#           and the drain is what presents it to a session already running.
#   worker  with its task setup, the constant steering doorbell
#           (bin/fm-task-inbox-lib.sh fm_task_inbox_doorbell_line); without it
#           (or when that cannot be told), the same line naming the inbox folder
#           itself, because "$FM_TASK_INBOX" is empty there; and, when even that
#           is too wide, the path-free pointer to the inbox the worker's brief
#           names (fm_task_inbox_pointer_doorbell_line).
#
# Interface. fm_ring_idle_wake <leader|child|rollover> <fm-who-json> <record> [<inbox-record>]
# returns 0 when the line was typed and its submit confirmed, 1 when nothing was
# typed, 2 when typing was attempted and failed or was not confirmed. It leaves
# one word in FM_RING_IDLE_STATUS and one plain sentence in FM_RING_IDLE_REASON
# (empty after a success), the typed text in FM_RING_IDLE_LINE and the tab in
# FM_RING_IDLE_TARGET. A caller must read them in the shell that called it, not
# through a command substitution. FM_RING_IDLE_LOCATED is 1 once steps 1-3 found
# the target's tab, so a caller can tell a tab that cannot be found from one that
# is only not provably idle; fm_ring_idle_locate <kind> <fm-who-json> <record>
# runs those steps alone, reading and typing nothing. The words:
#   reached           the line was typed and the submit confirmed
#   skipped-busy      Claude, Herdr or the screen says the target is mid-turn or
#                     waiting on a prompt
#   skipped-pending   the input line holds text
#   skipped-unproven  the tab, the process or an idle reading could not be
#                     established, or no one-row line fits
#   failed            typing was attempted and not confirmed
#   not-applicable    the record is not a Herdr-hosted Claude session
#   skipped-withdrawn the caller's last check failed (below)
#
# A caller whose reason to ring can end while the proof runs sets
# FM_RING_IDLE_LAST_CHECK to the name of a function. It runs as the last thing
# before the typing, and when it fails nothing is typed (skipped-withdrawn).
#
# Accepted residual race: two senders that both pass the proof for the same tab
# within one submit can type into one input line. The submit proof then sees
# text that is not exactly its line, clears the input and reports failure for
# both, so nothing wrong is submitted and the durable record stays unread until
# the next ring. No lock is taken, because a per-tab lock adds lock-owner
# debris to the state directory for a window of a few seconds.
#
# Tunables (env): FM_RING_IDLE_CLAUDE_AGENTS_TIMEOUT (default 10) bounds the
# fresh Claude listing; FM_RING_IDLE_WIDTH_MARGIN (default 10) is the number of
# columns kept free beside the line for the composer's prompt glyph, its border
# and the pane's own edge.
#
# Verification: tests/fm-ring-idle.test.sh pins the decision against a stub
# Herdr and stub Claude with real processes; tests/fm-ask-ring-idle-herdr-lab-
# e2e.test.sh proves it on real Claude Code in an isolated Herdr lab
# (docs/verification/runtime-backends.md "fm-ask wake-up line").
#
# Sourced, never executed; no side effects on source beyond its libraries.

_FM_RING_IDLE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# These are canonical lint roots in their own right; keep them as analysis
# boundaries so ShellCheck's external-source traversal does not walk the whole
# backend graph again for this library.
# shellcheck source=/dev/null
. "$_FM_RING_IDLE_LIB_DIR/fm-backend.sh"
# shellcheck source=/dev/null
. "$_FM_RING_IDLE_LIB_DIR/fm-task-inbox-lib.sh"
# shellcheck source=/dev/null
. "$_FM_RING_IDLE_LIB_DIR/fm-adopt-lib.sh"
# shellcheck source=bin/fm-session-lib.sh
. "$_FM_RING_IDLE_LIB_DIR/fm-session-lib.sh"

FM_RING_IDLE_STATUS=
FM_RING_IDLE_REASON=
FM_RING_IDLE_LINE=
FM_RING_IDLE_TARGET=
FM_RING_IDLE_LOCATED=
# Only a caller in this shell names a last check, never the environment.
FM_RING_IDLE_LAST_CHECK=

_fm_ring_idle_refuse() {  # <status> <reason>
  FM_RING_IDLE_STATUS=$1
  FM_RING_IDLE_REASON=$2
  return 1
}

# The Herdr session <record> names, or nothing.
_fm_ring_idle_record_session() {  # <record>
  local session
  session=$(fm_meta_get "$1" herdr_session)
  if [ -z "$session" ]; then
    session=$(fm_backend_target_of_meta "$1")
    session=${session%%:*}
  fi
  printf '%s' "$session"
}

# Whether <record> names a Herdr session of this host whose server is running now.
_fm_ring_idle_record_running() {  # <record>
  local session
  [ -z "$(fm_meta_get "$1" remote_host)" ] && [ "$(fm_backend_of_meta "$1")" = herdr ] || return 1
  session=$(_fm_ring_idle_record_session "$1")
  [ -n "$session" ] && fm_backend_source herdr \
    && [ "$(fm_backend_herdr_server_running_state "$session")" = running ]
}

# The record that names where a leader runs. The leader's own registration
# (bin/fm-primary-control.sh register) wins while the Herdr session it names is
# running, because the parent's record can still name one the leader has left;
# else the parent's secondmate record. The main home has no such record, so its
# registration is used as it is. The tab is still proven by session id, so an
# old registration types nothing. Prints nothing when there is no record.
fm_ring_idle_leader_record() {  # <secondmate-meta|-> <home>
  local own=''
  if [ -n "${2:-}" ] && [ -f "$2/state/.primary-control" ] && [ ! -L "$2/state/.primary-control" ]; then
    own=$2/state/.primary-control
  fi
  if [ -n "${1:-}" ] && [ "$1" != - ] && [ -f "$1" ]; then
    if [ -n "$own" ] && _fm_ring_idle_record_running "$own"; then
      printf '%s' "$own"
    else
      printf '%s' "$1"
    fi
  elif [ -n "$own" ]; then
    printf '%s' "$own"
  fi
}

# Whether <record> names a Herdr-hosted Claude session on this host: the only
# kind of target the proof below can speak for.
fm_ring_idle_applies() {  # <record>
  [ -n "${1:-}" ] && [ -f "$1" ] && [ ! -L "$1" ] || return 1
  [ -z "$(fm_meta_get "$1" remote_host)" ] || return 1
  [ "$(fm_backend_of_meta "$1")" = herdr ] && [ "$(fm_meta_get "$1" harness)" = claude ]
}

# The row Claude's own listing holds for <session-id> in <config-dir>, read
# fresh: "<pid><TAB><status><TAB><kind>", or nothing.
_fm_ring_idle_claude_row() {  # <config-dir> <session-id>
  local listing
  listing=$(fm_session_claude_agents_json "$1" "${FM_RING_IDLE_CLAUDE_AGENTS_TIMEOUT:-10}")
  [ -n "$listing" ] || return 1
  printf '%s' "$listing" | jq -r --arg sid "$2" '
    (if type == "array" then . elif type == "object" then (.agents // []) else [] end)[]?
    | select(type == "object" and ((.sessionId // .session_id // .id) == $sid))
    | [(.pid // .process_id // ""), (.status // ""), (.kind // "")] | map(tostring) | join("\t")' 2>/dev/null | head -n 1
}

# The tab's width in columns as Herdr lays it out, or nothing.
_fm_ring_idle_pane_width() {  # <herdr-session> <pane>
  local out
  out=$(fm_backend_herdr_cli "$1" pane layout --pane "$2" 2>/dev/null) || return 1
  printf '%s' "$out" | jq -er --arg pane "$2" '
    .result.layout.panes[]? | select(.pane_id == $pane) | .rect.width
    | select(type == "number" and . > 0) | floor' 2>/dev/null | head -n 1
}

# The wake-up line for <kind> that fits in <capacity> columns, widest first.
_fm_ring_idle_pick_line() {  # <leader|child|rollover> <task-setup> <inbox-record> <capacity>
  local kind=$1 setup=$2 record=$3 capacity=$4 line
  local -a candidates=()
  case "$kind" in
    leader)
      candidates+=(": Firstmate instruction waiting: peer request in your inbox, run bin/fm-session-start.sh")
      candidates+=(": Firstmate instruction waiting: run bin/fm-session-start.sh")
      ;;
    rollover)
      candidates+=(": Firstmate instruction waiting: run bin/fm-wake-drain.sh")
      ;;
    *)
      if [ "$setup" = true ]; then
        line=$(fm_task_inbox_doorbell_line "$record") && candidates+=("$line")
      else
        line=$(fm_task_inbox_doorbell_line "$record" named) && candidates+=("$line")
      fi
      candidates+=("$(fm_task_inbox_pointer_doorbell_line)")
      ;;
  esac
  for line in "${candidates[@]}"; do
    if [ "${#line}" -le "$capacity" ]; then
      printf '%s' "$line"
      return 0
    fi
  done
  return 1
}

# Steps 1-3 of the proof: the target's tab is found by its session id and holds
# that Claude process. On success the readings the later steps need are left in
# _FM_RING_IDLE_*.
fm_ring_idle_locate() {  # <leader|child|rollover> <fm-who-json> <record>
  local kind=$1 who=$2 record=$3
  local session sid cdir setup pane agent target row lpid lstatus lkind agent_pids
  FM_RING_IDLE_STATUS=not-applicable
  FM_RING_IDLE_REASON=
  FM_RING_IDLE_LINE=
  FM_RING_IDLE_TARGET=
  FM_RING_IDLE_LOCATED=
  fm_ring_idle_applies "$record" || return 1
  command -v jq >/dev/null 2>&1 \
    || { _fm_ring_idle_refuse skipped-unproven "jq is not installed, so nothing could be proven"; return 1; }

  session=$(_fm_ring_idle_record_session "$record")
  [ -n "$session" ] \
    || { _fm_ring_idle_refuse skipped-unproven "its record names no Herdr session"; return 1; }
  # A leader that is listening, or that no Claude process holds, is left alone:
  # its watcher will wake it, or nothing is there to wake. Only an open leader
  # that nothing will start is this library's business.
  if [ "$kind" = leader ] && [ "$(printf '%s' "$who" | jq -r '.presence // empty' 2>/dev/null)" != open-not-listening ]; then
    return 1
  fi
  sid=$(printf '%s' "$who" | jq -r '.session_id // empty' 2>/dev/null)
  cdir=$(printf '%s' "$who" | jq -r '.process.config_dir // empty' 2>/dev/null)
  setup=$(printf '%s' "$who" | jq -r '.task_setup | if . == null then "unknown" else tostring end' 2>/dev/null)
  if [ -z "$sid" ] || [ -z "$cdir" ]; then
    _fm_ring_idle_refuse skipped-unproven "no running Claude session is known for it, so no tab can be found by session id"
    return 1
  fi

  # 2. The tab, by session id.
  fm_backend_source herdr \
    || { _fm_ring_idle_refuse skipped-unproven "the Herdr adapter could not be loaded"; return 1; }
  if [ "$(fm_backend_herdr_server_running_state "$session")" != running ]; then
    _fm_ring_idle_refuse skipped-unproven "Herdr session $session is not running, so its tab cannot be read"
    return 1
  fi
  if ! fm_adopt_resolve_pane "$session" "" "$sid"; then
    _fm_ring_idle_refuse skipped-unproven "$FM_ADOPT_ERROR"
    return 1
  fi
  pane=$FM_ADOPT_PANE
  agent=$FM_ADOPT_AGENT
  target="$session:$pane"
  FM_RING_IDLE_TARGET=$target
  if [ "$agent" != claude ]; then
    _fm_ring_idle_refuse skipped-unproven "Herdr reports agent '${agent:-none}' in $target, not claude"
    return 1
  fi

  # 3. The Claude process that holds the session is in that tab.
  row=$(_fm_ring_idle_claude_row "$cdir" "$sid" || true)
  if [ -z "$row" ]; then
    _fm_ring_idle_refuse skipped-unproven "Claude's own listing shows no running session $sid"
    return 1
  fi
  IFS=$'\t' read -r lpid lstatus lkind <<<"$row"
  agent_pids=$(fm_backend_herdr_agent_pids "$target" 2>/dev/null || true)
  if [ -z "$lpid" ] || ! printf '%s\n' "$agent_pids" | grep -qx "$lpid"; then
    _fm_ring_idle_refuse skipped-unproven "the Claude process ${lpid:-of that session} is not among the agent processes in the foreground of $target"
    return 1
  fi

  _FM_RING_IDLE_SESSION=$session
  _FM_RING_IDLE_PANE=$pane
  _FM_RING_IDLE_SETUP=$setup
  _FM_RING_IDLE_CLAUDE_STATUS=$lstatus
  _FM_RING_IDLE_CLAUDE_KIND=$lkind
  FM_RING_IDLE_LOCATED=1
}

fm_ring_idle_wake() {  # <leader|child|rollover> <fm-who-json> <record> [<inbox-record>]
  local kind=$1 who=$2 record=$3 inbox_record=${4:-}
  local session setup pane target lstatus lkind
  local width capacity line hstatus rendered cstate dialog verdict notes='' note=''
  fm_ring_idle_locate "$kind" "$who" "$record" || return 1
  session=$_FM_RING_IDLE_SESSION
  pane=$_FM_RING_IDLE_PANE
  setup=$_FM_RING_IDLE_SETUP
  lstatus=$_FM_RING_IDLE_CLAUDE_STATUS
  lkind=$_FM_RING_IDLE_CLAUDE_KIND
  target=$FM_RING_IDLE_TARGET

  # 6. A line that fits one row. Chosen before the volatile readings so they
  # stay adjacent to the typing.
  width=$(_fm_ring_idle_pane_width "$session" "$pane" || true)
  if [ -z "$width" ]; then
    _fm_ring_idle_refuse skipped-unproven "the width of $target could not be read, so a one-row line cannot be guaranteed"
    return 1
  fi
  capacity=$((width - ${FM_RING_IDLE_WIDTH_MARGIN:-10}))
  if ! line=$(_fm_ring_idle_pick_line "$kind" "$setup" "$inbox_record" "$capacity"); then
    _fm_ring_idle_refuse skipped-unproven "its tab is $width columns wide, too narrow for a one-row wake-up line"
    return 1
  fi

  # 4. Idle, three ways. Claude's own record first: it is the only reading that
  # does not move with the pane's rendering.
  [ -z "$lkind" ] || [ "$lkind" = interactive ] \
    || { _fm_ring_idle_refuse skipped-unproven "Claude lists the session as '$lkind', not interactive"; return 1; }
  case "$lstatus" in
    idle) ;;
    busy) _fm_ring_idle_refuse skipped-busy "Claude reports the session busy"; return 1 ;;
    *) _fm_ring_idle_refuse skipped-unproven "Claude reports its status as '${lstatus:-unreadable}', not idle"; return 1 ;;
  esac
  hstatus=$(fm_backend_herdr_agent_status_raw "$session" "$pane")
  case "$hstatus" in
    idle|done) ;;
    working) _fm_ring_idle_refuse skipped-busy "Herdr reports its agent working"; return 1 ;;
    blocked) _fm_ring_idle_refuse skipped-busy "Herdr reports its agent waiting on a prompt"; return 1 ;;
    *) _fm_ring_idle_refuse skipped-unproven "Herdr reports its agent status as '${hstatus:-unreadable}', not idle"; return 1 ;;
  esac
  rendered=$(fm_backend_herdr_rendered_busy_state "$target" claude)
  case "$rendered" in
    idle) ;;
    busy) _fm_ring_idle_refuse skipped-busy "its screen shows Claude's busy footer"; return 1 ;;
    *) _fm_ring_idle_refuse skipped-unproven "its screen could not be read"; return 1 ;;
  esac

  # 5. An empty input line, with no dialog open.
  fm_composer_dialog_sink_prepare \
    || { _fm_ring_idle_refuse skipped-unproven "the dialog check could not be recorded"; return 1; }
  cstate=$(fm_backend_composer_state herdr "$target" 2>/dev/null) || cstate=unknown
  dialog=$(fm_composer_blocking_dialog_noted || true)
  fm_composer_dialog_sink_release
  if [ -n "$dialog" ]; then
    _fm_ring_idle_refuse skipped-busy "its tab shows a prompt: ${dialog//$'\n'/ }"
    return 1
  fi
  case "$cstate" in
    empty) ;;
    pending|pending-unproven) _fm_ring_idle_refuse skipped-pending "its input line holds text"; return 1 ;;
    *) _fm_ring_idle_refuse skipped-unproven "its input line reads '$cstate', not proven empty"; return 1 ;;
  esac

  if [ -n "${FM_RING_IDLE_LAST_CHECK:-}" ] && ! "$FM_RING_IDLE_LAST_CHECK"; then
    _fm_ring_idle_refuse skipped-withdrawn "the reason to ring $target ended while it was being proven idle"
    return 1
  fi

  # 7. The verified submit.
  notes=$(mktemp "${TMPDIR:-/tmp}/fm-ring-idle-note.XXXXXX" 2>/dev/null) || notes=
  verdict=$(FM_BACKEND_SEND_NOTE_SINK=$notes fm_backend_send_text_submit herdr "$target" "$line" 3 0.4 0.4 2>/dev/null) \
    || verdict=send-failed
  [ -z "$notes" ] || note=$(sed -n '1p' "$notes" 2>/dev/null || true)
  [ -z "$notes" ] || rm -f "$notes"
  case "$verdict" in
    empty)
      FM_RING_IDLE_STATUS=reached
      FM_RING_IDLE_REASON=
      FM_RING_IDLE_LINE=$line
      return 0
      ;;
    send-failed)
      FM_RING_IDLE_STATUS=failed
      FM_RING_IDLE_REASON=${note:-"typing the wake-up line into $target failed, and its input line was left empty"}
      return 2
      ;;
    *)
      FM_RING_IDLE_STATUS=failed
      FM_RING_IDLE_REASON="the wake-up line was typed into $target but its submit was not confirmed (${verdict:-no verdict})"
      return 2
      ;;
  esac
}
