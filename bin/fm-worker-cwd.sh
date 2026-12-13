#!/usr/bin/env bash
# fm-worker-cwd.sh - report a recorded worker that came back without its task
# setup: running outside its recorded worktree, or inside it with no task
# environment, or (Claude) without its permission flag.
#
# Usage: fm-worker-cwd.sh <task-id>
#
# Why it exists. A host restart reopens a worker with a plain resume command in
# whatever folder the pane was saved in. A worker opened inside its worktree gets
# its setup back from the worktree's per-task settings file (docs/herdr-backend.md
# "Resuming a reopened Claude worker"), but a worker started before that, or one a
# restore typed in the project clone, keeps its conversation and loses the rest:
# the task environment (FM_TASK_ID, FM_TASK_INBOX), the per-task hooks, the inbox
# waker, the sender name, and with them its pool slot, which Treehouse reads as
# free once nothing runs inside it (bin/fm-spawn.sh refuses to launch into a slot
# a running task still claims, but the worker is still in the wrong copy).
# Nothing else in recovery notices, because the endpoint and the agent both read
# healthy.
#
# What it checks. For a ship or scout record with a worktree=, on a backend that
# can attribute processes (tmux and Herdr, like bin/fm-backend.sh's
# fm_backend_agent_state), it reads each verified harness process in the
# endpoint's foreground (fm_backend_agent_pids) and reports the first of:
#   WORKER_OUTSIDE_WORKTREE  its working directory, read from the kernel (`lsof -d
#                            cwd`, or /proc where that is all there is), is not
#                            the recorded worktree or below it, compared by
#                            physical path. A worker may cd into a subdirectory.
#   WORKER_MISSING_SETUP     (Claude only) it runs inside the worktree but has no
#                            task environment: FM_TASK_ID is absent from the
#                            process environment (only the variable's name is
#                            read: `ps -E` on macOS, /proc/<pid>/environ on Linux)
#                            AND absent from the worktree's per-task settings
#                            file, which gives a tool shell the same variables; or
#                            its command line carries no permission flag while
#                            this home's config/claude-permission-mode is bypass.
#                            An environment that cannot be read is not a finding.
# Each line names the task, the process, what is missing, and the exact command
# that puts the worker back: for a Claude worker `bin/fm-control.sh <id> relaunch
# --resume` (the same conversation, under its own account, with its full launch
# setup), for any other harness the fresh `relaunch --note ...`.
#
# Eligibility. Each line ends with [eligible=yes] or [eligible=no: <reasons>].
# Yes means firstmate may run the command itself, one worker at a time: a Claude
# worker whose own session record says idle, whose composer reads empty, and which
# the captain neither drives nor has typed to within the last day
# (bin/fm-driver-lib.sh). Anything else, including every fresh relaunch, which
# needs a written note, is listed for the captain and never run. The check itself
# never relaunches anything: relaunch replaces a running agent.
#
# Read-only and side-effect free. Silent when nothing is wrong or nothing can be
# read (no record, dead endpoint, no process view, no lsof), because absence of
# evidence is not a misplaced worker. Exits 0 on every successful read whatever it
# found; exit 2 only on a usage error. bin/fm-session-start.sh prints its output
# in the work-under-way digest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-claude-session-lib.sh
. "$SCRIPT_DIR/fm-claude-session-lib.sh"
# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-worker-cwd.sh <task-id>" >&2; exit 2; }

META=$STATE/$ID.meta
[ -f "$META" ] && [ ! -L "$META" ] || exit 0

KIND=$(fm_meta_get "$META" kind)
[ "${KIND:-ship}" != secondmate ] || exit 0
[ -z "$(fm_meta_get "$META" remote_host)" ] || exit 0
WT=$(fm_meta_get "$META" worktree)
[ -n "$WT" ] && [ -d "$WT" ] || exit 0
WT_REAL=$(CDPATH='' cd -P -- "$WT" 2>/dev/null && pwd -P) || exit 0

BACKEND=$(fm_backend_of_meta "$META")
case "$BACKEND" in tmux | herdr) ;; *) exit 0 ;; esac
TARGET=$(fm_backend_target_of_meta "$META")
[ -n "$TARGET" ] || exit 0
LABEL=$(fm_worker_label_of_meta "$META")
fm_backend_target_exists "$BACKEND" "$TARGET" "$LABEL" || exit 0

IS_CLAUDE=0
[ "$(fm_meta_get "$META" harness)" != claude ] || IS_CLAUDE=1

# pid_cwd: the working directory of one process, or nothing when it cannot be read.
pid_cwd() {  # <pid>
  local pid=$1
  if [ -L "/proc/$pid/cwd" ]; then
    readlink "/proc/$pid/cwd" 2>/dev/null
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1
}

# pid_env_has: whether the process's environment holds <name>, by NAME ONLY (a
# value is never read into a variable or printed). 0 yes, 1 no, 2 cannot tell:
# an environment that shows neither PATH nor HOME was not readable at all.
pid_env_has() {  # <pid> <name>
  local pid=$1 name=$2 names
  if [ -r "/proc/$pid/environ" ]; then
    names=$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | sed -n 's/=.*//p') || return 2
  else
    names=$(LC_ALL=C ps -E -p "$pid" -o command= 2>/dev/null | tr ' ' '\n' | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p') || return 2
  fi
  case $'\n'"$names"$'\n' in
    *$'\n'PATH$'\n'* | *$'\n'HOME$'\n'*) ;;
    *) return 2 ;;
  esac
  case $'\n'"$names"$'\n' in *$'\n'"$name"$'\n'*) return 0 ;; esac
  return 1
}

# The worktree's per-task settings file carries this task's id in its env block.
settings_carry_task_id() {
  local file=$WT_REAL/.claude/settings.local.json
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  [ "$(jq -r '.env.FM_TASK_ID // empty' "$file" 2>/dev/null)" = "$ID" ]
}

claude_permission_mode() {
  local mode=
  [ ! -f "$CONFIG/claude-permission-mode" ] || mode=$(tr -d '[:space:]' <"$CONFIG/claude-permission-mode" 2>/dev/null || true)
  case "$mode" in auto) printf 'auto' ;; *) printf 'bypass' ;; esac
}

# What a Claude process in its worktree is missing, or nothing.
setup_gaps() {  # <pid>
  local pid=$1 env_rc=0 args gaps=''
  pid_env_has "$pid" FM_TASK_ID || env_rc=$?
  if [ "$env_rc" -eq 1 ] && ! settings_carry_task_id; then
    gaps="FM_TASK_ID is absent from its environment and from its worktree's per-task settings"
  fi
  if [ "$(claude_permission_mode)" = bypass ]; then
    args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null || true)
    if [ -n "$args" ]; then
      case " $args " in
        *' --dangerously-skip-permissions '* | *' --permission-mode '* | *' --allow-dangerously-skip-permissions '*) ;;
        *) gaps="${gaps:+$gaps; }its command line carries no permission flag while this home's config says bypass" ;;
      esac
    fi
  fi
  printf '%s' "$gaps"
}

LAUNCH_ROOT=
if [ "$IS_CLAUDE" = 1 ]; then
  LAUNCH_ROOT=$(fm_claude_launch_root "$CONFIG" 2>/dev/null) || LAUNCH_ROOT=
fi

# The eligibility clause: whether firstmate may run the command itself.
eligibility() {  # <pid>
  local pid=$1 reasons='' status composer
  if [ "$IS_CLAUDE" != 1 ]; then
    reasons="a fresh relaunch needs a written note"
  else
    status=$(fm_claude_status_of_pid "$pid" "$LAUNCH_ROOT" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$HOME/.claude" 2>/dev/null || true)
    [ "$status" = idle ] || reasons="its own session record reads '${status:-unreadable}', not idle"
    composer=$(fm_backend_composer_state "$BACKEND" "$TARGET" "$LABEL" 2>/dev/null || printf unknown)
    [ "$composer" = empty ] || reasons="${reasons:+$reasons; }its composer reads '$composer', not empty"
    if fm_driver_engaged_within "$STATE" "$ID" "${FM_DRIVER_ENGAGED_SECS:-86400}" >/dev/null 2>&1; then
      reasons="${reasons:+$reasons; }the captain drives it or typed to it within the last day"
    fi
  fi
  if [ -z "$reasons" ]; then
    printf '[eligible=yes: idle, empty composer, no captain typing]'
  else
    printf '[eligible=no: %s]' "$reasons"
  fi
}

resume_command() {
  if [ "$IS_CLAUDE" = 1 ]; then
    printf 'bin/fm-control.sh %s relaunch --resume' "$ID"
  else
    printf "bin/fm-control.sh %s relaunch --note 'Your process was found outside your recorded worktree after a restart; continue the task from the worktree.'" "$ID"
  fi
}

while IFS= read -r pid; do
  [ -n "$pid" ] || continue
  cwd=$(pid_cwd "$pid")
  [ -n "$cwd" ] || continue
  cwd_real=$(CDPATH='' cd -P -- "$cwd" 2>/dev/null && pwd -P) || cwd_real=$cwd
  case "$cwd_real/" in
    "$WT_REAL"/*) ;;
    *)
      printf 'WORKER_OUTSIDE_WORKTREE: task %s: agent process %s runs in %s, outside its recorded worktree %s, so its pool slot reads as free and a new spawn can be handed it; put the worker back with: %s %s\n' \
        "$ID" "$pid" "$cwd_real" "$WT_REAL" "$(resume_command)" "$(eligibility "$pid")"
      exit 0
      ;;
  esac
  [ "$IS_CLAUDE" = 1 ] || continue
  gaps=$(setup_gaps "$pid")
  if [ -n "$gaps" ]; then
    printf 'WORKER_MISSING_SETUP: task %s: agent process %s runs in its worktree but came back without its task setup (%s), so its hooks, inbox waking or permission mode are not the task'"'"'s; restore it with: %s %s\n' \
      "$ID" "$pid" "$gaps" "$(resume_command)" "$(eligibility "$pid")"
    exit 0
  fi
done <<EOF
$(fm_backend_agent_pids "$BACKEND" "$TARGET")
EOF
exit 0
