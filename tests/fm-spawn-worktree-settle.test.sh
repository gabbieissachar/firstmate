#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop (bin/fm-spawn.sh, the `for _ in $(seq 1 60)` loop after `treehouse get`).
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
#
# The same loop has a second transient to survive: `treehouse get` reports the
# REPOSITORY's primary checkout as its own cwd while it is still preparing a
# slot. From a linked spawning home that path is not the project, so a poll
# comparing only against the project adopted it and the isolation guard then
# refused the launch. The cases below cover both the transient and the pane
# that never leaves the primary at all.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home proj wt stale fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise settled-worktree detection for $id.

## Firstmate spec
Record only the pane's stable worktree.
EOF
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads"
}

read_settle_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS <<EOF
$1
EOF
}

run_settle_spawn() {
  local id=$1
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
}

# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read costs exactly
# one confirming read - not a whole extra polling cycle on top of it. Counting
# the pane reads measures the loop itself; wall-clock time would fold in every
# other cost of a spawn (fetch, trust registration) and drift with the machine.
test_already_settled_pane_costs_one_confirm_read() {
  local rec id out status reads
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  reads=$(cat "$COUNTFILE")
  [ "$reads" -eq 2 ] || fail "already-settled pane took $reads reads to confirm - expected the first read plus one confirmation"
  pass "an already-settled pane confirms on the next read, not a whole extra cycle"
}

# make_primary_case <name> <id> <stale_reads> builds the linked-home shape: the
# spawning project is itself a LINKED worktree of the repository, and the path
# the pane transiently reports is that repository's PRIMARY checkout. `treehouse
# get` reports the repository it is preparing a slot from as its own cwd while
# it is still fetching and checking out, so the pane reads the primary for the
# first seconds. The primary is not the spawning project, so a poll that only
# compares against the project accepts it as the worktree, and the isolation
# guard then refuses the launch even though treehouse went on to enter a real
# slot. The settled path is a second linked worktree of the same repository.
make_primary_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home primary proj wt fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  primary="$case_dir/primary"
  proj="$case_dir/mate"
  wt="$case_dir/slot"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$primary" "$proj" "mate-$name"
  git -C "$primary" worktree add --quiet -b "slot-$name" "$wt"
  fm_test_spawn_brief "$home" "$id" "Exercise primary-checkout transient detection for $id."
  printf '%s\n' "$case_dir|$home|$proj|$wt|$primary|$fakebin|$countfile|$stale_reads"
}

# The exact incident: the pane reports the repository primary for the first
# reads, then settles into the slot treehouse actually created. The primary must
# never be adopted as the worktree, so the spawn lands on the settled slot.
test_transient_primary_checkout_is_not_accepted() {
  local rec id out status
  id=settle-primary-transient-z3
  rec=$(make_primary_case settle-primary-transient "$id" 3)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane leaves the primary checkout"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the repository primary checkout as the worktree"
  pass "a transient primary-checkout pane read is not accepted as the worktree"
}

# A pane that never leaves the primary checkout must still fail at the deadline
# rather than waiting forever or recording the primary.
test_primary_checkout_that_never_settles_fails_at_the_deadline() {
  local rec id out status
  id=settle-primary-stuck-z4
  rec=$(make_primary_case settle-primary-stuck "$id" 100000)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a pane that never left the primary checkout"$'\n'"$out"
  assert_contains "$out" "did not enter an isolated worktree" \
    "spawn did not explain that the pane never reached an isolated worktree"
  assert_contains "$out" "$STALE_DIR" \
    "the refusal did not name the path the pane kept reporting"
  assert_contains "$out" "repository's primary checkout" \
    "the refusal did not say why that path was rejected"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "a pane stuck on the primary checkout fails loudly at the deadline"
}

# --- launch-send readiness gate ---------------------------------------------
#
# A settled cwd is not a settled SHELL. `treehouse get`'s cd satisfies the poll
# above while its nested interactive shell is still sourcing startup files, and
# during that window a foreground child holds the pane's tty in canonical mode,
# whose input queue is capped at MAX_INPUT (1024 bytes on darwin). A launch
# command over that cap is silently truncated and partly re-spliced there, so the
# separate Enter submits a fragment with unbalanced quoting and no agent ever
# starts. bin/fm-spawn.sh therefore probes for a shell prompt before an
# over-budget launch send.
#
# The probe yields two signals, and these cases drive them apart: a tty echoes
# the probe's command line immediately (a real pane is carrying our keystrokes),
# while only a shell that RAN it renders the marker (the prompt is back).
#
# make_gate_fakebin <dir> <mode> builds a fake tmux whose capture-pane answers:
#   ready  - renders the probe's marker, as a shell at its prompt would
#   echo   - renders the probe's command line only, as a live pane whose shell
#            has not taken its prompt does
#   blind  - renders NOTHING at all, as a backend whose capture is unavailable
#            does. This, and only this, is what lets the gate step aside.
#   no-echo - renders unrelated canned text but never our keystrokes, as a live
#            pane whose tty is held by a foreground child with echo disabled
#            does. Observable, and never ready.
#   slow   - echoes immediately but renders the marker only after
#            FM_FAKE_READY_AFTER captures, as a healthy shell with a slow
#            startup does
# It also logs every send-keys payload so a test can prove whether the launch
# command was sent at all.
make_gate_fakebin() {
  local dir=$1 mode=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
MODE=$mode
SH
  cat >> "$fakebin/tmux" <<'SH'
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  capture-pane)
    # An unobservable pane renders nothing whatsoever.
    [ "$MODE" = blind ] && exit 0
    # Raw non-breaking-space BYTES and nothing else. Deliberately the bytes
    # rather than any prose stand-in, because the bytes are what a locale's
    # [[:space:]] classifies, and that classification is the thing under test.
    [ "$MODE" = nbsp ] && { printf '\302\240\302\240\n'; exit 0; }
    printf 'canned pane text that is not our keystrokes\n'
    # Visible, but its tty never carries our keystrokes back.
    [ "$MODE" = no-echo ] && exit 0
    [ -s "${FM_FAKE_PROBE_FILE:?}" ] || exit 0
    # The echoed command line, exactly as a tty would show it.
    cat "$FM_FAKE_PROBE_FILE"
    # Only a shell that ran it produces the rendered marker.
    case "$MODE" in
      ready) ;;
      slow)
        printf 'x\n' >> "${FM_FAKE_CAPTURE_COUNT:?}"
        [ "$(wc -l < "$FM_FAKE_CAPTURE_COUNT")" -ge "${FM_FAKE_READY_AFTER:-5}" ] || exit 0
        ;;
      *) exit 0 ;;
    esac
    sed -n "s/.*'\\(FM-SPAWN-PROMPT-\\)' '\\([^']*\\)'.*/\\1\\2/p" "$FM_FAKE_PROBE_FILE"
    exit 0
    ;;
  send-keys)
    shift
    skip_next=
    for a in "$@"; do
      if [ -n "$skip_next" ]; then skip_next=; continue; fi
      case "$a" in
        -t) skip_next=1; continue ;;
        -l) continue ;;
        Enter|C-m) continue ;;
      esac
      printf '%s\n' "$a" >> "${FM_FAKE_LAUNCH_LOG:?}"
      case "$a" in
        *FM-SPAWN-PROMPT-*) printf '%s\n' "$a" >> "${FM_FAKE_PROBE_FILE:?}" ;;
      esac
    done
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# make_gate_case <name> <id> <mode> -> case record
# <name> <id> <mode> [dir-name]: dir-name defaults to name, and exists so a case
# can put non-ASCII into every absolute path the launch line interpolates while
# the git branch below stays ASCII.
make_gate_case() {
  local name=$1 id=$2 mode=$3 dir_name=${4:-$1} harness=${5:-codex} case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$dir_name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_gate_fakebin "$case_dir/fake" "$mode")
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id" "Exercise the launch-send readiness gate for $id."
  fm_test_fake_sleep_noop "$fakebin"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_gate_record() {
  IFS='|' read -r GATE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
  PROBE_FILE="$GATE_DIR/probe-echo"
  LAUNCH_LOG="$GATE_DIR/launch.log"
  CAPTURE_COUNT="$GATE_DIR/capture-count"
  : > "$PROBE_FILE"
  : > "$LAUNCH_LOG"
  : > "$CAPTURE_COUNT"
}

# <id> [safe-bytes]: a tiny budget makes the gate engage for any launch line, so
# these cases pin the gate itself rather than one harness template's byte count.
# The literal `default` leaves FM_SPAWN_TTY_SAFE_BYTES unset instead, which is
# how the two cases at the end of this file drive the REAL shipped budget
# against a real harness template's real launch line.
run_gate_spawn() {
  local id=$1 safe=${2:-1}
  local -a budget=()
  [ "$safe" = default ] || budget=(FM_SPAWN_TTY_SAFE_BYTES="$safe")
  [ -z "${FM_TEST_CONTROL_LOCALE:-}" ] || budget+=(LC_ALL="$FM_TEST_CONTROL_LOCALE")
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_PROBE_FILE="$PROBE_FILE" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_CAPTURE_COUNT="$CAPTURE_COUNT" FM_FAKE_READY_AFTER="${READY_AFTER:-5}" \
    ${budget[@]+"${budget[@]}"} FM_SPAWN_PROMPT_POLLS=12 \
    FM_SPAWN_PROMPT_INTERVAL=0 FM_SPAWN_PROMPT_UNREADABLE_READS=3 \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
}

# Anchored on the brief handoff every harness template carries, not on one
# harness's approval flags: those flags have gone stale in assertions before, and
# what these cases need to know is only whether the launch command was sent.
launch_line_was_sent() {
  grep -q 'encode launch-brief' "$LAUNCH_LOG"
}

# A pane whose shell reaches its prompt is what the gate waits for, and the
# launch command must then be sent exactly as before.
test_launch_send_proceeds_once_the_shell_reaches_its_prompt() {
  local rec id out status
  id=gate-ready-z5
  rec=$(make_gate_case gate-ready "$id" ready)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane shell reaches its prompt"$'\n'"$out"
  launch_line_was_sent || fail "the launch command was never sent"$'\n'"$(cat "$LAUNCH_LOG")"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the worktree"
  pass "an over-budget launch command is sent once the pane shell reaches its prompt"
}

# The bug this gate exists for: a live pane that echoes our keystrokes but whose
# shell never takes its prompt must refuse, never send into a tty that truncates.
test_launch_send_refuses_a_pane_that_never_reaches_a_prompt() {
  local rec id out status
  id=gate-echo-only-z6
  rec=$(make_gate_case gate-echo-only "$id" echo)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn sent the launch command into a pane with no shell prompt"$'\n'"$out"
  assert_contains "$out" "never reached its own prompt" \
    "the refusal did not say the pane shell never reached its prompt"
  if launch_line_was_sent; then
    fail "the launch command was sent despite the refusal"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  assert_grep 'never reached its own prompt' "$HOME_DIR/state/$id.status" \
    "the refusal was not recorded as a failure firstmate can see"
  pass "a live pane whose shell never reaches a prompt refuses instead of corrupting the launch"
}

# A pane this guard cannot see AT ALL proves nothing about its shell, so the gate
# steps aside and the send stays exactly as it was before this guard. Only an
# empty capture earns that: see the case below for the pane it can see.
test_launch_send_proceeds_when_the_pane_cannot_be_observed() {
  local rec id out status
  id=gate-blind-z7
  rec=$(make_gate_case gate-blind "$id" blind)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should proceed when the pane cannot be observed"$'\n'"$out"
  launch_line_was_sent || fail "the launch command was never sent"$'\n'"$(cat "$LAUNCH_LOG")"
  pass "a pane that never shows our keystrokes steps the gate aside rather than denying the spawn"
}

# The gate is scoped to sends that can exceed the tty cap. A launch line inside
# the budget is already safe in canonical mode, so it must not pay for a probe -
# proven by the same unready pane that refuses above.
test_launch_send_inside_the_budget_skips_the_gate() {
  local rec id out status
  id=gate-under-budget-z8
  rec=$(make_gate_case gate-under-budget "$id" echo)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id" 999999)
  status=$?
  expect_code 0 "$status" "a launch line inside the tty budget should not be gated"$'\n'"$out"
  launch_line_was_sent || fail "the launch command was never sent"$'\n'"$(cat "$LAUNCH_LOG")"
  if grep -q 'FM-SPAWN-PROMPT-' "$LAUNCH_LOG"; then
    fail "an under-budget launch send probed the pane anyway"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  pass "a launch line inside the tty budget is sent without probing the pane"
}

# The hole this closes: a pane whose capture WORKS but whose tty never echoes -
# a foreground child holding it with echo disabled - is observable, not
# unobservable. Reading it as unobservable stepped the gate aside and handed the
# oversized launch to exactly the canonical-mode tty the gate exists to avoid.
test_launch_send_refuses_a_pane_it_can_see_but_that_never_echoes() {
  local rec id out status
  id=gate-no-echo-z10
  rec=$(make_gate_case gate-no-echo "$id" no-echo)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || \
    fail "a visible pane that never echoed our keystrokes was treated as unobservable"$'\n'"$out"
  if launch_line_was_sent; then
    fail "the launch command was sent into a pane with no shell prompt"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  assert_grep 'never reached its own prompt' "$HOME_DIR/state/$id.status" \
    "the refusal was not recorded as a failure firstmate can see"
  pass "a pane the gate can see but that never echoes refuses instead of stepping aside"
}

# The refusal is terminal and no caller retries it, so the budget has to be wide
# enough for a healthy shell on a loaded machine. A startup that takes most of
# the budget must still end in an ordinary spawn, not a refusal.
test_launch_send_waits_through_a_slow_but_healthy_shell_startup() {
  local rec id out status READY_AFTER captures
  id=gate-slow-z11
  READY_AFTER=9
  rec=$(make_gate_case gate-slow "$id" slow)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id")
  status=$?
  expect_code 0 "$status" "a slow but healthy shell should be waited for, not refused"$'\n'"$out"
  launch_line_was_sent || fail "the launch command was never sent"$'\n'"$(cat "$LAUNCH_LOG")"
  captures=$(wc -l < "$CAPTURE_COUNT" | tr -d ' ')
  [ "$captures" -ge "$READY_AFTER" ] || \
    fail "the gate did not wait through the slow startup (captures=$captures)"
  pass "a shell that is slow but healthy is waited for within the prompt budget"
}

# FM_SPAWN_TTY_SAFE_BYTES is a BYTE budget and `${#LAUNCH}` counts CHARACTERS.
# Under a UTF-8 locale the two diverge the moment anything non-ASCII reaches the
# launch line, and the brief, state, home, and worktree paths interpolated into
# it are absolute host paths with no ASCII restriction. A character check
# therefore waves an oversized launch straight into the canonical-mode cap.
#
# The budget is taken from the launch line fm-spawn actually sent, so this pins
# the real measurement rather than a guess at it: set to exactly the CHARACTER
# count, a character check cannot fire (chars > chars is false) while a byte
# check must (bytes > chars, because the path is multibyte).
test_launch_send_gate_measures_bytes_not_characters() {
  local pad rec id_measure id_enforce dir_a dir_b out status launch chars bytes

  pad=$(printf '\xc3\xa9%.0s' $(seq 1 200))
  dir_a="gate-mb-a-$pad"
  dir_b="gate-mb-b-$pad"
  id_measure=gate-mb-measure-z9
  id_enforce=gate-mb-enforce-z9
  # The measured budget only transfers if both runs build a launch line of the
  # same length, so the two cases differ by ASCII of identical width.
  [ "${#dir_a}" -eq "${#dir_b}" ] || fail "multibyte case dirs must be the same length"
  [ "${#id_measure}" -eq "${#id_enforce}" ] || fail "multibyte case ids must be the same length"

  # Measure: a budget nothing can exceed, so the launch line is sent and logged.
  rec=$(make_gate_case gate-mb-a "$id_measure" ready "$dir_a")
  read_gate_record "$rec"
  out=$(run_gate_spawn "$id_measure" 999999)
  status=$?
  expect_code 0 "$status" "the measuring spawn should succeed"$'\n'"$out"
  launch=$(grep 'encode launch-brief' "$LAUNCH_LOG" | head -1)
  [ -n "$launch" ] || fail "no launch line was logged to measure"
  chars=${#launch}
  bytes=$(printf '%s' "$launch" | LC_ALL=C wc -c | tr -d ' ')
  [ "$bytes" -gt "$chars" ] || \
    fail "the multibyte path never reached the launch line (chars=$chars bytes=$bytes)"

  # Enforce: the same launch line, a budget equal to its CHARACTER count, and a
  # pane whose shell never reaches a prompt.
  rec=$(make_gate_case gate-mb-b "$id_enforce" echo "$dir_b")
  read_gate_record "$rec"
  out=$(run_gate_spawn "$id_enforce" "$chars")
  status=$?
  [ "$status" -ne 0 ] || \
    fail "a $bytes-byte launch cleared a $chars-byte budget: the gate is counting characters"$'\n'"$out"
  if launch_line_was_sent; then
    fail "the oversized launch was sent despite the refusal"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  assert_contains "$out" "$bytes-byte" \
    "the refusal did not report the launch size in bytes"
  pass "the launch-send gate measures the launch in bytes, not characters"
}

# The cases above force the budget, so none of them proves the SHIPPED budget
# engages for a real harness template. These two drive the real default against
# real launch lines, from opposite sides, on a pane whose shell never reaches a
# prompt - so each outcome is decided purely by the launch line's own size.
#
# Measured on this suite's paths against the 768 default: claude 1162 bytes,
# codex 609, opencode 413. Claude and opencode sit a comfortable distance either
# side, but codex clears the budget by only about 160 bytes, and the temp paths
# interpolated into these lines grow with TMPDIR. If codex ever crosses, the
# short-side case below fails on its own premise rather than on the gate, and
# the refusal it prints names the measured byte count, which is what says so.
test_default_budget_gates_a_real_default_harness_launch() {
  local rec id out status
  id=gate-default-long-z12
  rec=$(make_gate_case gate-default-long "$id" echo gate-default-long claude)
  read_gate_record "$rec"

  out=$(run_gate_spawn "$id" default)
  status=$?
  [ "$status" -ne 0 ] || \
    fail "the shipped budget did not gate a real default-harness launch"$'\n'"$out"
  if launch_line_was_sent; then
    fail "the launch command was sent despite the refusal"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  grep -q 'FM-SPAWN-PROMPT-' "$LAUNCH_LOG" || \
    fail "the gate never probed the pane at the shipped budget"$'\n'"$(cat "$LAUNCH_LOG")"
  assert_contains "$out" "never reached its own prompt" \
    "the refusal did not name the unready shell"
  pass "the shipped budget gates a real default-harness launch line"
}

# The other side, and the reason the budget is not simply zero: a launch line
# that is naturally safe must not pay for a probe, and must still be sent even
# though this pane's shell never reaches a prompt.
#
# Run over every harness whose template is naturally under the shipped budget,
# not just one: each is a separate template whose byte count can drift across the
# budget on its own, and the claim being made is that a short launch stays
# byte-identical to the pre-gate behaviour for all of them.
test_default_budget_leaves_a_naturally_short_launch_ungated() {
  local rec id out status harness sent_bytes n=0
  for harness in codex opencode; do
    n=$((n + 1))
    id="gate-default-short-$harness-z13"
    rec=$(make_gate_case "gate-default-short-$harness" "$id" echo \
      "gate-default-short-$harness" "$harness")
    read_gate_record "$rec"

    out=$(run_gate_spawn "$id" default)
    status=$?
    expect_code 0 "$status" "a naturally short $harness launch line should not be gated"$'\n'"$out"
    launch_line_was_sent || \
      fail "the $harness launch command was never sent"$'\n'"$(cat "$LAUNCH_LOG")"
    if grep -q 'FM-SPAWN-PROMPT-' "$LAUNCH_LOG"; then
      fail "a naturally short $harness launch probed the pane anyway"$'\n'"$(cat "$LAUNCH_LOG")"
    fi
    # An absent probe alone does not say the line was SHORT, only that the gate
    # did not fire. Measure the launch line the same way the gate does, in bytes
    # under LC_ALL=C, so this case states the premise it depends on instead of
    # assuming it. The recorded line carries a trailing newline the gate never
    # sees, hence the -1.
    sent_bytes=$(grep 'encode launch-brief' "$LAUNCH_LOG" | LC_ALL=C wc -c | tr -d ' ')
    sent_bytes=$((sent_bytes - 1))
    [ "$sent_bytes" -le 768 ] || \
      fail "the $harness launch line measured $sent_bytes bytes, over the 768 shipped budget, so this case no longer exercises the ungated path"
  done
  pass "a naturally short launch line is measured under the shipped budget and sent without probing, for all $n short harnesses"
}

# A pane rendering ONLY non-breaking spaces is blank under a UTF-8 locale's
# `[[:space:]]` and content under C. Blank is what increments the step-aside
# counter, so leaving that classification to the caller's locale releases an
# over-budget launch into a tty that never showed a prompt - which the round-6
# review proved live against a real pane with echo disabled, not hypothetically.
#
# This locks in spawn_capture_has_content's `LC_ALL=C` pin. Only the locale
# differs from the surrounding cases; the pane, the budget and the harness are
# the ordinary over-budget shape, so a failure here can only be the
# classification.
test_launch_send_refuses_a_pane_rendering_only_non_breaking_spaces() {
  local rec id out status loc=fa_IR.UTF-8
  if ! locale -a 2>/dev/null | grep -qx "$loc"; then
    pass "SKIP: the $loc locale is absent, so the non-breaking-space case cannot run here"
    return 0
  fi
  id=gate-nbsp-z18
  rec=$(make_gate_case gate-nbsp "$id" nbsp gate-nbsp claude)
  read_gate_record "$rec"

  out=$(FM_TEST_CONTROL_LOCALE="$loc" run_gate_spawn "$id" default)
  status=$?
  if launch_line_was_sent; then
    fail "a pane rendering only non-breaking spaces released an over-budget launch under $loc"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  [ "$status" -ne 0 ] || \
    fail "the spawn succeeded against a pane that never showed a prompt under $loc"$'\n'"$out"
  assert_contains "$out" "never reached its own prompt" \
    "the refusal did not name the unready shell"$'\n'"$out"
  pass "a pane rendering only non-breaking-space bytes counts as content under $loc, so the gate refuses instead of stepping aside"
}

# The bound is a BOUND, not a blanket refusal: the largest in-range value must
# still be accepted, or a future tightening could quietly refuse every spawn and
# every case above would still pass.
test_largest_in_range_gate_control_is_accepted() {
  local rec id out status
  id=gate-max-digits-z16
  rec=$(make_gate_case gate-max-digits "$id" ready gate-max-digits codex)
  read_gate_record "$rec"

  out=$(run_invalid_control_spawn "$id" FM_SPAWN_TTY_SAFE_BYTES 999999999 4 0)
  status=$?
  expect_code 0 "$status" "the largest in-range safe-byte value was refused"$'\n'"$out"
  launch_line_was_sent || \
    fail "the launch command was never sent under the largest in-range budget"$'\n'"$(cat "$LAUNCH_LOG")"
  pass "the largest value inside the documented digit bound is accepted"
}

# The gate's numeric controls reach `[` and `sleep` verbatim. `[` ERRORS on a
# value it cannot parse instead of returning false, and the gate's own `&&` then
# reads that error as "under budget", so a malformed override would send the
# oversized launch with no probe at all - silently reopening the corruption this
# gate exists to close. Each control must refuse the spawn instead, and refuse
# early enough that nothing has touched a pane yet: an empty send log is what
# proves that, since a spawn that got as far as its pane has already sent
# `treehouse get`.
#
# <id> <var> <value> [polls] [interval]: one malformed control, every other
# control left at its shipped default so the case pins that control alone. The
# pacing args exist only for the empty-override case, which must actually reach
# the probe loop instead of refusing.
# FM_TEST_CONTROL_LOCALE and FM_TEST_CONTROL_SHELL let a case pick the exact
# interpreter and locale the validators run under, which the locale case below
# needs and no other case sets.
run_invalid_control_spawn() {
  local id=$1 var=$2 value=$3 polls=${4:-} interval=${5:-}
  local -a pacing=()
  local -a runner=()
  [ -z "$polls" ] || pacing+=(FM_SPAWN_PROMPT_POLLS="$polls")
  [ -z "$interval" ] || pacing+=(FM_SPAWN_PROMPT_INTERVAL="$interval")
  [ -z "${FM_TEST_CONTROL_LOCALE:-}" ] || pacing+=(LC_ALL="$FM_TEST_CONTROL_LOCALE")
  [ -z "${FM_TEST_CONTROL_SHELL:-}" ] || runner=("$FM_TEST_CONTROL_SHELL")
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_PROBE_FILE="$PROBE_FILE" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_CAPTURE_COUNT="$CAPTURE_COUNT" \
    ${pacing[@]+"${pacing[@]}"} "$var=$value" PATH="$FAKEBIN_DIR:$PATH" \
    ${runner[@]+"${runner[@]}"} \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
}

# `[0-9]` is a collation RANGE, so what counts as a digit is the LOCALE's
# business, not ASCII's. Under a locale whose collation covers other decimal
# scripts, those scripts' digits match it - and then fail the numeric comparison
# downstream exactly like any other bad value, which is the same silent bypass.
#
# This case must pick its own interpreter. `#!/usr/bin/env bash` resolves to
# whatever bash leads PATH, and a newer bash hides the bug completely: bash 5
# rejects these digits under every locale, while the system bash 3.2 that a
# stock macOS fleet member actually runs accepts them. Testing only the ambient
# shell is what let this reach round 5, so the case names /bin/bash explicitly,
# and skips loudly rather than passing quietly when that shell or locale is
# absent.
test_gate_controls_refuse_foreign_digits_under_a_foreign_locale() {
  local rec id out var n=0 persian sysbash=/bin/bash loc=fa_IR.UTF-8
  if [ ! -x "$sysbash" ] || ! locale -a 2>/dev/null | grep -qx "$loc"; then
    pass "SKIP: $sysbash or the $loc locale is absent, so the foreign-digit case cannot run here"
    return 0
  fi
  persian=$(printf '\xd9\xa1\xd9\xa2\xd9\xa3')
  for var in FM_SPAWN_TTY_SAFE_BYTES FM_SPAWN_PROMPT_POLLS \
    FM_SPAWN_PROMPT_UNREADABLE_READS FM_SPAWN_PROMPT_INTERVAL; do
    n=$((n + 1))
    id="gate-locale-$n-z17"
    rec=$(make_gate_case "gate-locale-$n" "$id" ready "gate-locale-$n" claude)
    read_gate_record "$rec"

    out=$(FM_TEST_CONTROL_LOCALE="$loc" FM_TEST_CONTROL_SHELL="$sysbash" \
      run_invalid_control_spawn "$id" "$var" "$persian")
    if [ -s "$LAUNCH_LOG" ]; then
      fail "$var with foreign digits reached a pane under $loc on $sysbash"$'\n'"$(cat "$LAUNCH_LOG")"
    fi
    assert_contains "$out" "$var" \
      "the refusal under $loc did not name the control that was wrong"$'\n'"$out"
  done
  # The same shell and locale must still ACCEPT a legitimate ASCII value, or the
  # fix would be refusing everything there rather than reading digits correctly.
  id=gate-locale-ok-z17
  rec=$(make_gate_case gate-locale-ok "$id" ready gate-locale-ok codex)
  read_gate_record "$rec"
  out=$(FM_TEST_CONTROL_LOCALE="$loc" FM_TEST_CONTROL_SHELL="$sysbash" \
    run_invalid_control_spawn "$id" FM_SPAWN_TTY_SAFE_BYTES 768 4 0)
  launch_line_was_sent || \
    fail "a legitimate ASCII value was refused under $loc on $sysbash"$'\n'"$out"
  pass "foreign-script digits are refused on $sysbash under $loc for all $n controls, and ASCII still passes"
}

test_invalid_gate_controls_refuse_before_touching_a_pane() {
  local rec id out status var value var_value n=0
  # Two families, because they fail for different reasons.
  #
  # NON-NUMERIC shapes never survive the lexical check: `[` reads a leading zero
  # as octal, and hex, exponent, embedded whitespace, and a negative all reach it
  # verbatim too.
  #
  # OUT-OF-RANGE shapes are all-digit, so they pass every lexical test and then
  # break the comparison meant to range-check them - `[` errors on a decimal
  # outside signed 64-bit exactly as it does on letters, and an erroring `[`
  # inside an `if` leaves the compound returning success. Every count control
  # carries the whole family, because the defect was in the shared validator
  # rather than in any one control, and `1000000000` pins the documented digit
  # bound itself so the boundary cannot drift unnoticed.
  for var_value in \
    'FM_SPAWN_TTY_SAFE_BYTES|not-a-number' \
    'FM_SPAWN_TTY_SAFE_BYTES|007' \
    'FM_SPAWN_TTY_SAFE_BYTES|0x10' \
    'FM_SPAWN_TTY_SAFE_BYTES|1e3' \
    'FM_SPAWN_TTY_SAFE_BYTES|-5' \
    'FM_SPAWN_TTY_SAFE_BYTES|12 34' \
    'FM_SPAWN_TTY_SAFE_BYTES|9223372036854775808' \
    'FM_SPAWN_TTY_SAFE_BYTES|99999999999999999999999999999999999999999999' \
    'FM_SPAWN_TTY_SAFE_BYTES|1000000000' \
    'FM_SPAWN_PROMPT_POLLS|not-a-number' \
    'FM_SPAWN_PROMPT_POLLS|0' \
    'FM_SPAWN_PROMPT_POLLS|9223372036854775808' \
    'FM_SPAWN_PROMPT_POLLS|99999999999999999999999999999999999999999999' \
    'FM_SPAWN_PROMPT_POLLS|1000000000' \
    'FM_SPAWN_PROMPT_UNREADABLE_READS|not-a-number' \
    'FM_SPAWN_PROMPT_UNREADABLE_READS|0' \
    'FM_SPAWN_PROMPT_UNREADABLE_READS|9223372036854775808' \
    'FM_SPAWN_PROMPT_UNREADABLE_READS|99999999999999999999999999999999999999999999' \
    'FM_SPAWN_PROMPT_UNREADABLE_READS|1000000000' \
    'FM_SPAWN_PROMPT_INTERVAL|not-a-number' \
    'FM_SPAWN_PROMPT_INTERVAL|1s' \
    'FM_SPAWN_PROMPT_INTERVAL|0.5.1' \
    'FM_SPAWN_PROMPT_INTERVAL|9223372036854775808' \
    'FM_SPAWN_PROMPT_INTERVAL|1000000000' \
    'FM_SPAWN_PROMPT_INTERVAL|0.1000000000'; do
    var=${var_value%%|*}
    value=${var_value#*|}
    n=$((n + 1))
    id="gate-invalid-$n-z14"
    rec=$(make_gate_case "gate-invalid-$n" "$id" ready "gate-invalid-$n" claude)
    read_gate_record "$rec"

    out=$(run_invalid_control_spawn "$id" "$var" "$value")
    status=$?
    # The empty send log is asserted FIRST because it is the only assertion here
    # that a passing gate and a bypassed one cannot both satisfy: this pane is
    # primed to answer the probe, so the spawn exits 0 whether the gate engaged
    # or was skipped entirely, and only "nothing was ever sent" distinguishes a
    # refusal from a launch that went out under an unvalidated control.
    if [ -s "$LAUNCH_LOG" ]; then
      fail "$var='$value' reached a pane instead of refusing"$'\n'"$(cat "$LAUNCH_LOG")"
    fi
    [ ! -e "$HOME_DIR/state/$id.meta" ] || \
      fail "$var='$value' published task metadata instead of refusing"
    [ "$status" -ne 0 ] || \
      fail "$var='$value' was accepted instead of refusing the spawn"$'\n'"$out"
    assert_contains "$out" "$var" \
      "the refusal for '$value' did not name the control that was wrong"
  done
  pass "an invalid gate control refuses the spawn before any pane is touched, for all $n shapes"
}

# An empty override is not malformed: `${VAR:-default}` treats it as unset, so it
# must resolve to the shipped default and gate exactly as an unset value does.
test_empty_gate_control_falls_back_to_the_shipped_default() {
  local rec id out status
  id=gate-empty-override-z15
  rec=$(make_gate_case gate-empty-override "$id" echo gate-empty-override claude)
  read_gate_record "$rec"

  out=$(run_invalid_control_spawn "$id" FM_SPAWN_TTY_SAFE_BYTES "" 4 0)
  status=$?
  [ "$status" -ne 0 ] || \
    fail "an empty safe-byte override did not fall back to the gating default"$'\n'"$out"
  assert_contains "$out" "never reached its own prompt" \
    "an empty override did not behave like the shipped default"
  if launch_line_was_sent; then
    fail "an empty override sent the launch command unprobed"$'\n'"$(cat "$LAUNCH_LOG")"
  fi
  pass "an empty gate-control override resolves to the shipped default rather than refusing"
}

test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_read
test_transient_primary_checkout_is_not_accepted
test_primary_checkout_that_never_settles_fails_at_the_deadline
test_launch_send_proceeds_once_the_shell_reaches_its_prompt
test_launch_send_refuses_a_pane_that_never_reaches_a_prompt
test_launch_send_proceeds_when_the_pane_cannot_be_observed
test_launch_send_inside_the_budget_skips_the_gate
test_launch_send_refuses_a_pane_it_can_see_but_that_never_echoes
test_launch_send_waits_through_a_slow_but_healthy_shell_startup
test_launch_send_gate_measures_bytes_not_characters
test_default_budget_gates_a_real_default_harness_launch
test_default_budget_leaves_a_naturally_short_launch_ungated
test_invalid_gate_controls_refuse_before_touching_a_pane
test_empty_gate_control_falls_back_to_the_shipped_default
test_largest_in_range_gate_control_is_accepted
test_gate_controls_refuse_foreign_digits_under_a_foreign_locale
test_launch_send_refuses_a_pane_rendering_only_non_breaking_spaces

echo "# all fm-spawn-worktree-settle tests passed"
