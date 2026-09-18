#!/usr/bin/env bash
# fm-treehouse-legacy-pool-report.sh - read-only inventory of pre-per-home-root
# treehouse pools (SYS-58).
#
# bin/fm-spawn.sh now pins TREEHOUSE_ROOT to $FM_HOME/state on every
# interactive crew-task `treehouse get`, so pool roots are per-home even when
# two homes clone the same project from the same origin. Any pool acquired
# BEFORE that change under treehouse's own machine-wide default root
# (~/.treehouse when TREEHOUSE_ROOT/config/--root is unset - treehouse's own
# ResolvePoolRoot fallback) is now invisible to a per-home
# `TREEHOUSE_ROOT="$FM_HOME/state" treehouse status` or `treehouse prune`.
#
# This script never prunes, destroys, or modifies anything: it only lists
# what is still under the legacy root so an operator can review it, then run
# treehouse's own `treehouse destroy <pool-path> --all` by hand once
# satisfied a slot is safe. A leased slot is very likely a durable secondmate
# home lease (bin/fm-home-seed.sh's `treehouse get --lease`, which stays on
# the machine-wide default root by design) and must not be destroyed from
# here or without checking data/secondmates.md first.
#
# Usage:
#   fm-treehouse-legacy-pool-report.sh [--root <dir>]
#
# --root defaults to $HOME/.treehouse, the same fallback treehouse itself
# uses when TREEHOUSE_ROOT is unset. Pass an explicit --root only to review a
# different legacy pool location.
#
# For each <root>/<pool>/treehouse-state.json found (pool directories are
# direct children of the root), each recorded worktree is reported with:
#   - leased/lease-holder, read directly from the pool's own state file
#   - dirty/clean, a direct read-only `git status --porcelain` on the worktree
#   - a live process still open on the worktree directory, via
#     bin/fm-lock-lib.sh's fail-safe lsof check (missing/erroring lsof reports
#     "in-use-or-unknown", never "safe to remove")
#   - whether this home's own state/*.meta records still point a task's
#     worktree= at that path
#
# Read-only and side-effect free. Exits 0 on a successful read regardless of
# findings; exit 2 only on a usage error or a missing required tool.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

FM_LOCK_LOG_PREFIX=fm-treehouse-legacy-pool-report
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"

LEGACY_ROOT=${HOME:-}/.treehouse

usage() {
  echo "Usage: fm-treehouse-legacy-pool-report.sh [--root <dir>]" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] || usage
      LEGACY_ROOT=$2
      shift 2
      ;;
    -h | --help) usage ;;
    *) usage ;;
  esac
done

command -v jq >/dev/null 2>&1 || {
  echo "error: jq is required" >&2
  exit 2
}

# A task record in THIS home whose worktree= names exactly this path, if any.
referencing_task() { # <worktree-path>
  local wt=$1 meta
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    if grep -qxF "worktree=$wt" "$meta" 2>/dev/null; then
      basename "$meta" .meta
      return 0
    fi
  done
  return 1
}

if [ ! -d "$LEGACY_ROOT" ]; then
  echo "No legacy treehouse pool root found at $LEGACY_ROOT; nothing to review."
  exit 0
fi

echo "READ-ONLY inventory of $LEGACY_ROOT - nothing here is pruned or destroyed."
echo "Review each flagged slot, then use treehouse's own 'destroy <pool-path> --all' by hand once satisfied it is safe."
echo "Leased slots are very likely durable secondmate home leases - check data/secondmates.md before touching one."
echo

pool_count=0
worktree_count=0

for state_json in "$LEGACY_ROOT"/*/treehouse-state.json; do
  [ -e "$state_json" ] || continue
  pool_dir=$(dirname -- "$state_json")
  pool_name=$(basename -- "$pool_dir")
  pool_count=$((pool_count + 1))

  worktree_rows=$(jq -c '.worktrees[]? // empty' "$state_json" 2>/dev/null) || {
    echo "pool $pool_name: could not parse $state_json - skipped" >&2
    continue
  }

  printf 'pool %s (%s):\n' "$pool_name" "$pool_dir"
  if [ -z "$worktree_rows" ]; then
    echo "  (no worktrees recorded)"
    echo
    continue
  fi

  while IFS= read -r row; do
    [ -n "$row" ] || continue
    worktree_count=$((worktree_count + 1))
    name=$(printf '%s' "$row" | jq -r '.name')
    wt_path=$(printf '%s' "$row" | jq -r '.path')
    leased=$(printf '%s' "$row" | jq -r '.leased // false')
    lease_holder=$(printf '%s' "$row" | jq -r '.lease_holder // ""')

    flags=""
    [ "$leased" != "true" ] || flags="${flags} leased(${lease_holder:-unknown})"

    if [ -d "$wt_path" ]; then
      if [ -n "$(git -C "$wt_path" status --porcelain 2>/dev/null)" ]; then
        flags="${flags} dirty"
      else
        flags="${flags} clean"
      fi
      fm_lock_has_live_holder "" "$wt_path" && flags="${flags} in-use-or-unknown"
    else
      flags="${flags} MISSING-ON-DISK"
    fi

    task=$(referencing_task "$wt_path") && flags="${flags} task:${task}"

    printf '  %-4s %-70s%s\n' "$name" "$wt_path" "$flags"
  done <<EOF_ROWS
$worktree_rows
EOF_ROWS
  echo
done

if [ "$pool_count" -eq 0 ]; then
  echo "No pool state files found under $LEGACY_ROOT."
  exit 0
fi

echo "Total: $pool_count pool(s), $worktree_count worktree(s) under $LEGACY_ROOT."
if command -v du >/dev/null 2>&1; then
  echo "Disk usage: $(du -sh "$LEGACY_ROOT" 2>/dev/null | cut -f1)"
fi
