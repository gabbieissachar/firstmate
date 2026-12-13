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
mkdir -p "$LAB/user-home" "$LAB/claude-root/sessions" "$LAB/shim" "$LAB/bin" "$LAB/project" "$LAB/wt/sub" "$LAB/home/state" "$LAB/home/data" "$LAB/home/config"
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
ln -s "$STANDIN_BIN" "$LAB/bin/claude"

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
  FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$LAB/home/config" \
    HOME="$LAB/user-home" CLAUDE_CONFIG_DIR="$LAB/claude-root" "$SCRIPT" "$1" 2>&1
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

# --- a Claude worker: the resume command, and a missing task setup -------------

# new_claude_task <id> <cwd> <env: with|without> <flag: flag|noflag>: a window
# running a stand-in named claude whose command line does or does not carry the
# bypass permission flag and whose environment does or does not hold FM_TASK_ID,
# on a record that says harness=claude.
new_claude_task() {
  local id=$1 cwd=$2 envmode=$3 flagmode=$4 argv0='claude'
  [ "$flagmode" != flag ] || argv0='claude --dangerously-skip-permissions'
  local -a envcmd=(env -u FM_TASK_ID)
  [ "$envmode" != with ] || envcmd=(env FM_TASK_ID="$id")
  # The single-quoted script expands in the shell that runs it, not here.
  # shellcheck disable=SC2016
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "fm-$id" -c "$cwd" -- \
    "${envcmd[@]}" bash -c 'exec -a "$1" "$0" 900' "$LAB/bin/claude" "$argv0" \
    || fail "could not create window fm-$id"
  printf 'kind=ship\nbackend=tmux\nwindow=%s:fm-%s\nworktree=%s\nproject=%s\nharness=claude\n' \
    "$SESSION" "$id" "$LAB/wt" "$LAB/project" > "$STATE/$id.meta"
  wait_for_agent "$id"
}

new_claude_task claude-out "$LAB/project" with flag
out=$(run_cwd claude-out)
case "$out" in
  "WORKER_OUTSIDE_WORKTREE: task claude-out:"*"bin/fm-control.sh claude-out relaunch --resume "*) ;;
  *) fail "a Claude worker outside its worktree was not offered the resume relaunch: [$out]" ;;
esac
case "$out" in
  *"[eligible=no: "*) ;;
  *) fail "the report did not carry an eligibility verdict: [$out]" ;;
esac
pass "a Claude worker outside its worktree is offered the resume relaunch with an eligibility verdict"

new_claude_task claude-bare "$LAB/wt" without flag
out=$(run_cwd claude-bare)
case "$out" in
  "WORKER_MISSING_SETUP: task claude-bare:"*"FM_TASK_ID is absent from its environment and from its worktree's per-task settings"*"bin/fm-control.sh claude-bare relaunch --resume "*) ;;
  *) fail "a Claude worker in its worktree with no task environment was not reported: [$out]" ;;
esac
case "$out" in
  *"no permission flag"*) fail "a worker carrying its permission flag was reported for it: [$out]" ;;
esac
pass "a Claude worker in its worktree with no task environment is reported with the resume relaunch"

# The settings file a worker's worktree carries gives a plain resume the same
# variables, so a process whose own environment lacks the name is still set up.
mkdir -p "$LAB/wt/.claude"
printf '{"env":{"FM_TASK_ID":"claude-bare"}}\n' > "$LAB/wt/.claude/settings.local.json"
out=$(run_cwd claude-bare)
[ -z "$out" ] || fail "a worker whose worktree settings carry its task id was reported: [$out]"
pass "a Claude worker whose per-task settings carry its task id is not reported"
printf '{"env":{"FM_TASK_ID":"someone-else"}}\n' > "$LAB/wt/.claude/settings.local.json"
out=$(run_cwd claude-bare)
case "$out" in
  "WORKER_MISSING_SETUP: task claude-bare:"*) ;;
  *) fail "a settings file naming another task counted as this task's setup: [$out]" ;;
esac
pass "a per-task settings file naming another task is not this worker's setup"
printf '{}\n' > "$LAB/wt/.claude/settings.local.json"

new_claude_task claude-env "$LAB/wt" with flag
out=$(run_cwd claude-env)
[ -z "$out" ] || fail "a Claude worker with its task environment and permission flag was reported: [$out]"
pass "a Claude worker with its task environment and permission flag is not reported"

new_claude_task claude-noflag "$LAB/wt" with noflag
out=$(run_cwd claude-noflag)
case "$out" in
  "WORKER_MISSING_SETUP: task claude-noflag:"*"carries no permission flag while this home's config says bypass"*) ;;
  *) fail "a bypass home's worker with no permission flag was not reported: [$out]" ;;
esac
printf 'auto\n' > "$LAB/home/config/claude-permission-mode"
out=$(run_cwd claude-noflag)
[ -z "$out" ] || fail "an auto-mode home's flagless worker was reported: [$out]"
printf 'bypass\n' > "$LAB/home/config/claude-permission-mode"
pass "a missing permission flag is reported only where the home's mode is bypass"

# Eligibility: nothing here may call a worker eligible without its own proof.
agent_pid=$(fm_backend_agent_pids tmux "$SESSION:fm-claude-noflag" | head -n 1)
printf '{"pid":%s,"sessionId":"3f9a1c52-7d44-4e0b-9a6e-2b8d51c0aa17","status":"busy"}\n' "$agent_pid" > "$LAB/claude-root/sessions/$agent_pid.json"
out=$(run_cwd claude-noflag)
case "$out" in
  *"[eligible=no: "*"its own session record reads 'busy', not idle"*) ;;
  *) fail "a busy worker was not held back from automatic relaunch: [$out]" ;;
esac
printf '{"pid":%s,"sessionId":"3f9a1c52-7d44-4e0b-9a6e-2b8d51c0aa17","status":"idle"}\n' "$agent_pid" > "$LAB/claude-root/sessions/$agent_pid.json"
touch "$STATE/claude-noflag.captain-typed"
out=$(run_cwd claude-noflag)
case "$out" in
  *"the captain drives it or typed to it within the last day"*) ;;
  *) fail "a worker the captain typed to was not held back from automatic relaunch: [$out]" ;;
esac
pass "a busy worker and a worker the captain typed to are listed, never offered for automatic relaunch"

new_task notclaude-note "$LAB/project" "$LAB/bin/pi" 900
wait_for_agent notclaude-note
out=$(run_cwd notclaude-note)
case "$out" in
  *"[eligible=no: a fresh relaunch needs a written note]"*) ;;
  *) fail "a non-Claude worker's fresh relaunch was not held back for its note: [$out]" ;;
esac
pass "a non-Claude worker keeps the fresh relaunch and is never offered for automatic relaunch"

echo "# all fm-worker-cwd tests passed"
