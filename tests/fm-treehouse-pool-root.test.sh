#!/usr/bin/env bash
# tests/fm-treehouse-pool-root.test.sh - cross-home treehouse pool isolation.
#
# Treehouse's own pool identity is keyed only by <repo-basename>-<hash of the
# project's remote origin URL>, never by which firstmate home is asking. Two
# separate homes that each clone the same project from the same real origin
# (a same-origin secondmate/main pair is the common case) therefore hash to
# the identical machine-wide default pool and would physically share one set
# of worktrees. bin/fm-spawn.sh now pins TREEHOUSE_ROOT to the home's own
# state directory on every interactive crew-task `treehouse get`, so pool
# roots are per-home regardless of shared origins. This test proves the two
# homes actually resolve to two different roots, not just that the sent text
# changed shape (tests/fm-tangle-guard.test.sh covers that).
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-treehouse-pool-root)
fm_git_identity fmtest fmtest@example.invalid

# A record fakebin: unlike fm_test_fake_tmux_spawn (which only logs -l
# payloads), this logs every raw tmux invocation so the exact
# `TREEHOUSE_ROOT='...' treehouse get` line sent to the pane can be inspected.
make_record_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
[ -n "${FM_TMUX_REC:-}" ] && printf 'tmux %s\n' "$*" >> "$FM_TMUX_REC"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
window_file="$(dirname "$0")/.spawn-window"
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  # A launch sends Enter only to a window that list-windows still reports, so the
  # fake remembers the name new-window was given, as fm_test_fake_tmux_spawn does.
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    printf '%s\n' "@spawnwid"
    exit 0
    ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  has-session|new-session|send-keys|set-window-option) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# Spawn one task in <home> against a project clone with the given origin,
# returning the exact TREEHOUSE_ROOT value the pane was sent.
spawn_and_capture_root() {
  local home=$1 id=$2 proj=$3 origin_bare=$4 wt=$5 fakebin rec out status

  mkdir -p "$home/data"
  git clone --quiet "file://$origin_bare" "$proj"
  git -C "$proj" worktree add -q --detach "$wt" >/dev/null 2>&1

  fakebin=$(make_record_fakebin "$TMP_ROOT/$id-fake")
  fm_test_fake_sleep_noop "$fakebin"
  rec="$TMP_ROOT/$id-rec.log"
  : > "$rec"

  fm_test_spawn_brief "$home" "$id"
  out=$(FM_TMUX_REC="$rec" fm_test_run_spawn "$home" "$wt" "$fakebin" \
    "$id" "$proj" codex --mode no-mistakes --yolo off); status=$?
  [ "$status" -eq 0 ] || fail "spawn for $id failed (status=$status): $out"

  grep -o "TREEHOUSE_ROOT='[^']*'" "$rec" | head -1
}

test_same_origin_clones_resolve_to_different_pool_roots() {
  local home_one home_two origin_bare root_one root_two

  home_one="$TMP_ROOT/home-one"
  home_two="$TMP_ROOT/home-two"
  mkdir -p "$home_one" "$home_two"

  # The single shared real origin: home_one's and home_two's own clones of
  # "the same project" both point at it, exactly like the pmos main home and
  # the secondmate-workspaceos-firstmate secondmate each cloning firstmate,
  # pmos, and personal from the same paths.
  git init -q -b main "$TMP_ROOT/origin-template"
  git -C "$TMP_ROOT/origin-template" commit -q --allow-empty -m init
  git clone --quiet --bare "$TMP_ROOT/origin-template" "$TMP_ROOT/shared-origin.git"
  origin_bare="$TMP_ROOT/shared-origin.git"

  root_one=$(spawn_and_capture_root "$home_one" pool-root-home-one-aa1 \
    "$TMP_ROOT/home-one-proj" "$origin_bare" "$TMP_ROOT/home-one-wt")
  root_two=$(spawn_and_capture_root "$home_two" pool-root-home-two-bb2 \
    "$TMP_ROOT/home-two-proj" "$origin_bare" "$TMP_ROOT/home-two-wt")

  [ -n "$root_one" ] || fail "home_one's spawn did not send a TREEHOUSE_ROOT prefix at all"
  [ -n "$root_two" ] || fail "home_two's spawn did not send a TREEHOUSE_ROOT prefix at all"

  [ "$root_one" != "$root_two" ] || \
    fail "same-origin clones in two different homes resolved to the SAME treehouse pool root ($root_one) - the cross-home collision is not fixed"

  [ "$root_one" = "TREEHOUSE_ROOT='$home_one/state'" ] || \
    fail "home_one's TREEHOUSE_ROOT was $root_one, expected TREEHOUSE_ROOT='$home_one/state'"
  [ "$root_two" = "TREEHOUSE_ROOT='$home_two/state'" ] || \
    fail "home_two's TREEHOUSE_ROOT was $root_two, expected TREEHOUSE_ROOT='$home_two/state'"

  pass "fm-spawn: two homes cloning the same real origin pin two different treehouse pool roots"
}

# --- recovery skill uses the per-home root too (adversarial-review P1) -----

# stuck-crewmate-recovery's own supervisor-facing inspection command must
# carry the same per-home TREEHOUSE_ROOT the fix pins in fm-spawn.sh, or a
# supervisor inspecting a stuck task would read the OLD default pool - blind
# to anything acquired under the new per-home root - and could misdiagnose
# whether a recorded worktree is safe to relaunch.
test_recovery_skill_pins_per_home_treehouse_root() {
  local skill="$ROOT/.agents/skills/stuck-crewmate-recovery/SKILL.md"
  assert_present "$skill" "stuck-crewmate-recovery skill file is missing"
  # shellcheck disable=SC2016 # $FM_HOME is literal Markdown, not a shell expansion here.
  assert_grep 'TREEHOUSE_ROOT="$FM_HOME/state" treehouse status' "$skill" \
    "recovery playbook must inspect the per-home treehouse pool, not the machine-wide default"
  pass "stuck-crewmate-recovery: recovery inspection command carries the per-home TREEHOUSE_ROOT"
}

# --- legacy pool report: read-only migration inventory (adversarial-review P2) ---

# A "poison" treehouse fake: fails loudly and logs if ever invoked, so a pass
# here behaviorally proves fm-treehouse-legacy-pool-report.sh never shells
# out to treehouse at all (it only reads treehouse-state.json and git status
# directly) - not just that it happens not to call destroy/prune today.
make_poison_treehouse_fakebin() {
  local dir=$1 log=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf 'treehouse %s\n' "\$*" >> "$log"
exit 1
SH
  chmod +x "$fakebin/treehouse"
  printf '%s\n' "$fakebin"
}

test_legacy_pool_report_flags_state_without_destroying() {
  local legacy_root home dirty_wt clean_wt fakebin poison_log out status

  legacy_root="$TMP_ROOT/legacy-report-root"
  home="$TMP_ROOT/legacy-report-home"
  mkdir -p "$legacy_root/proj-abc123/1/proj" "$legacy_root/proj-abc123/2/proj" \
    "$home/state"

  git init -q -b main "$legacy_root/proj-abc123/1/proj"
  git -C "$legacy_root/proj-abc123/1/proj" commit -q --allow-empty -m init
  echo dirty >> "$legacy_root/proj-abc123/1/proj/f.txt"

  git init -q -b main "$legacy_root/proj-abc123/2/proj"
  git -C "$legacy_root/proj-abc123/2/proj" commit -q --allow-empty -m init
  dirty_wt="$legacy_root/proj-abc123/1/proj"
  clean_wt="$legacy_root/proj-abc123/2/proj"

  cat > "$legacy_root/proj-abc123/treehouse-state.json" <<EOF
{
  "worktrees": [
    {"name": "1", "path": "$dirty_wt", "created_at": "2026-09-01T00:00:00Z"},
    {"name": "2", "path": "$clean_wt", "created_at": "2026-09-02T00:00:00Z", "leased": true, "lease_id": "abc", "lease_holder": "secondmate-nip"}
  ]
}
EOF
  printf 'worktree=%s\n' "$dirty_wt" > "$home/state/legacy-review-task.meta"

  poison_log="$TMP_ROOT/legacy-report-poison.log"
  fakebin=$(make_poison_treehouse_fakebin "$TMP_ROOT/legacy-report-fake" "$poison_log")

  out=$(FM_HOME="$home" PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-treehouse-legacy-pool-report.sh" --root "$legacy_root" 2>&1); status=$?

  [ "$status" -eq 0 ] || fail "legacy pool report exited $status: $out"
  assert_contains "$out" "READ-ONLY inventory" "report did not announce its read-only nature"
  assert_contains "$out" "dirty" "report did not flag the dirty worktree"
  assert_contains "$out" "task:legacy-review-task" "report did not cross-reference the referencing task record"
  assert_contains "$out" "leased(secondmate-nip)" "report did not flag the leased worktree and its holder"
  assert_contains "$out" "clean" "report did not report the leased worktree's clean git status"
  assert_contains "$out" "Total: 1 pool(s), 2 worktree(s)" "report did not total the pool and worktree counts"

  assert_absent "$poison_log" "legacy pool report must never shell out to treehouse itself"
  [ -d "$dirty_wt" ] || fail "legacy pool report must never remove a flagged worktree (dirty)"
  [ -d "$clean_wt" ] || fail "legacy pool report must never remove a flagged worktree (leased/clean)"
  [ -f "$legacy_root/proj-abc123/treehouse-state.json" ] || \
    fail "legacy pool report must never modify or remove the pool's own state file"

  pass "fm-treehouse-legacy-pool-report: flags dirty/leased/referenced legacy slots and touches nothing"
}

test_legacy_pool_report_handles_missing_root() {
  local out status
  out=$("$ROOT/bin/fm-treehouse-legacy-pool-report.sh" --root "$TMP_ROOT/no-such-legacy-root" 2>&1); status=$?
  [ "$status" -eq 0 ] || fail "missing legacy root should not be an error, got exit $status: $out"
  assert_contains "$out" "nothing to review" "missing legacy root should report nothing to review"
  pass "fm-treehouse-legacy-pool-report: an absent legacy root is reported, not an error"
}

test_same_origin_clones_resolve_to_different_pool_roots
test_recovery_skill_pins_per_home_treehouse_root
test_legacy_pool_report_flags_state_without_destroying
test_legacy_pool_report_handles_missing_root
