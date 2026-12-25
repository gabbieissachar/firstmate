#!/usr/bin/env bash
# fm-session-lib.sh - the registry of plain agent sessions.
#
# A plain session is an agent that Firstmate did not start: a Claude, Codex or
# Copilot tab opened by hand. It opts into being addressable with
# `fm-session register <name>`. ONE owner of the registry layout and the helpers
# that bin/fm-session.sh, bin/fm-who.sh and bin/fm-ask.sh share; none of them
# restates it.
#
# The registry is deliberately NOT inside any Firstmate home: the session is not
# owned by one, and a plain session may run on a machine with no home at all.
# Default location: ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/sessions,
# overridden by FM_SESSIONS_DIR (tests and labs).
#
# Layout under <registry>:
#   <name>.meta             key=value record: schema, name, harness, session_id,
#                           pid, cwd, registered_at
#   <name>.inbox/NNN.msg    one durable peer request, written by fm-ask through
#                           bin/fm-task-inbox-lib.sh (the steering-inbox record
#                           format and sequence rules); handled/ is the
#                           acknowledgement, exactly as for a task inbox
#   <name>.inbox/.shown/    one marker per record already shown to the agent
#   <name>.replies/<id>     the agent's answer to request <id>
#   .by-session/<id>        one line: the name registered by that harness
#                           session id, so a per-turn hook can find the inbox
#                           from the session id the harness hands it
#   .opt-out/<id>           the session ran `fm-session unregister`: the hook
#                           must not register it by its Herdr tab label again
#   .wake/<id>.pid          the idle-wake waiter of that Claude session: one line
#                           "<waiter-pid> <harness-pid> <waiter start time>"
#                           (bin/fm-session.sh, `hook --claude-wake`)
#   .awaiting/<id>/<req>    a request the Claude session <id> sent with fm-ask to
#                           a registered session and has not heard back on: three
#                           lines, the reply file, the handled record and the
#                           target name. The sender's hooks watch these, so a
#                           reply reaches a sender that went idle. A notified or
#                           observed one moves to .awaiting/<id>/.done/
#
# A meta record carries name_source=explicit|label. `explicit` (also what a
# record without the key means) is a name the session typed; `label` is a name
# the per-turn hook took from the session's Herdr tab label and keeps in step
# with it. A label-derived name is never allowed to replace an explicit one.
#
# No side effects on source. Pure helpers, safe to source from a per-prompt hook.

fm_session_registry_dir() {
  printf '%s' "${FM_SESSIONS_DIR:-${XDG_STATE_HOME:-${HOME:?HOME is required}/.local/state}/firstmate/sessions}"
}

# A name is what other sessions type after `fm-ask`: one path-safe token.
fm_session_name_valid() {  # <name>
  case "$1" in
    ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 64 ]
}

# Names that already mean a fleet role or sender label. These match what
# bin/fm-sendmessage-guard.sh treats as fleet-shaped, plus the `session-<id>`
# sender label fm-ask gives an unregistered session.
# A request id is one path-safe token, the same rule fm-ask applies when it sends.
fm_session_request_id_valid() {  # <id>
  case "$1" in
    ''|.*|*/*|*[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ]
}

fm_session_name_reserved() {  # <name>
  case "$1" in
    big-boss|firstmate|leader-*|leader_*|secondmate-*|secondmate_*|scout-*|scout_*|crewmate-*|crewmate_*|fm-*|session-*|status|wait|answer|overdue|hook)
      return 0 ;;
  esac
  return 1
}

fm_session_meta_path() {  # <registry> <name>
  printf '%s/%s.meta' "$1" "$2"
}

fm_session_inbox_dir() {  # <registry> <name>
  printf '%s/%s.inbox' "$1" "$2"
}

fm_session_replies_dir() {  # <registry> <name>
  printf '%s/%s.replies' "$1" "$2"
}

fm_session_meta_get() {  # <meta-path> <key>
  local line value=
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$2="*) value=${line#*=} ;;
    esac
  done < "$1"
  printf '%s' "$value"
}

# Rewrite one key in a meta record (append when absent), atomically.
fm_session_meta_set() {  # <meta-path> <key> <value>
  local path=$1 key=$2 value=$3 tmp line seen=0
  tmp=$(mktemp "${path%/*}/.staging.XXXXXX") || return 1
  {
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key="*) printf '%s=%s\n' "$key" "$value"; seen=1 ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$path"
    [ "$seen" -eq 1 ] || printf '%s=%s\n' "$key" "$value"
  } > "$tmp"
  mv "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

fm_session_pid_alive() {  # <pid>
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null
}

# The running Claude Code sessions of ONE config dir, as `claude agents --json`
# prints them, folded onto one line; empty when the call fails or outlasts
# <seconds> (default 10). The listing covers only the config dir the command
# runs with, so a caller that must see every account asks once per dir. This is
# the one place the listing is invoked: bin/fm-who.sh scans every dir with it,
# and bin/fm-ring-idle-lib.sh re-reads the one dir that holds its target just
# before typing. Each row carries pid, sessionId, kind and status (`idle` or
# `busy` for an interactive session); tests/fm-who-presence-live-e2e.test.sh
# pins that shape against the installed Claude.
fm_session_claude_agents_json() {  # <config-dir> [<seconds>]
  local dir=$1 limit=${2:-10} real_default out
  if ! declare -F fm_run_timed >/dev/null 2>&1; then
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"
  fi
  real_default=$(CDPATH='' cd -P -- "$HOME/.claude" 2>/dev/null && pwd -P) || real_default=$HOME/.claude
  if [ "$dir" = "$real_default" ]; then
    out=$(fm_run_timed "$limit" env -u CLAUDE_CONFIG_DIR claude agents --json 2>/dev/null || true)
  else
    out=$(fm_run_timed "$limit" env CLAUDE_CONFIG_DIR="$dir" claude agents --json 2>/dev/null || true)
  fi
  printf '%s' "$out" | tr -d '\n'
}

# The harness process this shell runs under: Claude Code names it in
# CLAUDE_PID; otherwise the nearest ancestor whose command is a known harness.
fm_session_harness_pid() {
  local pid comm depth=0
  case "${CLAUDE_PID:-}" in
    ''|*[!0-9]*) ;;
    *) printf '%s' "$CLAUDE_PID"; return 0 ;;
  esac
  pid=${PPID:-}
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$depth" -lt 12 ]; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d '[:space:]') || break
    comm=${comm##*/}
    case "$comm" in
      claude|codex|copilot|gemini|opencode|omp|pi)
        printf '%s' "$pid"
        return 0
        ;;
    esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]') || break
    depth=$((depth + 1))
  done
  return 1
}

# The harness session id of the calling session, when the harness exports one.
fm_session_current_session_id() {
  printf '%s' "${FM_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}"
}

fm_session_name_of_session_id() {  # <registry> <session-id>
  local file
  case "$2" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac
  file="$1/.by-session/$2"
  [ -f "$file" ] || return 1
  sed -n '1p' "$file"
}

# The calling session's registered name: FM_SESSION_NAME, else the name bound to
# its harness session id. Prints nothing and fails when it is not registered.
fm_session_current_name() {  # <registry> [session-id]
  local name id=${2:-}
  if [ -n "${FM_SESSION_NAME:-}" ]; then
    printf '%s' "$FM_SESSION_NAME"
    return 0
  fi
  [ -n "$id" ] || id=$(fm_session_current_session_id)
  name=$(fm_session_name_of_session_id "$1" "$id") || return 1
  [ -n "$name" ] || return 1
  printf '%s' "$name"
}

# Shared waiter primitives for Claude Stop hooks. A waiter is a short-lived
# hook child, so it must poll only while its harness process remains alive and
# must not keep a hook open through Claude's own timeout boundary.
fm_session_waiter_harness_pid() {
  if [ -n "${FM_SESSION_WAITER_HARNESS_PID:-}" ]; then
    printf '%s' "$FM_SESSION_WAITER_HARNESS_PID"
    return 0
  fi
  fm_session_harness_pid
}

fm_session_waiter_harness_alive() {
  local pid
  pid=$(fm_session_waiter_harness_pid 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

fm_session_waiter_tick() {
  sleep "${FM_SESSION_WAITER_TICK_SECS:-1}"
}

# The name source recorded in a meta file: `label` or `explicit` (the default).
fm_session_name_source() {  # <meta-path>
  if [ "$(fm_session_meta_get "$1" name_source)" = label ]; then
    printf label
  else
    printf explicit
  fi
}

# Whether <name> is held by another running session: a record whose session id
# and process both differ from the caller's and whose process is alive. The same
# session, or a new process of it (/clear, resume), can always rebind its name,
# and a stopped holder's name can be taken over.
fm_session_name_held_by_other() {  # <registry> <name> <session-id> <pid>
  local meta old_sid old_pid
  meta=$(fm_session_meta_path "$1" "$2")
  [ -f "$meta" ] || return 1
  old_sid=$(fm_session_meta_get "$meta" session_id)
  old_pid=$(fm_session_meta_get "$meta" pid)
  [ "$old_sid" != "$3" ] && [ "$old_pid" != "$4" ] && fm_session_pid_alive "$old_pid"
}

# Whether a Herdr tab label can be used as a session name as it is.
# Returns 0 when it can, 1 when it fails the name rules, 2 when it is reserved.
fm_session_label_usable() {  # <label>
  fm_session_name_valid "$1" || return 1
  if fm_session_name_reserved "$1"; then
    return 2
  fi
  return 0
}

# The current Herdr label of the tab this session runs in, read with one
# read-only `herdr tab get` on the tab id Herdr exports into every pane
# (HERDR_TAB_ID, with HERDR_BIN_PATH naming the client). The query is bounded by
# FM_SESSION_HERDR_TIMEOUT_MS (default 1000) because the per-turn hook calls it.
# Returns 0 and prints the label; 1 when the session is not in a Herdr pane;
# 2 when the label cannot be read (server down, timeout, no label).
fm_session_herdr_tab_label() {
  local bin tmp pid ticks=0 limit rc=0 label body
  [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_TAB_ID:-}" ] || return 1
  case "$HERDR_TAB_ID" in *[!A-Za-z0-9._:-]*) return 2 ;; esac
  bin=${HERDR_BIN_PATH:-herdr}
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-session-label.XXXXXX") || return 2
  "$bin" tab get "$HERDR_TAB_ID" >"$tmp" 2>/dev/null </dev/null &
  pid=$!
  limit=$(( ${FM_SESSION_HERDR_TIMEOUT_MS:-1000} / 10 ))
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$ticks" -ge "$limit" ]; then
      kill "$pid" 2>/dev/null
      break
    fi
    ticks=$((ticks + 1))
    sleep 0.01
  done
  wait "$pid" 2>/dev/null || rc=$?
  label=
  if [ "$rc" -eq 0 ]; then
    body=$(<"$tmp")
    if [[ "$body" =~ \"label\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
      label=${BASH_REMATCH[1]}
    fi
  fi
  rm -f "$tmp"
  [ -n "$label" ] || return 2
  printf '%s' "$label"
}

# The wake waiter's claim file for a harness session (see the layout above).
fm_session_wake_record() {  # <registry> <session-id>
  printf '%s/.wake/%s.pid' "$1" "$2"
}

# What identifies a process beyond its pid, so a recycled pid is not mistaken
# for the process that wrote a record: its start time.
fm_session_process_identity() {  # <pid>
  local started
  started=$(ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ')
  started=${started# }
  printf '%s' "${started% }"
}

# Whether a live waiter is armed for <session-id>: its record names a running
# waiter whose start time still matches.
fm_session_wake_armed() {  # <registry> <session-id>
  local record pid hpid ident
  record=$(fm_session_wake_record "$1" "$2")
  [ -f "$record" ] || return 1
  IFS=' ' read -r pid hpid ident < "$record" || true
  fm_session_pid_alive "$pid" && fm_session_pid_alive "$hpid" || return 1
  [ "$(fm_session_process_identity "$pid")" = "$ident" ]
}

# Whether <name>'s inbox holds a request the agent has not been shown yet.
# Builtins only: the wake waiter runs this every second.
fm_session_has_fresh_request() {  # <registry> <name>
  local inbox f
  inbox=$(fm_session_inbox_dir "$1" "$2")
  for f in "$inbox"/*.msg; do
    [ -e "$f" ] || continue
    [ -e "$inbox/.shown/${f##*/}" ] || return 0
  done
  return 1
}

# Sender side of a request to a session: remember that Claude session <id> is
# waiting for an answer to <request-id>, so its hooks can tell it when one lands.
fm_session_awaiting_add() {  # <registry> <session-id> <request-id> <reply-file> <handled-record> <target-name>
  local dir tmp
  case "$2" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac
  dir="$1/.awaiting/$2"
  mkdir -p "$dir" || return 1
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  printf '%s\n%s\n%s\n' "$4" "$5" "$6" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$dir/$3" || { rm -f "$tmp"; return 1; }
}

# The sender has learned the outcome of <request-id> some other way.
fm_session_awaiting_done() {  # <registry> <session-id> <request-id>
  local dir="$1/.awaiting/$2"
  [ -f "$dir/$3" ] || return 0
  mkdir -p "$dir/.done" && mv "$dir/$3" "$dir/.done/$3" 2>/dev/null || true
}

# Whether Claude session <id> has any request it still waits on.
# Builtins only: the wake waiter runs this every tick.
fm_session_awaiting_any() {  # <registry> <session-id>
  local f
  for f in "$1/.awaiting/$2"/*; do
    [ -f "$f" ] && return 0
  done
  return 1
}

# Whether one of those requests has been answered or acknowledged by its target.
fm_session_awaiting_ready() {  # <registry> <session-id>
  local f reply handled
  for f in "$1/.awaiting/$2"/*; do
    [ -f "$f" ] || continue
    { IFS= read -r reply; IFS= read -r handled; } < "$f" || true
    [ -n "$reply" ] && [ -e "$reply" ] && return 0
    [ -n "$handled" ] && [ -e "$handled" ] && return 0
  done
  return 1
}
