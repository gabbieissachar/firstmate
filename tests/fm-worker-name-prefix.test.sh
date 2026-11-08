#!/usr/bin/env bash
# Behavior tests for the home-scoped worker name prefix
# (config/worker-name-prefix; bin/fm-worker-label-lib.sh).
#
# A worker's visible label is `<prefix><task-id>`; the prefix is `fm-` unless
# the home's optional config file names another one. These cases pin:
#   1. The rule itself: absent or empty keeps `fm-`, a valid slug is used, an
#      invalid value is refused naming the file and the rule, a secondmate keeps
#      `fm-`, and a label parses back to its task id in every accepted spelling.
#   2. Spawn: a fresh worker is launched, labelled and recorded under the
#      configured prefix, an invalid setting refuses before anything is
#      created, and a label already taken by a registered session refuses.
#   3. A record spawned under `fm-` keeps working after the home switches to
#      `on-` (and the reverse): selector resolution, peek, send, control and
#      the endpoint check all use the recorded label, and the legacy `fm-<id>`
#      spelling stays an accepted alias.
#   4. The Herdr task-label check and the home-scoped title of the scoped
#      backends follow the same rule.
#   5. Name collisions: fm-who reports a worker label that is also a
#      registered session instead of picking one, and fm-session will not
#      register a name that is a worker label in the home.
#   6. The key is home-local: it is not in the inherited-material set.
# The teardown cases live in tests/fm-teardown.test.sh beside its fixtures.
# shellcheck disable=SC2016 # the single-quoted snippets expand in the child shell.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-name-prefix)
unset LAVISH_AXI_HOST ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN FM_SESSIONS_DIR
# fm-who walks up from the working directory looking for a secondmate-parent
# marker and then ignores FM_MAIN_HOME, so run from the scratch root rather than
# from a checkout that may sit inside a secondmate home.
cd "$TMP_ROOT" || exit 1

# --- helpers ----------------------------------------------------------------

# lib_eval <home> <bash-snippet>: run a snippet with the label library loaded
# for the given home's config, under bash.
lib_eval() {
  local home=$1
  shift
  env -u FM_STATE_OVERRIDE FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" \
    bash -c '. "$1/bin/fm-worker-label-lib.sh"; shift; eval "$1"' _ "$ROOT" "$1" 2>&1
}

new_home() {  # <name> -> echoes the home dir
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$home"
}

set_prefix() {  # <home> <raw-file-content>
  printf '%s' "$2" > "$1/config/worker-name-prefix"
}

# --- 1. the rule -------------------------------------------------------------

test_absent_or_empty_config_keeps_the_fm_prefix() {
  local home out
  home=$(new_home rule-default)
  out=$(lib_eval "$home" 'fm_worker_label_new t1 ship')
  assert_equals "fm-t1" "$out" "an absent config file must keep the fm- prefix"
  set_prefix "$home" ''
  out=$(lib_eval "$home" 'fm_worker_label_new t1 ship')
  assert_equals "fm-t1" "$out" "an empty config file must keep the fm- prefix"
  set_prefix "$home" $'  \n'
  out=$(lib_eval "$home" 'fm_worker_label_new t1 scout')
  assert_equals "fm-t1" "$out" "a blank config file must keep the fm- prefix"
  pass "worker name prefix: absent, empty and blank config keep fm-<id>"
}

test_valid_prefix_builds_labels_and_secondmates_keep_fm() {
  local home out
  home=$(new_home rule-valid)
  set_prefix "$home" $'on-\n'
  out=$(lib_eval "$home" 'fm_worker_label_new t1 ship')
  assert_equals "on-t1" "$out" "a ship takes the configured prefix"
  out=$(lib_eval "$home" 'fm_worker_label_new t1 scout')
  assert_equals "on-t1" "$out" "a scout takes the configured prefix"
  out=$(lib_eval "$home" 'fm_worker_label_new secondmate-x secondmate')
  assert_equals "fm-secondmate-x" "$out" "a persistent secondmate keeps fm-<id>"
  set_prefix "$home" 'my-lab2-'
  out=$(lib_eval "$home" 'fm_worker_label_new t1 ship')
  assert_equals "my-lab2-t1" "$out" "a slug with digits and inner dashes is valid"
  pass "worker name prefix: a valid prefix builds the label and secondmates keep fm-"
}

test_invalid_prefix_is_refused_naming_file_and_rule() {
  local home out rc body
  home=$(new_home rule-invalid)
  for body in 'on' 'ON-' 'on--' 'on_x-' '1on-' '-' 'on- x-' 'leader-' 'secondmate-' 'scout-' 'crewmate-' 'session-' \
    'averyveryverylongprefixname-' $'on-\nextra-'; do
    set_prefix "$home" "$body"
    out=$(lib_eval "$home" 'fm_worker_label_new t1 ship'); rc=$?
    expect_code 1 "$rc" "the prefix '$body' must be refused"
    assert_contains "$out" "$home/config/worker-name-prefix" "the refusal for '$body' must name the file"
    assert_contains "$out" "ends in '-'" "the refusal for '$body' must state the rule"
  done
  mkdir -p "$TMP_ROOT/rule-invalid-dir/config/worker-name-prefix"
  out=$(lib_eval "$TMP_ROOT/rule-invalid-dir" 'fm_worker_label_new t1 ship'); rc=$?
  expect_code 1 "$rc" "a directory in place of the file must be refused"
  assert_contains "$out" "worker-name-prefix" "the directory refusal must name the file"
  pass "worker name prefix: an invalid value is refused loudly, naming the file and the rule"
}

test_label_parses_back_in_every_accepted_spelling() {
  local home out
  home=$(new_home rule-parse)
  set_prefix "$home" 'on-'
  fm_write_meta "$home/state/t1.meta" "window=s:on-t1" "worker_label=on-t1"
  fm_write_meta "$home/state/t2.meta" "window=s:fm-t2"
  fm_write_meta "$home/state/t3.meta" "window=s:ab-t3" "worker_label=ab-t3"
  out=$(lib_eval "$home" 'fm_worker_label_task_id on-t1 "$FM_HOME/state"')
  assert_equals "t1" "$out" "the configured spelling parses to the task id"
  out=$(lib_eval "$home" 'fm_worker_label_task_id fm-t1 "$FM_HOME/state"')
  assert_equals "t1" "$out" "the legacy fm- spelling parses for every worker"
  out=$(lib_eval "$home" 'fm_worker_label_task_id on-t2 "$FM_HOME/state"')
  assert_equals "t2" "$out" "the configured spelling is accepted for a record that carries no label"
  out=$(lib_eval "$home" 'fm_worker_label_task_id ab-t3 "$FM_HOME/state"')
  assert_equals "t3" "$out" "a label recorded under an earlier prefix parses through its record"
  out=$(lib_eval "$home" 'fm_worker_label_task_id on-zzz "$FM_HOME/state"; echo rc=$?')
  assert_contains "$out" "rc=1" "a label with no record is not a task label"
  out=$(lib_eval "$home" 'fm_worker_label_task_id on-zzz')
  assert_equals "zzz" "$out" "without a state dir the parse is lexical"
  out=$(lib_eval "$home" 'fm_worker_label_of_task "$FM_HOME/state" t1')
  assert_equals "on-t1" "$out" "a record's own label is read back"
  out=$(lib_eval "$home" 'fm_worker_label_of_task "$FM_HOME/state" t2')
  assert_equals "fm-t2" "$out" "a record with no label predates the setting and is fm-<id>"
  out=$(lib_eval "$home" 'fm_worker_label_of_task "$FM_HOME/state" t9')
  assert_equals "on-t9" "$out" "a task with no record gets the configured prefix"
  pass "worker name prefix: labels parse back to the task id in every accepted spelling"
}

# --- 2. spawn ----------------------------------------------------------------

# new_spawn_case <name> -> sets CASE HOME_DIR PROJ WT FAKEBIN
new_spawn_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  PROJ="$CASE/project"
  WT="$CASE/wt"
  FAKEBIN=$(fm_test_make_spawn_fakebin "$CASE/fake")
  fm_test_spawn_home "$HOME_DIR" pi
  fm_fake_exit0 "$FAKEBIN" pi
  fm_git_worktree "$PROJ" "$WT" "wt-$1"
  mkdir -p "$HOME_DIR/user-home"
}

spawn_ship() {  # <id> [fm-spawn args...]
  local id=$1
  shift
  fm_test_spawn_brief "$HOME_DIR" "$id"
  fm_test_run_spawn "$HOME_DIR" "$WT" "$FAKEBIN" "$id" "$PROJ" --mode no-mistakes --yolo off "$@"
}

test_spawn_without_config_launches_fm_label() {
  local out rc id=wp-default
  new_spawn_case spawn-default
  out=$(spawn_ship "$id"); rc=$?
  expect_code 0 "$rc" "a spawn with no prefix config should succeed: $out"
  assert_equals "fm-$id" "$(cat "$FAKEBIN/.spawn-window")" "the window must be named fm-<id>"
  assert_grep "window=firstmate:fm-$id" "$HOME_DIR/state/$id.meta" "the record must carry the fm- window"
  assert_grep "worker_label=fm-$id" "$HOME_DIR/state/$id.meta" "the record must carry the launch label"
  pass "worker name prefix: a spawn with no config launches and records fm-<id>"
}

test_spawn_with_prefix_launches_and_records_the_label() {
  local out rc id=wp-on
  new_spawn_case spawn-on
  set_prefix "$HOME_DIR" 'on-'
  out=$(spawn_ship "$id"); rc=$?
  expect_code 0 "$rc" "a spawn with an on- prefix should succeed: $out"
  assert_equals "on-$id" "$(cat "$FAKEBIN/.spawn-window")" "the window must be named on-<id>"
  assert_grep "window=firstmate:on-$id" "$HOME_DIR/state/$id.meta" "the record must carry the on- window"
  assert_grep "worker_label=on-$id" "$HOME_DIR/state/$id.meta" "the record must carry the launch label"
  pass "worker name prefix: a spawn under on- launches and records on-<id>"
}

test_invalid_prefix_refuses_the_spawn_before_anything_is_created() {
  local out rc id=wp-bad
  new_spawn_case spawn-bad
  set_prefix "$HOME_DIR" 'On-'
  out=$(spawn_ship "$id"); rc=$?
  expect_code 1 "$rc" "a spawn under an invalid prefix must refuse"
  assert_contains "$out" "$HOME_DIR/config/worker-name-prefix" "the refusal must name the file"
  assert_contains "$out" "ends in '-'" "the refusal must state the rule"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must not publish a record"
  assert_absent "$FAKEBIN/.spawn-window" "a refused spawn must not open a window"
  pass "worker name prefix: an invalid prefix refuses the spawn before a window or record exists"
}

test_spawn_refuses_a_label_that_is_a_registered_session() {
  local out rc id=wp-clash
  new_spawn_case spawn-clash
  set_prefix "$HOME_DIR" 'on-'
  mkdir -p "$CASE/sessions"
  printf 'schema=fm-session.v1\nname=on-%s\n' "$id" > "$CASE/sessions/on-$id.meta"
  out=$(FM_SESSIONS_DIR="$CASE/sessions" spawn_ship "$id"); rc=$?
  expect_code 1 "$rc" "a spawn whose label is a registered session must refuse"
  assert_contains "$out" "worker label 'on-$id' is already a registered session name" "the refusal must name the clash"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must not publish a record"
  assert_absent "$FAKEBIN/.spawn-window" "a refused spawn must not open a window"
  pass "worker name prefix: a worker label that is a registered session name is refused"
}

# --- 3. live workers across a setting change ---------------------------------

# A tmux stub whose model is files under $FM_FAKE_DIR: command (the pane's
# foreground process), literal (typed payloads) and targets (every -t target).
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
prev=
for a in "$@"; do
  [ "$prev" = -t ] && printf '%s\n' "$a" >> "$D/targets"
  prev=$a
done
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s\n' "${1:-}" >> "$D/literal"
      case "${1:-}" in /exit | /quit) printf 'zsh' > "$D/command" ;; esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  list-windows) cat "$D/windows" 2>/dev/null; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/sleep"
  chmod +x "$fb/sleep"
}

# add_worker <case-dir> <id> <window-label> [recorded-label]: a tmux worker
# record whose window is fmses:<window-label>; recorded-label, when given, is
# written as worker_label= (the field fm-spawn records).
add_worker() {
  local dir=$1 id=$2 wlabel=$3 recorded=${4:-} wt="$1/wt-$2" proj="$1/proj-$2"
  mkdir -p "$wt" "$proj" "$dir/home/data/$id" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/targets"
  printf 'claude' > "$dir/fake/command"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s\n' "$wlabel" > "$dir/fake/windows"
  {
    echo "window=fmses:$wlabel"
    [ -z "$recorded" ] || echo "worker_label=$recorded"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
  } > "$dir/home/state/$id.meta"
}

new_live_case() {  # <name> -> echoes the case dir
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/fake"
  touch "$dir/home/state/.last-watcher-beat"
  make_tmux_stub "$dir"
  printf '%s\n' "$dir"
}

live_env() {  # <case-dir> <command...>
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home" \
    FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_FAKE_DIR="$dir/fake" FM_SEND_SETTLE=0 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 FM_CONTROL_EXIT_WAIT=0.05 \
    "$@" 2>&1
}

test_selectors_resolve_every_spelling_under_the_current_prefix() {
  local dir out sel
  dir=$(new_live_case sel-on)
  set_prefix "$dir/home" 'on-'
  add_worker "$dir" t1 on-t1 on-t1
  add_worker "$dir" t2 fm-t2
  for sel in t1 on-t1 fm-t1; do
    out=$(live_env "$dir" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_task_id_for_selector "$2" "$3"' _ "$ROOT" "$sel" "$dir/home/state")
    assert_equals "t1" "$out" "selector '$sel' must resolve to t1"
  done
  for sel in t2 fm-t2 on-t2; do
    out=$(live_env "$dir" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_task_id_for_selector "$2" "$3"' _ "$ROOT" "$sel" "$dir/home/state")
    assert_equals "t2" "$out" "selector '$sel' must resolve to the legacy-spawned t2"
  done
  out=$(live_env "$dir" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_expected_label_of_selector t1 "$2"; echo; fm_backend_expected_label_of_selector fm-t2 "$2"' _ "$ROOT" "$dir/home/state")
  assert_equals $'on-t1\nfm-t2' "$out" "the expected label is the recorded one, never the configured one"
  out=$(live_env "$dir" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_task_id_for_selector on-zzz "$2"; echo rc=$?' _ "$ROOT" "$dir/home/state")
  assert_contains "$out" "rc=1" "an unknown label must not resolve"
  pass "worker name prefix: every accepted spelling resolves to the task and the recorded label wins"
}

test_peek_and_send_reach_the_worker_by_each_spelling() {
  local dir out rc sel n
  dir=$(new_live_case peek-send)
  set_prefix "$dir/home" 'on-'
  add_worker "$dir" t1 on-t1 on-t1
  add_worker "$dir" t2 fm-t2
  printf 'PEEKED-PANE-TEXT\n╭────╮\n│    │\n╰────╯\n' > "$dir/fake/pane"
  for sel in on-t1 fm-t1 t2 on-t2; do
    out=$(live_env "$dir" "$ROOT/bin/fm-peek.sh" "$sel" 5); rc=$?
    expect_code 0 "$rc" "fm-peek $sel should succeed: $out"
    assert_contains "$out" "PEEKED-PANE-TEXT" "fm-peek $sel should read the worker's pane"
  done
  n=0
  for sel in on-t1 fm-t1; do
    out=$(live_env "$dir" "$ROOT/bin/fm-send.sh" "$sel" "steer $sel"); rc=$?
    expect_code 0 "$rc" "fm-send $sel should succeed: $out"
    n=$((n + 1))
    [ -f "$dir/home/state/t1.inbox/00$n.msg" ] || fail "fm-send $sel did not record steer #$n in t1's inbox"
  done
  n=0
  for sel in fm-t2 on-t2; do
    out=$(live_env "$dir" "$ROOT/bin/fm-send.sh" "$sel" "steer $sel"); rc=$?
    expect_code 0 "$rc" "fm-send $sel should succeed for the fm- spawned worker: $out"
    n=$((n + 1))
    [ -f "$dir/home/state/t2.inbox/00$n.msg" ] || fail "fm-send $sel did not record steer #$n in t2's inbox"
  done
  grep -qx 'fmses:on-t1' "$dir/fake/targets" || fail "the on- worker's steer must ring fmses:on-t1: $(sort -u "$dir/fake/targets")"
  grep -qx 'fmses:fm-t2' "$dir/fake/targets" || fail "the fm- worker's steer must ring fmses:fm-t2: $(sort -u "$dir/fake/targets")"
  out=$(live_env "$dir" "$ROOT/bin/fm-send.sh" on-zzz "nobody"); rc=$?
  expect_code 1 "$rc" "an unknown on- label must be refused"
  assert_contains "$out" "is not resolvable" "an unknown label must be refused as unresolvable"
  pass "worker name prefix: peek and send reach a worker by task id, recorded label and legacy fm- spelling"
}

test_absent_config_keeps_fm_selectors_everywhere() {
  local dir out rc sel
  dir=$(new_live_case sel-default)
  add_worker "$dir" t1 fm-t1 fm-t1
  add_worker "$dir" t2 fm-t2
  for sel in fm-t1 t2; do
    out=$(live_env "$dir" "$ROOT/bin/fm-peek.sh" "$sel" 5); rc=$?
    expect_code 0 "$rc" "fm-peek $sel should succeed with no config: $out"
  done
  out=$(live_env "$dir" "$ROOT/bin/fm-send.sh" on-t1 "nope"); rc=$?
  expect_code 1 "$rc" "with no config an on- spelling is not a label"
  pass "worker name prefix: with no config only the fm- spelling and the task id are labels"
}

test_control_uses_the_recorded_label_across_a_setting_change() {
  local dir out rc
  # An fm- spawned worker keeps working after the home switches to on-.
  dir=$(new_live_case ctl-switch)
  set_prefix "$dir/home" 'on-'
  add_worker "$dir" t1 fm-t1
  out=$(live_env "$dir" "$ROOT/bin/fm-control.sh" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on an fm- spawned worker must work under an on- config: $out"
  assert_contains "$out" "stopped t1" "the exit should be reported"
  grep -qx 'fmses:fm-t1' "$dir/fake/targets" || fail "the exit must address the recorded fm-t1 window"
  # An on- worker is controlled under its own label.
  dir=$(new_live_case ctl-on)
  set_prefix "$dir/home" 'on-'
  add_worker "$dir" t1 on-t1 on-t1
  out=$(live_env "$dir" "$ROOT/bin/fm-control.sh" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on an on- worker must work: $out"
  grep -qx 'fmses:on-t1' "$dir/fake/targets" || fail "the exit must address the recorded on-t1 window"
  # A record whose window disagrees with its recorded label is refused.
  dir=$(new_live_case ctl-mismatch)
  set_prefix "$dir/home" 'on-'
  add_worker "$dir" t1 fm-t1 on-t1
  out=$(live_env "$dir" "$ROOT/bin/fm-control.sh" t1 exit); rc=$?
  expect_code 1 "$rc" "a record whose window is not its recorded label must be refused"
  assert_contains "$out" "does not belong to task t1" "the refusal should come from the endpoint check"
  # A label is not a task id here, whichever spelling.
  out=$(live_env "$dir" "$ROOT/bin/fm-control.sh" on-t1 exit); rc=$?
  expect_code 1 "$rc" "fm-control takes an exact task id only"
  assert_contains "$out" "is a window label, not a task id; pass the exact task id 't1'" "the label refusal should name the task id"
  pass "worker name prefix: fm-control follows the recorded label across a setting change"
}

# --- 4. Herdr label check and scoped titles ----------------------------------

test_herdr_task_label_check_follows_the_rule() {
  local dir state home out
  dir="$TMP_ROOT/herdr-label"; state="$dir/state"; home="$dir/home"
  mkdir -p "$state" "$home" "$dir/config"
  journal_probe() {  # <task-label> <config-dir>
    FM_HOME="$dir" FM_CONFIG_OVERRIDE="$2" bash -c '
      . "$0/bin/backends/herdr.sh"
      token=$(fm_backend_herdr_projection_journal_create "$1" hib-r1) || exit 1
      journal="$1/hib-r1.herdr-presentation"
      h=$(fm_backend_herdr_projection_home_identity "$2") || exit 1
      label=$(fm_backend_herdr_projection_workspace_label hib-r1 "$token")
      fm_backend_herdr_projection_journal_bind "$journal" hib-r1 "$h" lab w2 w2:t2 w2:p2 w1 firstmate "$label" "$3" || exit 1
      fm_backend_herdr_projection_journal_snapshot "$journal" hib-r1' "$ROOT" "$state" "$home" "$1" >/dev/null 2>&1
  }
  rm -f "$state"/*.herdr-presentation
  journal_probe fm-hib-r1 "$dir/config" || fail "the default fm-<id> task label must be accepted with no config"
  rm -f "$state"/*.herdr-presentation
  if journal_probe on-hib-r1 "$dir/config"; then fail "an on-<id> task label must be refused with no config"; fi
  printf 'on-' > "$dir/config/worker-name-prefix"
  rm -f "$state"/*.herdr-presentation
  journal_probe on-hib-r1 "$dir/config" || fail "an on-<id> task label must be accepted under an on- config"
  rm -f "$state"/*.herdr-presentation
  if journal_probe fm-hib-r1 "$dir/config"; then fail "a record with no label is on-<id> under an on- config, so fm-<id> is refused"; fi
  # A record that carries the label it was spawned with decides, whatever the config says.
  fm_write_meta "$state/hib-r1.meta" "worker_label=fm-hib-r1" "window=x"
  rm -f "$state"/*.herdr-presentation
  journal_probe fm-hib-r1 "$dir/config" || fail "the recorded fm-<id> label must be accepted after the switch to on-"
  rm -f "$state"/*.herdr-presentation
  if journal_probe on-hib-r1 "$dir/config"; then fail "the recorded label decides, so on-<id> must be refused for an fm- spawned worker"; fi
  out=ok
  assert_equals ok "$out" "probe finished"
  pass "worker name prefix: the Herdr task-label check uses the recorded label, then the configured prefix"
}

test_scoped_backend_titles_ignore_the_label_spelling() {
  local home out b
  home=$(new_home scoped)
  set_prefix "$home" 'on-'
  fm_write_meta "$home/state/t1.meta" "window=x" "worker_label=on-t1"
  for b in cmux paseo rex tern zellij; do
    out=$(env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" bash -c '
      . "$1/bin/backends/$2.sh"
      a=$(fm_backend_${2}_scoped_$3 on-t1); b=$(fm_backend_${2}_scoped_$3 fm-t1); c=$(fm_backend_${2}_scoped_$3 t1)
      printf "%s|%s|%s\n" "$a" "$b" "$c"' _ "$ROOT" "$b" "$(case $b in cmux | tern) echo title ;; zellij) echo title ;; *) echo name ;; esac)" 2>&1)
    case "$out" in
      fm-*-t1\|fm-*-t1\|*t1) ;;
      *) fail "$b: on-t1 and fm-t1 must map to one home-scoped title, got: $out" ;;
    esac
    [ "$(printf '%s' "$out" | awk -F'|' '{ print ($1 == $2) ? "same" : "differ" }')" = same ] \
      || fail "$b: on-t1 and fm-t1 must map to the same scoped title, got: $out"
  done
  pass "worker name prefix: scoped backends give fm-<id> and <prefix><id> one home-scoped title"
}

# --- 5. collisions -----------------------------------------------------------

make_fleet() {  # <name> -> sets FLEET_HOME FLEET_REG
  FLEET_HOME=$(new_home "$1")
  FLEET_REG="$TMP_ROOT/$1-sessions"
  mkdir -p "$FLEET_REG"
  fm_write_meta "$FLEET_HOME/state/t1.meta" "kind=ship" "window=none" "worker_label=on-t1" "home=$FLEET_HOME/wt"
}

who_run() {  # <args...>
  env FM_MAIN_HOME="$FLEET_HOME" FM_SESSIONS_DIR="$FLEET_REG" HOME="$TMP_ROOT/who-home" \
    "$ROOT/bin/fm-who.sh" --json "$@" 2>/dev/null
}

test_who_resolves_worker_labels_and_reports_a_session_clash() {
  local out rc
  make_fleet who-clash
  mkdir -p "$TMP_ROOT/who-home"
  out=$(who_run on-t1); rc=$?
  expect_code 0 "$rc" "the recorded label must resolve"
  assert_contains "$out" '"kind":"child"' "the label resolves as a worker"
  assert_contains "$out" '"record_label":"on-t1"' "the worker's identity reports its recorded label"
  out=$(who_run fm-t1); rc=$?
  expect_code 0 "$rc" "the legacy spelling must resolve"
  assert_contains "$out" '"task_id":"t1"' "the legacy spelling resolves to the same task"
  out=$(who_run t1); rc=$?
  expect_code 0 "$rc" "the bare task id must resolve"
  # A session registered as on-learning is not a worker label and still resolves alone.
  printf 'schema=fm-session.v1\nname=on-learning\nharness=claude\npid=1\n' > "$FLEET_REG/on-learning.meta"
  out=$(who_run on-learning); rc=$?
  expect_code 0 "$rc" "an unrelated registered session still resolves"
  assert_contains "$out" '"kind":"session"' "on-learning resolves as a session"
  # The same name as a worker label and as a session is a clash, never a pick.
  printf 'schema=fm-session.v1\nname=on-t1\nharness=claude\npid=1\n' > "$FLEET_REG/on-t1.meta"
  out=$(who_run on-t1); rc=$?
  expect_code 2 "$rc" "a worker label that is also a registered session must be ambiguous"
  assert_contains "$out" '"outcome":"ambiguous"' "the clash is reported as ambiguous"
  assert_contains "$out" '"kind":"session"' "the session candidate is listed"
  assert_contains "$out" '"kind":"child"' "the worker candidate is listed"
  pass "worker name prefix: a worker label that is also a session name is reported, never silently resolved"
}

test_session_registration_refuses_a_worker_label() {
  local out rc
  make_fleet reg-clash
  out=$(env -u FM_HOME FM_MAIN_HOME="$FLEET_HOME" FM_SESSIONS_DIR="$FLEET_REG" HOME="$TMP_ROOT/who-home" \
    CLAUDE_CODE_SESSION_ID=sess-x "$ROOT/bin/fm-session.sh" register on-t1 2>&1); rc=$?
  expect_code 1 "$rc" "registering a name that is a worker label must be refused"
  assert_absent "$FLEET_REG/on-t1.meta" "no session record may be written for the clashing name"
  out=$(env -u FM_HOME FM_MAIN_HOME="$FLEET_HOME" FM_SESSIONS_DIR="$FLEET_REG" HOME="$TMP_ROOT/who-home" \
    CLAUDE_CODE_SESSION_ID=sess-x "$ROOT/bin/fm-session.sh" register on-learning 2>&1); rc=$?
  expect_code 0 "$rc" "a name that is not a worker label still registers: $out"
  # The per-turn label hook has no fleet lookup, so it checks the home's records directly.
  out=$(env FM_HOME="$FLEET_HOME" FM_STATE_OVERRIDE="$FLEET_HOME/state" FM_SESSIONS_DIR="$FLEET_REG" \
    HOME="$TMP_ROOT/who-home" bash -c '
      . "$1/bin/fm-worker-label-lib.sh"
      fm_worker_label_is_worker_label on-t1 "$FM_STATE_OVERRIDE" && echo clash
      fm_worker_label_is_worker_label on-learning "$FM_STATE_OVERRIDE" || echo free' _ "$ROOT")
  assert_equals $'clash\nfree' "$out" "the direct check separates a worker label from a free name"
  pass "worker name prefix: fm-session will not register a name that is a worker label in the home"
}

# --- 6. home-local -----------------------------------------------------------

test_the_key_is_not_inherited() {
  local items
  items=$(bash -c '. "$1/bin/fm-config-inherit-lib.sh"; fm_config_inherit_items' _ "$ROOT")
  assert_not_contains "$items" "worker-name-prefix" "a secondmate or another home must never receive the prefix"
  assert_contains "$items" "config/crew-harness" "the inherited set itself is still in place"
  pass "worker name prefix: the key is outside the inherited-material set"
}

fm_test_run \
  test_absent_or_empty_config_keeps_the_fm_prefix \
  test_valid_prefix_builds_labels_and_secondmates_keep_fm \
  test_invalid_prefix_is_refused_naming_file_and_rule \
  test_label_parses_back_in_every_accepted_spelling \
  test_spawn_without_config_launches_fm_label \
  test_spawn_with_prefix_launches_and_records_the_label \
  test_invalid_prefix_refuses_the_spawn_before_anything_is_created \
  test_spawn_refuses_a_label_that_is_a_registered_session \
  test_selectors_resolve_every_spelling_under_the_current_prefix \
  test_peek_and_send_reach_the_worker_by_each_spelling \
  test_absent_config_keeps_fm_selectors_everywhere \
  test_control_uses_the_recorded_label_across_a_setting_change \
  test_herdr_task_label_check_follows_the_rule \
  test_scoped_backend_titles_ignore_the_label_spelling \
  test_who_resolves_worker_labels_and_reports_a_session_clash \
  test_session_registration_refuses_a_worker_label \
  test_the_key_is_not_inherited
