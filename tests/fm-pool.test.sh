#!/usr/bin/env bash
# tests/fm-pool.test.sh - bin/fm-pool.sh's table of a project's worker-slot pool,
# the classification rules in bin/fm-pool-lib.sh, and bin/fm-teardown.sh --check,
# the landed-work test the table reuses.
#
# Every case runs the real scripts against real git worktrees (tests/pool-helpers.sh
# builds them). Only treehouse and tmux are fakes: treehouse answers `status --json`
# from a file and logs every call (the table must never get, return or prune a
# slot), and tmux lists the windows a case names, so a task's endpoint is either
# there or gone.
#
# Rules covered, one slot each in the first case:
#   ship, endpoint gone, work on a remote            -> freeable, bin/fm-teardown.sh
#   ship, endpoint gone, local commit on no remote   -> held, teardown's own refusal
#   ship, endpoint still there                       -> held, task live
#   scout, endpoint there, status done, report       -> freeable (a finished scout)
#   scout, endpoint gone, no report                  -> held, teardown's own refusal
#   scout, endpoint there, status working            -> held, task live
#   no record, leased, clean, commits on a remote    -> freeable, treehouse return <path>
#   no record, leased, uncommitted change            -> held
#   no owner recorded                                -> held
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

POOL="$ROOT/bin/fm-pool.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-pool)
# shellcheck source=tests/pool-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/pool-helpers.sh"

# Run a pool command as the home's own scripts would see it.
run_pool() {  # <args...>
  FM_HOME=$H HOME=$H/home FM_FAKE_TH_STATUS=$H/th-status.json FM_FAKE_TH_LOG=$H/th.log \
    FM_FAKE_TMUX_WINDOWS=$H/tmux-windows PATH="$H/fakebin:$PATH" "$POOL" "$@"
}

run_check() {  # <task> [extra teardown args]
  local task=$1
  shift
  FM_HOME=$H HOME=$H/home FM_FAKE_TMUX_WINDOWS=$H/tmux-windows PATH="$H/fakebin:$PATH" \
    "$TEARDOWN" "$task" --check "$@"
}

# What a read-only command must leave exactly as it found it.
home_snapshot() {
  {
    find "$H/state" "$H/data" -not -path '*/.treehouse/*/*/proj/*' 2>/dev/null | LC_ALL=C sort
    find "$H/state" -name '*.meta' -type f -exec cksum {} + 2>/dev/null | LC_ALL=C sort
    local wt
    for wt in "$POOLDIR"/*/proj; do
      [ -d "$wt" ] || continue
      printf '%s %s\n' "$wt" "$(git -C "$wt" rev-parse HEAD)"
      git -C "$wt" status --porcelain --untracked-files=all
    done
  }
}

# --- the table: one case, every rule ---------------------------------------

build_full_pool() {  # <home-name>
  make_home "$1" 9

  add_slot 1 ship-landed in-use
  write_task ship-landed ship 1
  land_branch 1 ship-landed

  add_slot 2 ship-unlanded in-use
  write_task ship-unlanded ship 2
  local_commit 2 ship-unlanded

  add_slot 3 ship-live in-use
  write_task ship-live ship 3
  endpoint_there ship-live
  land_branch 3 ship-live

  add_slot 4 scout-done in-use
  write_task scout-done scout 4
  endpoint_there scout-done
  status_line scout-done "done"
  write_report scout-done

  add_slot 5 scout-noreport in-use
  write_task scout-noreport scout 5

  add_slot 6 scout-working in-use
  write_task scout-working scout 6
  endpoint_there scout-working
  status_line scout-working working
  write_report scout-working

  add_slot 7 gone-clean leased
  add_slot 8 gone-dirty leased
  printf 'scratch\n' > "$POOLDIR/8/proj/scratch.txt"

  add_slot 9 - in-use "" caffeinate
  write_status
}

test_table_classifies_every_rule() {
  local out rc=0 line
  build_full_pool table
  out=$(run_pool status proj 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status exited $rc: $out"

  assert_contains "$out" "Pool for proj is full: 9 of 9 slots in use" "header names the full pool"
  [ "$(printf '%s\n' "$out" | grep -c 'free it with:')" -eq 3 ] \
    || fail "expected exactly three freeable copies, got: $out"

  line=$(printf '%s\n' "$out" | grep -A1 'slot 1  ship-landed')
  assert_contains "$line" "its endpoint is gone and its work has landed" "landed ship reason"
  assert_contains "$line" "free it with: bin/fm-teardown.sh ship-landed" "landed ship command"

  line=$(printf '%s\n' "$out" | grep -A1 'slot 4  scout-done')
  assert_contains "$line" "finished scout: its report exists and its task is done" "finished scout reason"
  assert_contains "$line" "free it with: bin/fm-teardown.sh scout-done" "finished scout command"

  line=$(printf '%s\n' "$out" | grep -A1 'slot 7  gone-clean')
  assert_contains "$line" "the task has no record here (torn down); the copy is clean and every commit is on a remote" "record-less reason"
  assert_contains "$line" "free it with: treehouse return $POOLDIR/7/proj" "record-less command"

  line=$(printf '%s\n' "$out" | grep 'slot 2  ship-unlanded')
  assert_contains "$line" "not on any remote and not landed" "unlanded ship carries teardown's refusal"
  line=$(printf '%s\n' "$out" | grep 'slot 3  ship-live')
  assert_contains "$line" "task live (ship, its endpoint is still there, latest status none)" "live ship"
  line=$(printf '%s\n' "$out" | grep 'slot 5  scout-noreport')
  assert_contains "$line" "has no report" "scout without a report carries teardown's refusal"
  line=$(printf '%s\n' "$out" | grep 'slot 6  scout-working')
  assert_contains "$line" "task live (scout, its endpoint is still there, latest status working)" "working scout"
  line=$(printf '%s\n' "$out" | grep 'slot 8  gone-dirty')
  assert_contains "$line" "the task has no record here and the copy has uncommitted changes" "dirty record-less copy"
  line=$(printf '%s\n' "$out" | grep 'slot 9  -')
  assert_contains "$line" "no owner is recorded for this copy" "unowned copy"

  # No freeable line may sit under the not-freeable heading, and vice versa.
  [ "$(printf '%s\n' "$out" | grep -n 'Copies that are not freeable' | cut -d: -f1)" -gt \
    "$(printf '%s\n' "$out" | grep -n 'free it with: treehouse return' | cut -d: -f1)" ] \
    || fail "a freeable copy is listed below the not-freeable heading: $out"
  pass "fm-pool: every classification rule lands its slot in the right list with its reason and command"
}

test_recordless_gate_only_commit_is_held() {
  local out rc=0
  make_home gate-only 1
  add_slot 1 gone-gated leased
  local_commit 1 gone-gated
  git init -q --bare "$H/gate.git"
  git -C "$PROJ" remote add no-mistakes "$H/gate.git"
  git -C "$POOLDIR/1/proj" push -q no-mistakes fm/gone-gated
  write_status
  out=$(run_pool status proj 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status exited $rc: $out"
  assert_contains "$out" "the task has no record here and the copy has commits that are on no remote" "gate-only commit"
  assert_not_contains "$out" "free it with:" "a gate-only commit must not be offered for freeing"
  pass "fm-pool: a commit held only by the no-mistakes gate keeps a record-less copy"
}

test_table_only_reads() {
  local before after
  build_full_pool reads
  before=$(home_snapshot)
  run_pool status proj >/dev/null 2>&1 || fail "status failed"
  after=$(home_snapshot)
  [ "$before" = "$after" ] || fail "status changed the home or a copy: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
  [ "$(LC_ALL=C sort -u "$H/th.log")" = "status --json" ] \
    || fail "status called treehouse for more than a read: $(cat "$H/th.log")"
  pass "fm-pool: the table changes nothing and asks treehouse for nothing but its status"
}

test_slot_order_and_sweep() {
  local out
  build_full_pool sweep
  out=$(run_pool status 2>&1) || fail "status with no project failed: $out"
  assert_contains "$out" "Pool for proj is full: 9 of 9 slots in use" "no-project form covers every clone"
  [ "$(printf '%s\n' "$out" | grep -n 'slot 1  ' | head -1 | cut -d: -f1)" -lt \
    "$(printf '%s\n' "$out" | grep -n 'slot 4  ' | head -1 | cut -d: -f1)" ] || fail "freeable slots are out of order: $out"
  pass "fm-pool: the no-project form covers every clone and slots print in slot order"
}

# --- pool size and slots that are not in use --------------------------------

test_max_trees_sources() {
  local out
  make_home sizes
  add_slot 1 ship-a in-use
  write_task ship-a ship 1
  endpoint_there ship-a
  write_status

  out=$(run_pool status proj 2>&1)
  assert_contains "$out" "Pool for proj: 1 of 16 slots in use (treehouse default; no treehouse.toml sets it)" "default pool size"

  mkdir -p "$H/home/.config/treehouse"
  printf 'max_trees = 24 # user level\n' > "$H/home/.config/treehouse/config.toml"
  out=$(run_pool status proj 2>&1)
  assert_contains "$out" "Pool for proj: 1 of 24 slots in use" "user-level pool size"

  printf 'max_trees = 3\n' > "$PROJ/treehouse.toml"
  out=$(run_pool status proj 2>&1)
  assert_contains "$out" "Pool for proj: 1 of 3 slots in use" "the repository's treehouse.toml wins over the user-level one"

  out=$(run_pool status proj --max-trees 1 2>&1)
  assert_contains "$out" "Pool for proj is full: 1 of 1 slots in use" "a figure treehouse printed wins over every file"
  pass "fm-pool: max_trees comes from treehouse's figure, then the repository, then the user config, then 16"
}

test_available_and_empty_pools() {
  local out
  make_home avail 2
  add_slot 1 ship-a in-use
  write_task ship-a ship 1
  endpoint_there ship-a
  add_slot 2 - available
  write_status
  out=$(run_pool status proj 2>&1)
  assert_contains "$out" "Pool for proj: 1 of 2 slots in use" "an available slot is not in use"
  assert_contains "$out" "1 slot(s) are not in use" "available slots are counted"
  assert_not_contains "$out" "slot 2" "an available slot is not listed as a copy"

  printf '[]\n' > "$H/th-status.json"
  out=$(run_pool status proj 2>&1)
  assert_contains "$out" "Pool for proj: no copies yet" "an empty pool says so"
  pass "fm-pool: available slots are counted but never listed, and an empty pool is reported"
}

test_unreadable_and_unknown_projects() {
  local out rc=0
  make_home bad
  write_status
  out=$(run_pool status nonesuch 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an unknown project should exit 2, got $rc: $out"
  assert_contains "$out" "no project clone matches 'nonesuch'" "unknown project message"

  printf 'not json\n' > "$H/th-status.json"
  rc=0
  out=$(run_pool status proj 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "an unreadable pool should exit 1, got $rc: $out"
  assert_contains "$out" "cannot be read - treehouse status printed no pool list" "unreadable pool message"
  pass "fm-pool: an unknown project and an unreadable pool each fail with a plain message"
}

test_help_prints_usage_and_changes_nothing() {
  local out rc=0 err
  make_home help
  write_status
  out=$(run_pool --help 2>"$H/help.err") || rc=$?
  [ "$rc" -eq 0 ] || fail "--help should exit 0, got $rc"
  assert_contains "$out" "fm-pool.sh status [<project>] [--max-trees <n>]" "usage on stdout"
  err=$(cat "$H/help.err")
  [ -z "$err" ] || fail "--help wrote to stderr: $err"
  out=$(run_pool status --help 2>&1) || fail "status --help should exit 0"
  assert_contains "$out" "fm-pool.sh status" "usage after status"
  [ ! -s "$H/th.log" ] || fail "--help called treehouse: $(cat "$H/th.log")"
  pass "fm-pool: --help prints the usage block on stdout, exits 0 and touches nothing"
}

# --- fm-teardown.sh --check -------------------------------------------------

test_check_agrees_with_teardown_and_changes_nothing() {
  local out rc before after
  build_full_pool check-agree
  before=$(home_snapshot)

  out=$(run_check ship-landed 2>&1) || fail "check refused a landed ship: $out"
  assert_contains "$out" "teardown check: task ship-landed would be torn down; nothing was changed" "landed ship"
  rc=0
  out=$(run_check ship-unlanded 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "check should refuse unlanded work with exit 1, got $rc: $out"
  assert_contains "$out" "REFUSED: worktree $POOLDIR/2/proj has work not on any remote and not landed" "unlanded ship"
  rc=0
  out=$(run_check scout-noreport 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "check should refuse a scout with no report, got $rc: $out"
  assert_contains "$out" "REFUSED: scout task scout-noreport has no report" "scout without report"
  out=$(run_check scout-done 2>&1) || fail "check refused a finished scout: $out"

  after=$(home_snapshot)
  [ "$before" = "$after" ] || fail "--check changed the home: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
  pass "fm-teardown --check: exit 0 for teardown-able tasks, 1 with teardown's own refusal otherwise, and no change either way"
}

test_check_dirty_copy_and_lock_free() {
  local out rc=0 lock
  build_full_pool check-dirty
  printf 'scratch\n' > "$POOLDIR/1/proj/uncommitted.txt"
  out=$(run_check ship-landed 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "check should refuse a dirty copy, got $rc: $out"
  assert_contains "$out" "has uncommitted changes" "dirty copy"

  # A spawn holds the project lock while it allocates a slot; the check must not
  # need it, or a spawn could never ask which copies are freeable.
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  lock=$(FM_HOME=$H bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$PROJ")
  [ -n "$lock" ] || fail "could not resolve the project lock path"
  mkdir "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  rc=0
  out=$(run_check scout-done 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "check was blocked by a held project lock: $out"
  [ -d "$lock" ] || fail "check released a lock it never took"
  pass "fm-teardown --check: sees uncommitted work and runs beside a held project lock"
}

test_check_invalid_requests() {
  local out rc
  build_full_pool check-invalid
  rc=0
  out=$(run_check ship-landed --force 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--check --force should exit 2, got $rc: $out"
  rc=0
  out=$(run_check ship-landed --legacy-record 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--check --legacy-record should exit 2, got $rc: $out"
  fm_write_meta "$H/state/mate-one.meta" "window=firstmate:fm-mate-one" "endpoint_task_id=mate-one" \
    "worktree=$H" "project=$H" "kind=secondmate" "home=$H" "spawn_gen=pool-test-mate"
  rc=0
  out=$(run_check mate-one 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--check on a secondmate should exit 2, got $rc: $out"
  assert_contains "$out" "not the retirement of secondmate mate-one" "secondmate message"
  pass "fm-teardown --check: refuses to combine with --force or --legacy-record, and to cover a secondmate"
}

fm_test_run \
  test_table_classifies_every_rule \
  test_recordless_gate_only_commit_is_held \
  test_table_only_reads \
  test_slot_order_and_sweep \
  test_max_trees_sources \
  test_available_and_empty_pools \
  test_unreadable_and_unknown_projects \
  test_help_prints_usage_and_changes_nothing \
  test_check_agrees_with_teardown_and_changes_nothing \
  test_check_dirty_copy_and_lock_free \
  test_check_invalid_requests
