#!/usr/bin/env bash
# tests/fm-worker-cwd.test.sh - portable regression for bin/fm-worker-cwd.sh.
# tests/fm-session-start.test.sh pins its place in the session-start digest.
#
# A host restart can resume a worker from its pane's original directory (the
# project clone) rather than the worktree its task record names. The worker keeps
# running, so the endpoint reads alive, but nothing runs inside its pool slot.
# These cases run REAL processes in a REAL tmux server on a private socket and
# need no harness and no credentials: a stand-in named after a harness runs with
# its working directory inside, below, and outside the recorded worktree, and the
# script must report only the last.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
command -v lsof >/dev/null 2>&1 || [ -d /proc/self ] || { echo "skip: neither lsof nor /proc can read a process cwd"; exit 0; }

REAL_TMUX=$(command -v tmux)
SOCKET="fm-worker-cwd-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-worker-cwd.XXXXXX")
SESSION=firstmate

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${LAB:-}" ] && rm -rf "$LAB"
  fm_test_cleanup
}
trap cleanup_all EXIT

# A `tmux` shim on PATH so bin/backends/tmux.sh's bare `tmux` calls reach the
# private socket and never touch the host's real sessions.
mkdir -p "$LAB/shim" "$LAB/bin" "$LAB/project" "$LAB/wt/sub" "$LAB/home/state" "$LAB/home/data" "$LAB/home/config"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH

STANDIN_BIN=$(fm_agent_standin "$LAB/standin") || {
  echo "skip: no long-running stand-in binary survives a rename (multicall coreutils, no C compiler)"
  exit 0
}
ln -s "$STANDIN_BIN" "$LAB/bin/pi"
ln -s "$STANDIN_BIN" "$LAB/bin/notaharness"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -n idle -c "$LAB/project" -- /bin/sh \
  || fail "could not start the private tmux server"

WT_REAL=$(cd "$LAB/wt" && pwd -P)
STATE="$LAB/home/state"
SCRIPT="$ROOT/bin/fm-worker-cwd.sh"

# new_task <id> <cwd> <cmd...>: a tmux window running <cmd> in <cwd>, and a task
# record naming $LAB/wt as its worktree and that window as its endpoint.
new_task() {
  local id=$1 cwd=$2
  shift 2
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "fm-$id" -c "$cwd" -- "$@" \
    || fail "could not create window fm-$id"
  printf 'kind=ship\nbackend=tmux\nwindow=%s:fm-%s\nworktree=%s\nproject=%s\n' \
    "$SESSION" "$id" "$LAB/wt" "$LAB/project" > "$STATE/$id.meta"
}

run_cwd() {  # <id>
  FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$STATE" "$SCRIPT" "$1" 2>&1
}

# The classifier needs a moment to see the freshly exec'd stand-in as a harness.
wait_for_agent() {  # <id>
  local i=0
  while [ "$i" -lt 100 ]; do
    [ -n "$(fm_backend_agent_pids tmux "$SESSION:fm-$1")" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  fail "the stand-in agent in window fm-$1 never classified as a harness process"
}

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

# --- a worker outside its worktree is reported with the relaunch command -------

new_task outside "$LAB/project" "$LAB/bin/pi" 900
wait_for_agent outside
out=$(run_cwd outside)
status=$?
[ "$status" -eq 0 ] || fail "the check must exit 0 even when it finds a misplaced worker (got $status)"
case "$out" in
  "WORKER_OUTSIDE_WORKTREE: task outside:"*) ;;
  *) fail "a worker running in the project clone was not reported: [$out]" ;;
esac
case "$out" in
  *"bin/fm-control.sh outside relaunch --note '"*) ;;
  *) fail "the report did not offer the exact relaunch command: [$out]" ;;
esac
case "$out" in
  *"$(cd "$LAB/project" && pwd -P)"*"$WT_REAL"*) ;;
  *) fail "the report did not name where the worker runs and its recorded worktree: [$out]" ;;
esac
pass "a worker whose process runs outside its recorded worktree is reported with the relaunch command"

# --- inside the worktree, or below it, is fine --------------------------------

new_task inside "$LAB/wt" "$LAB/bin/pi" 900
wait_for_agent inside
out=$(run_cwd inside)
[ -z "$out" ] || fail "a worker running in its worktree was reported: [$out]"
new_task below "$LAB/wt/sub" "$LAB/bin/pi" 900
wait_for_agent below
out=$(run_cwd below)
[ -z "$out" ] || fail "a worker running in a subdirectory of its worktree was reported: [$out]"
pass "a worker running in or below its recorded worktree is not reported"

# --- only a verified harness process counts -----------------------------------

new_task decoy "$LAB/project" "$LAB/bin/notaharness" 900
sleep 0.5
out=$(run_cwd decoy)
[ -z "$out" ] || fail "a foreground process that is not a harness was reported as a misplaced worker: [$out]"
pass "a foreground process that is not a verified harness is not reported"

# --- nothing to read is silence, never a false alarm --------------------------

out=$(run_cwd nosuchtask)
[ -z "$out" ] || fail "a task with no record was reported: [$out]"
printf 'kind=ship\nbackend=tmux\nwindow=%s:fm-gone\nworktree=%s\n' "$SESSION" "$LAB/wt" > "$STATE/gone.meta"
out=$(run_cwd gone)
[ -z "$out" ] || fail "a task whose endpoint is gone was reported: [$out]"
printf 'kind=secondmate\nbackend=tmux\nwindow=%s:fm-outside\nworktree=%s\n' "$SESSION" "$LAB/wt" > "$STATE/mate.meta"
out=$(run_cwd mate)
[ -z "$out" ] || fail "a secondmate was reported: [$out]"
out=$(FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$STATE" "$SCRIPT" 2>&1)
status=$?
[ "$status" -eq 2 ] || fail "a missing task id must be a usage error (got $status)"
pass "a missing record, a dead endpoint, a secondmate, and a usage error never read as a misplaced worker"

echo "# all fm-worker-cwd tests passed"
