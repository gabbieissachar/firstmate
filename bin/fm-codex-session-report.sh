#!/usr/bin/env bash
# fm-codex-session-report.sh - report a Firstmate-launched Codex worker's
# session (thread) id to Herdr without Codex hooks.
#
# Why this exists: bin/fm-spawn.sh launches crewmate and scout Codex panes with
# --disable hooks, which also turns off Herdr's own Codex integration
# (~/.codex/herdr-agent-state.sh), so Herdr never learned which Codex session a
# worker pane runs. This script sends the same report that integration sends:
# `pane.report_agent_session` with source herdr:codex and agent codex, through
# `herdr pane report-agent-session` (the CLI wrapper of that socket method; the
# pane's HERDR_SOCKET_PATH or HERDR_SESSION picks the server, exactly as for the
# integration). docs/herdr-backend.md "Codex session reporting" owns the
# contract; this header owns the mechanics.
#
# Subcommands (all exit 0; a missing Herdr or a failed report is never an error
# for the worker):
#
#   notify <turn-end-file> <record> [payload-json]
#       Codex's `-c notify=` program. Touches <turn-end-file> first and
#       unconditionally (the supervision turn-end signal this program has always
#       carried), then reports the payload's "thread-id" when it differs from the
#       id in <record>. Codex appends the JSON payload as the final argument; its
#       "thread-id" field is the session id (verified on codex-cli 0.160.0 against
#       the rollout filename and session_meta id). It fires only when a turn
#       completes, so it carries resume and new-session changes from the next
#       completed turn on, but cannot report a long first turn by itself.
#
#   launch <record> <worktree> -- <command> [args...]
#       Wrapper the codex launch template runs. Under Herdr it starts `watch`
#       detached, then execs <command>; elsewhere it only execs. exec keeps the
#       pane's agent process identity unchanged.
#
#   watch <record> <worktree> [timeout-seconds]
#       Finds the rollout Codex creates for this launch and reports its id, so
#       the pane is identified within seconds instead of after the first completed
#       turn. Codex writes <CODEX_HOME or ~/.codex>/sessions/YYYY/MM/DD/
#       rollout-<time>-<id>.jsonl when the launch prompt is submitted, and its first
#       line is a session_meta record. A rollout qualifies when it changed after the
#       watcher started, its session_meta cwd is <worktree> and it is a root thread
#       (no parent_thread_id, source not an object); subagent rollouts share the
#       cwd and never qualify. Gives up after timeout-seconds (default 300) with
#       nothing reported; notify then still reports.
#
#   report <record> <thread-id>
#       The shared step. Skips quietly unless HERDR_ENV=1 and HERDR_PANE_ID are
#       set (a pane Herdr manages), skips when <record> already holds <thread-id>,
#       otherwise reports and then writes <record>. A failed report leaves
#       <record> unchanged so the next completed turn retries.
#
# <record> is state/<task-id>.codex-session: the last reported id. `watch` also
# keeps <record>.watch, a file whose mtime marks when the latest watcher started.
# bin/fm-teardown.sh removes both with the task's other per-task files.
#
# Environment: HERDR_ENV HERDR_PANE_ID (and the socket selection variables) come
# from the pane; HERDR_BIN_PATH names the herdr binary (default: herdr on PATH);
# CODEX_HOME relocates the rollout store; FM_CODEX_SESSION_POLL is the watch
# poll interval in seconds (default 1); FM_CODEX_SESSION_WATCH_TIMEOUT is the
# timeout `launch` gives the watcher it starts (default 300).
set -u

SOURCE_ID=herdr:codex
AGENT_LABEL=codex

# under_herdr: true only inside a pane Herdr manages, the one place a report can land.
under_herdr() {
  [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ]
}

# report_seq: nanosecond-scale epoch as an exact integer string, the same ordering
# key Herdr's own integration sends (time.time_ns()).
report_seq() {
  perl -MTime::HiRes=gettimeofday -e '($s,$u)=gettimeofday(); printf "%d%06d000", $s, $u' 2>/dev/null ||
    printf '%s000000000' "$(date +%s)"
}

# valid_thread_id: Codex thread ids are UUIDs; refuse anything else so a malformed
# payload can never reach a command line or the record.
valid_thread_id() {
  case "$1" in
    '' | *[!0-9a-fA-F-]*) return 1 ;;
  esac
  [ "${#1}" -ge 8 ] && [ "${#1}" -le 64 ]
}

report_session() {
  local record=$1 id=$2 herdr_bin last
  under_herdr || return 0
  valid_thread_id "$id" || return 0
  last=$(cat -- "$record" 2>/dev/null || true)
  [ "$last" != "$id" ] || return 0
  herdr_bin=${HERDR_BIN_PATH:-herdr}
  if "$herdr_bin" pane report-agent-session "$HERDR_PANE_ID" \
    --source "$SOURCE_ID" --agent "$AGENT_LABEL" \
    --seq "$(report_seq)" --agent-session-id "$id" >/dev/null 2>&1; then
    printf '%s\n' "$id" >"$record" 2>/dev/null || true
  fi
  return 0
}

sessions_root() {
  printf '%s/sessions' "${CODEX_HOME:-$HOME/.codex}"
}

# rollout_meta <file>: "id<TAB>cwd<TAB>root" from the rollout's first line, where root
# is 1 for a root thread. Empty output when the first line is not a session_meta.
rollout_meta() {
  head -n 1 -- "$1" 2>/dev/null | jq -r '
    select(.type == "session_meta") | .payload
    | [(.id // ""), (.cwd // ""),
       (if ((.parent_thread_id // "") == "") and ((.source | type) != "object") then "1" else "0" end)]
    | @tsv' 2>/dev/null
}

# find_rollout <thread-id>: the rollout file of that thread, if Codex wrote one.
find_rollout() {
  find "$(sessions_root)" -type f -name "rollout-*-$1.jsonl" 2>/dev/null | head -n 1
}

run_notify() {
  local turnend=${1:-} record=${2:-} payload=${3:-} id file meta
  [ -z "$turnend" ] || touch -- "$turnend" 2>/dev/null || true
  [ -n "$record" ] && [ -n "$payload" ] || return 0
  under_herdr || return 0
  command -v jq >/dev/null 2>&1 || return 0
  id=$(printf '%s' "$payload" | jq -r 'select(.type == "agent-turn-complete") | ."thread-id" // empty' 2>/dev/null) || return 0
  valid_thread_id "$id" || return 0
  [ "$(cat -- "$record" 2>/dev/null || true)" != "$id" ] || return 0
  # A subagent's completed turn must never replace the pane's own session id.
  file=$(find_rollout "$id")
  if [ -n "$file" ]; then
    meta=$(rollout_meta "$file")
    [ "$(printf '%s' "$meta" | cut -f3)" != 0 ] || return 0
  fi
  report_session "$record" "$id"
}

# candidate_dirs: today's rollout directories, local and UTC, so a launch near
# midnight is found whichever calendar Codex names the directory by.
candidate_dirs() {
  local root day
  root=$(sessions_root)
  {
    date +%Y/%m/%d
    date -u +%Y/%m/%d
  } | sort -u | while IFS= read -r day; do printf '%s/%s\n' "$root" "$day"; done
}

run_watch() {
  local record=${1:-} worktree=${2:-} timeout=${3:-300} poll=${FM_CODEX_SESSION_POLL:-1}
  local marker dir file meta id cwd root phys deadline
  [ -n "$record" ] && [ -n "$worktree" ] || return 0
  under_herdr || return 0
  command -v jq >/dev/null 2>&1 || return 0
  phys=$(cd -P -- "$worktree" 2>/dev/null && pwd -P) || phys=$worktree
  marker="$record.watch"
  touch -- "$marker" 2>/dev/null || return 0
  # Files the launch writes are newer than the marker; ones left by earlier
  # sessions in this worktree are not.
  deadline=$(($(date +%s) + timeout))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    while IFS= read -r dir; do
      [ -d "$dir" ] || continue
      while IFS= read -r file; do
        [ -n "$file" ] || continue
        meta=$(rollout_meta "$file")
        [ -n "$meta" ] || continue
        IFS=$'\t' read -r id cwd root <<<"$meta"
        [ "$root" = 1 ] || continue
        [ "$cwd" = "$worktree" ] || [ "$cwd" = "$phys" ] || continue
        valid_thread_id "$id" || continue
        report_session "$record" "$id"
        return 0
      done < <(find "$dir" -type f -name 'rollout-*.jsonl' -newer "$marker" 2>/dev/null)
    done < <(candidate_dirs)
    sleep "$poll"
  done
  return 0
}

run_launch() {
  local record=${1:-} worktree=${2:-} self
  [ "$#" -ge 4 ] && [ "${3:-}" = -- ] || {
    echo "usage: fm-codex-session-report.sh launch <record> <worktree> -- <command> [args...]" >&2
    return 2
  }
  shift 3
  if under_herdr; then
    self=$0
    (
      trap '' HUP
      exec bash "$self" watch "$record" "$worktree" "${FM_CODEX_SESSION_WATCH_TIMEOUT:-300}"
    ) </dev/null >/dev/null 2>&1 &
  fi
  exec "$@"
}

cmd=${1:-}
[ "$#" -eq 0 ] || shift
case "$cmd" in
  notify) run_notify "$@" ;;
  launch) run_launch "$@" ;;
  watch) run_watch "$@" ;;
  report) report_session "${1:-}" "${2:-}" ;;
  *)
    echo "usage: fm-codex-session-report.sh notify|launch|watch|report ..." >&2
    exit 2
    ;;
esac
exit $?
