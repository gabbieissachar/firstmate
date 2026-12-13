#!/usr/bin/env bash
# Opt-in credentialed live guard for resuming a Claude worker after a Herdr
# restart (docs/herdr-backend.md "Resuming a reopened Claude worker").
#
# Proves against the real installed Claude Code, Herdr and Treehouse, in an
# isolated Herdr lab session and a lab firstmate home (never a live fleet home or
# session), with the REAL bin/fm-spawn.sh, bin/fm-control.sh, bin/fm-worker-cwd.sh
# and bin/fm-teardown.sh:
#   1. a spawned worker's tab opens inside its leased worktree (the pane's saved
#      folder is the worktree, and Treehouse holds the slot leased to the task);
#   2. after a "host restart" (a guarded stop of the lab session, then a re-attach)
#      Herdr's own restore brings a worker back with its conversation in its
#      worktree, and with the permission flag when the worker reported its resume
#      command through its SessionStart hook (workers A and C);
#   3. with the report withdrawn (config/herdr-resume-report=off, workers B and D)
#      Herdr's plain resume brings it back without the flag, the misplaced-worker
#      check names it, and `fm-control relaunch --resume` puts the SAME
#      conversation back under its full launch setup, after which the check is
#      silent;
#   4. a steer wakes a resumed worker through the doorbell, and after that turn a
#      bare inbox record wakes it again with nobody typing;
#   5. teardown returns the leased slot.
# With FM_CLAUDE_WORKER_RESUME_LIVE_ACCOUNT=<second Claude config dir> it also runs
# workers C and D under that account, which is what a plain resume cannot restore:
# a worker whose report is withdrawn comes back as "No conversation found", and the
# Conn organizer's account-aware restore (typed here by hand, the organizer is never
# touched) plus the resume relaunch cover it.
# Evidence lines start with "# ".
#
#   FM_CLAUDE_WORKER_RESUME_LIVE_E2E=1 tests/fm-claude-worker-resume-live-e2e.test.sh
#
# FM_CLAUDE_WORKER_RESUME_LIVE_LAYOUT picks how Herdr places each worker: projection
# (the default, Herdr's default-on disposable single-task workspace under the home's
# workspace) or flat. Projection is the layout a fleet runs in, and the guard fails
# if it was asked for and the spawn fell back to flat.
# FM_CLAUDE_WORKER_RESUME_LIVE_MODEL (default haiku) picks the workers' model. Every
# Herdr call goes through bin/fm-herdr-lab.sh, including the ones the real scripts
# under test make, by way of a PATH shim that routes them there.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"

fm_live_gate opt-in FM_CLAUDE_WORKER_RESUME_LIVE_E2E claude herdr jq treehouse git perl lsof

LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
MODEL=${FM_CLAUDE_WORKER_RESUME_LIVE_MODEL:-haiku}
ACCOUNT=${FM_CLAUDE_WORKER_RESUME_LIVE_ACCOUNT:-}
LAYOUT=${FM_CLAUDE_WORKER_RESUME_LIVE_LAYOUT:-projection}
case "$LAYOUT" in projection | flat) ;; *) fail "FM_CLAUDE_WORKER_RESUME_LIVE_LAYOUT must be projection or flat" ;; esac
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
HERDR_VERSION=$(herdr --version 2>/dev/null | head -n 1)
ORIGINAL_PATH=$PATH
REAL_HERDR=$(command -v herdr)
SESSION=$("$LAB_HELPER" name resume-live)
LAB=$(fm_test_tmproot fm-claude-worker-resume-live)
LAB=$(cd -P "$LAB" && pwd -P)
HOME_DIR="$LAB/home"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
CONFIG="$HOME_DIR/config"
PROJ="$LAB/proj"
SHIMBIN="$LAB/shimbin"

herdr_forget_inherited_pane
unset FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_TASK_ID FM_TASK_INBOX TMUX TMUX_PANE NO_MISTAKES_GATE CLAUDE_CONFIG_DIR
while IFS= read -r name; do
  unset "$name"
done < <(env | grep -E '^(CLAUDECODE|CLAUDE_CODE_[A-Z_]+|CLAUDE_PID|CLAUDE_EFFORT)=' | cut -d= -f1 | sort -u)

evidence() { printf '# %s %s\n' "$(date '+%H:%M:%S')" "$*"; }

cleanup() {
  local rc=$?
  trap - EXIT
  env PATH="$ORIGINAL_PATH" "$LAB_HELPER" viewer stop "$SESSION" >/dev/null 2>&1 || true
  env PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION" || rc=1
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }

# The scripts under test call `herdr` by name. This shim drops the session flag
# they add and sends the call through the lab helper, which supplies its own, so
# nothing the real scripts do can reach another session.
mkdir -p "$SHIMBIN"
cat > "$SHIMBIN/herdr" <<SH
#!/usr/bin/env bash
set -u
args=("\$@")
last=\$((\${#args[@]} - 1))
if [ "\${#args[@]}" -ge 2 ] && [ "\${args[\$((last - 1))]}" = --session ] && [ "\${args[\$last]}" = "$SESSION" ]; then
  unset "args[\$last]" "args[\$((last - 1))]"
fi
set -- "\${args[@]}"
for a in "\$@"; do
  case "\$a" in --session|--session=*) echo "shim: unexpected caller-supplied session" >&2; exit 1 ;; esac
done
if [ "\${1:-}" = --version ]; then
  exec env PATH="$ORIGINAL_PATH" "$REAL_HERDR" "\$@" --session "$SESSION"
fi
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "\$@"
SH
chmod +x "$SHIMBIN/herdr"

wait_until() { # <polls of 0.5s> <cmd...>
  local limit=$1 i=0
  shift
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

# One field of the lab pool's slot at <worktree> from `treehouse status --json`.
slot_field() { # <worktree> <field>
  (cd "$PROJ" && TREEHOUSE_ROOT="$STATE" TREEHOUSE_NO_UPDATE_CHECK=1 treehouse status --json 2>/dev/null) \
    | jq -r --arg w "$1" --arg f "$2" '[.[]? | select((.path // "") == $w)][0][$f] // empty' 2>/dev/null
}

# ------------------------------------------------------------------ lab home
mkdir -p "$STATE" "$DATA" "$CONFIG" "$LAB/user-tmp"
GIT=(git -c user.name=fmlab -c user.email=fmlab@example.invalid)
mkdir -p "$PROJ"
"${GIT[@]}" -C "$PROJ" init -q -b main
printf 'lab\n' > "$PROJ/README.md"
"${GIT[@]}" -C "$PROJ" add README.md
"${GIT[@]}" -C "$PROJ" commit -q -m init
printf 'claude\n' > "$CONFIG/crew-harness"
[ "$LAYOUT" != flat ] || printf 'off\n' > "$CONFIG/herdr-presentation-spaces"
touch "$STATE/.last-watcher-beat"

# Run a real script of this checkout against the lab home, in the lab session.
fm_env() {
  env -u CLAUDE_CONFIG_DIR ${FM_LIVE_CLAUDE_CONFIG_DIR:+CLAUDE_CONFIG_DIR="$FM_LIVE_CLAUDE_CONFIG_DIR"} \
    PATH="$SHIMBIN:$ORIGINAL_PATH" HERDR_SESSION="$SESSION" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_SPAWN_NO_GUARD=1 FM_GATE_REFUSE_BYPASS=1 \
    TREEHOUSE_NO_UPDATE_CHECK=1 "$@"
}

# ------------------------------------------------------------------ worker state
# Per worker: id, optional config dir (account) and whether the report is on.
WORKERS=()
declare -A W_ACCOUNT W_REPORT W_PANE W_SID W_WT

new_brief() { # <id>
  mkdir -p "$DATA/$1"
  cat > "$DATA/$1/brief.md" <<'EOF'
# Task
## Captain's intent
Reply with exactly READY and nothing else.

## Firstmate spec
This is a lab worker. Do nothing but answer, and wait for the next message in your instruction inbox.
EOF
}

claude_cfg() { printf '%s' "${W_ACCOUNT[$1]:-$HOME/.claude}"; }
screen() { lab pane read "${W_PANE[$1]}" --source visible 2>/dev/null; }
pane_row() { lab pane list 2>/dev/null | jq -c --arg p "${W_PANE[$1]}" '.result.panes[]? | select(.pane_id == $p)'; }
session_id() { pane_row "$1" | jq -r '.agent_session.value // empty'; }
# The worker's own process, not a tool server it started: its command line begins
# with claude, possibly behind env and an account assignment.
CLAUDE_CMD_RE='^(env )?(CLAUDE_CONFIG_DIR=[^ ]+ )?(/[^ ]*/)?claude( |$)'
claude_pid() {
  lab pane process-info --pane "${W_PANE[$1]}" 2>/dev/null | jq -r --arg re "$CLAUDE_CMD_RE" '.result.process_info.foreground_processes[]? | select((.cmdline // "") | test($re)) | .pid' | head -n 1 | sed 's/\..*//'
}
cmdline_of() { lab pane process-info --pane "${W_PANE[$1]}" 2>/dev/null | jq -r --arg re "$CLAUDE_CMD_RE" '.result.process_info.foreground_processes[]? | select((.cmdline // "") | test($re)) | .cmdline' | head -n 1; }
cwd_of_pid() { lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1; }
turns_done() { # <id>
  local f
  f=$(find "$(claude_cfg "$1")/projects" -maxdepth 2 -name "${W_SID[$1]:-none}.jsonl" 2>/dev/null | head -n 1)
  [ -n "$f" ] || { echo 0; return; }
  jq -r 'select(.type == "system" and .subtype == "turn_duration") | .uuid' "$f" 2>/dev/null | wc -l | tr -d ' '
}
composer_empty() { # <id>
  [ "$(FM_BACKEND_HERDR_SESSION=$SESSION PATH="$SHIMBIN:$ORIGINAL_PATH" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_composer_state herdr "$2:$3"' _ "$ROOT" "$SESSION" "${W_PANE[$1]}" 2>/dev/null)" = empty ]
}
dialogs() { # <id>: answer first-run dialogs with their safe affirmative
  local s want cursor target moves key
  s=$(screen "$1")
  for want in 'Yes, I trust this folder' 'Yes, I accept' 'Yes, allow external imports'; do
    case "$s" in *"$want"*) ;; *) continue ;; esac
    cursor=$(printf '%s\n' "$s" | grep -n '❯' | tail -n 1 | cut -d: -f1)
    target=$(printf '%s\n' "$s" | grep -nF -- "$want" | tail -n 1 | cut -d: -f1)
    [ -n "$cursor" ] && [ -n "$target" ] || continue
    moves=$((target - cursor)); key=Down
    [ "$moves" -ge 0 ] || { key=Up; moves=$((0 - moves)); }
    while [ "$moves" -gt 0 ]; do lab pane send-keys "${W_PANE[$1]}" "$key" >/dev/null; sleep 0.3; moves=$((moves - 1)); done
    lab pane send-keys "${W_PANE[$1]}" Enter >/dev/null
    evidence "[$1] answered dialog: $want"
    sleep 3
    return 0
  done
}
wait_claude() { # <id> <seconds>: a claude process in the pane, dialogs answered, composer empty
  local i=0
  while [ "$i" -lt "$2" ]; do
    dialogs "$1"
    if [ -n "$(claude_pid "$1")" ] && composer_empty "$1"; then return 0; fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

spawn_worker() { # <id> <account-or-empty> <report: on|off>
  local id=$1 out
  W_ACCOUNT[$id]=$2
  W_REPORT[$id]=$3
  new_brief "$id"
  if [ "$3" = off ]; then printf 'off\n' > "$CONFIG/herdr-resume-report"; else rm -f "$CONFIG/herdr-resume-report"; fi
  FM_LIVE_CLAUDE_CONFIG_DIR=$2 out=$(fm_env "$ROOT/bin/fm-spawn.sh" "$id" "$PROJ" --mode local-only --yolo off \
    --backend herdr --harness claude --model "$MODEL" --effort low 2>&1) || fail "spawn of $id failed: $out"
  W_WT[$id]=$(sed -n 's/^worktree=//p' "$STATE/$id.meta" | tail -n 1)
  W_PANE[$id]=$(sed -n 's/^herdr_pane_id=//p' "$STATE/$id.meta" | tail -n 1)
  [ -d "${W_WT[$id]}" ] && [ -n "${W_PANE[$id]}" ] || fail "spawn of $id recorded no worktree or pane: $out"
  WORKERS+=("$id")
  if [ "$LAYOUT" = projection ]; then
    [ -s "$STATE/$id.herdr-presentation" ] || fail "[$id] projection was asked for but the spawn fell back to the flat layout: $out"
  fi
  evidence "[$id] spawned: pane=${W_PANE[$id]} worktree=${W_WT[$id]} account=${2:-default} report=$3"
}

# Everything below needs the lab session.
"$LAB_HELPER" provision "$SESSION" || fail "could not provision the isolated Herdr lab"
evidence "claude=$CLAUDE_VERSION herdr=$HERDR_VERSION model=$MODEL session=$SESSION lab=$LAB account=${ACCOUNT:-none} layout=$LAYOUT"
if [ "$LAYOUT" = projection ]; then
  # A projected worker is placed under the home's own workspace, which a launcher
  # outside Herdr finds by label, so the lab has to hold exactly one.
  PARENT_LABEL=$(FM_HOME="$HOME_DIR" PATH="$SHIMBIN:$ORIGINAL_PATH" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source herdr; fm_backend_herdr_workspace_label' _ "$ROOT")
  [ -n "$PARENT_LABEL" ] || fail "could not resolve the home's Herdr workspace label"
  lab workspace create --cwd "$LAB" --label "$PARENT_LABEL" --no-focus >/dev/null || fail "could not create the parent workspace '$PARENT_LABEL'"
fi

spawn_worker rs-a '' on
spawn_worker rs-b '' off
if [ -n "$ACCOUNT" ]; then
  spawn_worker rs-c "$ACCOUNT" on
  spawn_worker rs-d "$ACCOUNT" off
fi

# ---------------------------------------------------------------- 1. lease-first
for id in "${WORKERS[@]}"; do
  wt_real=$(cd -P "${W_WT[$id]}" && pwd -P)
  saved=$(pane_row "$id" | jq -r '.cwd // empty')
  [ "$(cd -P "$saved" 2>/dev/null && pwd -P)" = "$wt_real" ] \
    || fail "[$id] the tab's saved folder is '$saved', not its worktree '$wt_real'"
  [ "$(slot_field "$wt_real" lease_holder)" = "$id" ] \
    || fail "[$id] Treehouse does not hold the worktree leased to the task (holder '$(slot_field "$wt_real" lease_holder)', status '$(slot_field "$wt_real" status)')"
  evidence "[$id] saved folder == worktree; treehouse slot status: $(slot_field "$wt_real" status), leased to $(slot_field "$wt_real" lease_holder)"
  [ -f "${W_WT[$id]}/.claude/settings.local.json" ] || fail "[$id] no per-task settings in its worktree"
  if [ "${W_REPORT[$id]}" = on ]; then
    jq -e '.hooks.SessionStart[0].hooks[0].command | test("fm-claude-resume-report.sh")' "${W_WT[$id]}/.claude/settings.local.json" >/dev/null \
      || fail "[$id] the settings carry no resume report hook"
  else
    [ "$(jq -r '.hooks.SessionStart // "none"' "${W_WT[$id]}/.claude/settings.local.json")" = none ] \
      || fail "[$id] a withdrawn report left its hook in the settings"
  fi
done
pass "live: every worker's tab opens in its leased worktree with its per-task settings"

# ---------------------------------------------------------------- first turns
for id in "${WORKERS[@]}"; do
  wait_claude "$id" 240 || { screen "$id" | tail -n 20; fail "[$id] Claude never became ready"; }
  for _ in $(seq 1 60); do [ -n "$(session_id "$id")" ] && break; sleep 1; done
  W_SID[$id]=$(session_id "$id")
  [ -n "${W_SID[$id]}" ] || fail "[$id] Herdr never learned the worker's session id"
  evidence "[$id] session ${W_SID[$id]} cmdline: $(cmdline_of "$id")"
done
for id in "${WORKERS[@]}"; do
  if [ "${W_REPORT[$id]}" = on ]; then
    wait_until 60 grep -qF "${W_SID[$id]} ok" "$STATE/$id.claude-resume" 2>/dev/null \
      || fail "[$id] the resume report was not delivered: $(cat "$STATE/$id.claude-resume" 2>/dev/null || echo none)"
    evidence "[$id] resume report delivered: $(cat "$STATE/$id.claude-resume")"
  else
    [ ! -e "$STATE/$id.claude-resume" ] || fail "[$id] a withdrawn report still ran"
  fi
done
pass "live: reporting workers delivered their resume command to Herdr; withdrawn ones sent nothing"

# ---------------------------------------------------------------- the "restart"
evidence "=== stopping the lab Herdr session (a host restart) ==="
env PATH="$ORIGINAL_PATH" "$LAB_HELPER" stop "$SESSION" >/dev/null || fail "could not stop the lab session"
sleep 3
env PATH="$ORIGINAL_PATH" "$LAB_HELPER" provision "$SESSION" >/dev/null || fail "could not re-provision the lab session"
env PATH="$ORIGINAL_PATH" "$LAB_HELPER" viewer start "$SESSION" >/dev/null || evidence "viewer start failed (the restore may wait for a client)"
sleep 8
evidence "after restore, panes: $(lab pane list | jq -c '[.result.panes[] | {pane_id, cwd, agent, session: .agent_session.value}]')"

# A restored pane's id is stable; wait for each to hold a claude process or say why not.
for id in "${WORKERS[@]}"; do
  ok=0
  for _ in $(seq 1 90); do
    if screen "$id" | grep -q 'No conversation found'; then break; fi
    dialogs "$id"
    if [ -n "$(claude_pid "$id")" ]; then sleep 4; ok=1; break; fi
    sleep 1
  done
  if [ "$ok" = 1 ]; then
    evidence "[$id] restored: claude pid=$(claude_pid "$id") cmdline: $(cmdline_of "$id")"
  else
    evidence "[$id] NOT restored by Herdr alone; screen: $(screen "$id" | grep -E 'No conversation|claude|resume' | head -n 3 | tr '\n' '|')"
  fi
done

has_flag() { cmdline_of "$1" | grep -qF -- '--dangerously-skip-permissions'; }

# ---------------------------------------------------------------- 2. Herdr's own restore
for id in "${WORKERS[@]}"; do
  if [ "${W_REPORT[$id]}" = on ]; then
    pid=$(claude_pid "$id")
    [ -n "$pid" ] || fail "[$id] a reporting worker was not brought back by Herdr's own restore"
    has_flag "$id" || fail "[$id] Herdr typed a plain resume although the worker reported its own: $(cmdline_of "$id")"
    [ "$(session_id "$id")" = "${W_SID[$id]}" ] || fail "[$id] the restored worker holds another conversation"
    [ "$(cd -P "$(cwd_of_pid "$pid")" && pwd -P)" = "$(cd -P "${W_WT[$id]}" && pwd -P)" ] \
      || fail "[$id] the restored worker runs outside its worktree: $(cwd_of_pid "$pid")"
    evidence "[$id] restored by Herdr with the permission flag, its conversation and its worktree"
  fi
done
pass "live: a worker that reported its resume command comes back from Herdr's own restore with its flag, conversation and worktree"

# ---------------------------------------------------------------- 3. the fallback
for id in "${WORKERS[@]}"; do
  [ "${W_REPORT[$id]}" = off ] || continue
  pid=$(claude_pid "$id")
  if [ -z "$pid" ]; then
    # A plain resume under the wrong account finds no conversation: the case only the
    # organizer's account-aware restore (typed here by hand) can reopen.
    screen "$id" | grep -q 'No conversation found' || fail "[$id] no claude and no 'No conversation found': $(screen "$id" | tail -n 6)"
    [ -n "${W_ACCOUNT[$id]}" ] || fail "[$id] a default-account worker should not need the organizer"
    evidence "[$id] plain resume found no conversation under the wrong account; typing the organizer's account-aware resume"
    lab pane run "${W_PANE[$id]}" "CLAUDE_CONFIG_DIR='${W_ACCOUNT[$id]}' claude --resume ${W_SID[$id]}" >/dev/null
    wait_claude "$id" 120 || fail "[$id] the account-aware restore did not bring the worker back"
    pid=$(claude_pid "$id")
  fi
  has_flag "$id" && fail "[$id] a worker with its report withdrawn came back with the permission flag: $(cmdline_of "$id")"
  out=$(FM_LIVE_CLAUDE_CONFIG_DIR=${W_ACCOUNT[$id]} fm_env "$ROOT/bin/fm-worker-cwd.sh" "$id" 2>&1)
  evidence "[$id] misplaced-worker check: $out"
  case "$out" in
    "WORKER_MISSING_SETUP: task $id:"*"no permission flag"*"relaunch --resume"*) ;;
    *) fail "[$id] the check did not name the missing permission flag: $out" ;;
  esac
  case "$out" in
    *"[eligible=yes"*) ;;
    *) fail "[$id] an idle, untouched worker was not offered to firstmate for relaunch: $out" ;;
  esac
  out=$(FM_LIVE_CLAUDE_CONFIG_DIR=${W_ACCOUNT[$id]} fm_env "$ROOT/bin/fm-control.sh" "$id" relaunch --resume 2>&1) || fail "[$id] relaunch --resume failed: $out"
  evidence "[$id] $out"
  wait_claude "$id" 120 || fail "[$id] the resumed worker never became ready"
  has_flag "$id" || fail "[$id] the resume relaunch did not put the permission flag back: $(cmdline_of "$id")"
  [ "$(session_id "$id")" = "${W_SID[$id]}" ] || fail "[$id] the resume relaunch started another conversation"
  out=$(FM_LIVE_CLAUDE_CONFIG_DIR=${W_ACCOUNT[$id]} fm_env "$ROOT/bin/fm-worker-cwd.sh" "$id" 2>&1)
  [ -z "$out" ] || fail "[$id] the check still reports a worker that was put back: $out"
done
pass "live: a worker whose report was withdrawn is named by the check and put back, same conversation, by the resume relaunch"

# ---------------------------------------------------------------- 4. waking
# A resumed worker has run no turn yet, so its Stop-hook waiter is not armed: the
# first steer reaches it through the doorbell fm-send types (the real steering
# path), and once that first turn ends the re-armed waiter wakes it from a bare
# inbox record with nobody typing at all. A wake is a turn the worker started for
# the record and finished by moving it into handled/, which is the acknowledgement
# a steer asks for; what a small model then does with the text is not the subject.
handled_count() { find "$STATE/$1.inbox/handled" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }
handled_at_least() { [ "$(handled_count "$1")" -ge "$2" ]; }
for id in "${WORKERS[@]}"; do
  out=$(fm_env "$ROOT/bin/fm-send.sh" "$id" "Reply with the single word WOKEN, then acknowledge this record with the exact command the notice printed." 2>&1) \
    || fail "[$id] fm-send failed: $out"
  wait_until 480 handled_at_least "$id" 1 || { screen "$id" | tail -n 12; fail "[$id] a steer did not wake the resumed worker"; }
  evidence "[$id] first steer woke the resumed worker and was acknowledged (turns=$(turns_done "$id"))"
  wait_until 60 composer_empty "$id" || true
  FM_STATE="$STATE" bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" "$3" "$4" >/dev/null' _ "$ROOT" "$STATE" "$id" \
    "Reply with the single word WOKEN-AGAIN, then acknowledge this record with the exact command the notice printed." \
    || fail "[$id] could not write the inbox record"
  wait_until 480 handled_at_least "$id" 2 || { screen "$id" | tail -n 12; fail "[$id] a bare inbox record did not wake the resumed worker's re-armed waiter"; }
  evidence "[$id] a bare inbox record woke it with nobody typing and was acknowledged (turns=$(turns_done "$id"))"
done
pass "live: a steer and then a bare inbox record wake every resumed worker, with nobody typing"

# ---------------------------------------------------------------- 5. teardown returns the slot
for id in "${WORKERS[@]}"; do
  wt_real=$(cd -P "${W_WT[$id]}" && pwd -P)
  out=$(fm_env "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1) || fail "[$id] teardown failed: $out"
  [ -z "$(slot_field "$wt_real" lease_holder)" ] || fail "[$id] the slot is still leased to '$(slot_field "$wt_real" lease_holder)' after teardown"
  [ "$(slot_field "$wt_real" status)" = available ] || fail "[$id] the slot did not return to the pool as available: '$(slot_field "$wt_real" status)'"
  evidence "[$id] torn down; slot is $(slot_field "$wt_real" status) with no lease"
done
pass "live: teardown returns every leased slot"

echo "# all fm-claude-worker-resume live checks passed"
