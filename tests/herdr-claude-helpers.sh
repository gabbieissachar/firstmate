# shellcheck shell=bash
# Stand-ins for Herdr and the Claude CLI, sourced by the tests that drive
# bin/fm-ring-idle-lib.sh. make_herdr <case-dir> writes them into
# <case-dir>/fakebin, and the case directory holds what they report.

# The stub Herdr. It models one pane holding a Claude agent, plus an optional
# second pane. Everything it reports comes from files in FM_FAKE_DIR, typed text
# lands in the input line and in `typed`, and Enter on a non-empty input line
# records it in `submitted`, empties the line and flips the agent to working.
# A call naming FM_FAKE_STOPPED_SESSION finds its server stopped, and any call
# naming another Herdr session is refused loudly.
make_herdr() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --session)
      if [ -n "${FM_FAKE_STOPPED_SESSION:-}" ] && [ "${2:-}" = "$FM_FAKE_STOPPED_SESSION" ]; then
        printf '{"server":{"running":false}}\n'
        exit 0
      fi
      [ "${2:-}" = "$FM_FAKE_SESSION" ] || { echo "stub herdr: foreign session ${2:-}" >&2; exit 97; }
      shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
val() { cat "$D/$1" 2>/dev/null; }
pane_json() {  # <pane> <agent> <status> <session-id>
  printf '{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1","agent":"%s","agent_status":"%s","agent_session":{"kind":"id","value":"%s"},"label":"","foreground_cwd":"/tmp"}' \
    "$1" "$2" "$3" "$4"
}
screen() {
  if [ -f "$D/dialog" ]; then
    printf '  Background work is running\n  ❯ 1. Exit and stop tasks\n  2. Cancel\n\n  Enter to confirm · Esc to cancel\n'
    return
  fi
  if [ -f "$D/busy-footer" ]; then printf '  ✻ Thinking… (12s · esc to interrupt)\n\n'; fi
  printf '  ╭%s╮\n' '───────────────────────────────────────────────────────────────────────────────────────────────────'
  printf '  │ ❯ %-96s│\n' "$(val composer)"
  printf '  ╰%s╯\n' '───────────────────────────────────────────────────────────────────────────────────────────────────'
}
case "${1:-} ${2:-}" in
  'status --json')
    if [ -f "$D/server-stopped" ]; then printf '{"server":{"running":false}}\n'; else printf '{"server":{"running":true}}\n'; fi ;;
  'pane list')
    printf '{"result":{"panes":[%s' "$(pane_json "$(val pane-id)" "$(val agent)" "$(val agent-status)" "$(val agent-session)")"
    if [ -f "$D/second-pane-session" ]; then printf ',%s' "$(pane_json w1:p2 claude idle "$(val second-pane-session)")"; fi
    printf ']}}\n' ;;
  'pane get')
    printf '{"result":{"pane":{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1"}}}\n' "$3" ;;
  'agent get')
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s","pane_id":"%s","agent_session":{"kind":"id","value":"%s"}}}}\n' \
      "$(val agent)" "$(val agent-status)" "$3" "$(val agent-session)" ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n' \
      "$4" "$(val shell-pid)" "$(val agent-pid)" ;;
  'pane layout')
    printf '{"result":{"layout":{"panes":[{"pane_id":"%s","rect":{"width":%s,"height":40}}]}}}\n' "$(val pane-id)" "$(val width)" ;;
  'pane read') screen ;;
  'pane send-text')
    printf '%s\n' "$4" >> "$D/typed"
    printf '%s' "$4" > "$D/composer" ;;
  'pane send-keys')
    printf '%s\n' "$4" >> "$D/keys"
    case "$4" in
      enter)
        if [ -n "$(val composer)" ]; then
          val composer >> "$D/submitted"
          printf '\n' >> "$D/submitted"
          : > "$D/composer"
          printf 'working' > "$D/agent-status"
        fi ;;
      ctrl+u) : > "$D/composer" ;;
    esac ;;
  *) printf '{"error":{"code":"unsupported"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  # The stub Claude CLI: only `agents --json`, read from the config dir's file.
  cat > "$fb/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
cat "${CLAUDE_CONFIG_DIR:?}/agents.json"
SH
  chmod +x "$fb/claude"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  ''|*[!0-9.]*) ;;
  *) /bin/sleep 0.02 ;;
esac
exit 0
SH
  chmod +x "$fb/sleep"
}
