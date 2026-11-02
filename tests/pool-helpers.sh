# shellcheck shell=bash
# tests/pool-helpers.sh - fixtures for the worker-slot pool suites
# (tests/fm-pool.test.sh, tests/fm-spawn-pool-full.test.sh): a home with a real
# project clone and a real pool directory of real git worktrees, an owner claim
# per slot, task records, and fakes for treehouse (answers `status --json` from a
# file and logs every call), tmux (lists the windows a case names and answers
# capture-pane from a file) and gh. Source tests/lib.sh first; set TMP_ROOT before
# calling make_home.

US=$'\037'

# Build a home with one project clone, an origin and an empty pool directory.
# Sets H (the home), POOLDIR and PROJ. Optional <max-trees> goes in treehouse.toml.
make_home() {  # <name> [max-trees]
  local name=$1 max=${2:-} fakebin
  H=$TMP_ROOT/$name
  mkdir -p "$H/state" "$H/data" "$H/config" "$H/projects" "$H/home"
  fm_git_init_commit "$H/seed"
  fm_git_add_origin "$H/seed" "$H/origin.git"
  git clone -q "file://$H/origin.git" "$H/projects/proj"
  PROJ=$H/projects/proj
  POOLDIR=$H/state/.treehouse/proj-test
  mkdir -p "$POOLDIR"
  printf '{}\n' > "$POOLDIR/treehouse-state.json"
  [ -z "$max" ] || printf 'max_trees = %s\n' "$max" > "$PROJ/treehouse.toml"
  : > "$H/slots.txt"
  : > "$H/tmux-windows"

  fakebin=$(fm_fakebin "$H")
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_TH_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_TH_LOG"
case "$*" in
  "status --json") cat "${FM_FAKE_TH_STATUS:?}"; exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) cat "${FM_FAKE_TMUX_WINDOWS:-/dev/null}"; exit 0 ;;
  capture-pane) cat "${FM_FAKE_SCREEN:-/dev/null}"; exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "error: pull request not found" >&2
exit 1
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []"; exit 0 ;;
esac
echo "error: pull request not found" >&2
exit 1
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux" "$fakebin/gh" "$fakebin/gh-axi"
}

# Add one slot: a real worktree of the project at <pool>/<slot>/proj, an owner
# claim naming <task> when given, and a row in the fake `treehouse status`.
add_slot() {  # <slot> <task|-> <status> [holder] [processes]
  local slot=$1 task=$2 status=$3 holder=${4:-} procs=${5:-} wt
  wt=$POOLDIR/$slot/proj
  git -C "$PROJ" worktree add -q --detach "$wt" origin/main
  if [ "$task" != - ]; then
    git -C "$wt" checkout -q -b "fm/$task"
    printf 'task=%s\nhome=%s\n' "$task" "$H" > "$POOLDIR/$slot/.fm-slot-owner"
  fi
  printf '%s%s%s%s%s%s%s%s%s\n' "$slot" "$US" "$wt" "$US" "$status" "$US" "$holder" "$US" "$procs" >> "$H/slots.txt"
}

# Write the fake `treehouse status --json` from the slots added so far.
write_status() {
  jq -R -s --arg sep "$US" 'split("\n") | map(select(length > 0) | split($sep) | {
      name: .[0], path: .[1], status: .[2], branch: "", detached: true, flavor: "git",
      lease_id: "", lease_holder: .[3], leased_at: null,
      processes: (if .[4] == "" then [] else [{pid: 1, name: .[4]}] end)})' \
    "$H/slots.txt" > "$H/th-status.json"
}

# A task record in this home, as bin/fm-spawn.sh writes it.
write_task() {  # <task> <kind> <slot> [mode]
  local task=$1 kind=$2 slot=$3 mode=${4:-no-mistakes}
  fm_write_meta "$H/state/$task.meta" \
    "window=firstmate:fm-$task" \
    "endpoint_task_id=$task" \
    "worktree=$POOLDIR/$slot/proj" \
    "project=$PROJ" \
    "kind=$kind" \
    "mode=$mode" \
    "spawn_gen=pool-test-$task"
}

endpoint_there() {  # <task>
  printf 'fm-%s\n' "$1" >> "$H/tmux-windows"
}

status_line() {  # <task> <verb>
  printf '%s [at=1]: test\n' "$2" > "$H/state/$1.status"
}

write_report() {  # <task>
  mkdir -p "$H/data/$1"
  printf 'Scout report.\n' > "$H/data/$1/report.md"
  printf 'decisions_reviewed=1\n' >> "$H/state/$1.meta"
}

land_branch() {  # <slot> <task>: a commit on the task branch, pushed to origin
  git -C "$POOLDIR/$1/proj" commit -q --allow-empty -m "work for $2"
  git -C "$POOLDIR/$1/proj" push -q origin "fm/$2"
}

local_commit() {  # <slot> <task>: a commit with real content that is on no remote
  printf 'unpushed work for %s\n' "$2" > "$POOLDIR/$1/proj/work-$2.txt"
  git -C "$POOLDIR/$1/proj" add -- "work-$2.txt"
  git -C "$POOLDIR/$1/proj" commit -q -m "unpushed work for $2"
}
