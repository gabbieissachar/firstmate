#!/usr/bin/env bash
# fm-rollover.sh - automatic context rollover for Claude second mates: when a
# session's context passes its threshold, ask it to persist everything it
# holds only in conversation, wait for its own answer, restart it, and check
# that the successor came up with its memory and pointer document.
#
# Usage: fm-rollover.sh tick
#        fm-rollover.sh check <id>
#        fm-rollover.sh roll <id>
#        fm-rollover.sh gate <id> --corr <corr-id> --handoff <path>
#
# tick   One pass over this home's sessions; bin/fm-watch.sh runs it detached
#        every FM_ROLLOVER_SECS. It judges each session and appends a line to
#        state/rollover/log whenever that session's verdict changes. In
#        dry-run, the default, an eligible session is only logged with what a
#        roll would do and nothing is sent or restarted. In live mode it
#        starts one detached `roll` for an eligible session, at most one roll
#        per home at a time.
# check  Prints one session's verdict and exits 0 only when it is eligible.
#        Read-only.
# roll   One session's whole rollover. It judges the session again, records
#        the attempt, and runs bin/fm-secondmate-restart.sh --rollover, which
#        sends the marked request, waits for the session's own correlated
#        answer, and relaunches only after `gate` passes. It then checks the
#        successor, writes one audit record, and queues one `check:` wake
#        that tells firstmate to give the captain a one-line notice.
# gate   The pre-restart gate fm-secondmate-restart.sh --rollover runs between
#        the first correlated answer and the relaunch. The session's latest
#        correlated line is its answer: blocked, needs-decision, or failed
#        refuses; done passes only with a non-empty pointer document that
#        names every uncommitted path in the home; anything else is waited
#        on. With a done answer it re-reads the quiet-state checks below until
#        all hold. Every wait is bounded by FM_ROLLOVER_IDLE_WAIT, and the off
#        switch refuses at any point. The restart then follows a trusted idle
#        read immediately: bin/fm-control.sh relaunch interrupts a busy agent,
#        so never-mid-turn is this caller's job.
#
# Scope: Claude second mates of this home. This home's own session (the
# primary, rollover step D, or a secondmate home's own session, which its
# parent rolls), crewmates and scouts (step E), other harnesses (Pi and Codex
# are deferred), and remote second mates (their busy-state and gauge records
# are not readable here) are skipped with a logged reason.
#
# Eligibility, every item of which must hold:
#   - the session's context is at or above `threshold` percent of its own
#     window, read from the gauge records (bin/fm-ctx-gauge.sh session) of
#     the session named in <home>/state/.lock-session; unknown never passes;
#   - restart-floor guard: its input-side tokens are at least twice `floor`,
#     so a roll at least halves its context. A fresh Claude session starts at
#     about 72k to 87k tokens, which is 36 to 44 percent of a 200k window, so a
#     percent alone would roll a small-window session into a loop;
#   - at least `min-interval` seconds since its last attempt, and fewer than
#     `daily-cap` attempts in the last 24 hours. An attempt is every roll that
#     sent the request, restarted or not, because the stow is the cost;
#   - the host's 1-minute load average is at or below `max-load`;
#   - quiet state: trusted busy-state idle (bin/fm-busy-lib.sh; unknown or a
#     dead endpoint is never idle), exactly 0 background tasks in its Stop
#     record (unknown fails), no non-terminal child (every task record in its
#     home has a done or failed latest status), no open decision on its
#     parent status log, which also carries every captain hold it placed
#     (bin/fm-captain-hold.sh publishes them there), and no open pending reply;
#   - a clean home, or one whose uncommitted paths the pointer document names
#     (the request lists them and `gate` checks them).
#
# Switches and tunables, all local to this home and never inherited
# (docs/configuration.md "Context rollover" owns the operator contract):
#   config/rollover-off   any presence stops every roll, including one under
#                         way before it sends its request or restarts.
#   config/rollover-live  a regular file enables live rolling; empty, it
#                         covers every eligible session, and with session ids
#                         listed one per line it covers only those. Absent
#                         means dry-run. Nothing in firstmate creates it.
#   config/rollover       optional tunables, one per line: `<key> <value>`, or
#                         `<key> <session-id> <value>` for one session, which
#                         wins. Keys: threshold (percent, 1-100, default 35),
#                         floor (tokens, default 87000), min-interval (seconds,
#                         default 7200), daily-cap (default 4), and max-load
#                         (all sessions only, default 8 per CPU). Blank lines
#                         and lines starting with # are skipped. Anything else
#                         stops every roll until it is fixed.
#
# Records, under state/rollover/:
#   log            decision log: one line per verdict change and per roll step.
#   audit.log      one key=value line per roll attempt, written when it ends.
#   <id>.attempts  epoch of every attempt; min-interval and daily-cap read it.
#   <id>.verdict   the verdict last logged, numbers aside, so an unchanged one
#                  stays quiet.
#   .rolling/      the one-roll-per-home lock, holding the roller's pid.
# In the mate's home: data/handoffs/<UTC>.md is the pointer document,
# data/handoffs/<UTC>.verify the successor's quotes, and state/.pending-handoff
# names the pointer document while a roll is under way; bin/fm-session-start.sh
# prints it as the digest's first line. A roll removes the marker when it ends.
#
# Successor check: after the restart, the new session must take the helm (a
# new id in <home>/state/.lock-session with its session start recorded
# complete), then answer a marked request by writing the .verify file from its
# session-start output alone: the pointer document path the digest named, and
# the last non-empty line of data/learnings.md and data/captain.md (ABSENT for
# a missing file). Memory prints last in the digest, so those lines are the
# first thing a truncated hook output loses. Firstmate plants a distinctive
# last line in each for a proof run.
#
# Failure rule: a session that does not answer the request is never restarted.
# Its notice tells firstmate to hand it to stuck-crewmate-recovery and tell the
# captain. Every other refusal leaves the agent running and says why.
#
# Environment knobs (seconds):
#   FM_ROLLOVER_IDLE_WAIT    gate's wait for the done answer and quiet state (600)
#   FM_ROLLOVER_VERIFY_WAIT  wait for the successor's helm and its answer (1200)
#   FM_ROLLOVER_POLL         poll interval for both waits (5)
#   FM_SECONDMATE_PERSIST_WAIT bounds the persist answer (fm-secondmate-restart.sh)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
RDIR="$STATE/rollover"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  tick|check|roll|gate) ;;
  *) usage >&2; exit 2 ;;
esac

# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

IDLE_WAIT=${FM_ROLLOVER_IDLE_WAIT:-600}
VERIFY_WAIT=${FM_ROLLOVER_VERIFY_WAIT:-1200}
POLL=${FM_ROLLOVER_POLL:-5}
case "$IDLE_WAIT" in ''|*[!0-9]*) IDLE_WAIT=600 ;; esac
case "$VERIFY_WAIT" in ''|*[!0-9]*) VERIFY_WAIT=1200 ;; esac
case "$POLL" in ''|*[!0-9]*|0) POLL=5 ;; esac

now() { date +%s; }

# One line, no tabs or newlines, for the log, the audit record, and wakes.
one_line() {
  printf '%s' "$1" | LC_ALL=C tr '\t\r\n' '   ' | cut -c1-600
}

rlog() {  # <id> <text>
  mkdir -p "$RDIR" 2>/dev/null || return 0
  printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$(one_line "$2")" >> "$RDIR/log" 2>/dev/null || true
}

# Log <code>: <detail> only when it differs, numbers aside, from the verdict
# last logged for <id>, so a pass every few minutes stays quiet while only the
# gauge moves, yet a new reason is always logged.
rlog_verdict() {  # <id> <code> <detail>
  local f="$RDIR/$1.verdict" key
  key=$(one_line "$2: $3" | tr -d '0-9')
  [ "$(cat "$f" 2>/dev/null)" = "$key" ] && return 0
  mkdir -p "$RDIR" 2>/dev/null || return 0
  printf '%s\n' "$key" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  rlog "$1" "$2: $3"
}

# Keep the decision log bounded: past 512 KiB, keep its last 2000 lines.
rotate_log() {
  local f="$RDIR/log" size
  [ -f "$f" ] || return 0
  size=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$size" -gt 524288 ] || return 0
  tail -n 2000 "$f" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f"
}

# --- switches and tunables -------------------------------------------------

off_switch() {
  [ -e "$CONFIG/rollover-off" ] || [ -L "$CONFIG/rollover-off" ]
}

# 0 when config/rollover-live enables live rolling for <id>.
live_for() {  # <id>
  local f="$CONFIG/rollover-live" line listed=0
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    case "$line" in ''|'#'*) continue ;; esac
    listed=1
    [ "$line" = "$1" ] && return 0
  done < "$f"
  [ "$listed" -eq 0 ]
}

live_summary() {
  local f="$CONFIG/rollover-live" ids
  [ -f "$f" ] && [ ! -L "$f" ] || { printf 'dry-run: config/rollover-live is absent, so nothing is sent or restarted'; return; }
  ids=$(sed 's/[[:space:]]//g; /^$/d; /^#/d' "$f" | paste -sd ',' -)
  if [ -n "$ids" ]; then
    printf 'live for %s; every other session is dry-run' "$ids"
  else
    printf 'live for every eligible session'
  fi
}

CONF_ERR=
CONF_LINES=
conf_load() {
  local f="$CONFIG/rollover" line key a b c n=0
  CONF_ERR=
  CONF_LINES=
  [ -e "$f" ] || [ -L "$f" ] || return 0
  if [ ! -f "$f" ] || [ -L "$f" ] || [ ! -r "$f" ]; then
    CONF_ERR="config/rollover is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    key='' a='' b='' c=''
    read -r key a b c <<EOF
$line
EOF
    case "$key" in ''|'#'*) continue ;; esac
    if [ -n "$c" ] || [ -z "$a" ]; then
      CONF_ERR="config/rollover line $n is not '<key> [<session-id>] <value>'"
      return 1
    fi
    if [ -z "$b" ]; then b=$a; a='*'; fi
    case "$a" in '*') ;; *[!A-Za-z0-9._-]*) CONF_ERR="config/rollover line $n names an invalid session id"; return 1 ;; esac
    case "$b" in ''|*[!0-9]*) CONF_ERR="config/rollover line $n: '$b' is not a non-negative integer"; return 1 ;; esac
    b=$((10#$b))
    case "$key" in
      threshold) { [ "$b" -ge 1 ] && [ "$b" -le 100 ]; } || { CONF_ERR="config/rollover line $n: threshold must be 1 to 100"; return 1; } ;;
      daily-cap) [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: daily-cap must be at least 1"; return 1; } ;;
      max-load)
        [ "$a" = '*' ] || { CONF_ERR="config/rollover line $n: max-load applies to every session"; return 1; }
        [ "$b" -ge 1 ] || { CONF_ERR="config/rollover line $n: max-load must be at least 1"; return 1; }
        ;;
      floor|min-interval) ;;
      *) CONF_ERR="config/rollover line $n: unknown key '$key'"; return 1 ;;
    esac
    CONF_LINES="$CONF_LINES$key	$a	$b
"
  done < "$f"
  return 0
}

conf_get() {  # <key> <id> <default>
  local v
  v=$(printf '%s' "$CONF_LINES" | awk -F '\t' -v k="$1" -v id="$2" '
    $1 == k && $2 == id { s = $3 } $1 == k && $2 == "*" { g = $3 }
    END { if (s != "") print s; else if (g != "") print g }')
  printf '%s' "${v:-$3}"
}

ncpu() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)
  case "$n" in ''|*[!0-9]*|0) n=1 ;; esac
  printf '%s' "$n"
}

load_1m() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_ROLLOVER_TEST_LOAD:-}" ]; then
    printf '%s' "$FM_ROLLOVER_TEST_LOAD"
  elif [ -r /proc/loadavg ]; then
    awk '{ print $1; exit }' /proc/loadavg
  else
    sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1; exit }'
  fi
}

# --- attempt ledger and the one-roll lock -------------------------------------

attempts_file() { printf '%s/%s.attempts' "$RDIR" "$1"; }

record_attempt() {  # <id>
  mkdir -p "$RDIR" && now >> "$(attempts_file "$1")"
}

# Prints "<last-attempt-epoch> <attempts-in-last-24h>"; nonzero when unreadable.
attempt_stats() {  # <id>
  local f
  f=$(attempts_file "$1")
  [ -e "$f" ] || { printf '0 0'; return 0; }
  [ -f "$f" ] && [ -r "$f" ] || return 1
  awk -v now="$(now)" '/^[0-9]+$/ { if ($1 > last) last = $1; if (now - $1 < 86400) n++ }
    END { printf "%d %d", last, n }' "$f"
}

ROLL_LOCK="$RDIR/.rolling"
ROLL_LOCK_HELD=0
# The lock outlives no roll: a holder whose pid is gone, or one older than any
# roll can last, is reclaimed.
roll_running() {
  local pid age
  [ -d "$ROLL_LOCK" ] || return 1
  pid=$(cat "$ROLL_LOCK/pid" 2>/dev/null || true)
  age=$(fm_path_age "$ROLL_LOCK")
  if [ -z "$pid" ]; then
    [ "$age" -lt 60 ]
    return
  fi
  kill -0 "$pid" 2>/dev/null && [ "$age" -lt 14400 ]
}

roll_lock_take() {
  mkdir -p "$RDIR" || return 1
  if ! mkdir "$ROLL_LOCK" 2>/dev/null; then
    roll_running && return 1
    rm -rf -- "$ROLL_LOCK"
    mkdir "$ROLL_LOCK" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$ROLL_LOCK/pid"
  ROLL_LOCK_HELD=1
}

roll_lock_release() {
  [ "$ROLL_LOCK_HELD" = 1 ] || return 0
  rm -rf -- "$ROLL_LOCK"
  ROLL_LOCK_HELD=0
}

# --- judging one session --------------------------------------------------------

# judge <id> fills RV_CODE (eligible, skip, or ineligible) and RV_DETAIL, and
# for a local Claude second mate RV_HOME, RV_SID, RV_PCT, RV_TOKENS, RV_WINDOW,
# RV_BG, and RV_DIRTY (its uncommitted paths, one per line).
RV_CODE='' RV_DETAIL='' RV_HOME='' RV_SID='' RV_PCT='' RV_TOKENS='' RV_WINDOW='' RV_BG='' RV_DIRTY=''
rv() { RV_CODE=$1; RV_DETAIL=$2; }

judge_scope() {  # <id>
  local id=$1 meta="$STATE/$1.meta" kind harness
  RV_HOME='' RV_SID='' RV_PCT='' RV_TOKENS='' RV_WINDOW='' RV_BG='' RV_DIRTY=''
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    rv skip "no task record for $id in this home"; return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  harness=$(fm_meta_get "$meta" harness)
  case "$kind" in
    secondmate) ;;
    ''|ship|scout) rv skip "crewmates and scouts are rolled in rollover step E, which is not built"; return 1 ;;
    *) rv skip "kind '$kind' is not rolled"; return 1 ;;
  esac
  case "$harness" in
    claude*) ;;
    *) rv skip "only Claude sessions roll for now; '${harness:-unknown}' is deferred"; return 1 ;;
  esac
  if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    rv skip "a remote second mate's busy-state and gauge are not readable from this home"; return 1
  fi
  RV_HOME=$(fm_meta_get "$meta" home)
  if [ -z "$RV_HOME" ] || [ ! -d "$RV_HOME" ] || [ "$(cat "$RV_HOME/.fm-secondmate-home" 2>/dev/null)" != "$id" ]; then
    rv ineligible "its record names no seeded home of its own"; return 1
  fi
  return 0
}

judge_context() {  # <id>
  local id=$1 threshold floor ctx src pct
  threshold=$(conf_get threshold "$id" 35)
  floor=$(conf_get floor "$id" 87000)
  RV_SID=$(sed -n '1p' "$RV_HOME/state/.lock-session" 2>/dev/null)
  case "$RV_SID" in
    ''|*[!A-Za-z0-9_-]*) RV_SID=; rv ineligible "its session id is unknown (no <home>/state/.lock-session)"; return 1 ;;
  esac
  ctx=$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$STATE" "$RV_SID" 2>/dev/null) || ctx=
  IFS=$'\t' read -r src pct RV_TOKENS RV_WINDOW RV_BG <<EOF
$(printf '%s' "$ctx" | jq -r '[(.source // "-"), (.percent // "-"), (.input_tokens // "-"), (.window // "-"), (.background_tasks // "-")] | map(tostring) | @tsv' 2>/dev/null)
EOF
  [ "$src" != - ] && [ -n "$src" ] || { rv ineligible "no gauge record for session $RV_SID, so its context is unknown"; return 1; }
  if [ "$pct" = - ] || [ "$RV_WINDOW" = - ] || [ "$RV_TOKENS" = - ]; then
    rv ineligible "its context is unknown (gauge percent, window, or tokens missing)"; return 1
  fi
  RV_PCT=$(awk -v p="$pct" 'BEGIN { printf "%d", p + 0.5 }')
  if ! awk -v p="$pct" -v t="$threshold" 'BEGIN { exit !(p + 0 >= t + 0) }'; then
    rv ineligible "context ${RV_PCT}% of its $RV_WINDOW window is below the ${threshold}% threshold"; return 1
  fi
  if [ "$RV_TOKENS" -lt $((2 * floor)) ]; then
    rv ineligible "its $RV_TOKENS tokens are under twice the $floor-token restart floor, so a roll would not halve its context"; return 1
  fi
  return 0
}

judge_pacing() {  # <id>
  local id=$1 interval cap stats last n max load
  interval=$(conf_get min-interval "$id" 7200)
  cap=$(conf_get daily-cap "$id" 4)
  stats=$(attempt_stats "$id") || { rv ineligible "its attempt ledger is unreadable"; return 1; }
  last=${stats% *} n=${stats#* }
  if [ "$last" -gt 0 ] && [ $(( $(now) - last )) -lt "$interval" ]; then
    rv ineligible "its last attempt was $(( $(now) - last ))s ago, under the ${interval}s minimum interval"; return 1
  fi
  if [ "$n" -ge "$cap" ]; then
    rv ineligible "it reached the daily cap of $cap attempts in 24 hours"; return 1
  fi
  max=$(conf_get max-load '*' $(( 8 * $(ncpu) )))
  load=$(load_1m)
  case "$load" in ''|*[!0-9.]*) rv ineligible "the host load average is unreadable"; return 1 ;; esac
  if ! awk -v l="$load" -v m="$max" 'BEGIN { exit !(l + 0 <= m + 0) }'; then
    rv ineligible "host 1-minute load $load is above the $max load bound"; return 1
  fi
  return 0
}

# The quiet-state checks, shared by tick and gate.
judge_quiet() {  # <id>
  local id=$1 meta="$STATE/$1.meta" busy child line verb open
  busy=$(fm_busy_classify_live "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" \
    "$(fm_meta_get "$meta" harness)" "$id" "$STATE" 2>/dev/null) || busy=
  case "$busy" in
    idle\ *) ;;
    *) rv ineligible "busy-state is '${busy:-unknown}', and only a trusted idle may roll"; return 1 ;;
  esac
  [ -n "$RV_SID" ] || RV_SID=$(sed -n '1p' "$RV_HOME/state/.lock-session" 2>/dev/null)
  case "$RV_SID" in ''|*[!A-Za-z0-9_-]*) rv ineligible "its session id is unknown"; return 1 ;; esac
  RV_BG=$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$STATE" "$RV_SID" 2>/dev/null | jq -r '.background_tasks // "-"' 2>/dev/null)
  if [ "$RV_BG" != 0 ]; then
    rv ineligible "its background tasks are '${RV_BG:--}' (the Stop record must show exactly 0)"; return 1
  fi
  if [ ! -d "$RV_HOME/state" ] || [ ! -r "$RV_HOME/state" ]; then
    rv ineligible "its home's task records are unreadable"; return 1
  fi
  for child in "$RV_HOME/state"/*.meta; do
    [ -e "$child" ] || continue
    child=${child##*/}
    child=${child%.meta}
    line=$(last_status_line "$RV_HOME/state/$child.status")
    status_line_verb "$line" verb
    case "$verb" in
      done|failed) ;;
      *) rv ineligible "its child task $child is still under way (latest status: ${verb:-none})"; return 1 ;;
    esac
  done
  open=$(status_open_decisions "$STATE/$id.status")
  if [ -n "$open" ]; then
    rv ineligible "it has an open decision or captain hold on its status log (key ${open%%	*})"; return 1
  fi
  if fm_pending_reply_task_has_open "$STATE" "$id"; then
    rv ineligible "it owes an open pending reply"; return 1
  fi
  return 0
}

judge() {  # <id>
  local id=$1
  judge_scope "$id" || return 1
  judge_context "$id" || return 1
  judge_pacing "$id" || return 1
  judge_quiet "$id" || return 1
  if ! RV_DIRTY=$(git -C "$RV_HOME" status --porcelain 2>/dev/null | cut -c4-); then
    rv ineligible "its home's uncommitted changes cannot be read"; return 1
  fi
  if [ -n "$RV_DIRTY" ]; then
    rv eligible "context ${RV_PCT}% ($RV_TOKENS of $RV_WINDOW tokens), idle, nothing in flight; its home has $(printf '%s\n' "$RV_DIRTY" | grep -c .) uncommitted paths its pointer document must name"
  else
    rv eligible "context ${RV_PCT}% ($RV_TOKENS of $RV_WINDOW tokens), idle, nothing in flight"
  fi
  return 0
}

# --- tick ----------------------------------------------------------------------

start_roll() {  # <id>
  local monitor_was_on=0
  case $- in *m*) monitor_was_on=1 ;; esac
  # Its own process group and nohup, so the roll outlives this pass and the
  # watcher cycle that started it; a roll waits many minutes on the session.
  set -m 2>/dev/null || true
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    nohup "$SCRIPT_DIR/fm-rollover.sh" roll "$1" >/dev/null 2>&1 </dev/null &
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
}

cmd_tick() {
  local meta id started=0 own
  mkdir -p "$RDIR" || return 1
  rotate_log
  if off_switch; then
    rlog_verdict home off "config/rollover-off is present, so no session is rolled"
    return 0
  fi
  if ! conf_load; then
    rlog_verdict home config-error "$CONF_ERR; no session is rolled until it is fixed"
    return 0
  fi
  rlog_verdict home on "$(live_summary)"
  own=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null)
  if [ -n "$own" ]; then
    if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
      rlog_verdict self skip "this secondmate home's own session is rolled by its parent home"
    else
      rlog_verdict self skip "the primary session is rolled by hand until rollover step D"
    fi
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    judge "$id"
    if [ "$RV_CODE" != eligible ]; then
      rlog_verdict "$id" "$RV_CODE" "$RV_DETAIL"
      continue
    fi
    if ! live_for "$id"; then
      rlog_verdict "$id" dry-run "would roll: $RV_DETAIL; it would be asked for its pointer document and the whole stow, restarted through fm-secondmate-restart.sh after its own answer, and its successor checked; nothing was sent"
      continue
    fi
    if [ "$started" -eq 1 ] || roll_running; then
      rlog_verdict "$id" waiting "eligible, but another roll in this home is under way"
      continue
    fi
    rlog_verdict "$id" rolling "starting a live roll: $RV_DETAIL"
    start_roll "$id"
    started=1
  done
  return 0
}

cmd_check() {  # <id>
  local id=${1:-}
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: check needs a task id" >&2; exit 2 ;; esac
  if off_switch; then echo "off: config/rollover-off is present"; exit 1; fi
  conf_load || { echo "config-error: $CONF_ERR"; exit 1; }
  judge "$id"
  if [ "$RV_CODE" = eligible ] && ! live_for "$id"; then
    printf 'eligible: %s (dry-run: config/rollover-live does not cover it)\n' "$RV_DETAIL"
  else
    printf '%s: %s\n' "$RV_CODE" "$RV_DETAIL"
  fi
  [ "$RV_CODE" = eligible ]
}

# --- gate ----------------------------------------------------------------------

cmd_gate() {  # <id> --corr <corr> --handoff <path>
  local id=${1:-} corr='' handoff='' answer verb='' path deadline
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --corr) corr=${2:-}; shift 2 || shift ;;
      --handoff) handoff=${2:-}; shift 2 || shift ;;
      *) echo "error: unexpected argument '$1'" >&2; exit 2 ;;
    esac
  done
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: gate needs a task id" >&2; exit 2 ;; esac
  [ -n "$corr" ] && [ -n "$handoff" ] || { echo "error: gate needs --corr and --handoff" >&2; exit 2; }
  judge_scope "$id" || { echo "$RV_DETAIL"; exit 1; }
  deadline=$(( $(now) + IDLE_WAIT ))
  while :; do
    if off_switch; then echo "the off switch config/rollover-off is present"; exit 1; fi
    # The first correlated line released the wait; the latest one is the
    # session's actual answer, so an early working line is not enough.
    answer=$(last_answer "$STATE/$id.status" "$corr")
    [ -n "$answer" ] || { echo "no correlated answer is on its status log"; exit 1; }
    status_line_verb "$answer" verb
    case "$verb" in
      blocked|needs-decision|failed)
        echo "it answered $verb: $(status_line_note "$answer")"; exit 1 ;;
      done)
        if [ ! -f "$handoff" ] || [ -L "$handoff" ] || [ ! -s "$handoff" ]; then
          echo "it answered done but wrote no pointer document at $handoff"; exit 1
        fi
        if ! RV_DIRTY=$(git -C "$RV_HOME" status --porcelain 2>/dev/null | cut -c4-); then
          echo "its home's uncommitted changes cannot be read"; exit 1
        fi
        while IFS= read -r path; do
          [ -n "$path" ] || continue
          grep -qF -- "$path" "$handoff" || { echo "its pointer document does not name the uncommitted path $path"; exit 1; }
        done <<EOF
$RV_DIRTY
EOF
        RV_SID=
        judge_quiet "$id" && exit 0
        ;;
      *) rv waiting "its latest answer is a '${verb:-unrecognized}' line, not done" ;;
    esac
    [ "$(now)" -lt "$deadline" ] || { echo "after its answer, $RV_DETAIL (waited ${IDLE_WAIT}s)"; exit 1; }
    sleep "$POLL"
  done
}

# The latest line on <status-file> that answers <corr>.
last_answer() {  # <status-file> <corr>
  local line last=''
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    fm_pending_reply_line_resolves "$line" "$2" && last=$line
  done <<EOF
$(grep -F -- "$2" "$1" 2>/dev/null)
EOF
  printf '%s' "$last"
}

# --- roll ----------------------------------------------------------------------

verify_request() {  # <verify-path>
  printf '%s\n' "Context rollover check: you are the successor of a session that was just restarted. Answer from your session-start output only; do not open data/learnings.md or data/captain.md for this. Write $1 with exactly these three lines:"
  printf '%s\n' "handoff: <the pointer document path the first line of your session start named, or NONE>"
  printf '%s\n' "learnings: <the last non-empty line of data/learnings.md exactly as your session start printed it; ABSENT if it printed that file as absent; NOT SEEN if your context does not show it>"
  printf '%s\n' "captain: <the same for data/captain.md>"
  printf '%s\n' "Then reply on your parent channel with a done line saying it is written."
}

norm() { tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }

# The last non-empty line of <file>, normalized, or ABSENT.
expected_line() {  # <file>
  [ -f "$1" ] || { printf 'ABSENT'; return; }
  awk 'NF { last = $0 } END { print last }' "$1" | norm
}

# The value of "<key>: ..." in the verify file, normalized, without one pair of
# surrounding backticks or quotes.
quoted_value() {  # <file> <key>
  # shellcheck disable=SC2016 # the backticks are literal characters to strip
  sed -n "s/^[[:space:]]*$2:[[:space:]]*//p" "$1" | sed -n '1p' | norm \
    | sed 's/^`\(.*\)`$/\1/; s/^"\(.*\)"$/\1/'
}

# Fills VERIFY (pass or fail), VERIFY_DETAIL, and NEW_SID.
VERIFY=skipped VERIFY_DETAIL='' NEW_SID=''
verify_successor() {  # <id> <home> <old-sid> <handoff> <verify-path>
  local id=$1 home=$2 old=$3 handoff=$4 vfile=$5 deadline sid lockpid done_pid request corr out key file want got bad=''
  deadline=$(( $(now) + VERIFY_WAIT ))
  VERIFY=fail
  while :; do
    sid=$(sed -n '1p' "$home/state/.lock-session" 2>/dev/null)
    lockpid=$(cat "$home/state/.lock" 2>/dev/null || true)
    done_pid=$(cat "$home/state/.session-start-complete" 2>/dev/null || true)
    case "$sid" in ''|*[!A-Za-z0-9_-]*) sid= ;; esac
    if [ -n "$sid" ] && [ "$sid" != "$old" ] && [ -n "$lockpid" ] && [ "$lockpid" = "$done_pid" ]; then
      NEW_SID=$sid
      break
    fi
    [ "$(now)" -lt "$deadline" ] || { VERIFY_DETAIL="the successor did not record a completed session start within ${VERIFY_WAIT}s"; return; }
    sleep "$POLL"
  done
  request=$(verify_request "$vfile")
  if ! corr=$(fm_pending_reply_create "$FM_HOME" "$STATE" "$id" "$request"); then
    VERIFY_DETAIL="the check request could not be tracked"; return
  fi
  if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SCRIPT_DIR/fm-send.sh" "$id" "$request" 2>&1); then
    fm_pending_reply_discard_undelivered "$STATE" "$corr" >/dev/null 2>&1 || true
    VERIFY_DETAIL="the check request could not be delivered: $(printf '%s\n' "$out" | sed -n '/./{p;q;}')"; return
  fi
  until fm_pending_reply_try_resolve "$STATE" "$corr"; do
    [ "$(now)" -lt "$deadline" ] || { VERIFY_DETAIL="the successor did not answer the check within ${VERIFY_WAIT}s"; return; }
    sleep "$POLL"
  done
  [ -f "$vfile" ] && [ ! -L "$vfile" ] || { VERIFY_DETAIL="the successor answered but wrote no regular file at $vfile"; return; }
  got=$(quoted_value "$vfile" handoff)
  [ "$got" = "$handoff" ] || bad="it named handoff '${got:-nothing}', not $handoff"
  for key in learnings captain; do
    file="$home/data/$key.md"
    want=$(expected_line "$file")
    got=$(quoted_value "$vfile" "$key")
    [ "$got" = "$want" ] && continue
    bad="${bad:+$bad; }it quoted $key.md as '${got:-nothing}', not '$want'"
  done
  if [ -n "$bad" ]; then
    VERIFY_DETAIL=$bad
  else
    VERIFY=pass
    VERIFY_DETAIL="it took the helm as session $NEW_SID, named its pointer document, and quoted its learnings.md and captain.md lines"
  fi
}

cmd_roll() {  # <id>
  local id=${1:-} stamp handoff vfile marker tmp start out line outcome detail reason new_tokens old_sid pct tokens window
  case "$id" in ''|*[!A-Za-z0-9._-]*) echo "error: roll needs a task id" >&2; exit 2 ;; esac
  roll_lock_take || { rlog "$id" "roll not started: another roll in this home is under way"; exit 0; }
  trap roll_lock_release EXIT
  if off_switch; then rlog "$id" "roll not started: config/rollover-off is present"; exit 0; fi
  conf_load || { rlog "$id" "roll not started: $CONF_ERR"; exit 1; }
  if ! live_for "$id"; then rlog "$id" "roll not started: config/rollover-live does not cover it (dry-run)"; exit 0; fi
  judge "$id"
  [ "$RV_CODE" = eligible ] || { rlog "$id" "roll not started: $RV_DETAIL"; exit 0; }
  old_sid=$RV_SID pct=$RV_PCT tokens=$RV_TOKENS window=$RV_WINDOW
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  handoff="$RV_HOME/data/handoffs/$stamp.md"
  vfile="$RV_HOME/data/handoffs/$stamp.verify"
  marker="$RV_HOME/state/.pending-handoff"
  mkdir -p "$RV_HOME/data/handoffs" || { rlog "$id" "roll not started: cannot create $RV_HOME/data/handoffs"; exit 1; }
  record_attempt "$id" || { rlog "$id" "roll not started: its attempt ledger is unwritable"; exit 1; }
  # The marker goes in before the request so it is already there when the
  # successor's session start runs; the digest prints it only once the
  # document it names exists. It is published by rename, so a symlink the
  # mate's home holds at that path is replaced rather than followed.
  if ! tmp=$(mktemp "$RV_HOME/state/.pending-handoff.XXXXXX") \
    || ! printf '%s\n' "$handoff" > "$tmp" || ! mv -f "$tmp" "$marker"; then
    rm -f "${tmp:-}"
    rlog "$id" "roll not started: cannot write $marker"
    exit 1
  fi
  start=$(now)
  rlog "$id" "roll started at ${pct}% ($tokens of $window tokens, session $old_sid): asking for its pointer document at $handoff and the whole stow"
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-secondmate-restart.sh" --rollover "$handoff" "$id" 2>&1)
  line=$(printf '%s\n' "$out" | grep -v '^summary:' | sed -n '/./{p;q;}')
  outcome=${line%%:*}
  detail=${line#*: "$id": }
  [ "$detail" != "$line" ] || detail=${line#*: }
  VERIFY=skipped VERIFY_DETAIL='' NEW_SID=''
  case "$outcome" in
    restarted)
      rlog "$id" "restarted; checking the successor"
      verify_successor "$id" "$RV_HOME" "$old_sid" "$handoff" "$vfile"
      if [ "$VERIFY" = pass ]; then
        reason="check: rollover $id restarted at ${pct}% of its context ($tokens of $window tokens) and its successor passed the check - give the captain a one-line notice"
      else
        reason="check: rollover $id restarted at ${pct}% of its context, but the successor check failed - read the last state/rollover/audit.log record, inspect $id, and tell the captain"
      fi
      ;;
    unanswered)
      reason="check: rollover $id not restarted: it did not answer the persist request in time - load stuck-crewmate-recovery for $id and tell the captain"
      ;;
    held)
      reason="check: rollover $id not restarted: held before the restart, with its agent left running - the reason is the last state/rollover/audit.log record; give the captain a one-line notice"
      ;;
    *)
      outcome=failed
      detail=${line:-the restart produced no outcome}
      reason="check: rollover $id outcome unknown - read the last state/rollover/audit.log record, inspect $id, and tell the captain"
      ;;
  esac
  # The wake carries only this script's own words: the details, which can
  # quote what the mate wrote, stay in the audit record as data.
  rm -f "$marker"
  new_tokens=-
  [ -z "$NEW_SID" ] || new_tokens=$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$STATE" "$NEW_SID" 2>/dev/null | jq -r '.input_tokens // "-"' 2>/dev/null)
  printf 'ts=%s id=%s outcome=%s verify=%s pct=%s tokens=%s window=%s old_session=%s new_session=%s new_tokens=%s secs=%s handoff=%s detail=%s\n' \
    "$(now)" "$id" "$outcome" "$VERIFY" "$pct" "$tokens" "$window" "$old_sid" "${NEW_SID:--}" "${new_tokens:--}" \
    "$(( $(now) - start ))" "$handoff" "$(one_line "${VERIFY_DETAIL:-$detail}")" >> "$RDIR/audit.log"
  rlog "$id" "roll ended: $outcome, successor check $VERIFY: $(one_line "${VERIFY_DETAIL:-$detail}")"
  # The next pass logs this session's verdict afresh.
  rm -f "$RDIR/$id.verdict"
  fm_wake_append check "rollover-$id-$start" "$(one_line "$reason")" \
    || rlog "$id" "the captain notice could not be queued: $reason"
}

cmd=$1
shift
case "$cmd" in
  tick) cmd_tick ;;
  check) cmd_check "$@" ;;
  gate) cmd_gate "$@" ;;
  roll) cmd_roll "$@" ;;
esac
