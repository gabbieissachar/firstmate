#!/usr/bin/env bash
# fm-heavy.sh - take turns for heavy commands. One queue for Swift and Xcode
# work, one for every other heavy command, shared by every home and repository
# on this machine. A job puts it in front of its command: it waits for a turn,
# runs the command under a time limit, and can say who holds each turn.
#
# Usage, usually through a link named fm-heavy on PATH:
#   fm-heavy.sh run <swift|heavy> [--limit <minutes>] [--wait <minutes>]
#                   [--label <text>] -- <command> [args...]
#   fm-heavy.sh status
#   fm-heavy.sh --help
#
# Needs lockf, which macOS ships, and perl. Without them run and status refuse
# with exit 2 and run nothing. There is no daemon and no configuration file:
# nothing changes for a job that does not call the tool.
#
# The turn. At most one job holds each queue. The lock is the kernel's flock on
# <folder>/<queue>.lock, the same lock `lockf -k <file> <command>` takes, so
# plain lockf -k users and this tool exclude each other on one file, and a hard
# link gives that file a second path. The folder is
# ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/heavy; FM_HEAVY_DIR overrides
# it for tests and labs. The lock files are never removed or truncated. The
# record files beside them only describe.
#
# The wait is a blocking flock(2), made through perl on a descriptor the tool
# keeps open. It is not `lockf -t <seconds> <descriptor>`: Apple's lockf retries
# a descriptor without blocking (seen on macOS 26.5), so every waiter would keep
# a processor busy and would have no place in line. status uses that form with
# `-t 0`, which tries once.
#
# Rules:
#   order    first come, first served, as the kernel hands out the lock
#   --limit  minutes counted from the start of the turn, not of the wait:
#            1 to 90, by default 20 for swift and 30 for heavy. At the limit the
#            command's process group gets TERM, and KILL 15 seconds later.
#   --wait   minutes to wait for the turn: 0 to 1440, by default 120
#   --label  what status shows; by default the command's name
#   exit     the command's own status, except 124 (stopped at the limit), 75 (no
#            turn within --wait, nothing ran) and 2 (wrong use, or no turn can be
#            taken here, nothing ran). HUP, INT or TERM to the tool gives 128 plus
#            the signal's number, after the command has ended.
#   output   one line on stderr when the turn starts and one when it ends
#   input    a pipe or file on standard input reaches the command; a terminal is
#            replaced by /dev/null
#   nesting  the command gets FM_HEAVY_HELD=<queue>. Inside a turn a call for the
#            same queue just runs, and a call for the other queue is refused, so
#            no job holds one turn while it waits for the other. FM_HEAVY_HELD_PID
#            names the holder, and a value left over from an ended turn is
#            ignored.
#   dying    a command that ends frees the turn, also when it leaves a helper
#            running. A killed tool frees the turn at once, and its command is
#            ended within 15 seconds. A restart leaves nothing to clean. A child
#            that moved itself to its own process group is not ended by any of
#            this.
#   records  label, home, task id, folder, process id and times. Never the
#            command line, which can carry a token.
#
# status prints per queue "free", or the label, home, task, folder, process,
# time held and limit of the holder, then the waiting jobs. It asks the lock
# first, so an old record never shows a dead holder. A held lock with no record
# belongs to a plain lockf, whose process and age it prints.
#
# FM_HEAVY_TEST_LIMIT_SECONDS and FM_HEAVY_TEST_WAIT_SECONDS replace the two
# times in seconds, only under FM_TEST_SEAM=1.
set -u

SCRIPT_PATH=${BASH_SOURCE[0]}
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 2
  SCRIPT_TARGET=$(readlink "$SCRIPT_PATH") || exit 2
  case "$SCRIPT_TARGET" in
    /*) SCRIPT_PATH=$SCRIPT_TARGET ;;
    *) SCRIPT_PATH="$SCRIPT_DIR/$SCRIPT_TARGET" ;;
  esac
done
SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname "$SCRIPT_PATH")" 2>/dev/null && pwd -P) || exit 2

die() {
  printf 'fm-heavy: %s\n' "$*" >&2
  exit 2
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh" || die "cannot load $SCRIPT_DIR/fm-timeout-lib.sh, so nothing was run"

usage() {
  printf '%s\n' \
    'usage: fm-heavy run <swift|heavy> [--limit <minutes>] [--wait <minutes>] [--label <text>] -- <command> [args...]' \
    '       fm-heavy status' >&2
  exit 2
}

fm_heavy_dir() {
  printf '%s' "${FM_HEAVY_DIR:-${XDG_STATE_HOME:-${HOME:?HOME is required}/.local/state}/firstmate/heavy}"
}

fm_heavy_require() {
  command -v lockf >/dev/null 2>&1 ||
    die 'this machine has no lockf, so no turn can be taken and nothing was run (turns work on macOS)'
  command -v perl >/dev/null 2>&1 ||
    die 'this machine has no perl, so no turn can be taken and nothing was run'
}

# A whole number from <min> to <max>, printed without leading zeros.
fm_heavy_whole() {  # <value> <min> <max>
  case "$1" in '' | *[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 4 ] || return 1
  [ "$((10#$1))" -ge "$2" ] && [ "$((10#$1))" -le "$3" ] || return 1
  printf '%s' "$((10#$1))"
}

# One printable line of at most <max> characters.
fm_heavy_clean() {  # <text> <max>
  local text
  text=$(printf '%s' "$1" | LC_ALL=C tr '[:cntrl:]' ' ')
  printf '%s' "${text:0:$2}"
}

fm_heavy_alive() {  # <pid>
  case "${1:-}" in '' | 0* | *[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null
}

fm_heavy_load() {
  local load
  if [ -r /proc/loadavg ]; then
    load=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
  else
    load=$(PATH="$PATH:/usr/sbin" sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')
  fi
  printf '%s' "${load:-unknown}"
}

fm_heavy_minutes() {  # <seconds> -> minutes with one decimal
  printf '%d.%d' "$(($1 / 60))" "$((($1 % 60) / 6))"
}

fm_heavy_span() {  # <seconds>
  if [ "$1" -ge 3600 ]; then
    printf '%dh%02dm' "$(($1 / 3600))" "$((($1 % 3600) / 60))"
  else
    printf '%dm%02ds' "$(($1 / 60))" "$(($1 % 60))"
  fi
}

# --- records ----------------------------------------------------------------

# Writes this job's record whole, so a reader never sees half of one.
fm_heavy_write_record() {  # <path> <since-epoch>
  local temp="${1%/*}/.record.$$"
  {
    printf 'label=%s\nhome=%s\ntask=%s\nfolder=%s\n' "$LABEL" "$HOME_NAME" "$TASK" "$FOLDER"
    printf 'pid=%s\nsince=%s\nlimit=%s\n' "$$" "$2" "$LIMIT_MINUTES"
  } 2>/dev/null >"$temp" && mv -f "$temp" "$1" 2>/dev/null
}

# Sets REC_*. Fails for a missing or unusable record.
fm_heavy_read_record() {  # <path>
  local line
  REC_LABEL='' REC_HOME='' REC_TASK='' REC_FOLDER='' REC_PID='' REC_SINCE='' REC_LIMIT=''
  [ -f "$1" ] && [ -r "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      label=*) REC_LABEL=$(fm_heavy_clean "${line#label=}" 80) ;;
      home=*) REC_HOME=$(fm_heavy_clean "${line#home=}" 80) ;;
      task=*) REC_TASK=$(fm_heavy_clean "${line#task=}" 80) ;;
      folder=*) REC_FOLDER=$(fm_heavy_clean "${line#folder=}" 200) ;;
      pid=*) REC_PID=${line#pid=} ;;
      since=*) REC_SINCE=${line#since=} ;;
      limit=*) REC_LIMIT=${line#limit=} ;;
    esac
  done 2>/dev/null <"$1"
  case "$REC_PID" in '' | 0* | *[!0-9]*) return 1 ;; esac
  case "$REC_SINCE" in '' | 0* | *[!0-9]*) return 1 ;; esac
  case "$REC_LIMIT" in '' | *[!0-9]*) REC_LIMIT='?' ;; esac
  [ "${#REC_SINCE}" -le 12 ]
}

fm_heavy_describe() {  # prints the record last read
  printf '"%s" (home %s, task %s, process %s, folder %s)' \
    "$REC_LABEL" "$REC_HOME" "$REC_TASK" "$REC_PID" "$REC_FOLDER"
}

# --- run --------------------------------------------------------------------

FM_HEAVY_CHILD=''
FM_HEAVY_STATUS=0
FM_HEAVY_SIGNAL=0
WAITER_RECORD=''
HOLDER_RECORD=''

fm_heavy_signal() {  # <exit status for the signal>
  FM_HEAVY_SIGNAL=$1
  [ -z "$FM_HEAVY_CHILD" ] || kill -TERM "$FM_HEAVY_CHILD" 2>/dev/null
}

fm_heavy_forget() {
  [ -z "$WAITER_RECORD" ] || rm -f "$WAITER_RECORD" 2>/dev/null
  [ -z "$HOLDER_RECORD" ] || rm -f "$HOLDER_RECORD" 2>/dev/null
}

# Waits for FM_HEAVY_CHILD to be gone, also across a signal, which interrupts
# `wait`, and forwards one that arrived before the child's pid was known.
fm_heavy_wait_child() {
  [ "$FM_HEAVY_SIGNAL" = 0 ] || kill -TERM "$FM_HEAVY_CHILD" 2>/dev/null
  while :; do
    if wait "$FM_HEAVY_CHILD" 2>/dev/null; then FM_HEAVY_STATUS=0; else FM_HEAVY_STATUS=$?; fi
    kill -0 "$FM_HEAVY_CHILD" 2>/dev/null || break
  done
  FM_HEAVY_CHILD=''
}

# Takes the lock on descriptor 9, waiting in the kernel's queue. The lock
# belongs to the open file, so it stays with this shell when perl exits.
# Status 75, or 142 from the alarm, means the wait ran out. A waiter whose tool
# was killed stays in line until its turn and then passes it on at once, so it
# holds none of the caller's streams.
fm_heavy_take_lock() {  # <seconds>
  exec perl -MFcntl=:flock -e '
    my $seconds = shift;
    open(my $lock, ">>&=", 9) or exit 1;
    if (!$seconds) { exit(flock($lock, LOCK_EX | LOCK_NB) ? 0 : 75) }
    $SIG{ALRM} = "DEFAULT";
    alarm $seconds;
    until (flock($lock, LOCK_EX)) { exit 1 unless $!{EINTR} }
  ' "$1" </dev/null >/dev/null 2>&1
}

# The command must not inherit descriptor 9: a helper it leaves running would
# keep the turn for ever.
fm_heavy_bounded() {  # <seconds> <command...>, in a subshell
  local seconds=$1
  shift
  # The watchdog's perl hands a lone argument to a shell, which would split a
  # path at its spaces. This runs it as one program, with the same 127.
  # shellcheck disable=SC2016 # expanded by perl
  [ "$#" -gt 1 ] || set -- perl -e 'exec { $ARGV[0] } @ARGV; exit 127' -- "$1"
  exec 9>&-
  FM_EXEC_TIMED_OWNER_PID=$$
  fm_exec_timed "$seconds" 15 "$@"
}

fm_heavy_run() {
  local queue=${1:-} limit='' wait_minutes=120 label='' limit_seconds wait_seconds
  local dir lock record since started ran status note=''

  case "$queue" in
    swift) limit=20 ;;
    heavy) limit=30 ;;
    *) usage ;;
  esac
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --limit)
        [ "$#" -ge 2 ] || usage
        limit=$(fm_heavy_whole "$2" 1 90) || die '--limit takes a whole number of minutes from 1 to 90'
        shift 2
        ;;
      --wait)
        [ "$#" -ge 2 ] || usage
        wait_minutes=$(fm_heavy_whole "$2" 0 1440) || die '--wait takes a whole number of minutes from 0 to 1440'
        shift 2
        ;;
      --label)
        [ "$#" -ge 2 ] || usage
        label=$2
        shift 2
        ;;
      --)
        shift
        break
        ;;
      *) usage ;;
    esac
  done
  [ "$#" -gt 0 ] || usage

  if [ -n "${FM_HEAVY_HELD:-}" ] && fm_heavy_alive "${FM_HEAVY_HELD_PID:-}"; then
    [ "$FM_HEAVY_HELD" = "$queue" ] && exec "$@"
    die "refused: this job holds the $FM_HEAVY_HELD turn and must not wait for the $queue turn while it does; nothing was run"
  fi

  fm_heavy_require
  limit_seconds=$((limit * 60))
  wait_seconds=$((wait_minutes * 60))
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    limit_seconds=${FM_HEAVY_TEST_LIMIT_SECONDS:-$limit_seconds}
    wait_seconds=${FM_HEAVY_TEST_WAIT_SECONDS:-$wait_seconds}
  fi
  LIMIT_MINUTES=$limit
  LABEL=$(fm_heavy_clean "${label:-${1##*/}}" 80)
  HOME_NAME=${FM_HOME:-}
  HOME_NAME=${HOME_NAME%/}
  HOME_NAME=$(fm_heavy_clean "${HOME_NAME##*/}" 80)
  HOME_NAME=${HOME_NAME:--}
  TASK=$(fm_heavy_clean "${FM_TASK_ID:--}" 80)
  FOLDER=$(fm_heavy_clean "$(pwd -P 2>/dev/null || printf '%s' -)" 200)

  dir=$(fm_heavy_dir)
  lock="$dir/$queue.lock"
  mkdir -p "$dir" 2>/dev/null
  [ -d "$dir" ] && [ -w "$dir" ] ||
    die "cannot write $dir, so no turn can be taken and nothing was run"
  { exec 9>>"$lock"; } 2>/dev/null ||
    die "cannot open $lock, so no turn can be taken and nothing was run"

  for record in "$dir/$queue".waiter.*; do
    fm_heavy_read_record "$record" && ! fm_heavy_alive "$REC_PID" && rm -f "$record" 2>/dev/null
  done

  trap fm_heavy_forget EXIT
  trap 'fm_heavy_signal 129' HUP
  trap 'fm_heavy_signal 130' INT
  trap 'fm_heavy_signal 143' TERM

  since=$(date +%s)
  WAITER_RECORD="$dir/$queue.waiter.$$"
  fm_heavy_write_record "$WAITER_RECORD" "$since" ||
    die "cannot write $dir, so no turn can be taken and nothing was run"

  [ "$FM_HEAVY_SIGNAL" = 0 ] || exit "$FM_HEAVY_SIGNAL"
  fm_heavy_take_lock "$wait_seconds" &
  FM_HEAVY_CHILD=$!
  fm_heavy_wait_child
  if [ "$FM_HEAVY_SIGNAL" != 0 ]; then
    printf 'fm-heavy: stopped while waiting for the %s turn, nothing was run\n' "$queue" >&2
    exit "$FM_HEAVY_SIGNAL"
  fi
  started=$(date +%s)
  case "$FM_HEAVY_STATUS" in
    0) ;;
    75 | 142)
      printf 'fm-heavy: no %s turn for "%s" after %s min of waiting, so nothing was run; fm-heavy status shows who holds it\n' \
        "$queue" "$LABEL" "$(fm_heavy_minutes "$((started - since))")" >&2
      exit 75
      ;;
    *) die "cannot lock $lock, so no turn was taken and nothing was run" ;;
  esac

  record="$dir/$queue.holder"
  rm -f "$record" 2>/dev/null
  fm_heavy_write_record "$record" "$started" && HOLDER_RECORD=$record
  rm -f "$WAITER_RECORD" 2>/dev/null
  WAITER_RECORD=''
  printf 'fm-heavy: %s turn started for "%s" after %s min of waiting, load %s\n' \
    "$queue" "$LABEL" "$(fm_heavy_minutes "$((started - since))")" "$(fm_heavy_load)" >&2

  export FM_HEAVY_HELD="$queue" FM_HEAVY_HELD_PID="$$"
  [ "$FM_HEAVY_SIGNAL" = 0 ] || exit "$FM_HEAVY_SIGNAL"
  # Its own process group, so a KILL of this tool's whole group still leaves the
  # watchdog alive to end the command.
  set -m
  fm_timeout_background fm_heavy_bounded "$limit_seconds" "$@"
  FM_HEAVY_CHILD=$!
  set +m
  fm_heavy_wait_child

  ran=$(($(date +%s) - started))
  status=$FM_HEAVY_STATUS
  if [ "$FM_HEAVY_SIGNAL" != 0 ]; then
    status=$FM_HEAVY_SIGNAL
  elif [ "$status" -eq 124 ] && [ "$ran" -ge "$limit_seconds" ]; then
    note="; stopped at the $limit min limit - ask for more with --limit <minutes>, up to 90"
  fi
  fm_heavy_forget
  HOLDER_RECORD=''
  printf 'fm-heavy: %s turn ended for "%s": waited %s min, ran %s min, exit %s, load %s%s\n' \
    "$queue" "$LABEL" "$(fm_heavy_minutes "$((started - since))")" \
    "$(fm_heavy_minutes "$ran")" "$status" "$(fm_heavy_load)" "$note" >&2
  exit "$status"
}

# --- status -----------------------------------------------------------------

# Tries the lock once and gives it back at once.
fm_heavy_probe() {  # <lock> -> free, held or unknown
  local status=0
  { (lockf -s -t 0 9) 9<"$1"; } 2>/dev/null || status=$?
  case "$status" in
    0) printf 'free' ;;
    75) printf 'held' ;;
    *) printf 'unknown' ;;
  esac
}

fm_heavy_elapsed() {  # <pid> -> seconds it has run, from ps's [[dd-]hh:]mm:ss
  local text days=0 first second third
  text=$(ps -o etime= -p "$1" 2>/dev/null | tr -d ' ')
  case "$text" in
    '' | *[!0-9:-]*) return 1 ;;
    *-*)
      days=${text%%-*}
      text=${text#*-}
      ;;
  esac
  IFS=: read -r first second third <<EOF
$text
EOF
  if [ -n "$third" ]; then
    printf '%s' "$((10#$days * 86400 + 10#$first * 3600 + 10#$second * 60 + 10#$third))"
  else
    printf '%s' "$((10#$days * 86400 + 10#$first * 60 + 10#$second))"
  fi
}

# The process that has <lock> open and is none of this tool's waiting jobs: a
# lockf if there is one, else the oldest.
fm_heavy_plain_holder() {  # <lock> <waiting-pids>
  local pid parent name age rank best='' best_name='' best_age=-1 best_rank=-1
  for pid in $(PATH="$PATH:/usr/sbin" lsof -t -- "$1" 2>/dev/null); do
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case " $2 " in *" $pid "* | *" ${parent:-none} "*) continue ;; esac
    name=$(ps -o comm= -p "$pid" 2>/dev/null)
    name=${name##*/}
    age=$(fm_heavy_elapsed "$pid") || continue
    rank=0
    [ "$name" != lockf ] || rank=1
    if [ "$rank" -gt "$best_rank" ] || { [ "$rank" -eq "$best_rank" ] && [ "$age" -gt "$best_age" ]; }; then
      best=$pid best_name=$name best_age=$age best_rank=$rank
    fi
  done
  if [ -n "$best" ]; then
    printf 'process %s (%s), running %s' "$best" "$(fm_heavy_clean "$best_name" 40)" "$(fm_heavy_span "$best_age")"
  else
    printf 'process unknown'
  fi
}

# The live waiting jobs of a queue, oldest first: "<since> <pid> <record>".
fm_heavy_waiting() {  # <dir> <queue> <holder-pid>
  local record
  for record in "$1/$2".waiter.*; do
    if ! fm_heavy_read_record "$record" || ! fm_heavy_alive "$REC_PID"; then
      continue
    fi
    [ "$REC_PID" != "$3" ] || continue
    printf '%s %s %s\n' "$REC_SINCE" "$REC_PID" "$record"
  done | sort -n -k1,1 -k2,2
}

fm_heavy_status_queue() {  # <dir> <queue>
  local lock="$1/$2.lock" holder="$1/$2.holder" state=free holder_pid='' now since pid record pids
  if [ -e "$lock" ]; then
    state=$(fm_heavy_probe "$lock")
    # A held lock with no record can also be a turn just taken, or one being
    # tried by another status, so look once more before calling it plain lockf.
    if [ "$state" = held ] && ! { fm_heavy_read_record "$holder" && fm_heavy_alive "$REC_PID"; }; then
      sleep 0.3
      state=$(fm_heavy_probe "$lock")
    fi
  fi
  now=$(date +%s)
  case "$state" in
    free) printf '%s: free\n' "$2" ;;
    held)
      if fm_heavy_read_record "$holder" && fm_heavy_alive "$REC_PID"; then
        holder_pid=$REC_PID
        printf '%s: held %s of %s min by %s\n' \
          "$2" "$(fm_heavy_span "$((now - REC_SINCE))")" "$REC_LIMIT" "$(fm_heavy_describe)"
      else
        pids=$(fm_heavy_waiting "$1" "$2" '' | awk '{printf "%s ", $2}')
        printf '%s: held by a plain lockf - %s\n' "$2" "$(fm_heavy_plain_holder "$lock" "$pids")"
      fi
      ;;
    *) printf '%s: cannot tell whether the turn is held (%s)\n' "$2" "$lock" ;;
  esac
  fm_heavy_waiting "$1" "$2" "$holder_pid" | while read -r since pid record; do
    fm_heavy_read_record "$record" || continue
    printf '  waiting %s: %s\n' "$(fm_heavy_span "$((now - since))")" "$(fm_heavy_describe)"
  done
}

fm_heavy_status() {
  local dir
  fm_heavy_require
  dir=$(fm_heavy_dir)
  fm_heavy_status_queue "$dir" swift
  fm_heavy_status_queue "$dir" heavy
}

case "${1:-}" in
  run)
    shift
    fm_heavy_run "$@"
    ;;
  status)
    [ "$#" -eq 1 ] || usage
    fm_heavy_status
    ;;
  -h | --help) awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$SCRIPT_PATH" ;;
  *) usage ;;
esac
