#!/usr/bin/env bash
# fm-captain-ask.sh - typed records for keyed asks to the captain.
#
# A leader writes one record before it sends keyed cards, and records the
# captain's keyed reply when it arrives, so a reader can link the ask to its
# answer by content instead of guessing from prose. The record is additive: the
# leader still writes the prose cards, and a record never replaces them.
# .agents/skills/captain-asks/SKILL.md is the leader-facing rule and
# docs/captain-asks.md the maintainer overview; this header owns the grammar,
# the schema and the lifecycle.
#
# Usage:
#   fm-captain-ask.sh open --title <text> [--kind decision|approval|question]
#       [--gate KEY=task-id[:release]]... [--also KEY=task-id]... [--go KEY=<choice>]...
#       [--revises ask-id#KEY]... [--expires <N>d]
#       [--origin-task <id>] [--origin-report <path>] [card options]  (cards on stdin)
#   fm-captain-ask.sh answered [<ask-id>] [--choices-only]  (the captain's reply on stdin)
#   fm-captain-ask.sh close <ask-id> --gate <task-id> [--go|--no-start]
#   fm-captain-ask.sh bring-back <ask-id> --gate <task-id>
#   fm-captain-ask.sh missing [--json] [--new] [--task <task-id>]
#   fm-captain-ask.sh skip <task-id> (--reason <text> | --off)
#   fm-captain-ask.sh free-keys <n>
#   fm-captain-ask.sh withdraw <ask-id> --reason <text>
#   fm-captain-ask.sh show <ask-id> [--json] [--markdown]
#   fm-captain-ask.sh list [--open] [--all-homes] [--json] [--resolve]
#   fm-captain-ask.sh check <ask-id> [--printed-sha <sha>]
#
# Card options: --short <text> --why <text> --fact <text>... --proof 'label=/abs/path'...
#   --form decision|work|compare --back --rank 1|2|3 --old --since YYYY-MM-DD
#   --checked --card-file <path.json>
#
# CARDS, one per stdin line:  KEY | question | choice* | choice -- note
#   KEY is one capital letter and one or two digits (Z1, A12). A trailing `*` on a
#   choice marks the recommended one; ` -- note` adds a note. A card needs at least
#   KEY and a question, and a question with no choices is free text. Choice values
#   may not contain `;` or `|`, so `Z1=<value>` stays unambiguous. Limits: 12
#   cards, 8 choices per card, 400 characters per question, 60 per choice value,
#   200 per note, 16 KB per record; control characters become spaces. Blank lines
#   and lines starting with `#` are skipped.
#
# CARD. Any card option adds the display object `card` to the record; without one
# the record has none. --card-file is one JSON object with the same fields and any
# other display field, and a flag wins over the file. Limits: short 64 characters,
# why 80, 6 facts of 200 each, 6 proofs, each a label of 60 and the absolute path
# of an existing file; rank 1, 2 or 3. The form is decision (default), work or
# compare; `returned` means decision with back; settled, words, live and you are
# refused until the card guide (F11) exists. --old marks a card that may be out of
# date and needs --checked. Code fills `since` (the date the first gate was held,
# unless --since), `checked_at` (--checked) and `covers` (every gated and --also
# task); the file may not hold covers, checked_at, changed, talk, message.draft,
# or a value or at in earlier. Other fields of the file are passed on unchecked.
# A record with a card also gets these: every gated question that has choices and
# no `later` gains `later -- Not now`; a question takes at most 7 choices besides
# `later`; no choice may hold `KEY=`, which no reply could carry; a choice that
# starts with not, wait, nothing or hold is warned about; and --go KEY=<choice>
# marks the one choice that starts work (`go`), which a gate that holds any piece
# of work needs on exactly one of its questions. A question, choice, --short or
# --why that is still a `<...>` blank of a printed command is refused, as is such
# a `skip` reason. Each gate and --also entry of a record with a card also keeps
# `asked` (a digest of the hold reason), `title` and `repo` of its row.
#
# RECORDS live in the writing home's state/ask-records/ (directory 0700, files
# 0600, never deleted by this command). Two files per ask:
#   <id>.json    immutable after `open`; schema `fm-ask.v1`; the sha covers it.
#   <id>.events  append-only JSONL under a per-record lock: opened, replied,
#                card_answered, gate_closed (outcome no-start from `close
#                --no-start`), gate_later, brought_back, withdrawn.
# <id> is ask-<UTC yyyymmddThhmmssZ>-<4 hex>. The record holds schema, id,
# created_at, home {path, label, role main|leader}, writer {session_id, harness,
# pane, task_id, role leader|worker, captain_driven}, title, kind, cards [{key,
# question, options [{value, note, recommended, go}], recommended, gate {task, mode
# done|release, identity, computed, also [{task, identity, mode}]}}], card,
# revises [{id, key}], expires_at and optional origin {task, report}. The origin
# report is each card's report link. Unknown fields are ignored by readers; a
# record with another schema is counted as unsupported. A breaking change is
# `fm-ask.v2` with its own `v2` token. state/ask-records/skips.jsonl holds `skip`
# lines {at, task, hold_set, reason} and {at, task, off}.
#
# open refuses, with a reason, when: the caller is a worker whose task is not
# marked captain-driven (bin/fm-driver.sh; a worker's cards go through firstmate,
# which writes the record when it relays them); a key repeats or is still open or
# awaiting its gate in another record of this home and `--revises` does not name
# it; a --gate or --also names a key that has no card, or a task that is not an
# open captain call (`fm-captain-hold.sh open <task> --identity`, so hold the task
# first); or a limit is exceeded. Cards without --gate are allowed: they have
# provenance and linkage but no backlog cross-check, and expire after 14 days
# unless --expires says otherwise. A record with a card replaces the older
# questions on a gate task it asks about again while that gate is not closed, all
# of them together, when one of them has an answer or the hold reason has changed
# since: `revises` is filled for it, and `card.talk` carries the older card's talk.
#
# CARDINALITY. One held task per real gate; the record owns the cards. Several
# cards may gate one task. --also KEY=<task-id> names another open call that the
# same answer settles; it needs a --gate on KEY. `answered` records each card's
# answer and calls the existing `fm-captain-hold.sh answer` for a gate only when
# every card gated on it has an answer and none of them waits (below), the --also
# tasks first. fm-captain-hold.sh and its keyed intake are unchanged; the map from
# card to gate is declared by the leader at `open`, so `answered` executes data
# the leader wrote and never infers keys.
#
# WHAT AN ANSWER DOES follows the kind of the row, read at `open` and again when
# it is answered: a question (kind captain) is closed (`done`), and any other row
# is a piece of work, which is only released (`release`, `answer --release`,
# attended-only) and never closed. A typed `:release` or `:done` that agrees is
# accepted. A gate's answers are recorded and left for the leader when: one is
# `later` (re-hold with `bin/fm-captain-hold.sh hold <task> --reason <reason>
# --until <date>`) or `still-open`, or its choice says `"wait": true`; a row is
# held for another reason than a card asked about, or its kind no longer fits what
# `open` saw; or work would start and the go choice was
# not taken on its question, another question of the gate has no listed choice, or
# the reply carries a note. That last rule needs the go choice only where one can
# be marked: a record with a card, a gate whose `release` nobody typed, and every
# --choices-only answer. A typed `:release` on a record without a card releases on
# any other answer, as before. A task that is no longer the open captain call the
# cards were asked against (closed elsewhere, or released and re-held) is left
# alone, an --also task with a note; a task that cannot be read stops the gate
# before its own task is closed, so a retry can finish it. A retry finishes a
# close that stopped part way, and says so when a row was already closed with an
# earlier answer. The decision text handed to `answer` holds the answered cards
# and the replies the record received, verbatim (cut to fit, newest first, when
# too long), and is kept beside the record as <id>.close-<task>.txt.
#
# ANSWERED reads the reply with the reader's grammar (`\b(KEY)\s*=\s*([^;\n]*)`,
# never across a line break; `later` and `still-open` in any case) and finds the
# open cards in this home that carry those keys, so no id is remembered; give
# <ask-id> to restrict it. A line starting `Note:` (any case) and all after it are
# the captain's note, and so are words outside the pairs before it. The note is
# stored with each answer of that reply. `answered`, `close` and `bring-back`
# take one lock of the home, so each sees what the one before wrote. A key that
# matches no open card makes the exit status
# nonzero, and a key that matches cards in two records is refused before anything
# is written. An answer to an already-answered card is accepted while its gate is
# still open (both events are kept, the later wins). A reply identical to the last
# one stored is not stored again. --choices-only is for a surface where the captain
# picks: keys after the note are not read, a gate closes only when every answer on
# it is a listed choice, and work starts only on the go choice.
#
# CLOSE is the leader's, after acting on an answer that waited. Every question on
# the gate must be answered and none `later` or `still-open`; it uses the recorded
# words and stores no new reply. A gate with a piece of work needs --go, which
# works only when the recorded answer of the go question is the go choice, or
# --no-start, which records that the leader dealt with the answer and leaves the
# work held, until an answer on the gate changes. Only --no-start is taken when a
# row is held for another reason than its card asked about. BRING-BACK undoes a
# wrong close: each closed question becomes a new
# held row with the old title, the captain's words and `Origin: <old id>`, and
# released work is held again; it prints the ids.
#
# MISSING lists the held calls that no live card shows (an open card whose hold
# reason has changed no longer counts), one line `<task> <needs>
# <held since> <title>` (tab-separated), and on stderr how many were listed, put
# off by their date, skipped or dealt with. needs is answered-later,
# answered-still-open, answer-waiting, date-passed or no-card. --new keeps the
# calls held on or after the date in config/call-records, --task one call, and
# --json prints the rows of bin/fm-captain-calls-lib.sh with needs and
# last_answer {at, value, note}. SKIP hides one held call until it is held anew or
# `--off`. FREE-KEYS prints n keys that no live card of this home uses.
#
# STATE is derived at read time from the record, its events, newer records and,
# with `list --resolve`, the backlog; it is never stored. Per card, first match
# wins: superseded (a record of this home revises it), withdrawn, answered, stale
# (the gate task is open again with a different lifecycle identity), closed-
# elsewhere (the gate task is no longer an open captain call and nothing was
# recorded), expired, open. Record states: open, partial, then terminal answered,
# superseded, withdrawn, stale, closed-elsewhere, expired. Only `answered`,
# `close`, `bring-back`, `skip`, `withdraw` and `open` write; the rest are
# read-time facts.
#
# IN-BAND LINES. `open`, `answered` and `close` end with one self-describing last
# line, so a reader links a record to its exchange by the id and sha in the tool
# result:
#   ASK_RECORD v1 <id> cards=Z1,Z2 gates=2 sha=<12 hex> home=<label>
#   ASK_ANSWERED v1 <id> state=partial answered=Z1 open=Z2 closed=<tasks|-> sha=<12 hex>
# `answered` prints one ASK_ANSWERED line per record it touched. Run both bare:
# a filter that drops the last line hides the link. `open` also asks the leader
# to end its prose reply with `ask: <id>`.
#
# check recomputes the file's sha-256 prefix and compares it with --printed-sha, or
# with the sha the `opened` event holds: `-> OK` (exit 0), `-> MODIFIED` or
# `-> UNVERIFIED` (exit 1). list reads this home's records; --all-homes adds every
# local secondmate home its registry names, and --resolve consults each home's
# backlog (one `fm-captain-hold.sh open --identity` per open gate task) so stale and
# closed-elsewhere cards show; without it those two states cannot appear.
#
# A forged record can at worst show a misleading sheet. Nothing in a record names
# where an answer goes, so it cannot redirect an answer or close a task: closing
# goes only through the guarded `answer` path of the home that owns the task.
#
# Test seam: FM_CAPTAIN_ASK_NOW pins the UTC time (YYYY-MM-DDTHH:MM:SSZ).
# Exit codes: 0 done, also when answers wait for the leader; 1 refused or failed
# (including an unmatched key or a gate that did not close); 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
FM_ASK_SCRIPT_DIR=$SCRIPT_DIR

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"
# shellcheck source=bin/fm-leader-label-lib.sh
. "$SCRIPT_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-captain-ask-lib.sh
. "$SCRIPT_DIR/fm-captain-ask-lib.sh"
# shellcheck source=bin/fm-captain-calls-lib.sh
. "$SCRIPT_DIR/fm-captain-calls-lib.sh"
JQ_PROG="$SCRIPT_DIR/fm-captain-ask.jq"

print_header() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

usage() {
  print_header >&2
  exit 2
}

die() {
  printf 'fm-captain-ask: %s\n' "$*" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || die "jq is required"

case "${1:-}" in
  -h|--help) print_header; exit 0 ;;
esac
CMD=${1:-}
[ -n "$CMD" ] || usage
shift

# The home the records belong to. A worker the captain works with directly runs
# with a cleared environment, so its dispatching home is read from the steering
# inbox path it was given (<home>/state/<id>.inbox); everything else is the
# caller's own home.
FM_ASK_HOME=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || die "cannot resolve the home $FM_HOME"
ASK_STATE=$STATE
ASK_HOME=$FM_ASK_HOME
ASK_CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
ASK_WORKER=0
if [ -n "${FM_TASK_ID:-}" ]; then
  ASK_WORKER=1
  case "${FM_TASK_INBOX:-}" in
    */state/*.inbox)
      worker_state=$(CDPATH='' cd -- "$(dirname "${FM_TASK_INBOX%/}")" 2>/dev/null && pwd -P) \
        || die "cannot resolve the state directory of $FM_TASK_INBOX"
      ASK_STATE=$worker_state
      ASK_HOME=$(dirname "$worker_state")
      ASK_CONFIG=$ASK_HOME/config
      ;;
  esac
fi
ASK_DIR=$(fm_ask_dir "$ASK_STATE")
HOLD="$SCRIPT_DIR/fm-captain-hold.sh"

# Run fm-captain-hold.sh against the home the records belong to.
hold_in_home() {  # <hold args...>
  if [ "$ASK_HOME" = "$FM_ASK_HOME" ]; then
    "$HOLD" "$@"
  else
    env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$ASK_HOME" "$HOLD" "$@"
  fi
}

require_id() {  # <id>
  fm_ask_id_valid "${1-}" || die "not a typed-ask id: ${1:-}"
}

record_file() { printf '%s/%s.json' "$ASK_DIR" "$1"; }

# One derived record of this home, as JSON, or nothing when it does not exist.
derived_record() {  # <id> [<gates-json>]
  fm_ask_derive "$ASK_STATE" "${2:-}" | jq -c --arg id "$1" '.[] | select(.id == $id)'
}

one_line() {  # <label> <value> <max>
  local label=$1 value=$2 max=$3
  case "$value" in *$'\n'*|*$'\r'*) die "$label must be one line" ;; esac
  [ -n "$value" ] || die "$label must not be empty"
  [ "${#value}" -le "$max" ] || die "$label is longer than $max characters"
}

# Every backlog row of the records' home (bin/fm-captain-calls-lib.sh).
ask_rows() {
  fm_calls_rows_json "$ASK_HOME"
}

row_kind() {  # <rows-json> <task>
  printf '%s' "$1" | jq -r --arg t "$2" '[.[] | select(.id == $t) | .kind] | .[0] // empty'
}

require_task_slug() {  # <value> <what>
  case "$1" in ''|*[!A-Za-z0-9._-]*) die "$2 task id must be a slug: $1" ;; esac
}

# The identity of an open captain call of the records' home, or a refusal.
call_identity() {  # <task>
  local identity rc=0
  identity=$(hold_in_home open "$1" --identity </dev/null 2>/dev/null) || rc=$?
  case "$rc" in
    0) printf '%s' "$identity" ;;
    1) die "task $1 is not an open captain call in this home; hold it first with bin/fm-captain-hold.sh hold $1 --reason <reason>" ;;
    *) die "could not establish whether $1 is an open captain call (fm-captain-hold.sh open exited $rc)" ;;
  esac
}

leader_only() {  # <command>
  [ "$ASK_WORKER" = 0 ] || die "$1 is the leader's command; a worker reports to firstmate instead"
}

# A worker writes only while the captain works with it directly.
require_writer() {  # <what>
  [ "$ASK_WORKER" = 1 ] || return 0
  fm_driver_marked "$ASK_STATE" "$FM_TASK_ID" \
    || die "a worker may $1 only while the captain works with it directly in its window (bin/fm-driver.sh); send the cards in your report and firstmate writes the record when it relays them"
}

home_label() {
  local marker_id label
  if [ -f "$ASK_HOME/.fm-secondmate-home" ]; then
    marker_id=$(sed -n '1p' "$ASK_HOME/.fm-secondmate-home")
    label=$(fm_leader_label_fallback "$marker_id")
    printf '%s' "${label:-$marker_id}"
  else
    printf '%s' "$FM_LEADER_PRIMARY_LABEL"
  fi
}

# --- open --------------------------------------------------------------------
CARD_FLAGS='{}'
card_flag() {  # <jq filter over the flags; $v is the value> [<value>]
  CARD_FLAGS=$(printf '%s' "$CARD_FLAGS" | jq -c --arg v "${2-}" "$1") || die "could not read a card option"
}

# KEY=<rest> specs, one per line, as --gate, --also and --go take them.
split_spec() {  # <option> <spec>; sets SPEC_KEY and SPEC_VALUE
  case "$2" in
    [A-Z][0-9]=?*|[A-Z][0-9][0-9]=?*) ;;
    *) die "$1 must be KEY=<value>: $2" ;;
  esac
  SPEC_KEY=${2%%=*}
  SPEC_VALUE=${2#*=}
}

# The display object of the record, or nothing when no card option was given.
build_card() {  # <card-file|""> <checked 0|1> <now>
  local file=$1 checked=$2 now=$3 parsed err path
  [ "$CARD_FLAGS" != '{}' ] || [ -n "$file" ] || [ "$checked" = 1 ] || return 0
  if [ -n "$file" ]; then
    [ -f "$file" ] || die "--card-file does not exist: $file"
    parsed=$(jq -n -c --arg mode card --slurpfile file "$file" --argjson flags "$CARD_FLAGS" -f "$JQ_PROG" 2>/dev/null) \
      || die "--card-file is not JSON: $file"
  else
    parsed=$(jq -n -c --arg mode card --argjson file '[{}]' --argjson flags "$CARD_FLAGS" -f "$JQ_PROG") \
      || die "could not read the card options"
  fi
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die "$err"
  while IFS= read -r path; do
    [ -z "$path" ] || [ -f "$path" ] || die "proof file does not exist: $path"
  done <<EOF
$(printf '%s' "$parsed" | jq -r '.card.proof[]?.path')
EOF
  if [ "$checked" = 1 ]; then
    parsed=$(printf '%s' "$parsed" | jq -c --arg at "$now" '.card.checked_at = $at')
  elif [ "$(printf '%s' "$parsed" | jq -r '.card.old // false')" = true ]; then
    die "--old needs --checked: say that you checked the call is still open"
  fi
  printf '%s' "$parsed" | jq -c '.card'
}

cmd_open() {
  local title='' kind=decision expires='' origin_task='' origin_report=''
  local gate_specs='' also_specs='' go_specs='' revise_specs='' card_file='' checked=0 spec key task
  # shellcheck disable=SC2016 # `$v` in a card_flag filter is jq's.
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) [ "$#" -ge 2 ] || usage; title=$2; shift ;;
      --kind) [ "$#" -ge 2 ] || usage; kind=$2; shift ;;
      --gate) [ "$#" -ge 2 ] || usage; gate_specs="$gate_specs$2"$'\n'; shift ;;
      --also) [ "$#" -ge 2 ] || usage; also_specs="$also_specs$2"$'\n'; shift ;;
      --go) [ "$#" -ge 2 ] || usage; go_specs="$go_specs$2"$'\n'; shift ;;
      --revises) [ "$#" -ge 2 ] || usage; revise_specs="$revise_specs$2"$'\n'; shift ;;
      --expires) [ "$#" -ge 2 ] || usage; expires=$2; shift ;;
      --origin-task) [ "$#" -ge 2 ] || usage; origin_task=$2; shift ;;
      --origin-report) [ "$#" -ge 2 ] || usage; origin_report=$2; shift ;;
      --short) [ "$#" -ge 2 ] || usage; card_flag '.short = $v' "$2"; shift ;;
      --why) [ "$#" -ge 2 ] || usage; card_flag '.why = $v' "$2"; shift ;;
      --fact) [ "$#" -ge 2 ] || usage; card_flag '.facts += [$v]' "$2"; shift ;;
      --proof)
        [ "$#" -ge 2 ] || usage
        case "$2" in *=*) ;; *) die "--proof must be label=/absolute/path: $2" ;; esac
        # Split here: jq counts `index` in bytes and slices in characters.
        CARD_FLAGS=$(printf '%s' "$CARD_FLAGS" | jq -c --arg label "${2%%=*}" --arg path "${2#*=}" \
          '.proof += [{label: $label, path: $path}]') || die "could not read a card option"
        shift
        ;;
      --form) [ "$#" -ge 2 ] || usage; card_flag '.form = $v' "$2"; shift ;;
      --back) card_flag '.back = true' ;;
      --rank) [ "$#" -ge 2 ] || usage; card_flag '.rank = ($v | tonumber? // $v)' "$2"; shift ;;
      --old) card_flag '.old = true' ;;
      --since) [ "$#" -ge 2 ] || usage; card_flag '.since = $v' "$2"; shift ;;
      --checked) checked=1 ;;
      --card-file) [ "$#" -ge 2 ] || usage; card_file=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  [ -n "$title" ] || usage
  one_line title "$title" 120
  case "$kind" in decision|approval|question) ;; *) die "--kind must be decision, approval or question" ;; esac
  [ -z "$origin_task" ] || one_line --origin-task "$origin_task" 128
  [ -z "$origin_report" ] || one_line --origin-report "$origin_report" 300

  # 1. Caller role.
  local role=leader captain_driven=false
  if [ "$ASK_WORKER" = 1 ]; then
    require_writer "open a record"
    role=worker
    captain_driven=true
  fi

  # 2. Cards, keys and gates.
  local cards parsed err
  parsed=$(jq -R -s -c --arg mode cards -f "$JQ_PROG") || die "could not read the cards"
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die "$err"
  cards=$(printf '%s' "$parsed" | jq -c '.cards')

  local now card rows='' gates='{}' identity row mode typed computed
  now=$(fm_ask_now)
  card=$(build_card "$card_file" "$checked" "$now") || exit 1
  if [ -n "$gate_specs" ]; then
    rows=$(ask_rows) || die "could not read the backlog"
  fi
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    split_spec --gate "$spec"
    key=$SPEC_KEY
    task=$SPEC_VALUE
    typed=''
    case "$task" in
      *:release) typed=release; task=${task%:release} ;;
      *:done) typed='done'; task=${task%:done} ;;
    esac
    require_task_slug "$task" --gate
    printf '%s' "$cards" | jq -e --arg k "$key" 'any(.[]; .key == $k)' >/dev/null \
      || die "--gate names $key, which has no card"
    printf '%s' "$gates" | jq -e --arg k "$key" 'has($k)' >/dev/null && die "card $key has two --gate values"
    identity=$(call_identity "$task") || exit 1
    row=$(row_kind "$rows" "$task")
    [ -n "$row" ] || die "task $task is not in the backlog listing"
    if [ "$row" = captain ]; then mode='done'; else mode=release; fi
    computed=false
    if [ -z "$typed" ]; then
      [ "$mode" = 'done' ] || computed=true
    elif [ "$typed" != "$mode" ]; then
      [ "$typed" = release ] && die "task $task is a question (kind captain), so its answer closes it; drop :release"
      die "task $task is a piece of work (kind $row): an answer may only release it, never mark it done; drop :done"
    fi
    gates=$(printf '%s' "$gates" | jq -c --arg k "$key" --arg t "$task" --arg m "$mode" --arg i "$identity" \
      --argjson computed "$computed" \
      '. + {($k): ({task: $t, mode: $m, identity: $i} + (if $computed then {computed: true} else {} end))}')
  done <<EOF
$gate_specs
EOF
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    split_spec --also "$spec"
    key=$SPEC_KEY
    task=$SPEC_VALUE
    require_task_slug "$task" --also
    printf '%s' "$gates" | jq -e --arg k "$key" 'has($k)' >/dev/null \
      || die "--also $spec needs a --gate on $key"
    printf '%s' "$gates" | jq -e --arg t "$task" 'any(.[]; .task == $t or any(.also[]?; .task == $t))' >/dev/null \
      && die "--also names $task, which this record already gates"
    identity=$(call_identity "$task") || exit 1
    row=$(row_kind "$rows" "$task")
    [ -n "$row" ] || die "task $task is not in the backlog listing"
    if [ "$row" = captain ]; then mode='done'; else mode=release; fi
    gates=$(printf '%s' "$gates" | jq -c --arg k "$key" --arg t "$task" --arg m "$mode" --arg i "$identity" \
      '.[$k].also += [{task: $t, identity: $i, mode: $m}]')
  done <<EOF
$also_specs
EOF
  if [ -n "$card" ] && [ -n "$gate_specs" ]; then
    gates=$(printf '%s' "$gates" | jq -c --arg mode asked --slurpfile rows <(printf '%s' "$rows") -f "$JQ_PROG") \
      || die "could not read the gated rows"
  fi
  cards=$(printf '%s' "$cards" | jq -c --argjson g "$gates" 'map(. + {gate: ($g[.key] // null)})')

  # 3. The rules of a record with a card, and the go choices.
  if [ -n "$card" ]; then
    err=$(printf '%s' "$cards" | jq -r '
      [.[] | .key as $k
       | (select([.options[] | select(.value != "later")] | length > 7)
          | "card \($k) has more than 7 choices besides later"),
         (.options[] | .value | select(test("[A-Z][0-9]{1,2}\\s*="))
          | "choice \"\(.)\" on \($k) holds a key with =, so no reply could carry it")]
      | .[0] // empty')
    [ -z "$err" ] || die "$err"
    printf '%s' "$cards" | jq -r '.[] | select(.gate != null) | .key as $k | .options[] | .value
      | select(test("^(not|wait|nothing|hold)\\b"; "i"))
      | "fm-captain-ask: warning: the choice \"\(.)\" on \($k) reads like a postponement, and picking it settles the call; `later` is the choice that means not now"' >&2
    cards=$(printf '%s' "$cards" | jq -c 'map(if .gate != null and (.options | length) > 0 and (any(.options[]; .value == "later") | not)
      then .options += [{value: "later", note: "Not now", recommended: false}] else . end)')
  fi
  [ -z "$go_specs" ] || [ -n "$card" ] || die "--go needs a card: say its form too (--form work)"
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    split_spec --go "$spec"
    key=$SPEC_KEY
    case "$SPEC_VALUE" in later|still-open) die "--go cannot mark $SPEC_VALUE" ;; esac
    printf '%s' "$cards" | jq -e --arg k "$key" --arg v "$SPEC_VALUE" \
      'any(.[]; .key == $k and any(.options[]; .value == $v))' >/dev/null \
      || die "--go $spec names no choice of card $key"
    printf '%s' "$cards" | jq -e --arg k "$key" 'any(.[]; .key == $k and any(.options[]; .go == true))' >/dev/null \
      && die "card $key has two --go values"
    cards=$(printf '%s' "$cards" | jq -c --arg k "$key" --arg v "$SPEC_VALUE" \
      'map(if .key == $k then .options |= map(if .value == $v then . + {go: true} else . end) else . end)')
  done <<EOF
$go_specs
EOF
  local work
  work=$(printf '%s' "$cards" | jq -c '
    [.[] | select(.gate != null)] | group_by(.gate.task)
    | map({keys: map(.key), task: .[0].gate.task,
           work: any(.[]; .gate.mode == "release" or any(.gate.also[]?; .mode == "release")),
           computed: any(.[]; .gate.computed == true or any(.gate.also[]?; .mode == "release")),
           go: [.[] | select(any(.options[]; .go == true)) | .key]})')
  if [ -n "$card" ]; then
    err=$(printf '%s' "$work" | jq -r --argjson cards "$cards" '
      . as $sets
      | [($sets[] | select(.work and (.go | length) == 0)
          | "gate \(.task) holds work: say which choice starts the work: --go \(.keys[0])=<choice>"),
         ($sets[] | select(.work and (.go | length) > 1)
          | "only one question of gate \(.task) may start the work, not \(.go | join(" and "))"),
         ($cards[] | select(any(.options[]; .go == true)) | .key as $k
          | select([$sets[] | select(.work) | .keys[]] | index($k) | not)
          | "--go on \($k): answering it starts no work")]
      | .[0] // empty')
    [ -z "$err" ] || die "$err"
  else
    printf '%s' "$work" | jq -r '.[] | select(.computed)
      | "fm-captain-ask: warning: gate \(.task) holds work and no choice is marked as the go, so no answer will start it; give a card with --go \(.keys[0])=<choice>, or type :release"' >&2
  fi

  # 4. Revisions and key collisions with the records already in this home.
  local existing revises='[]' rid rkey
  existing=$(fm_ask_derive "$ASK_STATE") || die "could not read the existing records"
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    case "$spec" in *'#'*) ;; *) die "--revises must be <ask-id>#KEY: $spec" ;; esac
    rid=${spec%%#*}
    rkey=${spec#*#}
    require_id "$rid"
    printf '%s' "$existing" | jq -e --arg i "$rid" --arg k "$rkey" \
      'any(.[]; .id == $i and any(.cards[]?; .key == $k))' >/dev/null \
      || die "--revises $spec names no card in this home"
    revises=$(printf '%s' "$revises" | jq -c --arg i "$rid" --arg k "$rkey" '. + [{id: $i, key: $k}]')
  done <<EOF
$revise_specs
EOF
  if [ -n "$card" ]; then
    # A gate this record asks about again, on which an older record has an answer
    # waiting or a question the call no longer asks, is replaced with all its
    # questions, so no half of the old card is left. Its talk goes on.
    local named=$revises unanswered
    revises=$(printf '%s' "$existing" | jq -c --argjson cards "$cards" --argjson rev "$revises" '
      (reduce ($cards[].gate | select(. != null) | ., (.also[]?)) as $g ({}; .[$g.task] = $g.asked)) as $covered
      | $rev + [.[] | .id as $id
                | [.cards[]? | select(.matchable and .gate != null and $covered[.gate.task] != null)] as $live
                | ([$live[] | select(.state == "answered"
                                     or (.gate.asked != null and .gate.asked != $covered[.gate.task]))
                    | .gate.task]) as $old
                | $live[] | select(.gate.task as $t | any($old[]; . == $t))
                | {id: $id, key: .key}]
      | unique_by([.id, .key])') || die "could not read the existing records"
    unanswered=$(printf '%s' "$existing" | jq -r --argjson rev "$revises" --argjson named "$named" '
      [.[] | .id as $id | .cards[]? | select(.state == "open") | {id: $id, key: .key}
       | select(. as $c | any($rev[]; . == $c) and (any($named[]; . == $c) | not))
       | "\(.id)#\(.key)"] | join(" ")') || die "could not read the existing records"
    [ -z "$unanswered" ] \
      || printf 'fm-captain-ask: not answered yet and replaced too: %s\n' "$unanswered" >&2
    card=$(printf '%s' "$existing" | jq -c --argjson card "$card" --argjson rev "$revises" '
      (INDEX(.[]; .id)) as $by
      | ([$rev[].id | $by[.] | select(. != null) | .card.talk // (if .has_chat then .id else null end)
          | select(. != null)] | .[0]) as $talk
      | $card + (if $talk then {talk: $talk} else {} end)') || die "could not carry the talk over"
  fi
  if [ -n "$card" ]; then
    local covered
    covered=$(printf '%s' "$existing" | jq -r --argjson cards "$cards" --argjson rev "$revises" '
      # The identity counts too: a call held again is a new call, which the
      # older answer would skip, so the older card no longer covers it.
      ([$cards[].gate | select(. != null) | ., (.also[]?) | {task, identity}]) as $mine
      | [.[] | select(.card != null) | .id as $id | .cards[]?
         | select(.matchable and .gate != null) | .key as $k
         | select(any($rev[]; .id == $id and .key == $k) | not)
         | (.gate.also[]? | {task, identity}) as $t | select(any($mine[]; . == $t))
         | "\($t.task) by \($id)#\($k)"]
      | unique | join(", ")') || die "could not read the existing records"
    [ -z "$covered" ] \
      || die "already covered through --also: $covered; pass --revises <ask-id>#KEY to replace that card, or withdraw it first"
  fi
  local clash
  clash=$(printf '%s' "$existing" | jq -r --argjson cards "$cards" --argjson rev "$revises" '
    [.[] | .id as $id | .cards[]? | select(.matchable) | {id: $id, key: .key}] as $live
    | [$cards[].key as $k | $live[] | select(.key == $k)
       | select(. as $l | $rev | any(.id == $l.id and .key == $l.key) | not)
       | "\(.key) in \(.id)"] | unique | join(", ")')
  [ -z "$clash" ] || die "key already open in this home: $clash; use a fresh letter, or --revises <ask-id>#KEY to replace it, or withdraw it first"
  if [ -n "$card" ]; then
    card=$(printf '%s' "$card" | jq -c --argjson cards "$cards" '
      ([$cards[].gate | select(. != null)]) as $gates
      | (if has("since") then . else
           ([$gates[0].identity // "" | split("#")[0] // "" | .[0:10] | select(length == 10)] | .[0]) as $day
           | if $day then .since = $day else . end
         end)
      | ([$gates[] | .task, (.also[]?.task)] | reduce .[] as $t ([]; if index([$t]) then . else . + [$t] end)) as $covers
      | if ($covers | length) > 0 then .covers = $covers else . end')
  fi

  # 5. Expiry, assemble, size.
  local expires_at=null epoch days
  if [ -n "$expires" ]; then
    case "$expires" in
      [0-9]d|[0-9][0-9]d|[0-9][0-9][0-9]d) ;;
      *) die "--expires must be <N>d, for example 14d: $expires" ;;
    esac
    days=${expires%d}
    [ "$days" -ge 1 ] || die "--expires must be at least 1d"
    epoch=$(fm_ask_iso_epoch "$now") || die "cannot read the current time"
    expires_at=$(jq -n -c --arg t "$(fm_ask_epoch_iso $((epoch + days * 86400)))" '$t')
  fi

  local label home_path home_role=main harness session pane writer home_json origin id record
  home_path=$ASK_HOME
  [ ! -f "$ASK_HOME/.fm-secondmate-home" ] || home_role=leader
  label=$(home_label)
  home_json=$(jq -n -c --arg p "$home_path" --arg l "$label" --arg r "$home_role" '{path: $p, label: $l, role: $r}')
  session=${FM_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}
  harness=${FM_HARNESS:-}
  [ -n "$harness" ] || { [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || harness=claude; }
  pane=${HERDR_PANE_ID:-}
  writer=$(jq -n -c --arg s "$session" --arg h "$harness" --arg p "$pane" --arg t "${FM_TASK_ID:-}" \
    --arg r "$role" --argjson d "$captain_driven" \
    '{session_id: $s, harness: $h, role: $r, captain_driven: $d}
     + (if $p == "" then {} else {pane: $p} end) + (if $t == "" then {} else {task_id: $t} end)')
  origin=$(jq -n -c --arg t "$origin_task" --arg r "$origin_report" \
    '(if $t == "" then {} else {task: $t} end) + (if $r == "" then {} else {report: $r} end)')

  local attempt=0 hex file created=0
  umask 077
  mkdir -p "$ASK_DIR" || die "cannot create $ASK_DIR"
  chmod 0700 "$ASK_DIR" 2>/dev/null || true
  while [ "$attempt" -lt 8 ]; do
    attempt=$((attempt + 1))
    hex=$(printf '%02x%02x' $((RANDOM % 256)) $((RANDOM % 256)))
    id="ask-$(printf '%s' "$now" | tr -d ':-')-$hex"
    record=$(jq -n -c --arg schema "$FM_ASK_SCHEMA" --arg id "$id" --arg at "$now" \
      --argjson home "$home_json" --argjson writer "$writer" --arg title "$title" --arg kind "$kind" \
      --argjson cards "$cards" --argjson revises "$revises" --argjson expires "$expires_at" \
      --argjson origin "$origin" --argjson card "${card:-null}" \
      '{schema: $schema, id: $id, created_at: $at, home: $home, writer: $writer, title: $title,
        kind: $kind, cards: $cards, revises: $revises, expires_at: $expires}
       + (if $card != null then {card: $card} else {} end)
       + (if ($origin | length) > 0 then {origin: $origin} else {} end)') || die "could not build the record"
    [ "$(printf '%s\n' "$record" | wc -c | tr -d ' ')" -le 16384 ] || die "the record is larger than 16 KB"
    file=$(record_file "$id")
    if ( set -o noclobber; printf '%s\n' "$record" > "$file" ) 2>/dev/null; then
      created=1
      break
    fi
  done
  [ "$created" = 1 ] || die "could not create a record in $ASK_DIR"

  local sha count gate_count keys
  sha=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256 (shasum or sha256sum is required)"
  fm_ask_event "$ASK_STATE" "$id" opened sha "$sha" \
    || die "recorded $id but could not append its opened event"
  count=$(printf '%s' "$cards" | jq 'length')
  gate_count=$(printf '%s' "$cards" | jq '[.[] | select(.gate != null)] | length')
  keys=$(printf '%s' "$cards" | jq -r 'map(.key) | join(",")')
  printf 'fm-captain-ask: recorded %s cards (%s gated). Put the id from the last line in your reply footer as %s.\n' \
    "$count" "$gate_count" "\`ask: $id\`"
  printf 'ASK_RECORD v1 %s cards=%s gates=%s sha=%s home=%s\n' "$id" "$keys" "$gate_count" "$sha" \
    "$(printf '%s' "$label" | tr -c 'A-Za-z0-9._-' '_')"
}

# --- closing a gate ----------------------------------------------------------
# A card closes its gate only against the lifecycle it was asked about: the task
# must still be an open captain call with the identity stored at `open`. A task
# released and re-held since, or closed elsewhere, is a different call, so an old
# reply must not close it. The exception is our own close that stopped part way:
# the newest answer on the row is then this record's decision text.
# Returns 0 to answer it, 3 when that close had already finished, 2 when the task
# could not be read, 1 otherwise.
call_state() {  # <ask-id> <task> <identity>
  local current rc=0 recorded
  current=$(hold_in_home open "$2" --identity </dev/null 2>/dev/null) || rc=$?
  case "$rc" in 0|1) ;; *) return 2 ;; esac
  [ "$rc" -ne 0 ] || [ "$current" != "$3" ] || return 0
  recorded=$(hold_in_home resolution "$2" </dev/null 2>/dev/null) || return 1
  case "$recorded" in "Typed ask $1: "*) ;; *) return 1 ;; esac
  [ "$rc" -eq 0 ] || return 3
  [ "${current%%#*}" = "${3%%#*}" ] || return 1
}

# The answered cards at the head of a decision text, without the replies.
decision_head() { sed '/^Captain reply (verbatim):$/,$d'; }

# Say so when a row this record closed holds other answers than it has now.
earlier_answer() {  # <ask-id> <card-task> <task> <decision-file>
  local recorded
  recorded=$(hold_in_home resolution "$3" </dev/null 2>/dev/null) || return 0
  case "$recorded" in "Typed ask $1: "*) ;; *) return 0 ;; esac
  [ "$(printf '%s\n' "$recorded" | decision_head)" != "$(decision_head < "$4")" ] || return 0
  printf 'gate %s: it was closed with an earlier answer of this card, not the one recorded now; fm-captain-ask.sh bring-back %s --gate %s asks it again\n' \
    "$3" "$1" "$2" >&2
}

# What one gate's cards say, against the rows as they are now.
gate_view() {  # <record-view> <task> <rows-json> <choices-only true|false>
  printf '%s' "$1" | jq -c --arg mode gate --arg task "$2" --slurpfile rows <(printf '%s' "$3") \
    --argjson choices_only "$4" -f "$JQ_PROG"
}

# Answer every task of one gate with one decision text, the --also tasks first so
# a failure leaves the card's own task open for the retry. Appends to CLOSED and
# sets STATUS to 1 when a task could not be closed. <redo> true takes a task that
# `--no-start` left held again, which only the leader's `close` does.
close_gate() {  # <id> <record-view> <gate-json> <start-work 1|0> <redo true|false>
  local id=$1 view=$2 gate=$3 start=$4 redo=$5 primary decision task identity mode state closed_before dealt
  primary=$(printf '%s' "$gate" | jq -r '.tasks[-1].task')
  decision="$ASK_DIR/$id.close-$primary.txt"
  printf '%s' "$view" | jq -r --arg mode decision --arg task "$primary" -f "$JQ_PROG" > "$decision" \
    || die "cannot write the decision text $decision"
  dealt=$(printf '%s' "$view" | jq -r '.dealt[]')
  closed_before=$(printf '%s' "$view" | jq -r --argjson redo "$redo" \
    'if $redo then .closed_tasks - .dealt else .closed_tasks end | .[]')
  while IFS=$'\037' read -r task identity mode <&3; do
    [ -n "$task" ] || continue
    case $'\n'"$closed_before"$'\n' in
      *$'\n'"$task"$'\n'*)
        case $'\n'"$dealt"$'\n' in
          *$'\n'"$task"$'\n'*)
            [ "$start" != 1 ] || [ "$mode" != release ] \
              || printf 'gate %s: still held, because it was left not started; fm-captain-ask.sh close %s --gate %s --go starts it\n' \
                "$task" "$id" "$primary"
            ;;
          *) earlier_answer "$id" "$primary" "$task" "$decision" ;;
        esac
        continue
        ;;
    esac
    state=0
    call_state "$id" "$task" "$identity" || state=$?
    if [ "$state" = 2 ]; then
      printf 'gate %s: not closed (the task %s could not be read); run it again\n' "$primary" "$task" >&2
      STATUS=1
      return 0
    fi
    if [ "$state" = 1 ]; then
      if [ "$task" = "$primary" ]; then
        printf 'gate %s: not closed (it is no longer the open captain call these cards were asked against; the answer is recorded, so re-ask or answer the task directly with bin/fm-captain-hold.sh answer)\n' "$task" >&2
        STATUS=1
      else
        printf 'gate %s: skipped (it is no longer the open captain call these cards were asked against)\n' "$task"
      fi
      continue
    fi
    if [ "$state" = 0 ] && [ "$mode" = release ] && [ "$start" != 1 ]; then
      fm_ask_event "$ASK_STATE" "$id" gate_closed task "$task" outcome no-start \
        || die "could not record $task on $id"
      printf 'gate %s: not started; the work stays held\n' "$task"
      continue
    fi
    local hold_args
    hold_args=(answer "$task" --decision-file "$decision")
    [ "$mode" != release ] || hold_args+=(--release)
    if [ "$state" = 3 ] || hold_in_home "${hold_args[@]}" </dev/null >/dev/null; then
      fm_ask_event "$ASK_STATE" "$id" gate_closed task "$task" \
        || die "closed $task but could not record it on $id"
      printf 'gate %s: closed\n' "$task"
      CLOSED="${CLOSED:+$CLOSED,}$task"
      [ "$state" != 3 ] || earlier_answer "$id" "$primary" "$task" "$decision"
    else
      printf 'gate %s: not closed (fm-captain-hold.sh answer refused); run it again once that is fixed\n' "$task" >&2
      STATUS=1
      return 0
    fi
  done 3<<EOF
$(printf '%s' "$gate" | jq -r '.tasks[] | [.task, .identity, .now] | join("\u001f")')
EOF
}

answered_line() {  # <id> <closed-tasks>
  local view sha
  view=$(derived_record "$1")
  sha=$(fm_ask_sha12 "$(record_file "$1")" 2>/dev/null || printf '%s' -)
  printf '%s' "$view" | jq -r --arg closed "${2:--}" --arg sha "$sha" '
    def keys_or_dash: if length == 0 then "-" else join(",") end;
    "ASK_ANSWERED v1 \(.id) state=\(.state) answered=\(.answered | keys_or_dash) open=\(.open | keys_or_dash) closed=\($closed) sha=\($sha)"'
}

# Reading the records, storing an answer and closing what it settles are one
# step: two runs at once could each act on half of what the other wrote.
ANSWERS_LOCK=''
answers_lock() {
  [ -d "$ASK_DIR" ] || return 0
  ANSWERS_LOCK="$ASK_STATE/.ask-answers.lock"
  fm_lock_acquire_wait "$ANSWERS_LOCK" || die "cannot lock the records of this home"
  trap 'fm_lock_release "$ANSWERS_LOCK"' EXIT
}

# --- answered ----------------------------------------------------------------
cmd_answered() {
  local only='' choices_only=false
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --choices-only) choices_only=true ;;
      -*) usage ;;
      *) [ -z "$only" ] || usage; only=$1; require_id "$only" ;;
    esac
    shift
  done
  local reply pairs derived matches
  reply=$(cat)
  [ -n "$reply" ] || die "the captain's reply is empty; pass it on stdin"
  [ "$(printf '%s' "$reply" | wc -c | tr -d ' ')" -le 5000 ] || die "the reply is longer than 5000 bytes; pass the keyed part only"
  pairs=$(printf '%s' "$reply" | jq -R -s -c --arg mode reply --argjson choices_only "$choices_only" -f "$JQ_PROG") \
    || die "could not read the reply"
  [ "$(printf '%s' "$pairs" | jq '.pairs | length')" -gt 0 ] \
    || die "no keyed answers (KEY=value) found in the reply"
  local note
  note=$(printf '%s' "$pairs" | jq -r '.note // ""') || die "could not read the reply"
  answers_lock
  derived=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  matches=$(printf '%s' "$derived" | jq -c --argjson p "$pairs" --arg only "$only" '
    [.[] | select($only == "" or .id == $only)] as $recs
    | $p.pairs | map(. as $pair | $pair + {hits: [$recs[] | . as $r | $r.cards[]? | select(.key == $pair.key and .matchable) | $r.id]})')
  local ambiguous
  ambiguous=$(printf '%s' "$matches" | jq -r '[.[] | select(.hits | length > 1) | "\(.key) in \(.hits | join(" and "))"] | join(", ")')
  [ -z "$ambiguous" ] || die "key matches cards in two records ($ambiguous); name the record: fm-captain-ask.sh answered <ask-id>"

  local STATUS=0 unmatched touched='' key value id last
  unmatched=$(printf '%s' "$matches" | jq -r '[.[] | select(.hits | length == 0) | .key] | join(" ")')
  for key in $unmatched; do
    printf 'fm-captain-ask: key %s matches no open card in this home\n' "$key" >&2
    STATUS=1
  done
  while IFS=$'\037' read -r key value id; do
    [ -n "$key" ] || continue
    # The reply is kept verbatim, once per record per call, before its first card.
    case " $touched " in
      *" $id "*) ;;
      *)
        last=$(printf '%s' "$derived" | jq -r --arg id "$id" '.[] | select(.id == $id) | .replies | last // empty')
        if [ "$last" != "$reply" ]; then
          fm_ask_event "$ASK_STATE" "$id" replied text "$reply" || die "could not record the reply on $id"
        fi
        touched="$touched $id"
        ;;
    esac
    fm_ask_event "$ASK_STATE" "$id" card_answered key "$key" value "$value" note "$note" \
      || die "could not record $key on $id"
    printf 'card %s=%s\n' "$key" "$value"
  done <<EOF
$(printf '%s' "$matches" | jq -r '.[] | select(.hits | length == 1) | [.key, .value, .hits[0]] | join("\u001f")')
EOF

  local final_lines='' task gate view rows='' why
  for id in $touched; do
    view=$(derived_record "$id")
    [ -n "$view" ] || die "record $id disappeared"
    local CLOSED=''
    # Gates of the cards this reply touched, once each, in card order.
    for task in $(printf '%s' "$view" | jq -r --argjson m "$matches" --arg id "$id" '
        [.cards[] | select(.gate != null and (.key as $k | $m | any(.key == $k and (.hits | index($id) != null)))) | .gate.task]
        | unique | .[]'); do
      [ -n "$rows" ] || rows=$(ask_rows) || die "recorded the answers but could not read the backlog; run answered again"
      gate=$(gate_view "$view" "$task" "$rows" "$choices_only") || die "could not read gate $task of $id"
      if [ "$(printf '%s' "$gate" | jq '.missing | length')" -gt 0 ]; then
        printf 'gate %s: waiting on %s\n' "$task" "$(printf '%s' "$gate" | jq -r '.missing | join(",")')"
      elif [ "$(printf '%s' "$gate" | jq -r '.later')" = true ]; then
        fm_ask_event "$ASK_STATE" "$id" gate_later task "$task" || true
        printf 'gate %s: answered %s; re-hold with bin/fm-captain-hold.sh hold %s --reason <reason> --until <date>, not closed\n' "$task" "\`later\`" "$task"
      else
        why=$(printf '%s' "$gate" | jq -r '.wait // empty')
        if [ -n "$why" ]; then
          printf 'gate %s: waiting on the leader (%s)\n' "$task" "$why"
        else
          close_gate "$id" "$view" "$gate" 1 false
        fi
      fi
    done
    final_lines="${final_lines}$(answered_line "$id" "$CLOSED")"$'\n'
  done
  [ -z "$final_lines" ] || printf '%s' "$final_lines"
  exit "$STATUS"
}

# --- close and bring-back ----------------------------------------------------
# The record of one home and the card task of the gate that <task> belongs to,
# whether it is that task or an --also of it.
gate_of() {  # <id> <task>; sets GATE_VIEW and GATE_TASK
  GATE_VIEW=$(derived_record "$1")
  [ -n "$GATE_VIEW" ] || die "no record $1 in this home"
  GATE_TASK=$(printf '%s' "$GATE_VIEW" | jq -r --arg t "$2" '
    [.cards[] | select(.gate != null) | select(.gate.task == $t or any(.gate.also[]?; .task == $t)) | .gate.task]
    | if index($t) then $t else .[0] // empty end')
  [ -n "$GATE_TASK" ] || die "no card of $1 gates $2"
}

parse_gate_args() {  # <command args...>; sets ARG_ID ARG_TASK ARG_GO ARG_NOSTART
  ARG_ID=${1:-} ARG_TASK='' ARG_GO=0 ARG_NOSTART=0
  [ -n "$ARG_ID" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --gate) [ "$#" -ge 2 ] || usage; ARG_TASK=$2; shift ;;
      --go) ARG_GO=1 ;;
      --no-start) ARG_NOSTART=1 ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$ARG_ID"
  [ -n "$ARG_TASK" ] || usage
  require_task_slug "$ARG_TASK" --gate
}

cmd_close() {
  parse_gate_args "$@"
  leader_only close
  local id=$ARG_ID rows gate work STATUS=0 CLOSED=''
  answers_lock
  gate_of "$id" "$ARG_TASK"
  rows=$(ask_rows) || die "could not read the backlog"
  gate=$(gate_view "$GATE_VIEW" "$GATE_TASK" "$rows" false) || die "could not read gate $GATE_TASK of $id"
  [ "$(printf '%s' "$gate" | jq '.missing | length')" -eq 0 ] \
    || die "gate $GATE_TASK still waits for an answer on $(printf '%s' "$gate" | jq -r '.missing | join(",")')"
  [ "$(printf '%s' "$gate" | jq '.unsettled | length')" -eq 0 ] \
    || die "$(printf '%s' "$gate" | jq -r '.unsettled | join(",")') is answered later or still-open, so there is nothing to close"
  [ "$ARG_NOSTART" = 1 ] || [ "$(printf '%s' "$gate" | jq '.reworded | length')" -eq 0 ] \
    || die "$(printf '%s' "$gate" | jq -r '.reworded | join(",")') is now held for another reason than these cards asked about: open a new card on it, or answer it with bin/fm-captain-hold.sh answer"
  work=$(printf '%s' "$gate" | jq -r 'any(.tasks[]; .now == "release")')
  if [ "$work" = true ]; then
    [ $((ARG_GO + ARG_NOSTART)) -eq 1 ] \
      || die "gate $GATE_TASK holds work: use --go to start it, or --no-start to leave it held"
    if [ "$ARG_GO" = 1 ]; then
      [ "$(printf '%s' "$gate" | jq '(.go | length) > 0 and (.go_missed | length) == 0')" = true ] \
        || die "The owner did not press the go choice. Open a new version of the card with what they asked for, or use \`--no-start\`"
    fi
  else
    [ $((ARG_GO + ARG_NOSTART)) -eq 0 ] || die "--go and --no-start are for a gate that holds work; drop them"
  fi
  close_gate "$id" "$GATE_VIEW" "$gate" "$ARG_GO" true
  answered_line "$id" "$CLOSED"
  exit "$STATUS"
}

# A free task id for a brought-back question.
back_id() {  # <task>
  local n new rc
  for n in '' 2 3 4 5 6 7 8 9; do
    new="$1-back$n"
    rc=0
    hold_in_home open "$new" --distinguish-absent </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" = 3 ]; then
      printf '%s' "$new"
      return 0
    fi
  done
  return 1
}

cmd_bring_back() {
  parse_gate_args "$@"
  [ $((ARG_GO + ARG_NOSTART)) -eq 0 ] || usage
  leader_only bring-back
  local id=$ARG_ID rows gate task closed prior new row stored state title repo reason STATUS=0 done_any=0
  answers_lock
  gate_of "$id" "$ARG_TASK"
  rows=$(ask_rows) || die "could not read the backlog"
  gate=$(gate_view "$GATE_VIEW" "$GATE_TASK" "$rows" false) || die "could not read gate $GATE_TASK of $id"
  closed=$(printf '%s' "$GATE_VIEW" | jq -r '(.closed_tasks - .dealt)[]')
  for task in $(printf '%s' "$gate" | jq -r '.tasks[].task'); do
    case $'\n'"$closed"$'\n' in *$'\n'"$task"$'\n'*) ;; *) continue ;; esac
    done_any=1
    prior=$(printf '%s' "$GATE_VIEW" | jq -r --arg t "$task" '[.brought_back[] | select(.task == $t) | .new] | last // empty')
    if [ -n "$prior" ]; then
      printf '%s\n' "$prior"
      continue
    fi
    if hold_in_home open "$task" </dev/null >/dev/null 2>&1; then
      printf 'fm-captain-ask: %s is already held for the captain\n' "$task" >&2
      continue
    fi
    row=$(printf '%s' "$rows" | jq -c --arg t "$task" '[.[] | select(.id == $t)] | .[0] // {}')
    state=$(printf '%s' "$row" | jq -r '.state // "done"')
    reason=$(printf '%s' "$GATE_VIEW" | jq -r --arg t "$GATE_TASK" --arg id "$id" '
      def flat: gsub("\\s+"; " ");
      ([.cards[] | select(.gate != null and .gate.task == $t)
        | "\(.question) - recorded answer: \(.value)"] | join("; ")) as $asked
      | "Brought back after a wrong close. \($asked). Captain wrote: \((.replies | last // "") | flat | .[0:600]) (record \($id))"')
    if [ "$state" = "done" ]; then
      # A run cut after the hold and before its event left the new row behind.
      new=$(printf '%s' "$rows" | jq -r --arg t "$task" \
        '[.[] | select(.captain and .origin == $t and (.id | startswith($t + "-back"))) | .id] | .[0] // empty')
      if [ -n "$new" ]; then
        fm_ask_event "$ASK_STATE" "$id" brought_back task "$task" new "$new" \
          || die "$new is held but could not be recorded on $id"
        printf '%s\n' "$new"
        continue
      fi
      new=$(back_id "$task") || die "no free id to bring $task back under"
      # What `open` kept of the row stands in for one that has been archived.
      stored=$(printf '%s' "$GATE_VIEW" | jq -c --arg t "$task" \
        '[.cards[].gate | select(. != null) | ., (.also[]?) | select(.task == $t)] | .[0] // {}')
      title=$(printf '%s' "$row" | jq -r 'if .cut then empty else .title // empty end')
      [ -n "$title" ] || title=$(printf '%s' "$stored" | jq -r '.title // empty')
      [ -n "$title" ] || title=$(printf '%s' "$GATE_VIEW" | jq -r --arg t "$GATE_TASK" \
        '[.cards[] | select(.gate != null and .gate.task == $t) | .question] | .[0][0:80]')
      repo=$(printf '%s' "$row" | jq -r '.repo // empty')
      [ -n "$repo" ] || repo=$(printf '%s' "$stored" | jq -r '.repo // empty')
      local hold_args
      hold_args=(hold "$new" --title "$title" --reason "$reason" --origin "$task")
      [ -z "$repo" ] || hold_args+=(--repo "$repo")
    else
      new=$task
      local hold_args
      hold_args=(hold "$task" --reason "$reason")
      [ ! -f "$ASK_STATE/$task.meta" ] \
        || printf 'fm-captain-ask: warning: a worker already runs %s; stop or steer it\n' "$task" >&2
    fi
    if hold_in_home "${hold_args[@]}" </dev/null >/dev/null; then
      fm_ask_event "$ASK_STATE" "$id" brought_back task "$task" new "$new" \
        || die "held $new but could not record it on $id"
      printf '%s\n' "$new"
    else
      printf 'fm-captain-ask: could not hold %s again\n' "$task" >&2
      STATUS=1
    fi
  done
  [ "$done_any" = 1 ] || die "nothing on gate $GATE_TASK of $id was closed or released"
  exit "$STATUS"
}

# --- missing, skip, free-keys ------------------------------------------------
cmd_missing() {
  local json=0 new=0 only='' since='' file rows views today out
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --new) new=1 ;;
      --task) [ "$#" -ge 2 ] || usage; only=$2; require_task_slug "$only" --task; shift ;;
      *) usage ;;
    esac
    shift
  done
  if [ "$new" = 1 ]; then
    file="$ASK_CONFIG/call-records"
    [ -f "$file" ] || die "--new needs $file, which holds the start date"
    since=$(sed -n '1p' "$file" | tr -d '[:space:]')
    case "$since" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
      *) die "$file must hold a YYYY-MM-DD date" ;;
    esac
  fi
  rows=$(ask_rows) || die "could not read the backlog"
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  today=$(fm_ask_now)
  out=$(jq -n -c --arg mode missing --slurpfile rows <(printf '%s' "$rows") \
    --slurpfile views <(printf '%s' "$views") \
    --slurpfile skips <([ ! -f "$ASK_DIR/skips.jsonl" ] || jq -R -c 'fromjson? // empty' "$ASK_DIR/skips.jsonl") \
    --arg today "${today:0:10}" --arg since "$since" --arg only "$only" -f "$JQ_PROG") \
    || die "could not work out the missing cards"
  if [ "$json" = 1 ]; then
    printf '%s' "$out" | jq -c '.rows'
  else
    printf '%s' "$out" | jq -r '.rows[] | [.id, .needs, (.hold_set // "-"), (.title // "-")] | @tsv'
  fi
  printf '%s' "$out" | jq -r '"fm-captain-ask: \(.rows | length) listed, \(.put_off) put off, \(.skipped) skipped"
    + (if .dealt > 0 then ", \(.dealt) dealt with" else "" end)' >&2
}

cmd_skip() {
  local task=${1:-} reason='' off=0 identity line
  [ -n "$task" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || usage; reason=$2; shift ;;
      --off) off=1 ;;
      *) usage ;;
    esac
    shift
  done
  require_task_slug "$task" skip
  require_writer "skip a call"
  if [ "$off" = 1 ]; then
    [ -z "$reason" ] || usage
    line=$(jq -n -c --arg at "$(fm_ask_now)" --arg t "$task" '{at: $at, task: $t, off: true}') || die "could not build the line"
  else
    one_line --reason "$reason" 300
    local blank='^<[^<>]+>$'
    [[ ! "$reason" =~ $blank ]] || die "--reason still holds the blank $reason; say why"
    identity=$(call_identity "$task") || exit 1
    line=$(jq -n -c --arg at "$(fm_ask_now)" --arg t "$task" --arg s "${identity%%#*}" --arg r "$reason" \
      '{at: $at, task: $t, hold_set: $s, reason: $r}') || die "could not build the line"
  fi
  umask 077
  mkdir -p "$ASK_DIR" || die "cannot create $ASK_DIR"
  fm_ask_append "$ASK_DIR/skips.jsonl" "$ASK_STATE/.ask-skips.lock" "$line" || die "could not record the skip"
  if [ "$off" = 1 ]; then
    printf 'fm-captain-ask: %s is listed again\n' "$task"
  else
    printf 'fm-captain-ask: skipping %s until it is held anew\n' "$task"
  fi
}

cmd_free_keys() {
  local n=${1:-} keys
  [ "$#" -eq 1 ] || usage
  case "$n" in [1-9]|1[0-2]) ;; *) die "free-keys takes a number from 1 to 12" ;; esac
  keys=$(fm_ask_derive "$ASK_STATE" | jq -r --arg mode free --argjson n "$n" -f "$JQ_PROG") \
    || die "could not read the records"
  [ -n "$keys" ] || die "no $n free keys of one letter are left"
  printf '%s\n' "$keys"
}

# --- withdraw ----------------------------------------------------------------
cmd_withdraw() {
  local id=${1:-} reason=''
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || usage; reason=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  one_line --reason "$reason" 300
  local view
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  [ "$(printf '%s' "$view" | jq -r '.state')" != withdrawn ] || die "$id is already withdrawn"
  fm_ask_event "$ASK_STATE" "$id" withdrawn reason "$reason" \
    || die "could not record the withdrawal"
  printf 'fm-captain-ask: withdrew %s\n' "$id"
}

# --- show --------------------------------------------------------------------
cmd_show() {
  local id=${1:-} fmt=text view
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) fmt=json ;;
      --markdown) fmt=markdown ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  case "$fmt" in
    json) printf '%s\n' "$view" ;;
    markdown)
      printf '| Key | Decision | Choices | Recommended | Why |\n| --- | --- | --- | --- | --- |\n'
      printf '%s' "$view" | jq -r '
        .cards[] | "| \(.key) | \(.question) | \(.options | map("`" + .value + "`") | join(", ")) | \(if .recommended then "`" + .recommended + "`" else "" end) | \(([.options[] | select(.recommended) | .note] | .[0]) // "") |"'
      printf '\nReply with keyed answers: %s\n' "$(printf '%s' "$view" | jq -r '.cards | map(.key + "=...") | join("; ")')"
      ;;
    text)
      printf '%s' "$view" | jq -r '
        "ask \(.id)  state=\(.state)  \(.title)",
        "home \(.home.path)  written \(.created_at) by \(.writer.role)\(if .writer.session_id != "" then " session " + .writer.session_id else "" end)",
        (.cards[] | "card \(.key)  \(.state)  \(.question)",
          (if (.options | length) > 0 then "  choices: " + (.options | map(.value + (if .recommended then "*" else "" end)) | join(", ")) else empty end),
          (if .gate then "  gate: \(.gate.task) (\(.gate.mode))" + (if .gate_closed then " closed" else "" end) else empty end),
          (.gate.also // [] | .[] | "  also: \(.task) (\(.mode))"),
          (.options[] | select(.go == true) | "  go: \(.value)"),
          (if .value != null then "  answer: \(.value)" else empty end))'
      ;;
  esac
}

# --- list --------------------------------------------------------------------
cmd_list() {
  local only_open=0 all=0 json=0 resolve=0 homes home state derived tasks gates out='[]'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --open) only_open=1 ;;
      --all-homes) all=1 ;;
      --json) json=1 ;;
      --resolve) resolve=1 ;;
      *) usage ;;
    esac
    shift
  done
  if [ "$all" = 1 ]; then
    homes=$(fm_ask_local_homes "$ASK_HOME" "$DATA")
  else
    homes=$ASK_HOME
  fi
  while IFS= read -r home; do
    [ -n "$home" ] || continue
    if [ "$home" = "$ASK_HOME" ]; then state=$ASK_STATE; else state="$home/state"; fi
    derived=$(fm_ask_derive "$state") || continue
    if [ "$resolve" = 1 ]; then
      tasks=$(fm_ask_gate_tasks "$derived")
      if [ -n "$tasks" ]; then
        # shellcheck disable=SC2086 # one task slug per word
        gates=$(fm_ask_resolve_gates "$home" $tasks)
        derived=$(fm_ask_derive "$state" "$gates") || continue
      fi
    fi
    out=$(printf '%s\n%s' "$out" "$(printf '%s' "$derived" | jq -c --arg h "$home" 'map(. + {listed_from: $h})')" | jq -s -c 'add')
  done <<EOF
$homes
EOF
  if [ "$only_open" = 1 ]; then
    out=$(printf '%s' "$out" | jq -c 'map(select(.state == "open" or .state == "partial"))')
  fi
  if [ "$json" = 1 ]; then
    printf '%s\n' "$out"
  else
    printf '%s' "$out" | jq -r '.[] | [.id, .state, (.open // [] | if length == 0 then "-" else join(",") end),
      (.home.label // .listed_from), (.title // "-")] | @tsv'
  fi
}

# --- check -------------------------------------------------------------------
cmd_check() {
  local id=${1:-} printed='' file actual verdict view
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --printed-sha) [ "$#" -ge 2 ] || usage; printed=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  file=$(record_file "$id")
  [ -f "$file" ] || { printf 'fm-captain-ask: no record %s in this home\n' "$id" >&2; exit 2; }
  actual=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256"
  if [ -z "$printed" ]; then
    view=$(derived_record "$id")
    printed=$(printf '%s' "$view" | jq -r '.opened_sha // empty')
  fi
  printed=${printed:0:12}
  if [ -z "$printed" ]; then
    printf 'check %s: file sha=%s printed sha=- -> UNVERIFIED\n' "$id" "$actual"
    exit 1
  fi
  if [ "$actual" = "$printed" ]; then verdict=OK; else verdict=MODIFIED; fi
  printf 'check %s: file sha=%s printed sha=%s -> %s\n' "$id" "$actual" "$printed" "$verdict"
  [ "$verdict" = OK ]
}

case "$CMD" in
  open) cmd_open "$@" ;;
  answered) cmd_answered "$@" ;;
  close) cmd_close "$@" ;;
  bring-back) cmd_bring_back "$@" ;;
  missing) cmd_missing "$@" ;;
  skip) cmd_skip "$@" ;;
  free-keys) cmd_free_keys "$@" ;;
  withdraw) cmd_withdraw "$@" ;;
  show) cmd_show "$@" ;;
  list) cmd_list "$@" ;;
  check) cmd_check "$@" ;;
  *) usage ;;
esac
