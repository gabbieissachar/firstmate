#!/usr/bin/env bash
# Regression tests for bin/fm-spawn.sh's lease-first placement of a Claude ship or
# scout worker on Herdr.
#
# Herdr reopens a pane after a host restart in the folder the pane was created in,
# so the worker's tab has to open inside its worktree, which means the worktree is
# taken first, with a durable `treehouse get --lease`, before any tab exists. These
# tests drive the real spawn path with a stateful fake herdr and a fake treehouse
# and prove, through the calls each fake receives:
#   (a) the lease is taken before the tab, the tab opens in the leased worktree, no
#       `treehouse get` is typed into it, and the pool root is pinned to the home
#   (b) a spawn that fails before its record exists closes the tab and returns the
#       lease, only while that lease still names this task
#   (c) a pool at max_trees refuses with its own message and opens no tab
#   (d) a slot a running task still claims, and a slot holding uncommitted work,
#       refuse with no tab opened and leave the lease in place, because returning
#       it would stop or discard someone else's work
#   (e) a failed base refresh on a clean slot returns the lease
#   (f) a harness other than Claude opens its tab in the project and takes
#       Herdr's ordinary durable lease after it, from the same home-pinned pool
#   (g) the worker's per-task settings carry the SessionStart hook that reports its
#       own resume command to Herdr (bin/fm-claude-resume-report.sh), with the
#       home's permission mode, and config/herdr-resume-report=off withdraws it
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-spawn-herdr-lease-first)

# A stateful herdr: workspaces and tabs live in $FM_FAKE_HERDR_STATE, a tab keeps
# the folder it was created in (and reports it as its foreground folder, or as
# $FM_FAKE_HERDR_MOVED_CWD once a test says a typed command moved it), a closed pane
# answers pane_not_found, and the Nth `pane run` fails when FM_FAKE_HERDR_FAIL_RUN_AT
# names N, which is how a test ends the spawn right after the tab exists.
make_fake_herdr() { # <fakebin>
  cat > "$1/herdr" <<'SH'
#!/usr/bin/env bash
set -u
LOG="${FM_FAKE_HERDR_LOG:?}"
STATE="${FM_FAKE_HERDR_STATE:?}"
{
  printf 'HERDR'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$LOG"
jq_state() { jq "$@" "$STATE"; }
save() { local tmp="$STATE.tmp.$$"; cat > "$tmp" && mv "$tmp" "$STATE"; }
cmd=${1:-}; sub=${2:-}
ws=""; label=""; cwd=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --workspace) ws=${args[$((i + 1))]:-} ;;
    --label) label=${args[$((i + 1))]:-} ;;
    --cwd) cwd=${args[$((i + 1))]:-} ;;
  esac
done
case "$cmd $sub" in
  "status --json")
    printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
    ;;
  "terminal title")
    printf '{"result":{"reason":"no_foreground_client"}}\n'
    ;;
  "workspace list")
    jq_state '{result:{workspaces:.workspaces}}'
    ;;
  "workspace create")
    n=$(jq_state -r '.next'); wsid="w$n"; dn=$((n + 1))
    jq_state --arg wsid "$wsid" --arg wlabel "$label" --arg cwd "$cwd" \
      --arg tabid "$wsid:t$dn" --arg paneid "$wsid:p$dn" \
      '.workspaces += [{workspace_id:$wsid, label:$wlabel}]
       | .tabs += [{tab_id:$tabid, label:"1", workspace_id:$wsid, pane_id:$paneid, cwd:$cwd}]
       | .next = (.next + 2)' | save
    printf '{"result":{"workspace":{"workspace_id":"%s","label":"%s"},"tab":{"tab_id":"%s"},"root_pane":{"pane_id":"%s"}}}\n' \
      "$wsid" "$label" "$wsid:t$dn" "$wsid:p$dn"
    ;;
  "tab list")
    jq_state --arg w "$ws" '{result:{tabs:[.tabs[]|select(.workspace_id==$w)]}}'
    ;;
  "tab create")
    n=$(jq_state -r '.next'); tabid="$ws:t$n"; paneid="$ws:p$n"
    jq_state --arg w "$ws" --arg wlabel "$label" --arg tabid "$tabid" --arg paneid "$paneid" --arg cwd "$cwd" \
      '.tabs += [{tab_id:$tabid, label:$wlabel, workspace_id:$w, pane_id:$paneid, cwd:$cwd}]
       | .next = (.next + 1)' | save
    printf '{"result":{"tab":{"tab_id":"%s"},"root_pane":{"pane_id":"%s"}}}\n' "$tabid" "$paneid"
    ;;
  "pane list")
    jq_state '{result:{panes:[.tabs[]|{pane_id:.pane_id, tab_id:.tab_id, workspace_id:.workspace_id, cwd:.cwd, foreground_cwd:.cwd}]}}'
    ;;
  "pane get")
    pane=${3:-}
    row=$(jq_state -c --arg p "$pane" '[.tabs[]|select(.pane_id==$p)][0] // empty')
    if [ -z "$row" ]; then
      printf '{"error":{"code":"pane_not_found","message":"pane %s not found"}}\n' "$pane"
    else
      fg=$(printf '%s' "$row" | jq -r '.cwd')
      [ -z "${FM_FAKE_HERDR_MOVED_CWD:-}" ] || fg=$FM_FAKE_HERDR_MOVED_CWD
      printf '%s' "$row" | jq --arg fg "$fg" '{result:{pane:{pane_id:.pane_id, tab_id:.tab_id, workspace_id:.workspace_id, cwd:.cwd, foreground_cwd:$fg}}}'
    fi
    ;;
  "pane close")
    pane=${3:-}
    jq_state --arg p "$pane" '.tabs |= [.[]|select(.pane_id != $p)]' | save
    ;;
  "tab close")
    tab=${3:-}
    jq_state --arg t "$tab" '.tabs |= [.[]|select(.tab_id != $t)]' | save
    ;;
  "pane run")
    n=$(( $(cat "$STATE.runs" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$STATE.runs"
    printf '%s\n' "${4:-}" >> "$STATE.typed"
    [ "${FM_FAKE_HERDR_FAIL_RUN_AT:-0}" != "$n" ] || exit 1
    ;;
  "agent get")
    printf '{"error":{"code":"agent_not_found","message":"agent target not found"}}\n'
    ;;
  *) : ;;
esac
exit 0
SH
  chmod +x "$1/herdr"
}

# A treehouse whose `get --lease` answers with the case's pool slot (or a canned
# failure) and whose `return` only logs. Every call is logged with the pool root
# it was handed.
make_fake_treehouse() { # <fakebin>
  cat > "$1/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
{
  printf 'TREEHOUSE root=%s' "${TREEHOUSE_ROOT:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "${FM_FAKE_TREEHOUSE_LOG:?}"
case "${1:-}" in
  get)
    if [ -n "${FM_FAKE_TREEHOUSE_GET_ERR:-}" ]; then
      printf '%s\n' "$FM_FAKE_TREEHOUSE_GET_ERR" >&2
      exit 1
    fi
    printf '%s\n' "${FM_FAKE_POOL_PATH:?}"
    ;;
esac
exit 0
SH
  chmod +x "$1/treehouse"
}

# make_case <name> <id> [harness]: a home on the Herdr backend with the flat
# layout, a project whose clone has an origin, and a pool slot laid out the way
# fm_treehouse_pool_slot reads one (<pool>/<slot>/<repo> beside treehouse-state.json).
make_case() {
  local name=$1 id=$2 harness=${3:-claude} case_dir home project origin pool slot fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  project="$case_dir/project"
  origin="$case_dir/origin.git"
  pool="$case_dir/pool"
  slot="$pool/1/project"
  fakebin=$(fm_fakebin "$case_dir/fake")
  make_fake_herdr "$fakebin"
  make_fake_treehouse "$fakebin"
  fm_fake_exit0 "$fakebin" gh gh-axi

  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$pool/1"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  printf 'off\n' > "$home/config/herdr-presentation-spaces"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"

  git init --quiet -b main "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$project" "$origin"
  git -C "$project" remote add origin "file://$origin"
  git -C "$project" worktree add --quiet --detach "$slot"
  printf '{}\n' > "$pool/treehouse-state.json"
  : > "$case_dir/herdr.log"
  : > "$case_dir/treehouse.log"
  printf '{"next":1,"workspaces":[],"tabs":[]}\n' > "$case_dir/herdr-state.json"

  printf '%s\n' "$case_dir|$home|$project|$slot|$fakebin"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJECT_DIR SLOT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

# run_spawn <id> [fm-spawn args...]: the real spawn against the fakes. The Herdr
# backend is named explicitly; FM_FAKE_* values a test sets before the call reach
# the fakes through the environment.
run_spawn() {
  local id=$1
  shift
  FM_FAKE_HERDR_LOG="$CASE_DIR/herdr.log" FM_FAKE_HERDR_STATE="$CASE_DIR/herdr-state.json" \
    FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" FM_FAKE_POOL_PATH="$SLOT_DIR" \
    HERDR_SESSION=fm-lab-lease-first-test HERDR_PANE_ID='' \
    fm_test_run_spawn "$HOME_DIR" "$SLOT_DIR" "$FAKEBIN_DIR" \
    "$id" "$PROJECT_DIR" --mode local-only --yolo off --backend herdr "$@"
}

herdr_log() { cat "$CASE_DIR/herdr.log"; }
treehouse_log() { cat "$CASE_DIR/treehouse.log"; }
typed_log() { cat "$CASE_DIR/herdr-state.json.typed" 2>/dev/null || true; }

# The line number of the first log line holding <needle>, or 0.
first_line_with() { # <log-text> <needle>
  printf '%s\n' "$1" | grep -n -F -- "$2" | head -n 1 | cut -d: -f1
}

assert_no_tab_created() {
  assert_not_contains "$(herdr_log)" $'\x1f''tab'$'\x1f''create' "$1"
}

test_lease_is_taken_before_the_tab_and_the_tab_opens_in_the_worktree() {
  local rec id out status tlog hlog slot_real
  id='lease-first-order'
  rec=$(make_case order "$id")
  read_case "$rec"
  # The first typed command fails, which ends the spawn right after its tab exists.
  out=$(FM_FAKE_HERDR_FAIL_RUN_AT=1 run_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "the spawn should stop when its worktree entry command fails: $out"
  tlog=$(treehouse_log)
  hlog=$(herdr_log)
  slot_real=$(cd "$SLOT_DIR" && pwd -P)
  assert_contains "$tlog" $'get\x1f--lease\x1f--lease-holder\x1f'"$id" "the worktree was not leased durably for the task"
  assert_contains "$tlog" "root=$HOME_DIR/state"$'\x1f''get' "the lease did not pin the pool root to the home"
  assert_contains "$hlog" $'\x1f''tab'$'\x1f''create' "no task tab was created"
  assert_contains "$hlog" $'\x1f''--cwd'$'\x1f'"$SLOT_DIR"$'\x1f' "the task tab did not open in the leased worktree"
  assert_not_contains "$(typed_log)" 'treehouse get' "a treehouse get was typed into a tab that already sits in its worktree"
  assert_contains "$(typed_log)" "cd -- " "the spawn did not re-assert the recorded worktree in the new tab"
  [ "$slot_real" = "$(cd "$SLOT_DIR" && pwd -P)" ] || fail "fixture slot moved"
  pass "lease-first: the worktree is leased for the task before any tab, the tab opens inside it, and no treehouse get is typed"
}

test_a_spawn_that_fails_before_its_record_returns_the_lease() {
  local rec id out status tlog hlog
  id='lease-first-return'
  rec=$(make_case return "$id")
  read_case "$rec"
  out=$(FM_FAKE_HERDR_FAIL_RUN_AT=1 run_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "the spawn should fail: $out"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a failed spawn left a task record"
  tlog=$(treehouse_log)
  hlog=$(herdr_log)
  assert_contains "$tlog" $'return\x1f--force\x1f--if-lease-holder\x1f'"$id"$'\x1f'"$SLOT_DIR" "the failed spawn did not return its lease, pinned to its own holder"
  assert_contains "$hlog" $'\x1f''pane'$'\x1f''close' "the failed spawn left its tab open inside the slot it returned"
  if [ "$(first_line_with "$hlog" $'\x1f''pane'$'\x1f''close')" -gt 0 ]; then
    [ "$(first_line_with "$tlog" $'return\x1f')" -gt 0 ] || fail "no return was logged"
  fi
  [ ! -e "$SLOT_DIR/.claude/settings.local.json" ] || fail "the returned slot kept the settings file this spawn wrote"
  pass "lease-first: a spawn that fails before its record closes its tab and returns the lease it took"
}

test_pool_full_refuses_with_its_own_message_and_opens_no_tab() {
  local rec id out status
  id='lease-first-pool-full'
  rec=$(make_case poolfull "$id")
  read_case "$rec"
  out=$(FM_FAKE_TREEHOUSE_GET_ERR='Error: all 3 worktrees are in use (max_trees = 3); return one first' run_spawn "$id")
  status=$?
  [ "$status" -eq 1 ] || fail "a full pool should refuse with exit 1, got $status: $out"
  assert_contains "$out" "the worker pool for project project is full (3 of 3 slots in use)" "the refusal did not name the full pool"
  assert_contains "$out" "no window was opened for it" "the refusal pointed at a window that does not exist"
  assert_not_contains "$out" "unbound variable" "the refusal tripped over an unset window variable"
  assert_no_tab_created "a full pool must not open a tab"
  assert_not_contains "$(treehouse_log)" $'return\x1f' "a full pool has nothing to return"
  pass "lease-first: a full pool refuses with its own message and opens no tab"
}

test_a_slot_a_running_task_claims_keeps_its_lease_and_opens_no_tab() {
  local rec id out status other_pane
  id='lease-first-claimed'
  rec=$(make_case claimed "$id")
  read_case "$rec"
  # Another task claims the slot and its endpoint is alive in the same fake herdr.
  other_pane='w9:p9'
  jq --arg p "$other_pane" '.workspaces += [{workspace_id:"w9",label:"x"}] | .tabs += [{tab_id:"w9:t9",label:"fm-other-task",workspace_id:"w9",pane_id:$p,cwd:"/"}] | .next = 20' \
    "$CASE_DIR/herdr-state.json" > "$CASE_DIR/herdr-state.json.new" && mv "$CASE_DIR/herdr-state.json.new" "$CASE_DIR/herdr-state.json"
  fm_write_meta "$HOME_DIR/state/other-task.meta" "window=fm-other-task" "backend=herdr" \
    "herdr_session=fm-lab-lease-first-test" "herdr_workspace_id=w9" "herdr_tab_id=w9:t9" "herdr_pane_id=$other_pane" \
    "worktree=$SLOT_DIR" "project=$PROJECT_DIR" "harness=claude" "kind=ship"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    FM_HOME="$HOME_DIR" fm_treehouse_slot_owner_claim "$SLOT_DIR" other-task "$HOME_DIR"
  ) || fail "could not plant the slot claim"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 1 ] || fail "a claimed slot should refuse with exit 1, got $status: $out"
  assert_contains "$out" "still claimed by running task other-task" "the refusal did not name the claiming task"
  assert_contains "$out" "stays leased" "the refusal did not say the lease stays"
  assert_no_tab_created "a claimed slot must not open a tab"
  assert_not_contains "$(treehouse_log)" $'return\x1f' "returning the lease would stop the running worker"
  pass "lease-first: a slot a running task claims keeps its lease, opens no tab, and is never returned"
}

test_a_slot_with_uncommitted_work_keeps_its_lease_and_opens_no_tab() {
  local rec id out status
  id='lease-first-dirty'
  rec=$(make_case dirty "$id")
  read_case "$rec"
  printf 'unsaved work\n' > "$SLOT_DIR/README.md"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 1 ] || fail "a dirty slot should refuse with exit 1, got $status: $out"
  assert_contains "$out" "is not clean; refusing to discard uncommitted work" "the refusal did not say the slot is dirty"
  assert_contains "$out" "stays leased to $id" "the refusal did not say the lease stays"
  assert_no_tab_created "a dirty slot must not open a tab"
  assert_not_contains "$(treehouse_log)" $'return\x1f' "returning the lease would discard the slot's changes"
  [ "$(cat "$SLOT_DIR/README.md")" = 'unsaved work' ] || fail "the spawn touched the slot's uncommitted work"
  pass "lease-first: a slot holding uncommitted work keeps its lease, opens no tab, and keeps its changes"
}

test_a_failed_base_refresh_on_a_clean_slot_returns_the_lease() {
  local rec id out status
  id='lease-first-refresh'
  rec=$(make_case refresh "$id")
  read_case "$rec"
  git -C "$SLOT_DIR" remote set-url origin "file://$CASE_DIR/no-such-origin.git"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 1 ] || fail "an unreachable origin should refuse with exit 1, got $status: $out"
  assert_contains "$out" "could not fetch origin" "the refusal did not name the failed refresh"
  assert_no_tab_created "a failed refresh must not open a tab"
  assert_contains "$(treehouse_log)" $'return\x1f--force\x1f--if-lease-holder\x1f'"$id" "a clean slot whose refresh failed was not handed back"
  pass "lease-first: a failed base refresh on a clean slot returns the lease and opens no tab"
}

test_other_harnesses_lease_after_a_project_rooted_tab() {
  local rec id out status
  id='lease-first-codex'
  rec=$(make_case codex "$id" codex)
  read_case "$rec"
  # Another harness opens its tab in the project and only then takes Herdr's
  # ordinary durable lease; the first typed command (the cd into the leased
  # copy) then fails, which ends the spawn right after the lease.
  out=$(FM_FAKE_HERDR_FAIL_RUN_AT=1 run_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "the spawn should stop at the failing first typed command: $out"
  assert_contains "$(treehouse_log)" "root=$HOME_DIR/state"$'\x1f''get'$'\x1f''--lease'$'\x1f''--lease-holder'$'\x1f'"$id" \
    "a Codex worker did not take the durable lease from this home's own pool"
  assert_not_contains "$(typed_log)" "treehouse get" "a treehouse get was typed into a Codex worker's tab"
  assert_contains "$(herdr_log)" $'--cwd\x1f'"$PROJECT_DIR"$'\x1f' "a Codex worker's tab should still open in the project"
  pass "lease-first: a harness other than Claude opens its tab in the project, then takes the durable lease from this home's pool"
}

# The settings file the successful spawn left in the leased worktree.
settings_hooks() { # <jq-filter>
  jq -r "$1" "$SLOT_DIR/.claude/settings.local.json"
}

test_the_worker_reports_its_own_resume_command_to_herdr() {
  local rec id out status hook
  id='lease-first-hook'
  rec=$(make_case hook "$id")
  read_case "$rec"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 0 ] || fail "the spawn should succeed: $out"
  hook=$(settings_hooks '.hooks.SessionStart[0].hooks[0].command')
  assert_contains "$hook" "fm-claude-resume-report.sh" "the settings must carry the resume report hook"
  assert_contains "$hook" " report '$HOME_DIR/state' '$id' bypass" "the hook must name the home's state, the task and the permission mode"
  [ "$(settings_hooks '.hooks.SessionStart[0].hooks[0].async')" = true ] || fail "the report must run asynchronously, so it never delays the worker"
  [ "$(settings_hooks '.hooks.SessionStart | length')" = 1 ] || fail "exactly one SessionStart entry expected"
  pass "resume report: a Herdr Claude worker's settings carry the SessionStart hook with its permission mode"
}

test_an_auto_mode_home_reports_auto_and_the_hook_can_be_withdrawn() {
  local rec id out status hook
  id='lease-first-hook-auto'
  rec=$(make_case hookauto "$id")
  read_case "$rec"
  printf 'auto\n' > "$HOME_DIR/config/claude-permission-mode"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 0 ] || fail "the spawn should succeed: $out"
  hook=$(settings_hooks '.hooks.SessionStart[0].hooks[0].command')
  assert_contains "$hook" "' auto" "an auto-mode home must report the auto mode"
  id='lease-first-hook-off'
  rec=$(make_case hookoff "$id")
  read_case "$rec"
  printf 'off\n' > "$HOME_DIR/config/herdr-resume-report"
  out=$(run_spawn "$id")
  status=$?
  [ "$status" -eq 0 ] || fail "the spawn should succeed with the report withdrawn: $out"
  [ "$(settings_hooks '.hooks.SessionStart // "none"')" = none ] || fail "config/herdr-resume-report=off must leave no SessionStart hook"
  [ "$(settings_hooks '.hooks.Stop | length')" -ge 1 ] || fail "withdrawing the report must not touch the worker's other hooks"
  pass "resume report: an auto-mode home reports auto, and config/herdr-resume-report=off withdraws the hook"
}

test_lease_is_taken_before_the_tab_and_the_tab_opens_in_the_worktree
test_a_spawn_that_fails_before_its_record_returns_the_lease
test_pool_full_refuses_with_its_own_message_and_opens_no_tab
test_a_slot_a_running_task_claims_keeps_its_lease_and_opens_no_tab
test_a_slot_with_uncommitted_work_keeps_its_lease_and_opens_no_tab
test_a_failed_base_refresh_on_a_clean_slot_returns_the_lease
test_other_harnesses_lease_after_a_project_rooted_tab
test_the_worker_reports_its_own_resume_command_to_herdr
test_an_auto_mode_home_reports_auto_and_the_hook_can_be_withdrawn

echo "# all fm-spawn-herdr-lease-first tests passed"
