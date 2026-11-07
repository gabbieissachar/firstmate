#!/usr/bin/env bash
# Live guard for the hook-free Codex session reporter (bin/fm-codex-session-report.sh).
#
# The reporter leans on two things only the installed Codex can answer, and a
# stub can only confirm the assumption written into it: the rollout Codex writes
# for a launch (its path, and the session_meta first line with the thread id and
# cwd), and the `-c notify=` payload's "thread-id". This guard runs the real
# codex TUI under the reporter's own `launch` wrapper in a private tmux server,
# with a private CODEX_HOME and a stand-in `herdr`, and checks that
#
#   1. the watcher reports the session id Codex itself named, before the turn ends;
#   2. the notify program, given its own record so the watcher's dedupe cannot
#      mask it, runs with the pane's Herdr environment when the turn completes and
#      reports that same id, so the two reporters agree.
#
# It submits one prompt, so it spends model tokens and stays opt-in:
# FM_CODEX_SESSION_REPORT_LIVE=1 (or FM_LIVE=1). Run it after every Codex upgrade.
# The result is recorded in docs/verification/runtime-backends.md.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

fm_live_gate opt-in FM_CODEX_SESSION_REPORT_LIVE codex tmux jq

REPORTER="$ROOT/bin/fm-codex-session-report.sh"
CODEX_VERSION=$(codex --version 2>&1)
TMP_ROOT=$(fm_test_tmproot fm-codex-session-report-live)
SOCKET_NAME="fm-csr-live-$$"
AUTH_SOURCE="${CODEX_HOME:-$HOME/.codex}/auth.json"

[ -f "$AUTH_SOURCE" ] || fail "codex $CODEX_VERSION: no $AUTH_SOURCE to authenticate the live run"

stop_tmux() {
  tmux -L "$SOCKET_NAME" kill-server >/dev/null 2>&1 || true
}
trap stop_tmux EXIT

test_real_codex_reports_one_agreeing_session_id() {
  local home wt log record notify_record turnend notify_toml rollout want
  home="$TMP_ROOT/codex-home"
  wt="$TMP_ROOT/worktree"
  log="$TMP_ROOT/herdr.log"
  record="$TMP_ROOT/task.codex-session"
  notify_record="$TMP_ROOT/task.notify-session"
  turnend="$TMP_ROOT/task.turn-ended"
  mkdir -p "$home" "$wt"
  ln -s "$AUTH_SOURCE" "$home/auth.json"
  printf 'model_reasoning_effort = "low"\n[projects."%s"]\ntrust_level = "trusted"\n' "$wt" >"$home/config.toml"
  : >"$log"
  cat >"$TMP_ROOT/herdr" <<'SH'
#!/usr/bin/env bash
{
  printf 'herdr'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >>"$FAKE_HERDR_LOG"
SH
  chmod +x "$TMP_ROOT/herdr"
  notify_toml="notify=[\"bash\",\"$REPORTER\",\"notify\",\"$turnend\",\"$notify_record\"]"

  tmux -L "$SOCKET_NAME" new-session -d -s live -x 150 -y 45 -c "$wt" \
    "env HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_BIN_PATH='$TMP_ROOT/herdr' FAKE_HERDR_LOG='$log' \
CODEX_HOME='$home' FM_CODEX_SESSION_WATCH_TIMEOUT=120 FM_CODEX_SESSION_POLL=0.5 \
bash '$REPORTER' launch '$record' '$wt' -- codex --disable hooks --sandbox read-only --ask-for-approval never \
-c '$notify_toml' 'Reply with the single word ok.'" ||
    fail "codex $CODEX_VERSION: could not start the live pane"

  for _ in $(seq 1 180); do
    [ -s "$record" ] && break
    sleep 1
  done
  [ -s "$record" ] ||
    fail "codex $CODEX_VERSION: the watcher reported no session within 180s; pane: $(tmux -L "$SOCKET_NAME" capture-pane -p -t live 2>&1 | tail -15)"
  want=$(cat "$record")

  rollout=$(find "$home/sessions" -type f -name "rollout-*-$want.jsonl" 2>/dev/null | head -n 1)
  [ -n "$rollout" ] ||
    fail "codex $CODEX_VERSION: reported id $want matches no rollout Codex wrote under $home/sessions"
  assert_equals "$want" "$(head -n 1 "$rollout" | jq -r '.payload.id')" \
    "codex $CODEX_VERSION: the rollout's session_meta id is the id in its filename"
  assert_equals "$wt" "$(head -n 1 "$rollout" | jq -r '.payload.cwd')" \
    "codex $CODEX_VERSION: the rollout's session_meta cwd is the launch directory"

  for _ in $(seq 1 180); do
    [ -e "$turnend" ] && break
    sleep 1
  done
  [ -e "$turnend" ] || fail "codex $CODEX_VERSION: the notify program never fired for the completed turn"
  for _ in $(seq 1 20); do
    [ -s "$notify_record" ] && break
    sleep 1
  done
  [ -s "$notify_record" ] ||
    fail "codex $CODEX_VERSION: the notify program reported nothing; it needs the pane's Herdr environment and the payload's thread-id"

  assert_equals "$want" "$(cat "$notify_record")" \
    "codex $CODEX_VERSION: the notify program and the launch watcher report the same session id"
  assert_equals "2" "$(tr '\037' ' ' <"$log" | grep -c -- "--agent-session-id $want")" \
    "codex $CODEX_VERSION: both reporters sent the id Codex named"
  printf 'ok - codex %s: the launch watcher and the notify program report the same session id\n' "$CODEX_VERSION"
}

test_real_codex_reports_one_agreeing_session_id

echo "# all fm-codex-session-report-live-e2e tests passed"
