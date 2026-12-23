#!/usr/bin/env bash
# fm-rollover-coverage.sh - one row per home: can its own session be woken, its
# size read, and a line typed into its tab?
#
# Usage: fm-rollover-coverage.sh [--json] [--timer]
#        fm-rollover-coverage.sh --check-stamp
#
# Read-only for every session: it types, arms, signals, restarts and rolls
# nothing. The one thing it writes is its own stamp, the whole report as JSON,
# at state/rollover/coverage.json of the main home on every run.
#
#   --json         print that JSON instead of the text report
#   --timer        this run is the timer job's: record it as timer.last_run_at.
#                  A run without it carries the recorded time forward, so a hand
#                  run never hides a timer that stopped.
#   --check-stamp  run no report; say how old the stamp is (the timer's time
#                  when one is recorded). Exit 0 fresh, 1 stale or missing.
#
# The homes are the main home, every home a state/<id>.meta records with
# kind=secondmate (followed into each such home), and every data/secondmates.md
# entry no record covers. bin/fm-who.sh names each one's running session.
#
# Each row carries:
#   session     pid, session id, name, harness, idle or busy
#   loop        on, off, mid-turn or not-needed, with the reason
#               (bin/fm-rollover-coverage-lib.sh owns the judgement)
#   queue       records waiting in state/.wake-queue and the oldest one's age
#   registered  state/.primary-control names the running session
#   size        tokens and their source: hook (the statusLine record), Stop
#               record, the transcript's last usage line, or none
#   transcript  seconds idle, and the prompt cache's kind, age and warmth
#   live roll   whether a live switch covers this session (parent, own)
#   last roll   newest entry for it in either home's state/rollover/audit.log
#   typed line  whether a line could reach its tab, and why not, going by the
#               home's own state/.primary-control when it names the running
#               session, else by the record its parent holds
#
# One verdict per home, the first that applies; `problems` lists all of them:
#   not-a-session  no running session in this home
#   deaf           nothing is in place that would wake it
#   unread         a Claude session that Claude's session list calls idle has
#                  left a queued record for over 10 minutes, outside away and
#                  quiet mode
#   unreachable    no line can be typed into its tab
#   unreadable     no size reading, so no roll can judge it
#   covered        none of the above
#
# Tunables (env): FM_MAIN_HOME names the main home (default: FM_HOME, or this
# checkout, followed up its .fm-secondmate-parent records);
# FM_COVERAGE_STALE_SECS (900) ages the stamp; FM_COVERAGE_WHO replaces
# bin/fm-who.sh under FM_TEST_SEAM=1. A timer job needs claude, herdr, jq and
# python3 on its PATH: without claude no idle or busy state can be seen, so a
# session mid-turn reads as deaf.
#
# Exit 0 when the report was written, 1 when there is no home to report on or
# the stamp could not be written, 2 on a usage error.
set -u

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CODE_ROOT="$(dirname "$SCRIPT_DIR")"

usage() {  # <exit-code>
  sed -n '/^# Usage:/,/^# The homes are/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit "$1"
}

die() { printf 'fm-rollover-coverage: %s\n' "$*" >&2; exit 1; }

JSON=0 TIMER=0 CHECK_STAMP=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) JSON=1 ;;
    --timer) TIMER=1 ;;
    --check-stamp) CHECK_STAMP=1 ;;
    -h|--help) usage 0 ;;
    *) usage 2 ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || die "jq is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

STALE_SECS=${FM_COVERAGE_STALE_SECS:-900}
case "$STALE_SECS" in ''|*[!0-9]*) STALE_SECS=900 ;; esac

real_dir() { CDPATH='' cd -- "$1" 2>/dev/null && pwd -P; }

# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"

# The main home, as bin/fm-who.sh resolves it, minus its current-directory and
# task-inbox starts: a timer has neither.
main_home() {
  local home depth=0
  if [ -n "${FM_MAIN_HOME:-}" ]; then
    real_dir "$FM_MAIN_HOME"
    return
  fi
  home=$(real_dir "${FM_HOME:-${FM_ROOT_OVERRIDE:-$CODE_ROOT}}") || return 1
  while [ -e "$home/.fm-secondmate-parent" ] && [ "$depth" -lt 32 ]; do
    fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent" || return 1
    [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || break
    home=$(real_dir "$FM_SECONDMATE_PARENT_HOME") || return 1
    depth=$((depth + 1))
  done
  printf '%s' "$home"
}

ROOT=$(main_home) || die "could not resolve the main home"
[ -d "$ROOT/state" ] || die "$ROOT holds no state directory, so it is not a Firstmate home"
STAMP="$ROOT/state/rollover/coverage.json"
NOW=$(date +%s)

# The recorded times of the last stamp, or "-".
stamp_time() {  # <jq-path>
  local v=
  [ -f "$STAMP" ] && v=$(jq -r "$1 // empty | numbers | floor" "$STAMP" 2>/dev/null)
  printf '%s' "${v:--}"
}

PREV_RUN=$(stamp_time .generated_at)
PREV_TIMER=$(stamp_time .timer.last_run_at)

if [ "$CHECK_STAMP" = 1 ]; then
  if [ "$PREV_TIMER" != - ]; then at=$PREV_TIMER what="the timer's last run"
  else at=$PREV_RUN what="no timer run is recorded; the last report"
  fi
  if [ "$at" = - ]; then
    echo "coverage stamp: missing ($STAMP)"
    exit 1
  fi
  if [ $((NOW - at)) -gt "$STALE_SECS" ]; then
    echo "coverage stamp: stale - $what was $((NOW - at))s ago (bound ${STALE_SECS}s)"
    exit 1
  fi
  echo "coverage stamp: fresh - $what was $((NOW - at))s ago"
  exit 0
fi

# The libraries below are loaded for the main home: bin/fm-wake-lib.sh takes
# STATE as it loads.
unset FM_STATE_OVERRIDE FM_ROOT_OVERRIDE FM_CONFIG_OVERRIDE FM_SUPERVISION_MODEL
FM_HOME=$ROOT
# shellcheck disable=SC2034 # Read by the libraries sourced below.
STATE="$ROOT/state"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-leader-label-lib.sh
. "$SCRIPT_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-rollover-coverage-lib.sh
. "$SCRIPT_DIR/fm-rollover-coverage-lib.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-ring-idle-lib.sh"

# ---------------------------------------------------------------- the homes

H_ID=() H_ROLE=() H_HOME=() H_META=() H_PARENT=() H_REMOTE=()

add_home() {  # <id> <role> <home> <meta|-> <parent-home|-> <remote-host|->
  local i=0 home
  home=$(real_dir "$3") || home=$3
  while [ "$i" -lt "${#H_ID[@]}" ]; do
    [ "${H_ID[$i]}" != "$1" ] || return 0
    [ "$6" != - ] || [ "${H_HOME[$i]}" != "$home" ] || return 0
    i=$((i + 1))
  done
  H_ID+=("$1") H_ROLE+=("$2") H_HOME+=("$home") H_META+=("$4") H_PARENT+=("$5") H_REMOTE+=("$6")
}

# Records first, then registry lines, so a home with both is known by its record.
discover_homes() {
  local i=0 parent meta id home role remote line
  add_home primary big-boss "$ROOT" - - -
  while [ "$i" -lt "${#H_ID[@]}" ]; do
    parent=${H_HOME[$i]}
    remote=${H_REMOTE[$i]}
    i=$((i + 1))
    [ "$remote" = - ] || continue
    for meta in "$parent"/state/*.meta; do
      [ -f "$meta" ] && [ "$(fm_meta_get "$meta" kind)" = secondmate ] || continue
      id=${meta##*/}
      id=${id%.meta}
      home=$(fm_meta_get "$meta" home)
      [ -n "$home" ] || continue
      role=$(fm_leader_label_of_meta "$meta")
      remote=$(fm_meta_get "$meta" remote_host)
      add_home "$id" "${role:-$id}" "$home" "$meta" "$parent" "${remote:--}"
    done
    [ -f "$parent/data/secondmates.md" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "- "*) ;; *) continue ;; esac
      secondmate_registry_parse_line "$line" || continue
      id=$SECONDMATE_REGISTRY_ID
      role=$(fm_leader_label_fallback "$id")
      remote=$SECONDMATE_REGISTRY_HOST
      add_home "$id" "${role:-$id}" "$SECONDMATE_REGISTRY_HOME" - "$parent" "${remote:--}"
    done < "$parent/data/secondmates.md"
  done
}

# ---------------------------------------------------------------- readings

# fm-who's JSON for a role, run from the main home with no other home's
# environment.
who_json() {  # <role>
  local who="$SCRIPT_DIR/fm-who.sh"
  [ "${FM_TEST_SEAM:-}" != 1 ] || who=${FM_COVERAGE_WHO:-$who}
  ( cd "$ROOT" && env -u FM_HOME -u FM_ROOT -u STATE -u FM_TASK_INBOX FM_MAIN_HOME="$ROOT" \
      "$who" --json --no-sessions "$1" ) 2>/dev/null
}

# The same shape for a home fm-who has no record of (a registry-only entry):
# its readiness record and the session id beside its lock.
who_from_ready() {  # <home>
  local ready sid=
  ready=$(FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" "$SCRIPT_DIR/fm-inbox.sh" ready 2>/dev/null) || ready=
  [ -f "$1/state/.lock-session" ] && sid=$(sed -n '1p' "$1/state/.lock-session" 2>/dev/null)
  jq -n -c --argjson r "${ready:-null}" --arg sid "$sid" \
    '{readiness: $r, session_id: (if $sid == "" then null else $sid end), pid: ($r.lock.pid // null)}'
}

# Every Claude config dir a transcript may sit under.
claude_dirs() {  # <session-config-dir>
  local dir
  if [ -n "${FM_WHO_CLAUDE_CONFIG_DIRS:-}" ]; then
    printf '%s\n' "$FM_WHO_CLAUDE_CONFIG_DIRS" | tr ':' '\n'
    return
  fi
  for dir in "$1" "${CLAUDE_CONFIG_DIR:-}" "$HOME/.claude" "$HOME"/.claude-*; do
    [ -n "$dir" ] && [ -d "$dir" ] && printf '%s\n' "$dir"
  done
}

transcript_path() {  # <gauge-state-dir> <session-id> <session-config-dir>
  local record path dir
  for record in "$1/ctx/$2.json" "$1/ctx/$2.stop.json"; do
    [ -f "$record" ] || continue
    path=$(jq -r '.transcript_path // empty | strings' "$record" 2>/dev/null)
    if [ -n "$path" ] && [ -f "$path" ]; then
      printf '%s' "$path"
      return 0
    fi
  done
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    for path in "$dir"/projects/*/"$2".jsonl; do
      [ -f "$path" ] && { printf '%s' "$path"; return 0; }
    done
  done <<EOF
$(claude_dirs "$3")
EOF
  return 1
}

# Token count, last activity, and cache kind from the transcript's tail; only
# counts and timestamps are read. The main-thread and compaction rules are
# bin/fm-ctx-gauge.sh's.
transcript_reading() {  # <transcript>
  local path=$1 size bytes out=null
  size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  for bytes in 262144 4194304 33554432; do
    out=$(if [ "$size" -gt "$bytes" ]; then tail -c "$bytes" "$path" | tail -n +2; else cat "$path"; fi 2>/dev/null |
      jq -R -n -c '
        def epoch: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
        reduce (inputs | fromjson? | select(type == "object" and .isSidechain != true)) as $l
          ({tokens: null, seen: false, last_ts: null, usage_ts: null, cache_kind: null};
           (if $l.type == "user" or $l.type == "assistant" then .last_ts = (($l.timestamp | epoch) // .last_ts) else . end)
           | if $l.type == "assistant" and $l.isApiErrorMessage != true
                and ($l.message.model // "") != "<synthetic>" and ($l.message.usage | type) == "object" then
               $l.message.usage as $u
               | (($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0) + ($u.cache_read_input_tokens // 0)) as $t
               | (if $t > 0 then .tokens = $t | .seen = true | .usage_ts = ($l.timestamp | epoch) else . end)
               | if ($u.cache_creation.ephemeral_5m_input_tokens // 0) > 0 then .cache_kind = "5m"
                 elif ($u.cache_creation.ephemeral_1h_input_tokens // 0) > 0 then .cache_kind = "1h"
                 else . end
             elif $l.type == "system" and $l.subtype == "compact_boundary" then .tokens = null | .seen = true
             else . end)' 2>/dev/null)
    [ "$(printf '%s' "${out:-null}" | jq -r '.seen // false')" = true ] && break
    [ "$size" -gt "$bytes" ] || break
  done
  printf '%s' "${out:-null}"
}

# How long a queued record may wait on an idle session before it is unread.
UNREAD_SECS=600

# The records waiting in a home's wake queue (an acknowledged record is removed),
# or null when none is.
queue_json() {  # <state-dir>
  [ -f "$1/.wake-queue" ] || { echo null; return; }
  awk -F '\t' -v now="$NOW" '
    NF >= 5 && $1 ~ /^[0-9]+$/ { n++; if (n == 1 || $1 + 0 < oldest) oldest = $1 + 0 }
    END { if (n) printf "{\"count\":%d,\"oldest_age_seconds\":%d}\n", n, now - oldest; else print "null" }
  ' "$1/.wake-queue" 2>/dev/null || echo null
}

present() { [ -e "$1" ] || [ -L "$1" ]; }
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }

# Whether a second mate live list covers <id>: the rule of live_for in
# bin/fm-rollover.sh, which cannot be sourced.
listed_live() {  # <file> <id>
  local line listed=0
  regular "$1" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    case "$line" in ''|'#'*) continue ;; esac
    listed=1
    [ "$line" = "$2" ] && return 0
  done < "$1"
  [ "$listed" -eq 0 ]
}

# The live switches that cover this home's own session.
live_roll_json() {  # <index>
  local home=${H_HOME[$1]} parent=${H_PARENT[$1]} id=${H_ID[$1]} by_parent=false by_own=false own_off=false
  if present "$home/config/rollover-off" || present "$home/config/rollover-primary-off"; then own_off=true; fi
  if [ "$parent" != - ] && [ "${H_META[$1]}" != - ] && ! present "$parent/config/rollover-off" &&
    listed_live "$parent/config/rollover-live" "$id"; then
    by_parent=true
  fi
  if [ "$own_off" = false ] && regular "$home/config/rollover-primary-live" &&
    { [ "$parent" = - ] || regular "$home/config/rollover-primary-leader"; }; then
    by_own=true
  fi
  jq -n -c --argjson p "$by_parent" --argjson o "$by_own" \
    '{on: ($p or $o), by: ([if $p then "parent" else empty end, if $o then "own" else empty end])}'
}

# The newest audit record for this home's own session: the parent's log knows
# it by its id, its own log as "primary".
last_roll_json() {  # <index>
  local home=${H_HOME[$1]} parent=${H_PARENT[$1]} id=${H_ID[$1]} by log key line ts outcome verify
  local best=null best_ts=0
  for by in parent own; do
    if [ "$by" = parent ]; then
      [ "$parent" != - ] || continue
      log="$parent/state/rollover/audit.log" key=$id
    else
      log="$home/state/rollover/audit.log" key=primary
    fi
    [ -f "$log" ] || continue
    line=$(awk -v id="id=$key" '$2 == id { last = $0 } END { print last }' "$log" 2>/dev/null)
    ts=$(printf '%s' "$line" | sed -n 's/^ts=\([0-9]*\) .*/\1/p')
    [ -n "$ts" ] && [ "$ts" -gt "$best_ts" ] || continue
    outcome=$(printf '%s' "$line" | sed -n 's/.* outcome=\([^ ]*\).*/\1/p')
    verify=$(printf '%s' "$line" | sed -n 's/.* verify=\([^ ]*\).*/\1/p')
    best_ts=$ts
    best=$(jq -n -c --argjson ts "$ts" --argjson now "$NOW" --arg o "$outcome" --arg v "$verify" --arg by "$by" \
      '{ts: $ts, age_seconds: ($now - $ts), outcome: $o, verify: $v, by: $by}')
  done
  printf '%s' "$best"
}

# Whether a line could be typed into the home's tab, read the way
# bin/fm-ring-idle-lib.sh finds it and typing nothing. The one seam to replace
# with that route's own reason once it exports one. A registration that names
# the running session comes first: the parent's record can still name the Herdr
# session the home has since left.
TYPED_REASON=
typed_line() {  # <meta|-> <home> <harness> <session-id> <registration>
  local record harness=$3 sid=$4 backend session state
  TYPED_REASON=
  if [ "$5" = current ]; then
    record="$2/state/.primary-control"
  else
    record=$(fm_ring_idle_leader_record "$1" "$2")
  fi
  if [ -z "$record" ]; then
    TYPED_REASON="no record names its tab (it is not registered for rollover)"
    return 1
  fi
  backend=$(fm_backend_of_meta "$record")
  [ -n "$harness" ] || harness=$(fm_meta_get "$record" harness)
  session=$(fm_meta_get "$record" herdr_session)
  [ -n "$session" ] || session=$(fm_meta_get "$record" window)
  session=${session%%:*}
  if [ -n "$(fm_meta_get "$record" remote_host)" ]; then
    TYPED_REASON="it runs on another machine"
  elif [ "$backend" != herdr ]; then
    TYPED_REASON="its record names a $backend endpoint, not a Herdr tab"
  elif [ "$harness" != claude ]; then
    TYPED_REASON="it runs ${harness:-an unknown harness}; a line can only be typed for Claude"
  elif [ -z "$session" ]; then
    TYPED_REASON="its record names no Herdr session"
  elif [ -z "$sid" ]; then
    TYPED_REASON="its session id is unknown, so its tab cannot be found"
  fi
  [ -z "$TYPED_REASON" ] || return 1
  if ! fm_backend_source herdr >/dev/null 2>&1; then
    TYPED_REASON="the Herdr adapter could not be loaded"
    return 1
  fi
  state=$(fm_backend_herdr_server_running_state "$session")
  case "$state" in
    running) ;;
    stopped) TYPED_REASON="Herdr session $session is not running, so its tab cannot be read" ;;
    *) TYPED_REASON="Herdr session $session did not answer, so its tab cannot be read" ;;
  esac
  [ -z "$TYPED_REASON" ] || return 1
  if ! fm_adopt_resolve_pane "$session" "" "$sid"; then
    TYPED_REASON=$FM_ADOPT_ERROR
    return 1
  fi
  if [ "$FM_ADOPT_AGENT" != claude ]; then
    TYPED_REASON="Herdr reports agent '${FM_ADOPT_AGENT:-none}' in $session:$FM_ADOPT_PANE, not claude"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------- one row

# The action that would cover a home, for its verdict.
hint() {  # <verdict> <main|leader> <harness> <typed-ok> <daemon-flag>
  case "$1" in
    not-a-session) echo "nothing is running here; start this home's session if it should be on" ;;
    deaf)
      if [ "$5" = true ]; then
        echo "its away or quiet daemon should run the loop: restart that mode from its session"
      elif [ -n "$3" ] && [ "$3" != claude ]; then
        echo "type in its session, or restart it, so it arms its loop again"
      elif [ "$4" = true ]; then
        echo "send it one message (bin/fm-ask.sh, or type in its tab); the loop is armed when that turn ends"
      else
        echo "someone has to type one message in its tab; the loop is armed when that turn ends"
      fi
      ;;
    unread)
      if [ "$4" = true ]; then
        echo "it is idle with records waiting: send it one message (bin/fm-ask.sh, or type in its tab) so it reads them"
      else
        echo "it is idle with records waiting: someone has to type one message in its tab so it reads them"
      fi
      ;;
    unreachable)
      if [ -n "$3" ] && [ "$3" != claude ]; then
        echo "typed lines only work for Claude; wake, roll or restart it by hand"
      elif [ "$2" = main ]; then
        echo "run bin/fm-primary-control.sh register from its session in a Herdr pane, or reopen that Herdr session"
      else
        echo "reopen its Herdr session or relaunch it through its parent, so a tab holds its session"
      fi
      ;;
    unreadable)
      if [ -n "$3" ] && [ "$3" != claude ]; then
        echo "no size is read for $3 sessions; watch this one by hand"
      elif [ "$2" = main ]; then
        echo "wire the context gauge into its Claude settings (bin/fm-primary-control.sh wiring)"
      else
        echo "wait for its next turn; if it still reads no size it runs without the context gauge, so relaunch it through its parent"
      fi
      ;;
    *) echo "" ;;
  esac
}

row_json() {  # <index>
  local i=$1 id role home meta parent remote kind who='' state
  # A run can take minutes; ages are counted from when this row is read.
  NOW=$(date +%s)
  id=${H_ID[$i]} role=${H_ROLE[$i]} home=${H_HOME[$i]} meta=${H_META[$i]} parent=${H_PARENT[$i]} remote=${H_REMOTE[$i]}
  kind=leader
  [ "$parent" != - ] || kind=main
  state="$home/state"

  local sid='' pid='' name='' status='' config_dir='' lock=unknown daemon=false ready=null harness=''
  local running=false process=false verdict='' problems='' tip='' note=''
  local loop=unknown reason='' needed=null consumer=null queue=null
  local typed=false typed_reason='' registration=none
  local size='{"source":"none","tokens":null,"percent":null,"window":null,"age_seconds":null}' transcript=null

  if [ "$remote" != - ]; then
    verdict=unreadable problems=unreadable
    reason="it is on $remote; its records cannot be read from this machine"
    typed_reason="it runs on another machine"
    tip="check it on $remote itself"
  elif [ ! -d "$state" ]; then
    verdict=not-a-session problems=not-a-session
    reason="$home has no state directory"
    typed_reason="there is no session"
    tip="fix or remove its record and registry entry"
  else
    if [ "$kind" = main ] || [ "$meta" != - ]; then
      who=$(who_json "$role") || who=
    fi
    if ! printf '%s' "${who:-null}" | jq -e --arg home "$home" \
      'type == "object" and has("readiness") and (.home == null or .home == $home)' >/dev/null 2>&1; then
      who=$(who_from_ready "$home")
    fi
    local f_sid f_pid f_name f_status f_cfg f_lock f_process
    IFS=$'\t' read -r f_sid f_pid f_name f_status f_cfg f_lock f_process <<EOF
$(printf '%s' "$who" | jq -r '
  [.session_id, (.process.pid // .pid), .session_name, .process.status, .process.config_dir,
   .readiness.lock.state, (.process != null)]
  | map(if . == null or . == "" then "-" else tostring end) | @tsv')
EOF
    [ "$f_sid" = - ] || sid=$f_sid
    [ "$f_pid" = - ] || pid=$f_pid
    [ "$f_name" = - ] || name=$f_name
    [ "$f_status" = - ] || status=$f_status
    [ "$f_cfg" = - ] || config_dir=$f_cfg
    [ "$f_lock" = - ] || lock=$f_lock
    [ ! -e "$state/.afk" ] || daemon=true
    [ "$f_process" != true ] || process=true
    ready=$(printf '%s' "$who" | jq -c '.readiness // null')
    consumer=$(printf '%s' "$ready" | jq -c '.wake_consumer // null')
    [ -n "$consumer" ] || consumer=null
    if [ "$process" = true ] || { [ "$lock" != free ] && [ "$lock" != stale ]; }; then
      running=true
    else
      # A free or stale lock's pid belongs to no session.
      pid='' name=''
    fi

    # The harness of the running session, else what launched or registered it.
    if [ "$process" = true ]; then
      harness=claude
    else
      [ "$meta" = - ] || harness=$(fm_meta_get "$meta" harness)
      if [ -z "$harness" ] && [ "$lock" = held ] && [ -n "$pid" ]; then
        harness=$("$SCRIPT_DIR/fm-harness.sh" ancestry "$pid" 2>/dev/null)
        harness=${harness#* }
        [ "$harness" != unknown ] || harness=
      fi
      [ -n "$harness" ] || harness=$(fm_meta_get "$state/.primary-control" harness)
    fi

    if regular "$state/.primary-control"; then
      registration=other-session
      [ -n "$sid" ] && [ "$(fm_meta_get "$state/.primary-control" session_id)" = "$sid" ] && registration=current
    fi

    # The posture is read from FM_HOME, so name the row's home, not the main one.
    FM_HOME="$home" fm_supervision_status "$state"
    needed=$FM_SUP_NEEDED
    local review_only=$FM_SUP_REVIEW_ONLY
    [ "$review_only" != true ] || note=" (review-only posture: it supervises nothing)"
    queue=$(queue_json "$state")
    [ -n "$queue" ] || queue=null

    if [ "$running" = true ]; then
      local session_status=unknown unread=false
      case "$status" in idle|busy) session_status=$status ;; esac
      fm_coverage_loop "$home" "$session_status" "$harness" "$sid" "$ready"
      loop=$FM_COVERAGE_LOOP reason="$FM_COVERAGE_LOOP_REASON"
      [ "$loop" != off ] || [ "$harness" != claude ] || [ "$session_status" != unknown ] ||
        reason="$reason; Claude's session list does not say whether it is idle"
      reason="$reason$note"

      if [ "$harness" = claude ] && [ "$session_status" = idle ] && [ "$daemon" = false ] &&
        [ "$review_only" != true ] &&
        printf '%s' "$queue" | jq -e --argjson bound "$UNREAD_SECS" '(.oldest_age_seconds // 0) > $bound' >/dev/null; then
        unread=true
      fi

      if typed_line "$meta" "$home" "$harness" "$sid" "$registration"; then typed=true; else typed_reason=$TYPED_REASON; fi

      case "$sid" in
        ''|*[!A-Za-z0-9_-]*) ;;
        *)
          local gdir reading tpath read_json=null
          gdir=$(fm_gauge_state_for_session "$home" "$state" "$sid")
          reading=$("$SCRIPT_DIR/fm-ctx-gauge.sh" session "$gdir" "$sid" 2>/dev/null) || reading=
          if tpath=$(transcript_path "$gdir" "$sid" "$config_dir"); then
            read_json=$(transcript_reading "$tpath")
          fi
          local none=$size
          size=$(jq -n -c --argjson g "${reading:-null}" --argjson t "$read_json" --argjson now "$NOW" '
            def age($ts): if $ts == null then null else $now - $ts end;
            if $g != null and $g.input_tokens != null then
              {source: ({statusline: "hook", stop: "stop-record"}[$g.source] // $g.source),
               tokens: $g.input_tokens, percent: $g.percent, window: $g.window, age_seconds: age($g.ts)}
            elif $t != null and $t.tokens != null then
              {source: "transcript", tokens: $t.tokens, percent: null, window: null, age_seconds: age($t.usage_ts)}
            else {source: "none", tokens: null, percent: null, window: null, age_seconds: null} end')
          [ -n "$size" ] || size=$none
          transcript=$(jq -n -c --argjson t "$read_json" --argjson now "$NOW" --arg status "$status" '
            if $t == null or $t.last_ts == null then null else
              ({"1h": 3600, "5m": 300}[$t.cache_kind // ""]) as $ttl
              | (if $t.usage_ts == null then null else $now - $t.usage_ts end) as $age
              | {idle_seconds: (if $status == "busy" then 0 else $now - $t.last_ts end),
                 cache_kind: ($t.cache_kind // "unknown"), cache_age_seconds: $age,
                 cache_warm: (if $ttl == null or $age == null then null else $age < $ttl end)}
            end')
          [ -n "$transcript" ] || transcript=null
          ;;
      esac

      [ "$loop" != off ] || problems="$problems deaf"
      [ "$unread" = false ] || problems="$problems unread"
      [ "$typed" = true ] || problems="$problems unreachable"
      [ "$(printf '%s' "$size" | jq -r .source)" != none ] || problems="$problems unreadable"
      problems=${problems# }
      verdict=${problems%% *}
      [ -n "$verdict" ] || verdict=covered
    else
      verdict=not-a-session problems=not-a-session
      reason="no running session holds this home's lock or its recorded session id$note"
      typed_reason="there is no session"
    fi
    tip=$(hint "$verdict" "$kind" "$harness" "$typed" "$daemon")
  fi

  jq -n -c \
    --arg id "$id" --arg role "$role" --arg home "$home" --arg remote "$remote" \
    --arg verdict "$verdict" --arg problems "$problems" --arg hint "$tip" \
    --argjson running "$running" --arg pid "$pid" --arg sid "$sid" --arg name "$name" \
    --arg harness "$harness" --arg status "$status" \
    --arg loop "$loop" --arg reason "$reason" --argjson needed "$needed" --argjson consumer "$consumer" \
    --argjson queue "$queue" \
    --arg registration "$registration" --argjson size "$size" --argjson transcript "$transcript" \
    --argjson live "$(live_roll_json "$i")" --argjson last "$(last_roll_json "$i")" \
    --argjson typed "$typed" --arg typed_reason "$typed_reason" '
    def opt: if . == "" then null else . end;
    {id: $id, role: $role, home: $home, remote_host: (if $remote == "-" then null else $remote end),
     verdict: $verdict, problems: ($problems | split(" ") | map(select(. != ""))), hint: ($hint | opt),
     session: {running: $running, pid: ($pid | opt | if . == null then null else tonumber end),
               session_id: ($sid | opt), name: ($name | opt), harness: ($harness | opt), status: ($status | opt)},
     loop: {state: $loop, reason: $reason, needed: $needed, consumer: $consumer}, queue: $queue,
     registered: ($registration == "current"), registration: $registration,
     size: $size, transcript: $transcript, live_roll: $live, last_roll: $last,
     typed_line: {reachable: $typed, reason: ($typed_reason | opt)}}'
}

# ---------------------------------------------------------------- the report

discover_homes
ROWS=
i=0
while [ "$i" -lt "${#H_ID[@]}" ]; do
  ROW=$(row_json "$i")
  [ -n "$ROW" ] || die "could not build the row for ${H_ID[$i]}"
  ROWS="$ROWS$ROW
"
  i=$((i + 1))
done

NOW=$(date +%s)
TIMER_AT=$PREV_TIMER
[ "$TIMER" = 0 ] || TIMER_AT=$NOW

REPORT=$(printf '%s' "$ROWS" | jq -s \
  --arg root "$ROOT" --argjson now "$NOW" --argjson bound "$STALE_SECS" \
  --arg prev "$PREV_RUN" --arg timer "$TIMER_AT" '
  def time: if . == "-" then null else tonumber end;
  def stamp($at): {age_seconds: (if $at == null then null else $now - $at end),
                   stale: (if $at == null then null else ($now - $at) > $bound end)};
  . as $homes
  | {schema: "fm-rollover-coverage.v1", generated_at: $now, stale_after_seconds: $bound, root: $root,
     previous_run: (($prev | time) as $p | if $p == null then null else {generated_at: $p} + stamp($p) end),
     timer: (($timer | time) as $t | {last_run_at: $t} + stamp($t)),
     summary: (reduce $homes[] as $h ({homes: ($homes | length)}; .[$h.verdict] += 1)),
     homes: $homes}') || die "could not assemble the report"

stamped=1
if mkdir -p "$ROOT/state/rollover" 2>/dev/null &&
  tmp=$(mktemp "$ROOT/state/rollover/.coverage.XXXXXX" 2>/dev/null) &&
  printf '%s\n' "$REPORT" > "$tmp" && mv -f "$tmp" "$STAMP"; then
  stamped=0
fi

if [ "$JSON" = 1 ]; then
  printf '%s\n' "$REPORT"
else
  printf '%s' "$REPORT" | jq -r '
    def pad2: tostring | if length < 2 then "0" + . else . end;
    def age: if . == null then "?" elif . < 60 then "\(.)s" elif . < 3600 then "\(. / 60 | floor)m"
      elif . < 86400 then "\(. / 3600 | floor)h\((. % 3600) / 60 | floor | pad2)m" else "\(. / 86400 | floor)d" end;
    def from: {"hook": "the hook record", "stop-record": "the Stop record", "transcript": "the transcript"}[.] // .;
    . as $r
    | "Coverage at \($r.generated_at | strflocaltime("%Y-%m-%d %H:%M")) - \($r.summary.homes) homes: "
      + (["covered", "deaf", "unread", "unreachable", "unreadable", "not-a-session"]
         | map(select($r.summary[.]) | "\($r.summary[.]) \(.)") | join(", ")),
      (if $r.timer.last_run_at == null then "Timer: no run recorded."
       elif $r.timer.stale then "Timer: STOPPED? its last run was \($r.timer.age_seconds | age) ago."
       else "Timer: last run \($r.timer.age_seconds | age) ago." end),
      ($r.homes[]
       | "",
         "\(.role): \(.verdict | ascii_upcase)"
           + (if (.problems | length) > 1 then " (also \(.problems[1:] | join(", ")))" else "" end),
         "  session:  " + (if .session.running then
             "\(.session.harness // "unknown harness") pid \(.session.pid // "?")"
             + (if .session.name then " \"\(.session.name)\"" else "" end)
             + ", \(.session.status // "state unknown"), id \(.session.session_id // "unknown")"
           else "none" end),
         "  loop:     \(.loop.state)" + (if .loop.reason != "" then " - \(.loop.reason)" else "" end),
         (if .queue then "  queued:   \(.queue.count) record(s), the oldest \(.queue.oldest_age_seconds | age) old" else empty end),
         "  typed:    " + (if .typed_line.reachable then "reachable" else "no - \(.typed_line.reason // "unknown")" end),
         "  size:     " + (if .size.source == "none" then "none"
             else "\(.size.tokens) tokens from \(.size.source | from), \(.size.age_seconds | age) old" end)
           + (if .transcript then "; idle \(.transcript.idle_seconds | age); cache \(.transcript.cache_kind), "
               + "\(.transcript.cache_age_seconds | age) old"
               + (if .transcript.cache_warm == true then " (warm)" elif .transcript.cache_warm == false then " (cold)" else "" end)
             else "" end),
         "  rollover: " + (if .registered then "registered" elif .registration == "other-session" then "registered to an earlier session" else "not registered" end)
           + ", live " + (if .live_roll.on then "yes (\(.live_roll.by | join(" and ")))" else "no" end)
           + ", last roll " + (if .last_roll then "\(.last_roll.outcome) (verify \(.last_roll.verify)) \(.last_roll.age_seconds | age) ago" else "never" end),
         (if .hint then "  do:       \(.hint)" else empty end))'
fi

[ "$stamped" = 0 ] || die "could not write the stamp $STAMP"
