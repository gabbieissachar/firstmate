#!/usr/bin/env bash
# The "done since the last roll" and /stow blocks bin/fm-roll-facts.sh prints
# for a second mate and for a home's own session (bin/fm-roll-done-lib.sh), and
# the three request texts that rely on them.
#
# What these pin, through the real commands (real status logs, backlog files,
# inbox records, git repositories, audit lines in the roll's format):
#   1. with a previous roll, the block lists what was recorded since it began and
#      nothing from before it, including a local-only landing of an older commit;
#   2. with none, it says so and lists the last 72 hours; a crewmate gets
#      neither block and keeps the lean case;
#   3. a main session and a leader rolling itself get the blocks from their own
#      request, a leader since the roll its parent recorded;
#   4. the second mate's, main session's and leader's requests each name the
#      block and the whole /stow and never the lean case;
#   5. a busy home's facts still fit one tool result, with the knowledge
#      destinations and budget report whole and each shortened list saying how
#      to see the rest.
# Nothing here reaches a real session: the main session is a stand-in process in
# a temporary home, and Herdr is a stub that answers reads only.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

unset CLAUDE_CODE_SESSION_ID CLAUDE_PID CLAUDE_PROJECT_DIR FM_TASK_INBOX FM_HOME FM_STATE_OVERRIDE \
  FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PENDING_REPLY_DIR_OVERRIDE TASKS_AXI_BACKEND TMUX TMUX_PANE
fm_git_identity fmtest fmtest@example.com
# Never this machine's own tasks-axi configuration.
export TASKS_AXI_BACKEND=markdown
TMP_ROOT=$(fm_test_tmproot fm-roll-done)

FACTS="$ROOT/bin/fm-roll-facts.sh"
PCTL="$ROOT/bin/fm-primary-control.sh"
CORR=0123456789abcdef
SID=roll-done-session
NOW=$(date +%s)
SINCE=$((NOW - 3600))
TODAY=$(date +%Y-%m-%d)

iso() {  # <epoch>
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

# A successful roll line in bin/fm-rollover.sh's audit format whose roll began
# at <start>.
audit_line() {  # <start> <id> <outcome> <note>
  printf 'ts=%s id=%s kind=secondmate outcome=%s verify=%s pct=40 tokens=1 window=1 old_session=a new_session=b new_tokens=1 cache=hit cache_age=1 secs=60 note_bytes=1 note=- score=- handoff=%s note_calls=- note_read_tokens=- note_write_tokens=- note_output_tokens=- model=- units_spent=- detail=id=%s outcome=restarted\n' \
    "$(($1 + 60))" "$2" "$3" "$([ "$3" = held ] && echo - || echo pass)" "$4" "$2"
}

commit_at() {  # <repo> <epoch> <subject>
  GIT_AUTHOR_DATE="@$2 +0000" GIT_COMMITTER_DATE="@$2 +0000" \
    git -C "$1" commit -q --allow-empty -m "$3" || fail "fixture: commit $3"
}

# Records of one home dated before and after SINCE.
seed_records() {  # <home>
  local home=$1 alpha=$1/projects/alpha old
  old=$((SINCE - 30 * 86400))
  mkdir -p "$home/state/inbox/handled" "$home/state/inbox/.replies" "$home/state/ask-records" \
    "$home/data/gone" "$home/config" "$home/projects"
  printf '7500\n' > "$home/config/startup-memory-budget"
  cat > "$home/data/backlog.md" <<BACKLOG
# Backlog

## In flight
- [ ] flying - Ship the flying fix (since $TODAY)
## Queued
- [ ] held1 - Pick the plan (since $TODAY) (hold: captain call) (hold-kind: captain)
- [ ] later - Tidy the notes (since $TODAY)
## Done
- [x] call1 - Name the release (done $TODAY)
  Captain hold set: 2026-01-01T00:00:00Z

  Resolution recorded by fm-captain-hold.
  Decision digest: abc
  Resolution mode: answered

  Captain decision:
  Call it amber
- [x] moot1 - Drop the old plan (done $TODAY)
  Resolution recorded by fm-captain-hold.
  Decision digest: def
  Resolution mode: reconciled

  Reconciliation evidence:
  The plan shipped without us
- [x] forge1 - Merge the parser (merged $TODAY)
  Resolution recorded by fm-captain-hold.
  Decision digest: ghi
  Resolution mode: forge-closed

  Reconciliation evidence:
  The merge request was merged
- [x] twice - Choose the colour (done $TODAY)
  Resolution recorded by fm-captain-hold.
  Decision digest: jkl
  Resolution mode: answered

  Captain decision:
  Blue after all

  Resolution recorded by fm-captain-hold.
  Decision digest: mno
  Resolution mode: released

  Captain decision:
  Wait a week
- [x] fresh - Fixed the flake (merged $TODAY)
- [x] stale - Old finished thing (done 2001-01-01)
BACKLOG
  cat > "$home/data/done-archive.md" <<ARCHIVE
# Done archive

## Archived $TODAY
- [x] pruned - Recently pruned item (reported $TODAY)
- [x] ancient - Long gone item (done 2001-01-01)
ARCHIVE
  printf 'done [at=%s]: old work before the roll\ndone [at=%s]: shipped the parser\nresolved [key=plan] [at=%s]: plan agreed\nworking [at=%s]: still typing\ndone [at=%s]: report at %s/gone/report.md\n' \
    "$((SINCE - 10))" "$((SINCE + 10))" "$((SINCE + 20))" "$((SINCE + 30))" "$((SINCE + 40))" "$home" \
    > "$home/state/task1.status"
  printf 'done [at=%s]: a torn down task finished\n' "$((SINCE + 50))" > "$home/data/gone/status.log"
  printf '{"v":1,"title":"Release card","cards":[{"key":"Z1","question":"Ship on Friday?"}]}\n' \
    > "$home/state/ask-records/ask-1.json"
  printf '{"at":"%s","event":"card_answered","key":"Z1","value":"too-early"}\n{"at":"%s","event":"card_answered","key":"Z1","value":"yes"}\n' \
    "$(iso $((SINCE - 100)))" "$(iso $((SINCE + 100)))" > "$home/state/ask-records/ask-1.events"
  printf 'id=n-new\nat=%s\nsource=cli\n--\nPlease look at the dashboard\n' "$(iso $((SINCE + 5)))" \
    > "$home/state/inbox/handled/n-new.note"
  printf 'id=n-old\nat=%s\nsource=cli\n--\nAn older note\n' "$(iso $((SINCE - 500)))" \
    > "$home/state/inbox/handled/n-old.note"
  printf 'id=n-new\nat=%s\nseq=1\n--\nLooked; it is fine\n' "$(iso $((SINCE + 6)))" \
    > "$home/state/inbox/.replies/n-new"

  git init -q -b main "$alpha"
  commit_at "$alpha" "$old" 'alpha: before the roll'
  # A branch committed long ago and landed on local main only now.
  git -C "$alpha" checkout -q -b fm/landed
  commit_at "$alpha" "$((old + 60))" 'alpha: old commit landed after the roll'
  git -C "$alpha" checkout -q main
  git -C "$alpha" merge -q --ff-only fm/landed
  git -C "$alpha" checkout -q -b fm/open
  git -C "$alpha" commit -q --allow-empty -m 'alpha: still on a branch'
  git -C "$alpha" checkout -q main
}

# mate_case <name>: a supervising home with one second mate, t1, whose request
# names NOTE and whose roll waits. Sets DIR, HOME_DIR, STATE, MATE, and NOTE.
mate_case() {
  DIR="$TMP_ROOT/$1"
  HOME_DIR="$DIR/home"
  STATE="$HOME_DIR/state"
  MATE="$DIR/mate"
  NOTE="$MATE/data/handoffs/next.md"
  mkdir -p "$STATE/rollover" "$HOME_DIR/config" "$HOME_DIR/data"
  git init -q -b main "$MATE"
  commit_at "$MATE" "$((NOW - 100 * 3600))" 'the mate home'
  printf '%s\n' '/state/' '/data/' '/config/' '/projects/' '/.fm-secondmate-home' '/.fm-secondmate-parent' \
    >> "$MATE/.git/info/exclude"
  mkdir -p "$MATE/state" "$MATE/data/handoffs"
  printf 't1\n' > "$MATE/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$HOME_DIR" > "$MATE/.fm-secondmate-parent"
  printf '%s\n' "$SID" > "$MATE/state/.lock-session"
  fm_write_secondmate_meta "$STATE/t1.meta" "$MATE" fmses:fm-t1 '' claude
  steer "Context rollover: your session has passed its context threshold; write $NOTE. corr=$CORR"
  bash -c '. "$1/bin/fm-roll-request-lib.sh"; fm_roll_wait_begin "$2" t1 "$3" 1' _ "$ROOT" "$STATE" "$NOTE" \
    || fail "fixture: could not record the waiting roll"
}

steer() {  # <text>
  FM_HOME="$HOME_DIR" bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write "$2" t1 "$3" >/dev/null' \
    _ "$ROOT" "$STATE" "$1" || fail "fixture: could not write the steering record"
}

mate_facts() {
  FM_HOME="$MATE" FM_TASK_INBOX="$STATE/t1.inbox" CLAUDE_CODE_SESSION_ID="$SID" "$FACTS" "$NOTE" 2>&1
}

test_a_mate_with_a_previous_roll() {
  local out
  mate_case rolled
  seed_records "$MATE"
  steer 'Please check the flake'
  mkdir -p "$STATE/t1.inbox/handled"
  mv "$STATE/t1.inbox/002.msg" "$STATE/t1.inbox/handled/002.msg" || fail "fixture: handle the steer"
  printf 'done [at=%s]: reported up to the parent\n' "$((SINCE + 60))" > "$STATE/t1.status"
  FM_HOME="$MATE" bash -c '
    . "$1/bin/fm-pending-reply-lib.sh"
    fm_pending_reply_create "$2" "$2/state" task1 "report the parser" >/dev/null || exit 1
    for rec in "$(fm_pending_reply_dir "$2/state")"/*; do
      fm_pending_reply_set "$rec" phase resolved && fm_pending_reply_set "$rec" resolved_epoch "$3"
    done' _ "$ROOT" "$MATE" "$((SINCE + 70))" || fail "fixture: could not resolve a pending reply"
  : > "$MATE/data/handoffs/prev.md"
  {
    audit_line "$((SINCE - 9000))" t1 restarted /old.md
    audit_line "$SINCE" t1 restarted "$MATE/data/handoffs/prev.md"
    audit_line "$((NOW - 60))" t1 held -
    audit_line "$((NOW - 30))" t2 restarted /other.md
  } > "$STATE/rollover/audit.log"

  out=$(mate_facts) || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "done since the last roll (since $(iso "$SINCE"), when your last roll began; its note: $MATE/data/handoffs/prev.md):" \
    "since must be the start of the newest roll that happened"
  assert_contains "$out" "call1: Call it amber (answered)" "a resolved captain hold must be listed"
  assert_contains "$out" "captain calls answered (not those that released a task still open" "the list must say what it leaves out"
  assert_contains "$out" "moot1 - Drop the old plan" "a call closed on evidence is still closed work"
  assert_not_contains "$out" "The plan shipped without us" "reconciliation evidence is not the captain's answer"
  assert_not_contains "$out" "The merge request was merged" "a pull request event is not the captain's answer"
  assert_contains "$out" "twice: Blue after all (answered)" "the newest record, written first, is the one that stands"
  assert_not_contains "$out" "Wait a week" "an older record must not replace the newest one"
  assert_contains "$out" "Z1=yes: Release card - Ship on Friday?" "a card answered since must be listed"
  assert_not_contains "$out" "too-early" "a card answered before the roll must not be listed"
  assert_contains "$out" "fresh - Fixed the flake (merged $TODAY)" "a closed item must be listed"
  assert_contains "$out" "pruned - Recently pruned item (reported $TODAY)" "a pruned done item must be listed"
  assert_not_contains "$out" "Old finished thing" "an old closed item must not be listed"
  assert_not_contains "$out" "Long gone item" "an old archived item must not be listed"
  assert_contains "$out" "task1: done: shipped the parser" "a done event since must be listed"
  assert_contains "$out" "task1: resolved [key=plan]: plan agreed" "a resolved event since must be listed"
  assert_contains "$out" "gone: done: a torn down task finished" "an archived status log must be read"
  assert_contains "$out" "t1: done: reported up to the parent" "the mate's own events must be listed"
  assert_not_contains "$out" "old work before the roll" "an earlier event must not be listed"
  assert_contains "$out" "report at ${MATE#/}/gone/report.md" "a path that is gone must lose its leading slash"
  assert_contains "$out" "captain note n-new: Please look at the dashboard" "a handled note must be listed"
  assert_not_contains "$out" "An older note" "an older note must not be listed"
  assert_contains "$out" "you replied to note n-new: Looked; it is fine" "a reply must be listed"
  assert_contains "$out" "message from your supervisor, handled: Please check the flake" "a handled steer must be listed"
  assert_not_contains "$out" "handled: Context rollover" "the rollover request is not a handled message"
  assert_contains "$out" "task1 answered your request: report the parser" "a resolved reply must be listed"
  assert_contains "$out" "projects/alpha, landed on local main (1, from any source):" "what landed since must be counted"
  assert_contains "$out" "alpha: old commit landed after the roll" "a landing of an older commit must be listed"
  assert_not_contains "$out" "alpha: before the roll" "an earlier landing must not be listed"
  assert_contains "$out" "fm/open (1 not on main, newest: " "a branch with newer commits must be listed"

  assert_contains "$out" "for your /stow pass (already gathered; do not look up again what is printed here):" "the stow block must be printed"
  assert_contains "$out" "flying - Ship the flying fix" "open work must be listed"
  assert_contains "$out" "held1 - Pick the plan" "a captain-held item must be listed"
  assert_contains "$out" "later - Tidy the notes" "a queued item must be listed"
  assert_contains "$out" "data/learnings.md (absent)" "knowledge destinations must say what exists"
  assert_contains "$out" "role=secondmate" "the memory budget report must be the mate's own"
  assert_contains "$out" "budget_status=within-budget" "the memory budget report must be included"
  assert_contains "$out" "note case: full (" "a mate always writes the full note"
  assert_not_contains "$out" "note case: lean" "a mate never gets the lean case"
  pass "facts: a mate sees what was recorded since its last roll, and what its stow needs"
}

test_without_a_previous_roll() {
  local out
  mate_case first
  printf 'done [at=%s]: inside the window\ndone [at=%s]: outside the window\n' \
    "$((NOW - 70 * 3600))" "$((NOW - 80 * 3600))" > "$MATE/state/task1.status"
  out=$(mate_facts) || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "done since the last roll (no previous roll on record for this session, so the last 72 hours, since " \
    "a first roll must say there is no previous one"
  assert_contains "$out" "inside the window" "an event inside the window must be listed"
  assert_not_contains "$out" "outside the window" "an event before the window must not be listed"
  assert_contains "$out" "captain calls answered (not those that released a task still open: their records carry no time): none" "an empty list must say none"
  assert_contains "$out" "work items closed (by date, so some closed on " "the closed list names its date rule"
  assert_contains "$out" "commits: none" "no commit must be said"
  assert_contains "$out" "note case: full (" "a quiet mate still writes the full note"
  assert_not_contains "$out" "note case: lean" "a quiet mate never gets the lean case"
  pass "facts: with no previous roll the block says so and reads a bounded window"
}

test_a_crewmate_is_unchanged() {
  local out
  mate_case worker
  fm_write_meta "$STATE/t1.meta" kind=ship "worktree=$MATE" harness=claude
  printf '{"session_id":"%s","transcript_path":"/nonexistent","background_tasks":[],"session_crons":[]}' "$SID" \
    | "$ROOT/bin/fm-ctx-gauge.sh" stop "$STATE"
  out=$(mate_facts) || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "note case: lean (clean working copy, nothing running, no open decision or reply)" \
    "a quiet crewmate keeps the lean case"
  assert_not_contains "$out" "done since the last roll" "a crewmate gets no done block"
  assert_not_contains "$out" "for your /stow pass" "a crewmate gets no stow block"
  pass "facts: a crewmate gets neither block"
}

# A home with far more of everything than fits, and a long first part.
seed_busy_home() {  # <home> <state>
  local home=$1 i long
  long='with a title long enough that a whole list of these items cannot fit in the space the block has'
  seed_records "$home"
  {
    printf '# Backlog\n\n## In flight\n'
    for i in $(seq 1 40); do printf -- '- [ ] flight%s - Ship fix %s, %s (since %s)\n' "$i" "$i" "$long" "$TODAY"; done
    printf '## Queued\n'
    for i in $(seq 1 40); do
      printf -- '- [ ] ask%s - Pick plan %s, %s (since %s) (hold: captain call) (hold-kind: captain)\n' "$i" "$i" "$long" "$TODAY"
    done
    for i in $(seq 1 30); do printf -- '- [ ] wait%s - Tidy %s, %s (since %s)\n' "$i" "$i" "$long" "$TODAY"; done
    printf '## Done\n'
    for i in $(seq 1 40); do printf -- '- [x] shut%s - Closed %s, %s (done %s)\n' "$i" "$i" "$long" "$TODAY"; done
  } > "$home/data/backlog.md"
  # Long task lines, open decisions, and uncommitted paths make the facts before
  # the two blocks nearly fill a result by themselves.
  for i in $(seq 1 30); do
    printf 'done [at=%s]: event %s %s %s\nneeds-decision [key=pick%s]: choose %s %s\n' \
      "$((SINCE + 100 + i))" "$i" "$long" "$long" "$i" "$long" "$long" > "$home/state/busy$i.status"
    fm_write_meta "$home/state/busy$i.meta" kind=ship "worktree=$home" harness=claude
  done
  for i in $(seq 1 45); do : > "$home/uncommitted-$i-$(printf '%0200d' 0)"; done
}

test_a_busy_home_fits_one_result() {
  local out size list
  mate_case busy
  seed_busy_home "$MATE"
  printf 'Memory layering\n' > "$MATE/data/captain.md"
  out=$(mate_facts) || fail "facts failed"$'\n'"$out"
  size=$(printf '%s\n' "$out" | wc -c)
  [ "$size" -le 29000 ] || fail "the facts must fit one tool result, got $((size)) bytes"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | sed -n '1,/^done since the last roll/p' | wc -c)" -ge 18000 ] \
    || fail "fixture: the facts before the blocks must be long enough to squeeze them"
  assert_contains "$out" "working copy: $MATE" "the first part must still be printed"
  assert_contains "$out" "data/learnings.md (absent)" "the knowledge destinations must never be cut"
  printf '%s\n' "$out" | grep -qx '    declared memory tiers: a Memory layering section in data/captain.md - read it first' \
    || fail "a declared memory tier must never be cut"$'\n'"$out"
  assert_contains "$out" "budget_status=" "the budget report must never be cut"
  for list in in_flight held queued 'done'; do
    assert_contains "$out" " more: bin/fm-tasks-axi.sh list --state $list" "a shortened list must say how to see the $list rest"
  done
  for list in 'open work, in flight:' 'held for the captain:' 'queued, not held:' 'commits:'; do
    assert_contains "$out" "  $list" "every list must keep its title"
  done
  assert_contains "$out" "flight1 - Ship fix 1," "a shortened open list must still show its first items"
  assert_contains "$out" "ask1 - Pick plan 1," "a shortened captain list must still show its first items"
  assert_contains "$out" "alpha: old commit landed after the roll" "what landed must not be crowded out"
  assert_contains "$out" "Z1=yes: Release card" "the captain's answer must not be crowded out"
  pass "facts: a busy home's blocks share one result and say what they left out"
}

# --- a main session and a leader rolling itself ---------------------------------

# A Herdr that answers only the reads registration and the identity check make;
# anything that would type into a pane fails.
make_herdr() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --session) shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
case "${1:-} ${2:-}" in
  'status --json') printf '{"server":{"running":true}}\n' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1"}}}\n' "$3" ;;
  'agent get')
    printf '{"result":{"agent":{"agent":"claude","agent_status":"idle","pane_id":"%s","agent_session":{"kind":"id","value":"%s"}}}}\n' \
      "$3" "$FM_FAKE_SID" ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude","argv":["claude"]}]}}}\n' \
      "$4" "$(cat "$D/shell-pid")" "$(cat "$D/agent-pid")" ;;
  *) printf '%s\n' "$*" >> "$D/refused"; exit 1 ;;
esac
SH
  chmod +x "$1/fakebin/herdr"
}

# primary_case <name>: a temporary home whose stand-in Claude process holds the
# lock, registers, and writes one rollover request. Sets DIR, HOME_DIR, NOTE,
# and REQUEST (the request text).
primary_case() {  # <name> [leader]
  local out
  DIR="$TMP_ROOT/$1"
  HOME_DIR="$DIR/home"
  NOTE="$DIR/handoffs/next.md"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$DIR/fake" "$DIR/handoffs"
  if [ "${2:-}" = leader ]; then
    mkdir -p "$DIR/parent/state/rollover" "$DIR/parent/config" "$DIR/parent/data"
    printf 'leader-sm\n' > "$HOME_DIR/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$DIR/parent" > "$HOME_DIR/.fm-secondmate-parent"
    : > "$HOME_DIR/config/rollover-primary-leader"
  fi
  make_herdr "$DIR"
  printf '7500\n' > "$HOME_DIR/config/startup-memory-budget"
  fm_git_init_commit "$DIR/ws" >/dev/null
  printf '%s\n' "$SID" > "$HOME_DIR/state/.lock-session"
  printf '%s' "$$" > "$DIR/fake/shell-pid"
  # The inner script expands in the stand-in process, not here.
  # shellcheck disable=SC2016
  out=$(env -u HERDR_PANE_ID -u HERDR_SESSION PATH="$DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" \
    FM_FAKE_DIR="$DIR/fake" FM_FAKE_SID="$SID" FM_BACKEND_HERDR_BIN="$DIR/fakebin/herdr" \
    HERDR_ENV=1 HERDR_PANE_ID=w1:p1 "HERDR_SESSION=fm-test-rolldone-$$" HERDR_WORKSPACE_ID=w1 HERDR_TAB_ID=w1:t1 \
    CLAUDE_CODE_SESSION_ID="$SID" bash -c '
      exec -a claude bash -c '\''
        export CLAUDE_PID=$$
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        printf "%s" "$$" > "$FM_FAKE_DIR/agent-pid"
        "$1" register --worktree "$2" && "$1" request --corr preq0001 --handoff "$3"
        rc=$?
        exit "$rc"
      '\'' _ "$@"' _ "$PCTL" "$DIR/ws" "$NOTE" 2>&1) || fail "fixture: request failed"$'\n'"$out"
  REQUEST=$(cat "$HOME_DIR/state/rollover/primary-request.md")
  bash -c '. "$1/bin/fm-roll-request-lib.sh"; fm_roll_wait_begin "$2" .primary "$3" 1' \
    _ "$ROOT" "$HOME_DIR/state" "$NOTE" || fail "fixture: could not record the waiting roll"
}

# The facts command the request names, run as it is written.
request_facts() {
  local command
  command=$(sed -n 's/^1\. Run this once: //p' "$HOME_DIR/state/rollover/primary-request.md")
  [ -n "$command" ] || fail "the request names no facts command"$'\n'"$REQUEST"
  env CLAUDE_CODE_SESSION_ID="$SID" bash -c "$command" 2>&1
}

assert_request_keeps_the_capture() {  # <text> <who>
  assert_contains "$1" 'a "done since the last roll" block' "$2: the request must name the block"
  assert_contains "$1" "Run the whole /stow skill: every pass" "$2: the request must ask for the whole stow"
  assert_contains "$1" 'Under a heading "## Done since the last roll"' "$2: the document must record what was done"
  assert_contains "$1" "Write it in full every time, even when nothing is open." "$2: the full document every time"
  ! printf '%s\n' "$1" | grep -qiw 'lean' || fail "$2: the request must never offer the lean case"$'\n'"$1"
}

test_the_mate_request() {
  local text
  text=$(bash -c '. "$1/bin/fm-secondmate-restart-lib.sh"; fm_secondmate_rollover_request /m/data/handoffs/n.md "" 0' _ "$ROOT")
  assert_request_keeps_the_capture "$text" "leader rolled by its parent"
  pass "request text: a mate's names the block and the whole stow, never the lean case"
}

test_a_main_session() {
  local out
  primary_case main
  assert_request_keeps_the_capture "$REQUEST" "main session"
  seed_records "$HOME_DIR"
  mkdir -p "$HOME_DIR/state/rollover"
  printf 'ts=%s id=primary outcome=cleared verify=pass pct=40 tokens=1 window=1 old_session=a new_session=b new_tokens=1 cache=hit cache_age=1 secs=60 handoff=%s note_calls=6 note_read_tokens=1 note_write_tokens=1 note_output_tokens=1 model=- units_spent=- detail=done\n' \
    "$((SINCE + 60))" "$DIR/handoffs/prev.md" > "$HOME_DIR/state/rollover/audit.log"
  out=$(request_facts) || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "done since the last roll (since $(iso "$SINCE"), when your last roll began; its note: ${DIR#/}/handoffs/prev.md):" \
    "since must come from this home's own audit log, and a missing note loses its leading slash"
  assert_contains "$out" "task1: done: shipped the parser" "the main session's task events must be listed"
  assert_contains "$out" "fresh - Fixed the flake" "the main session's closed items must be listed"
  assert_contains "$out" "role=primary" "the budget report must be the main home's own"
  assert_contains "$out" "note case: full (" "a main session always writes the full note"
  assert_absent "$DIR/fake/refused" "nothing may type into or change a pane"
  pass "request text and facts: a main session gets the block and the whole stow"
}

test_a_leader_rolling_itself() {
  local out
  primary_case leader leader
  assert_request_keeps_the_capture "$REQUEST" "leader rolling itself"
  audit_line "$SINCE" leader-sm restarted /by-parent.md > "$DIR/parent/state/rollover/audit.log"
  mkdir -p "$HOME_DIR/state/rollover"
  printf 'ts=%s id=primary outcome=cleared verify=pass secs=60 handoff=/own-older.md detail=done\n' \
    "$((SINCE - 5000))" > "$HOME_DIR/state/rollover/audit.log"
  printf 'done [at=%s]: the leader reported up\n' "$((SINCE + 60))" > "$DIR/parent/state/leader-sm.status"
  out=$(request_facts) || fail "facts failed"$'\n'"$out"
  assert_contains "$out" "done since the last roll (since $(iso "$SINCE"), when your last roll began; its note: by-parent.md):" \
    "the newer roll the parent recorded must win"
  assert_contains "$out" "leader-sm: done: the leader reported up" "the leader's events in its parent home must be listed"
  assert_contains "$out" "role=secondmate" "the budget report must be the leader's own"
  pass "request text and facts: a leader rolling itself reads both roll records"
}

test_a_mate_with_a_previous_roll
test_without_a_previous_roll
test_a_busy_home_fits_one_result
test_a_crewmate_is_unchanged
test_the_mate_request
test_a_main_session
test_a_leader_rolling_itself
