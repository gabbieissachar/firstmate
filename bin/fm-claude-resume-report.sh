#!/usr/bin/env bash
# fm-claude-resume-report.sh - tell Herdr the command that resumes a
# Firstmate-launched Claude worker, so Herdr's own restore after a host restart
# brings it back with its account and permission mode.
#
# Why this exists. After a host restart Herdr reopens each Claude pane by typing
# its own `claude --resume <id>` into the pane's saved folder. That plain command
# carries neither the Claude account (CLAUDE_CONFIG_DIR, which decides which
# transcripts and settings load: a worker started under another account gets "No
# conversation found" and comes back as a bare shell) nor the permission flag
# (a worktree settings file cannot carry --dangerously-skip-permissions; the
# resumed session would ask for every command). Herdr documents a resume command
# a pane's agent can report for itself (`pane.report_agent_session`, the resume
# argument list), and uses it instead of its default when it restores the pane.
# This script is that report. docs/herdr-backend.md "Resuming a reopened Claude
# worker" owns the contract and the measured behavior; this header owns the
# mechanics.
#
# Usage: fm-claude-resume-report.sh report <state-dir> <task-id> <bypass|auto>
#   The Claude SessionStart hook of a ship or scout worker on Herdr runs this
#   (bin/fm-spawn.sh writes the hook into the worktree's per-task settings),
#   asynchronously, with the hook payload on stdin. It reads the payload's
#   session_id, builds
#       env [CLAUDE_CONFIG_DIR=<the worker's own account>] claude <flag> --resume <id>
#   (<flag> is --dangerously-skip-permissions for bypass and --permission-mode
#   auto for auto; the account is the hook's own CLAUDE_CONFIG_DIR, which is the
#   worker's, and is omitted for the ordinary account), waits a moment so its
#   report is the later of the two Herdr receives for this session (Herdr's own
#   Claude integration reports the session id from the same event, without a
#   resume command, and the report with the higher sequence number wins), and
#   sends it through `herdr pane report-agent-session` with source herdr:claude
#   and agent claude, to the server the pane's own HERDR_* environment names. A
#   Herdr that does not know the resume field ignores it and keeps today's plain
#   resume, which is complete for a worker on the default account.
#
# Everything is best effort and exits 0: a worker is never delayed or failed by
# this report. It skips quietly outside a pane Herdr manages (HERDR_ENV=1 and
# HERDR_PANE_ID), without jq, and for anything that cannot be a safe command:
# Herdr refuses a command argument containing an apostrophe, so one is never
# sent. The outcome of the last attempt is kept in state/<task-id>.claude-resume
# (the session id and ok or failed), which bin/fm-teardown.sh removes with the
# task's other per-task files; nothing else reads it.
#
# Environment: HERDR_ENV HERDR_PANE_ID and the socket selection variables come
# from the pane; HERDR_BIN_PATH names the herdr binary (default: herdr on PATH);
# CLAUDE_CONFIG_DIR is the worker's account; FM_CLAUDE_RESUME_REPORT_DELAY is the
# wait, in seconds, before the report (default 3).
set -u

SOURCE_ID=herdr:claude
AGENT_LABEL=claude

# report_seq: nanosecond-scale epoch as an exact integer string, the same ordering
# key Herdr's own integration sends (time.time_ns()).
report_seq() {
  perl -MTime::HiRes=gettimeofday -e '($s,$u)=gettimeofday(); printf "%d%06d000", $s, $u' 2>/dev/null ||
    printf '%s000000000' "$(date +%s)"
}

# Claude session ids are UUIDs; anything else never reaches a command line.
valid_session_id() {
  case "$1" in
    '' | *[!0-9a-fA-F-]*) return 1 ;;
  esac
  [ "${#1}" -ge 8 ] && [ "${#1}" -le 64 ]
}

run_report() {
  local state=${1:-} id=${2:-} mode=${3:-} payload session flag herdr_bin delay account attempt
  local -a resume
  [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  case "$mode" in
    bypass) flag=--dangerously-skip-permissions ;;
    auto) flag='--permission-mode auto' ;;
    *) return 0 ;;
  esac
  payload=$(cat 2>/dev/null || true)
  session=$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null) || return 0
  valid_session_id "$session" || return 0
  resume=(env)
  account=${CLAUDE_CONFIG_DIR:-}
  [ -z "$account" ] || resume+=("CLAUDE_CONFIG_DIR=$account")
  # shellcheck disable=SC2206 # the flag is one of two fixed strings of plain words
  resume+=(claude $flag --resume "$session")
  case "${resume[*]}" in *\'*) return 0 ;; esac
  herdr_bin=${HERDR_BIN_PATH:-herdr}
  delay=${FM_CLAUDE_RESUME_REPORT_DELAY:-3}
  sleep "$delay" 2>/dev/null || true
  for attempt in 1 2; do
    if "$herdr_bin" pane report-agent-session "$HERDR_PANE_ID" \
      --source "$SOURCE_ID" --agent "$AGENT_LABEL" \
      --seq "$(report_seq)" --agent-session-id "$session" -- "${resume[@]}" >/dev/null 2>&1; then
      [ -z "$state" ] || [ -z "$id" ] || printf '%s ok\n' "$session" >"$state/$id.claude-resume" 2>/dev/null || true
      return 0
    fi
    [ "$attempt" = 2 ] || sleep 2 2>/dev/null || true
  done
  [ -z "$state" ] || [ -z "$id" ] || printf '%s failed\n' "$session" >"$state/$id.claude-resume" 2>/dev/null || true
  return 0
}

case "${1:-}" in
  report)
    shift
    run_report "$@"
    ;;
esac
exit 0
