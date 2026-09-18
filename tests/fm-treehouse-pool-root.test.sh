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
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  new-window) printf '%s\n' "@spawnwid"; exit 0 ;;
  list-windows) exit 0 ;;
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

test_same_origin_clones_resolve_to_different_pool_roots
