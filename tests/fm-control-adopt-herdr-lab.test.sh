#!/usr/bin/env bash
# tests/fm-control-adopt-herdr-lab.test.sh - real-herdr proof of `fm-control.sh
# <id> adopt`, the evidence behind the fake in tests/fm-control-adopt.test.sh.
#
# The portable suite drives the verb against a stateful fake, so it can only
# confirm the Herdr behavior its fake encodes. This one runs the real binary in an
# isolated lab session and checks the three facts the verb rests on:
#   - `pane list` reports the session reference Herdr bound to a pane, and it is
#     the value a plain session registered (the proof that a live pane holds a
#     named session);
#   - a pane that was closed reads gone while a NEW pane in the same workspace
#     holds the live agent, and adopt moves the record without creating, closing
#     or typing into anything;
#   - the adopted pane and its tab carry the worker label, fm-who calls the
#     worker label and the session name one target, and the doorbell typed into
#     the real pane names the task's inbox.
#
# No real harness is launched. A symlink named `codex` over the long-running
# stand-in is the same process identity the adapter proves through `pane
# process-info`, and `pane report-agent` is the registry the adapter reads, so the
# agent and its session id are registered the way Herdr's own integration does
# (source herdr:codex), over a real agent-named process.
#
# Always runs on a private, named, throwaway lab session, never the default one
# (tests/herdr-test-safety.sh). Skips cleanly when herdr or jq is missing.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v herdr >/dev/null 2>&1 || { echo "skip: herdr not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane

STANDIN_DIR=$(fm_test_tmproot fm-control-adopt-standin) || fail "could not create the stand-in directory"
STANDIN_BIN=$(fm_agent_standin "$STANDIN_DIR") || {
  echo "skip: no long-running stand-in binary survives a rename (multicall coreutils, no C compiler)"
  exit 0
}

SESSION="fm-lab-adopt-$$"
export HERDR_SESSION="$SESSION"
SCRATCH=
LAB_PREPARED=0
cleanup_all() {
  local status=$? cleanup_status=0
  trap - EXIT
  if [ -n "$SCRATCH" ]; then
    fm_test_remove_tree "$SCRATCH" || {
      echo "not ok - could not remove the adopt lab scratch tree: $SCRATCH" >&2
      cleanup_status=1
    }
  fi
  if [ "$LAB_PREPARED" = 1 ]; then
    herdr_safe_stop_and_delete "$SESSION" || {
      echo "not ok - could not tear down the adopt lab session: $SESSION" >&2
      cleanup_status=1
    }
  fi
  fm_test_cleanup
  [ "$cleanup_status" = 0 ] || status=1
  exit "$status"
}
trap cleanup_all EXIT
# The helper owns the isolation contract: a named non-default session, the
# default-session tripwire recorded before the server starts, and a guarded
# teardown. Provisioning starts the lab server, so no call here can reach the
# captain's running session.
fm_herdr_lab_provision "$SESSION" || fail "could not provision an isolated Herdr lab session"
LAB_PREPARED=1

HERDR_VERSION=$(herdr --version 2>&1 | head -1)
HERDR_VERSION=${HERDR_VERSION#herdr }
version_fail() {  # <message>
  fail "$1 [herdr $HERDR_VERSION]"
}

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fm-control-adopt-lab.XXXXXX")
SCRATCH=$(cd "$SCRATCH" && pwd)
# fm-who and fm-ask resolve the home they run in from the working directory first,
# and this checkout may sit inside a firstmate home.
cd "$SCRATCH" || fail "could not enter the scratch tree"
HOME_DIR="$SCRATCH/home"
REGISTRY="$SCRATCH/registry"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data/lane" "$HOME_DIR/config" "$REGISTRY"
printf '# brief\n' > "$HOME_DIR/data/lane/brief.md"
PROJ="$SCRATCH/proj"
WT="$SCRATCH/wt"
fm_git_worktree "$PROJ" "$WT" lane

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
fm_backend_source herdr || fail "fm_backend_source herdr failed"
# No pipeline run exists for this task, and a stub keeps a host's own
# no-mistakes out of the crew-state read.
mkdir -p "$SCRATCH/fakebin"
printf '#!/usr/bin/env bash\nexit 1\n' > "$SCRATCH/fakebin/no-mistakes"
chmod +x "$SCRATCH/fakebin/no-mistakes"

# The task's original endpoint, created the way a spawn creates it; it is closed
# below, once the session has a new pane: the captain's session moved out of it.
CONTAINER_RAW=$(fm_backend_herdr_container_ensure "$WT") || fail "container_ensure failed"
CONTAINER=${CONTAINER_RAW%%$'\t'*}
SEEDED_TAB_ID=${CONTAINER_RAW#*$'\t'}
WORKSPACE_ID=${CONTAINER#*:}
read -r OLD_TAB OLD_PANE <<EOF
$(fm_backend_herdr_create_task "$CONTAINER" fm-lane "$WT" "$SEEDED_TAB_ID")
EOF
[ -n "$OLD_TAB" ] && [ -n "$OLD_PANE" ] || fail "create_task did not return tab/pane ids"
{
  echo "window=$SESSION:$OLD_PANE"
  echo "endpoint_task_id=lane"
  echo "worktree=$WT"
  echo "project=$PROJ"
  echo "harness=codex"
  echo "kind=ship"
  echo "mode=local-only"
  echo "yolo=off"
  echo "model=default"
  echo "effort=default"
  echo "backend=herdr"
  echo "herdr_session=$SESSION"
  echo "herdr_workspace_id=$WORKSPACE_ID"
  echo "herdr_tab_id=$OLD_TAB"
  echo "herdr_pane_id=$OLD_PANE"
} > "$HOME_DIR/state/lane.meta"
# A bystander pane with no agent, so the workspace survives the old pane closing
# and a refusal has a real agent-free pane to name.
BYSTANDER_OUT=$(herdr tab create --workspace "$WORKSPACE_ID" --cwd "$SCRATCH" --label bystander --no-focus --session "$SESSION") \
  || fail "could not create the bystander tab"
BYSTANDER_PANE=$(printf '%s' "$BYSTANDER_OUT" | jq -r '.result.root_pane.pane_id')

# The session the captain restarted: a NEW tab named like the session, running an
# agent-named process in the task's worktree, registered with a session id.
SID=7c1f0a52-3d4e-4b6a-9f10-2c8e5d7a9b31
NEW_OUT=$(herdr tab create --workspace "$WORKSPACE_ID" --cwd "$WT" --label bc-39-design --no-focus --session "$SESSION") \
  || fail "could not create the moved session's tab"
NEW_TAB=$(printf '%s' "$NEW_OUT" | jq -r '.result.tab.tab_id')
NEW_PANE=$(printf '%s' "$NEW_OUT" | jq -r '.result.root_pane.pane_id')
[ -n "$NEW_TAB" ] && [ -n "$NEW_PANE" ] || fail "could not read the moved session's tab and pane ids"
# Closing a workspace's last tab removes the workspace, so the original pane is
# closed only now that the bystander and the new tab keep it alive.
fm_backend_herdr_kill "$SESSION:$OLD_PANE" || fail "could not close the task's original pane"
AGENT_BIN="$SCRATCH/agentbin"
mkdir -p "$AGENT_BIN"
ln -s "$STANDIN_BIN" "$AGENT_BIN/codex"
printf -v AGENT_Q '%q' "$AGENT_BIN/codex"
# The clear leaves the screen blank, so the stand-in's pane shows no pending line
# for the composer classifier to read as someone's half-typed input.
fm_backend_herdr_send_text_line "$SESSION:$NEW_PANE" "clear; $AGENT_Q 900" || fail "could not start the agent-named process in the new pane"
for _ in $(seq 1 50); do
  [ "$(fm_backend_herdr_pane_process_state "$SESSION" "$NEW_PANE")" != agent ] || break
  sleep 0.1
done
[ "$(fm_backend_herdr_pane_process_state "$SESSION" "$NEW_PANE")" = agent ] \
  || version_fail "a real agent-named foreground process does not read 'agent' through pane process-info"
herdr pane report-agent "$NEW_PANE" --source fm-adopt-lab --agent codex --state idle --session "$SESSION" >/dev/null 2>&1 \
  || fail "could not register the agent on the new pane"
herdr pane report-agent "$NEW_PANE" --source herdr:codex --agent codex --state idle --agent-session-id "$SID" --session "$SESSION" >/dev/null 2>&1 \
  || fail "could not bind the session id to the new pane"
HELD=$(herdr pane list --session "$SESSION" | jq -r --arg p "$NEW_PANE" '.result.panes[] | select(.pane_id == $p) | .agent_session.value // empty')
[ "$HELD" = "$SID" ] \
  || version_fail "pane list does not report the session reference bound to the pane (got '${HELD:-nothing}'), so a registered session cannot be matched to its pane"
pass "real herdr $HERDR_VERSION: pane list reports the session id bound to a pane"

{
  echo "schema=fm-session.v1"
  echo "name=bc-39-design"
  echo "name_source=explicit"
  echo "harness=codex"
  echo "session_id=$SID"
  echo "pid=$$"
  echo "cwd=$WT"
  echo "registered_at=2026-11-16T00:00:00Z"
} > "$REGISTRY/bc-39-design.meta"

run_in_lab() {  # <cmd...>
  (
    cd "$SCRATCH" || exit 1
    env PATH="$SCRATCH/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_MAIN_HOME="$HOME_DIR" FM_SESSIONS_DIR="$REGISTRY" \
      HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 "$@" 2>&1
  )
}
meta_field() {  # <key>
  grep "^$1=" "$HOME_DIR/state/lane.meta" | tail -1 | cut -d= -f2-
}
pane_count() {
  herdr pane list --session "$SESSION" | jq '.result.panes | length'
}

# --- before: the recorded pane is gone, the session is live elsewhere ---------

[ "$(fm_backend_agent_state herdr "$SESSION:$OLD_PANE")" = missing ] \
  || version_fail "the closed original pane does not read missing"
OUT=$(run_in_lab "$ROOT/bin/fm-crew-state.sh" lane)
case "$OUT" in
  *"backend target gone: $SESSION:$OLD_PANE"*) : ;;
  *) fail "fm-crew-state should report the closed pane gone: $OUT" ;;
esac
case "$OUT" in
  *"registered session bc-39-design is live in pane $NEW_PANE"*"fm-control.sh lane adopt --session bc-39-design"*) : ;;
  *) fail "fm-crew-state should name the moved session and the adopt verb: $OUT" ;;
esac
# The hazard adopt exists for: the proof that licenses a relaunch passes, because
# the recorded pane IS gone, while an agent already runs in this worktree.
case "$(fm_control_endpoint_absence_verdict herdr "$SESSION:$OLD_PANE" "$HOME_DIR/state/lane.meta")" in
  gone*) : ;;
  *) version_fail "the relaunch absence proof does not read the closed pane as gone" ;;
esac
pass "real herdr: a closed pane reads gone and fm-crew-state names the live session in the new pane"

# --- refusals leave everything as it was ------------------------------------

BEFORE_META=$(cat "$HOME_DIR/state/lane.meta")
BEFORE_PANES=$(pane_count)
if OUT=$(run_in_lab "$ROOT/bin/fm-control.sh" lane adopt --pane "$BYSTANDER_PANE"); then
  fail "adopt should refuse a pane with no agent: $OUT"
fi
case "$OUT" in
  *"does not hold a live agent"*) : ;;
  *) fail "the refusal for an agent-free pane should say so: $OUT" ;;
esac
if OUT=$(run_in_lab "$ROOT/bin/fm-control.sh" lane adopt --session bc-39-design --pane "$BYSTANDER_PANE"); then
  fail "adopt should refuse a pane that does not hold the named session: $OUT"
fi
case "$OUT" in
  *"does not hold the registered session"*) : ;;
  *) fail "the refusal for the wrong pane should say so: $OUT" ;;
esac
[ "$BEFORE_META" = "$(cat "$HOME_DIR/state/lane.meta")" ] || fail "a refusal changed the record"
[ "$BEFORE_PANES" = "$(pane_count)" ] || fail "a refusal changed the pane count"
pass "real herdr: adopt refuses a pane with no agent and a pane that does not hold the named session, changing nothing"

# --- adopt ------------------------------------------------------------------

OUT=$(run_in_lab "$ROOT/bin/fm-control.sh" lane adopt --session bc-39-design) || fail "adopt should succeed: $OUT"
case "$OUT" in
  "adopted lane "*"endpoint=$SESSION:$NEW_PANE"*) : ;;
  *) fail "adopt should report the new endpoint: $OUT" ;;
esac
[ "$(meta_field window)" = "$SESSION:$NEW_PANE" ] || fail "window does not name the live pane"
[ "$(meta_field herdr_pane_id)" = "$NEW_PANE" ] || fail "herdr_pane_id does not name the live pane"
[ "$(meta_field herdr_tab_id)" = "$NEW_TAB" ] || fail "herdr_tab_id does not name the live pane's tab"
[ "$(meta_field herdr_workspace_id)" = "$WORKSPACE_ID" ] || fail "herdr_workspace_id changed"
[ "$(meta_field adopted_session_id)" = "$SID" ] || fail "the record does not name the session id it proved"
[ -f "$HOME_DIR/state/lane.control-adopt.meta-prior" ] || fail "no backup of the prior record"
[ "$BEFORE_META" = "$(cat "$HOME_DIR/state/lane.control-adopt.meta-prior")" ] || fail "the backup is not the record as it was"
[ "$(herdr pane get "$NEW_PANE" --session "$SESSION" | jq -r '.result.pane.label')" = fm-lane ] \
  || fail "the real pane does not carry the worker label"
[ "$(fm_backend_herdr_tab_label "$SESSION" "$WORKSPACE_ID" "$NEW_TAB")" = fm-lane ] \
  || fail "the real tab does not carry the worker label"
[ "$BEFORE_PANES" = "$(pane_count)" ] || fail "adopt created or closed a pane"
[ "$(fm_backend_agent_state herdr "$SESSION:$NEW_PANE")" = alive ] || fail "the adopted endpoint does not read alive"
OUT=$(run_in_lab "$ROOT/bin/fm-crew-state.sh" lane)
case "$OUT" in
  *"backend target gone"*) fail "an adopted task still reads gone: $OUT" ;;
esac
OUT=$(run_in_lab "$ROOT/bin/fm-control.sh" lane adopt --session bc-39-design) || fail "a repeat adopt should succeed: $OUT"
case "$OUT" in
  "already-adopted lane "*) : ;;
  *) fail "a repeat adopt should report already-adopted: $OUT" ;;
esac
pass "real herdr: adopt moves the record, labels the real pane and tab, keeps a backup, and creates or closes nothing"

# --- the names: one target -------------------------------------------------

# The captain names the tab like the session again. The worker label, the tab
# label and the session name now all collide.
herdr tab rename "$NEW_TAB" bc-39-design --session "$SESSION" >/dev/null || fail "could not rename the tab"
WHO_OUT=$(cd "$SCRATCH" && env FM_MAIN_HOME="$HOME_DIR" FM_SESSIONS_DIR="$REGISTRY" HERDR_SESSION="$SESSION" \
  "$ROOT/bin/fm-who.sh" --json bc-39-design 2>/dev/null | sed -n '1p') \
  || fail "fm-who should resolve the shared name"
[ "$(printf '%s' "$WHO_OUT" | jq -r '.kind')" = child ] || fail "the shared name is not one task: $WHO_OUT"
[ "$(printf '%s' "$WHO_OUT" | jq -r '.task_id')" = lane ] || fail "the shared name does not resolve to the task: $WHO_OUT"
[ "$(printf '%s' "$WHO_OUT" | jq -r '.can_receive')" = true ] \
  || fail "fm-who does not report the adopted agent as able to receive: $WHO_OUT (agent state: $(fm_backend_agent_state herdr "$SESSION:$NEW_PANE"))"
WHO_OUT=$(cd "$SCRATCH" && env FM_MAIN_HOME="$HOME_DIR" FM_SESSIONS_DIR="$REGISTRY" HERDR_SESSION="$SESSION" \
  "$ROOT/bin/fm-who.sh" --json fm-lane 2>/dev/null | sed -n '1p') \
  || fail "fm-who should resolve the worker label"
[ "$(printf '%s' "$WHO_OUT" | jq -r '.task_id')" = lane ] || fail "the worker label does not resolve to the task: $WHO_OUT"
# fm-ask by the shared name used to be refused as ambiguous; it now reaches the
# adopted worker's inbox and rings it.
ASK_OUT=$(cd "$SCRATCH" && env PATH="$SCRATCH/fakebin:$PATH" FM_MAIN_HOME="$HOME_DIR" FM_SESSIONS_DIR="$REGISTRY" \
  HERDR_SESSION="$SESSION" "$ROOT/bin/fm-ask.sh" bc-39-design --json -- "status please" 2>/dev/null | sed -n '1p') \
  || fail "fm-ask by the shared name should not be refused"
[ "$(printf '%s' "$ASK_OUT" | jq -r '.ring_status')" = typed ] || fail "fm-ask by the shared name did not ring the worker: $ASK_OUT"
[ "$(printf '%s' "$ASK_OUT" | jq -r '.target.kind')" = child ] || fail "fm-ask by the shared name did not reach the task: $ASK_OUT"
herdr tab rename "$NEW_TAB" fm-lane --session "$SESSION" >/dev/null || fail "could not put the tab label back"
pass "real herdr: a worker label and a session name that point at one pane resolve to one target, and fm-ask reaches it"

# --- the doorbell ------------------------------------------------------------

OUT=$(run_in_lab "$ROOT/bin/fm-send.sh" fm-lane "please read this")
case "$OUT" in
  *"ring=reached"*) : ;;
  *) fail "the doorbell to the adopted pane should reach it: $OUT" ;;
esac
SCREEN=$(herdr pane read "$NEW_PANE" --source visible --session "$SESSION" | tr -d '[:space:]')
case "$SCREEN" in
  *"$(printf '%s' "$HOME_DIR/state/lane.inbox" | tr -d '[:space:]')'/*.msg"*) : ;;
  *) fail "the line typed into the real pane does not name the task's inbox: $SCREEN" ;;
esac
pass "real herdr: the doorbell typed into the adopted pane names the task's inbox directory"

# A ring to an agent that is gone says why.
AGENT_PID=$(herdr pane process-info --pane "$NEW_PANE" --session "$SESSION" | jq -r '.result.process_info.foreground_processes[0].pid // empty')
[ -n "$AGENT_PID" ] || fail "could not read the agent-named process pid"
kill "$AGENT_PID" 2>/dev/null || fail "could not stop the agent-named process"
for _ in $(seq 1 50); do
  [ "$(fm_backend_agent_state herdr "$SESSION:$NEW_PANE")" != dead ] || break
  sleep 0.1
done
[ "$(fm_backend_agent_state herdr "$SESSION:$NEW_PANE")" = dead ] \
  || version_fail "a stopped agent-named process does not read dead through the real adapter"
OUT=$(run_in_lab "$ROOT/bin/fm-send.sh" fm-lane "is anyone there")
case "$OUT" in
  *"ring=agent-exited"*"ring-reason=no agent is running at $SESSION:$NEW_PANE"*) : ;;
  *) fail "a ring to a stopped agent should say why: $OUT" ;;
esac
pass "real herdr: a doorbell to an agent that is gone reports why it was not typed"
