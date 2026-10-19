#!/usr/bin/env bash
# shellcheck disable=SC2016 # Snippets are eval-ed inside run_snippet's child shell, so their $ expansions are deliberate.
# tests/fm-secondmate-leader-identity.test.sh - identity-aware herdr placement
# for persistent secondmates, owned by bin/fm-leader-label-lib.sh and consumed
# by the liveness probe (bin/fm-secondmate-liveness-lib.sh), the watcher and
# session-start sweep, the --secondmate spawn path, and fm-send's label aliases.
#
# Every herdr interaction goes through a stub: fm_backend_herdr_cli answers from
# fixture files and logs each call, and fm_backend_herdr_pane_agent_state reads a
# fixture table. Nothing here touches a real herdr server, and no fixture
# creates, renames, moves, or closes a real pane.
#
# The scenarios under test:
#   - a stale record plus a live labelled pane is adopted, nothing spawns, and a
#     second probe is a no-op;
#   - a stale record plus a live pane found only by its cwd is adopted;
#   - two live matches park with no adoption, relaunch, or kill;
#   - a single idle labelled pane is relaunched into in place, without a kill;
#   - no match creates a pane in leader-space, labelled with the leader label;
#   - an unreadable inventory leaves the endpoint alone, while a stopped server
#     keeps the ordinary relaunch;
#   - adoption appends an `adopted` ledger row, never an `attempt`;
#   - the label rule: record field, registered fallback, ambiguity, and big-boss;
#   - fm-send resolves each leader label to the same record its task id does.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-leader-identity)

# new_world <name>: a scratch firstmate home with state/, a secondmate home
# directory for the cwd match, and the fixture files the herdr stub reads.
new_world() {
  local name=$1 w
  w="$TMP_ROOT/$name"
  mkdir -p "$w/home/state" "$w/home/config" "$w/mate"
  printf 'running\n' > "$w/server-state"
  : > "$w/states"
  : > "$w/calls.log"
  printf '%s\n' '{"result":{"panes":[]}}' > "$w/panes.json"
  printf '%s\n' '{"result":{"workspaces":[]}}' > "$w/workspaces.json"
  printf '%s\n' "$w"
}

# write_stub <world>: the herdr stub, sourced into every snippet after the real
# libraries. It logs each CLI call and answers only the subcommands these
# fixtures use; anything else fails, so an unexpected herdr call is visible.
write_stub() {
  cat > "$1/stub.sh" <<'SH'
fm_backend_herdr_cli() {
  local session=$1
  shift
  printf '%s\n' "cli $session $*" >> "$W/calls.log"
  case "$*" in
    'pane list') [ ! -e "$W/panes-fail" ] || return 1; cat "$W/panes.json" ;;
    'workspace list') cat "$W/workspaces.json" ;;
    'workspace create'*) printf '%s\n' '{"result":{"workspace":{"workspace_id":"wLS"},"tab":{"tab_id":"wLS:t1"}}}' ;;
    'tab list'*) printf '%s\n' '{"result":{"tabs":[]}}' ;;
    'tab create'*) printf '%s\n' '{"result":{"tab":{"tab_id":"wLS:t9"},"root_pane":{"pane_id":"wLS:p9"}}}' ;;
    'pane rename'* | 'tab rename'*) printf '%s\n' '{"result":{}}' ;;
    *) return 1 ;;
  esac
}
fm_backend_herdr_pane_agent_state() {
  local found
  found=$(awk -v p="$2" '$1 == p { print $2; exit }' "$W/states")
  printf '%s' "${found:-unknown}"
}
fm_backend_herdr_server_running_state() { cat "$W/server-state"; }
fm_backend_herdr_version_check() { return 0; }
fm_backend_herdr_server_ensure() { return 0; }
fm_backend_kill() { printf '%s\n' "kill $*" >> "$W/calls.log"; }
SH
}

# run_snippet <world> <snippet> -> combined stdout and stderr. The real liveness
# library and the herdr adapter load first, so the stub replaces only the calls
# that would reach herdr.
run_snippet() {
  local w=$1 snippet=$2
  W="$w" SNIP="$snippet" FM_HOME="$w/home" STATE="$w/home/state" ROOT="$ROOT" bash -c '
    set -u
    . "$ROOT/bin/fm-secondmate-liveness-lib.sh"
    fm_backend_source herdr
    . "$W/stub.sh"
    eval "$SNIP"
  ' 2>&1
}

# write_meta <world> <task-id> <window> <pane> [extra-line...]: a registered
# secondmate record whose herdr endpoint is the given session:pane.
write_meta() {
  local w=$1 id=$2 window=$3 pane=$4
  shift 4
  {
    printf 'window=%s\n' "$window"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$w/mate"
    printf 'kind=secondmate\n'
    printf 'harness=claude\n'
    printf 'home=%s\n' "$w/mate"
    printf 'backend=herdr\n'
    printf 'herdr_session=fmtest\n'
    printf 'herdr_workspace_id=wBK\n'
    printf 'herdr_tab_id=wBK:t9\n'
    printf 'herdr_pane_id=%s\n' "$pane"
    local line
    for line in "$@"; do printf '%s\n' "$line"; done
  } > "$w/home/state/$id.meta"
}

# add_pane <world> <pane|tab|workspace|cwd|label>: appends one pane to the
# fixture inventory in the shape `herdr pane list` returns it.
add_pane() {
  local w=$1 spec=$2 pane tab ws cwd label row
  IFS='|' read -r pane tab ws cwd label <<EOF
$spec
EOF
  row=$(jq -n --arg pane "$pane" --arg tab "$tab" --arg ws "$ws" --arg cwd "$cwd" --arg label "$label" \
    '{pane_id: $pane, tab_id: $tab, workspace_id: $ws, cwd: $cwd, label: $label}')
  jq --argjson row "$row" '.result.panes += [$row]' "$w/panes.json" > "$w/panes.json.tmp" &&
    mv "$w/panes.json.tmp" "$w/panes.json"
}

# set_state <world> <pane> <state>: the agent state the stub reports for a pane.
set_state() {
  awk -v p="$2" '$1 != p' "$1/states" > "$1/states.tmp" && mv "$1/states.tmp" "$1/states"
  printf '%s %s\n' "$2" "$3" >> "$1/states"
}

# assert_line <output> <line> <message>: the snippet printed exactly this line.
assert_line() {
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3 (missing line: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
  esac
}

# assert_no_call <world> <pattern> <message>: the herdr stub was never asked for it.
assert_no_call() {
  if grep -q -- "$2" "$1/calls.log"; then
    fail "$3 (unexpected herdr call matching '$2')"$'\n'"--- calls ---"$'\n'"$(cat "$1/calls.log")"
  fi
}

# --- adoption ---------------------------------------------------------------

test_stale_record_with_labelled_live_pane_adopts_without_spawn() {
  local w out before after
  w=$(new_world adopt-labelled)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  set_state "$w" wBK:p2 live
  before=$(cat "$w/home/state/secondmate-nip.meta")

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s verdict=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_IDENT_VERDICT"
    fm_secondmate_liveness_adopt "$STATE/secondmate-nip.meta" secondmate-nip
    printf "adopt=%s where=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_WHERE"
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "reprobe=%s\n" "$FM_SM_LIVE_STATUS"
  ')
  assert_line "$out" "probe=adoptable verdict=adopt" "a stale record with one live labelled pane should be adoptable"
  assert_line "$out" "adopt=adopted where=fmtest:wBK:p2" "adoption should repoint the record at the live pane"
  assert_line "$out" "reprobe=alive" "a probe right after adoption must read the adopted pane as alive, a no-op"
  assert_no_call "$w" 'workspace create' "adoption must not create a workspace"
  assert_no_call "$w" 'tab create' "adoption must not spawn a tab"
  assert_no_call "$w" 'pane rename' "adoption must not relabel the pane it adopted"
  after=$(cat "$w/home/state/secondmate-nip.meta")
  [ "$after" != "$before" ] || fail "adoption should rewrite the endpoint fields of the record"
  assert_line "$after" "window=fmtest:wBK:p2" "the record's window should name the adopted pane"
  assert_line "$after" "herdr_pane_id=wBK:p2" "the record's herdr pane should name the adopted pane"
  assert_line "$after" "herdr_tab_id=wBK:t2" "the record's herdr tab should name the adopted pane's tab"
  assert_line "$after" "harness=claude" "adoption must keep every other record field"
  assert_line "$after" "kind=secondmate" "adoption must keep the record's kind"
  pass "adoption: a stale record plus a live labelled pane is adopted, nothing spawns, and a second probe is a no-op"
}

test_adoption_is_not_a_relaunch_attempt() {
  local w out
  w=$(new_world adopt-ledger)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  set_state "$w" wBK:p2 live

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    fm_secondmate_liveness_adopt "$STATE/secondmate-nip.meta" secondmate-nip
    printf "bound-count=%s\n" "$(fm_secondmate_liveness_recent_attempts secondmate-nip 3600)"
  ')
  assert_line "$out" "bound-count=0" "an adoption must not count toward the relaunch attempt bound"
  assert_grep 'adopted' "$w/home/state/.secondmate-relaunch-secondmate-nip" \
    "adoption should append an adopted row to the attempt ledger"
  assert_no_grep_ledger_attempt "$w/home/state/.secondmate-relaunch-secondmate-nip"
  pass "adoption: appends an adopted row and never an attempt row"
}

assert_no_grep_ledger_attempt() {
  if awk -F '\t' '$2 == "attempt" { found=1 } END { exit !found }' "$1"; then
    fail "an adoption must not write an attempt row to $1"
  fi
}

test_stale_record_with_cwd_only_live_pane_adopts() {
  local w out
  w=$(new_world adopt-cwd)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p3|wBK:t3|wBK|$w/mate|"
  set_state "$w" wBK:p3 live

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s verdict=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_IDENT_VERDICT"
    fm_secondmate_liveness_adopt "$STATE/secondmate-nip.meta" secondmate-nip
    printf "adopt=%s where=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_WHERE"
  ')
  assert_line "$out" "probe=adoptable verdict=adopt" "a live pane whose cwd is the mate's home should be adoptable with no label"
  assert_line "$out" "adopt=adopted where=fmtest:wBK:p3" "the cwd-matched pane should be the adoption target"
  assert_line "$(cat "$w/home/state/secondmate-nip.meta")" "herdr_pane_id=wBK:p3" "the record should point at the cwd-matched pane"
  pass "adoption: a live pane found only by its home cwd is adopted"
}

# --- conflict ---------------------------------------------------------------

test_two_live_matches_park_and_act_on_none() {
  local w out before
  w=$(new_world two-live)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  add_pane "$w" "wBK:p3|wBK:t3|wBK|$w/mate|"
  set_state "$w" wBK:p2 live
  set_state "$w" wBK:p3 live
  before=$(cat "$w/home/state/secondmate-nip.meta")

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s\n" "$FM_SM_LIVE_STATUS"
    printf "matches=%s\n" "$FM_SM_IDENT_MATCHES"
  ')
  assert_line "$out" "probe=conflict" "two live matches should park the mate, not relaunch or adopt"
  assert_line "$out" "wBK:p2(label=leader-nip" "the park should name the labelled match"
  assert_line "$out" "wBK:p3(label=none" "the park should name the cwd-only match"
  [ "$(cat "$w/home/state/secondmate-nip.meta")" = "$before" ] || fail "a parked conflict must not rewrite the record"
  assert_no_call "$w" 'kill' "a parked conflict must not kill any pane"
  assert_no_call "$w" 'pane rename' "a parked conflict must not relabel any pane"
  [ ! -e "$w/home/state/.secondmate-relaunch-secondmate-nip" ] || fail "a parked conflict must not write a ledger row"
  pass "identity conflict: two live matches park, naming both, with no adoption, relaunch, or kill"
}

# --- reuse ------------------------------------------------------------------

test_dead_labelled_pane_relaunches_in_place_without_kill() {
  local w out
  w=$(new_world reuse-labelled)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  set_state "$w" wBK:p2 no-agent

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s verdict=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_IDENT_VERDICT" "$FM_SM_LIVE_KILL"
    printf "target=%s:%s\n" "$FM_SM_IDENT_SESSION" "$FM_SM_IDENT_PANE"
  ')
  assert_line "$out" "probe=relaunchable verdict=reuse kill=0" "an idle labelled pane should be relaunched into, with no kill"
  assert_line "$out" "target=fmtest:wBK:p2" "the relaunch should reuse the labelled pane"
  assert_no_call "$w" 'kill' "reusing an idle pane must not kill the recorded husk"
  pass "reuse: a single idle labelled pane is relaunched into in place, without a kill"
}

# --- placement --------------------------------------------------------------

test_no_match_relaunches_as_today_and_placement_labels_the_new_pane() {
  local w out
  w=$(new_world no-match)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 no-agent

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s verdict=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_IDENT_VERDICT" "$FM_SM_LIVE_KILL"
    container=$(fm_backend_herdr_leader_space_container_ensure "$FM_HOME/../mate" fmtest)
    printf "container=%s\n" "$container"
    ids=$(fm_backend_herdr_create_task "$(printf "%s" "$container" | cut -f1)" leader-nip "$FM_HOME/../mate" "")
    read -r tab pane <<< "$ids"
    fm_secondmate_identity_label fmtest "$pane" "$tab" leader-nip && printf "labelled=%s/%s\n" "$pane" "$tab"
  ')
  assert_line "$out" "probe=relaunchable verdict=none kill=1" "with no match, a confirmed-dead husk should keep the ordinary kill-and-relaunch"
  assert_line "$out" $'container=fmtest:wLS\t' "the shared container should be the leader-space workspace"
  assert_line "$out" "labelled=wLS:p9/wLS:t9" "the new pane and its tab should be labelled"
  assert_grep "workspace create --cwd" "$w/calls.log" "the leader-space workspace should be created when missing"
  assert_grep "--label leader-space" "$w/calls.log" "the created workspace should carry the leader-space label"
  assert_grep "tab create --workspace wLS --cwd" "$w/calls.log" "the new tab should be created in leader-space"
  assert_grep "--label leader-nip" "$w/calls.log" "the new tab should carry the leader label"
  assert_grep "pane rename wLS:p9 leader-nip" "$w/calls.log" "the new pane should carry the leader label"
  assert_grep "tab rename wLS:t9 leader-nip" "$w/calls.log" "the new tab should carry the leader label"
  pass "no match: relaunch as today, and the new pane lands in leader-space with the leader label"
}

test_existing_leader_space_workspace_is_reused_not_recreated() {
  local w out
  w=$(new_world reuse-space)
  write_stub "$w"
  printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"wBK","label":"leader-space"}]}}' > "$w/workspaces.json"

  out=$(run_snippet "$w" '
    container=$(fm_backend_herdr_leader_space_container_ensure "$FM_HOME/../mate" fmtest)
    printf "container=%s\n" "$container"
  ')
  assert_line "$out" $'container=fmtest:wBK\t' "an existing leader-space workspace should be the container"
  assert_no_call "$w" 'workspace create' "an existing leader-space workspace must not be recreated"
  pass "placement: an existing leader-space workspace is reused"
}

test_two_leader_space_workspaces_refuse() {
  local w out
  w=$(new_world two-spaces)
  write_stub "$w"
  printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"wA","label":"leader-space"},{"workspace_id":"wB","label":"leader-space"}]}}' > "$w/workspaces.json"

  out=$(run_snippet "$w" '
    fm_backend_herdr_leader_space_container_ensure "$FM_HOME/../mate" fmtest && echo UNEXPECTED-OK
  ')
  assert_contains "$out" "2 herdr workspaces in session 'fmtest' are labeled 'leader-space'" \
    "two leader-space workspaces should refuse and name the count"
  assert_no_call "$w" 'tab create' "a refused placement must not create a tab"
  pass "placement: two leader-space workspaces refuse rather than guess"
}

# --- unreadable inventory and a stopped server ------------------------------

test_unreadable_inventory_leaves_endpoint_alone() {
  local w out
  w=$(new_world unreadable)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  : > "$w/panes-fail"

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s\n" "$FM_SM_LIVE_STATUS"
  ')
  assert_line "$out" "probe=skipped" "an unreadable pane inventory must not authorize a relaunch"
  assert_contains "$(cat "$w/home/state/secondmate-nip.meta")" "window=fmtest:wBK:p9" "an unreadable inventory must leave the record alone"
  pass "identity: an unreadable pane inventory leaves the dead endpoint alone"
}

test_stopped_server_keeps_the_ordinary_relaunch() {
  local w out
  w=$(new_world stopped)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  : > "$w/panes-fail"
  printf 'stopped\n' > "$w/server-state"

  out=$(run_snippet "$w" '
    fm_secondmate_liveness_probe "$STATE/secondmate-nip.meta" secondmate-nip poll
    printf "probe=%s verdict=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_IDENT_VERDICT" "$FM_SM_LIVE_KILL"
  ')
  assert_line "$out" "probe=relaunchable verdict=none kill=0" \
    "a positively stopped server runs no agent, so the ordinary relaunch must still proceed; the endpoint is missing, so nothing is killed"
  pass "identity: a stopped server runs no agent, so the ordinary relaunch proceeds"
}

# --- label rule -------------------------------------------------------------

test_label_rule_fallback_field_and_ambiguity() {
  local w out
  w=$(new_world label-rule)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  write_meta "$w" secondmate-fleet-watch "fmtest:wBK:p8" wBK:p8 "leader_label=leader-fleet-watch"
  write_meta "$w" secondmate-extra "fmtest:wBK:p7" wBK:p7 "leader_label=leader-nip"

  out=$(run_snippet "$w" '
    printf "fallback=%s\n" "$(fm_leader_label_of_meta "$STATE/secondmate-nip.meta")"
    printf "field=%s\n" "$(fm_leader_label_of_meta "$STATE/secondmate-fleet-watch.meta")"
    printf "matches=%s\n" "$(fm_leader_label_matches leader-nip "$STATE" | sort | tr "\n" " ")"
    fm_leader_label_task_id leader-nip "$STATE" && echo "UNEXPECTED-UNIQUE" || echo "ambiguous-refused"
    printf "unique=%s\n" "$(fm_leader_label_task_id leader-fleet-watch "$STATE")"
    printf "primary-alias=%s\n" "$(fm_leader_label_is_alias big-boss && echo yes)"
    printf "plain-id-alias=%s\n" "$(fm_leader_label_is_alias secondmate-nip && echo yes || echo no)"
  ')
  assert_line "$out" "fallback=leader-nip" "a record without leader_label= should fall back to its registered label"
  assert_line "$out" "field=leader-fleet-watch" "a record's leader_label= field should name its label"
  assert_line "$out" "matches=secondmate-extra secondmate-nip " "two records carrying one label should both match"
  assert_line "$out" "ambiguous-refused" "an ambiguous label should not resolve to a single task id"
  assert_line "$out" "unique=secondmate-fleet-watch" "a unique label should resolve to its task id"
  assert_line "$out" "primary-alias=yes" "big-boss should be an alias"
  assert_line "$out" "plain-id-alias=no" "a task id should not be treated as a label alias"
  pass "label rule: record field wins, registered fallback applies, and an ambiguous label refuses"
}

# --- fm-send label aliases --------------------------------------------------

# run_send <world> <target> -> the real fm-send's `error:` lines and exit code.
# The guard's supervision banners share its stream and are not part of the
# resolution result, so only the refusal lines are compared.
run_send() {
  local w=$1 target=$2 rc=0 outfile
  outfile="$w/send-$target.out"
  FM_HOME="$w/home" "$ROOT/bin/fm-send.sh" "$target" "hello" > "$outfile" 2>&1 || rc=$?
  grep '^error:' "$outfile" || true
  printf 'rc=%s\n' "$rc"
}

test_send_label_alias_resolves_to_the_task_id_record() {
  local w exact alias
  w=$(new_world send-alias)
  write_stub "$w"
  # A record with no backend target: both the exact id and the alias fail at the
  # same point, so their refusal text must match word for word.
  printf 'kind=secondmate\nharness=claude\nhome=%s\n' "$w/mate" > "$w/home/state/secondmate-nip.meta"

  exact=$(run_send "$w" secondmate-nip)
  alias=$(run_send "$w" leader-nip)
  assert_contains "$exact" "no backend target recorded in $w/home/state/secondmate-nip.meta" \
    "the exact task id should reach its own record"
  [ "$exact" = "$alias" ] || fail "leader-nip must resolve to the same record as secondmate-nip"$'\n'"--- exact ---"$'\n'"$exact"$'\n'"--- alias ---"$'\n'"$alias"
  pass "fm-send: a leader label resolves to the same record and refusal as its task id"
}

test_send_ambiguous_label_refuses_and_names_both() {
  local w out
  w=$(new_world send-ambiguous)
  write_stub "$w"
  printf 'kind=secondmate\n' > "$w/home/state/secondmate-nip.meta"
  printf 'kind=secondmate\nleader_label=leader-nip\n' > "$w/home/state/secondmate-extra.meta"

  out=$(run_send "$w" leader-nip)
  assert_contains "$out" "label 'leader-nip' matches 2 records" "an ambiguous label should refuse"
  assert_contains "$out" "secondmate-extra" "the ambiguity refusal should name both records"
  assert_contains "$out" "secondmate-nip" "the ambiguity refusal should name both records"
  assert_contains "$out" "rc=1" "an ambiguous label must exit nonzero"
  pass "fm-send: an ambiguous label refuses and names both records"
}

test_send_big_boss_refuses_without_a_primary_record() {
  local w out
  w=$(new_world send-bigboss)
  write_stub "$w"

  out=$(run_send "$w" big-boss)
  assert_contains "$out" "big-boss is this primary firstmate and has no record" "big-boss with no primary record should refuse clearly"
  assert_contains "$out" "rc=1" "big-boss without a record must exit nonzero"
  pass "fm-send: big-boss refuses clearly when the primary has no record"
}

test_send_unknown_label_keeps_todays_refusal() {
  local w out
  w=$(new_world send-unknown)
  write_stub "$w"

  out=$(run_send "$w" leader-zzz)
  assert_contains "$out" "is not resolvable" "an unknown leader name should keep the ordinary refusal text"
  pass "fm-send: an unknown leader name keeps the ordinary refusal"
}

# --- watcher tick wakes -----------------------------------------------------

# run_tick <world> <ticks>: bin/fm-watch.sh's secondmate_liveness_tick, extracted
# verbatim and run <ticks> times against the world's stubbed herdr. The wake
# plumbing is stubbed to files, and a relaunch is logged rather than performed,
# so the log shows exactly which actions the tick took and how many wakes it queued.
run_tick() {
  local w=$1 ticks=$2 fn
  fn="$w/tick-fn.sh"
  awk '/^secondmate_liveness_tick\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' "$ROOT/bin/fm-watch.sh" > "$fn"
  [ -s "$fn" ] || fail "could not extract secondmate_liveness_tick from bin/fm-watch.sh"
  : > "$w/queue"
  : > "$w/wakes"
  W="$w" FN="$fn" TICKS="$ticks" FM_HOME="$w/home" STATE="$w/home/state" ROOT="$ROOT" bash -c '
    set -u
    . "$ROOT/bin/fm-secondmate-liveness-lib.sh"
    fm_backend_source herdr
    . "$ROOT/bin/fm-wake-lib.sh"
    . "$W/stub.sh"
    . "$FN"
    SECONDMATE_LIVENESS_SECS=1 SECONDMATE_LIVENESS_WINDOW_SECS=3600
    SECONDMATE_LIVENESS_MAX_ATTEMPTS=3 SECONDMATE_LIVENESS_TIMEOUT=10
    age_of() { echo 999999; }
    triage_log() { printf "triage: %s\n" "$*" >> "$W/wakes"; }
    wake() { printf "wake: %s\n" "$1" >> "$W/wakes"; }
    fm_wake_queued_keys() { cut -f1 "$W/queue"; }
    fm_wake_append() { printf "%s\t%s\n" "$2" "$3" >> "$W/queue"; }
    fm_secondmate_liveness_relaunch() { printf "relaunch %s\n" "$2" >> "$W/calls.log"; return 0; }
    n=0
    while [ "$n" -lt "$TICKS" ]; do secondmate_liveness_tick || true; n=$((n + 1)); done
  ' > "$w/tick.out" 2>&1
}

test_tick_adoption_queues_exactly_one_wake_naming_the_pane() {
  local w
  w=$(new_world tick-adopt)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  set_state "$w" wBK:p2 live

  run_tick "$w" 2
  [ "$(wc -l < "$w/queue" | tr -d ' ')" -eq 1 ] || fail "adoption should queue exactly one check wake, even across two ticks"$'\n'"$(cat "$w/queue" "$w/tick.out")"
  assert_contains "$(cat "$w/queue")" "secondmate-nip adopted its live pane fmtest:wBK:p2 instead of relaunching it" \
    "the adoption wake should name the adopted pane"
  [ "$(grep -c '^wake:' "$w/wakes")" -eq 1 ] || fail "adoption should wake once: $(cat "$w/wakes")"
  assert_no_call "$w" 'relaunch' "an adoption must not relaunch"
  assert_no_call "$w" 'tab create' "an adoption must not spawn a pane"
  assert_contains "$(cat "$w/home/state/secondmate-nip.meta")" "herdr_pane_id=wBK:p2" "the tick should have repointed the record"
  pass "watch tick: an adoption queues exactly one wake naming the adopted pane, and the next tick is quiet"
}

test_tick_two_live_matches_wake_once_and_park() {
  local w before
  w=$(new_world tick-conflict)
  write_stub "$w"
  write_meta "$w" secondmate-nip "fmtest:wBK:p9" wBK:p9
  set_state "$w" wBK:p9 dead
  add_pane "$w" "wBK:p2|wBK:t2|wBK|$w/elsewhere|leader-nip"
  add_pane "$w" "wBK:p3|wBK:t3|wBK|$w/mate|"
  set_state "$w" wBK:p2 live
  set_state "$w" wBK:p3 live
  before=$(cat "$w/home/state/secondmate-nip.meta")

  run_tick "$w" 3
  [ "$(wc -l < "$w/queue" | tr -d ' ')" -eq 1 ] || fail "a two-live conflict should queue one wake across three ticks"$'\n'"$(cat "$w/queue" "$w/tick.out")"
  assert_contains "$(cat "$w/queue")" "wBK:p2(label=leader-nip" "the conflict wake should name the labelled match"
  assert_contains "$(cat "$w/queue")" "wBK:p3(label=none" "the conflict wake should name the cwd-only match"
  assert_no_call "$w" 'relaunch' "a conflict must not relaunch"
  assert_no_call "$w" 'kill' "a conflict must not kill"
  [ "$(cat "$w/home/state/secondmate-nip.meta")" = "$before" ] || fail "a conflict must not rewrite the record"

  # Dropping to one live match lifts the park: the next tick adopts it.
  set_state "$w" wBK:p3 no-agent
  run_tick "$w" 1
  assert_contains "$(cat "$w/queue")" "adopted its live pane fmtest:wBK:p2" "once one match remains the tick should adopt it"
  [ ! -e "$w/home/state/.secondmate-identity-conflict-secondmate-nip" ] || fail "the conflict marker should clear when the matches drop to one"
  pass "watch tick: two live matches wake once and park, then adopt once only one remains"
}

test_stale_record_with_labelled_live_pane_adopts_without_spawn
test_adoption_is_not_a_relaunch_attempt
test_stale_record_with_cwd_only_live_pane_adopts
test_two_live_matches_park_and_act_on_none
test_dead_labelled_pane_relaunches_in_place_without_kill
test_no_match_relaunches_as_today_and_placement_labels_the_new_pane
test_existing_leader_space_workspace_is_reused_not_recreated
test_two_leader_space_workspaces_refuse
test_unreadable_inventory_leaves_endpoint_alone
test_stopped_server_keeps_the_ordinary_relaunch
test_label_rule_fallback_field_and_ambiguity
test_send_label_alias_resolves_to_the_task_id_record
test_send_ambiguous_label_refuses_and_names_both
test_send_big_boss_refuses_without_a_primary_record
test_send_unknown_label_keeps_todays_refusal
test_tick_adoption_queues_exactly_one_wake_naming_the_pane
test_tick_two_live_matches_wake_once_and_park

echo "# all fm-secondmate-leader-identity tests passed"
