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
    big-boss|firstmate|leader-*|leader_*|secondmate-*|secondmate_*|scout-*|scout_*|crewmate-*|crewmate_*|fm-*|session-*|status|wait|hook)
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
