#!/usr/bin/env bash
# fm-control.sh adopt: take a task over to the live pane its agent moved to.
#
# The shape pinned here: the captain restarts a worker's session by hand, so it
# runs in a NEW Herdr pane and registers itself as a plain session, while
# state/<id>.meta still names the pane that closed. Before this verb:
#   - fm-crew-state said only "backend target gone", and nothing told a pane
#     closed for good from one the agent moved out of;
#   - `relaunch` would have started a second agent beside the live one, and
#     nothing adopted the live pane;
#   - fm-who called the worker label and the session name two targets, so
#     fm-ask refused both;
#   - the doorbell said to read "$FM_TASK_INBOX", which a session fm-spawn did
#     not launch does not have, and a failed ring gave no reason.
# Every case runs against a stateful fake `herdr` (a TSV of panes behind the CLI
# surface the adapter reads), never a real session; the real-binary proof lives in
# docs/verification/runtime-backends.md and tests/fm-control-adopt-herdr-lab.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }

CONTROL="$ROOT/bin/fm-control.sh"
CREW_STATE="$ROOT/bin/fm-crew-state.sh"
WHO="$ROOT/bin/fm-who.sh"
ASK="$ROOT/bin/fm-ask.sh"
SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-adopt)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap fm_test_cleanup EXIT
# fm-who and fm-ask resolve the home they run in from the working directory
# before any environment variable (a secondmate-parent marker in an ancestor
# wins), and this checkout lives inside a firstmate home, so every case runs from
# a directory of its own.
cd "$TMP_ROOT" || exit 1

SID=50d562c7-6559-4811-b821-0e0f3ed267ad

# The fake herdr. $FM_FAKE_DIR/panes.tsv holds one pane per line, tab separated:
#   pane tab workspace agent status agent_session pane_label cwd tab_label
# Control files: server-stopped (every call but status fails), rename-fails,
# send-text-fails, screen (what `pane read` prints). Every call is logged.
make_herdr_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
printf '%s\n' "$*" >> "$D/herdr-log"
# The real client locates its session socket under $HOME, so a caller that has
# changed HOME (fm-who once overwrote it with a record's firstmate home) gets the
# error below and no answer.
if [ -n "${FM_FAKE_EXPECT_HOME:-}" ] && [ "${HOME:-}" != "$FM_FAKE_EXPECT_HOME" ]; then
  echo 'Error: Custom { kind: InvalidInput, error: "local socket name length exceeds capacity of sun_path of sockaddr_un" }' >&2
  exit 1
fi
args=()
while [ $# -gt 0 ]; do
  case "$1" in --session) shift 2 ;; *) args+=("$1"); shift ;; esac
done
set -- "${args[@]}"
if [ "${1:-}" = status ] && [ "${2:-}" = --json ]; then
  if [ -f "$D/server-stopped" ]; then
    printf '{"client":{"version":"0.9.5","protocol":22},"server":{"running":false}}\n'
  else
    printf '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}\n'
  fi
  exit 0
fi
if [ -f "$D/server-stopped" ]; then
  echo 'error: could not connect to the herdr server' >&2
  exit 1
fi
rows=$D/panes.tsv
PANE_FILTER='def pane: {pane_id:.[0], tab_id:.[1], workspace_id:.[2], cwd:.[7], foreground_cwd:.[7],
    agent_status:(if .[3] != "" then .[4] else "unknown" end)}
  + (if .[3] != "" then {agent:.[3]} else {} end)
  + (if .[5] != "" then {agent_session:{agent:.[3], kind:"id", source:"herdr:claude", value:.[5]}} else {} end)
  + (if .[6] != "" then {label:.[6]} else {} end);'
row_for() {  # <pane-id>
  awk -F'\t' -v p="$1" '$1 == p { print; exit }' "$rows"
}
case "${1:-} ${2:-}" in
  'pane list')
    jq -R -n "$PANE_FILTER"' [inputs | select(length > 0) | split("\t") | pane] | {id:"cli:pane:list", result:{panes:., type:"pane_list"}}' < "$rows"
    exit 0 ;;
  'pane get')
    row=$(row_for "${3:-}")
    if [ -z "$row" ]; then
      printf '{"error":{"code":"pane_not_found","message":"no such pane"}}\n'
      exit 1
    fi
    printf '%s\n' "$row" | jq -R "$PANE_FILTER"' split("\t") | {result:{pane:pane, type:"pane_info"}}'
    exit 0 ;;
  'agent get')
    row=$(row_for "${3:-}")
    agent=$(printf '%s' "$row" | awk -F'\t' '{ print $4 }')
    if [ -z "$agent" ]; then
      printf '{"error":{"code":"agent_not_found","message":"no agent"}}\n'
      exit 1
    fi
    printf '%s\n' "$row" | jq -R "$PANE_FILTER"' split("\t") | {result:{agent:pane, type:"agent_info"}}'
    exit 0 ;;
  'pane process-info')
    pane=""
    for ((i = 1; i <= $#; i++)); do
      if [ "${!i}" = --pane ]; then j=$((i + 1)); pane=${!j}; fi
    done
    row=$(row_for "$pane")
    agent=$(printf '%s' "$row" | awk -F'\t' '{ print $4 }')
    if [ -n "$agent" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[{"pid":424242,"name":"%s","argv0":"%s"}]}}}\n' "$pane" "$PPID" "$agent" "$agent"
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[]}}}\n' "$pane" "$PPID"
    fi
    exit 0 ;;
  'tab list')
    jq -R -n '[inputs | select(length > 0) | split("\t") | {tab_id:.[1], workspace_id:.[2], label:.[8]}] | unique_by(.tab_id) | {id:"cli:tab:list", result:{tabs:., type:"tab_list"}}' < "$rows"
    exit 0 ;;
  'pane rename')
    [ ! -f "$D/rename-fails" ] || { echo 'error: rename refused' >&2; exit 1; }
    label=${4:-}
    [ "$label" != --clear ] || label=
    awk -F'\t' -v OFS='\t' -v p="${3:-}" -v l="$label" '$1 == p { $7 = l } { print }' "$rows" > "$rows.new" && mv "$rows.new" "$rows"
    printf '{"result":{"type":"pane_info"}}\n'
    exit 0 ;;
  'tab rename')
    [ ! -f "$D/rename-fails" ] || { echo 'error: rename refused' >&2; exit 1; }
    awk -F'\t' -v OFS='\t' -v t="${3:-}" -v l="${4:-}" '$2 == t { $9 = l } { print }' "$rows" > "$rows.new" && mv "$rows.new" "$rows"
    printf '{"result":{"type":"tab_info"}}\n'
    exit 0 ;;
  'pane read')
    [ -f "$D/screen" ] || exit 1
    cat "$D/screen"
    exit 0 ;;
  'pane send-text')
    if [ -f "$D/send-text-fails" ]; then
      echo 'error: socket write failed' >&2
      exit 1
    fi
    printf '%s\n' "${4:-}" >> "$D/typed"
    exit 0 ;;
  'pane send-keys')
    # An Enter starts the agent's turn, which is how a submitted doorbell shows.
    printf '%s\n' "${4:-}" >> "$D/keys"
    awk -F'\t' -v OFS='\t' -v p="${3:-}" '$1 == p && $4 != "" { $5 = "working" } { print }' "$rows" > "$rows.new" && mv "$rows.new" "$rows"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
  # No pipeline run exists for these tasks, and a stub keeps a host's own
  # no-mistakes out of the crew-state read.
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fb/no-mistakes"
}

add_pane() {  # <case-dir> <pane> <tab> <ws> <agent> <status> <session> <pane-label> <cwd> <tab-label>
  local dir=$1
  shift
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$dir/fake/panes.tsv"
}

close_pane() {  # <case-dir> <pane>
  awk -F'\t' -v p="$2" '$1 != p' "$1/fake/panes.tsv" > "$1/fake/panes.new"
  mv "$1/fake/panes.new" "$1/fake/panes.tsv"
}

pane_field() {  # <case-dir> <pane> <1-based-column>
  awk -F'\t' -v p="$2" -v c="$3" '$1 == p { print $c; exit }' "$1/fake/panes.tsv"
}

register_session() {  # <case-dir> <name> <session-id> [cwd]
  local dir=$1 name=$2 sid=$3 cwd=${4:-$1/wt}
  mkdir -p "$dir/registry"
  {
    echo "schema=fm-session.v1"
    echo "name=$name"
    echo "name_source=explicit"
    echo "harness=claude"
    echo "session_id=$sid"
    echo "pid=$$"
    echo "cwd=$cwd"
    echo "registered_at=2026-11-16T00:00:00Z"
  } > "$dir/registry/$name.meta"
}

CASE_SEQ=0
CASE=
# new_case [harness] [kind]: a herdr task whose recorded pane (w1:p7) has closed,
# a bystander pane, and a live agent in a NEW pane (w1:p9) whose Herdr
# registration holds the session id the plain session registered as bc-39-design.
new_case() {
  local harness=${1:-claude} kind=${2:-ship} dir id=lane
  CASE_SEQ=$((CASE_SEQ + 1))
  dir="$TMP_ROOT/case-$CASE_SEQ"
  CASE=$dir
  mkdir -p "$dir/home/state" "$dir/home/data/$id" "$dir/home/config" "$dir/fake" "$dir/user-home"
  make_herdr_stub "$dir"
  fm_git_worktree "$dir/proj" "$dir/wt" "task-$id"
  printf '# brief\n' > "$dir/home/data/$id/brief.md"
  {
    echo "window=fmlab:w1:p7"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/wt"
    echo "project=$dir/proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=local-only"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "backend=herdr"
    echo "herdr_session=fmlab"
    echo "herdr_workspace_id=w1"
    echo "herdr_tab_id=w1:t7"
    echo "herdr_pane_id=w1:p7"
  } > "$dir/home/state/$id.meta"
  : > "$dir/fake/panes.tsv"
  : > "$dir/fake/herdr-log"
  add_pane "$dir" w1:p1 w1:t1 w1 '' unknown '' '' /tmp 1
  add_pane "$dir" w1:p9 w1:t9 w1 "$harness" idle "$SID" '' "$dir/wt" bc-39-design
  register_session "$dir" bc-39-design "$SID"
}

# Every herdr call is logged; none of these may ever appear for an adopt.
forbidden_calls() {  # <case-dir>
  grep -E '^(tab create|tab close|pane close|pane run|pane split|pane send-text|pane send-keys|agent start|agent prompt|server|workspace create|workspace close)' "$1/fake/herdr-log" || true
}

# Run a command as the operator of case <case-dir>: its fake herdr first on PATH,
# its home, registry and throwaway HOME, and its own directory as the cwd.
run_in_case() {  # <case-dir> <cmd...>
  local dir=$1
  shift
  (
    cd "$dir" || exit 1
    env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u HERDR_TAB_ID \
      -u HERDR_WORKSPACE_ID -u FM_HOME -u FM_MAIN_HOME -u FM_STATE_OVERRIDE -u CLAUDE_CODE_SESSION_ID \
      PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_MAIN_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      FM_SESSIONS_DIR="$dir/registry" HOME="$dir/user-home" FM_FAKE_EXPECT_HOME="$dir/user-home" \
      FM_SPAWN_NO_GUARD=1 FM_TASK_INBOX_LOCK_WAIT_SECS=2 "$@"
  )
}

# The same with stderr folded into the output, for assertions on what an
# operator reads.
run_merged() {  # <case-dir> <cmd...>
  run_in_case "$@" 2>&1
}

control() {  # <case-dir> <args...>
  local dir=$1
  shift
  run_merged "$dir" "$CONTROL" "$@"
}

meta_field() {  # <case-dir> <key> [id]
  grep "^$2=" "$1/home/state/${3:-lane}.meta" | tail -1 | cut -d= -f2-
}

# expect_refusal <case-dir> <fragment> <control-args...>: the verb exits nonzero,
# says why, and leaves the record and every label exactly as it found them.
expect_refusal() {
  local dir=$1 fragment=$2 before_meta before_panes out rc=0
  shift 2
  before_meta=$(cat "$dir/home/state/lane.meta")
  before_panes=$(cat "$dir/fake/panes.tsv")
  out=$(control "$dir" lane adopt "$@") || rc=$?
  [ "$rc" -ne 0 ] || fail "adopt should have refused ($fragment): $out"
  assert_contains "$out" "$fragment" "the refusal names its reason"
  assert_equals "$before_meta" "$(cat "$dir/home/state/lane.meta")" "a refusal ($fragment) leaves the record untouched"
  assert_equals "$before_panes" "$(cat "$dir/fake/panes.tsv")" "a refusal ($fragment) leaves the pane and tab labels untouched"
  assert_equals "" "$(forbidden_calls "$dir")" "a refusal ($fragment) starts or stops nothing"
  assert_absent "$dir/home/state/lane.control-adopt.meta-prior" "a refusal ($fragment) writes no backup"
}

test_adopt_session_points_the_record_at_the_live_pane() {
  local dir out before after key
  new_case
  dir=$CASE
  before=$(cat "$dir/home/state/lane.meta")
  out=$(control "$dir" lane adopt --session bc-39-design) || fail "adopt --session should succeed: $out"
  assert_contains "$out" "adopted lane" "adopt reports the task"
  assert_contains "$out" "endpoint=fmlab:w1:p9" "adopt reports the new endpoint"
  assert_contains "$out" "from=fmlab:w1:p7" "adopt reports the old endpoint"
  assert_contains "$out" "session=bc-39-design" "adopt reports the session it matched"
  assert_equals "fmlab:w1:p9" "$(meta_field "$dir" window)" "window names the new pane"
  assert_equals "w1" "$(meta_field "$dir" herdr_workspace_id)" "workspace follows the pane"
  assert_equals "w1:t9" "$(meta_field "$dir" herdr_tab_id)" "tab follows the pane"
  assert_equals "w1:p9" "$(meta_field "$dir" herdr_pane_id)" "pane follows the pane"
  assert_equals "fmlab" "$(meta_field "$dir" herdr_session)" "the herdr session never changes"
  assert_equals "bc-39-design" "$(meta_field "$dir" adopted_session)" "the record names the session it took over"
  assert_equals "$SID" "$(meta_field "$dir" adopted_session_id)" "the record names the session id it proved"
  assert_equals "fmlab:w1:p7" "$(meta_field "$dir" adopted_from)" "the record keeps the endpoint it left"
  # Everything else in the record is byte for byte what it was.
  for key in endpoint_task_id worktree project harness kind mode yolo model effort backend; do
    assert_equals "$(printf '%s\n' "$before" | grep "^$key=" | cut -d= -f2-)" "$(meta_field "$dir" "$key")" "adopt leaves $key alone"
  done
  assert_present "$dir/home/state/lane.control-adopt.meta-prior" "the prior record is kept"
  assert_equals "$before" "$(cat "$dir/home/state/lane.control-adopt.meta-prior")" "the backup is the record exactly as it was"
  after=$(grep -c . "$dir/home/state/lane.meta")
  [ "$after" -gt 0 ] || fail "the rewritten record is empty"
  assert_equals "fm-lane" "$(pane_field "$dir" w1:p9 7)" "the pane carries the worker label"
  assert_equals "fm-lane" "$(pane_field "$dir" w1:p9 9)" "the tab carries the worker label"
  assert_present "$dir/home/state/lane.inbox/.doorbell-path" "the inbox carries the doorbell marker"
  assert_equals "" "$(forbidden_calls "$dir")" "adopt never starts, stops, types into or closes anything"
  # The child shell expands $0 (the repository root passed after the script), not this one.
  # shellcheck disable=SC2016
  assert_equals "alive" "$(run_in_case "$dir" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state herdr fmlab:w1:p9' "$ROOT")" "the adopted endpoint reads alive through the shared validation"
  pass "adopt --session rewrites exactly the endpoint keys, keeps a backup, labels the pane, and starts nothing"
}

test_adopt_pane_flag_and_its_agreement_with_a_session() {
  local dir out
  new_case
  dir=$CASE
  out=$(control "$dir" lane adopt --pane w1:p9) || fail "adopt --pane should succeed: $out"
  assert_contains "$out" "endpoint=fmlab:w1:p9" "adopt --pane reaches the same pane"
  assert_equals "" "$(meta_field "$dir" adopted_session)" "a pane named without a session records no session name"
  assert_equals "$SID" "$(meta_field "$dir" adopted_session_id)" "it still records the session id Herdr holds for the pane"

  new_case
  dir=$CASE
  out=$(control "$dir" lane adopt --session bc-39-design --pane w1:p9) || fail "a session and the pane that holds it agree: $out"
  assert_contains "$out" "session=bc-39-design" "agreeing selectors adopt"

  new_case
  dir=$CASE
  add_pane "$dir" w1:p11 w1:t11 w1 claude idle other-session-id '' "$dir/wt" other
  expect_refusal "$dir" "does not hold the registered session" --session bc-39-design --pane w1:p11
  pass "adopt --pane works alone and must agree with --session when both are given"
}

test_adopt_refuses_each_unproven_case_without_changing_anything() {
  local dir
  # Nothing registered under that name.
  new_case
  expect_refusal "$CASE" "no session is registered as 'ghost'" --session ghost
  # A session registered, but not running in any pane of the recorded session.
  new_case
  dir=$CASE
  register_session "$dir" away other-session-id
  expect_refusal "$dir" "no pane of herdr session 'fmlab' registers harness session other-session-id" --session away
  # The same session id in two panes: naming one would choose between live agents.
  new_case
  dir=$CASE
  add_pane "$dir" w1:p12 w1:t12 w1 claude idle "$SID" '' "$dir/wt" twin
  expect_refusal "$dir" "more than one pane" --session bc-39-design
  # A pane that does not exist.
  new_case
  expect_refusal "$CASE" "has no pane w1:p99" --pane w1:p99
  # The pane exists but holds no live agent.
  new_case
  dir=$CASE
  add_pane "$dir" w1:p13 w1:t13 w1 '' unknown '' '' "$dir/wt" shell
  expect_refusal "$dir" "does not hold a live agent" --pane w1:p13
  # The recorded pane still holds a live agent: adopting would make two.
  new_case
  dir=$CASE
  add_pane "$dir" w1:p7 w1:t7 w1 claude idle old-session '' "$dir/wt" fm-lane
  expect_refusal "$dir" "still holds a live agent" --session bc-39-design
  # The recorded pane survives with no agent: relaunch reuses it, adopt must not.
  new_case
  dir=$CASE
  add_pane "$dir" w1:p7 w1:t7 w1 '' unknown '' '' "$dir/wt" fm-lane
  expect_refusal "$dir" "still exists and holds no agent" --session bc-39-design
  # The recorded session's server is not running: nothing is live there.
  new_case
  dir=$CASE
  : > "$dir/fake/server-stopped"
  expect_refusal "$dir" "has no running server" --session bc-39-design
  # The live agent is a different harness than the record's.
  new_case codex
  dir=$CASE
  : > "$dir/fake/panes.tsv"
  add_pane "$dir" w1:p9 w1:t9 w1 claude idle "$SID" '' "$dir/wt" bc-39-design
  expect_refusal "$dir" "runs a 'claude' agent but task lane records harness 'codex'" --session bc-39-design
  # A task launched with a Herdr presentation projection keeps its journal's endpoint.
  new_case
  dir=$CASE
  : > "$dir/home/state/lane.herdr-presentation"
  expect_refusal "$dir" "presentation projection" --session bc-39-design
  pass "adopt refuses an unregistered, absent, duplicated, agent-free, contested, wrong-harness or projected target before changing anything"
}

test_adopt_refuses_a_pane_another_task_owns() {
  local dir other
  # Another task's record names the very pane.
  new_case
  dir=$CASE
  other="$dir/home/state/rival.meta"
  sed -e 's/^endpoint_task_id=lane/endpoint_task_id=rival/' -e 's#^window=.*#window=fmlab:w1:p9#' \
    -e 's#^herdr_pane_id=.*#herdr_pane_id=w1:p9#' -e 's#^herdr_tab_id=.*#herdr_tab_id=w1:t9#' \
    "$dir/home/state/lane.meta" > "$other"
  expect_refusal "$dir" "already recorded by task rival" --session bc-39-design
  # A secondmate home's worker claims it too: the claim is tree-wide.
  new_case
  dir=$CASE
  mkdir -p "$dir/mate/state"
  fm_write_meta "$dir/home/state/mate.meta" "window=fmlab:w1:p2" "endpoint_task_id=mate" "worktree=$dir/mate" \
    "project=$dir/mate" "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" "home=$dir/mate" "backend=herdr"
  fm_write_meta "$dir/mate/state/deep.meta" "window=fmlab:w1:p9" "endpoint_task_id=deep" "worktree=$dir/wt" \
    "project=$dir/proj" "harness=claude" "kind=ship" "backend=herdr" "herdr_session=fmlab" \
    "herdr_workspace_id=w1" "herdr_tab_id=w1:t9" "herdr_pane_id=w1:p9"
  expect_refusal "$dir" "already recorded by task deep" --session bc-39-design
  # The pane or its tab carries another task's label.
  new_case
  dir=$CASE
  fm_write_meta "$dir/home/state/neighbor.meta" "window=fmlab:w1:p5" "endpoint_task_id=neighbor" "worktree=$dir/wt" \
    "project=$dir/proj" "harness=claude" "kind=ship" "backend=herdr" "herdr_session=fmlab" \
    "herdr_workspace_id=w1" "herdr_tab_id=w1:t5" "herdr_pane_id=w1:p5"
  awk -F'\t' -v OFS='\t' '$1 == "w1:p9" { $9 = "fm-neighbor" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  expect_refusal "$dir" "belongs to task neighbor" --session bc-39-design
  # A leader's pane.
  new_case
  dir=$CASE
  awk -F'\t' -v OFS='\t' '$1 == "w1:p9" { $7 = "leader-esim" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  expect_refusal "$dir" "belongs to the leader leader-esim" --session bc-39-design
  pass "adopt refuses a pane another task, any home's worker, or a leader owns"
}

test_adopt_refuses_other_backends_kinds_and_bad_arguments() {
  local dir out rc
  new_case
  dir=$CASE
  edit_meta "$dir" 's/^backend=herdr$/backend=tmux/' 's#^window=.*#window=fmses:fm-lane#'
  rc=0
  out=$(control "$dir" lane adopt --session bc-39-design) || rc=$?
  [ "$rc" -ne 0 ] || fail "adopt must refuse a non-herdr task: $out"
  assert_contains "$out" "adopt is Herdr-only" "a tmux task is refused with the reason"

  new_case claude secondmate
  dir=$CASE
  rc=0
  out=$(control "$dir" lane adopt --session bc-39-design) || rc=$?
  [ "$rc" -ne 0 ] || fail "adopt must refuse a secondmate: $out"
  assert_contains "$out" "bin/fm-spawn.sh lane --secondmate" "a secondmate is pointed at its own way to adopt a live agent"

  new_case
  dir=$CASE
  out=$(control "$dir" lane adopt) && fail "adopt without a target must be refused: $out"
  assert_contains "$out" "adopt needs --session" "adopt names the missing target flag"
  out=$(control "$dir" lane relaunch --pane w1:p9) && fail "--pane belongs to adopt only: $out"
  assert_contains "$out" "apply to 'adopt' only" "relaunch refuses --pane"
  out=$(control "$dir" lane adopt --session bc-39-design --note x) && fail "--note belongs to relaunch only: $out"
  assert_contains "$out" "apply to 'relaunch' only" "adopt refuses --note"
  out=$(control "$dir" lane interrupt --session bc-39-design) && fail "--session belongs to adopt only: $out"
  assert_contains "$out" "apply to 'adopt' only" "interrupt refuses --session"
  pass "adopt refuses other backends, secondmates, a missing target, and flags that belong to other verbs"
}

test_adopt_is_idempotent() {
  local dir out before
  new_case
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "first adopt should succeed"
  before=$(cat "$dir/home/state/lane.meta")
  : > "$dir/fake/herdr-log"
  out=$(control "$dir" lane adopt --session bc-39-design) || fail "a repeat adopt should succeed: $out"
  assert_contains "$out" "already-adopted lane" "a repeat reports already-adopted"
  assert_equals "$before" "$(cat "$dir/home/state/lane.meta")" "a repeat leaves the record untouched"
  assert_equals "" "$(forbidden_calls "$dir")" "a repeat touches nothing"
  pass "adopting a pane the record already names changes nothing"
}

test_adopt_puts_the_labels_back_when_it_cannot_finish() {
  local dir out before_panes before_meta
  new_case
  dir=$CASE
  before_panes=$(cat "$dir/fake/panes.tsv")
  before_meta=$(cat "$dir/home/state/lane.meta")
  : > "$dir/fake/rename-fails"
  out=$(control "$dir" lane adopt --session bc-39-design) && fail "a refused rename must fail the adopt: $out"
  assert_contains "$out" "could not be labelled 'fm-lane'" "the failure names the rename"
  assert_equals "$before_meta" "$(cat "$dir/home/state/lane.meta")" "no record change without the labels"
  assert_equals "$before_panes" "$(cat "$dir/fake/panes.tsv")" "labels are as they were"
  pass "a failed labelling leaves the record and the labels as they were"
}

test_crew_state_names_the_session_that_moved() {
  local dir out
  new_case
  dir=$CASE
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is reported gone"
  assert_contains "$out" "registered session bc-39-design is live in pane w1:p9" "the live session is named"
  assert_contains "$out" "fm-control.sh lane adopt --session bc-39-design" "the verb to run is named"
  assert_equals "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "crew-state still prints exactly one line"

  # A registered session that is not provably this task's gets no mention.
  new_case
  dir=$CASE
  register_session "$dir" bc-39-design "$SID" "$dir/proj"
  awk -F'\t' -v OFS='\t' '$1 == "w1:p9" { $8 = "/elsewhere" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  awk -F'\t' -v OFS='\t' '$1 == "w1:p9" { $9 = "unrelated" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  register_session "$dir" other-name "$SID" /elsewhere
  # Only the differently-registered session remains: its name is not the task's,
  # its directory and the pane's are elsewhere, and the pane carries another label.
  mv "$dir/registry/bc-39-design.meta" "$dir/registry/bc-39-design.meta.gone"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is still reported gone"
  assert_not_contains "$out" "registered session" "a session that only shares the Herdr session is not named"

  # A pane another task already claims is never offered.
  new_case
  dir=$CASE
  fm_write_meta "$dir/home/state/rival.meta" "window=fmlab:w1:p9" "endpoint_task_id=rival" "worktree=$dir/wt" \
    "project=$dir/proj" "harness=claude" "kind=ship" "backend=herdr" "herdr_session=fmlab" \
    "herdr_workspace_id=w1" "herdr_tab_id=w1:t9" "herdr_pane_id=w1:p9"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_not_contains "$out" "registered session" "a claimed pane is not offered for adoption"

  # After adoption the endpoint is live and the hint is gone.
  new_case
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_not_contains "$out" "backend target gone" "an adopted task no longer reads as gone"

  # A long-lived host holds far more session records than open panes, and the
  # lookup reads only the records an open pane reports. It must still answer the
  # same in that crowd as it does beside one record.
  new_case
  dir=$CASE
  add_crowd "$dir"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "registered session bc-39-design is live in pane w1:p9" \
    "the moved session is named among 400 records and 60 other panes"

  # An id that merely contains the live one belongs to a different session.
  register_session "$dir" bc-39-design "$SID-older"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is still reported gone"
  assert_not_contains "$out" "registered session" "a record whose id only contains the live id is not named"

  # Two sessions that both qualify leave nothing to suggest.
  new_case
  dir=$CASE
  add_crowd "$dir"
  add_pane "$dir" w1:p10 w1:t10 w1 claude idle 0b7f2a11-second-session '' "$dir/wt" bc-40
  register_session "$dir" bc-40-design 0b7f2a11-second-session
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is reported gone"
  assert_not_contains "$out" "registered session" "two qualifying sessions print no hint"

  # With no agent in any pane there is no id to look for.
  new_case
  dir=$CASE
  add_crowd "$dir"
  awk -F'\t' -v OFS='\t' '{ $4 = "" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is reported gone without an agent"
  assert_not_contains "$out" "registered session" "a pane with no agent names no session"
  assert_equals "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "no pane with an agent prints no error"

  # An empty registry is a plain miss, with the same single line.
  new_case
  dir=$CASE
  rm "$dir/registry/bc-39-design.meta"
  out=$(run_merged "$dir" "$CREW_STATE" lane)
  assert_contains "$out" "backend target gone: fmlab:w1:p7" "the old pane is reported gone with an empty registry"
  assert_not_contains "$out" "registered session" "an empty registry names no session"
  assert_equals "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "an empty registry prints no error"
  pass "fm-crew-state names the registered session live in a new pane and the adopt verb, only when it is provably this task's"
}

# 400 session records beside the case's own, and 60 more agent panes. The first
# 60 records are live in those panes, so the lookup has to reject them on their
# own merits; the other 340 are live nowhere.
add_crowd() {  # <case-dir>
  local dir=$1
  awk -v registry="$dir/registry" -v pid="$$" 'BEGIN {
    for (i = 1; i <= 400; i++) {
      file = registry "/other-" i ".meta"
      printf "schema=fm-session.v1\nname=other-%d\nname_source=explicit\nharness=claude\n", i > file
      printf "session_id=c0c0c0c0-0000-0000-0000-%012d\npid=%s\ncwd=/nowhere\n", i, pid > file
      close(file)
    }
  }'
  awk 'BEGIN {
    for (i = 1; i <= 60; i++)
      printf "w2:p%d\tw2:t%d\tw2\tclaude\tidle\tc0c0c0c0-0000-0000-0000-%012d\t\t/nowhere\tother-%d\n", i, i, i, i
  }' >> "$dir/fake/panes.tsv"
}

# fm-who's JSON is its first stdout line; an ambiguous answer follows it with a
# plain-text candidate listing, and the exit status is the verdict.
who_json() {  # <case-dir> <role>
  local out rc=0
  out=$(run_in_case "$1" "$WHO" --json "$2" 2>/dev/null) || rc=$?
  printf '%s\n' "$out" | sed -n '1p'
  return "$rc"
}

# Rewrite the record of the case's task through sed, never leaving a stray file.
edit_meta() {  # <case-dir> <sed-expression>...
  local dir=$1 args=() expr
  shift
  for expr in "$@"; do args+=(-e "$expr"); done
  sed "${args[@]}" "$dir/home/state/lane.meta" > "$dir/home/state/lane.meta.new" \
    && mv "$dir/home/state/lane.meta.new" "$dir/home/state/lane.meta"
}

# Point the case's record at the live pane, the way the incident's hand edit did.
point_record_at_the_live_pane() {  # <case-dir>
  edit_meta "$1" 's#^window=.*#window=fmlab:w1:p9#' 's#^herdr_tab_id=.*#herdr_tab_id=w1:t9#' \
    's#^herdr_pane_id=.*#herdr_pane_id=w1:p9#'
}

test_who_treats_the_worker_label_and_the_session_as_one_target() {
  local dir out rc
  new_case
  dir=$CASE
  # The hand-edited shape from the incident: the record names the live pane and
  # its tab is named like the session registration, so fm-who counted two targets.
  point_record_at_the_live_pane "$dir"
  rc=0
  out=$(who_json "$dir" bc-39-design) || rc=$?
  expect_code 0 "$rc" "fm-who resolves the shared name"
  assert_equals child "$(printf '%s' "$out" | jq -r .kind)" "one target, the task"
  assert_equals lane "$(printf '%s' "$out" | jq -r .task_id)" "it is the task's record"
  assert_equals "$SID" "$(printf '%s' "$out" | jq -r .session_id)" "the session id Herdr proved is reported"

  # Same name, but the pane holds a DIFFERENT session: still ambiguous.
  new_case
  dir=$CASE
  point_record_at_the_live_pane "$dir"
  register_session "$dir" bc-39-design a-different-session-id
  rc=0
  out=$(who_json "$dir" bc-39-design) || rc=$?
  expect_code 2 "$rc" "two different agents sharing a name are still ambiguous"
  assert_equals ambiguous "$(printf '%s' "$out" | jq -r .outcome)" "the outcome is ambiguous"

  # After adopt the worker answers to its label and the session to its name:
  # neither is ambiguous, and each reaches the one agent.
  new_case
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  out=$(who_json "$dir" fm-lane) || fail "the worker label resolves"
  assert_equals lane "$(printf '%s' "$out" | jq -r .task_id)" "the worker label resolves to the task"
  assert_equals true "$(printf '%s' "$out" | jq -r .can_receive)" "a live adopted worker can receive: fm-who must not change the HOME its herdr client reads"
  rc=0
  out=$(who_json "$dir" bc-39-design) || rc=$?
  expect_code 0 "$rc" "the session name resolves after adopt"
  # The captain names the tab like the session again, and Herdr's own registration
  # no longer carries the session (the integration restarted): the record alone,
  # which names the session adopt took over, still makes the two names one target.
  awk -F'\t' -v OFS='\t' '$1 == "w1:p9" { $6 = ""; $9 = "bc-39-design" } { print }' "$dir/fake/panes.tsv" > "$dir/fake/panes.new"
  mv "$dir/fake/panes.new" "$dir/fake/panes.tsv"
  rc=0
  out=$(who_json "$dir" bc-39-design) || rc=$?
  expect_code 0 "$rc" "a record that names its session keeps the shared name one target"
  assert_equals child "$(printf '%s' "$out" | jq -r .kind)" "the adopted worker is one child"
  assert_equals lane "$(printf '%s' "$out" | jq -r .task_id)" "it is the adopted task"
  pass "fm-who calls a worker label and a session that point at the same pane one target, and still refuses two different agents"
}

test_the_doorbell_of_an_adopted_session_names_its_inbox() {
  local dir out state line record plain
  new_case codex
  dir=$CASE
  state="$dir/home/state"
  mkdir -p "$state/plain.inbox/handled"
  record=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$1" plain "hello"' "$ROOT" "$state") || fail "could not write a plain record"
  plain=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_doorbell_line "$1"' "$ROOT" "$record")
  # The literal text "$FM_TASK_INBOX" is what the doorbell line must contain, so it must not expand here.
  # shellcheck disable=SC2016
  assert_contains "$plain" '"$FM_TASK_INBOX"' "a spawned worker's doorbell is the constant line"

  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  record=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$1" lane "steer"' "$ROOT" "$state") || fail "could not write a record"
  line=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_doorbell_line "$1"' "$ROOT" "$record")
  assert_contains "$line" ": Firstmate instruction waiting:" "the line keeps the doorbell prefix every worker recognises"
  assert_contains "$line" "'$state/lane.inbox'/*.msg" "the line names the inbox directory"
  assert_not_contains "$line" 'FM_TASK_INBOX' "the line does not lean on a variable the session lacks"
  # A path with a quote is still one word.
  mkdir -p "$dir/it's/state"
  mkdir -p "$dir/it's/state/q.inbox/handled"
  : > "$dir/it's/state/q.inbox/.doorbell-path"
  record=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$1" q "x"' "$ROOT" "$dir/it's/state") || fail "could not write a quoted-path record"
  line=$(bash -c '. "$0/bin/fm-task-inbox-lib.sh"; fm_task_inbox_doorbell_line "$1"' "$ROOT" "$record")
  assert_contains "$line" "it'\\''s/state/q.inbox'/*.msg" "a quote in the path is escaped"

  # End to end: fm-send types that line into the adopted pane.
  : > "$dir/fake/typed"
  out=$(run_merged "$dir" "$SEND" fm-lane "please read this") || true
  assert_contains "$out" "recorded=" "fm-send recorded the steer"
  assert_contains "$(cat "$dir/fake/typed")" "$state/lane.inbox" "the adopted session was rung with its inbox path"
  pass "an adopted session's doorbell names the inbox directory and a spawned worker's stays constant"
}

test_a_failed_ring_says_why() {
  local dir out json
  new_case codex
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  : > "$dir/fake/send-text-fails"
  out=$(run_merged "$dir" "$SEND" fm-lane "steer one") || true
  assert_contains "$out" "ring=failed" "the ring is reported failed"
  assert_contains "$out" "ring-reason=" "the failed ring carries a reason"
  assert_contains "$out" "herdr refused the typed text" "the reason names the refused send"
  assert_contains "$out" "socket write failed" "the reason carries herdr's own error"
  json=$(run_in_case "$dir" "$SEND" fm-lane --json "steer two" 2>/dev/null) || true
  assert_equals failed "$(printf '%s' "$json" | tail -1 | jq -r .ring)" "the JSON verdict is failed"
  assert_contains "$(printf '%s' "$json" | tail -1 | jq -r .ring_reason)" "herdr refused the typed text" "the JSON carries ring_reason"

  # A Claude composer that is not on screen is a different, named reason.
  new_case
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  printf 'a full-screen view with no prompt box\n' > "$dir/fake/screen"
  out=$(run_merged "$dir" "$SEND" fm-lane "steer three") || true
  assert_contains "$out" "ring-reason=" "an unreadable Claude composer is explained"
  assert_contains "$out" "composer" "the reason names the composer"

  # A ring that reaches prints what it always printed.
  new_case codex
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  out=$(run_merged "$dir" "$SEND" fm-lane "steer four") || true
  assert_contains "$out" "ring=reached read=unconfirmed" "a landed ring is reported as before"
  assert_not_contains "$out" "ring-reason" "a landed ring carries no reason"
  pass "a failed doorbell ring reports why in the text and JSON output, and a landed ring is unchanged"
}

test_fm_ask_reaches_the_moved_session_by_each_of_its_names() {
  local dir out
  # The incident's shape: the record was fixed by hand, so the tab is named like the
  # session registration. fm-ask refused ("ambiguous") although both names are one agent.
  new_case codex
  dir=$CASE
  point_record_at_the_live_pane "$dir"
  out=$(run_merged "$dir" "$ASK" bc-39-design --json -- "status please") || fail "fm-ask by the shared name should not be refused: $out"
  assert_not_contains "$out" "ambiguous" "the shared name is not ambiguous"
  assert_contains "$out" '"outcome":"delivered"' "the request is delivered to the worker"
  assert_contains "$out" '"kind":"child"' "it went to the task, not a second copy to the session"

  # After adopt: the worker label reaches the task's inbox with a doorbell that
  # names it, and the session name still resolves, as the session.
  new_case codex
  dir=$CASE
  control "$dir" lane adopt --session bc-39-design >/dev/null || fail "adopt should succeed"
  : > "$dir/fake/typed"
  out=$(run_merged "$dir" "$ASK" fm-lane --json -- "by the worker label") || fail "fm-ask by the worker label should succeed: $out"
  assert_contains "$out" '"outcome":"delivered"' "the worker label reaches the adopted agent"
  assert_contains "$(cat "$dir/fake/typed")" "$dir/home/state/lane.inbox" "the doorbell names the inbox"
  out=$(run_merged "$dir" "$ASK" bc-39-design --json -- "by the session name") || fail "fm-ask by the session name should succeed: $out"
  assert_not_contains "$out" "ambiguous" "the session name is not ambiguous after adopt"
  assert_contains "$out" '"kind":"session"' "the session name reaches the session itself"
  pass "fm-ask reaches the moved session by its shared name, its worker label, and its session name"
}

test_adopt_says_when_the_session_name_came_from_its_tab_label() {
  local dir out
  new_case
  dir=$CASE
  mkdir -p "$dir/registry"
  { cat "$dir/registry/bc-39-design.meta"; echo "name_source=label"; } > "$dir/registry/bc-39-design.meta.new"
  mv "$dir/registry/bc-39-design.meta.new" "$dir/registry/bc-39-design.meta"
  out=$(control "$dir" lane adopt --session bc-39-design) || fail "adopt should succeed: $out"
  assert_contains "$out" "note: session bc-39-design took its name from its tab label, which is now fm-lane" "adopt warns the name will be released"
  assert_contains "$out" "fm-session register bc-39-design" "adopt names how to keep the name"
  new_case
  out=$(control "$CASE" lane adopt --session bc-39-design) || fail "adopt should succeed: $out"
  assert_not_contains "$out" "note:" "an explicitly registered name needs no warning"
  pass "adopt warns when relabeling the tab will release a label-derived session name"
}

fm_test_run \
  test_adopt_session_points_the_record_at_the_live_pane \
  test_adopt_pane_flag_and_its_agreement_with_a_session \
  test_adopt_refuses_each_unproven_case_without_changing_anything \
  test_adopt_refuses_a_pane_another_task_owns \
  test_adopt_refuses_other_backends_kinds_and_bad_arguments \
  test_adopt_is_idempotent \
  test_adopt_puts_the_labels_back_when_it_cannot_finish \
  test_crew_state_names_the_session_that_moved \
  test_who_treats_the_worker_label_and_the_session_as_one_target \
  test_the_doorbell_of_an_adopted_session_names_its_inbox \
  test_a_failed_ring_says_why \
  test_fm_ask_reaches_the_moved_session_by_each_of_its_names \
  test_adopt_says_when_the_session_name_came_from_its_tab_label
