#!/usr/bin/env bash
# Behavior tests for the replay self-heal and the quiet rearm-resurface
# (bin/fm-wake-lib.sh fm_wake_signal_seen_current, bin/fm-classify-lib.sh atomic
# marker writes, bin/fm-watch.sh resurface_after_downtime).
#
# A status file whose recorded reported signature differed from its current one
# was queued as a signal even when nothing had been appended, so a restart or a
# mass change replayed every old status file as a fresh wake (the leader-esim
# bursts of about 40 signals with an empty UNREAD STATUS). The heal repairs the
# marker in place and wakes nothing; a real append, a replaced file, an
# unreadable file and a symlink must still report. Every case here uses real
# files and the real library, never a stub of the signature.

# shellcheck disable=SC2016  # the scripts handed to in_wake_lib are single-quoted on purpose and expand in the shell that sources the library
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-replay-heal)

# Run <script> in a shell that sources the production wake library for <state>;
# the script sees $state and whatever environment the caller exported for it.
in_wake_lib() {  # <state> <script>
  FM_STATE_OVERRIDE="$1" FM_TEST_LIB_SCRIPT="$2" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    _fm_wake_require_classify || exit 99
    state=$2
    eval "$FM_TEST_LIB_SCRIPT"
  ' _ "$ROOT" "$1" 2>&1
}

# A status file marked as fully reported and classified, so the scan is quiet.
primed_status() {  # <state> <name>
  local state=$1 name=$2 f
  f="$state/$name.status"
  printf 'working: step one\nneeds-decision [key=d1]: pick one\nresolved [key=d1]: picked\ndone: first slice\n' > "$f"
  SCRIPT_FILE=$f in_wake_lib "$state" 'fm_wake_status_mark_current "$state" "$SCRIPT_FILE"' >/dev/null \
    || fail "could not prime $name.status"
  printf '%s\n' "$f"
}

# Overwrite the marker so its reported part describes a different observed
# state (a transient size-error capture) while its classified position still
# says every byte was classified.
drift_reported_signature() {  # <state> <status-file>
  SCRIPT_FILE=$2 in_wake_lib "$1" '
    f=$SCRIPT_FILE
    size=$(_fm_status_file_size "$f"); size=${size//[[:space:]]/}
    ident=$(_fm_open_decisions_file_ident "$f")
    drift=$(status_observed_signature "$f" size-error "$ident")
    marker=$(fm_wake_signal_seen_path "$state" "$f")
    printf "v2\t%s\t%s@%s" "$drift" "$size" "$ident" > "$marker"
  ' >/dev/null || fail "could not drift the reported signature of $2"
}

seen_probe() {  # <state> <status-file> -> "rc=<n> note=<text>"
  SCRIPT_FILE=$2 in_wake_lib "$1" '
    fm_wake_signal_seen_current "$state" "$SCRIPT_FILE"; rc=$?
    printf "rc=%s note=%s" "$rc" "$FM_WAKE_SIGNAL_REPLAY_NOTE"
  '
}

marker_reports_current() {  # <state> <status-file>
  SCRIPT_FILE=$2 in_wake_lib "$1" '
    fm_wake_signal_reported_current "$state" "$SCRIPT_FILE"
  ' >/dev/null
}

test_drifted_reported_signature_heals_without_a_wake() {
  local dir state f probe
  dir=$(make_case heal-drift); state="$dir/state"
  f=$(primed_status "$state" drifted)
  drift_reported_signature "$state" "$f"
  marker_reports_current "$state" "$f" && fail "the drifted fixture still reads as reported, so the case proves nothing"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=0" "a signature drift with no new byte must read as already seen"
  assert_contains "$probe" "differing=size" "the heal must name the component that differed"
  marker_reports_current "$state" "$f" || fail "the heal did not rewrite the marker to the current signature"
  pass "a reported-signature drift with every byte classified heals in place and names the component"
}

test_emptied_marker_heals_only_with_independent_cursor_evidence() {
  local dir state f probe
  dir=$(make_case heal-emptied); state="$dir/state"
  f=$(primed_status "$state" emptied)
  : > "$(printf '%s/.seen-emptied_status' "$state")"
  # No presentation cursor: nothing proves the file was ever presented, so it
  # must keep reporting (uncertainty reads as unreported).
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=1" "an emptied marker with no cursor evidence must still report"
  [ ! -s "$state/.seen-emptied_status" ] || fail "the failed heal must not touch the marker"
  # The drain presented the whole file: the same emptied marker is now a replay.
  SCRIPT_FILE=$f in_wake_lib "$state" '
    size=$(_fm_status_file_size "$SCRIPT_FILE"); size=${size//[[:space:]]/}
    ident=$(_fm_open_decisions_file_ident "$SCRIPT_FILE")
    status_commit_presentation_snapshot "$state" "$(printf "emptied\t%s\t%s" "$size" "$ident")"
  ' >/dev/null || fail "could not record the drain presentation cursor"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=0" "an emptied marker whose file the drain fully presented must heal"
  assert_contains "$probe" "differing=marker-unparseable" "the heal must say the marker was torn"
  marker_reports_current "$state" "$f" || fail "the healed marker is not current"
  pass "an emptied marker heals only when the drain's own cursor covers the whole file"
}

test_a_real_append_is_never_healed() {
  local dir state f probe
  dir=$(make_case heal-append); state="$dir/state"
  f=$(primed_status "$state" appended)
  printf 'blocked: a brand new event\n' >> "$f"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=1" "a real append must still read as unseen"
  SCRIPT_FILE=$f in_wake_lib "$state" 'fm_wake_signal_replay_describe "$state" "$SCRIPT_FILE"' >/dev/null \
    && fail "a real append was described as a replay"
  # An append on top of a drifted marker must not be hidden by the heal either.
  f=$(primed_status "$state" appended2)
  drift_reported_signature "$state" "$f"
  printf 'failed: also new\n' >> "$f"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=1" "an append on a drifted marker must still read as unseen"
  pass "a real append still reads as unseen, with or without a drifted marker"
}

test_replaced_unreadable_and_symlinked_files_still_report() {
  local dir state f probe
  dir=$(make_case heal-refuse); state="$dir/state"
  # Replaced file: same bytes, new identity.
  f=$(primed_status "$state" replaced)
  cp "$f" "$f.copy"
  mv -f "$f.copy" "$f"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=1" "a replaced file (identity moved) must still report"
  # Symlink: never trusted.
  f=$(primed_status "$state" linked)
  drift_reported_signature "$state" "$f"
  cp "$f" "$state/linked.real"
  ln -sf "$state/linked.real" "$f.l"
  mv -f "$f.l" "$f"
  probe=$(seen_probe "$state" "$f")
  assert_contains "$probe" "rc=1" "a symlinked status file must still report"
  # Unreadable file (skipped when the runner can read anything, e.g. root).
  if [ "$(id -u)" -ne 0 ]; then
    f=$(primed_status "$state" unreadable)
    drift_reported_signature "$state" "$f"
    chmod 000 "$f"
    probe=$(seen_probe "$state" "$f")
    chmod 600 "$f"
    assert_contains "$probe" "rc=1" "an unreadable status file must still report"
  fi
  pass "replaced, symlinked and unreadable status files are never healed"
}

# A writer killed between creating its temporary file and renaming it must leave
# the previous marker whole. mv is shimmed to kill its parent shell, so the
# marker is only ever replaced by a complete write.
test_killed_marker_writer_leaves_the_old_marker_whole() {
  local dir state f before after fakebin
  dir=$(make_case heal-torn); state="$dir/state"
  f=$(primed_status "$state" torn)
  before=$(cat "$state/.seen-torn_status")
  fakebin="$dir/killmv"
  mkdir -p "$fakebin"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
kill -9 "$PPID"
exit 1
SH
  chmod +x "$fakebin/mv"
  # The shim SIGKILLs the shell that runs the writer; keep bash's own "Killed"
  # job report out of the test output.
  { PATH="$fakebin:$PATH" SCRIPT_FILE=$f in_wake_lib "$state" '
    sig=$(status_observed_signature "$SCRIPT_FILE" size-error "$(_fm_open_decisions_file_ident "$SCRIPT_FILE")")
    fm_wake_status_reported_commit "$state" "$SCRIPT_FILE" "$sig"
  ' >/dev/null || true; } 2>/dev/null
  after=$(cat "$state/.seen-torn_status")
  [ -n "$after" ] || fail "a killed marker writer left an empty marker"
  [ "$before" = "$after" ] || fail "a killed marker writer changed the marker: [$after]"
  pass "a marker writer killed before its rename leaves the previous marker whole"
}

# --- the real watcher ---------------------------------------------------------

replay_watcher_case() {  # <name> -> dir; one primed status file, no windows
  local name=$1 dir state
  dir=$(make_case "$name"); state="$dir/state"
  primed_status "$state" quiet >/dev/null
  printf '%s\n' "$dir"
}

test_watcher_stays_quiet_on_a_replay_and_logs_the_component() {
  local dir state out pid
  dir=$(replay_watcher_case watch-replay-quiet); state="$dir/state"; out="$dir/watch.out"
  drift_reported_signature "$state" "$state/quiet.status"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the watcher exited on a replay that should be healed: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "a healed replay printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a healed replay queued a wake row"; }
  reap "$pid"
  grep -F "quiet.status: replay healed with no new bytes: differing=size" "$state/.watch-triage.log" >/dev/null \
    || fail "the triage log did not name the differing component: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  marker_reports_current "$state" "$state/quiet.status" || fail "the watcher did not leave a healed marker"
  pass "the watcher absorbs a replay, heals the marker and logs the differing component"
}

test_watcher_still_wakes_on_a_real_append() {
  local dir state out pid
  dir=$(replay_watcher_case watch-replay-append); state="$dir/state"; out="$dir/watch.out"
  drift_reported_signature "$state" "$state/quiet.status"
  printf 'done: a genuinely new event\n' >> "$state/quiet.status"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "the watcher did not wake for a real append on a drifted marker"; }
  grep -F "signal:" "$out" >/dev/null || fail "the append wake was not a signal: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the append wake"
  pass "a real append still wakes the watcher even when the marker had drifted"
}

test_watcher_logs_the_component_of_a_replay_it_must_queue() {
  local dir state out pid
  dir=$(replay_watcher_case watch-replay-queued); state="$dir/state"; out="$dir/watch.out"
  # Same bytes, new file: identity moved, so the heal refuses and the signal is
  # queued, but the triage log still names what differed.
  cp "$state/quiet.status" "$state/quiet.status.copy"
  mv -f "$state/quiet.status.copy" "$state/quiet.status"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "the watcher did not queue a replaced status file"; }
  grep -E "quiet.status: queued as a signal with no new bytes: differing=.*ident" "$state/.watch-triage.log" >/dev/null \
    || fail "the triage log did not name the ident component: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  ack_stopped_cycle "$state" || fail "could not acknowledge the replay wake"
  pass "a replay the heal must refuse is queued with its differing component in the triage log"
}

# --- rearm-resurface only with something to drain ----------------------------

pending_downtime() {  # <state>
  printf 'pending:downtime:seed.1.aaa\n' > "$1/.watcher-down"
  chmod 600 "$1/.watcher-down"
}

# The absorb is opt-in per home: config/rearm-absorb next to the state directory.
enable_rearm_absorb() {  # <case-dir>
  mkdir -p "$1/config"
  : > "$1/config/rearm-absorb"
  FM_CONFIG_OVERRIDE="$1/config"
  export FM_CONFIG_OVERRIDE
}

test_an_empty_episode_is_still_announced_without_the_opt_in() {
  local dir state out pid
  dir=$(make_case rearm-default); state="$dir/state"; out="$dir/watch.out"
  pending_downtime "$state"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "an empty downtime episode was not announced without config/rearm-absorb"; }
  grep -Fx "check: rearm-resurface" "$out" >/dev/null || fail "the wake was not the rearm-resurface: $(cat "$out")"
  pass "without config/rearm-absorb an empty downtime episode is announced once, as documented"
}

test_rearm_resurface_is_absorbed_when_nothing_is_queued() {
  local dir state out pid marker
  dir=$(make_case rearm-empty); state="$dir/state"; out="$dir/watch.out"
  enable_rearm_absorb "$dir"
  pending_downtime "$state"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the watcher woke main for a downtime episode with nothing to drain: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "an empty rearm-resurface printed a wake: $(cat "$out")"; }
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "the watcher exited on the second poll: $(cat "$out")"; }
  # Read the marker while the watcher still runs: its own close publishes a new
  # downtime episode.
  marker=$(cat "$state/.watcher-down")
  reap "$pid"
  grep -F "absorbed rearm-resurface" "$state/.watch-triage.log" >/dev/null \
    || fail "the absorbed rearm-resurface was not logged"
  [ "$(grep -c "absorbed rearm-resurface" "$state/.watch-triage.log")" -eq 1 ] \
    || fail "the absorbed rearm-resurface was decided on every poll instead of once"
  case "$marker" in
    acked:downtime:seed.1.aaa) ;;
    *) fail "the absorbed episode was not retired, so the away return brief would read it as a gap: $marker" ;;
  esac
  pass "a downtime episode with nothing to present no longer wakes main and is retired"
}

test_rearm_resurface_still_wakes_for_an_unread_note() {
  local dir state out pid
  dir=$(make_case rearm-note); state="$dir/state"; out="$dir/watch.out"
  enable_rearm_absorb "$dir"
  printf 'working: step\nnote: an informational line nobody presented\n' > "$state/noted.status"
  SCRIPT_FILE="$state/noted.status" in_wake_lib "$state" 'fm_wake_status_mark_current "$state" "$SCRIPT_FILE"' >/dev/null \
    || fail "could not prime the unread note"
  pending_downtime "$state"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "an unread note behind a downtime episode no longer wakes"; }
  grep -Fx "check: rearm-resurface" "$out" >/dev/null || fail "the wake was not the rearm-resurface: $(cat "$out")"
  pass "a downtime episode that hides an unread note still wakes main"
}

test_rearm_resurface_still_wakes_after_a_crashed_predecessor() {
  local dir state out pid
  dir=$(make_case rearm-crashed); state="$dir/state"; out="$dir/watch.out"
  enable_rearm_absorb "$dir"
  # A watcher that died without releasing its lock leaves a stale singleton; the
  # next watcher reclaims it, and that recovery is never absorbed.
  mkdir -p "$state/.watch.lock"
  sleep 60 &
  local holder=$!
  kill -9 "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  printf '%s\n' "$holder" > "$state/.watch.lock/pid"
  pending_downtime "$state"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "a crashed predecessor's recovery was absorbed"; }
  grep -Fx "check: rearm-resurface" "$out" >/dev/null || fail "the wake was not the rearm-resurface: $(cat "$out")"
  pass "recovering a crashed predecessor still wakes main"
}

test_rearm_resurface_still_wakes_for_a_queued_row() {
  local dir state out pid
  dir=$(make_case rearm-queued); state="$dir/state"; out="$dir/watch.out"
  enable_rearm_absorb "$dir"
  pending_downtime "$state"
  printf '%s\t1\tcheck\tseed\tcheck: seed recovery\n' "$(date +%s)" > "$state/.wake-queue"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "a queued row behind a downtime episode no longer wakes"; }
  grep -Fx "check: rearm-resurface" "$out" >/dev/null || fail "the wake was not the rearm-resurface: $(cat "$out")"
  pass "a downtime episode with a queued row still wakes main"
}

test_rearm_resurface_still_wakes_for_an_open_decision() {
  local dir state out pid
  dir=$(make_case rearm-decision); state="$dir/state"; out="$dir/watch.out"
  enable_rearm_absorb "$dir"
  printf 'needs-decision [key=pick]: choose one\n' > "$state/held.status"
  SCRIPT_FILE="$state/held.status" in_wake_lib "$state" 'fm_wake_status_mark_current "$state" "$SCRIPT_FILE"' >/dev/null \
    || fail "could not prime the open decision"
  pending_downtime "$state"
  watch_bg "$state" "$dir/fakebin" "$out"; pid=$!
  wait_for_exit "$pid" 300 || { reap "$pid"; fail "an open decision behind a downtime episode no longer wakes"; }
  grep -Fx "check: rearm-resurface" "$out" >/dev/null || fail "the wake was not the rearm-resurface: $(cat "$out")"
  pass "a downtime episode that hides an open decision still wakes main"
}

test_drifted_reported_signature_heals_without_a_wake
test_emptied_marker_heals_only_with_independent_cursor_evidence
test_a_real_append_is_never_healed
test_replaced_unreadable_and_symlinked_files_still_report
test_killed_marker_writer_leaves_the_old_marker_whole
test_watcher_stays_quiet_on_a_replay_and_logs_the_component
test_watcher_still_wakes_on_a_real_append
test_watcher_logs_the_component_of_a_replay_it_must_queue
test_an_empty_episode_is_still_announced_without_the_opt_in
test_rearm_resurface_is_absorbed_when_nothing_is_queued
test_rearm_resurface_still_wakes_for_a_queued_row
test_rearm_resurface_still_wakes_for_an_open_decision
test_rearm_resurface_still_wakes_for_an_unread_note
test_rearm_resurface_still_wakes_after_a_crashed_predecessor
