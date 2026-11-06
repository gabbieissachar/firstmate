#!/usr/bin/env bash
# fm-worker-cwd.sh - report a recorded worker whose process runs outside its
# recorded worktree.
#
# Usage: fm-worker-cwd.sh <task-id>
#
# Why it exists. A host restart can resume a worker from its pane's original
# directory (the project clone) instead of the worktree the task record names.
# The endpoint is alive and the worker keeps working, but nothing runs inside
# its pool slot any more, so Treehouse reads the slot's process lease as lapsed
# and hands the slot to the next spawn (bin/fm-spawn.sh refuses to launch into
# a slot a running task still claims, but the worker is still in the wrong
# copy). Nothing else in recovery notices, because the endpoint and the agent
# both read healthy.
#
# What it checks. For a ship or scout record with a worktree=, on a backend that
# can attribute processes (tmux and Herdr, like bin/fm-backend.sh's
# fm_backend_agent_state), it reads the working directory of each verified
# harness process in the endpoint's foreground (fm_backend_agent_pids) from the
# kernel (`lsof -d cwd`, or /proc where that is all there is) and compares it
# with the recorded worktree by physical path. A working directory equal to or
# below the worktree is fine, since a worker may cd into a subdirectory.
#
# Output. Silent unless a harness process runs outside the worktree; then one
# WORKER_OUTSIDE_WORKTREE line naming the task, the process, where it runs, and
# the exact `bin/fm-control.sh <id> relaunch --note ...` command that puts it
# back in its worktree. It never relaunches anything: relaunch replaces a
# running agent, which is the captain's or firstmate's call. Anything it cannot
# read (no record, dead endpoint, no process view, no lsof) is silent too,
# because absence of evidence is not a misplaced worker.
#
# Read-only and side-effect free. Exits 0 on every successful read whatever it
# found; exit 2 only on a usage error. bin/fm-session-start.sh prints its output
# in the work-under-way digest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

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
fm_backend_target_exists "$BACKEND" "$TARGET" "$(fm_worker_label_of_meta "$META")" || exit 0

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

while IFS= read -r pid; do
  [ -n "$pid" ] || continue
  cwd=$(pid_cwd "$pid")
  [ -n "$cwd" ] || continue
  cwd_real=$(CDPATH='' cd -P -- "$cwd" 2>/dev/null && pwd -P) || cwd_real=$cwd
  case "$cwd_real/" in
    "$WT_REAL"/*) continue ;;
  esac
  printf 'WORKER_OUTSIDE_WORKTREE: task %s: agent process %s runs in %s, outside its recorded worktree %s, so its pool slot reads as free and a new spawn can be handed it; put the worker back with: bin/fm-control.sh %s relaunch --note %s\n' \
    "$ID" "$pid" "$cwd_real" "$WT_REAL" "$ID" \
    "'Your process was found outside your recorded worktree after a restart; continue the task from the worktree.'"
  exit 0
done <<EOF
$(fm_backend_agent_pids "$BACKEND" "$TARGET")
EOF
exit 0
