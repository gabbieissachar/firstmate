#!/usr/bin/env bash
# fm-claude-session-lib.sh - read a running Claude worker's own session record.
#
# Sourced by bin/fm-control.sh (the resume form of relaunch) and
# bin/fm-worker-cwd.sh. It answers one question without trusting what a pane or a
# transcript merely looks like: which Claude conversation does this running
# process hold, and can a replacement launched under the worker's account open it?
#
# The record read is Claude's own: <config-root>/sessions/<pid>.json names the
# process (pid), its conversation (sessionId) and its folder (cwd), and
# <config-root>/projects/*/<sessionId>.jsonl is the conversation itself. The
# config root is the account: ~/.claude, or whatever CLAUDE_CONFIG_DIR names.
# Nothing else in a sessions folder is read - its *.key files are credentials.
#
# Requires jq. Every function prints its answer on stdout and returns nonzero,
# printing nothing, when it cannot prove it.

# The config root a replacement Claude worker launches under, the same decision
# bin/fm-spawn.sh makes for its launch line: this home's worker account pin when
# one resolves (an empty root there means the ordinary ~/.claude account), else
# the launching environment's CLAUDE_CONFIG_DIR, else ~/.claude.
fm_claude_launch_root() {  # <config-dir>
  local selection root
  selection=$(fm_worker_account_select claude "$1" "" claude "" "") || return 1
  if [ -n "$selection" ]; then
    root=${selection#*$'\t'}
    root=${root%%$'\t'*}
    printf '%s\n' "${root:-$HOME/.claude}"
  else
    printf '%s\n' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  fi
}

# The conversation the Claude process <pid> holds, read from the first of the
# given config roots whose sessions/<pid>.json names exactly that process.
fm_claude_session_of_pid() {  # <pid> <config-root>...
  local pid=$1 root file id
  shift
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  for root in "$@"; do
    [ -n "$root" ] || continue
    file="$root/sessions/$pid.json"
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    [ "$(jq -r '.pid // empty' "$file" 2>/dev/null)" = "$pid" ] || continue
    id=$(jq -r '.sessionId // empty' "$file" 2>/dev/null) || continue
    [ -n "$id" ] || continue
    printf '%s\n' "$id"
    return 0
  done
  return 1
}

# The status Claude itself reports for the process <pid> (idle, busy, ...), read
# the same way; nothing when the record is absent or unreadable.
fm_claude_status_of_pid() {  # <pid> <config-root>...
  local pid=$1 root file status
  shift
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  for root in "$@"; do
    [ -n "$root" ] || continue
    file="$root/sessions/$pid.json"
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    [ "$(jq -r '.pid // empty' "$file" 2>/dev/null)" = "$pid" ] || continue
    status=$(jq -r '.status // empty' "$file" 2>/dev/null) || continue
    [ -n "$status" ] || continue
    printf '%s\n' "$status"
    return 0
  done
  return 1
}

# Whether the conversation <session-id> exists under the account <config-root>.
fm_claude_transcript_present() {  # <config-root> <session-id>
  local file
  [ -n "$1" ] && [ -n "$2" ] || return 1
  case "$2" in */* | *[!0-9A-Fa-f-]*) return 1 ;; esac
  for file in "$1"/projects/*/"$2".jsonl; do
    [ -f "$file" ] && return 0
  done
  return 1
}
