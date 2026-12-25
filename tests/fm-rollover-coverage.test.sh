#!/usr/bin/env bash
# tests/fm-rollover-coverage.test.sh - the coverage report
# (bin/fm-rollover-coverage.sh) over fixture homes: every verdict, the stamp
# and its staleness, the JSON shape, and the one-line warning other scripts can
# print. fm-who is stubbed except in the last case; Herdr and Claude are stubs
# throughout, so no real session is read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-rollover-coverage)
REPORT="$ROOT/bin/fm-rollover-coverage.sh"
unset FM_HOME FM_MAIN_HOME FM_STATE_OVERRIDE FM_ROOT_OVERRIDE FM_CONFIG_OVERRIDE FM_SUPERVISION_MODEL \
  FM_GUARD_GRACE FM_POLL CLAUDE_CONFIG_DIR HERDR_SESSION HERDR_PANE_ID HERDR_ENV HERDR_TAB_ID \
  HERDR_WORKSPACE_ID HERDR_SOCKET_PATH FM_BACKEND_HERDR_BIN FM_BACKEND_HERDR_CLIENT_SESSION
export HOME="$TMP_ROOT/user-home"
mkdir -p "$HOME"

PIDS=''
stop_processes() {
  local pid
  for pid in $PIDS; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
}
trap 'stop_processes; fm_test_cleanup' EXIT

# ---------------------------------------------------------------- stubs

STUBS="$TMP_ROOT/stubs"
mkdir -p "$STUBS" "$TMP_ROOT/fake-harness"
# A process the lock checks read as a Claude harness. Not on PATH.
ln -s "$(command -v bash)" "$TMP_ROOT/fake-harness/claude"

# One Herdr session per file set in $FM_FAKE_HERDR: <name>.panes holds
# "<pane> <agent> <session-id>" lines, <name>.stopped marks a stopped server.
cat > "$STUBS/herdr" <<'SH'
#!/usr/bin/env bash
set -u
session='' args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --session) session=$2; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
printf '%s %s\n' "$session" "${args[*]}" >> "$FM_FAKE_HERDR/calls"
case "${args[0]:-} ${args[1]:-}" in
  'status --json')
    if [ -f "$FM_FAKE_HERDR/$session.stopped" ]; then echo '{"server":{"running":false}}'
    else echo '{"server":{"running":true}}'
    fi ;;
  'pane list')
    sep=''
    printf '{"result":{"panes":['
    while read -r pane agent sid; do
      printf '%s{"pane_id":"%s","tab_id":"w1:t1","workspace_id":"w1","agent":"%s","agent_status":"idle","agent_session":{"kind":"id","value":"%s"}}' \
        "$sep" "$pane" "$agent" "$sid"
      sep=,
    done < "$FM_FAKE_HERDR/$session.panes" 2>/dev/null
    printf ']}}\n' ;;
  *) echo '{"error":{"code":"unsupported"}}'; exit 1 ;;
esac
SH
cat > "$STUBS/claude" <<'SH'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "agents --json" ] || exit 1
cat "${CLAUDE_CONFIG_DIR:?}/agents.json" 2>/dev/null || echo '[]'
SH
cat > "$STUBS/fm-who" <<'SH'
#!/usr/bin/env bash
for role in "$@"; do :; done
[ -f "$FM_FAKE_WHO/$role.json" ] || { printf '{"schema":"fm-who.v1","outcome":"unknown"}\n'; exit 1; }
cat "$FM_FAKE_WHO/$role.json"
SH
chmod +x "$STUBS/herdr" "$STUBS/claude" "$STUBS/fm-who"

# ---------------------------------------------------------------- fixtures

WORLD='' MAIN=''
new_world() {  # <name>
  WORLD="$TMP_ROOT/$1"
  MAIN="$WORLD/main"
  mkdir -p "$MAIN/state" "$MAIN/config" "$MAIN/data" "$WORLD/who" "$WORLD/herdr" "$WORLD/claude"
}

# mate <id> <label> <herdr-session> [harness]: a second mate home and its record.
mate() {
  local home="$WORLD/$1"
  mkdir -p "$home/state" "$home/config"
  : > "$home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$home/.fm-secondmate-parent"
  fm_write_meta "$MAIN/state/$1.meta" "kind=secondmate" "home=$home" "leader_label=$2" \
    "harness=${4:-claude}" "backend=herdr" "herdr_session=$3" "window=$3:w1:p9"
}

# who <role> <session-id> <lock> <pid|-> <status|-> [consumer] [beacon-age]:
# what fm-who says. A status of "-" means no Claude process holds the session.
who() {
  local role=$1 sid=$2 lock=$3 pid=$4 status=$5 consumer=${6:-healthy} age=${7:-5}
  jq -n --arg sid "$sid" --arg lock "$lock" --arg pid "$pid" --arg status "$status" \
    --arg consumer "$consumer" --arg age "$age" --arg name "$role" --arg cfg "$WORLD/claude" '
    ($pid | if . == "-" then null else tonumber end) as $p
    | {schema: "fm-who.v1", session_id: $sid, pid: $p, session_name: $name,
       process: (if $status == "-" then null else {pid: $p, session_id: $sid, status: $status, config_dir: $cfg} end),
       readiness: {lock: {state: $lock, pid: $p},
         wake_consumer: {state: $consumer, reason: (if $consumer == "healthy" then "supervised" else "stale-beacon" end),
           beacon_age_seconds: ($age | tonumber)},
         posture: {state: "present"}}}' > "$WORLD/who/$role.json"
}

sleeper() {  # -> SLEEPER_PID
  sleep 600 >/dev/null 2>&1 &
  SLEEPER_PID=$!
  PIDS="$PIDS $SLEEPER_PID"
}

fake_claude() {  # -> SLEEPER_PID, a process that reads as a Claude harness
  "$TMP_ROOT/fake-harness/claude" -c 'sleep 600; :' >/dev/null 2>&1 &
  SLEEPER_PID=$!
  PIDS="$PIDS $SLEEPER_PID"
  sleep 0.3
}

pid_identity() {  # <pid>
  FM_HOME="$WORLD" STATE="$WORLD/identity-state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$1"
}

# claim <home> <session-id> <pid> [outcome]: the lock and the Stop hook's claim.
claim() {
  local state="$1/state"
  printf '%s\n' "$3" > "$state/.lock"
  printf '%s\n' "$2" > "$state/.lock-session"
  printf 'epoch=1 owner_pid=%s outcome=%s session_pid=%s owner_session_id=%s claude_session=%s\n%s\n\n' \
    "$3" "${4:-arming}" "$3" "$2" "$2" "$(pid_identity "$3")" > "$state/.claude-autoarm-epoch"
}

beat() {  # <home> <age-seconds>
  : > "$1/state/.last-watcher-beat"
  fm_touch_epoch $(($(date +%s) - $2)) "$1/state/.last-watcher-beat"
}

pane() {  # <herdr-session> <pane> <session-id> [agent]
  printf '%s %s %s\n' "$2" "${4:-claude}" "$3" >> "$WORLD/herdr/$1.panes"
}

gauge_hook() {  # <state-dir> <session-id> <tokens>
  mkdir -p "$1/ctx"
  printf '{"v":1,"source":"statusline","session_id":"%s","percent":42,"window":200000,"input_tokens":%s,"ts":%s}\n' \
    "$2" "$3" "$(date +%s)" > "$1/ctx/$2.json"
}

gauge_stop() {  # <state-dir> <session-id> <tokens>
  mkdir -p "$1/ctx"
  printf '{"v":1,"source":"stop","session_id":"%s","input_tokens":%s,"ts":%s}\n' \
    "$2" "$3" "$(date +%s)" > "$1/ctx/$2.stop.json"
}

# transcript <session-id> <cache-read-tokens> <age-seconds>: a one hour cache.
transcript() {
  local at dir="$WORLD/claude/projects/p"
  mkdir -p "$dir"
  at=$(jq -rn --argjson t $(($(date +%s) - $3)) '$t | todateiso8601')
  {
    printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"x"}}\n' "$at"
    printf '{"type":"assistant","timestamp":"%s","message":{"model":"m","usage":{"input_tokens":10,"cache_creation_input_tokens":990,"cache_read_input_tokens":%s,"cache_creation":{"ephemeral_1h_input_tokens":990,"ephemeral_5m_input_tokens":0}}}}\n' \
      "$at" "$2"
    printf '{"type":"assistant","isSidechain":true,"timestamp":"%s","message":{"model":"m","usage":{"input_tokens":7}}}\n' "$at"
  } > "$dir/$1.jsonl"
}

watching() {  # <home>: something under way there, so a loop is needed
  fm_write_meta "$1/state/job.meta" "kind=ship"
}

# queued <home> <age-seconds>: one record waiting in its wake queue.
queued() {
  printf '%s\t1\tcheck\tkey\tpayload\n' $(($(date +%s) - $2)) >> "$1/state/.wake-queue"
}

# leader <name> <session-id> <pane> [claim-outcome] [status] [herdr-session]: a
# running second mate with a claim, a heartbeat, a tab and a size. -> LEADER_HOME
leader() {
  local pid herdr=${6:-live}
  mate "secondmate-$1" "leader-$1" "$herdr"
  LEADER_HOME="$WORLD/secondmate-$1"
  sleeper; pid=$SLEEPER_PID
  claim "$LEADER_HOME" "$2" "$pid" "${4:-arming}"
  beat "$LEADER_HOME" 5
  who "leader-$1" "$2" held "$pid" "${5:-idle}"
  pane "$herdr" "$3" "$2"
  gauge_hook "$LEADER_HOME/state" "$2" 1000
}

run_report() {  # [args...]
  env PATH="$STUBS:$PATH" FM_MAIN_HOME="$MAIN" FM_COVERAGE_WHO="$STUBS/fm-who" \
    FM_FAKE_WHO="$WORLD/who" FM_FAKE_HERDR="$WORLD/herdr" FM_WHO_CLAUDE_CONFIG_DIRS="$WORLD/claude" \
    "$REPORT" "$@"
}

OUT=''
row() {  # <role> <jq-filter>
  printf '%s' "$OUT" | jq -r --arg role "$1" ".homes[] | select(.role == \$role) | $2"
}

# ---------------------------------------------------------------- the fleet

build_fleet() {
  local h pid
  new_world fleet

  sleeper; pid=$SLEEPER_PID
  claim "$MAIN" sid-main "$pid"
  beat "$MAIN" 5
  who big-boss sid-main held "$pid" idle
  fm_write_meta "$MAIN/state/.primary-control" "backend=herdr" "harness=claude" "herdr_session=live" \
    "window=live:w1:p9" "session_id=sid-main"
  pane live w1:p1 sid-main
  transcript sid-main 150000 600
  : > "$MAIN/config/rollover-primary-live"
  printf '# mates that roll\nsecondmate-alpha\n' > "$MAIN/config/rollover-live"

  # alpha: everything in place, size from the statusLine record.
  mate secondmate-alpha leader-alpha live
  h="$WORLD/secondmate-alpha"
  sleeper; pid=$SLEEPER_PID
  claim "$h" sid-alpha "$pid"
  beat "$h" 5
  who leader-alpha sid-alpha held "$pid" idle
  pane live w1:p2 sid-alpha
  gauge_hook "$h/state" sid-alpha 84000
  mkdir -p "$MAIN/state/rollover"
  printf 'ts=%s id=secondmate-alpha kind=secondmate outcome=restarted verify=pass pct=60 detail=ok\n' \
    $(($(date +%s) - 7200)) > "$MAIN/state/rollover/audit.log"

  # bravo: a fresh heartbeat, but the claim that would wake it has closed.
  mate secondmate-bravo leader-bravo live
  h="$WORLD/secondmate-bravo"
  sleeper; pid=$SLEEPER_PID
  claim "$h" sid-bravo "$pid" rewake
  watching "$h"
  beat "$h" 20
  who leader-bravo sid-bravo held "$pid" idle healthy 20
  pane live w1:p3 sid-bravo
  gauge_hook "$h/state" sid-bravo 90000

  # charlie: its Herdr session is not running.
  mate secondmate-charlie leader-charlie gone
  h="$WORLD/secondmate-charlie"
  sleeper; pid=$SLEEPER_PID
  claim "$h" sid-charlie "$pid"
  beat "$h" 5
  who leader-charlie sid-charlie held "$pid" idle
  : > "$WORLD/herdr/gone.stopped"
  gauge_stop "$h/state" sid-charlie 120000

  # delta: no size record and no transcript.
  mate secondmate-delta leader-delta live
  h="$WORLD/secondmate-delta"
  sleeper; pid=$SLEEPER_PID
  claim "$h" sid-delta "$pid"
  beat "$h" 5
  who leader-delta sid-delta held "$pid" idle
  pane live w1:p4 sid-delta

  # echo: nothing running.
  mate secondmate-echo leader-echo live
  who leader-echo sid-echo free - - down 90000

  # foxtrot: working right now, so no claim is open yet.
  mate secondmate-foxtrot leader-foxtrot live
  h="$WORLD/secondmate-foxtrot"
  sleeper; pid=$SLEEPER_PID
  claim "$h" sid-foxtrot "$pid" rewake
  beat "$h" 900
  who leader-foxtrot sid-foxtrot held "$pid" busy down 900
  pane live w1:p5 sid-foxtrot
  gauge_hook "$h/state" sid-foxtrot 50000

  # golf: a pi session.
  mate secondmate-golf leader-golf live pi
  h="$WORLD/secondmate-golf"
  sleeper; pid=$SLEEPER_PID
  printf '%s\n' "$pid" > "$h/state/.lock"
  who leader-golf sid-golf held "$pid" -

  # hotel: reopened, old heartbeat, stale lock, no Herdr server.
  mate secondmate-hotel leader-hotel gone
  h="$WORLD/secondmate-hotel"
  watching "$h"
  beat "$h" 84600
  who leader-hotel sid-hotel stale 999999 idle down 84600

  # india: known to the registry only. juliett: on another machine.
  mkdir -p "$WORLD/secondmate-india/state"
  {
    printf -- '- secondmate-india - registry only (home: %s; scope: x; projects: y; added 2026-12-01)\n' "$WORLD/secondmate-india"
    printf -- '- secondmate-juliett - elsewhere (host: box; root: /srv/fm; home: /srv/juliett; scope: x; projects: y; added 2026-12-01)\n'
    printf -- '- secondmate-alpha - listed twice (home: %s; scope: x; projects: y; added 2026-12-01)\n' "$WORLD/secondmate-alpha"
  } > "$MAIN/data/secondmates.md"
}

test_every_verdict() {
  local role
  assert_equals 11 "$(printf '%s' "$OUT" | jq '.homes | length')" "one row per home, the listed-twice one once"
  assert_equals covered "$(row big-boss .verdict)" "the main home has its loop, size and tab: $(row big-boss .)"
  assert_equals covered "$(row leader-alpha .verdict)" "alpha is covered: $(row leader-alpha .)"
  assert_equals deaf "$(row leader-bravo .verdict)" "a fresh heartbeat with no open claim is deaf: $(row leader-bravo .)"
  assert_contains "$(row leader-bravo .loop.reason)" "no Stop hook of this session is waiting" "the reason says why the heartbeat is not enough"
  assert_equals unreachable "$(row leader-charlie .verdict)" "no Herdr server means no tab: $(row leader-charlie .)"
  assert_equals "Herdr session gone is not running, so its tab cannot be read" "$(row leader-charlie .typed_line.reason)" "the typed-line reason"
  assert_equals unreadable "$(row leader-delta .verdict)" "no size reading: $(row leader-delta .)"
  assert_equals none "$(row leader-delta .size.source)" "its size source is none"
  assert_equals not-a-session "$(row leader-echo .verdict)" "a free lock and no process is no session"
  assert_equals null "$(row leader-echo .session.pid)" "a stale or free lock's pid is not reported"
  assert_equals covered "$(row leader-foxtrot .verdict)" "a session mid-turn is not called deaf: $(row leader-foxtrot .)"
  assert_equals mid-turn "$(row leader-foxtrot .loop.state)" "its loop state says mid-turn"
  assert_equals unreachable "$(row leader-golf .verdict)" "a pi session cannot be typed to: $(row leader-golf .)"
  assert_equals on "$(row leader-golf .loop.state)" "a pi session's live consumer counts"
  assert_contains "$(row leader-golf .typed_line.reason)" "it runs pi" "the reason names the harness"
  assert_equals "deaf unreachable unreadable" "$(row leader-hotel '.problems | join(" ")')" "every problem is listed, deaf first"
  assert_equals not-a-session "$(row secondmate-india .verdict)" "a registry-only home with no session: $(row secondmate-india .)"
  assert_equals unreadable "$(row secondmate-juliett .verdict)" "a remote home cannot be read"
  for role in leader-bravo leader-charlie leader-delta leader-echo leader-golf leader-hotel secondmate-juliett; do
    [ -n "$(row "$role" '.hint // empty')" ] || fail "$role has no what-to-do hint"
  done
  assert_equals null "$(row leader-alpha .hint)" "a covered home has no hint"
  pass "each home gets its verdict"
}

test_readings() {
  assert_equals "hook 84000" "$(row leader-alpha '"\(.size.source) \(.size.tokens)"')" "a statusLine record reads as the hook source"
  assert_equals "stop-record 120000" "$(row leader-charlie '"\(.size.source) \(.size.tokens)"')" "a Stop record alone reads as the Stop source"
  assert_equals "transcript 151000" "$(row big-boss '"\(.size.source) \(.size.tokens)"')" "without a record the main-thread usage line is read"
  assert_equals "1h true" "$(row big-boss '"\(.transcript.cache_kind) \(.transcript.cache_warm)"')" "cache kind and warmth"
  [ "$(row big-boss '.transcript.idle_seconds')" -ge 600 ] || fail "idle time comes from the last transcript entry"
  assert_equals null "$(row leader-alpha .transcript)" "no transcript, no idle or cache reading"
  assert_equals "true true current" "$(row big-boss '"\(.live_roll.on) \(.registered) \(.registration)"')" "the main home's switch and registration"
  assert_equals "parent" "$(row leader-alpha '.live_roll.by | join(" ")')" "alpha is in its parent's live list"
  assert_equals false "$(row leader-bravo .live_roll.on)" "bravo is not listed"
  assert_equals "restarted pass parent" "$(row leader-alpha '"\(.last_roll.outcome) \(.last_roll.verify) \(.last_roll.by)"')" "the last roll"
  assert_equals null "$(row leader-bravo .last_roll)" "no roll recorded"
  assert_no_grep "send-text" "$WORLD/herdr/calls" "the report typed nothing"
  assert_no_grep "send-keys" "$WORLD/herdr/calls" "the report pressed nothing"
  pass "size, transcript, switch and roll readings"
}

test_json_shape_and_stamp() {
  printf '%s' "$OUT" | jq -e '
    .schema == "fm-rollover-coverage.v1" and (.generated_at | type) == "number" and .stale_after_seconds == 900
    and .summary == {homes: 11, covered: 3, deaf: 2, unreachable: 2, unreadable: 2, "not-a-session": 2}
    and all(.homes[];
      (keys == ["hint","home","id","last_roll","live_roll","loop","problems","queue","registered","registration",
                "remote_host","role","session","size","transcript","typed_line","verdict"])
      and (.session | keys == ["harness","name","pid","running","session_id","status"])
      and (.loop | keys == ["consumer","needed","reason","state"])
      and (.size | keys == ["age_seconds","percent","source","tokens","window"])
      and (.typed_line | keys == ["reachable","reason"]))' >/dev/null || fail "the JSON shape changed: $OUT"
  assert_equals "$(printf '%s' "$OUT" | jq -S .)" "$(jq -S . "$MAIN/state/rollover/coverage.json")" "the stamp holds the same JSON"
  pass "the JSON shape, and the stamp holds it"
}

test_text_report() {
  local text
  text=$(run_report) || fail "the text report failed"
  assert_contains "$text" "11 homes:" "the summary line counts the homes"
  assert_contains "$text" "Timer: no run recorded." "no timer has run"
  assert_contains "$text" "leader-hotel: DEAF (also unreachable, unreadable)" "a row's verdict and the rest"
  assert_contains "$text" "typed:    no - Herdr session gone is not running" "why no line can be typed"
  assert_contains "$text" "  do:       " "a what-to-do line"
  pass "the text report"
}

test_stale_stamp() {
  local out rc old
  new_world stamp
  who big-boss sid-x free - - down 5
  out=$(run_report --check-stamp); rc=$?
  assert_equals 1 "$rc" "a missing stamp is not fresh"
  assert_contains "$out" "missing" "it says so"
  old=$(($(date +%s) - 7200))
  mkdir -p "$MAIN/state/rollover"
  printf '{"generated_at":%s,"timer":{"last_run_at":%s}}\n' "$old" "$old" > "$MAIN/state/rollover/coverage.json"
  out=$(run_report --check-stamp); rc=$?
  assert_equals 1 "$rc" "a two hour old timer run is stale"
  assert_contains "$out" "stale - the timer's last run" "it names the timer"
  out=$(run_report) || fail "a hand run failed"
  assert_contains "$out" "Timer: STOPPED? its last run was 2h00m ago." "a hand run shows the stopped timer"
  assert_equals "$old true" "$(jq -r '"\(.timer.last_run_at) \(.timer.stale)"' "$MAIN/state/rollover/coverage.json")" \
    "a hand run carries the timer's time forward"
  out=$(run_report --check-stamp); rc=$?
  assert_equals 1 "$rc" "a hand run does not make the stamp fresh"
  run_report --timer >/dev/null || fail "a timer run failed"
  out=$(run_report --check-stamp); rc=$?
  assert_equals 0 "$rc" "a timer run makes it fresh: $out"
  pass "a stale stamp shows that the timer stopped"
}

# off_line <home> [--mid-turn]: the warning as another script would call it.
off_line() {
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  env PATH="$STUBS:$PATH" FM_HOME="$1" STATE="$1/state" bash -c \
    '. "$1/bin/fm-rollover-coverage-lib.sh"; shift; fm_coverage_loop_off_line "$@"' _ "$ROOT" "$@"
}

test_warning_line() {
  local out rc home pid
  new_world warn
  home="$MAIN"
  out=$(off_line "$home"); rc=$?
  assert_equals 0 "$rc" "no session holding the lock is off"
  assert_contains "$out" "this home's supervision loop is off: this home's lock is not held (free)" "the line"
  fake_claude; pid=$SLEEPER_PID
  claim "$home" sid-warn "$pid" rewake
  beat "$home" 10
  out=$(off_line "$home"); rc=$?
  assert_equals "1 " "$rc $out" "a Claude home with nothing to watch arms no loop, so nothing is off"
  watching "$home"
  out=$(off_line "$home"); rc=$?
  assert_equals 0 "$rc" "a held lock, a fresh beat and no open claim is off: $out"
  assert_contains "$out" "no Stop hook of this session is waiting" "the reason"
  out=$(off_line "$home" --mid-turn); rc=$?
  assert_equals "1 " "$rc $out" "inside a turn a fresh heartbeat keeps it quiet"
  beat "$home" 4000
  out=$(off_line "$home" --mid-turn); rc=$?
  assert_equals 0 "$rc" "inside a turn a stale heartbeat still warns"
  claim "$home" sid-warn "$pid"
  beat "$home" 10
  out=$(off_line "$home"); rc=$?
  assert_equals "1 " "$rc $out" "an open claim prints nothing"
  pass "the one-line warning"
}

# What a heartbeat hides: an idle session with no open claim, records it has not
# read, and a tab in a Herdr session that is not running.
test_idle_flags() {
  local text
  new_world flags
  who big-boss sid-main free - - down 90000
  leader deaf sid-deaf w1:p1 rewake; watching "$LEADER_HOME"
  leader nowork sid-nowork w1:p2 rewake
  leader unread sid-unread w1:p3; watching "$LEADER_HOME"; queued "$LEADER_HOME" 660
  leader recent sid-recent w1:p4; watching "$LEADER_HOME"; queued "$LEADER_HOME" 300
  leader busy sid-busy w1:p5 rewake busy; watching "$LEADER_HOME"; queued "$LEADER_HOME" 660
  leader away sid-away w1:p6; watching "$LEADER_HOME"; queued "$LEADER_HOME" 660
  : > "$LEADER_HOME/state/.afk"
  leader silent sid-silent w1:p7 rewake -; watching "$LEADER_HOME"; queued "$LEADER_HOME" 660
  leader both sid-both w1:p8 rewake; watching "$LEADER_HOME"; queued "$LEADER_HOME" 660
  leader stopped sid-stopped w1:p9 arming idle gone; watching "$LEADER_HOME"
  : > "$WORLD/herdr/gone.stopped"
  # One home's review-only posture says nothing about another home.
  : > "$MAIN/config/review-only"

  OUT=$(run_report --json) || fail "the report failed"
  assert_equals "deaf deaf" "$(row leader-deaf '"\(.verdict) \(.problems | join(" "))"')" \
    "idle with no open claim is deaf, whatever the main home's posture: $(row leader-deaf .)"
  assert_equals "covered not-needed false" "$(row leader-nowork '"\(.verdict) \(.loop.state) \(.loop.needed)"')" \
    "nothing to watch needs no loop: $(row leader-nowork .)"
  assert_equals "unread unread on 1" "$(row leader-unread '"\(.verdict) \(.problems | join(" ")) \(.loop.state) \(.queue.count)"')" \
    "a record left over ten minutes on an idle session is unread: $(row leader-unread .)"
  [ "$(row leader-unread .queue.oldest_age_seconds)" -ge 660 ] || fail "the oldest record's age is reported"
  assert_equals "covered 1" "$(row leader-recent '"\(.verdict) \(.queue.count)"')" "a newer record is not unread yet"
  assert_equals "covered mid-turn" "$(row leader-busy '"\(.verdict) \(.loop.state)"')" "a busy session is neither deaf nor unread"
  assert_equals "deaf" "$(row leader-away '.problems | join(" ")')" "away mode is judged by its daemon, never called unread"
  assert_equals "deaf" "$(row leader-silent '.problems | join(" ")')" "an unknown state is not called unread"
  assert_contains "$(row leader-silent .loop.reason)" "does not say whether it is idle" "the reason says the state is unknown"
  assert_equals "deaf unread" "$(row leader-both '.problems | join(" ")')" "deaf comes before unread"
  assert_equals unreachable "$(row leader-stopped .verdict)" "a stopped Herdr session: $(row leader-stopped .)"
  assert_contains "$(row leader-unread .hint)" "idle with records waiting" "the unread hint"
  text=$(run_report) || fail "the text report failed"
  assert_contains "$text" "leader-unread: UNREAD" "the text verdict"
  assert_contains "$text" "queued:   1 record(s), the oldest" "the text queue line"
  pass "deaf, unread and unreachable leaders are flagged"
}

# A home that moved to another Herdr session is found by its own registration,
# while its parent's record still names the stopped one.
test_own_registration_first() {
  new_world moved
  who big-boss sid-main free - - down 90000
  leader moved sid-moved w1:p1 arming idle gone; watching "$LEADER_HOME"
  pane live w1:p2 sid-moved
  fm_write_meta "$LEADER_HOME/state/.primary-control" "backend=herdr" "harness=claude" \
    "herdr_session=live" "window=live:w1:p2" "session_id=sid-moved"
  # A registration of an earlier session still says which Herdr session to look
  # in; the tab there is proven by the running session's id.
  leader earlier sid-earlier w1:p3 arming idle gone; watching "$LEADER_HOME"
  pane live w1:p4 sid-earlier
  fm_write_meta "$LEADER_HOME/state/.primary-control" "backend=herdr" "harness=claude" \
    "herdr_session=live" "window=live:w1:p4" "session_id=sid-before"
  # A registration naming a stopped Herdr session leaves the parent's record.
  leader left sid-left w1:p5 arming idle gone; watching "$LEADER_HOME"
  fm_write_meta "$LEADER_HOME/state/.primary-control" "backend=herdr" "harness=claude" \
    "herdr_session=older" "window=older:w1:p6" "session_id=sid-left"
  : > "$WORLD/herdr/gone.stopped"
  : > "$WORLD/herdr/older.stopped"

  OUT=$(run_report --json) || fail "the report failed"
  assert_equals "covered current true" "$(row leader-moved '"\(.verdict) \(.registration) \(.typed_line.reachable)"')" \
    "the registration whose Herdr session runs wins: $(row leader-moved .)"
  assert_equals "covered other-session true" "$(row leader-earlier '"\(.verdict) \(.registration) \(.typed_line.reachable)"')" \
    "an earlier session's registration still finds the tab: $(row leader-earlier .)"
  assert_equals "Herdr session gone is not running, so its tab cannot be read" "$(row leader-left .typed_line.reason)" \
    "a stopped one leaves the parent's record: $(row leader-left .)"
  pass "a home's own registration is read first while its Herdr session runs"
}

# With nothing to watch there is no loop, so a home's own roll pass never runs.
# That matters only when its own live switch is the one that covers it.
test_own_pass_idle() {
  local text
  new_world ownpass
  who big-boss sid-main free - - down 90000
  leader lone sid-lone w1:p1 rewake
  : > "$LEADER_HOME/config/rollover-primary-live"
  : > "$LEADER_HOME/config/rollover-primary-leader"
  leader parented sid-parented w1:p2 rewake
  : > "$LEADER_HOME/config/rollover-primary-live"
  : > "$LEADER_HOME/config/rollover-primary-leader"
  printf 'secondmate-parented\n' > "$MAIN/config/rollover-live"
  leader working sid-working w1:p3; watching "$LEADER_HOME"
  : > "$LEADER_HOME/config/rollover-primary-live"
  : > "$LEADER_HOME/config/rollover-primary-leader"

  OUT=$(run_report --json) || fail "the report failed"
  assert_equals "own-pass-idle own-pass-idle not-needed own" \
    "$(row leader-lone '"\(.verdict) \(.problems | join(" ")) \(.loop.state) \(.live_roll.by | join(" "))"')" \
    "its own switch is the only one and no pass runs: $(row leader-lone .)"
  assert_contains "$(row leader-lone .hint)" "its own roll pass does not run" "the hint says why"
  assert_equals "covered not-needed parent own" \
    "$(row leader-parented '"\(.verdict) \(.loop.state) \(.live_roll.by | join(" "))"')" \
    "a parent's live list still reaches it: $(row leader-parented .)"
  assert_equals "covered on" "$(row leader-working '"\(.verdict) \(.loop.state)"')" \
    "with something to watch its own pass runs: $(row leader-working .)"
  text=$(run_report) || fail "the text report failed"
  assert_contains "$text" "leader-lone: OWN-PASS-IDLE" "the text verdict"
  assert_contains "$text" "1 own-pass-idle" "the summary counts it"
  pass "a home whose own roll pass cannot run is not called covered"
}

# The real fm-who over a stub Claude listing, so its JSON and the report's
# reading of it cannot drift apart.
test_real_who() {
  local pid home
  new_world real
  mate secondmate-kilo leader-kilo live
  home="$WORLD/secondmate-kilo"
  fake_claude; pid=$SLEEPER_PID
  claim "$home" sid-kilo "$pid"
  beat "$home" 5
  printf '[{"pid":%s,"sessionId":"sid-kilo","kind":"interactive","status":"idle","name":"kilo-session"}]\n' \
    "$pid" > "$WORLD/claude/agents.json"
  pane live w1:p1 sid-kilo
  gauge_hook "$home/state" sid-kilo 30000
  OUT=$(env PATH="$STUBS:$PATH" FM_MAIN_HOME="$MAIN" FM_FAKE_HERDR="$WORLD/herdr" \
    FM_WHO_CLAUDE_CONFIG_DIRS="$WORLD/claude" "$REPORT" --json) || fail "the report failed over the real fm-who"
  assert_equals covered "$(row leader-kilo .verdict)" "covered through the real fm-who: $(row leader-kilo .)"
  assert_equals "$pid sid-kilo kilo-session idle claude" \
    "$(row leader-kilo '.session | "\(.pid) \(.session_id) \(.name) \(.status) \(.harness)"')" "the session fields"
  assert_equals not-a-session "$(row big-boss .verdict)" "nothing holds the main home"
  pass "the real fm-who feeds the report"
}

build_fleet
OUT=$(run_report --json) || fail "the report failed"
test_every_verdict
test_readings
test_json_shape_and_stamp
test_text_report
test_stale_stamp
test_warning_line
test_idle_flags
test_own_registration_first
test_own_pass_idle
test_real_who
