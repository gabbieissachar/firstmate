#!/usr/bin/env bash
# Behavior tests for the review-only posture (bin/fm-review-only-lib.sh,
# bin/fm-review-only.sh, docs/configuration.md "Review-only posture").
#
# Coverage:
#   - the predicate: absent, present, and symlinked posture file; the config
#     directory a caller that only knows its state directory resolves
#   - the switch: on, off, status, active, idempotence, symlink refusal
#   - the review: section order, hold classification, the latest status line,
#     the queued bound, leaders, and a backlog that cannot be read
#   - every place that would arm supervision stands down, and writes nothing:
#     the supervision predicate, the operating block and its repair line, the
#     watcher, its arm wrapper, the foreground checkpoint, the supervision host,
#     the away daemon, and bootstrap's mutating sweeps
# The session-start digest, the Stop hook, and the Claude auto-arm have their
# own cases in tests/fm-session-start.test.sh, tests/fm-turnend-guard.test.sh and
# tests/fm-claude-stop-autoarm.test.sh, beside the fixtures they already own.
# Hermetic over temp dirs; no agent session, watcher, or network is started.
# shellcheck disable=SC2016 # single quotes are deliberate: the script text expands inside the child bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-review-only)
fm_git_identity fmtest fmtest@example.invalid

REVIEW_ONLY="$ROOT/bin/fm-review-only.sh"

# new_home <name>: a scratch home with state/, data/, config/; echoes its path.
new_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_cli() {  # <home> <args...>
  local home=$1
  shift
  # The backlog fixture dates its rows early November 2026, so the snapshot clock
  # is pinned beside them: against the real clock an undated hold ages past
  # FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS and leaves NEEDS YOU for PARKED.
  env -u FM_CONFIG_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_SNAPSHOT_NOW=2026-11-12T00:00:00Z \
    FM_HOME="$home" "$REVIEW_ONLY" "$@" 2>&1
}

# A backlog with one row in every review section.
write_backlog() {  # <home>
  cat > "$1/data/backlog.md" <<'MD'
## In flight
- [ ] work-a - Build the thing under way (repo: demo) (kind: ship) (since 2026-11-01)
## Queued
- [ ] ask-live - Pick the delivery route (repo: demo) (kind: captain) (since 2026-11-02) (hold: Pick route A or route B) (hold-kind: captain)
- [ ] ask-due - Decide the vendor (repo: demo) (kind: captain) (since 2026-11-02) (hold: Decide after the trial) (hold-kind: captain) (hold-until: 2020-01-01)
- [ ] ask-dated - Revisit the plan (repo: demo) (kind: captain) (since 2026-11-02) (hold: Revisit later) (hold-kind: captain) (hold-until: 2099-01-01)
- [ ] later-b - Plain queued work (repo: demo) (kind: ship) (since 2026-11-03)
- [ ] later-c - Queued behind a blocker (repo: demo) (kind: ship) (since 2026-11-03) (blocked-by: work-a)
MD
}

# --- the predicate ------------------------------------------------------------

test_predicate_follows_the_posture_file() {
  local home
  home=$(new_home predicate)
  # shellcheck source=bin/fm-review-only-lib.sh
  . "$ROOT/bin/fm-review-only-lib.sh"
  fm_review_only_active "$home/config" && fail "the posture read as on with no file"
  : > "$home/config/review-only"
  fm_review_only_active "$home/config" || fail "an empty posture file did not read as on"
  printf '%s\n' '# anything at all' 'not read for meaning' > "$home/config/review-only"
  fm_review_only_active "$home/config" || fail "a posture file with a note did not read as on"
  fm_review_only_active "" && fail "an empty config path read as on"
  mkdir -p "$home/linked/config"
  ln -s "$home/config/review-only" "$home/linked/config/review-only"
  fm_review_only_active "$home/linked/config" && fail "a symlinked posture file read as on"
  pass "predicate: on only for a regular config/review-only file"
}

test_state_only_callers_resolve_the_home_config() {
  local home other resolved
  home=$(new_home resolve-home)
  other=$(new_home resolve-other)
  # shellcheck source=bin/fm-review-only-lib.sh
  . "$ROOT/bin/fm-review-only-lib.sh"
  resolved=$(env -u FM_CONFIG_OVERRIDE -u FM_HOME bash -c '. "$1"; fm_review_only_config_for_state "$2"' _ "$ROOT/bin/fm-review-only-lib.sh" "$home/state")
  [ "$resolved" = "$home/config" ] || fail "state-only resolution gave '$resolved', wanted '$home/config'"
  resolved=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$other" bash -c '. "$1"; fm_review_only_config_for_state "$2"' _ "$ROOT/bin/fm-review-only-lib.sh" "$home/state")
  [ "$resolved" = "$other/config" ] || fail "FM_HOME must win over the state directory's sibling, got '$resolved'"
  resolved=$(FM_CONFIG_OVERRIDE="$other/elsewhere" FM_HOME="$home" bash -c '. "$1"; fm_review_only_config_for_state "$2"' _ "$ROOT/bin/fm-review-only-lib.sh" "$home/state")
  [ "$resolved" = "$other/elsewhere" ] || fail "FM_CONFIG_OVERRIDE must win, got '$resolved'"
  pass "predicate: a caller that only knows its state directory resolves the right config"
}

test_supervision_predicate_never_needs_supervision_in_the_posture() {
  local home out
  home=$(new_home predicate-supervision)
  : > "$home/state/task1.meta"
  : > "$home/state/x-watch.check.sh"
  out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" bash -c '. "$1"; fm_supervision_status "$2" 300; printf "%s %s %s" "$FM_SUP_IN_FLIGHT" "$FM_SUP_NEEDED" "$FM_SUP_REVIEW_ONLY"' _ "$ROOT/bin/fm-supervision-lib.sh" "$home/state")
  [ "$out" = "1 true false" ] || fail "control: work in flight must need supervision without the posture, got: $out"
  : > "$home/config/review-only"
  out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" bash -c '. "$1"; fm_supervision_status "$2" 300; printf "%s %s %s" "$FM_SUP_IN_FLIGHT" "$FM_SUP_NEEDED" "$FM_SUP_REVIEW_ONLY"' _ "$ROOT/bin/fm-supervision-lib.sh" "$home/state")
  [ "$out" = "1 false true" ] || fail "the posture must count the work but not need supervision, got: $out"
  env -u FM_CONFIG_OVERRIDE FM_HOME="$home" bash -c '. "$1"; fm_supervision_unhealthy "$2"' _ "$ROOT/bin/fm-supervision-lib.sh" "$home/state" \
    && fail "a home in the posture with no watcher read as unhealthy"
  pass "supervision predicate: work in flight never needs supervision in the posture"
}

# --- the switch -----------------------------------------------------------------

test_switch_on_off_status_active() {
  local home out status
  home=$(new_home switch)
  out=$(run_cli "$home" status)
  assert_contains "$out" "review-only: off" "a fresh home must read as off"
  run_cli "$home" active >/dev/null && fail "active must exit 1 while off"
  out=$(run_cli "$home" off)
  assert_contains "$out" "already off" "off on an off home must say so"
  out=$(run_cli "$home" on "trial: only review on demand")
  assert_contains "$out" "review-only: on" "on must report the posture"
  assert_present "$home/config/review-only" "on must create config/review-only"
  assert_contains "$(cat "$home/config/review-only")" "trial: only review on demand" "the note was not recorded"
  run_cli "$home" active >/dev/null || fail "active must exit 0 while on"
  out=$(run_cli "$home" status)
  assert_contains "$out" "review-only: on" "status must read on"
  out=$(run_cli "$home" on)
  assert_contains "$out" "already on" "a second on must be idempotent"
  assert_contains "$(cat "$home/config/review-only")" "trial: only review on demand" "a second on must keep the first note"
  out=$(run_cli "$home" off)
  assert_contains "$out" "review-only: off" "off must report the posture ended"
  [ ! -e "$home/config/review-only" ] || fail "off must remove config/review-only"
  run_cli "$home" active >/dev/null && fail "active must exit 1 after off"
  status=0
  run_cli "$home" nonsense >/dev/null || status=$?
  expect_code 2 "$status" "an unknown subcommand must be a usage error"
  pass "switch: on, off, status, and active"
}

test_switch_refuses_a_symlinked_posture_file() {
  local home out status
  home=$(new_home switch-symlink)
  : > "$home/elsewhere"
  ln -s "$home/elsewhere" "$home/config/review-only"
  status=0
  out=$(run_cli "$home" on) || status=$?
  expect_code 1 "$status" "on must refuse to replace a symlink"
  assert_contains "$out" "symlink" "the refusal must say why"
  status=0
  out=$(run_cli "$home" off) || status=$?
  expect_code 1 "$status" "off must leave a symlink alone"
  [ -L "$home/config/review-only" ] || fail "off removed a symlink it does not own"
  pass "switch: a symlinked posture file is refused, never followed or removed"
}

# --- the review -------------------------------------------------------------------

test_review_sections_and_classification() {
  local home out order
  home=$(new_home review)
  write_backlog "$home"
  printf '%s\n' 'working [at=1]: older line' 'working [at=2]: the newest line for work-a' > "$home/state/work-a.status"
  printf '%s\n' 'needs-decision [at=3]: pick the delivery route' > "$home/state/ask-live.status"
  out=$(run_cli "$home" review)
  order=$(printf '%s\n' "$out" | grep -E '^(NEEDS YOU|IN FLIGHT|QUEUED|PARKED|LEADERS)' | sed 's/ (.*//' | tr '\n' ',')
  [ "$order" = "NEEDS YOU,IN FLIGHT,QUEUED,PARKED,LEADERS," ] || fail "section order wrong: $order"
  assert_contains "$out" "NEEDS YOU (2)" "the live hold and the due hold must both count as needing the captain"
  assert_contains "$out" "- ask-live [demo/captain] Pick the delivery route" "the live hold is missing"
  assert_contains "$out" "ask: Pick route A or route B" "the hold reason is missing"
  assert_contains "$out" "- ask-due [demo/captain] Decide the vendor" "a hold whose date has passed is missing from NEEDS YOU"
  assert_contains "$out" "deferred to 2020-01-01, now due" "the due hold must say its date has passed"
  assert_contains "$out" "latest: needs-decision [at=3]: pick the delivery route" "a held item's status line is missing"
  assert_contains "$out" "IN FLIGHT (1)" "the in-flight count is wrong"
  assert_contains "$out" "- work-a [demo/ship] Build the thing under way" "the in-flight item is missing"
  assert_contains "$out" "latest: working [at=2]: the newest line for work-a" "the latest status line is missing"
  assert_not_contains "$out" "older line" "an older status line was shown as the latest"
  assert_contains "$out" "state: unknown" "the in-flight item must carry the current-state read"
  assert_contains "$out" "QUEUED (2)" "the queued count is wrong"
  assert_contains "$out" "- later-b [demo/ship] Plain queued work" "the plain queued item is missing"
  assert_contains "$out" "blocked by work-a" "the blocked queued item must name its blocker"
  assert_contains "$out" "PARKED (1)" "the parked count is wrong"
  assert_contains "$out" "- ask-dated [demo/captain] Revisit the plan" "the dated hold is missing"
  assert_contains "$out" "parked until 2099-01-01" "the parked date is missing"
  # The parked and queued sections must not repeat a needs-you item.
  [ "$(printf '%s\n' "$out" | grep -c -- '^- ask-live ')" -eq 1 ] || fail "ask-live is listed more than once"
  assert_contains "$out" "(no registered leaders)" "an absent registry must read as no leaders"
  pass "review: sections in order, holds classified, latest status line shown"
}

test_review_names_a_worker_decision_that_is_still_open() {
  local home out
  home=$(new_home review-open-decision)
  write_backlog "$home"
  printf '%s\n' 'needs-decision [key=q1] [at=5]: which branch to cut from' > "$home/state/work-a.status"
  out=$(run_cli "$home" review)
  assert_contains "$out" "NEEDS YOU (3)" "an open worker decision must count as needing the captain"
  assert_contains "$out" "worker decision open: " "the open worker decision is not shown"
  assert_contains "$out" "which branch to cut from" "the open worker decision text is missing"
  pass "review: an open worker decision is listed under NEEDS YOU"
}

test_review_bounds_the_queue_and_discloses_the_rest() {
  local home out i
  home=$(new_home review-queue)
  {
    printf '## Queued\n'
    for i in 1 2 3 4 5; do printf -- '- [ ] q%s - Queued item %s (repo: demo) (kind: ship) (since 2026-11-03)\n' "$i" "$i"; done
  } > "$home/data/backlog.md"
  out=$(FM_REVIEW_ONLY_QUEUED_LIMIT=2 run_cli "$home" review)
  assert_contains "$out" "QUEUED (5)" "the queued count must be the whole queue"
  assert_contains "$out" "- q2 [demo/ship]" "the bound dropped an item inside it"
  assert_not_contains "$out" "- q3 [demo/ship]" "the bound did not apply"
  assert_contains "$out" "(3 more queued" "the omitted remainder was not disclosed"
  pass "review: the queued listing is bounded with its remainder counted"
}

test_review_lists_leaders_with_their_mark_and_latest_line() {
  local home out
  home=$(new_home review-leaders)
  write_backlog "$home"
  {
    printf -- '- leader-one - First leader (home: %s/h1; scope: first scope; projects: demo; added 2026-10-01)\n' "$home"
    printf -- '- leader-two - Second leader (home: %s/h2; scope: second scope; projects: demo; added 2026-10-01; on-demand)\n' "$home"
  } > "$home/data/secondmates.md"
  printf '%s\n' 'working [at=7]: routing request for leader-one' > "$home/state/leader-one.status"
  out=$(run_cli "$home" review)
  assert_contains "$out" "- leader-one (always on) first scope" "an unmarked leader route is missing"
  assert_contains "$out" "latest: working [at=7]: routing request for leader-one" "the leader's parent-channel line is missing"
  assert_contains "$out" "- leader-two (on demand) second scope" "the on-demand mark is not shown"
  pass "review: leaders are listed with their mark and the last parent-channel line"
}

test_review_reports_an_unreadable_backlog_without_failing() {
  local home out status
  home=$(new_home review-broken)
  printf '%s\n' 'not a backlog' > "$home/data/backlog.md"
  chmod 000 "$home/data/backlog.md"
  status=0
  out=$(run_cli "$home" review) || status=$?
  chmod 644 "$home/data/backlog.md"
  expect_code 0 "$status" "the review must never fail the session start"
  assert_contains "$out" "REVIEW - open and held items" "the review heading is missing"
  pass "review: a backlog that cannot be read is reported, not fatal"
}

test_review_is_read_only() {
  local home before after
  home=$(new_home review-readonly)
  write_backlog "$home"
  printf '%s\n' 'working [at=2]: line' > "$home/state/work-a.status"
  before=$(cd "$home" && find . -type f -exec cksum {} + | sort)
  run_cli "$home" review >/dev/null
  after=$(cd "$home" && find . -type f -exec cksum {} + | sort)
  [ "$before" = "$after" ] || fail "the review changed files in the home"
  [ ! -d "$home/state/secondmate-summary-cache" ] || fail "the review wrote the remote-summary cache"
  pass "review: reads only, changes nothing in the home"
}

# --- every arming place stands down ---------------------------------------------------

test_operating_block_and_repair_line_carry_no_arm_instruction() {
  local home out
  home=$(new_home block)
  out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" "$ROOT/bin/fm-supervision-instructions.sh" --harness claude)
  assert_contains "$out" "fm-watch-arm" "control: the ordinary block must name the watcher arm"
  : > "$home/config/review-only"
  for harness in claude codex pi omp opencode grok cursor agy unknown; do
    out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" "$ROOT/bin/fm-supervision-instructions.sh" --harness "$harness")
    assert_contains "$out" "review-only posture" "$harness: the block is not the review-only block"
    assert_contains "$out" "This home supervises nothing" "$harness: the block does not say the home supervises nothing"
    assert_not_contains "$out" "fm-watch-arm" "$harness: the block names a watcher arm"
    assert_not_contains "$out" "fm_watch_arm" "$harness: the block names an arm tool"
    out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" "$ROOT/bin/fm-supervision-instructions.sh" --harness "$harness" --repair-line)
    assert_contains "$out" "Review-only posture" "$harness: the repair line is not the review-only line"
    assert_not_contains "$out" "repair missing watcher" "$harness: the repair line tells the session to repair a watcher"
  done
  pass "supervision block and repair line: the review-only text on every harness, no arm instruction"
}

# state_is_empty <state-dir>: nothing at all was written there.
state_is_empty() {
  [ -z "$(find "$1" -mindepth 1 -print -quit 2>/dev/null)" ]
}

test_every_arming_script_stands_down_and_writes_nothing() {
  local home out status script
  home=$(new_home standdown)
  : > "$home/state/task1.meta"
  : > "$home/config/review-only"
  for script in fm-watch-arm.sh fm-watch.sh fm-watch-checkpoint.sh; do
    status=0
    out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/$script" 2>&1) || status=$?
    expect_code 0 "$status" "$script must exit 0 in the posture"
    assert_contains "$out" "review-only posture: watcher not started" "$script did not say it stood down"
  done
  status=0
  out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-supervision-host.sh" park 2>&1) || status=$?
  expect_code 0 "$status" "the supervision host must exit 0 in the posture"
  assert_contains "$out" "supervision-host stood down: review-only posture" "the host did not say it stood down"
  status=0
  out=$(env -u FM_CONFIG_OVERRIDE FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-supervise-daemon.sh" 2>&1) || status=$?
  expect_code 0 "$status" "the away daemon must exit 0 in the posture"
  assert_contains "$out" "away daemon not started" "the away daemon did not say it stood down"
  [ "$(find "$home/state" -mindepth 1 | wc -l | tr -d ' ')" -eq 1 ] || fail "an arming script wrote into state/: $(find "$home/state" -mindepth 1)"
  assert_present "$home/state/task1.meta" "the fixture task record disappeared"
  pass "watcher, arm wrapper, checkpoint, supervision host, and away daemon stand down and write nothing"
}

# The supervision host and everything gated on it (the dialog-mirror writers,
# the attended hand-back, the host's lease claim) key off one home gate, so the
# posture closes it once.
test_the_posture_closes_the_supervision_host_gate() {
  local home
  home=$(new_home host-gate)
  bash "$ROOT/bin/fm-supervision-engine-lib.sh" enabled "$home/config" claude \
    || fail "control: a Claude primary must run the host by default"
  : > "$home/config/review-only"
  bash "$ROOT/bin/fm-supervision-engine-lib.sh" enabled "$home/config" claude \
    && fail "a home in the posture ran the supervision host"
  : > "$home/config/supervision-host"
  bash "$ROOT/bin/fm-supervision-engine-lib.sh" enabled "$home/config" claude \
    && fail "an explicit host opt-in outranked the posture"
  pass "supervision host gate: closed in the posture, even with an explicit host opt-in"
}

test_bootstrap_runs_detect_only_in_the_posture() {
  local home root out
  home=$(new_home bootstrap)
  root="$TMP_ROOT/bootstrap-root"
  mkdir -p "$root"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  git -C "$root" checkout -q -B fm/stranded-feature
  # Detect-only without the lock is the one bootstrap mode whose tangle line
  # tells the reader to leave restore work to the lock holder, so that wording
  # proves the mutating sweeps (leader convergence, liveness, nudges, clone
  # refresh) were switched off by the posture alone.
  out=$(env -u FM_CONFIG_OVERRIDE -u FM_BOOTSTRAP_DETECT_ONLY FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_BOOTSTRAP_NETWORK=skip "$ROOT/bin/fm-bootstrap.sh" 2>&1)
  assert_contains "$out" "restore the primary with: git -C" "control: ordinary bootstrap must print the repair remediation"
  : > "$home/config/review-only"
  out=$(env -u FM_CONFIG_OVERRIDE -u FM_BOOTSTRAP_DETECT_ONLY FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_BOOTSTRAP_NETWORK=skip "$ROOT/bin/fm-bootstrap.sh" 2>&1)
  assert_contains "$out" "read-only session must leave restore work" "bootstrap did not run detect-only in the posture"
  assert_not_contains "$out" "restore the primary with: git -C" "bootstrap printed a repair remediation in the posture"
  pass "bootstrap: detect-only in the posture, so none of its mutating sweeps runs"
}

test_predicate_follows_the_posture_file
test_state_only_callers_resolve_the_home_config
test_supervision_predicate_never_needs_supervision_in_the_posture
test_switch_on_off_status_active
test_switch_refuses_a_symlinked_posture_file
test_review_sections_and_classification
test_review_names_a_worker_decision_that_is_still_open
test_review_bounds_the_queue_and_discloses_the_rest
test_review_lists_leaders_with_their_mark_and_latest_line
test_review_reports_an_unreadable_backlog_without_failing
test_review_is_read_only
test_operating_block_and_repair_line_carry_no_arm_instruction
test_every_arming_script_stands_down_and_writes_nothing
test_the_posture_closes_the_supervision_host_gate
test_bootstrap_runs_detect_only_in_the_posture

echo "# fm-review-only.test.sh: all assertions passed"
