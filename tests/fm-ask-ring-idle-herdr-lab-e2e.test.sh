#!/usr/bin/env bash
# Live guard (live-harness-optin family) for the wake-up line fm-ask types into
# an idle target's tab (bin/fm-ring-idle-lib.sh).
#
# The proof rests on what two vendors emit: Herdr's pane registration, layout
# and agent status, and Claude Code's own session listing and composer. A stub
# can only confirm what the stub says, so this guard runs real Claude Code
# sessions in an isolated Herdr lab and drives the real fm-ask against them:
#
#   worker to leader   a leader open in a tab with a stale lock (the shape a
#                      restart leaves) is idle: the line is typed and the
#                      request reads delivered;
#   leader to worker   an idle worker with its task setup is woken;
#   worker to worker   the same for a request from another worker;
#   reopened worker    an idle worker that runs WITHOUT its task setup reads
#                      open-not-listening and is woken by a line that never
#                      uses the empty "$FM_TASK_INBOX";
#
# "Woken" means the line sits in the tab as a submitted prompt and the target
# started a turn that nothing else could have started (it was idle, with an
# empty input line, a moment before). What the target then does with the record
# is its own model's business and is not asserted.
#   busy target        a worker in the middle of a turn gets nothing typed;
#   text in the input  a worker whose input line holds text keeps exactly that
#                      text and gets nothing typed.
#
# Every nothing-typed case also checks the screen, so "the ledger says
# skipped" cannot hide a keystroke that landed anyway. The record the lab
# leaves stale (a pane id that does not exist) proves the tab is found by
# session id on real Herdr.
#
# Opt-in: each woken target runs one Haiku turn and the busy target a long one
# that is interrupted. Run it with FM_ASK_RING_IDLE_LIVE=1 after a Herdr or
# Claude upgrade and before trusting a refreshed docs/verification/
# runtime-backends.md "fm-ask wake-up line" entry. It fails naming the harness
# and version rather than degrading quietly. Every Herdr call, including the
# adapter calls fm-ask makes, is routed through bin/fm-herdr-lab.sh and refused
# for any session but the lab.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_ASK_RING_IDLE_LIVE herdr jq claude python3

LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
[ -x "$LAB_HELPER" ] || fail "FM_ASK_RING_IDLE_LIVE=1 but the Herdr lab helper is not executable at $LAB_HELPER"

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
# The lab server and every pane it starts inherit this process's environment: a
# leaked task variable would make a "reopened" worker look set up.
unset FM_HOME FM_MAIN_HOME FM_TASK_ID FM_TASK_INBOX FM_STATE_OVERRIDE FM_ROOT_OVERRIDE CLAUDE_CODE_SESSION_ID \
  FM_WHO_CLAUDE_CONFIG_DIRS TMUX TMUX_PANE

ORIGINAL_PATH=$PATH
SESSION=$("$LAB_HELPER" name ask-ring-idle)
TMP_ROOT=$(fm_test_tmproot fm-ask-ring-idle-lab)
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
CLAUDE_VERSION=$(PATH="$ORIGINAL_PATH" claude --version 2>/dev/null | head -n 1)
HERDR_VERSION=$(PATH="$ORIGINAL_PATH" herdr --version 2>/dev/null | head -n 1)
WHO="claude ${CLAUDE_VERSION:-unknown} on ${HERDR_VERSION:-herdr unknown}"

cleanup() {
  local rc=$?
  trap - EXIT
  if ! PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION"; then
    rc=1
  fi
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT

cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
set -u
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "$SESSION" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
else
  echo "wrapper requires trailing --session $SESSION" >&2
  exit 98
fi
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "\${args[@]}"
EOF
chmod +x "$FAKEBIN/herdr"

"$LAB_HELPER" provision "$SESSION" || fail "could not provision the isolated Herdr lab ($WHO)"
lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }
export PATH="$FAKEBIN:$ORIGINAL_PATH"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source herdr || fail "the Herdr adapter did not load"

# --- the lab fleet: a root home, a leader's home, and six Claude tabs ----------

ROOT_HOME="$TMP_ROOT/root"
LEADER_HOME="$TMP_ROOT/leader"
mkdir -p "$ROOT_HOME/state/inbox" "$ROOT_HOME/data" "$ROOT_HOME/config" "$LEADER_HOME/state/inbox" "$LEADER_HOME/bin"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$ROOT_HOME" > "$LEADER_HOME/.fm-secondmate-parent"
printf 'lab\n' > "$LEADER_HOME/.fm-secondmate-home"
# What the leader's wake-up line points at: a stub of the session-start script
# that leaves a marker, so "the leader acted on the line" is a file, not a guess.
START_MARKER="$TMP_ROOT/session-start-ran"
cat > "$LEADER_HOME/bin/fm-session-start.sh" <<EOF
#!/bin/sh
date +%s > "$START_MARKER"
echo "SESSION-START-STUB-OK: one peer request is waiting; nothing else to do."
EOF
chmod +x "$LEADER_HOME/bin/fm-session-start.sh"
( exit 0 ) &
DEAD_PID=$!
wait "$DEAD_PID"
printf '%s\n' "$DEAD_PID" > "$LEADER_HOME/state/.lock"

WS_JSON=$(lab workspace create --cwd "$LEADER_HOME" --label ringlab --no-focus) \
  || fail "could not create the lab workspace ($WHO)"
WORKSPACE=$(printf '%s' "$WS_JSON" | jq -er '.result.workspace.workspace_id // .result.root_pane.workspace_id') \
  || fail "workspace create did not return a workspace id"
LEADER_PANE=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.pane_id') || fail "workspace create did not return a pane id"

new_tab_pane() {  # <label> <cwd> -> pane id
  local out
  out=$(lab tab create --workspace "$WORKSPACE" --cwd "$2" --label "$1" --no-focus) || return 1
  printf '%s' "$out" | jq -er '.result.root_pane.pane_id'
}

# launch_claude <pane> <session-id> <env-prefix> [<append-system-prompt>]
launch_claude() {
  local pane=$1 sid=$2 envs=$3 sysprompt=${4:-} extra=''
  [ -z "$sysprompt" ] || extra=" --append-system-prompt '$sysprompt'"
  lab pane run "$pane" "$envs CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --session-id $sid --dangerously-skip-permissions --model haiku --settings '{\"feedbackDrafts\":\"off\"}'$extra" >/dev/null \
    || fail "could not launch Claude in pane $pane ($WHO)"
}

new_sid() { python3 -c 'import uuid; print(uuid.uuid4())'; }

# The listing row Claude itself holds for a session: "<status>" or nothing.
claude_status() {  # <session-id>
  PATH="$ORIGINAL_PATH" claude agents --json 2>/dev/null | SID=$1 python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    sys.exit(0)
rows = data if isinstance(data, list) else data.get("agents", []) if isinstance(data, dict) else []
for row in rows:
    if isinstance(row, dict) and row.get("sessionId") == os.environ["SID"]:
        print(row.get("status", ""))
        break'
}

# wait_idle <pane> <session-id> <label>: past the trust dialog, with an empty input
# line, and idle by Claude's own listing and by Herdr's agent status. The wait
# keys off those readings, never a footer string, which differs by account policy.
wait_idle() {
  local pane=$1 sid=$2 label=$3 i=0 trusted=0 screen st
  while [ "$i" -lt 120 ]; do
    screen=$(lab pane read "$pane" --source visible 2>/dev/null || true)
    case "$screen" in
      *'Yes, I trust this folder'*)
        if [ "$trusted" = 0 ]; then
          trusted=1
          lab pane send-keys "$pane" down enter >/dev/null || fail "could not accept the folder-trust prompt in $label"
        fi
        ;;
      *)
        st=$(lab agent get "$pane" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
        case "$st" in
          idle|done)
            if [ "$(claude_status "$sid")" = idle ] \
              && [ "$(fm_backend_composer_state herdr "$SESSION:$pane" 2>/dev/null)" = empty ]; then
              return 0
            fi
            ;;
        esac
        ;;
    esac
    i=$((i + 1))
    sleep 1
  done
  fail "$WHO: the $label tab never reached an idle prompt (screen: $(printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -n 3))"
}

# wait_for <seconds> <description> <command...>; WAIT_PANE, when set, names the tab
# whose screen is quoted if the wait times out.
wait_for() {
  local limit=$1 what=$2 i=0
  shift 2
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    i=$((i + 1))
    sleep 1
  done
  fail "$WHO: $what did not happen within ${limit}s${WAIT_PANE:+ (that tab shows: $(lab pane read "$WAIT_PANE" --source recent --lines 40 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 8 | tr '\n' '|'))}"
}

SID_LEADER=$(new_sid)
SID_WB=$(new_sid)
SID_WE=$(new_sid)
SID_WF=$(new_sid)
SID_WD=$(new_sid)
SID_WG=$(new_sid)
for w in wb we wf wd wg; do mkdir -p "$TMP_ROOT/cwd-$w" "$LEADER_HOME/state/task-$w.inbox/handled"; done
PANE_WB=$(new_tab_pane wb "$TMP_ROOT/cwd-wb") || fail "no tab for wb"
PANE_WE=$(new_tab_pane we "$TMP_ROOT/cwd-we") || fail "no tab for we"
PANE_WF=$(new_tab_pane wf "$TMP_ROOT/cwd-wf") || fail "no tab for wf"
PANE_WD=$(new_tab_pane wd "$TMP_ROOT/cwd-wd") || fail "no tab for wd"
PANE_WG=$(new_tab_pane wg "$TMP_ROOT/cwd-wg") || fail "no tab for wg"

# The records. The leader's names a pane that does not exist: the tab has to be
# found by session id.
fm_write_meta "$ROOT_HOME/state/mate-lab.meta" \
  "kind=secondmate" "home=$LEADER_HOME" "leader_label=leader-lab" "backend=herdr" "harness=claude" \
  "herdr_session=$SESSION" "window=$SESSION:w9:p99" "herdr_pane_id=w9:p99"
printf '%s\n' "$SID_LEADER" > "$LEADER_HOME/state/.lock-session"
write_worker_meta() {  # <id> <pane>
  fm_write_meta "$LEADER_HOME/state/task-$1.meta" \
    "kind=ship" "backend=herdr" "harness=claude" "herdr_session=$SESSION" \
    "window=$SESSION:$2" "herdr_pane_id=$2" "endpoint_task_id=task-$1" "worktree=$TMP_ROOT/cwd-$1"
}
write_worker_meta wb "$PANE_WB"
write_worker_meta we "$PANE_WE"
write_worker_meta wf "$PANE_WF"
write_worker_meta wd "$PANE_WD"
write_worker_meta wg "$PANE_WG"

# All six Claude sessions start together; their folders are new, so each stops at
# the trust dialog first.
# What a real session's brief or charter tells it about a wake-up line, in the same
# words and no more, so a woken target acts on the record instead of exploring.
LEADER_BRIEF='You are a leader session in a test lab. A line that starts with a colon and Firstmate instruction waiting is a wake-up from Firstmate: run the script it names once, read the output, and stop. Nothing else is needed.'
WORKER_BRIEF='You are a worker session in a test lab. A line that starts with a colon and Firstmate instruction waiting means a request is waiting in your steering inbox folder: read each .msg file there, do exactly what it says, move each into the handled/ folder of that inbox, and stop. Never message anyone; no reply is needed.'
launch_claude "$LEADER_PANE" "$SID_LEADER" '' "$LEADER_BRIEF"
launch_claude "$PANE_WB" "$SID_WB" "FM_TASK_ID=task-wb FM_TASK_INBOX=$LEADER_HOME/state/task-wb.inbox" "$WORKER_BRIEF Your inbox folder is in the FM_TASK_INBOX environment variable."
launch_claude "$PANE_WE" "$SID_WE" "FM_TASK_ID=task-we FM_TASK_INBOX=$LEADER_HOME/state/task-we.inbox" "$WORKER_BRIEF Your inbox folder is in the FM_TASK_INBOX environment variable."
# The reopened worker: no task environment, but its conversation still holds the
# brief that names its inbox, which the appended system prompt stands in for here.
launch_claude "$PANE_WF" "$SID_WF" '' "$WORKER_BRIEF Your inbox folder is $LEADER_HOME/state/task-wf.inbox."
launch_claude "$PANE_WD" "$SID_WD" "FM_TASK_ID=task-wd FM_TASK_INBOX=$LEADER_HOME/state/task-wd.inbox"
launch_claude "$PANE_WG" "$SID_WG" "FM_TASK_ID=task-wg FM_TASK_INBOX=$LEADER_HOME/state/task-wg.inbox"
wait_idle "$LEADER_PANE" "$SID_LEADER" leader
wait_idle "$PANE_WB" "$SID_WB" wb
wait_idle "$PANE_WE" "$SID_WE" we
wait_idle "$PANE_WF" "$SID_WF" wf
wait_idle "$PANE_WD" "$SID_WD" wd
wait_idle "$PANE_WG" "$SID_WG" wg

# run_ask <sender: leader|worker> <target> <request-id> <body> -> merged output.
run_ask() {
  local sender=$1 target=$2 id=$3 body=$4
  (
    cd "$TMP_ROOT" || exit 1
    export FM_MAIN_HOME="$ROOT_HOME"
    if [ "$sender" = worker ]; then
      export FM_TASK_ID=task-wb FM_TASK_INBOX="$LEADER_HOME/state/task-wb.inbox"
      export FM_HOME="$LEADER_HOME"
    else
      export FM_HOME="$ROOT_HOME"
    fi
    "$ROOT/bin/fm-ask.sh" "$target" --request-id "$id" -- "$body" 2>&1
  )
}

# what_happened <role> <pane>: the evidence to quote when a wake-up did not happen.
what_happened() {
  local who pids
  who=$(cd "$TMP_ROOT" && FM_MAIN_HOME="$ROOT_HOME" "$ROOT/bin/fm-who.sh" --json "$1" 2>/dev/null \
    | jq -c '{presence, session_id, pid, process, task_setup}' 2>/dev/null)
  pids=$(lab pane process-info --pane "$2" 2>/dev/null | jq -c '[.result.process_info.foreground_processes[]? | {pid, argv0}]' 2>/dev/null)
  printf 'fm-who now: %s; tab processes: %s' "$who" "$pids"
}

ledger() {  # <request-id> <key>: the sender's ledger lives in its own home
  local f
  for f in "$ROOT_HOME/state/fm-ask/$1.meta" "$LEADER_HOME/state/fm-ask/$1.meta"; do
    [ -f "$f" ] && { sed -n "s/^$2=//p" "$f" | head -n 1; return 0; }
  done
}

screen_of() {  # <pane>
  lab pane read "$1" --source recent --lines 200 2>/dev/null || true
}

assert_line_on_screen() {  # <pane> <label> <fragment>
  case "$(screen_of "$1")" in
    *"$3"*) ;;
    *) fail "$WHO: the typed wake-up line never appeared in the $2 tab (looked for: $3)" ;;
  esac
}

assert_nothing_typed() {  # <pane> <label>
  case "$(screen_of "$1")" in
    *': Firstmate instruction waiting'*) fail "$WHO: a wake-up line was typed into the $2 tab, which was not proven idle" ;;
  esac
}

# woke_up <session-id> <marker>: the target, idle a moment ago, started a
# turn: Claude's own listing shows it busy, or it already did what the request
# asked (touched <marker>), or the turn already ended and left an assistant reply
# under the submitted line.
woke_up() {
  local sid=$1 marker=$2 i=0
  while [ "$i" -lt 90 ]; do
    [ -e "$marker" ] && return 0
    [ "$(claude_status "$sid")" = busy ] && return 0
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# The wake-up line sits in the tab as a submitted prompt: the transcript shows it
# after the prompt glyph, so it is not merely text left in the input line.
submitted_line_shown() {  # <pane> <fragment>
  screen_of "$1" | grep -F -- "$2" | grep -q '^[[:space:]]*❯'
}

# End the target's turn so the next case starts quiet and a runaway turn costs nothing.
settle() {  # <pane>
  lab pane send-keys "$1" escape >/dev/null 2>&1 || true
  sleep 1
}

# --- worker to leader ----------------------------------------------------------

[ "$(claude_status "$SID_LEADER")" = idle ] || fail "$WHO: the leader tab should be idle before the request"
OUT=$(run_ask worker leader-lab ring-w2l "Wake-up test: run bin/fm-session-start.sh. No reply is needed.")
case "$OUT" in
  *'leader-lab was idle, so one wake-up line was typed into its tab'*) ;;
  *) fail "$WHO: a worker's request to an idle open leader should type the line: $OUT [$(what_happened leader-lab "$LEADER_PANE")]" ;;
esac
case "$OUT" in *'saved ring-w2l target=leader-lab'*|*'delivered ring-w2l target=leader-lab'*) ;; *) fail "$WHO: the request should read saved, or delivered once shown: $OUT" ;; esac
[ "$(ledger ring-w2l ring_status)" = typed ] || fail "$WHO: the ledger should record typed, got '$(ledger ring-w2l ring_status)'"
submitted_line_shown "$LEADER_PANE" 'peer request in your inbox, run bin/fm-session-start.sh' \
  || fail "$WHO: the wake-up line is not shown as a submitted prompt in the leader tab"
woke_up "$SID_LEADER" "$START_MARKER" || fail "$WHO: the leader did not start a turn after its wake-up line"
settle "$LEADER_PANE"
pass "$WHO: a worker's request wakes an idle open leader found by session id (its record named a pane that does not exist)"

# --- leader to worker ----------------------------------------------------------

[ "$(claude_status "$SID_WB")" = idle ] || fail "$WHO: the wb tab should be idle before the request"
OUT=$(run_ask leader fm-task-wb ring-l2w "Wake-up test: create the empty file $TMP_ROOT/woken-wb with touch. No reply is needed.")
case "$OUT" in *'fm-task-wb was idle, so one wake-up line was typed into its tab'*) ;; *) fail "$WHO: a leader's request to an idle worker should type the line: $OUT [$(what_happened fm-task-wb "$PANE_WB")]" ;; esac
[ "$(ledger ring-l2w ring_status)" = typed ] || fail "$WHO: the ledger should record typed for the worker, got '$(ledger ring-l2w ring_status)'"
submitted_line_shown "$PANE_WB" 'Firstmate instruction waiting' || fail "$WHO: the wake-up line is not shown as a submitted prompt in the wb tab"
woke_up "$SID_WB" "$TMP_ROOT/woken-wb" || fail "$WHO: the worker did not start a turn after its wake-up line"
settle "$PANE_WB"
pass "$WHO: a leader's request wakes an idle worker"

# --- worker to worker ----------------------------------------------------------

[ "$(claude_status "$SID_WE")" = idle ] || fail "$WHO: the we tab should be idle before the request"
OUT=$(run_ask worker fm-task-we ring-w2w "Wake-up test: create the empty file $TMP_ROOT/woken-we with touch. No reply is needed.")
case "$OUT" in *'fm-task-we was idle, so one wake-up line was typed into its tab'*) ;; *) fail "$WHO: a worker's request to an idle worker should type the line: $OUT [$(what_happened fm-task-we "$PANE_WE")]" ;; esac
submitted_line_shown "$PANE_WE" 'Firstmate instruction waiting' || fail "$WHO: the wake-up line is not shown as a submitted prompt in the we tab"
woke_up "$SID_WE" "$TMP_ROOT/woken-we" || fail "$WHO: the second worker did not start a turn after its wake-up line"
settle "$PANE_WE"
pass "$WHO: a worker's request wakes an idle worker"

# --- a worker reopened without its task setup ------------------------------------

[ "$(claude_status "$SID_WF")" = idle ] || fail "$WHO: the wf tab should be idle before the request"
WF_WHO=$(cd "$TMP_ROOT" && FM_MAIN_HOME="$ROOT_HOME" "$ROOT/bin/fm-who.sh" --json fm-task-wf 2>/dev/null)
[ "$(printf '%s' "$WF_WHO" | jq -r '.presence')" = open-not-listening ] \
  || fail "$WHO: a worker without FM_TASK_INBOX should read open-not-listening: $WF_WHO"
[ "$(printf '%s' "$WF_WHO" | jq -r '.task_setup')" = false ] || fail "$WHO: fm-who should report no task setup: $WF_WHO"
OUT=$(run_ask leader fm-task-wf ring-reopened "Wake-up test: create the empty file $TMP_ROOT/woken-wf with touch. No reply is needed.")
case "$OUT" in *'fm-task-wf was idle, so one wake-up line was typed into its tab'*) ;; *) fail "$WHO: an idle reopened worker should be woken: $OUT [$(what_happened fm-task-wf "$PANE_WF")]" ;; esac
submitted_line_shown "$PANE_WF" 'Firstmate instruction waiting' || fail "$WHO: the wake-up line is not shown as a submitted prompt in the wf tab"
if screen_of "$PANE_WF" | grep -F 'Firstmate instruction waiting' | grep -qF 'FM_TASK_INBOX'; then
  fail "$WHO: the line typed to a worker without its setup used the empty variable"
fi
woke_up "$SID_WF" "$TMP_ROOT/woken-wf" || fail "$WHO: the reopened worker did not start a turn after its wake-up line"
settle "$PANE_WF"
pass "$WHO: a worker that runs without its task setup reads open-not-listening and is woken by a line with no empty variable"

# --- a busy target: nothing typed ---------------------------------------------------

verdict=$(fm_backend_herdr_send_text_submit "$SESSION:$PANE_WD" 'Count from 1 to 3000, one number per line, with no other text.' 3 0.4 0.4)
[ "$verdict" = empty ] || fail "$WHO: could not start the busy target's long turn (verdict $verdict)"
busy_now() { [ "$(claude_status "$SID_WD")" = busy ]; }
wait_for 60 "the busy target starting its turn" busy_now
OUT=$(run_ask leader fm-task-wd ring-busy "Reply with exactly WD-WOKEN and nothing else.")
case "$OUT" in *'saved ring-busy target=fm-task-wd'*) ;; *) fail "$WHO: a busy worker's request should only be saved: $OUT" ;; esac
[ "$(ledger ring-busy ring_status)" = skipped-busy ] || fail "$WHO: the ledger should record skipped-busy, got '$(ledger ring-busy ring_status)' (output: $OUT)"
assert_nothing_typed "$PANE_WD" wd
[ -f "$LEADER_HOME/state/task-wd.inbox/001.msg" ] || fail "$WHO: the busy worker's durable record is missing"
settle "$PANE_WD"
pass "$WHO: a worker in the middle of a turn gets the record and nothing typed"

# --- text in the input line: left exactly as it was ----------------------------------

lab pane send-text "$PANE_WG" 'a half-typed question' >/dev/null || fail "could not type the fixture text"
text_in_input() { case "$(lab pane read "$PANE_WG" --source visible 2>/dev/null)" in *'a half-typed question'*) return 0 ;; esac; return 1; }
wait_for 20 "the fixture text appearing in the wg input line" text_in_input
OUT=$(run_ask leader fm-task-wg ring-text "Reply with exactly WG-WOKEN and nothing else.")
case "$OUT" in *'saved ring-text target=fm-task-wg'*) ;; *) fail "$WHO: a worker with text in its input should only be saved: $OUT" ;; esac
[ "$(ledger ring-text ring_status)" = skipped-pending ] || fail "$WHO: the ledger should record skipped-pending, got '$(ledger ring-text ring_status)' (output: $OUT)"
assert_nothing_typed "$PANE_WG" wg
text_in_input || fail "$WHO: the half-typed text in the wg input line was disturbed"
pass "$WHO: text in a worker's input line is left exactly as it was, and nothing is typed"
