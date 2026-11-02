#!/usr/bin/env bash
# fm-pool.sh - read-only table of a project's worker-slot pool. LOCAL PATCH, never
# upstreamed (docs/local-patch-reconciliation.md).
#
# Usage:
#   fm-pool.sh status [<project>] [--max-trees <n>]
#
# Prints how many of the project's pool slots are in use against max_trees, then
# each held copy: which task holds it, whether it looks freeable, why, and for a
# freeable one the exact command that frees it. With no <project> it covers every
# project clone in this home's projects directory that has at least one slot.
# <project> is a clone's name, projects/<name>, or a path.
#
# This is the same table bin/fm-spawn.sh prints when treehouse refuses a new copy
# because the pool is at max_trees, so a leader can read it before a spawn fails.
# It only reads. It never frees, returns or changes a copy, and "freeable" only
# means the printed command would be allowed to free it; run that command yourself.
# --max-trees is for a caller that already knows the figure treehouse printed; left
# out, the figure is the repository's treehouse.toml, then the user-level treehouse
# config, then treehouse's default of 16.
#
# bin/fm-pool-lib.sh owns the classification rules and why each verdict holds. A
# freeable verdict from a task's own record is bin/fm-teardown.sh <task> --check,
# the landed-work test teardown applies, so the table can never call a copy
# freeable that teardown would refuse.
set -u

# The usage block of the header above, on stdout, exit 0, no side effects.
pool_help() {
  awk '/^# Usage:/ { p = 1 } p { if ($0 !~ /^#/ || $0 == "#") exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}
case "${1:-}" in
  -h | --help) pool_help; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
FM_POOL_TEARDOWN_BIN="${FM_POOL_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pool-lib.sh
. "$SCRIPT_DIR/fm-pool-lib.sh"

usage() {
  echo "usage: fm-pool.sh status [<project>] [--max-trees <n>]" >&2
}

# Print the table for one project clone. Returns 1 when its pool cannot be read.
pool_status_one() {  # <project-dir> <max-trees-or-empty> <quiet-when-empty 0|1>
  local proj=$1 max=$2 quiet=$3 name json total held avail verdicts max_note=''
  local slot kind task why cmd line freeable_lines='' held_lines=''
  name=$(basename "$proj")
  fm_pool_status_json "$proj" || {
    echo "Pool for $name: cannot be read - $FM_POOL_ERROR"
    return 1
  }
  json=$FM_POOL_JSON
  total=$(printf '%s\n' "$json" | jq 'length')
  if [ "$total" -eq 0 ]; then
    [ "$quiet" -eq 1 ] || echo "Pool for $name: no copies yet, so nothing is in use"
    return 0
  fi
  if [ -z "$max" ]; then
    IFS=$'\t' read -r max max_note <<EOF
$(fm_pool_max_trees "$proj")
EOF
    case "$max_note" in
      "treehouse default"*) max_note=" ($max_note)" ;;
      *) max_note='' ;;
    esac
  fi

  verdicts=$(fm_pool_verdicts "$json" | sort -t "$FM_POOL_SEP" -k1,1n)
  avail=0
  held=0
  while IFS=$FM_POOL_SEP read -r slot kind task why cmd; do
    [ -n "$slot" ] || continue
    case "$kind" in
      available) avail=$((avail + 1)) ;;
      freeable)
        held=$((held + 1))
        freeable_lines="$freeable_lines  slot $slot  $task: $why
      free it with: $cmd
"
        ;;
      *)
        held=$((held + 1))
        held_lines="$held_lines  slot $slot  $task: $why
"
        ;;
    esac
  done <<EOF
$verdicts
EOF

  if [ "$held" -ge "$max" ]; then
    printf 'Pool for %s is full: %s of %s slots in use%s\n' "$name" "$held" "$max" "$max_note"
  else
    printf 'Pool for %s: %s of %s slots in use%s\n' "$name" "$held" "$max" "$max_note"
  fi
  if [ "$avail" -gt 0 ]; then
    printf '%s slot(s) are not in use.\n' "$avail"
    if [ "$held" -ge "$max" ] || [ "$((held + avail))" -ge "$max" ]; then
      echo "Treehouse still refuses new copies when none of them can be reused by this clone, for example because they belong to another clone."
    fi
  fi
  if [ -n "$freeable_lines" ]; then
    echo "Copies that look freeable (nothing is freed automatically; freeing one ends that task's worker, so read a finished scout's report first):"
    printf '%s' "$freeable_lines"
  elif [ "$held" -gt 0 ]; then
    echo "No copy looks freeable."
  fi
  if [ -n "$held_lines" ]; then
    echo "Copies that are not freeable:"
    printf '%s' "$held_lines"
  fi
  return 0
}

main() {
  local project='' max='' proj rc=0 any=0
  [ "${1:-}" = status ] || { usage; return 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --max-trees)
        [ "$#" -ge 2 ] || { usage; return 2; }
        case "$2" in '' | *[!0-9]*) echo "error: --max-trees takes a number" >&2; return 2 ;; esac
        max=$2
        shift 2
        ;;
      -h | --help) pool_help; return 0 ;;
      -*) usage; return 2 ;;
      *)
        [ -z "$project" ] || { usage; return 2; }
        project=$1
        shift
        ;;
    esac
  done

  if [ -n "$project" ]; then
    proj=$(fm_pool_project_dir "$project") || {
      echo "error: no project clone matches '$project' under $PROJECTS" >&2
      return 2
    }
    pool_status_one "$proj" "$max" 0 || rc=1
    return "$rc"
  fi

  local out
  for proj in "$PROJECTS"/*/; do
    [ -d "$proj" ] || continue
    [ -e "${proj}.git" ] || continue
    proj=${proj%/}
    out=$(pool_status_one "$proj" "$max" 1) || rc=1
    [ -n "$out" ] || continue
    [ "$any" -eq 0 ] || echo
    printf '%s\n' "$out"
    any=1
  done
  [ "$any" -eq 1 ] || echo "No project in this home has any pool slot."
  return "$rc"
}

main "$@"
