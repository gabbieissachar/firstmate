#!/usr/bin/env bash
# Token-free installed Claude Code guard for the claudeMdExcludes entry that a
# ship or scout worker launched from a secondmate home carries in its per-task
# .claude/settings.local.json.
#
# The portable suites pin what fm-spawn writes; only the real binary can prove that
# entry keeps the home's files out of a worker whose worktree sits under that home
# while the project's own files still load. An excluded CLAUDE.md contributes no
# import, which is what keeps the external-imports dialog away. The home's
# AGENTS.md also reaches the model through Claude's native loading once no CLAUDE.md
# is loaded, so a second project without one proves that entry. The fixture path
# carries glob characters because fm-spawn writes it unescaped.
#
# Every arm runs `claude -p` against the capture-only local server
# (tests/fixtures/fm-claude-request-capture.py) with a clean environment, a
# private config directory and a synthetic API key, so no model is called and no
# login is needed. Enabled by default wherever claude and python3 are installed;
# FM_CLAUDE_MD_EXCLUDE_LIVE=1 makes an absent tool or a claude that sends no
# request a failure, and =0 skips.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_MD_EXCLUDE_LIVE claude python3

# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-md-exclude)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
CAPTURE_PID=''
stop_capture() {
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  CAPTURE_PID=''
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap 'stop_capture; fm_test_cleanup' EXIT

# unusable <reason>: skip when the host cannot run the comparison, fail when it was requested.
unusable() {
  if [ "${FM_CLAUDE_MD_EXCLUDE_LIVE:-}" = 1 ] || [ "${FM_LIVE:-}" = 1 ]; then
    fail "$1"
  fi
  printf 'skip: live: %s\n' "$1"
  exit 0
}

HOME_FIX="$TMP_ROOT/mate (a) [b] {c}/home"
mkdir -p "$HOME_FIX/state"
printf '@AGENTS.md\n\nSENTINEL-HOME-CLAUDE\n' >"$HOME_FIX/CLAUDE.md"
printf 'SENTINEL-HOME-AGENTS\n' >"$HOME_FIX/AGENTS.md"
HOME_FIX=$(cd "$HOME_FIX" && pwd -P)

# make_project <name>: a worktree under the home with its own AGENTS.md.
make_project() {
  mkdir -p "$HOME_FIX/state/$1/.claude"
  printf 'SENTINEL-PROJECT-AGENTS\n' >"$HOME_FIX/state/$1/AGENTS.md"
  git -C "$HOME_FIX/state/$1" init -q
}

# exclude <project> <home file>...: give that worktree the worker settings entry.
exclude() {
  local project=$1 name list=''
  shift
  for name in "$@"; do
    list="$list${list:+,}\"$HOME_FIX/$name\""
  done
  printf '{"claudeMdExcludes":[%s]}\n' "$list" >"$HOME_FIX/state/$project/.claude/settings.local.json"
}

# capture_request <label> <project>: run claude in that worktree and record its
# request bodies in $TMP_ROOT/<label>.jsonl. Runs in the main shell so unusable can
# end the script.
capture_request() {
  local label=$1 project=$2 port_file capture port
  port_file=$TMP_ROOT/$label.port
  capture=$TMP_ROOT/$label.jsonl
  python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$port_file" "$capture" &
  CAPTURE_PID=$!
  for _ in $(seq 1 50); do
    [ -s "$port_file" ] && break
    sleep 0.1
  done
  [ -s "$port_file" ] || fail "the capture server did not start for $label"
  port=$(cat "$port_file")
  (
    cd "$HOME_FIX/state/$project" || exit 1
    fm_run_timed 40 env -i PATH="$PATH" HOME="$TMP_ROOT/userhome" TERM=dumb \
      CLAUDE_CONFIG_DIR="$TMP_ROOT/claude-config" \
      ANTHROPIC_API_KEY=sk-ant-synthetic-capture-only \
      ANTHROPIC_BASE_URL="http://127.0.0.1:$port" \
      DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
      claude -p "say hi" --max-turns 1 >/dev/null 2>&1 || true
  )
  stop_capture
  [ -s "$capture" ] || unusable "claude $CLAUDE_VERSION sent no model request for $label"
}

# control <label> <word>...: without these in the request the comparison proves nothing.
control() {
  local label=$1 word
  shift
  for word in "$@"; do
    grep -q "$word" "$TMP_ROOT/$label.jsonl" ||
      unusable "claude $CLAUDE_VERSION $label request does not carry $word, so the comparison proves nothing"
  done
}

# only_project <label> <word>...: no home file, and each of the project's words.
only_project() {
  local label=$1 word
  shift
  ! grep -q SENTINEL-HOME- "$TMP_ROOT/$label.jsonl" ||
    fail "claude $CLAUDE_VERSION still sends the home's instruction files under claudeMdExcludes ($label)"
  for word in "$@"; do
    grep -q "$word" "$TMP_ROOT/$label.jsonl" ||
      fail "claude $CLAUDE_VERSION dropped the project's own instruction file ($word) with the home's ($label)"
  done
}

make_project with-claude
printf '@AGENTS.md\n\nSENTINEL-PROJECT-CLAUDE\n' >"$HOME_FIX/state/with-claude/CLAUDE.md"
make_project agents-only

capture_request baseline with-claude
control baseline SENTINEL-HOME-CLAUDE SENTINEL-PROJECT-CLAUDE
exclude with-claude CLAUDE.md AGENTS.md
capture_request excluded with-claude
only_project excluded SENTINEL-PROJECT-CLAUDE SENTINEL-PROJECT-AGENTS

exclude agents-only CLAUDE.md
capture_request agents-only-baseline agents-only
control agents-only-baseline SENTINEL-HOME-AGENTS
exclude agents-only CLAUDE.md AGENTS.md
capture_request agents-only-excluded agents-only
only_project agents-only-excluded SENTINEL-PROJECT-AGENTS

pass "Claude Code $CLAUDE_VERSION: claudeMdExcludes in settings.local.json drops the home's CLAUDE.md and AGENTS.md and keeps the project's"
