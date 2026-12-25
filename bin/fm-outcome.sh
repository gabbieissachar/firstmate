#!/usr/bin/env bash
# fm-outcome.sh - a home's outcomes: the level above its backlog rows.
#
# An outcome here is a goal the captain wants reached, with the next move and who
# has it. It is not how a task ended: bin/fm-branch-outcome.sh and
# bin/fm-merge-outcome-lib.sh use the same word for that.
#
# Usage:
#   fm-outcome.sh add <slug> --name <text> [--next <text>] [--who <w>]
#   fm-outcome.sh set <slug> [--name <text>] [--next <text>] [--who <w>]
#   fm-outcome.sh retire <slug>                    (refused while open rows name it)
#   fm-outcome.sh assign <task-id>... --to <slug>|none
#   fm-outcome.sh who <task-id> <w>|auto
#   fm-outcome.sh list [--json]
#   fm-outcome.sh check
#   fm-outcome.sh landed <task-id> [--bound <seconds>]
#   fm-outcome.sh slugs                            (one per line)
#   <w> is owner, agent, nobody, person:<label> or date:YYYY-MM-DD.
#
# THE FILE is <data>/outcomes.json (mode 0600), written only by this command,
# under one lock per home, checked whole and replaced in one move:
#   {schema: "outcomes.v1", home, at,
#    outcomes: [{slug, name, next, who: {kind, label?}, moved_at}],
#    items: {<task-id>: {outcome?, who?}}}
# A slug is letters, digits and `-`, starts with a letter or digit, is at most 64
# long and is not `none`. name is at most 64 characters, next 120, a label 64.
# Characters are counted, not bytes. who.kind is owner, agent, person, date or
# nobody. An item carries `who` only when someone set it by hand. moved_at
# changes on `add`, on a new next move or who, and on `landed`, not on `assign`:
# sorting is not progress. Every write but the one `landed` makes drops the
# entries of rows that are no longer open. A write is refused when the backlog
# lists no rows at all while the file still has entries: a backlog that is missing
# must not empty it. A file that is malformed or a symlink is refused and left as
# it is. A name or a label may name a person, so the file is private home data.
#
# WHO MOVES NEXT for an open row; the first match wins:
#   who stored for the row                     as stored
#   any hold with a date after today           date    the date
#   hold kind captain                          owner
#   hold kind external                         person  outside
#   an open blocker                            agent   after <blocker id>
#   any other hold                             nobody  its kind, or none
#   queued                                     nobody  not started
#   in flight, paused with nothing named       nobody  resting
#   in flight, state/<id>.meta exists          agent   the id
#   in flight, no such file                    nobody  no worker
# "Paused with nothing named" is a current declared pause with no [on=...] tag,
# no `until` time and no [wait=job] tag: a worker waiting for its own job still
# has the next move. A hold whose date has come is no longer a hold, except that
# a captain hold stays the captain's call.
#
# list shows each outcome with its next move, who, the day it last moved and its
# open, in-flight and captain's-call counts; --json adds each open row with its
# mover, and the rows with no outcome. check names, ten ids to a group with a
# count: open rows with no outcome, rows nobody moves next, outcomes with no open
# row, and, with config/task-rules, titles over 64 characters on rows filed on or
# after the date that flag file was written. Both only read. check exits 0
# whatever it finds, and 1 only when a source cannot be read.
#
# landed <task-id> is what the landing commands run when config/task-rules
# exists. It moves the row's outcome on, then prints the open captain calls that
# bin/fm-captain-calls-lib.sh relates to the row: ten at most with a count of the
# rest, a call named by the row's `Settles call:` body line first, then those
# tied to the row itself. For calls that are questions it prints one filled
# command that asks the captain whether they are settled, six to a card, with
# the card file at <data>/<task-id>/settled-card.json; for a call that is a piece
# of work it prints no command, because an answer on a card must never mark work
# as Done. It offers and never closes. It leaves out the row itself, the calls a
# scout row raised unless the row says it settles one, and a call that already
# has an open `settled` card. With nothing to show it prints nothing. That card
# form is the "looks settled" card of bin/fm-captain-ask.sh; a version of that
# command without it refuses the printed line and changes nothing.
# --bound stops after that many seconds and says that the calls were not checked;
# the landing commands pass 10.
#
# Test seam: FM_OUTCOME_NOW pins the UTC time (YYYY-MM-DDTHH:MM:SSZ).
# Exit codes: 0 done; 1 refused or failed; 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
FILE="$DATA/outcomes.json"
LOCK_WAIT=30

print_header() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

usage() {
  print_header >&2
  exit 2
}

die() {
  printf 'fm-outcome: %s\n' "$*" >&2
  exit 1
}

outcome_jq() { jq "$@" -f "$SCRIPT_DIR/fm-outcome.jq"; }

utc_now() {
  if [ -n "${FM_OUTCOME_NOW:-}" ]; then
    printf '%s' "$FM_OUTCOME_NOW"
  else
    date -u +%Y-%m-%dT%H:%M:%SZ
  fi
}

require_slug() {  # <slug>
  case "$1" in
    ''|-*|none|*[!A-Za-z0-9-]*) die "a slug is letters, digits and '-', and is not 'none': $1" ;;
  esac
  [ "${#1}" -le 64 ] || die "a slug is at most 64 long: $1"
}

require_task_id() {  # <task-id>
  case "$1" in
    ''|-*|.*|*[!A-Za-z0-9._-]*) die "not a task id: $1" ;;
  esac
}

who_json() {  # <w>
  local who
  who=$(outcome_jq -n -c --arg mode who --arg value "$1") || die "cannot read --who"
  [ -n "$who" ] \
    || die "who is owner, agent, nobody, person:<label of 1 to 64 characters> or date:YYYY-MM-DD: $1"
  printf '%s' "$who"
}

# The home's own label, as its ask records carry it.
home_label() {
  local marker label
  # shellcheck source=bin/fm-leader-label-lib.sh
  . "$SCRIPT_DIR/fm-leader-label-lib.sh"
  if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
    marker=$(sed -n '1p' "$FM_HOME/.fm-secondmate-home")
    label=$(fm_leader_label_fallback "$marker")
    printf '%s' "${label:-$marker}"
  else
    printf '%s' "$FM_LEADER_PRIMARY_LABEL"
  fi
}

# Sets DOC to the file's content, or to an empty document when there is none.
read_doc() {
  local problem
  [ ! -L "$FILE" ] || die "$FILE is a symlink; it is neither read nor written"
  if [ ! -e "$FILE" ]; then
    DOC='{"schema":"outcomes.v1","outcomes":[],"items":{}}'
    return 0
  fi
  [ -f "$FILE" ] || die "$FILE is not a regular file"
  DOC=$(cat -- "$FILE") || die "cannot read $FILE"
  problem=$(printf '%s' "$DOC" | outcome_jq -r -s --arg mode validate 2>/dev/null) \
    || die "$FILE is not JSON; it is left as it is"
  [ -z "$problem" ] || die "$FILE is malformed ($problem); it is left as it is"
}

# Sets ROWS to every backlog row of this home, the named ones read in full.
load_rows() {  # [<task-id>...]
  # shellcheck source=bin/fm-captain-calls-lib.sh
  . "$SCRIPT_DIR/fm-captain-calls-lib.sh"
  ROWS=$(fm_calls_rows_json "$FM_HOME" ${1+"$@"}) || die "cannot read this home's backlog"
}

# Print {<id>: {meta, resting}} for the rows of ROWS that are in flight.
live_json() {
  local id line meta resting
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  printf '%s' "$ROWS" | jq -r '.[] | select(.state == "in_flight") | .id' \
    | while IFS= read -r id; do
        meta=false
        resting=false
        [ ! -f "$STATE/$id.meta" ] || meta=true
        line=$(status_declared_wait_line "$STATE/$id.status")
        if status_is_paused "$line" && ! status_is_job_wait "$line" \
          && ! status_line_wait_on "$line" >/dev/null && ! status_paused_until "$line" >/dev/null; then
          resting=true
        fi
        jq -n -c --arg id "$id" --argjson meta "$meta" --argjson resting "$resting" \
          '{($id): {meta: $meta, resting: $resting}}'
      done \
    | jq -s -c 'add // {}'
}

# Change the file: one lock, then read, check, write beside it and move over.
# The change runs in its own subshell so that the lock is released from ordinary
# code after a refusal too, not from an EXIT trap.
write_change() (  # <op> <params-json>
  # Never make one: that would turn a mistyped FM_HOME into a second home.
  [ -d "$DATA" ] || die "there is no data directory at $DATA; nothing was written"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  lock="$STATE/.outcomes.lock"
  fm_lock_acquire_wait_max "$lock" "$LOCK_WAIT" || die "another write holds $lock; nothing was written"
  status=0
  (change_locked "$@") || status=$?
  fm_lock_release "$lock"
  exit "$status"
)

change_locked() {  # <op> <params-json>; only under write_change's lock
  op=$1 params=$2 tmp=''
  trap '[ -z "$tmp" ] || rm -f -- "$tmp"' EXIT
  read_doc
  # `landed` drops no entry, so the rows its caller read before the lock serve.
  [ "$op" = landed ] || load_rows
  if [ "$ROWS" = '[]' ] && printf '%s' "$DOC" | jq -e '.items | length > 0' >/dev/null; then
    die "the backlog at $DATA lists no rows while $FILE still has entries for some; nothing was written"
  fi
  new=$(printf '%s' "$DOC" | outcome_jq -c --arg mode apply --arg op "$op" --argjson p "$params" \
      --arg now "$(utc_now)" --arg home "$(home_label)" \
      --slurpfile open <(printf '%s' "$ROWS" | jq -c 'map(select(.state != "done") | {(.id): true}) | add // {}')) \
    || die "could not work out the change; nothing was written"
  refused=$(printf '%s' "$new" | jq -r 'if type == "array" then .[1] else empty end')
  [ -z "$refused" ] || die "$refused"
  problem=$(printf '%s' "$new" | outcome_jq -r -s --arg mode validate)
  [ -z "$problem" ] || die "the change would make the file malformed ($problem); nothing was written"
  tmp=$(umask 077 && mktemp "$DATA/.outcomes.XXXXXX") || die "cannot write beside $FILE"
  printf '%s' "$new" | jq . > "$tmp" || die "cannot write $tmp"
  chmod 600 "$tmp" || die "cannot set the mode of $tmp"
  mv -f -- "$tmp" "$FILE" || die "cannot replace $FILE"
  tmp=''
}

# --- add, set, retire ----------------------------------------------------------
cmd_outcome() {  # add|set <args...>
  local op=$1 slug='' name='' next='' who='' has_name=0 has_next=0 params problem
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --name) [ "$#" -ge 2 ] || usage; name=$2; has_name=1; shift ;;
      --next) [ "$#" -ge 2 ] || usage; next=$2; has_next=1; shift ;;
      --who) [ "$#" -ge 2 ] || usage; who=$(who_json "$2") || exit 1; shift ;;
      -*) usage ;;
      *) [ -z "$slug" ] || usage; slug=$1 ;;
    esac
    shift
  done
  [ -n "$slug" ] || usage
  require_slug "$slug"
  if [ "$op" = add ]; then
    [ "$has_name" = 1 ] || usage
  else
    [ "$has_name" = 1 ] || [ "$has_next" = 1 ] || [ -n "$who" ] || usage
  fi
  params=$(jq -n -c --arg slug "$slug" --arg name "$name" --arg next "$next" --argjson who "${who:-null}" \
    --argjson has_name "$has_name" --argjson has_next "$has_next" \
    '{slug: $slug}
     + (if $has_name == 1 then {name: $name} else {} end)
     + (if $has_next == 1 then {next: $next} else {} end)
     + (if $who != null then {who: $who} else {} end)') || die "cannot read the arguments"
  problem=$(outcome_jq -n -r --arg mode fields --argjson p "$params") || die "cannot check the arguments"
  [ -z "$problem" ] || die "$problem"
  write_change "$op" "$params" || exit 1
  printf 'ok: %s %s\n' "$op" "$slug"
}

cmd_retire() {
  [ "$#" -eq 1 ] || usage
  require_slug "$1"
  write_change retire "$(jq -n -c --arg slug "$1" '{slug: $slug}')" || exit 1
  printf 'ok: retired %s\n' "$1"
}

# --- assign, who ---------------------------------------------------------------
cmd_assign() {
  local to='' ids=() id params
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --to) [ "$#" -ge 2 ] || usage; to=$2; shift ;;
      -*) usage ;;
      *) require_task_id "$1"; ids+=("$1") ;;
    esac
    shift
  done
  [ -n "$to" ] && [ "${#ids[@]}" -gt 0 ] || usage
  [ "$to" = none ] || require_slug "$to"
  params=$(printf '%s\n' "${ids[@]}" | jq -R -s -c --arg to "$to" '{ids: (split("\n") | map(select(. != ""))), to: $to}') \
    || die "cannot read the arguments"
  write_change assign "$params" || exit 1
  for id in "${ids[@]}"; do
    printf 'ok: %s -> %s\n' "$id" "$to"
  done
}

cmd_who() {
  local who=null params
  [ "$#" -eq 2 ] || usage
  require_task_id "$1"
  [ "$2" = auto ] || { who=$(who_json "$2") || exit 1; }
  params=$(jq -n -c --arg id "$1" --argjson who "$who" '{ids: [$id], who: $who}') || die "cannot read the arguments"
  write_change who "$params" || exit 1
  printf 'ok: who %s %s\n' "$1" "$2"
}

# --- list, check, slugs --------------------------------------------------------
view() {  # <mode> <jq args...>
  local mode=$1 live
  shift
  read_doc
  load_rows
  live=$(live_json) || die "cannot read the state of the work in flight"
  printf '%s' "$DOC" | outcome_jq --arg mode "$mode" --arg home "$(home_label)" \
    --slurpfile rows <(printf '%s' "$ROWS") --slurpfile live <(printf '%s' "$live") "$@" \
    || die "cannot show the outcomes"
}

cmd_list() {
  case "$#:${1:-}" in
    0:) view list -r ;;
    1:--json) view json ;;
    *) usage ;;
  esac
}

cmd_check() {
  local since='' written
  [ "$#" -eq 0 ] || usage
  if [ -f "$CONFIG/task-rules" ]; then
    # shellcheck source=bin/fm-lock-lib.sh
    . "$SCRIPT_DIR/fm-lock-lib.sh"
    written=$(fm_lock_path_mtime "$CONFIG/task-rules") || die "cannot read the date of $CONFIG/task-rules"
    since=$(date -u -r "$written" +%Y-%m-%d 2>/dev/null || date -u -d "@$written" +%Y-%m-%d) \
      || die "cannot read the date of $CONFIG/task-rules"
  fi
  view check -r --arg since "$since"
}

cmd_slugs() {
  [ "$#" -eq 0 ] || usage
  read_doc
  printf '%s' "$DOC" | jq -r '.outcomes[].slug'
}

# --- landed --------------------------------------------------------------------

# Move the row's outcome on, when it has one.
mark_moved() (  # <task-id>
  [ -e "$FILE" ] || [ -L "$FILE" ] || exit 0
  read_doc
  printf '%s' "$DOC" | jq -e --arg id "$1" \
    '.items[$id].outcome as $slug | $slug != null and any(.outcomes[]; .slug == $slug)' >/dev/null || exit 0
  LOCK_WAIT=5
  write_change landed "$(jq -n -c --arg id "$1" '{id: $id}')"
)

# The open "looks settled" cards of this home, and the keys its live cards hold.
# shellcheck disable=SC2031  # Only write_change's subshell changes these, for itself.
ask_records() {
  if [ ! -d "$STATE/ask-records" ]; then
    printf '[]'
    return 0
  fi
  FM_ASK_SCRIPT_DIR=$SCRIPT_DIR
  # shellcheck source=bin/fm-captain-ask-lib.sh
  . "$SCRIPT_DIR/fm-captain-ask-lib.sh"
  fm_ask_derive "$STATE"
}

# `landed` under a time limit, which a landing command cannot wait past.
landed_within() {  # <seconds> <task-id>
  local rc=0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fm_run_timed "$1" "$SCRIPT_DIR/fm-outcome.sh" landed "$2" || rc=$?
  [ "$rc" = 124 ] || return "$rc"
  printf 'fm-outcome: the calls %s may settle were not checked within %s s; run: bin/fm-outcome.sh landed %s\n' \
    "$2" "$1" "$2" >&2
  return 1
}

# Print CALLS with each cut title read in full: the captain decides on the words.
# shellcheck disable=SC2031  # Only write_change's subshell changes these, for itself.
with_full_titles() {  # <calls-json>
  local calls=$1 id full
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    full=$(fm_calls_full_row "$FM_HOME" "$id") || die "cannot read $id"
    calls=$(printf '%s' "$calls" | jq -c --arg id "$id" --slurpfile full <(printf '%s' "$full") \
      '(.shown[] | select(.id == $id) | .title) = $full[0].title') || die "cannot read $id"
  done < <(printf '%s' "$calls" | jq -r '.shown[] | select(.cut) | .id')
  printf '%s' "$calls"
}

# shellcheck disable=SC2031  # Only write_change's subshell changes these, for itself.
cmd_landed() {
  local id='' bound='' status=0 row text related records carded used calls report='' data home
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --bound) [ "$#" -ge 2 ] || usage; bound=$2; shift ;;
      -*) usage ;;
      *) [ -z "$id" ] || usage; id=$1 ;;
    esac
    shift
  done
  [ -n "$id" ] || usage
  require_task_id "$id"
  if [ -n "$bound" ]; then
    case "$bound" in *[!0-9]*) usage ;; esac
    landed_within "$bound" "$id"
    return
  fi
  load_rows "$id"
  mark_moved "$id" || status=1
  row=$(printf '%s' "$ROWS" | jq -c --arg id "$id" 'map(select(.id == $id)) | .[0] // {}') || die "cannot read $id"
  text=$(printf '%s' "$row" | jq -r '[.title, .reason, .body] | map(select(. != null)) | join("\n")') \
    || die "cannot read $id"
  related=$(fm_calls_related "$ROWS" "$id" "$text") || die "cannot work out the calls of $id"
  records=$(ask_records) || die "cannot read the ask records"
  carded=$(printf '%s' "$records" | jq -c '
    [.[] | select((.card.form? // "") == "settled" and (.state == "open" or .state == "partial"))
     | .cards[] | select(.state == "open" and .gate != null)
     | (.gate, (.gate.also // [])[]) | {task, stamp: ((.identity // "") | split("#")[0] // "")}]') \
    || die "cannot read the ask records"
  used=$(printf '%s' "$records" | jq -c '[.[] | .cards[]? | select(.matchable) | .key]') \
    || die "cannot read the ask records"
  calls=$(outcome_jq -n -c --arg mode calls --arg task "$id" --slurpfile rows <(printf '%s' "$ROWS") \
      --slurpfile related <(printf '%s' "$related") --slurpfile carded <(printf '%s' "$carded")) \
    || die "cannot show the calls of $id"
  calls=$(with_full_titles "$calls") || exit 1
  # The printed command runs from any directory and in any shell.
  home=$(CDPATH='' cd -- "$FM_HOME" && pwd) || die "cannot resolve $FM_HOME"
  data=$(CDPATH='' cd -- "$DATA" 2>/dev/null && pwd) || data=$DATA
  [ ! -f "$data/$id/report.md" ] || report="$data/$id/report.md"
  outcome_jq -n -r --arg mode landed --arg task "$id" --slurpfile calls <(printf '%s' "$calls") \
    --slurpfile used <(printf '%s' "$used") --arg home_dir "$home" \
    --arg ask "$SCRIPT_DIR/fm-captain-ask.sh" --arg report "$report" --arg dir "$data/$id" \
    || die "cannot show the calls of $id"
  return "$status"
}

command -v jq >/dev/null 2>&1 || die "jq is required"

case "${1:-}" in
  -h|--help) print_header ;;
  add|set) cmd_outcome "$@" ;;
  retire) shift; cmd_retire "$@" ;;
  assign) shift; cmd_assign "$@" ;;
  who) shift; cmd_who "$@" ;;
  list) shift; cmd_list "$@" ;;
  check) shift; cmd_check "$@" ;;
  slugs) shift; cmd_slugs "$@" ;;
  landed) shift; cmd_landed "$@" ;;
  *) usage ;;
esac
