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
#       [--origin-task <id>] [--origin-report <path>] [card options]
#       [--dry-run] [--again KEY=<reason>]...  (cards on stdin)
#   fm-captain-ask.sh guide
#   fm-captain-ask.sh template decision|compare|work|settled|words|live|you
#   fm-captain-ask.sh before <task-id> [--json]
#   fm-captain-ask.sh answered [<ask-id>] [--choices-only]  (the captain's reply on stdin)
#   fm-captain-ask.sh close <ask-id> --gate <task-id> [--go|--no-start]
#   fm-captain-ask.sh bring-back <ask-id> --gate <task-id>
#   fm-captain-ask.sh missing [--json] [--new] [--task <task-id>]
#   fm-captain-ask.sh skip <task-id> (--reason <text> | --off)
#   fm-captain-ask.sh free-keys <n>
#   fm-captain-ask.sh withdraw <ask-id> --reason <text>
#   fm-captain-ask.sh chat <ask-id> --request <id> [--json]  (the message as JSON on stdin)
#   fm-captain-ask.sh say <ask-id> --re <seq> [--settles KEY=<value>] -  (the answer on stdin)
#   fm-captain-ask.sh waiting [--json] [--peek]
#   fm-captain-ask.sh show <ask-id> [--json] [--markdown] [--card]
#   fm-captain-ask.sh list [--open] [--all-homes] [--json] [--resolve]
#   fm-captain-ask.sh check <ask-id> [--printed-sha <sha>]
#
# Card options: --short <text> --why <text> --fact <text>... --proof 'label=/abs/path'...
#   --form <kind> --back --rank 1|2|3 --old --since YYYY-MM-DD
#   --checked --card-file <path.json>
#
# CARDS, one per stdin line:  KEY | question | choice* | choice -- note
#   KEY is one capital letter and one or two digits (Z1, A12). A trailing `*` on a
#   choice marks the recommended one; ` -- note` adds a note. A card needs at least
#   KEY and a question, and a question with no choices is free text. Choice values
#   may not contain `;` or `|`, so `Z1=<value>` stays unambiguous. Limits: 12
#   cards, 8 choices per card, 400 characters per question, 60 per choice value,
#   200 per note, 16 KB per record (32 KB with a card); control characters become
#   spaces. Blank lines
#   and lines starting with `#` are skipped.
#
# CARD. Any card option adds the display object `card` to the record; without one
# the record has none. --card-file is one JSON object with the same fields, and a
# flag wins over the file. --form names the kind: decision (the default), compare,
# work, settled, words, live or you; `returned` means decision with back.
# `template <kind>` prints the card line and the fields of a kind, each limit in
# the place of its value, and bin/fm-captain-ask.jq holds the one map of the
# fields, their limits (code points) and what each kind must have. `open` refuses
# a field it does not know, a value outside its shape, an unfilled `<...>` blank
# and a card that lacks what its kind needs, naming the fix and the guide
# (`guide` prints .agents/skills/card-guide/SKILL.md); it never refuses wording.
# Code fills `since` (the date the first gate was held, unless --since),
# `checked_at` (--checked), `covers` (every gated and --also task) and the
# `value` and `at` of `earlier`; the file may not hold those, changed, talk or
# message.draft. --old marks a card that may be out of date and needs --checked.
# --dry-run runs every check, writes nothing and prints the card as text, which
# `show <id> --card` also prints; its last line says what an answer does.
#
# KINDS. `settled` closes calls that look done (`close it`, `still-open`),
# `words` approves a message, `live` a change to a live system (`drop it` only:
# the go is typed in the worker's tab), and `you` is something only the captain
# can do (`done`, `I am stuck`). Code writes those choices, so the card lines are
# `KEY | question`, every key needs --gate and --go is refused; `done` on a piece
# of work is also its go. A choice that waits (still-open, drop it, done, I am
# stuck, save as a draft, send it for me) is recorded and leaves its gate held for
# the leader; `close` is refused on I am stuck. Words that are no choice of such
# a card wait too, and a typed reply may spell a fixed choice in any case. No
# other kind takes a fixed choice, and no card recommends later or still-open.
# settled and words take questions only, a decision never takes a piece of work,
# and `words` cannot be opened yet (--dry-run draws it).
#
# PICTURES. drawing.path and a choice's picture must be a regular PNG or JPEG
# file of at most 5 MB, 20 MB for a card; `open` copies them to
# ask-records/<id>.files/ and the record names the copy.
#
# EARLIER ANSWERS. `before <task>` prints what the captain answered on the same
# work (the task, the ids its text names, its prefix parent and their origins),
# newest first, then the calls there that were answered without a card. An
# `earlier` entry names ask, key, fit (keeps|changes) and words. `open` refuses a
# question whose words were answered on that work in the last 30 days, unless
# --again KEY=<reason> says why, which it records in `earlier`; an answer taken
# back with `bring-back` does not count, one ended with `close --no-start` does.
# An answer on a piece of work refuses only a question on that same task, since
# many tasks are asked in the same words.
# Other answers on the work that the card does not name are listed on stderr.
# `later` is no answer.
#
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
#                --no-start`), gate_later, brought_back, withdrawn, chat,
#                chat_sent.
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
# stored with each answer of that reply. A key that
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
# CHAT. The captain's questions about a card stay with it and are never an
# answer: a message records no choice, closes nothing and starts nothing. The
# talk is `chat` lines in the events file of the card's first record, which a
# newer version names in `card.talk`: {at, seq, who owner|leader|worker|code,
# text, on [{where, words, text}], request, card (the version it was written
# on), re, kind}, and `chat_sent` {seq, to leader|worker, note, woken} says
# where one was saved; `woken: false` is handed over again by the next try. The
# id a note or `waiting` names is the one whose talk holds the message. `chat`
# takes {text, on} (text 2000, 12 comments, words 300, a comment 1000
# characters; `where` names a part of the card) with the sender's --request id:
# the same id a second time records nothing and does only what is missing. It
# goes to the task inbox of a worker that wrote the newest version and still
# runs, else to the leader's notes (`fm-inbox.sh note`), never into a tab, and
# prints `CHAT v1 <root> seq=<n> state=saved|not_delivered to=<who>` (--json:
# {seq, state, to}); exit 3 means it is kept and nobody was woken. Refused with
# `CHAT_REFUSED v1 gone|closed|bad_text|full` (--json: {refused}): closed is a
# card with no question open or waiting for the leader on its newest version or
# the one written on, and full a talk of 56 lines, so that answers still fit in
# 60. A message of only `guide` comments is taken on a closed card too. chat is
# refused for a worker and inside an agent's session (FM_TASK_ID, FM_SESSION_ID
# or CLAUDE_CODE_SESSION_ID): a guard against a mistake, not against an
# attacker.
# SAY answers message --re, and every earlier one that has no answer, in at
# most 1200 characters; the leader on any card, a worker on its own. Another
# answer to an answered message is refused. --settles also records the
# captain's words as the answer of one question, marked `by: words` with `re`,
# and closes its gate by the rules of --choices-only. Every one of these must
# hold: a decision or compare card; a listed choice that is not a go, does not
# wait and is not `later` or `still-open` (in any case, with or without a full
# stop); a gate that is a question (`done`) and holds no work by --also; no
# answer yet; the newest version; and --re the captain's newest message,
# written on that version, with no `changed` or `taken-back` line after it. The
# same --re and value a second time only finish what a cut run left.
# WAITING lists the messages with no answer, oldest first (card, message,
# minutes, who has it, its start), and hands over one that was never handed
# over unless --peek. A message of only `guide` comments never waits. The wake
# drain shows one line for a message older than 15 minutes.
#
# LOCK. open, answered, close, withdraw, bring-back and say --settles hold the
# home's one write lock, <state>/.ask-write.lock, from their first read of the
# records to their last write, and give up after 20 seconds with exit 75
# (`open --dry-run` writes nothing and takes none). chat and a plain say take
# only the talk's own lock, so a question never waits for a closing row.
#
# Test seam: FM_CAPTAIN_ASK_NOW pins the UTC time (YYYY-MM-DDTHH:MM:SSZ).
# Exit codes: 0 done, also when answers wait for the leader; 1 refused or failed
# (including an unmatched key or a gate that did not close); 2 usage; 3 a chat
# message kept with nobody woken; 75 the write lock is held.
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

# A command that writes records and closes calls from them holds the home's one
# write lock from here to its end. Its options and stdin are read first, so a
# wrong command line and a slow writer are never waited for under the lock. Only
# a command function takes it, once.
hold_write_lock() {
  mkdir -p "$ASK_STATE" || die "cannot create $ASK_STATE"
  if ! fm_ask_write_lock "$ASK_STATE"; then
    printf 'fm-captain-ask: another answer is being recorded; try again\n' >&2
    exit 75
  fi
  trap 'fm_ask_write_unlock "$ASK_STATE"' EXIT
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

# A refusal of a card's content names where the rules are.
die_card() { die "$* Guide: fm-captain-ask.sh guide"; }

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
  [ -z "$err" ] || die_card "$err."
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

# The pictures a card names, one path per line, each once.
card_pictures() {  # <card>
  printf '%s' "$1" | jq -r '[(.drawing | select(.type == "picture") | .path), (.q[]?.choices[]?.picture // empty)]
    | reduce .[] as $p ([]; if index([$p]) then . else . + [$p] end) | .[]'
}

# png or jpg for a picture that may be kept, else a refusal.
picture_type() {  # <path>
  local size
  [ -f "$1" ] && [ ! -L "$1" ] || die_card "picture $1 is not a regular file."
  [ -r "$1" ] || die_card "picture $1 cannot be read."
  size=$(wc -c < "$1" | tr -d ' ') || die_card "picture $1 cannot be read."
  [ "$size" -le 5242880 ] || die_card "picture $1 is larger than 5 MB."
  case "$(head -c 8 "$1" | od -An -tx1 | tr -d ' \n')" in
    89504e470d0a1a0a) printf 'png' ;;
    ffd8ff*) printf 'jpg' ;;
    *) die_card "picture $1 is neither a PNG nor a JPEG." ;;
  esac
}

check_pictures() {  # <card>
  local path total=0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    picture_type "$path" >/dev/null
    total=$((total + $(wc -c < "$path" | tr -d ' ')))
  done <<EOF
$(card_pictures "$1")
EOF
  [ "$total" -le 20971520 ] || die_card "the pictures of one card take at most 20 MB."
}

# Copy the pictures beside the record, because a picture often lies in a
# temporary folder, and point the card at the copies. Sets CARD.
keep_pictures() {  # <card> <folder> [plan: only point at them, copy nothing]
  local folder=$2 mode=${3:-} path ext n=0
  CARD=$1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    n=$((n + 1))
    ext=$(picture_type "$path") || return 1
    [ "$mode" = plan ] || { cp -- "$path" "$folder/$n.$ext" && chmod 0600 "$folder/$n.$ext"; } || return 1
    CARD=$(printf '%s' "$CARD" | jq -c --arg old "$path" --arg new "$folder/$n.$ext" '
      reduce paths(. == $old) as $p (.;
        if $p[-1] == "picture" or ($p[0] == "drawing" and $p[-1] == "path") then setpath($p; $new) else . end)') \
      || return 1
  done <<EOF
$(card_pictures "$1")
EOF
}

drop_pictures() {  # <folder>
  local file
  for file in "$1"/*; do
    [ ! -f "$file" ] || command rm -f -- "$file"
  done
  rmdir -- "$1" 2>/dev/null || true
}

# The ids on the same work as the given tasks, as a JSON array.
work_family() {  # <rows-json> <task>...
  local rows=$1 task text found all=''
  shift
  for task in "$@"; do
    [ -n "$task" ] || continue
    text=$(printf '%s' "$rows" | jq -r --arg t "$task" \
      '[.[] | select(.id == $t) | .title, .reason, .body | select(. != null)] | join("\n")') || return 1
    found=$(fm_calls_family "$rows" "$task" "$text") || return 1
    all="$all$(printf '%s' "$found" | jq -r '.[]')"$'\n'
  done
  printf '%s' "$all" | jq -R -s -c 'split("\n") | map(select(. != "")) | unique'
}

# The record of the open under way, from the variables cmd_open holds.
assemble_record() {
  jq -n -c --arg schema "$FM_ASK_SCHEMA" --arg id "$id" --arg at "$now" \
    --argjson home "$home_json" --argjson writer "$writer" --arg title "$title" --arg kind "$kind" \
    --argjson cards "$cards" --argjson revises "$revises" --argjson expires "$expires_at" \
    --argjson origin "$origin" --argjson card "${CARD:-null}" \
    '{schema: $schema, id: $id, created_at: $at, home: $home, writer: $writer, title: $title,
      kind: $kind, cards: $cards, revises: $revises, expires_at: $expires}
     + (if $card != null then {card: $card} else {} end)
     + (if ($origin | length) > 0 then {origin: $origin} else {} end)'
}

# Refuse a record past its limit, leaving no copied picture behind.
record_fits() {  # <record> <limit> <card|""> [<folder>]
  [ "$(printf '%s\n' "$1" | wc -c | tr -d ' ')" -gt "$2" ] || return 0
  [ -z "${4:-}" ] || drop_pictures "$4"
  [ -n "$3" ] || die "the record is larger than 16 KB"
  die_card "the record is larger than 32 KB; its largest parts are $(printf '%s' "$1" \
    | jq -r --arg mode largest -f "$JQ_PROG")."
}

cmd_open() {
  local title='' kind=decision expires='' origin_task='' origin_report=''
  local gate_specs='' also_specs='' go_specs='' revise_specs='' card_file='' checked=0 spec key task
  local dry_run=0 again='[]'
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
      --dry-run) dry_run=1 ;;
      --again)
        [ "$#" -ge 2 ] || usage
        split_spec --again "$2"
        again=$(printf '%s' "$again" | jq -c --arg k "$SPEC_KEY" --arg r "$SPEC_VALUE" '. + [{key: $k, reason: $r}]') \
          || die "could not read --again"
        shift
        ;;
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
    [ "$dry_run" = 1 ] || require_writer "open a record"
    role=worker
    captain_driven=true
  fi

  # 2. Cards, keys and gates.
  local input cards parsed err
  input=$(cat)
  # A dry run writes nothing, so it waits for no one.
  [ "$dry_run" = 1 ] || hold_write_lock
  parsed=$(printf '%s' "$input" | jq -R -s -c --arg mode cards -f "$JQ_PROG") || die "could not read the cards"
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die "$err"
  cards=$(printf '%s' "$parsed" | jq -c '.cards')

  local now card rows='' gates='{}' identity row mode typed computed form=''
  now=$(fm_ask_now)
  card=$(build_card "$card_file" "$checked" "$now") || exit 1
  if [ -n "$card" ]; then
    form=$(printf '%s' "$card" | jq -r '.form')
    parsed=$(printf '%s' "$cards" | jq -c --arg mode fixed --arg form "$form" -f "$JQ_PROG") \
      || die "could not read the cards"
    err=$(printf '%s' "$parsed" | jq -r '.error // empty')
    [ -z "$err" ] || die_card "$err."
    cards=$(printf '%s' "$parsed" | jq -c '.cards')
    case "$form" in
      settled|words|live|you)
        [ -z "$go_specs" ] || die_card "--go is not used on a $form card: the choices of this kind are fixed."
        ;;
    esac
  else
    [ "$dry_run" = 0 ] && [ "$again" = '[]' ] \
      || die_card "--dry-run and --again need a card: say its form too."
  fi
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
  # On something only the owner can do, `done` starts the work it gates.
  if [ "$form" = you ]; then
    cards=$(printf '%s' "$cards" | jq -c 'map(
      if .gate != null and (.gate.mode == "release" or any(.gate.also[]?; .mode == "release"))
      then .options |= map(if .value == "done" then . + {go: true} else . end) else . end)')
  fi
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
  if [ -n "$card" ]; then
    local checked_flag=false
    [ "$checked" = 0 ] || checked_flag=true
    parsed=$(jq -n -c --argjson card "$card" --argjson cards "$cards" '{card: $card, cards: $cards}' \
      | jq -c --arg mode check --argjson checked "$checked_flag" -f "$JQ_PROG") || die "could not check the card"
    [ -n "$parsed" ] || die "could not check the card"
    err=$(printf '%s' "$parsed" | jq -r '.error // empty')
    [ -z "$err" ] || die_card "$err."
    printf '%s' "$parsed" | jq -r '.warnings[] | "fm-captain-ask: warning: \(.)"' >&2
  fi
  local work
  work=$(printf '%s' "$cards" | jq -c '
    [.[] | select(.gate != null)] | group_by(.gate.task)
    | map({keys: map(.key), task: .[0].gate.task,
           work: any(.[]; .gate.mode == "release" or any(.gate.also[]?; .mode == "release")),
           computed: any(.[]; .gate.computed == true or any(.gate.also[]?; .mode == "release")),
           go: [.[] | select(any(.options[]; .go == true)) | .key]})')
  if [ -n "$card" ]; then
    err=$(printf '%s' "$work" | jq -r --argjson cards "$cards" --arg form "$form" '
      . as $sets
      | [($sets[] | select(.work and (.go | length) == 0 and $form != "live")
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
    # What the captain answered before on this work: the answers the card names are
    # filled in, and an answered question is not asked again without a reason.
    local tasks family answers since epoch_now result
    tasks=$(printf '%s' "$gates" | jq -r '[.[] | .task, (.also[]?.task)] | unique | .[]')
    family='[]'
    if [ -n "$tasks$origin_task${FM_TASK_ID:-}" ]; then
      [ -n "$rows" ] || rows=$(ask_rows) || die "could not read the backlog"
      # shellcheck disable=SC2086 # one task slug per word
      family=$(work_family "$rows" $tasks "$origin_task" "${FM_TASK_ID:-}") || die "could not read the backlog"
    fi
    answers=$(printf '%s' "$existing" | jq -c --arg mode answers --argjson family "$family" -f "$JQ_PROG") \
      || die "could not read the earlier answers"
    epoch_now=$(fm_ask_iso_epoch "$now") || die "cannot read the current time"
    since=$(fm_ask_epoch_iso $((epoch_now - 30 * 86400))) || die "cannot read the current time"
    result=$(jq -n -c --slurpfile views <(printf '%s' "$existing") --slurpfile answers <(printf '%s' "$answers") \
        --argjson card "$card" --argjson cards "$cards" \
        '{views: $views[0], answers: $answers[0], card: $card, cards: $cards}' \
      | jq -c --arg mode earlier --arg since "$since" --argjson again "$again" -f "$JQ_PROG") \
      || die "could not read the earlier answers"
    err=$(printf '%s' "$result" | jq -r '.error // empty')
    [ -z "$err" ] || die_card "$err."
    card=$(printf '%s' "$card" | jq -c --argjson r "$result" \
      'if ($r.earlier | length) > 0 then .earlier = $r.earlier else . end')
    printf '%s' "$result" | jq -r '
      (.unused[] | "fm-captain-ask: warning: --again \(.) changes nothing: no earlier answer stops that question"),
      (.others[] | "fm-captain-ask: also answered on this work: \(.)")' >&2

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
    card=$(printf '%s' "$existing" | jq -c --arg mode talk-carry --argjson card "$card" --argjson rev "$revises" \
      -f "$JQ_PROG") || die "could not carry the talk over"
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
      | if ($covers | length) > 0 then .covers = $covers else . end') || die "could not check the card"
  fi

  [ -z "$card" ] || check_pictures "$card"

  # 5. Expiry, assemble, size. A dry run stops after the size check.
  [ "$dry_run" = 1 ] || [ "$form" != words ] || die_card "a words card needs the steps of a message, F12."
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
    --arg r "${role:-leader}" --argjson d "${captain_driven:-false}" \
    '{session_id: $s, harness: $h, role: $r, captain_driven: $d}
     + (if $p == "" then {} else {pane: $p} end) + (if $t == "" then {} else {task_id: $t} end)')
  origin=$(jq -n -c --arg t "$origin_task" --arg r "$origin_report" \
    '(if $t == "" then {} else {task: $t} end) + (if $r == "" then {} else {report: $r} end)')

  local attempt=0 hex file created=0 folder='' pictures='' limit=16384
  [ -z "$card" ] || { limit=32768; pictures=$(card_pictures "$card"); }
  CARD=$card
  if [ "$dry_run" = 1 ]; then
    # Sized as `open` would write it, with the pictures at their copied paths.
    id="ask-$(printf '%s' "$now" | tr -d ':-')-0000"
    [ -z "$pictures" ] || keep_pictures "$card" "$ASK_DIR/$id.files" plan || die "could not read the pictures of the card"
    record=$(assemble_record) || die "could not build the record"
    record_fits "$record" "$limit" "$card"
    jq -n -c --arg title "$title" --argjson cards "$cards" --argjson card "$card" \
      '{title: $title, cards: $cards, card: $card}' \
      | jq -r --arg mode render -f "$JQ_PROG" || die "could not draw the card"
    [ "$form" != words ] \
      || printf 'fm-captain-ask: a words card cannot be opened yet: it needs the steps of a message, F12\n' >&2
    return 0
  fi
  umask 077
  mkdir -p "$ASK_DIR" || die "cannot create $ASK_DIR"
  chmod 0700 "$ASK_DIR" 2>/dev/null || true
  while [ "$attempt" -lt 8 ]; do
    attempt=$((attempt + 1))
    hex=$(printf '%02x%02x' $((RANDOM % 256)) $((RANDOM % 256)))
    id="ask-$(printf '%s' "$now" | tr -d ':-')-$hex"
    if [ -n "$pictures" ]; then
      [ ! -e "$(record_file "$id")" ] || continue
      folder="$ASK_DIR/$id.files"
      mkdir "$folder" 2>/dev/null || continue
      keep_pictures "$card" "$folder" || { drop_pictures "$folder"; die "could not keep the pictures of the card"; }
    fi
    record=$(assemble_record) || { [ -z "$folder" ] || drop_pictures "$folder"; die "could not build the record"; }
    record_fits "$record" "$limit" "$card" "$folder"
    file=$(record_file "$id")
    if ( set -o noclobber; printf '%s\n' "$record" > "$file" ) 2>/dev/null; then
      created=1
      break
    fi
    [ -z "$folder" ] || drop_pictures "$folder"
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

# Close what the answers on each gate task named now allow: a gate with every
# question answered and none left for the leader is closed, and any other says
# why it stays. Appends to CLOSED and sets STATUS as close_gate does.
CLOSE_ROWS=''
close_gates() {  # <id> <record-view> <choices-only true|false> <task>...
  local id=$1 view=$2 choices_only=$3 task gate why
  shift 3
  for task in "$@"; do
    [ -n "$CLOSE_ROWS" ] || CLOSE_ROWS=$(ask_rows) \
      || die "recorded the answers but could not read the backlog; run the same command again"
    gate=$(gate_view "$view" "$task" "$CLOSE_ROWS" "$choices_only") || die "could not read gate $task of $id"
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
}

answered_line() {  # <id> <closed-tasks>
  local view sha
  view=$(derived_record "$1")
  sha=$(fm_ask_sha12 "$(record_file "$1")" 2>/dev/null || printf '%s' -)
  printf '%s' "$view" | jq -r --arg closed "${2:--}" --arg sha "$sha" '
    def keys_or_dash: if length == 0 then "-" else join(",") end;
    "ASK_ANSWERED v1 \(.id) state=\(.state) answered=\(.answered | keys_or_dash) open=\(.open | keys_or_dash) closed=\($closed) sha=\($sha)"'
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
  hold_write_lock
  derived=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  matches=$(printf '%s' "$derived" | jq -c --argjson p "$pairs" --arg only "$only" '
    [.[] | select($only == "" or .id == $only)] as $recs
    | $p.pairs | map(. as $pair
      | [$recs[] | . as $r | $r.cards[]? | select(.key == $pair.key and .matchable) | . + {ask: $r.id}] as $hit
      | ($pair.value | sub("[.!]+$"; "") | ascii_downcase) as $low
      | $pair + {hits: [$hit[].ask]}
      + (if ($hit | length) == 1 and $hit[0].spelled == true
         then {value: ([$hit[0].options[].value | select(ascii_downcase == $low)] | .[0] // $pair.value)}
         else {} end))')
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

  local final_lines='' view tasks
  for id in $touched; do
    view=$(derived_record "$id")
    [ -n "$view" ] || die "record $id disappeared"
    local CLOSED=''
    # Gates of the cards this reply touched, once each, in card order.
    tasks=$(printf '%s' "$view" | jq -r --argjson m "$matches" --arg id "$id" '
      [.cards[] | select(.gate != null and (.key as $k | $m | any(.key == $k and (.hits | index($id) != null)))) | .gate.task]
      | unique | .[]')
    # shellcheck disable=SC2086 # one task slug per word
    close_gates "$id" "$view" "$choices_only" $tasks
    final_lines="${final_lines}$(answered_line "$id" "$CLOSED")"$'\n'
  done
  [ -z "$final_lines" ] || printf '%s' "$final_lines"
  exit "$STATUS"
}

# --- chat, say, waiting ------------------------------------------------------
# Run a script against the home the records belong to, naming that home.
run_in_home() {  # <script> <args...>
  if [ "$ASK_HOME" = "$FM_ASK_HOME" ]; then
    FM_HOME="$FM_HOME" "$@"
  else
    env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$ASK_HOME" "$@"
  fi
}

events_file() { printf '%s/%s.events' "$ASK_DIR" "$1"; }

# The talk a card belongs to: sets TALK_ROOT, TALK_NEWEST (the card's newest
# version), TALK_SAY (the id a command must name to write into that talk) and
# TALK_IDS (every version that keeps this talk). Returns 1 when this home has no
# such card.
talk_of() {  # <derived-records> <id>
  local talk
  talk=$(printf '%s' "$1" | jq -c --arg mode talk --arg id "$2" -f "$JQ_PROG") || die "could not read the records"
  TALK_ROOT=$(printf '%s' "$talk" | jq -r '.root // empty')
  TALK_NEWEST=$(printf '%s' "$talk" | jq -r '.newest // empty')
  TALK_SAY=$(printf '%s' "$talk" | jq -r '.say // empty')
  TALK_IDS=$(printf '%s' "$talk" | jq -r '.ids[]?')
  [ -n "$TALK_ROOT" ]
}

# One record of <derived-records>, with its gated calls looked up in the backlog.
resolved_view() {  # <derived-records> <id>
  local view tasks gates
  view=$(printf '%s' "$1" | jq -c --arg id "$2" '.[] | select(.id == $id)')
  tasks=$(printf '%s' "$view" | jq -r '[.cards[] | .gate | select(. != null) | .task] | unique | .[]')
  if [ -n "$tasks" ]; then
    # shellcheck disable=SC2086 # one task slug per word
    gates=$(fm_ask_resolve_gates "$ASK_HOME" $tasks)
    view=$(derived_record "$2" "$gates")
  fi
  printf '%s' "$view"
}

talk_line() {  # <root> <seq>
  fm_ask_chat_lines "$(events_file "$1")" | jq -c --argjson n "$2" 'select(.event == "chat" and .seq == $n)' | head -n 1
}

# Where message <seq> was handed to a reader that was woken for it, or nothing.
talk_sent_to() {  # <root> <seq>
  fm_ask_chat_lines "$(events_file "$1")" \
    | jq -r -s --argjson n "$2" '[.[] | select(.event == "chat_sent" and .seq == $n and .woken != false) | .to] | last // empty'
}

# An answer's line in a talk. The text goes by stdin, not as an argument.
append_say() {  # <root> <who> <re> <text>
  local message
  message=$(printf '%s' "$4" | jq -R -s -c --arg w "$2" --argjson n "$3" '{who: $w, re: $n, text: .}') || return 1
  fm_ask_chat_append "$ASK_STATE" "$1" "$message"
}

# The worker's inbox record that already carries message <seq> of this talk
# (TALK_IDS), read or not. Only the first line of a body counts: the captain's
# own lines in a note start with "> " and never stand there.
noted_in() {  # <task> <seq>
  local file first tid
  for file in "$ASK_STATE/$1.inbox"/*.msg "$ASK_STATE/$1.inbox"/handled/*.msg; do
    [ -f "$file" ] || continue
    first=$(sed -n '/^--$/{n;p;q;}' "$file")
    case "$first" in 'Chat on your card "'*) ;; *) continue ;; esac
    for tid in $TALK_IDS; do
      case "$first" in *"($tid), message $2.") printf '%s' "$file"; return 0 ;; esac
    done
  done
}

# Hand one message of the captain to the card's author: the task inbox of a
# worker that still runs, else the leader's notes. Nothing is typed anywhere.
# Sets SENT_STATE (saved or not_delivered) and SENT_TO; returns 3 when nobody
# was woken for it.
deliver_chat() {  # <newest-view> <root> <say-id> <line>
  local view=$1 root=$2 say=$3 line=$4 seq note task out path='' rc=0 woken=true record
  seq=$(printf '%s' "$line" | jq -r '.seq')
  SENT_STATE=saved
  SENT_TO=$(talk_sent_to "$root" "$seq")
  [ -z "$SENT_TO" ] || return 0
  note=$(printf '%s\n%s\n' "$view" "$line" | jq -r -s --arg mode chat-note --arg say "$say" \
    --arg ask "$(printf '%q' "$SCRIPT_DIR/fm-captain-ask.sh")" -f "$JQ_PROG") || die "could not write the note"
  task=$(printf '%s' "$view" | jq -r 'if .writer.role == "worker" then .writer.task_id // "" else "" end')
  case "$task" in *[!A-Za-z0-9._-]*) task='' ;; esac
  if [ -n "$task" ] && [ -f "$ASK_STATE/$task.meta" ]; then
    # --once matches the whole text, which follows the card: a new version has
    # another title and id. A note already in the inbox is found by its first
    # line, which names one version of this talk and the message.
    path=$(noted_in "$task" "$seq")
    if [ -z "$path" ]; then
      out=$(printf '%s' "$note" | run_in_home "$SCRIPT_DIR/fm-send.sh" "$task" --once --json 2>/dev/null) \
        && path=$(printf '%s\n' "$out" | jq -R -r 'fromjson? | .recorded // empty' | tail -n 1)
    fi
    [ -z "$path" ] || SENT_TO=worker
  fi
  if [ -z "$SENT_TO" ]; then
    out=$(printf '%s' "$note" | run_in_home "$SCRIPT_DIR/fm-inbox.sh" note \
      --request-id "card-chat-$root-$seq" --json - 2>/dev/null) || rc=$?
    path=$(printf '%s\n' "$out" | jq -R -r 'fromjson? | select(.saved == true) | .path' | tail -n 1)
    [ -z "$path" ] || SENT_TO=leader
    [ "$rc" = 0 ] || woken=false
  fi
  if [ -z "$SENT_TO" ]; then
    # The same message handed over at the same moment may have got there.
    SENT_TO=$(talk_sent_to "$root" "$seq")
    [ -z "$SENT_TO" ] || return 0
    SENT_STATE=not_delivered
    return 3
  fi
  # A line with `woken: false` is handed over again by the next try.
  if ! record=$(jq -n -c --arg at "$(fm_ask_now)" --argjson seq "$seq" --arg to "$SENT_TO" \
      --arg note "${path#"$ASK_STATE"/}" --argjson woken "$woken" \
      '{event: "chat_sent", at: $at, seq: $seq, to: $to, note: $note} + (if $woken then {} else {woken: false} end)') \
      || ! fm_ask_chat_sent "$ASK_STATE" "$root" "$record"; then
    die "handed over, but could not record it on $root"
  fi
  [ "$woken" = true ] || return 3
}

CHAT_JSON=0
chat_refused() {  # <code> [<why>]
  [ -z "${2:-}" ] || printf 'fm-captain-ask: %s\n' "$2" >&2
  if [ "$CHAT_JSON" = 1 ]; then
    printf '{"refused":"%s"}\n' "$1"
  else
    printf 'CHAT_REFUSED v1 %s\n' "$1"
  fi
  exit 1
}

# Whether a question of a card still takes an answer or waits for the leader.
card_live() {  # <derived-records> <id>
  [ "$(resolved_view "$1" "$2" | jq 'any(.cards[]; .matchable)')" = true ]
}

cmd_chat() {
  local id=${1:-} request=''
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --request) [ "$#" -ge 2 ] || usage; request=$2; shift ;;
      --json) CHAT_JSON=1 ;;
      *) usage ;;
    esac
    shift
  done
  # A guard against a mistake, not against an attacker: these lines are kept as
  # the captain's own words.
  [ "$ASK_WORKER" = 0 ] && [ -z "${FM_SESSION_ID:-}${CLAUDE_CODE_SESSION_ID:-}" ] \
    || die "chat records the captain's own words and is refused inside an agent's session; an agent answers with say"
  case "$request" in ''|*[!A-Za-z0-9._-]*) usage ;; esac
  [ "${#request}" -le 64 ] || die "--request must be 1 to 64 characters"

  local input message why views root newest say line seq='' view rc=0
  input=$(cat)
  printf '%s' "$input" | jq -e -s 'length == 1 and (.[0] | type) == "object"' >/dev/null 2>&1 \
    || chat_refused bad_text "the message must be a JSON object {text, on}"
  message=$(printf '%s' "$input" | jq -c --arg mode chat-input -f "$JQ_PROG" 2>/dev/null) \
    || chat_refused bad_text "the message must be a JSON object {text, on}"
  why=$(printf '%s' "$message" | jq -r '.error // empty')
  [ -z "$why" ] || chat_refused bad_text "$why"
  fm_ask_id_valid "$id" || chat_refused gone
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  talk_of "$views" "$id" || chat_refused gone
  root=$TALK_ROOT
  newest=$TALK_NEWEST
  say=$TALK_SAY
  view=$(printf '%s' "$views" | jq -c --arg id "$newest" '.[] | select(.id == $id)')
  [ -n "$view" ] || chat_refused gone
  seq=$(fm_ask_chat_lines "$(events_file "$root")" \
    | jq -r -s --arg r "$request" '[.[] | select(.event == "chat" and .request == $r) | .seq] | first // empty')
  if [ -z "$seq" ]; then
    if [ "$(printf '%s' "$message" | jq '.text == "" and all(.on[]; .where == "guide")')" != true ]; then
      card_live "$views" "$newest" || { [ "$id" != "$newest" ] && card_live "$views" "$id"; } \
        || chat_refused closed
    fi
    # `card` is the version the captain wrote on: words settle only that one.
    message=$(printf '%s' "$message" | jq -c --arg r "$request" --arg card "$id" \
      '{who: "owner", text, on, request: $r, card: $card}')
    seq=$(fm_ask_chat_append "$ASK_STATE" "$root" "$message") || rc=$?
    case "$rc" in
      0) ;;
      4) chat_refused full ;;
      *) die "could not record the message on $root" ;;
    esac
  fi
  line=$(talk_line "$root" "$seq")
  rc=0
  deliver_chat "$view" "$root" "$say" "$line" || rc=$?
  if [ "$CHAT_JSON" = 1 ]; then
    jq -n -c --argjson seq "$seq" --arg state "$SENT_STATE" --arg to "$SENT_TO" \
      '{seq: $seq, state: $state, to: (if $to == "" then null else $to end)}'
  else
    printf 'CHAT v1 %s seq=%s state=%s to=%s\n' "$root" "$seq" "$SENT_STATE" "${SENT_TO:--}"
  fi
  exit "$rc"
}

# The answer of words to a plain question: recorded as the captain's own, then
# closed by the rules of a surface where the captain picks. Each write is made
# only when it is not there yet, so the same command finishes a run cut short.
say_settles() {  # <id> <newest> <root> <views> <key> <value> <line> <who> <text>
  local id=$1 newest=$2 root=$3 views=$4 key=$5 value=$6 line=$7 who=$8 text=$9
  local n view why repeat input seq understood current task rc=0
  n=$(printf '%s' "$line" | jq -r '.seq')
  [ "$id" = "$newest" ] || die "--settles works on the newest version of the card: $newest"
  repeat=$(jq -R -r --arg k "$key" --arg v "$value" --argjson n "$n" \
    'fromjson? | select(.event == "card_answered" and .key == $k and .value == $v and .by == "words" and .re == $n) | .at' \
    "$(events_file "$id")" 2>/dev/null)
  if [ -z "$repeat" ]; then
    [ "$(printf '%s' "$line" | jq -r '.card // empty')" = "$id" ] \
      || die "--settles: message $n was written on another version of the card"
    view=$(resolved_view "$views" "$id")
    why=$(printf '%s' "$view" | jq -r --arg mode settle --arg key "$key" --arg value "$value" -f "$JQ_PROG") \
      || die "could not check the card"
    [ -z "$why" ] || die "--settles $key=$value: $why"
  fi
  input=$({ printf '%s\n' "$line"; printf '%s' "$text" | jq -R -s -c .; } | jq -s -c \
    '{words: (.[0] | if (.text // "") != "" then .text else [.on[]? | .text] | join("\n") end), answer: .[1]}') \
    || die "could not read the message"
  why=$(printf '%s' "$input" | fm_ask_settle_write "$ASK_STATE" "$root" "$id" "$n" "$key" "$value") || rc=$?
  case "$rc" in
    0) ;;
    3) die "--settles: $why" ;;
    *) die "could not record $key on $id" ;;
  esac
  # The choice is recorded: from here a repeat, or an answer that got there
  # first, only finishes the rest.
  seq=$(append_say "$root" "$who" "$n" "$text") || rc=$?
  case "$rc" in
    0) ;;
    3)
      printf 'fm-captain-ask: message %s already had an answer; the choice is recorded\n' "$n" >&2
      seq=$(fm_ask_chat_lines "$(events_file "$root")" | jq -r --argjson n "$n" \
        'select(.event == "chat" and .who != "owner" and .who != "code" and (.re // 0) >= $n) | .seq' | head -n 1)
      ;;
    *) die "could not record the answer on $root" ;;
  esac
  understood="Understood as $key = $value"
  if [ -z "$(fm_ask_chat_lines "$(events_file "$root")" | jq -r --arg t "$understood" --argjson n "$n" \
      'select(.event == "chat" and .who == "code" and .kind == "understood" and .text == $t and .seq > $n) | .seq')" ]; then
    fm_ask_chat_append "$ASK_STATE" "$root" \
      "$(jq -n -c --arg t "$understood" '{who: "code", kind: "understood", text: $t}')" >/dev/null \
      || die "could not record what was understood on $root"
  fi
  view=$(derived_record "$id")
  current=$(printf '%s' "$view" | jq -r --arg k "$key" '.cards[] | select(.key == $k) | .value')
  printf 'SAY v1 %s seq=%s re=%s\ncard %s=%s\n' "$root" "$seq" "$n" "$key" "$current"
  task=$(printf '%s' "$view" | jq -r --arg k "$key" '.cards[] | select(.key == $k) | .gate.task')
  local STATUS=0 CLOSED=''
  close_gates "$id" "$view" true "$task"
  answered_line "$id" "$CLOSED"
  exit "$STATUS"
}

cmd_say() {
  local id=${1:-} re='' settles='' dash=0
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --re) [ "$#" -ge 2 ] || usage; re=$2; shift ;;
      --settles) [ "$#" -ge 2 ] || usage; settles=$2; shift ;;
      -) dash=1 ;;
      *) usage ;;
    esac
    shift
  done
  [ "$dash" = 1 ] || usage
  require_id "$id"
  case "$re" in ''|*[!0-9]*|0*) die "--re must be the number of the captain's message" ;; esac
  local input text views root newest line who rc=0 seq
  input=$(cat)
  text=$(printf '%s' "$input" | jq -R -s -r \
    'gsub("\r\n?"; "\n") | split("\n") | map(gsub("[\u0001-\u001f\u007f-\u009f]"; " ")) | join("\n")
     | gsub("^[[:space:]]+|[[:space:]]+$"; "")') || die "could not read the answer"
  [ -n "$text" ] || die "the answer is empty; pass it on stdin"
  [ "$(printf '%s' "$text" | jq -R -s 'length')" -le 1200 ] || die "the answer is longer than 1200 characters; say it in one to three sentences"
  [ -z "$settles" ] || hold_write_lock
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  talk_of "$views" "$id" || die "no record $id in this home"
  root=$TALK_ROOT
  newest=$TALK_NEWEST
  line=$(talk_line "$root" "$re")
  [ -n "$line" ] && [ "$(printf '%s' "$line" | jq -r '.who')" = owner ] \
    || die "message $re is no message of the captain on this card"
  who=leader
  if [ "$ASK_WORKER" = 1 ]; then
    who=worker
    # Its own card: the newest version, or the one the captain wrote on.
    printf '%s' "$views" | jq -e --arg me "$FM_TASK_ID" --arg a "$newest" \
      --arg b "$(printf '%s' "$line" | jq -r '.card // empty')" \
      'any(.[]; (.id == $a or .id == $b) and .writer.task_id == $me)' >/dev/null \
      || die "a worker answers only the cards it wrote"
  fi
  if [ -n "$settles" ]; then
    split_spec --settles "$settles"
    say_settles "$id" "$newest" "$root" "$views" "$SPEC_KEY" "$SPEC_VALUE" "$line" "$who" "$text"
  fi
  seq=$(append_say "$root" "$who" "$re" "$text") || rc=$?
  case "$rc" in
    0) ;;
    3) die "message $re was already answered at $seq" ;;
    *) die "could not record the answer on $root" ;;
  esac
  printf 'SAY v1 %s seq=%s re=%s\n' "$root" "$seq" "$re"
}

# The messages of the captain that no line answers, as rows. The talks are read
# in one pass, so a long history of answered questions costs nothing more.
waiting_rows() {  # <derived-records> <now-epoch>
  local views=$1 epoch=$2 root talks
  set --
  for root in $(printf '%s' "$views" | jq -r '.[] | select(.has_chat) | .id'); do
    set -- "$@" "$(events_file "$root")"
  done
  [ "$#" -gt 0 ] || { printf '[]'; return 0; }
  talks=$(printf '%s\0' "$@" | LC_ALL=C xargs -0 awk "$FM_ASK_EVENT_LINES" \
    | jq -R -c 'index("\t") as $at | .[0:$at] as $f | (.[$at + 1:] | fromjson? // empty)
        | select(type == "object" and (.event == "chat" or .event == "chat_sent"))
        | . + {root: ($f | rtrimstr(".events"))}' \
    | jq -s -c --arg mode talk-waiting --argjson now "$epoch" -f "$JQ_PROG") || return 1
  printf '%s\n%s\n' "$views" "$talks" | jq -s -c --arg mode waiting-rows -f "$JQ_PROG"
}

cmd_waiting() {
  local json=0 peek=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --peek) peek=1 ;;
      *) usage ;;
    esac
    shift
  done
  leader_only waiting
  local views epoch rows pair root seq view line worker gone=''
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  epoch=$(fm_ask_iso_epoch "$(fm_ask_now)") || die "cannot read the current time"
  rows=$(waiting_rows "$views" "$epoch") || die "could not read the talks"
  # A message no reader was woken for is handed over now.
  if [ "$peek" = 0 ]; then
    for pair in $(printf '%s' "$rows" | jq -r '.[] | select(.woken == false) | "\(.root):\(.seq)"'); do
      root=${pair%:*}
      seq=${pair##*:}
      talk_of "$views" "$root" || continue
      view=$(printf '%s' "$views" | jq -c --arg id "$TALK_NEWEST" '.[] | select(.id == $id)')
      line=$(talk_line "$root" "$seq")
      deliver_chat "$view" "$root" "$TALK_SAY" "$line" || true
    done
    rows=$(waiting_rows "$views" "$epoch") || die "could not read the talks"
  fi
  for worker in $(printf '%s' "$rows" | jq -r '[.[] | .worker | select(. != null)] | unique | .[]'); do
    case "$worker" in *[!A-Za-z0-9._-]*) continue ;; esac
    [ -f "$ASK_STATE/$worker.meta" ] || gone="$gone$worker"$'\n'
  done
  rows=$(printf '%s' "$rows" | jq -c --arg gone "$gone" '($gone | split("\n")) as $g
    | map(.worker as $w | .gone = ($w != null and ($g | index($w)) != null) | del(.woken))')
  if [ "$json" = 1 ]; then
    printf '%s\n' "$rows"
  elif [ "$(printf '%s' "$rows" | jq 'length')" -eq 0 ]; then
    printf 'fm-captain-ask: no message of the captain waits\n' >&2
  else
    printf '%s' "$rows" | jq -r '.[] | "\(.card)\tmessage \(.seq)\t\(.minutes) min\t"
      + (if .gone then "worker gone: answer it yourself" elif .to == "worker" then "worker \(.worker)"
         elif .to == null then "not handed over" else "leader" end) + "\t\(.text)"'
  fi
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
  hold_write_lock
  local id=$ARG_ID rows gate work STATUS=0 CLOSED=''
  gate_of "$id" "$ARG_TASK"
  rows=$(ask_rows) || die "could not read the backlog"
  gate=$(gate_view "$GATE_VIEW" "$GATE_TASK" "$rows" false) || die "could not read gate $GATE_TASK of $id"
  ! printf '%s' "$GATE_VIEW" | jq -e --arg t "$GATE_TASK" \
    '.card.form == "you" and any(.cards[]; .gate != null and .gate.task == $t and .value == "I am stuck")' >/dev/null \
    || die "the captain is stuck on gate $GATE_TASK: help, then open the next version of the card"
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
  hold_write_lock
  local id=$ARG_ID rows gate task closed prior new row stored state title repo reason STATUS=0 done_any=0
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
  hold_write_lock
  local view
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  [ "$(printf '%s' "$view" | jq -r '.state')" != withdrawn ] || die "$id is already withdrawn"
  fm_ask_event "$ASK_STATE" "$id" withdrawn reason "$reason" \
    || die "could not record the withdrawal"
  printf 'fm-captain-ask: withdrew %s\n' "$id"
}

# --- guide, template, before --------------------------------------------------
cmd_guide() {
  [ "$#" -eq 0 ] || usage
  local file="$SCRIPT_DIR/../.agents/skills/card-guide/SKILL.md"
  [ -f "$file" ] || die "the card guide is missing: $file"
  awk 'NR == 1 && $0 == "---" { front = 1; next } front { if ($0 == "---") front = 0; next }
       !started && $0 == "" { next } { started = 1; print }' "$file"
}

cmd_template() {
  [ "$#" -eq 1 ] || usage
  case "$1" in
    decision|compare|work|settled|words|live|you) ;;
    *) die "template takes decision, compare, work, settled, words, live or you" ;;
  esac
  jq -r -n --arg mode template --arg form "$1" -f "$JQ_PROG"
}

# The captain's earlier answers on the work of one task, then the calls on it that
# were answered without a card.
cmd_before() {
  local task=${1:-} json=0 rows family views answers id words plain='[]'
  [ -n "$task" ] || usage
  case "${2:-}" in
    '') [ "$#" -eq 1 ] || usage ;;
    --json) [ "$#" -eq 2 ] || usage; json=1 ;;
    *) usage ;;
  esac
  require_task_slug "$task" before
  rows=$(ask_rows) || die "could not read the backlog"
  family=$(work_family "$rows" "$task") || die "could not read the backlog"
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  answers=$(printf '%s' "$views" | jq -c --arg mode answers --argjson family "$family" -f "$JQ_PROG") \
    || die "could not read the earlier answers"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    words=$(hold_in_home resolution "$id" </dev/null 2>/dev/null) || continue
    words=$(printf '%s\n' "$words" | sed '/^Resolution recorded by fm-captain-hold\./,$d' \
      | jq -R -s -r 'gsub("\\s+"; " ") | sub(" $"; "") | if length > 200 then .[0:200] + "..." else . end')
    plain=$(printf '%s' "$plain" | jq -c --arg t "$id" --arg w "$words" '. + [{task: $t, words: $w}]')
    [ "$(printf '%s' "$plain" | jq 'length')" -lt 5 ] || break
  done <<EOF
$(printf '%s' "$rows" | jq -r --argjson family "$family" --slurpfile views <(printf '%s' "$views") '
    ([$views[0][] | .cards[]? | select(.value != null and .value != "later")
      | .gate | select(. != null) | .task, (.also[]?.task)]) as $carded
    | .[] | select(.captain | not) | .id as $id
    | select(any($family[]; . == $id) and (any($carded[]; . == $id) | not)
             and (.cut or ((.body // "") | contains("Resolution recorded by fm-captain-hold."))))
    | $id')
EOF
  if [ "$json" = 1 ]; then
    printf '%s' "$answers" | jq -c --argjson plain "$plain" '{answers: .[0:10], resolutions: $plain}'
  else
    printf '%s' "$answers" | jq -r --arg mode before -f "$JQ_PROG"
    printf '%s' "$plain" | jq -r '.[] | "no card \(.task): \(.words)"'
    [ "$(printf '%s' "$answers" | jq 'length')$(printf '%s' "$plain" | jq 'length')" != 00 ] \
      || printf 'fm-captain-ask: nothing answered yet on the work of %s\n' "$task" >&2
  fi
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
      --card) fmt=card ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  case "$fmt" in
    json) printf '%s\n' "$view" ;;
    card)
      [ "$(printf '%s' "$view" | jq '.card != null')" = true ] || die "$id has no card"
      printf '%s' "$view" | jq -r --arg mode render -f "$JQ_PROG" 2>/dev/null \
        || die "$id holds card fields in another shape; read it with --json"
      ;;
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
  chat) cmd_chat "$@" ;;
  say) cmd_say "$@" ;;
  waiting) cmd_waiting "$@" ;;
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
  guide) cmd_guide "$@" ;;
  template) cmd_template "$@" ;;
  before) cmd_before "$@" ;;
  *) usage ;;
esac
