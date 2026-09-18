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
#   blind  - renders unrelated canned text and never our keystrokes, as a
#            stubbed pane or a backend without usable capture does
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
    printf 'canned pane text that is not our keystrokes\n'
    [ "$MODE" = blind ] && exit 0
    [ -s "${FM_FAKE_PROBE_FILE:?}" ] || exit 0
    # The echoed command line, exactly as a tty would show it.
    cat "$FM_FAKE_PROBE_FILE"
    # Only a shell that ran it produces the rendered marker.
    if [ "$MODE" = ready ]; then
      sed -n "s/.*'\\(FM-SPAWN-PROMPT-\\)' '\\([^']*\\)'.*/\\1\\2/p" "$FM_FAKE_PROBE_FILE"
    fi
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
make_gate_case() {
  local name=$1 id=$2 mode=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_gate_fakebin "$case_dir/fake" "$mode")
  fm_test_spawn_home "$home" codex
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
  : > "$PROBE_FILE"
  : > "$LAUNCH_LOG"
}

# <id> [safe-bytes]: a tiny budget makes the gate engage for any launch line, so
# these cases pin the gate itself rather than one harness template's byte count.
run_gate_spawn() {
  local id=$1 safe=${2:-1}
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_PROBE_FILE="$PROBE_FILE" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_SPAWN_TTY_SAFE_BYTES="$safe" FM_SPAWN_PROMPT_POLLS=12 \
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

# A pane that never shows our keystrokes proves nothing about its shell, so the
# gate steps aside and the send stays exactly as it was before this guard.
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

test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_read
test_transient_primary_checkout_is_not_accepted
test_primary_checkout_that_never_settles_fails_at_the_deadline
test_launch_send_proceeds_once_the_shell_reaches_its_prompt
test_launch_send_refuses_a_pane_that_never_reaches_a_prompt
test_launch_send_proceeds_when_the_pane_cannot_be_observed
test_launch_send_inside_the_budget_skips_the_gate

echo "# all fm-spawn-worktree-settle tests passed"
