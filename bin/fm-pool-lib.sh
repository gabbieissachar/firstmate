# shellcheck shell=bash
# shellcheck disable=SC2034 # FM_POOL_ERROR is an output global, read by the sourcing caller.
# fm-pool-lib.sh - read the worker-slot pool of one project and say which of its
# copies look freeable. LOCAL PATCH, never upstreamed (docs/local-patch-reconciliation.md).
#
# Sourced by bin/fm-pool.sh (the on-demand table) and used, through that script,
# by bin/fm-spawn.sh when treehouse refuses a new copy because the project's pool
# is at max_trees. This library only reads: it frees nothing, returns nothing and
# writes nothing. Freeing a copy is a separate act the reader performs with the
# command the table prints.
#
# Callers set FM_HOME (the home whose pool this is), STATE (that home's state
# directory), PROJECTS (its project clones) and SCRIPT_DIR (this bin/ directory),
# and source bin/fm-backend.sh, bin/fm-wake-lib.sh and bin/fm-timeout-lib.sh first.
#
# What a pool is. Every crew copy of a project is one slot of the pool under
# TREEHOUSE_ROOT=<home>/state (bin/fm-spawn.sh pins that root per home, so a home's
# pool is its own; fm_pool_treehouse_root is the one place that spells it).
# `treehouse status --json` lists the slots, and bin/fm-wake-lib.sh's slot-owner
# claim (<pool>/<slot>/.fm-slot-owner) names the task that took each one.
#
# The verdict for one held slot, first match wins. "Freeable" only ever means "a
# plain command below would be allowed to free it"; nothing here frees anything.
#   - not held (treehouse says available)          -> counted, never listed
#   - no owner recorded (no claim, no lease holder) -> held: nobody can say whose it is
#   - the task has no record in this home           -> the record-less rule below
#   - the task's worker is still going              -> held: task live
#       a ship is going while its endpoint is there; a scout is going while its
#       endpoint is there and its latest status is not `done`
#   - otherwise bin/fm-teardown.sh <task> --check decides. That is the landed-work
#       test teardown itself runs (uncommitted and unlanded work, the scout report
#       and captain-call gate), reused rather than rewritten: exit 0 -> freeable
#       with `bin/fm-teardown.sh <task>`, otherwise held with teardown's own
#       first refusal line as the reason.
# The record-less rule (a task that was torn down, or never had a record here):
# teardown cannot run without a record, so the copy is freeable only when treehouse
# reports it leased (so nothing runs in it), it has no uncommitted change and every
# commit in it is on a remote branch. That is deliberately stricter than teardown's
# own test, which also accepts a merged PR or content already in the default
# branch, because with no record there is nothing to prove those against. The
# command is `treehouse return <path>` without --force, which itself refuses a
# copy with uncommitted changes.

FM_POOL_DEFAULT_MAX_TREES=16
FM_POOL_CHECK_TIMEOUT_SECS=${FM_POOL_CHECK_TIMEOUT_SECS:-30}
FM_POOL_JOBS=${FM_POOL_JOBS:-6}
FM_POOL_TEARDOWN_BIN=${FM_POOL_TEARDOWN_BIN:-}
FM_POOL_ERROR=
FM_POOL_JSON=
FM_POOL_REFUSAL_IN_USE=
FM_POOL_REFUSAL_MAX=
# Field separator of the verdict lines and the slot rows. Not a tab: a tab is shell
# whitespace, so `read` would fold an empty field into its neighbour.
FM_POOL_SEP=$'\037'

# One verdict line: <slot> <kind> <task> <why> <command>.
fm_pool_emit() {  # <slot> <kind> <task> <why> [<command>]
  printf '%s%s%s%s%s%s%s%s%s\n' "$1" "$FM_POOL_SEP" "$2" "$FM_POOL_SEP" "$3" "$FM_POOL_SEP" "$(fm_pool_oneline "$4")" "$FM_POOL_SEP" "${5:-}"
}

# The treehouse pool root bin/fm-spawn.sh pins for this home's crew copies.
fm_pool_treehouse_root() {
  printf '%s/state\n' "$FM_HOME"
}

# A project argument as an absolute directory: a path, projects/<name>, or the
# bare name of a clone under this home's projects directory.
fm_pool_project_dir() {  # <name|path>
  local arg=$1 candidate
  case "$arg" in
    projects/*) arg="$PROJECTS/${arg#projects/}" ;;
  esac
  for candidate in "$arg" "$PROJECTS/$arg"; do
    [ -d "$candidate" ] || continue
    ( CDPATH='' cd -- "$candidate" 2>/dev/null && pwd -P ) && return 0
  done
  return 1
}

# The pool's slots as one JSON array, left in FM_POOL_JSON (a global, so a caller
# that needs FM_POOL_ERROR when this fails does not lose it to a subshell).
fm_pool_status_json() {  # <project-dir>
  local proj=$1 out
  FM_POOL_ERROR=
  FM_POOL_JSON=
  command -v treehouse >/dev/null 2>&1 || { FM_POOL_ERROR="treehouse is not installed"; return 1; }
  command -v jq >/dev/null 2>&1 || { FM_POOL_ERROR="jq is not installed"; return 1; }
  out=$( cd "$proj" 2>/dev/null &&
    TREEHOUSE_ROOT=$(fm_pool_treehouse_root) TREEHOUSE_NO_UPDATE_CHECK=1 treehouse status --json 2>/dev/null ) \
    || { FM_POOL_ERROR="treehouse status failed for $proj"; return 1; }
  if ! printf '%s\n' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    FM_POOL_ERROR="treehouse status printed no pool list for $proj"
    return 1
  fi
  FM_POOL_JSON=$out
}

# The pool size treehouse enforces: max_trees from the repository's treehouse.toml,
# else from the user-level config, else treehouse's own default of 16 (treehouse's
# README documents that order). Prints "<n><TAB><where it came from>". When treehouse
# itself has printed a figure - a spawn read its refusal - that figure wins and the
# caller passes it instead of calling this.
fm_pool_max_trees() {  # <project-dir>
  local proj=$1 file value
  for file in "$proj/treehouse.toml" "${HOME:-/nonexistent}/.config/treehouse/config.toml"; do
    [ -f "$file" ] || continue
    value=$(sed -n 's/^[[:space:]]*max_trees[[:space:]]*=[[:space:]]*\([0-9][0-9]*\)[[:space:]]*\(#.*\)\{0,1\}$/\1/p' "$file" | tail -1)
    [ -n "$value" ] || continue
    printf '%s\t%s\n' "$value" "$file"
    return 0
  done
  printf '%s\t%s\n' "$FM_POOL_DEFAULT_MAX_TREES" "treehouse default; no treehouse.toml sets it"
}

# Treehouse's own refusal for a pool at max_trees, found in <text> (a pane capture
# or treehouse's stderr): "all N worktrees are in use ... (max_trees = M)". On a
# yes FM_POOL_REFUSAL_IN_USE and FM_POOL_REFUSAL_MAX hold its two figures (the
# second is empty if its line cannot be read). The two are read from separate
# lines on purpose: a narrow pane wraps the longer variants of the message, and
# the text is treehouse's, not a harness's. tests/fm-pool-treehouse-live-e2e.test.sh
# proves it still matches the installed treehouse.
fm_pool_parse_refusal() {  # <text>
  local in_use max
  FM_POOL_REFUSAL_IN_USE=
  FM_POOL_REFUSAL_MAX=
  in_use=$(printf '%s\n' "$1" | sed -n 's/.*all \([0-9][0-9]*\) worktrees are in use.*/\1/p' | tail -1)
  [ -n "$in_use" ] || return 1
  max=$(printf '%s\n' "$1" | sed -n 's/.*max_trees = \([0-9][0-9]*\).*/\1/p' | tail -1)
  FM_POOL_REFUSAL_IN_USE=$in_use
  FM_POOL_REFUSAL_MAX=$max
}

# Whether a task's recorded endpoint is still there. An endpoint that exists but
# cannot be classified counts as there, because the only wrong answer that frees a
# live worker's copy is a false "gone". bin/fm-spawn.sh asks the same question
# before it takes a slot another task still claims.
fm_pool_endpoint_present() {  # <meta-file>
  local meta=$1 backend target id
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || return 1
  backend=$(fm_backend_of_meta "$meta")
  id=$(basename "$meta" .meta)
  if fm_backend_target_exists "$backend" "$target" "$(fm_worker_label_of_meta "$meta")"; then
    return 0
  fi
  case "$(fm_backend_agent_state "$backend" "$target")" in
    unreadable | ambiguous) return 0 ;;
  esac
  return 1
}

# The first word of a task's latest status line (done, working, blocked, ...).
fm_pool_last_status_verb() {  # <status-file>
  local line last=''
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] || last=$line
  done < "$1"
  printf '%s' "${last%%[ :[]*}"
}

# One line out of text: control characters become spaces so a record stays a line.
fm_pool_oneline() {
  printf '%s' "$1" | tr '\t\r\n' '   '
}

# The reason teardown gave for refusing, from its --check output.
fm_pool_refusal_reason() {  # <output>
  local line
  line=$(printf '%s\n' "$1" | grep -m1 -E '^(REFUSED|error):' || true)
  [ -n "$line" ] || line=$(printf '%s\n' "$1" | grep -m1 . || true)
  line=${line#REFUSED: }
  line=${line#error: }
  fm_pool_oneline "${line:-teardown --check refused without a reason}"
}

# Verdict for one slot, printed as one line by fm_pool_emit:
#   <slot> <kind> <task> <why> <command>
# kind is available, freeable or held. Run once per slot, possibly many at once.
fm_pool_slot_verdict() {  # <slot> <path> <status> <lease-holder> <processes>
  local slot=$1 path=$2 status=$3 holder=$4 procs=$5
  local task='' claim_home='' meta kind present verb finished out rc why
  [ "$status" != available ] || { fm_pool_emit "$slot" available - ""; return 0; }

  fm_treehouse_slot_owner_state "$path" ""
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    other) task=$FM_TREEHOUSE_SLOT_OWNER_ID; claim_home=$FM_TREEHOUSE_SLOT_OWNER_HOME ;;
    unsafe)
      fm_pool_emit "$slot" held - "the owner claim in the slot cannot be read; inspect $path"
      return 0
      ;;
  esac
  [ -n "$task" ] || task=$holder
  if [ -z "$task" ]; then
    fm_pool_emit "$slot" held - "no owner is recorded for this copy, so nothing says whose it is; inspect $path"
    return 0
  fi
  case "$task" in
    */* | .*)
      fm_pool_emit "$slot" held - "the recorded owner is not a task id; inspect $path"
      return 0
      ;;
  esac

  meta=$STATE/$task.meta
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    if [ -n "$claim_home" ] && [ "$claim_home" != "$FM_HOME" ] && [ -f "$claim_home/state/$task.meta" ]; then
      fm_pool_emit "$slot" held "$task" "the task belongs to the firstmate home $claim_home, so free it from there"
      return 0
    fi
    fm_pool_recordless_verdict "$slot" "$path" "$status" "$task" "$procs"
    return 0
  fi

  kind=$(fm_meta_get "$meta" kind)
  [ -n "$kind" ] || kind=ship
  verb=$(fm_pool_last_status_verb "$STATE/$task.status")
  present=0
  fm_pool_endpoint_present "$meta" && present=1
  finished=0
  if [ "$present" -eq 0 ]; then
    finished=1
  elif [ "$kind" = scout ] && [ "$verb" = "done" ]; then
    finished=1
  fi
  if [ "$finished" -eq 0 ]; then
    fm_pool_emit "$slot" held "$task" "task live ($kind, its endpoint is still there, latest status ${verb:-none})"
    return 0
  fi

  rc=0
  out=$(fm_run_timed "$FM_POOL_CHECK_TIMEOUT_SECS" env FM_HOME="$FM_HOME" "$FM_POOL_TEARDOWN_BIN" "$task" --check 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$kind" = scout ] && [ "$present" -eq 1 ]; then
      why="finished scout: its report exists and its task is done"
    elif [ "$kind" = scout ]; then
      why="scout: its report exists and its endpoint is gone"
    else
      why="its endpoint is gone and its work has landed"
    fi
    fm_pool_emit "$slot" freeable "$task" "$why" "bin/fm-teardown.sh $task"
  elif [ "$rc" -eq 124 ]; then
    fm_pool_emit "$slot" held "$task" "the landed-work check timed out after ${FM_POOL_CHECK_TIMEOUT_SECS}s"
  else
    fm_pool_emit "$slot" held "$task" "$(fm_pool_refusal_reason "$out")"
  fi
}

# The record-less rule (see the header). Prints the same line as the verdict.
fm_pool_recordless_verdict() {  # <slot> <path> <status> <task> <processes>
  local slot=$1 path=$2 status=$3 task=$4 procs=$5 dirty unpushed
  case "$status" in
    leased) ;;
    in-use)
      fm_pool_emit "$slot" held "$task" "the task has no record here and processes still run in the copy (${procs:-unknown})"
      return 0
      ;;
    *)
      fm_pool_emit "$slot" held "$task" "the task has no record here and treehouse reports the copy $status"
      return 0
      ;;
  esac
  if ! dirty=$(git -C "$path" status --porcelain --untracked-files=all 2>/dev/null) \
    || ! unpushed=$(git -C "$path" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null); then
    fm_pool_emit "$slot" held "$task" "the task has no record here and the copy cannot be inspected"
  elif [ -n "$dirty" ]; then
    fm_pool_emit "$slot" held "$task" "the task has no record here and the copy has uncommitted changes"
  elif [ -n "$unpushed" ]; then
    fm_pool_emit "$slot" held "$task" "the task has no record here and the copy has commits that are on no remote"
  else
    fm_pool_emit "$slot" freeable "$task" \
      "the task has no record here (torn down); the copy is clean and every commit is on a remote" \
      "treehouse return $(fm_pool_oneline "$path")"
  fi
}

# Every slot's verdict line, in no particular order. Checks run FM_POOL_JOBS at a
# time; each prints its line with one write, so lines never interleave.
fm_pool_verdicts() {  # <status-json>
  local json=$1 rows slot path status holder procs count=0
  rows=$(printf '%s\n' "$json" | jq -r --arg sep "$FM_POOL_SEP" '.[] | [.name, .path, .status,
    (.lease_holder // ""), ((.processes // []) | map(.name) | unique | join(","))] | join($sep)') || return 1
  [ -n "$rows" ] || return 0
  while IFS=$FM_POOL_SEP read -r slot path status holder procs; do
    ( fm_pool_slot_verdict "$slot" "$path" "$status" "$holder" "$procs" ) &
    count=$((count + 1))
    if [ "$count" -ge "$FM_POOL_JOBS" ]; then
      wait
      count=0
    fi
  done <<EOF
$rows
EOF
  wait
}
