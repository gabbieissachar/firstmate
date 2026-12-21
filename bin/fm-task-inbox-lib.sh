#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, the Claude hook notice with its exact
# acknowledging command and allow rule, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the backend endpoint carries
# only a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>\t<verdict>"
#   <task>.inbox/.busy-state   busy interval: "<msg>\t<count>\t<since-epoch>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   body-terminator=1          present on records written with a synthetic final newline
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Mid-turn delivery: the Stop hook below fires only when a turn ends, and a
# worker held in one long turn (a blocking wait on a shared lock, hours long)
# never ends one, so a request in its inbox would sit unread. A Claude worker
# therefore also carries a PreToolUse step, bin/fm-task-inbox-pretool.sh, that
# surfaces a waiting context-rollover request at its next tool call, once per
# record. Only that request is surfaced mid-turn (fm_task_inbox_is_rollover_request):
# its text is written to be read in the middle of a turn, and every other steer
# still waits for the turn boundary.
#
# Claude hook notice: a Claude worker is also woken by the Stop hook
# bin/fm-task-inbox-wake.sh, which types nothing and prints
# fm_task_inbox_hook_notice, the doorbell line plus the exact command that
# acknowledges each pending record (fm_task_inbox_ack_command). A hook-woken turn
# has no typed doorbell to follow, and a worker-composed acknowledgement is a
# permission decision Claude's auto mode can refuse, which leaves the record
# unhandled for the re-ring ladder below. The printed command runs
# bin/fm-task-inbox-ack.sh, a wrapper that validates its one argument (a record
# number) and moves only that record out of $FM_TASK_INBOX into handled/, and
# bin/fm-spawn.sh writes the allow rule for that wrapper
# (fm_task_inbox_ack_allow_rule) into the worker's per-task settings, so the
# move is never classified and the rule's one wildcard is an argument the
# wrapper checks.
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# elapsed FM_TASK_INBOX_BUSY_SECS (default BUSY_TURN_MAX_SECS) since the first
# consecutive busy-deferred due check. At that bound the same escalation path
# surfaces a stuck-busy reason without submission; the reason includes the
# elapsed seconds. FM_TASK_INBOX_BUSY_MAX, when set, switches the bound to a
# count of consecutive busy-deferred due polls instead.
# An allowed due check or acknowledgement resets both the count and start time.
# Legacy two-field busy records start their time bound on the next busy check.
# fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below) and
# bin/fm-busy-lib.sh's classifier (sourced on first use); the other helpers are
# dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh, and tests. No
# side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_SECS    default 3600 or BUSY_TURN_MAX_SECS; elapsed busy bound
#   FM_TASK_INBOX_BUSY_MAX     test/compatibility override for count-based escalation

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5
FM_TASK_INBOX_DOORBELL_HEAD=': Firstmate instruction waiting:'

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

fm_task_inbox_busy_secs() {
  local s=${FM_TASK_INBOX_BUSY_SECS:-${BUSY_TURN_MAX_SECS:-3600}}
  case "$s" in ''|*[!0-9]*) s=3600 ;; esac
  printf '%s' "$s"
}

# Persist before returning "<count> <since-epoch>", so a fresh watcher continues
# the same bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count since now
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count since < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || { count=0; since=; }
  case "${count:-}" in ''|*[!0-9]*) count=0; since= ;; esac
  [ -f "$3" ] || { printf '0 0'; return 0; }
  now=$(date +%s)
  case "${since:-}" in ''|*[!0-9]*) since=$now ;; esac
  if [ "${#since}" -gt 10 ] || [ "$since" -eq 0 ] || [ "$since" -gt "$now" ]; then
    since=$now
  fi
  since=$((10#$since))
  count=$((count + 1))
  if ! { printf '%s\t%s\t%s\n' "$base" "$count" "$since" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0 0'; return 0; }
    return 1
  fi
  printf '%s %s' "$count" "$since"
}

fm_task_inbox_busy_age() {  # <state-dir> <task-id>
  local dir first now
  dir=$(fm_task_inbox_dir "$1" "$2")
  IFS=$(printf '\t') read -r _ _ first < "$dir/.busy-state" 2>/dev/null || first=0
  case "$first" in ''|*[!0-9]*) first=0 ;; esac
  [ "$first" -gt 0 ] || { printf '0'; return 0; }
  now=$(date +%s)
  [ "$now" -ge "$first" ] || now=$first
  printf '%s' "$((now - first))"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

# Serializes a local inbox enqueue with parking the same task.
fm_task_inbox_delivery_lock_path() {  # <state-dir> <task-id>
  printf '%s/.%s.inbox-delivery.lock' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$text" in
      *$'\n') : ;;
      *) printf 'body-terminator=1\n' ;;
    esac
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    case "$text" in
      *$'\n') printf '%s' "$text" ;;
      *) printf '%s\n' "$text" ;;
    esac
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body and delivery mode already exists, unhandled or acknowledged in handled/,
# no new record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  local first_line=${3%%$'\n'*} scan_dir
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want"; then
      # One grep per directory replaces per-record parsing of unrelated history.
      # Header/other-line hits are harmless: mode and exact body still decide.
      # Empty bodies also match the separator, including empty legacy records.
      [ -n "$text" ] || first_line=--
      while IFS= read -r -d '' f; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        if [ "$delivery_mode" = fire-and-forget ]; then
          fm_task_inbox_is_fire_and_forget "$f" || continue
        elif fm_task_inbox_is_fire_and_forget "$f"; then
          continue
        fi
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done < <(
        # Expand handled/ only AFTER scanning pending records: an acknowledgement
        # racing grep must remain visible even if its original path disappeared.
        for scan_dir in "$dir" "$dir/handled"; do
          # A read/argument-limit error must not turn an exact retry into a new
          # request. Fall back to the original scan only on error, not no-match.
          LC_ALL=C grep -lFx --null -- "$first_line" "$scan_dir"/*.msg 2>/dev/null || {
            [ "$?" -eq 1 ] || printf '%s\0' "$scan_dir"/*.msg
          }
        done
      )
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local meta body_offset synthetic total count
  [ -f "$1" ] || return 1
  meta=$(LC_ALL=C awk '
    $0 == "body-terminator=1" { synthetic=1 }
    { bytes += length($0) + 1 }
    $0 == "--" { printf "%d\t%d\n", bytes, synthetic; exit }
  ' "$1") || return 1
  IFS=$(printf '\t') read -r body_offset synthetic <<EOF
$meta
EOF
  case "$body_offset" in ''|*[!0-9]*) return 1 ;; esac
  total=$(wc -c < "$1") || return 1
  count=$((total - body_offset))
  if [ "$synthetic" = 1 ]; then
    [ "$count" -gt 0 ] || return 1
    count=$((count - 1))
  fi
  dd if="$1" bs=1 skip="$body_offset" count="$count" 2>/dev/null
}

# The constant self-describing doorbell line for the inbox containing a record.
# It resolves the inbox through the literal "$FM_TASK_INBOX" that
# bin/fm-spawn.sh exports into every launch. The short `<task>.inbox` name is
# retained only as a fallback for a worker launched before that export, whose
# brief carries the full path. Keeping the normal line independent of the home
# depth prevents it wrapping past what a harness composer read can prove. The
# leading `: ` is the POSIX shell no-op, so a doorbell typed into a bare shell
# runs nothing. A non-printable fallback name fails without output so terminal
# controls never reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path> [named]
  local dir=${1%/*} abs name LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  # A session fm-control adopted was not launched by fm-spawn, so it has no
  # $FM_TASK_INBOX to resolve (bin/fm-adopt-lib.sh leaves this marker in the
  # inbox). Its line names the directory itself, quoted so a path with a space
  # or a quote still reads as one word. The second argument `named` asks for
  # the same form without the marker: a worker Herdr reopened without its task
  # setup has the same empty variable (bin/fm-ring-idle-lib.sh).
  if [ "${2:-}" = named ] || [ -e "$abs/.doorbell-path" ]; then
    case "$abs" in *[![:print:]]*) return 1 ;; esac
    printf "%s read, act on and mv each '%s'/*.msg to handled/." "$FM_TASK_INBOX_DOORBELL_HEAD" "${abs//\'/\'\\\'\'}"
    return 0
  fi
  # shellcheck disable=SC2016 # the worker's own shell expands the literal $FM_TASK_INBOX
  printf '%s read, act on and mv each "$FM_TASK_INBOX"/*.msg to handled/.' "$FM_TASK_INBOX_DOORBELL_HEAD"
}

# The doorbell line with no path at all, for a pane too narrow for the
# path-bearing form to stay on one row: it sends the worker to the steering
# inbox its brief names. It keeps the leading `: Firstmate instruction waiting:`
# that a worker's brief and bin/fm-captain-typed.sh recognise as Firstmate's.
fm_task_inbox_pointer_doorbell_line() {
  printf '%s see the steering inbox named in your brief.' "$FM_TASK_INBOX_DOORBELL_HEAD"
}

# The acknowledgement a worker runs, as one exact command: the validating
# wrapper bin/fm-task-inbox-ack.sh of this tree and the record's number (001).
# The wrapper path is the real directory of this library; a path made only of
# the bytes below needs no shell quoting, so the command and its allow rule are
# the same plain text, and any other path is single-quoted and gets no allow
# rule.
_fm_task_inbox_ack_bare() {  # <path>
  case "$1" in
    ''|*[!A-Za-z0-9_./+@-]*) return 1 ;;
  esac
}

_fm_task_inbox_ack_word() {  # <path>
  if _fm_task_inbox_ack_bare "$1"; then
    printf '%s' "$1"
  else
    printf "'"
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
    printf "'"
  fi
}

_fm_task_inbox_ack_script() {
  local dir
  dir=$(cd "$_FM_TASK_INBOX_LIB_DIR" 2>/dev/null && pwd -P) || return 1
  printf '%s/fm-task-inbox-ack.sh' "$dir"
}

fm_task_inbox_ack_command() {  # <record-path>
  local script name=${1##*/}
  script=$(_fm_task_inbox_ack_script) || return 1
  printf '%s %s' "$(_fm_task_inbox_ack_word "$script")" "${name%.msg}"
}

# The Claude permission rule covering that command: the wrapper with any
# argument, which the wrapper itself validates. It prints nothing and fails for
# a wrapper path that needs quoting, leaving that tree to the ordinary
# permission decision.
fm_task_inbox_ack_allow_rule() {
  local script
  script=$(_fm_task_inbox_ack_script) || return 1
  _fm_task_inbox_ack_bare "$script" || return 1
  printf 'Bash(%s *)' "$script"
}

# The text the Stop-hook waiter prints: the doorbell line, then the exact
# acknowledging command for each pending record path given, oldest first.
fm_task_inbox_hook_notice() {  # <record-path>...
  local rec
  fm_task_inbox_doorbell_line "$1" || return 1
  printf '\n'
  printf 'Acknowledge each record once you have acted on it by running exactly its command below instead of your own mv; the command checks the record and files it in handled/:\n'
  for rec in "$@"; do
    fm_task_inbox_ack_command "$rec"
    printf '\n'
  done
}

# The opening words of the context-rollover request a worker is sent
# (bin/fm-rollover.sh worker_request prints them first, and owns the rest of the
# request). They are what bin/fm-task-inbox-pretool.sh looks for to tell that
# record apart from an ordinary steer.
FM_TASK_INBOX_ROLLOVER_HEAD='Context rollover: your session has passed its context threshold'

# 0 when <record-path> carries a context-rollover request: its body's first
# line opens with the words above.
fm_task_inbox_is_rollover_request() {  # <record-path>
  local first
  first=$(fm_task_inbox_body "$1" 2>/dev/null | sed -n '1p')
  case "$first" in
    "$FM_TASK_INBOX_ROLLOVER_HEAD"*) return 0 ;;
  esac
  return 1
}

# The text the PreToolUse step prints (bin/fm-task-inbox-pretool.sh): why this
# arrives mid-turn, then the same doorbell line and acknowledging commands the
# Stop-hook waiter prints.
fm_task_inbox_pretool_notice() {  # <record-path>...
  printf 'A steering message from Firstmate reached your inbox while you were in the middle of a turn. Your turn has not ended, so no later wake will deliver it: finish the step you are on, then read and act on it now.\n'
  fm_task_inbox_hook_notice "$@"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped because the composer PROVENLY holds pending text
# and recovery did not proceed (the watcher re-rings later), 2 the backend
# send failed, 3 skipped because the endpoint is positively dead or missing
# (nothing typed; recovery owns the record). No return value is delivery
# proof; the acknowledgement move is the only delivery signal.
# The skip is deliberately narrow: only an exact `pending` verdict can defer,
# because there our Enter could submit someone's real half-typed content.
# `pending-unproven` and `unknown` still ring - the worst outcome is a garbled
# CONSTANT line the worker recovers semantically, while skipping on ambiguous
# verdicts would starve a harness whose idle screen the classifier cannot
# positively identify (that classifier is advisory here by design).
# Recovering an unsubmitted doorbell keeps it from blocking every later ring.
# fm_task_inbox_composer_holds decides whether the pending input is that
# doorbell, including the Herdr Claude fallback. The pending path rereads the
# composer before a single Enter retry. "Busy" there needs a native busy verdict
# that the recorded task's shared classifier does not overrule
# (fm_task_inbox_ring_busy).
#
# Why a ring did not land: every nonzero return leaves one plain sentence in
# FM_TASK_INBOX_RING_REASON (empty after a ring that reached), so a caller can
# say WHY instead of only "the doorbell failed". The reason comes from the
# check that refused or, for a send the adapter reported failed, from the
# adapter's own note (bin/fm-backend.sh's fm_backend_send_note) or the error it
# printed. A caller must read it in the shell that called the ring, not through
# a command substitution. Like the return value, it is never delivery proof.
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict state notes='' errs='' note='' err='' rc=0
  FM_TASK_INBOX_RING_REASON=
  state=$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)
  case "$state" in
    dead|missing)
      FM_TASK_INBOX_RING_REASON="no agent is running at $target (the $backend backend reads it as $state), so nothing was typed"
      return 3
      ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    FM_TASK_INBOX_RING_REASON="the doorbell line could not be built because the inbox path has bytes outside printable ASCII; nothing was typed"
    return 2
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      if ! fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label"; then
        FM_TASK_INBOX_RING_REASON="the composer holds text that is not this doorbell, so it was left alone"
        return 1
      fi
      if fm_task_inbox_ring_busy "$backend" "$target" "$rec" "$label"; then
        FM_TASK_INBOX_RING_REASON="the composer holds an earlier copy of this doorbell but the agent is busy, so Enter was not sent"
        return 1
      fi
      if ! fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1; then
        FM_TASK_INBOX_RING_REASON="Enter could not be delivered to $target to submit the doorbell already in its composer"
        return 2
      fi
      sleep 0.3
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 0
      if ! fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1; then
        FM_TASK_INBOX_RING_REASON="the first Enter did not submit the doorbell and the retry Enter could not be delivered to $target"
        return 2
      fi
      return 0
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  notes=$(mktemp "${TMPDIR:-/tmp}/fm-ring-note.XXXXXX" 2>/dev/null) || notes=
  errs=$(mktemp "${TMPDIR:-/tmp}/fm-ring-err.XXXXXX" 2>/dev/null) || errs=
  if verdict=$(FM_BACKEND_SEND_NOTE_SINK=$notes fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>"${errs:-/dev/null}"); then
    # The verdict is read only to report a failed keystroke; every other value
    # (empty, pending, unknown, ...) is deliberately ignored, never proof.
    [ "$verdict" != send-failed ] || rc=2
  else
    rc=2
  fi
  if [ "$rc" -ne 0 ]; then
    [ -z "$notes" ] || note=$(sed -n '1p' "$notes" 2>/dev/null || true)
    [ -z "$errs" ] || err=$(sed -n '$p' "$errs" 2>/dev/null || true)
    FM_TASK_INBOX_RING_REASON=${note:-$err}
    [ -n "$FM_TASK_INBOX_RING_REASON" ] \
      || FM_TASK_INBOX_RING_REASON="the $backend adapter reported the send as failed and gave no further detail"
  fi
  [ -z "$notes" ] || rm -f "$notes"
  [ -z "$errs" ] || rm -f "$errs"
  return "$rc"
}

fm_task_inbox_ring_verdict() {  # <ring-status>
  case "$1" in
    0|reached) printf '%s' reached ;;
    1|skipped-pending) printf '%s' skipped-pending ;;
    2|failed|send-failed) printf '%s' send-failed ;;
    3|agent-exited) printf '%s' agent-exited ;;
    *) printf '%s' failed ;;
  esac
}

# Public command output uses the shorter B1 vocabulary. The ladder keeps the
# transport-specific `send-failed` spelling in .ring-state for diagnostics.
fm_task_inbox_public_ring_verdict() {  # <ring-status>
  [ "$1" = send-failed ] && printf '%s' failed || printf '%s' "$1"
}

fm_task_inbox_wake_armed() {  # <state-dir> <task-id> <record-path>
  local dir=${1%/}/$2.inbox base=${3##*/} owner pid
  grep -Fqx "$base" "$dir/.woken" 2>/dev/null || return 1
  owner="$dir/.wake-owner/pid"
  pid=$(cat "$owner" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

# Whether the ring's target is busy: the backend's native verdict is busy and,
# when the record's task has metadata, fm-busy-lib.sh's classifier agrees. A
# native read that is not busy never defers, so a stale recorded busy (a manual
# interrupt fires no Stop hook) cannot strand our doorbell. A native busy alone
# does not defer either: a Herdr `working` left over a Claude pane whose hooks
# report idle would keep skipping our doorbell while the watcher's guard calls
# the pane idle and spends the ladder toward a false escalation. The classifier
# gets the same 40-line tail the watcher passes, so its launch-prompt and
# launch-auth checks apply here too. Without metadata the native verdict stands.
fm_task_inbox_ring_busy() {  # <backend> <target> <record-path> [expected-label]
  local dir=${3%/*} state task harness tail40
  [ "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)" = busy ] || return 1
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  state=${dir%/*}
  [ -n "$task" ] && [ -f "$state/$task.meta" ] || return 0
  if ! declare -F fm_busy_is_busy >/dev/null; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-busy-lib.sh" || return 0
  fi
  harness=$(fm_meta_get "$state/$task.meta" harness)
  tail40=$(fm_backend_current_capture "$1" "$2" 40 "${4:-}" 2>/dev/null) || tail40=
  fm_busy_is_busy "$1" "$2" "$harness" "$task" "$state" "$tail40" 2>/dev/null
}

# Whether the composer holds the doorbell described by <line>.
fm_task_inbox_composer_holds() (  # <backend> <target> <line> [expected-label]
  local cap held want input head identity
  local blank_row=$'[^[:space:]][[:space:]]*\n[[:space:]]*\n[[:space:]]*[^[:space:]]'
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_current_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  fm_composer_extract_selected_content styled=0 "$cap" held || return 1
  [ -n "$held" ] || return 1
  held=$(printf '%s' "$held" | tr -d '[:space:]')
  want=$(printf '%s' "$3" | tr -d '[:space:]')
  [ "$held" != "$want" ] || return 0
  [ "$1" = herdr ] || return 1
  input=$(fm_composer_selected_claude_input "$cap") || return 1
  fm_composer_normalize_spaces_var input
  [[ ! ${input#*❯} =~ $blank_row ]] || return 1
  input=$(printf '%s' "$input" | tr -d '[:space:]')
  input=${input#❯}
  head=${FM_TASK_INBOX_DOORBELL_HEAD//[[:space:]]/}
  [[ $input != "$want" && $input == "$head"* && $want == "$input"* ]] || return 1
  identity=$(fm_backend_herdr_composer_identity "$2" 2>/dev/null) || return 1
  [ "${identity%%$'\t'*}" = claude ]
)

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s\n' "${3##*/}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ "$(cat "$dir/.retry-ring" 2>/dev/null)" = "${3##*/}" ] || return 0
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last mark
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    # Normally all absent; test first so an idle poll forks no rm per task.
    for mark in "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state"; do
      if [ -e "$mark" ] || [ -L "$mark" ]; then rm -f "$mark" 2>/dev/null || true; fi
    done
    # The one retry ring exists only while config/wait-no-turns is present.
    # Absent, a mark is left untouched and the inbox stays quiet, as before.
    if [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      base=$(cat "$dir/.retry-ring" 2>/dev/null || true)
      if ! fm_task_inbox_seq_of "$base" >/dev/null || [ ! -f "$dir/$base" ]; then
        rm -f "$dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf 'retry %s' "$dir/$base"
        return 0
      fi
    fi
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last _ring_verdict <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last verdict=${4:-}
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last _old_verdict <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" "$verdict" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

fm_task_inbox_clear_escalated() {  # <state-dir> <task-id> [<record-path>]
  local dir base=${3##*/}
  dir=$(fm_task_inbox_dir "$1" "$2")
  if [ -n "${3:-}" ] && [ "$(cat "$dir/.escalated" 2>/dev/null || true)" != "$base" ]; then
    return 0
  fi
  rm -f "$dir/.escalated" "$dir/.ring-state" "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_ring_state_verdict() {  # <state-dir> <task-id>
  local dir line verdict
  dir=$(fm_task_inbox_dir "$1" "$2")
  line=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r _ _ _ verdict <<EOF
$line
EOF
  [ -n "${verdict:-}" ] || verdict=unknown
  printf '%s' "$verdict"
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
