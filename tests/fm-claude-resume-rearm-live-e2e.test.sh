#!/usr/bin/env bash
# Opt-in credentialed Claude live regression for the SessionStart and
# StopFailure registrations of the watcher auto-arm
# (bin/fm-claude-stop-autoarm.sh, registered in tracked .claude/settings.json).
# Proves, against the real installed Claude Code and the real tracked
# registration, in a scratch Firstmate primary on a private tmux server (never
# Herdr, never a live home):
#
#   resume       A session brought back with a plain `claude --resume`, with the
#                dead pre-reboot lock and one unread peer note, re-takes the
#                lock and is woken by the note with nobody typing: the first
#                turn comes from the SessionStart hook's rewake, before any Stop
#                has fired, and the model reads the note through the drain.
#   stopfailure  A turn that ends in an API error (an unreachable
#                ANTHROPIC_BASE_URL) fires StopFailure and no Stop, and the
#                StopFailure registration re-arms: a second auto-arm cycle
#                runs, and a peer note queued afterwards wakes the idle session
#                without anyone typing.
#
# Both depend on vendor behaviour only the real harness can show: which hook
# events Claude fires on a resume and on an API error, and that an asyncRewake
# hook starts a turn in an idle resumed session. The session-start digest
# (bin/fm-sessionstart-run.sh) and the seatbelt hooks are left out so the model
# does only what the wake says; the registrations under test are the real ones.
# Opt-in because it submits prompts (a handful of Haiku turns):
#
#   FM_CLAUDE_RESUME_LIVE_E2E=1 tests/fm-claude-resume-rearm-live-e2e.test.sh
#
# FM_CLAUDE_RESUME_LIVE_PHASES (default "resume stopfailure") narrows the set.
# Run it after every Claude Code upgrade and before trusting refreshed
# per-harness evidence (docs/verification/supervision.md).
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CLAUDE_RESUME_LIVE_E2E claude tmux jq python3

LAB=$(fm_test_tmproot fm-claude-resume-rearm)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
SOCKET_BASE="fmrr-$$"
CLAUDE_CFG=${CLAUDE_CONFIG_DIR:-$HOME/.claude}

cleanup() {
  tmux -L "$SOCKET_BASE-resume" kill-server >/dev/null 2>&1 || true
  tmux -L "$SOCKET_BASE-stopfailure" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup EXIT
unset FM_HOME FM_MAIN_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_TASK_ID FM_TASK_INBOX TMUX TMUX_PANE

SEED_PROMPT='This session stands in for a firstmate primary. Reply with exactly READY and stop. Later, whenever a Stop hook feedback message tells you a firstmate watcher woke you, run exactly `bin/fm-wake-drain.sh` once with the Bash tool, then reply with exactly ACK and stop. Run no other command and use no other tool.'
ALLOWED_TOOLS='Bash(bin/fm-wake-drain.sh:*)'
# The registration under test. FM_CLAUDE_RESUME_LIVE_SETTINGS points it at another
# settings file, for example the one from before the SessionStart and
# StopFailure registrations existed, to see this guard fail as it must.
SETTINGS_UNDER_TEST=${FM_CLAUDE_RESUME_LIVE_SETTINGS:-$ROOT/.claude/settings.json}
[ -f "$SETTINGS_UNDER_TEST" ] || fail "no settings file at $SETTINGS_UNDER_TEST"

# Per-phase globals, set by make_primary.
PHASE='' PROJECT='' STATE='' SESSION_ID='' SOCKET='' TOKEN=''

# A scratch primary checkout that carries the tracked auto-arm and cooperative
# turn-end guard registrations, a hook logger, and nothing else.
make_primary() {  # <phase>
  PHASE=$1
  PROJECT="$LAB/$PHASE"
  STATE="$PROJECT/state"
  SOCKET="$SOCKET_BASE-$PHASE"
  SESSION_ID=$(python3 -c 'import uuid; print(uuid.uuid4())')
  TOKEN="NOTE-$PHASE-$(python3 -c 'import uuid; print(uuid.uuid4().hex[:10])')"
  git clone -q "$ROOT" "$PROJECT" || fail "the scratch primary did not clone"
  cp -R "$ROOT/bin/." "$PROJECT/bin/"
  # Keep the project's own instructions out of the model's context.
  : > "$PROJECT/CLAUDE.md"
  mkdir -p "$STATE" "$PROJECT/config" "$PROJECT/.claude"
  # The plain arm, not the supervision host's headless engine, which would spend
  # its own model turns.
  : > "$PROJECT/config/supervision-host-off"
  jq '{hooks: (.hooks
      | with_entries(.value |= (map(.hooks |= map(select(.command | contains("fm-claude-stop-autoarm.sh") or contains("fm-turnend-guard.sh"))))
        | map(select(.hooks | length > 0))))
      | with_entries(select(.value | length > 0)))}' \
    "$SETTINGS_UNDER_TEST" > "$PROJECT/.claude/settings.json"
  cat > "$PROJECT/bin/lab-hook-log.sh" <<'SH'
#!/usr/bin/env bash
payload=$(cat 2>/dev/null || true)
printf '%s %s\n' "$(date +%s)" "$(printf '%s' "$payload" | jq -r '[.hook_event_name, (.source // "-"), .session_id] | join(" ")')" \
  >> "$CLAUDE_PROJECT_DIR/state/hook-events.log"
exit 0
SH
  cat > "$PROJECT/bin/lab-tool-log.sh" <<'SH'
#!/usr/bin/env bash
payload=$(cat 2>/dev/null || true)
printf '%s\n' "$(printf '%s' "$payload" | jq -r '.tool_input.command // "unknown"')" >> "$CLAUDE_PROJECT_DIR/state/tool-calls.log"
exit 0
SH
  chmod +x "$PROJECT/bin/lab-hook-log.sh" "$PROJECT/bin/lab-tool-log.sh"
  cat > "$PROJECT/.claude/settings.local.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/lab-hook-log.sh" }] }],
    "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/lab-hook-log.sh" }] }],
    "Stop": [{ "hooks": [{ "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/lab-hook-log.sh" }] }],
    "StopFailure": [{ "hooks": [{ "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/lab-hook-log.sh" }] }],
    "PreToolUse": [{ "matcher": "Bash", "hooks": [{ "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/bin/lab-tool-log.sh" }] }]
  }
}
JSON
}

# One session the lab can resume later. --setting-sources user keeps every
# project hook out of this turn, so it leaves no state behind in the primary.
seed_session() {
  local out="$LAB/$PHASE-seed.out"
  ( cd "$PROJECT" || exit 1
    CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude -p "$SEED_PROMPT" --session-id "$SESSION_ID" \
      --model haiku --effort low --setting-sources user --output-format json
  ) > "$out" 2>&1 || fail "claude $CLAUDE_VERSION: the seed session failed: $(head -c 400 "$out")"
  [ -f "$(transcript_path)" ] || fail "claude $CLAUDE_VERSION: the seed session wrote no transcript for $SESSION_ID"
}

transcript_path() {
  find "$CLAUDE_CFG/projects" -maxdepth 2 -name "$SESSION_ID.jsonl" 2>/dev/null | head -n 1
}

# The home as a reboot leaves it: the lock names a pid that no longer exists,
# the recorded session is the seeded one, and one peer note waits unread.
reboot_state() {
  local dead
  ( exit 0 ) &
  dead=$!
  wait "$dead"
  printf '%s\n' "$dead" > "$STATE/.lock"
  printf '%s\n' "$SESSION_ID" > "$STATE/.lock-session"
  queue_note "$TOKEN" "a peer request that arrived while this session was down"
}

queue_note() {  # <token> <text>
  FM_HOME="$PROJECT" "$PROJECT/bin/fm-inbox.sh" note --from-kind leader --from-ref leader-lab -- "$1: $2" >/dev/null \
    || fail "the peer note $1 was not queued"
  [ -s "$STATE/.wake-queue" ] || fail "the peer note $1 queued no wake"
}

# A plain `claude --resume`, as Herdr resumes a pane: no FM_HOME, no --settings,
# no --name. Extra environment (for example an unreachable API) goes first.
launch_resume() {  # <ENV=value>...
  local script="$LAB/$PHASE-launch.sh"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false'
    [ "$#" -eq 0 ] || printf ' %q' "$@"
    printf ' claude --resume %q --model haiku --effort low --allowedTools %q\n' "$SESSION_ID" "$ALLOWED_TOOLS"
  } > "$script"
  chmod +x "$script"
  # remain-on-exit keeps the last screen readable if Claude exits on its own.
  tmux -L "$SOCKET" new-session -d -s "$PHASE" -x 200 -y 50 -c "$PROJECT" "bash $script" \; set-option -g remain-on-exit on \
    || fail "claude $CLAUDE_VERSION: the tmux session did not start"
}

screen_tail() {
  tmux -L "$SOCKET" capture-pane -p -t "$PHASE" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 6
}

# Answer the workspace-trust dialog of a folder Claude has not seen; its cursor
# starts on "No, exit", so one Down then Enter accepts it.
answer_trust_dialog() {
  case "$(tmux -L "$SOCKET" capture-pane -p -t "$PHASE" 2>/dev/null)" in
    *'Yes, I trust this folder'*)
      tmux -L "$SOCKET" send-keys -t "$PHASE" Down
      sleep 0.5
      tmux -L "$SOCKET" send-keys -t "$PHASE" Enter
      sleep 3
      ;;
  esac
}

wait_for() {  # <seconds> <what> <command> [args...]
  local limit=$1 what=$2 i=0
  shift 2
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    answer_trust_dialog
    sleep 1
    i=$((i + 1))
  done
  fail "claude $CLAUDE_VERSION ($PHASE): timed out after ${limit}s waiting for $what. hook events: [$(events_timed)] screen: $(screen_tail)"
}

# The hook events the lab logger saw, in order, one word each.
events() {
  awk '{ printf "%s%s", sep, $2; sep = " " }' "$STATE/hook-events.log" 2>/dev/null
}

# The same events with their offset in seconds from the first one.
events_timed() {
  awk 'NR == 1 { t0 = $1 } { printf "%s%s+%ds", sep, $2, $1 - t0; sep = " " }' "$STATE/hook-events.log" 2>/dev/null
}

event_count() {  # <event>
  [ -f "$STATE/hook-events.log" ] || { echo 0; return 0; }
  awk -v want="$1" '$2 == want { n++ } END { print n + 0 }' "$STATE/hook-events.log"
}

has_events_at_least() {  # <event> <count>
  [ "$(event_count "$1")" -ge "$2" ]
}

transcript_has_token() {
  local file
  file=$(transcript_path)
  [ -n "$file" ] && grep -q "$TOKEN" "$file"
}

listing_pid() {
  claude agents --json 2>/dev/null | SESSION_ID=$SESSION_ID python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    sys.exit(0)
for row in data if isinstance(data, list) else []:
    if isinstance(row, dict) and row.get("sessionId") == os.environ["SESSION_ID"]:
        print(row.get("pid", ""))
        break'
}

arm_epoch_above() {  # <epoch>
  [ "$(arm_epoch)" -gt "$1" ] 2>/dev/null
}

arm_epoch() {
  sed -n 's/^.*epoch=\([0-9][0-9]*\).*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null | head -n 1
}

# --- resume --------------------------------------------------------------------

run_resume_phase() {
  make_primary resume
  seed_session
  reboot_state
  launch_resume

  wait_for 90 "SessionStart hook for the resumed session" has_events_at_least SessionStart 1
  grep -q "^[0-9]* SessionStart resume $SESSION_ID\$" "$STATE/hook-events.log" \
    || fail "claude $CLAUDE_VERSION (resume): SessionStart did not carry source=resume for the resumed session: $(cat "$STATE/hook-events.log")"
  wait_for 120 "turn started by the SessionStart rewake" has_events_at_least UserPromptSubmit 1
  [ "$(events | awk '{ print $1 " " $2 }')" = "SessionStart UserPromptSubmit" ] \
    || fail "claude $CLAUDE_VERSION (resume): the first turn must follow SessionStart directly, with no Stop and nobody typing; events: [$(events)]"
  wait_for 180 "peer note read by the woken session" transcript_has_token
  wait_for 60 "drain run by the woken session" grep -q 'fm-wake-drain.sh' "$STATE/tool-calls.log"

  LOCK_PID=$(cat "$STATE/.lock")
  case "$LOCK_PID" in ''|*[!0-9]*) fail "claude $CLAUDE_VERSION (resume): the lock is not a pid: $LOCK_PID" ;; esac
  kill -0 "$LOCK_PID" 2>/dev/null \
    || fail "claude $CLAUDE_VERSION (resume): the resumed session did not re-take the dead lock (lock: $LOCK_PID)"
  [ "$LOCK_PID" = "$(listing_pid)" ] \
    || fail "claude $CLAUDE_VERSION (resume): the lock names $LOCK_PID, not the resumed Claude process $(listing_pid)"
  [ "$(arm_epoch)" -ge 1 ] 2>/dev/null || fail "claude $CLAUDE_VERSION (resume): the auto-arm recorded no cycle: $(cat "$STATE/.claude-autoarm-epoch" 2>/dev/null)"
  printf 'ok - claude %s: a plain claude --resume re-took its dead lock and was woken by a queued note with nobody typing (events: %s)\n' \
    "$CLAUDE_VERSION" "$(events_timed)"
  tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
}

# --- stopfailure -----------------------------------------------------------------

run_stopfailure_phase() {
  local epoch_before epoch_at_failure
  make_primary stopfailure
  seed_session
  reboot_state
  # Work in flight, as a leader with a task has: the Stop and StopFailure
  # re-arm acts only while the home needs supervision (unread notes alone are
  # not a need, except on a resume).
  printf 'project=fixture\nwindow=fixture\nbackend=tmux\n' > "$STATE/task.meta"
  # 127.0.0.1:9 refuses every connection, so the woken turn ends in an API error
  # after Claude's own retries. No model tokens are spent on those requests.
  launch_resume ANTHROPIC_BASE_URL=http://127.0.0.1:9 CLAUDE_CODE_MAX_RETRIES=1

  wait_for 90 "SessionStart hook for the resumed session" has_events_at_least SessionStart 1
  wait_for 120 "first turn, started by the SessionStart rewake" has_events_at_least UserPromptSubmit 1
  epoch_before=$(arm_epoch)
  wait_for 480 "StopFailure after the API error" has_events_at_least StopFailure 1
  [ "$(event_count Stop)" -eq 0 ] \
    || fail "claude $CLAUDE_VERSION (stopfailure): a turn that ended in an API error fired Stop, so the StopFailure registration is no longer the only re-arm: [$(events)]"
  # StopFailure takes a new auto-arm claim: supervision is listening again.
  wait_for 60 "a second auto-arm cycle after StopFailure (epoch was ${epoch_before:-none})" arm_epoch_above "${epoch_before:-0}"
  epoch_at_failure=$(arm_epoch)
  # And a peer request that arrives now wakes the idle session, which is what
  # a leader whose last turn hit an outage needs.
  queue_note "$TOKEN-after" "a peer request that arrived after the API-error turn"
  wait_for 120 "second turn, started by a note queued after StopFailure" has_events_at_least UserPromptSubmit 2
  printf 'ok - claude %s: a turn that ended in an API error fired StopFailure and no Stop, the StopFailure registration re-armed (epoch %s to %s), and a note queued afterwards woke the session (events: %s)\n' \
    "$CLAUDE_VERSION" "${epoch_before:-none}" "$epoch_at_failure" "$(events_timed)"
  tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
}

PHASES=${FM_CLAUDE_RESUME_LIVE_PHASES:-resume stopfailure}
CHECKED=0
for phase in $PHASES; do
  case "$phase" in
    resume) run_resume_phase ;;
    stopfailure) run_stopfailure_phase ;;
    *) fail "unknown phase in FM_CLAUDE_RESUME_LIVE_PHASES: $phase" ;;
  esac
  CHECKED=$((CHECKED + 1))
done
[ "$CHECKED" -gt 0 ] || fail "no phase ran"

pass "claude $CLAUDE_VERSION: $CHECKED live phase(s) proved the idle-primary re-arm registrations ($PHASES)"
