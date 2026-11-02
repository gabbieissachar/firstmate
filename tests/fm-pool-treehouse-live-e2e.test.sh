#!/usr/bin/env bash
# Live guard for the two things bin/fm-pool-lib.sh reads from the INSTALLED
# treehouse and cannot assume: the text of its refusal when a pool is at
# max_trees, and the shape of `treehouse status --json`.
#
# A fake treehouse can only confirm what the fake was written to say, so this
# guard drives the real binary in a scratch pool (TREEHOUSE_ROOT inside the test's
# own temp directory, never a pool a worker uses) with max_trees = 2:
#   - a third `treehouse get --lease` is refused, and fm_pool_parse_refusal reads
#     both figures from treehouse's real message
#   - bin/fm-pool.sh status reads the real pool list and calls the pool full
#   - the command the table prints for a freeable copy really frees it
# It spends no model tokens, so it runs wherever treehouse is installed and fails
# naming the treehouse version when the message or the list changes shape, which is
# the signal to update fm_pool_parse_refusal or the status reader. FM_LIVE=1 or
# FM_POOL_TREEHOUSE_LIVE=1 makes an absent treehouse a failure instead of a skip.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate default-on FM_POOL_TREEHOUSE_LIVE treehouse git jq
fm_git_identity fmtest fmtest@example.invalid

POOL="$ROOT/bin/fm-pool.sh"
TMP_ROOT=$(fm_test_tmproot fm-pool-treehouse-live)
export TREEHOUSE_NO_UPDATE_CHECK=1

TH_VERSION=$(treehouse --version 2>&1 | head -1)

test_real_treehouse_refusal_table_and_free_command() {
  local home proj out refusal path holder rc=0
  home=$TMP_ROOT/home
  proj=$home/projects/proj
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  fm_git_init_commit "$home/seed"
  fm_git_add_origin "$home/seed" "$home/origin.git"
  git clone -q "file://$home/origin.git" "$proj"
  printf 'max_trees = 2\n' > "$proj/treehouse.toml"

  for holder in fm-a fm-b; do
    ( cd "$proj" && TREEHOUSE_ROOT="$home/state" treehouse get --lease --lease-holder "$holder" ) >/dev/null 2>&1 \
      || fail "treehouse ($TH_VERSION) could not lease a slot for $holder"
  done

  refusal=$( cd "$proj" && TREEHOUSE_ROOT="$home/state" treehouse get --lease --lease-holder fm-c 2>&1 ) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || fail "treehouse ($TH_VERSION) leased a third slot past max_trees = 2"
  # shellcheck source=bin/fm-pool-lib.sh disable=SC1091
  . "$ROOT/bin/fm-pool-lib.sh"
  fm_pool_parse_refusal "$refusal" \
    || fail "treehouse ($TH_VERSION) refused with text fm_pool_parse_refusal no longer reads: $refusal"
  [ "$FM_POOL_REFUSAL_IN_USE" = 2 ] && [ "$FM_POOL_REFUSAL_MAX" = 2 ] \
    || fail "treehouse ($TH_VERSION) refusal read as in_use=$FM_POOL_REFUSAL_IN_USE max=$FM_POOL_REFUSAL_MAX, expected 2 and 2: $refusal"

  out=$(FM_HOME=$home "$POOL" status proj 2>&1) \
    || fail "fm-pool.sh status failed against treehouse ($TH_VERSION): $out"
  assert_contains "$out" "Pool for proj is full: 2 of 2 slots in use" "the real pool list is read as a full pool ($TH_VERSION)"
  assert_contains "$out" "free it with: treehouse return " "a leased, clean, record-less copy is offered as freeable ($TH_VERSION)"

  path=$(printf '%s\n' "$out" | sed -n 's/^ *free it with: treehouse return //p' | head -1)
  [ -d "$path" ] || fail "the printed free command names no copy: $out"
  ( cd "$home" && treehouse return "$path" ) </dev/null >/dev/null 2>&1 \
    || fail "the command the table printed did not run against treehouse ($TH_VERSION): treehouse return $path"
  out=$(FM_HOME=$home "$POOL" status proj 2>&1)
  assert_contains "$out" "Pool for proj: 1 of 2 slots in use" "the freed copy is no longer in use ($TH_VERSION)"
  pass "fm-pool: treehouse $TH_VERSION's refusal text, status list and return command still match what fm-pool reads and prints"
}

fm_test_run test_real_treehouse_refusal_table_and_free_command
