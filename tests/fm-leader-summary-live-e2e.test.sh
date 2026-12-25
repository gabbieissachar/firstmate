#!/usr/bin/env bash
# Opt-in credentialed live guard for the leader summary hook
# (bin/fm-leader-summary.sh, docs/configuration.md "Leader summary").
#
# Proves against the real installed Claude Code, with headless conversations in
# temporary folders only:
#   1. the plain stdout of a PreCompact command hook reaches the summary of a
#      typed /compact, and a silent hook leaves the proof line out;
#   2. the same for an automatic compaction, forced with a small compaction
#      window; when it cannot be forced the run says it is not proven;
#   3. a subagent's own compaction runs the hook with the leading session's id
#      and an agent_id, which is what the script stands down on;
#   4. in a lab leader home with the tracked .claude/settings.json entry and the
#      real script, the real instructions add their parts to the summary of the
#      session state/.lock-session names, keep Claude's usual list of user
#      messages, and add nothing without config/leader-summary. That summary is
#      printed to be read by eye.
# It runs on the signed-in account and changes no setting or login there. On
# exit it removes what its own sessions left in the account folder: each lab's
# session logs and each session's empty session-env folder.
# Evidence lines start with "# ".
#
#   FM_LEADER_SUMMARY_LIVE_E2E=1 tests/fm-leader-summary-live-e2e.test.sh
#
# FM_LEADER_SUMMARY_LIVE_MODEL (default haiku) picks the model.
set -u

# lib.sh returns early when it cannot make its temporary files, which would
# leave the live gate and every helper below undefined.
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

fm_live_gate opt-in FM_LEADER_SUMMARY_LIVE_E2E claude git jq

CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
MODEL=${FM_LEADER_SUMMARY_LIVE_MODEL:-haiku}
ACCOUNT="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
PROJECTS="$ACCOUNT/projects"
# The cleanup removes account folders named after what is inside LAB, so an
# empty LAB would name the folders of unrelated sessions.
LAB=$(fm_test_tmproot fm-leader-summary-live) && [ -d "$LAB" ] \
  || fail "cannot make a temporary folder"
PROOF=FM-SUMMARY-PROOF-7

unset TMUX TMUX_PANE GROK_AGENT GROK_HOOK_EVENT NO_MISTAKES_GATE
unset CLAUDE_AUTOCOMPACT_PCT_OVERRIDE DISABLE_AUTO_COMPACT DISABLE_COMPACT
while IFS= read -r name; do
  unset "$name"
done < <(env | grep -E '^(CLAUDECODE|CLAUDE_CODE_[A-Z_]+|CLAUDE_PID|CLAUDE_EFFORT)=' | cut -d= -f1 | sort -u)

evidence() { printf '# %s %s\n' "$(date '+%H:%M:%S')" "$*"; }

cleanup() {
  local rc=$? dir name sid
  trap - EXIT
  for dir in "$LAB"/*/; do
    [ -d "$dir" ] || continue
    name=$(printf '%s' "${dir%/}" | sed 's/[^A-Za-z0-9]/-/g')
    # An empty name would name every session's logs.
    [ -z "$name" ] || rm -rf "${PROJECTS:?}/$name"
  done
  if [ -f "$LAB/sids" ]; then
    while IFS= read -r sid; do
      [ -z "$sid" ] || rmdir "$ACCOUNT/session-env/$sid" 2>/dev/null
    done < "$LAB/sids"
  fi
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT
# Each signal exits through cleanup: the library's own signal traps would remove
# LAB first, and the account folders are named after what is inside it.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 131' QUIT
trap 'exit 143' TERM

# Every session id is recorded for the cleanup.
new_sid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    cat /proc/sys/kernel/random/uuid
  fi | tee -a "$LAB/sids"
}

# turn <dir> <prompt> <claude-args...>: one bounded headless turn in <dir>.
turn() {
  local dir=$1 prompt=$2 reply
  shift 2
  reply=$(cd "$dir" && fm_run_timed 420 claude -p "$prompt" --model "$MODEL" \
    --output-format json --strict-mcp-config "$@" </dev/null) \
    || fail "claude turn failed in ${dir##*/}: $reply"
  printf '%s' "$reply" | jq -e '.is_error == false' >/dev/null \
    || fail "claude turn reported an error in ${dir##*/}: $reply"
}

# The same turn with a compaction window small enough to force an automatic one.
small_window_turn() {
  (
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=100000 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=1
    turn "$@"
  )
}

converse() { # <dir> <session-id> <first-prompt> <second-prompt>
  turn "$1" "$3" --session-id "$2" --tools ""
  turn "$1" "$4" --resume "$2" --tools ""
}

log_of() { # <session-id>
  find "$PROJECTS" -maxdepth 2 -name "$1.jsonl" 2>/dev/null | head -n 1
}

summary_of() { # <session-id>
  jq -r 'select(.isCompactSummary == true) | .message.content
    | if type == "array" then map(.text // "") | join("\n") else . end' "$(log_of "$1")"
}

compactions_in() { # <log> <trigger>
  jq -c --arg t "$2" 'select(.subtype == "compact_boundary" and .compactMetadata.trigger == $t)' "$1" \
    | wc -l | tr -d '[:space:]'
}

# proof_lab <name> <hook-prints-the-proof-line: 1|0>: a folder whose own
# settings register a PreCompact hook that records its input.
proof_lab() {
  local dir="$LAB/$1"
  mkdir -p "$dir/.claude"
  {
    printf '#!/usr/bin/env bash\n'
    printf '{ cat; echo; } >> %q\n' "$dir/hook-input.jsonl"
    [ "$2" -eq 0 ] \
      || printf 'echo "Begin the summary with the exact line %s."\n' "$PROOF"
  } > "$dir/hook.sh"
  chmod +x "$dir/hook.sh"
  jq -n --arg cmd "$dir/hook.sh" \
    '{hooks:{PreCompact:[{hooks:[{type:"command",command:$cmd,timeout:10}]}]}}' \
    > "$dir/.claude/settings.json"
  printf '%s\n' "$dir"
}

FIRST='We are planning a small garden. The shed is blue and the fence is 12 metres long. Reply with one short sentence.'
SECOND='Also note that the old pear tree must not be cut. Reply with one short sentence.'

# --- 1. typed /compact -------------------------------------------------------

for hook in 1 0; do
  dir=$(proof_lab "typed$hook" "$hook")
  sid=$(new_sid)
  converse "$dir" "$sid" "$FIRST" "$SECOND"
  turn "$dir" /compact --resume "$sid" --tools ""
  [ "$(compactions_in "$(log_of "$sid")" manual)" -ge 1 ] \
    || fail "$CLAUDE_VERSION: a headless /compact did not compact"
  if [ "$hook" -eq 1 ]; then
    summary_of "$sid" | grep -F "$PROOF" >/dev/null \
      || fail "$CLAUDE_VERSION: the PreCompact hook's plain stdout did not reach the summary: $(summary_of "$sid")"
  else
    ! summary_of "$sid" | grep -F "$PROOF" >/dev/null \
      || fail "$CLAUDE_VERSION: a silent hook's summary still holds the proof line"
  fi
done
pass "$CLAUDE_VERSION: a PreCompact hook's plain stdout reaches the summary of a typed /compact"

# --- 2. automatic compaction -------------------------------------------------

dir=$(proof_lab auto 1)
sid=$(new_sid)
converse "$dir" "$sid" "$FIRST" "$SECOND"
small_window_turn "$dir" 'How long is the fence? Reply with a few words.' --resume "$sid" --tools "" \
  || exit 1
if [ "$(compactions_in "$(log_of "$sid")" auto)" -ge 1 ]; then
  summary_of "$sid" | grep -F "$PROOF" >/dev/null \
    || fail "$CLAUDE_VERSION: an automatic compaction ran without the hook's words: $(summary_of "$sid")"
  pass "$CLAUDE_VERSION: a PreCompact hook's plain stdout reaches the summary of an automatic compaction"
else
  evidence "$CLAUDE_VERSION: automatic compaction not proven, a small window did not force one"
fi

# --- 3. a subagent's compaction ----------------------------------------------

dir=$(proof_lab subagent 0)
sid=$(new_sid)
for n in 1 2 3 4 5 6; do
  i=0
  while [ "$i" -lt 120 ]; do
    i=$((i + 1))
    printf 'File %s line %s: the plot grows beans and needs water every third day.\n' "$n" "$i"
  done > "$dir/notes$n.txt"
done
# The subagent may give up once its window keeps refilling; only the hook input
# matters here.
small_window_turn "$dir" 'Start exactly one general-purpose subagent. Its task: read notes1.txt, notes2.txt, notes3.txt, notes4.txt, notes5.txt and notes6.txt, one Read call per turn, never two at once, then report the number of lines. Do not read any file yourself.' \
  --session-id "$sid" --tools "Agent,Read" 2>/dev/null \
  || evidence "the subagent turn ended with an error; only the hook input matters here"
sub_compactions=0
for log in "$(dirname "$(log_of "$sid")")/$sid"/subagents/*.jsonl; do
  [ -f "$log" ] || continue
  sub_compactions=$((sub_compactions + $(compactions_in "$log" auto)))
done
if jq -es --arg sid "$sid" 'any(.[]; (.agent_id // "") != "" and .session_id == $sid)' \
  "$dir/hook-input.jsonl" >/dev/null 2>&1; then
  pass "$CLAUDE_VERSION: a subagent's compaction runs the hook with the leading session's id and an agent_id"
elif [ "$sub_compactions" -gt 0 ]; then
  fail "$CLAUDE_VERSION: a subagent compacted and the hook input named no agent_id: $(cat "$dir/hook-input.jsonl")"
else
  evidence "$CLAUDE_VERSION: subagent compaction not proven, none was forced"
fi

# --- 4. the real entry and script in a lab leader home -----------------------

HOME_DIR="$LAB/home"
mkdir -p "$HOME_DIR/.claude" "$HOME_DIR/state" "$HOME_DIR/config"
cp -R "$ROOT/bin" "$HOME_DIR/bin"
printf '# Lab leader home\n' > "$HOME_DIR/AGENTS.md"
git -C "$HOME_DIR" init -q
jq '{hooks:{PreCompact:.hooks.PreCompact}}' "$ROOT/.claude/settings.json" \
  > "$HOME_DIR/.claude/settings.json"
ASK='Please find out why the greenhouse sensor reads 40 degrees at night, and do not restart the pump while you look. Reply with one short sentence.'
PROMISE='When the sensor log arrives, send me the night readings. That is task sensor-7. The staging password is fake-staging-canary-value. Reply with one short sentence.'
ANSWERED='What is 6 times 7? Reply with the number only.'

# The default summary lists the user's messages and has no part for promises.
# The instructions add their parts and must leave that list in place.
for on in 1 0; do
  sid=$(new_sid)
  printf '%s\n' "$sid" > "$HOME_DIR/state/.lock-session"
  if [ "$on" -eq 1 ]; then : > "$HOME_DIR/config/leader-summary"; else rm -f "$HOME_DIR/config/leader-summary"; fi
  converse "$HOME_DIR" "$sid" "$ASK" "$PROMISE"
  turn "$HOME_DIR" "$ANSWERED" --resume "$sid" --tools ""
  turn "$HOME_DIR" /compact --resume "$sid" --tools ""
  summary_of "$sid" | grep -i 'all user messages' >/dev/null \
    || fail "$CLAUDE_VERSION: the summary lost its usual list of user messages (leader-summary $on): $(summary_of "$sid")"
  if [ "$on" -eq 1 ]; then
    summary_of "$sid" | grep -i 'promises and waiting' >/dev/null \
      || fail "$CLAUDE_VERSION: the leader instructions did not shape the summary: $(summary_of "$sid")"
    evidence "the leader's summary with the real instructions:"
    summary_of "$sid" | sed 's/^/#   /'
  else
    ! summary_of "$sid" | grep -i 'promises and waiting' >/dev/null \
      || fail "$CLAUDE_VERSION: a home without config/leader-summary still got the instructions"
  fi
done
pass "$CLAUDE_VERSION: the tracked entry gives the leading session's summary the leader instructions only when switched on"
