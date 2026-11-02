#!/usr/bin/env bash
# Regression test for bin/fm-spawn.sh when the project's treehouse pool is at
# max_trees. `treehouse get` then prints its refusal in the spawn pane and nowhere
# else, the pane never reaches a worktree, and the spawn used to wait the whole 60 s
# before ending in "did not enter an isolated worktree", a message that never named
# the cause. The spawn now reads treehouse's own refusal off the pane and stops at
# once with the plain cause and the table bin/fm-pool.sh prints (the copies that
# look freeable, each with its task, reason and exact command, and the copies that
# are not freeable). It only lists: no copy is returned and no claim is touched.
#
# The pane is a fake tmux that never leaves the project and shows a canned screen;
# treehouse is a fake that answers `status --json`. The table, fm-pool.sh and
# fm-teardown.sh --check are the real scripts running on real git worktrees.
#   (a) treehouse's one-line refusal       -> stops after two reads with the table
#   (b) the wrapped long variant           -> both figures still read
#   (c) any other failure on the pane      -> the 60 s error, now pointing at fm-pool.sh
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-pool-full)
# shellcheck source=tests/pool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pool-helpers.sh"

# A tmux whose pane never leaves the project: it answers the cwd read with
# FM_FAKE_PANE_PATH and counts how often it was asked, shows FM_FAKE_SCREEN on a
# capture, and lists the task windows the pool table checks plus its own.
install_pool_full_tmux() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_file="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}.window"
case "$*" in
  *"#{pane_current_path}"*)
    countfile=${FM_FAKE_PANE_COUNTFILE}
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    printf '%s\n' "$((n + 1))" > "$countfile"
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    [ ! -s "$window_file" ] || cat "$window_file"
    cat "${FM_FAKE_TMUX_WINDOWS:-/dev/null}"
    exit 0 ;;
  capture-pane) cat "${FM_FAKE_SCREEN:-/dev/null}"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    printf '%s\n' "@spawnwid"
    exit 0 ;;
  kill-window) : > "$window_file"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# A full pool of three copies: a finished scout (freeable), a live ship and a copy
# nobody owns. treehouse.toml says max_trees = 3.
build_spawn_pool() {  # <name>
  make_home "$1" 3
  add_slot 1 scout-done in-use
  write_task scout-done scout 1
  endpoint_there scout-done
  status_line scout-done "done"
  write_report scout-done
  add_slot 2 ship-live in-use
  write_task ship-live ship 2
  endpoint_there ship-live
  add_slot 3 - in-use
  write_status
  fm_test_spawn_home "$H" codex
  install_pool_full_tmux "$H/fakebin"
  fm_test_fake_sleep_noop "$H/fakebin"
}

run_pool_full_spawn() {  # <id> <screen-file>
  local id=$1 screen=$2
  fm_test_spawn_brief "$H" "$id"
  FM_FAKE_PANE_COUNTFILE=$H/pane-reads FM_FAKE_SCREEN=$screen FM_FAKE_TH_STATUS=$H/th-status.json \
    FM_FAKE_TH_LOG=$H/th.log FM_FAKE_TMUX_WINDOWS=$H/tmux-windows \
    fm_test_run_spawn "$H" "$PROJ" "$H/fakebin" "$id" "$PROJ" --mode no-mistakes --yolo off
}

pane_reads() {
  cat "$H/pane-reads" 2>/dev/null || printf '0\n'
}

test_full_pool_stops_at_once_with_the_table() {
  local id=poolfull-a1 out rc=0 slot
  build_spawn_pool a
  printf '%s\n' 'Setting up worktree...' \
    "all 3 worktrees are in use or dirty (max_trees = 3). Run 'treehouse status' to see details, or increase max_trees in treehouse.toml" \
    > "$H/screen"
  out=$(run_pool_full_spawn "$id" "$H/screen") || rc=$?

  [ "$rc" -eq 1 ] || fail "a full pool should end the spawn with exit 1, got $rc: $out"
  assert_contains "$out" "error: the worker pool for project proj is full (3 of 3 slots in use), so treehouse gave task $id no copy and no worker was launched" "the plain cause"
  assert_contains "$out" "Pool for proj is full: 3 of 3 slots in use" "the table's header"
  assert_contains "$out" "slot 1  scout-done: finished scout: its report exists and its task is done" "the finished scout is listed as freeable"
  assert_contains "$out" "free it with: bin/fm-teardown.sh scout-done" "the exact command to free it"
  assert_contains "$out" "slot 2  ship-live: task live (ship, its endpoint is still there, latest status none)" "the live ship is listed as not freeable with its reason"
  assert_contains "$out" "slot 3  -: no owner is recorded for this copy" "the unowned copy is listed as not freeable"
  assert_contains "$out" "Nothing was freed. Free a copy from the list above yourself, then spawn $id again; inspect window" "the closing line says nothing was freed"
  assert_not_contains "$out" "did not enter an isolated worktree" "the 60 s error must not run when the cause is known"
  [ "$(pane_reads)" -lt 10 ] || fail "the spawn read the pane $(pane_reads) times instead of stopping at once"
  [ ! -e "$H/state/$id.meta" ] || fail "a refused spawn published task metadata"
  for slot in 1 2 3; do
    [ -d "$POOLDIR/$slot/proj" ] || fail "slot $slot's copy is gone"
  done
  grep -Fq 'task=scout-done' "$POOLDIR/1/.fm-slot-owner" 2>/dev/null \
    || fail "the listed copy's claim was touched"
  [ -f "$H/state/scout-done.meta" ] || fail "the listed task's record was removed"
  grep -Fq 'return' "$H/th.log" && fail "something returned a slot: $(cat "$H/th.log")"
  pass "fm-spawn: a full pool stops the spawn within two reads, names the cause, lists the freeable copies and frees nothing"
}

test_wrapped_variant_still_names_both_figures() {
  local id=poolfull-b2 out rc=0
  build_spawn_pool b
  printf '%s\n' 'Setting up worktree...' \
    "all 5 worktrees are in use, dirty, or not provably this clone's (2 belong to another clone; 1 whose clone identity cannot be" \
    "verified; max_trees = 5). A worktree is reused only by the clone it belongs to" \
    > "$H/screen"
  out=$(run_pool_full_spawn "$id" "$H/screen") || rc=$?
  [ "$rc" -eq 1 ] || fail "the wrapped refusal should end the spawn with exit 1, got $rc: $out"
  assert_contains "$out" "is full (5 of 5 slots in use)" "both figures from the wrapped message"
  assert_contains "$out" "Pool for proj: 3 of 5 slots in use" "the table takes treehouse's figure over the file's"
  pass "fm-spawn: the long, wrapped refusal still yields treehouse's two figures"
}

test_other_failures_keep_the_deadline_with_a_pointer() {
  local id=poolfull-c3 out rc=0
  build_spawn_pool c
  printf '%s\n' 'zsh: command not found: treehouse' > "$H/screen"
  out=$(run_pool_full_spawn "$id" "$H/screen") || rc=$?
  [ "$rc" -eq 1 ] || fail "a pane that never reaches a worktree should end the spawn with exit 1, got $rc: $out"
  assert_contains "$out" "did not enter an isolated worktree within 60s" "the deadline error is kept"
  assert_contains "$out" "bin/fm-pool.sh status '$PROJ' lists the copies that look freeable" "the deadline error points at the pool table"
  assert_not_contains "$out" "the worker pool for project" "no pool-full claim without treehouse's refusal"
  [ "$(pane_reads)" -ge 60 ] || fail "the deadline wait ended after $(pane_reads) reads, expected all 60"
  pass "fm-spawn: any other pane failure still waits out the 60 s and now points at bin/fm-pool.sh"
}

fm_test_run \
  test_full_pool_stops_at_once_with_the_table \
  test_wrapped_variant_still_names_both_figures \
  test_other_failures_keep_the_deadline_with_a_pointer
