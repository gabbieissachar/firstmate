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
#   fm-captain-ask.sh revise <ask-id> [--re <seq> --say <text>] [--title <text>]
#       [--card-file <changes.json>] [-]  (replaced card lines on stdin with -)
#   fm-captain-ask.sh answered [<ask-id>] [--choices-only [--words-file <path>]]
#       (the captain's reply on stdin)
#   fm-captain-ask.sh close <ask-id> --gate <task-id> [--go|--no-start]
#   fm-captain-ask.sh take-text <ask-id> [--not-sent <where you looked>]
#   fm-captain-ask.sh drafted <ask-id> --link <https address>
#   fm-captain-ask.sh sent <ask-id> [--link <https address>]
#   fm-captain-ask.sh bring-back <ask-id> --gate <task-id>
#   fm-captain-ask.sh bring-back <ask-id> --key <KEY> --card [--json]
#   fm-captain-ask.sh missing [--json] [--new] [--task <task-id>]
#   fm-captain-ask.sh skip <task-id> (--reason <text> | --off)
#   fm-captain-ask.sh free-keys <n>
#   fm-captain-ask.sh withdraw <ask-id> --reason <text>
#   fm-captain-ask.sh chat <ask-id> --request <id> [--json]  (the message as JSON on stdin)
#   fm-captain-ask.sh say <ask-id> --re <seq> [--settles KEY=<value>] -  (the answer on stdin)
#   fm-captain-ask.sh waiting [--json] [--peek]
#   fm-captain-ask.sh guide-notes [--json]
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
# settled and words take questions only, and a decision never takes a piece of
# work.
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
#                chat_sent, text_taken, text_not_sent, sent.
# <id> is ask-<UTC yyyymmddThhmmssZ>-<4 hex>. The record holds schema, id,
# created_at, home {path, label, role main|leader}, writer {session_id, harness,
# pane, task_id, role leader|worker, captain_driven}, title, kind, cards [{key,
# question, options [{value, note, recommended, go}], recommended, gate {task, mode
# done|release, identity, computed, also [{task, identity, mode}]}}], card,
# revises [{id, key}], expires_at, optional origin {task, report} and, on a
# version made by `revise`, `drafted` or `bring-back --card`, `revision` (which
# call made it, from which record, what was taken back and which keys got a new
# name). The origin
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
# it is a listed choice, and work starts only on the go choice. `save as a
# draft` and `send it for me` are refused (`open_remark`) while a comment of the
# captain on the message has no answer. Without --choices-only, on a record with
# a card: refused while any message of the captain on it waits; its event says
# `by: leader`. Words may pick only a plain question of a decision or compare
# card: a go, a question of a call that holds work (itself or by --also), a
# question of any other kind of card and a change of an answer given by button
# are refused when a message of the captain in its talk, or in any talk written
# since the card was first opened, holds the same `KEY=` in any case, or the key
# the question had before a version renamed it - the captain presses the button.
# Also refused when the captain wrote again after an answer
# by words on that call that the reply does not give again (SAY says when).
# Never run it on words from a card's chat.
#
# CLOSE is the leader's, after acting on an answer that waited. Every question on
# the gate must be answered and none `later` or `still-open`; it uses the recorded
# words and stores no new reply. A gate with a piece of work needs --go, which
# works only when the recorded answer of the go question is the go choice, or
# --no-start, which records that the leader dealt with the answer and leaves the
# work held, until an answer on the gate changes. Only --no-start is taken when a
# row is held for another reason than its card asked about, and past an answer by
# words that the captain wrote again after. BRING-BACK undoes a
# wrong close: each closed question becomes a new
# held row with the old title, the captain's words and `Origin: <old id>`, and
# released work is held again; it prints the ids.
#
# NEW VERSIONS. `revise` writes the next version of a card, from the newest one
# (an older id is refused and the newest named). It takes every question still
# live - a gated one while its call is the one asked about, an open one with no
# gate - and carries everything it is not given: --card-file is merged into
# `card` (objects field by field, lists as a whole, null removes), a card line
# replaces the question with its key, --title the title. The checks of `open`
# run on the result, except "already answered" and that a `work` card still
# holds work. An answer on a gate that still waits for another question goes
# along (card_answered with `from` and its first `at`) unless the question
# changed, or what the answer stands on: the card's drawing, its proof, the names
# of its table, or the picked choice's note or row. Work the leader left not
# started stays so while every answer on it goes along. When every question of a
# gate is answered, all start open. Code fills `revises`, `card.talk` and
# `card.changed`, then writes --say and a `Changed: ...` line in the talk.
# Refused: a message of the captain waits and no --re; nothing changed; the card
# has no `card` object, is withdrawn, its call is closed, was held again since or
# is held for another reason now (open a new card); a message of it is out
# (below). A worker revises only its own cards, without the captain-driven mark.
# The same call a second time prints the version it made and writes only what is
# missing; a question that a copy written then completes, with an answer given on
# that version, is closed. A call that holds work is not: MISSING lists it as
# answer-waiting.
#
# MESSAGES. A `words` card's `save as a draft` and `send it for me` wait for the
# leader: `take-text` prints the approved words exactly, once, after writing
# `text_taken` (the captain's own words, when they changed them, else
# `message.text`), and refuses while a message of the captain waits or the call
# is not the one asked about, is held for another reason now, or became a piece
# of work or stopped being one. Only a choice
# the card offers approves, and a note the captain gave with it is printed beside
# the words, on stderr. Then `drafted --link` (a new version with
# `message.draft`, the taken words and the choices `I sent it`, `throw it away`,
# `later`) or `sent --link` (records the address, then closes each call; one
# held for another reason now, or holding work it did not, stays held and the
# exit is 1; `sent <id>` again finishes a failed close). While a text is out -
# taken, no `--not-sent`, no draft version made from it - no other new card or
# version may ask to send it. After `sent`, a call that still asks what the card
# asked (same hold, reason and kind) takes no new card or version; one that asks
# something else takes `open`, with `--revises <id>#<KEY>` to keep the talk.
# `--not-sent` says it did not go out and where the leader looked; another
# session waits 15 minutes. `close` is refused on those two answers while the
# message is owed; words typed there that are no choice of the card approve
# nothing, so open a new words card with `--revises <id>#<KEY>`. On a draft
# card, a `revise` that changes the message's text, to, place, link or reply_to
# drops the draft and asks for approval again. These three are the leader's.
#
# The captain may change the words themselves: `answered <id> --choices-only
# --words-file <path>`, on a reply whose last line is `Words: your version, N
# characters` (N code points, 1 to 4000, the file's own). The words and their
# digest go in the same card_answered line (`text`, `text_sha`); the same choice
# with other words is another answer. On a message card a repeat of a recorded
# answer writes nothing. After `take-text` another answer is refused: the leader
# has the text.
#
# TAKING BACK. `bring-back <id> --key K --card` holds K's call again (a new row
# for a finished one) and writes the next version of the whole card with K
# open: every other answer goes along, also on the same call, and a key another
# card took since gets a free one that no question of any record of this card
# had. K is the question <id> asked, followed to the newest version whatever key
# it has there; answers go only to the question that revises theirs. It is
# refused when K's call, or one that call names with --also, or a row brought
# back for it earlier, is held for another reason than its card asked about, and
# when the newest version asks another question under a key of K's call that
# still waits (use --gate there); any other such call, or one that asks
# something else now, is left off the new card and named on stderr. A copy alone
# closes and starts nothing. It writes a
# `Taken back:` line in the talk, tells the card's author to stop acting on the
# old answer, and with --json prints {id, gate} last. The same call again prints
# the same card, also after that card was answered.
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
# stop); a gate that is a question (`done`) and holds no work by the --also of
# any of its questions; no answer yet; the newest version; and --re the
# captain's newest message, written on that version, with no `changed` or
# `taken-back` line after it. The same --re and value a second time only finish
# what a cut run left, and close nothing once the captain has written anything
# but `guide` comments since: then the captain presses the button. Words also
# close no call, here, through `answered` or through `close`, once the captain
# wrote a message after an earlier answer by words on it that answered none of
# its questions, because it may take that answer back.
# WAITING lists the messages with no answer, oldest first (card, message,
# minutes, who has it, its start), and hands over one that was never handed
# over unless --peek. A message of only `guide` comments never waits. It also
# lists a text taken more than 15 minutes ago with nothing recorded since. The
# wake drain shows one line for both, when older than 15 minutes, or says that it
# could not check them in 5 seconds.
# GUIDE-NOTES lists the captain's `guide` comments ("this card missed
# something"), newest first, for the next card.
#
# LOCK. open, revise, answered, close, take-text, drafted, sent, withdraw,
# bring-back and say --settles hold the home's one write lock,
# <state>/.ask-write.lock, from their first read of the records to their last
# write, and give up after 20 seconds with exit 75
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
    --argjson origin "$origin" --slurpfile card <(printf '%s' "${CARD:-null}") \
    --argjson revision "$REVISION" \
    '{schema: $schema, id: $id, created_at: $at, home: $home, writer: $writer, title: $title,
      kind: $kind, cards: $cards, revises: $revises, expires_at: $expires}
     + (if $card[0] != null then {card: $card[0]} else {} end)
     + (if ($origin | length) > 0 then {origin: $origin} else {} end)
     + (if $revision != null then {revision: $revision} else {} end)'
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

  local now card form=''
  now=$(fm_ask_now)
  card=$(build_card "$card_file" "$checked" "$now") || exit 1
  if [ -n "$card" ]; then
    form=$(printf '%s' "$card" | jq -r '.form')
    parsed=$(printf '%s' "$cards" | jq -c --arg mode fixed --arg form "$form" --argjson draft false -f "$JQ_PROG") \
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
  open_record
}

# Everything `open` does with its cards, for a first card and for every new
# version of one. The caller holds the write lock and sets title, kind, role,
# captain_driven, cards, card, form, gate_specs, also_specs, go_specs,
# revise_specs, expires_at, origin_task, origin_report, again, dry_run, checked
# and now; revise_record sets REVISING too. Sets RECORD_ID.
RECORD_ID=''
REVISING=''
REVISION=null
OLD_VERSION=''
REFUSE_UNCHANGED=0
TEXT_OUT_ALLOW=''
open_record() {
  local rows='' gates='{}' identity row mode typed computed spec key task parsed err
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
    local checked_flag=false revising=false
    [ "$checked" = 0 ] || checked_flag=true
    [ -z "$REVISING" ] || revising=true
    parsed=$(jq -n -c --slurpfile card <(printf '%s' "$card") --argjson cards "$cards" '{card: $card[0], cards: $cards}' \
      | jq -c --arg mode check --argjson checked "$checked_flag" --argjson revising "$revising" -f "$JQ_PROG") \
      || die "could not check the card"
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
    # A new version only has the answers it names filled in again: it asks
    # what its card asked already.
    local tasks family answers='[]' since epoch_now result
    if [ -z "$REVISING" ]; then
      tasks=$(printf '%s' "$gates" | jq -r '[.[] | .task, (.also[]?.task)] | unique | .[]')
      family='[]'
      if [ -n "$tasks$origin_task${FM_TASK_ID:-}" ]; then
        [ -n "$rows" ] || rows=$(ask_rows) || die "could not read the backlog"
        # shellcheck disable=SC2086 # one task slug per word
        family=$(work_family "$rows" $tasks "$origin_task" "${FM_TASK_ID:-}") || die "could not read the backlog"
      fi
      answers=$(printf '%s' "$existing" | jq -c --arg mode answers --argjson family "$family" -f "$JQ_PROG") \
        || die "could not read the earlier answers"
    fi
    epoch_now=$(fm_ask_iso_epoch "$now") || die "cannot read the current time"
    since=$(fm_ask_epoch_iso $((epoch_now - 30 * 86400))) || die "cannot read the current time"
    result=$(jq -n -c --slurpfile views <(printf '%s' "$existing") --slurpfile answers <(printf '%s' "$answers") \
        --slurpfile card <(printf '%s' "$card") --argjson cards "$cards" \
        '{views: $views[0], answers: $answers[0], card: $card[0], cards: $cards}' \
      | jq -c --arg mode earlier --arg since "$since" --argjson again "$again" -f "$JQ_PROG") \
      || die "could not read the earlier answers"
    err=$(printf '%s' "$result" | jq -r '.error // empty')
    [ -z "$err" ] || die_card "$err."
    card=$(printf '%s' "$card" | jq -c --slurpfile r <(printf '%s' "$result") \
      'if ($r[0].earlier | length) > 0 then .earlier = $r[0].earlier else . end')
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
    card=$(printf '%s' "$existing" | jq -c --arg mode talk-carry --slurpfile new <(printf '%s' "$card") \
      --argjson rev "$revises" -f "$JQ_PROG") || die "could not carry the talk over"
  fi
  local out asking=$gates
  # The rule for a message that is out reads what each call asks now.
  [ -z "$gate_specs" ] || [ -n "$card" ] \
    || asking=$(printf '%s' "$gates" | jq -c --arg mode asked --slurpfile rows <(printf '%s' "$rows") -f "$JQ_PROG") \
    || die "could not read the gated rows"
  out=$(jq -n -c --slurpfile views <(printf '%s' "$existing") --argjson gates "$asking" --argjson rev "$revises" \
      --arg allow "$TEXT_OUT_ALLOW" '{views: $views[0], gates: $gates, revised: [$rev[].id], allow: $allow}' \
    | jq -r --arg mode text-out -f "$JQ_PROG") || die "could not check for a message that is out"
  [ -z "$out" ] || die "$out"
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

  if [ -n "$REVISING" ]; then
    local changed
    changed=$(jq -n -c --slurpfile old <(printf '%s' "$OLD_VERSION") --arg title "$title" --argjson cards "$cards" \
        --slurpfile card <(printf '%s' "$card") '{old: $old[0], new: {title: $title, cards: $cards, card: $card[0]}}' \
      | jq -c --arg mode changed -f "$JQ_PROG") || die "could not tell what changed"
    [ "$changed" != '[]' ] || [ "$REFUSE_UNCHANGED" = 0 ] \
      || die "nothing changed; to answer the captain without a new card, use say"
    [ "$changed" = '[]' ] || card=$(printf '%s' "$card" | jq -c --argjson c "$changed" '.changed = $c') \
      || die "could not check the card"
  fi

  [ -z "$card" ] || check_pictures "$card"

  # 5. Assemble and size. A dry run stops after the size check.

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
    jq -n -c --arg title "$title" --argjson cards "$cards" --slurpfile card <(printf '%s' "$card") \
      '{title: $title, cards: $cards, card: $card[0]}' \
      | jq -r --arg mode render -f "$JQ_PROG" || die "could not draw the card"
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

  local sha
  sha=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256 (shasum or sha256sum is required)"
  fm_ask_event "$ASK_STATE" "$id" opened sha "$sha" \
    || die "recorded $id but could not append its opened event"
  RECORD_ID=$id
  print_recorded "$id"
}

# What `open` and every command that makes a new version say about a record.
print_recorded() {  # <id>
  local id=$1 file record sha count gate_count keys label cards
  file=$(record_file "$id")
  record=$(cat "$file") || die "cannot read $file"
  cards=$(printf '%s' "$record" | jq -c '.cards') || die "cannot read $file"
  label=$(printf '%s' "$record" | jq -r '.home.label')
  sha=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256 (shasum or sha256sum is required)"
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
close_gate() {  # <id> <record-view> <gate-json> <start-work 1|0> <redo true|false> [<tasks to leave>]
  local id=$1 view=$2 gate=$3 start=$4 redo=$5 leave=$'\n'${6:-} primary decision task identity mode state closed_before dealt
  primary=$(printf '%s' "$gate" | jq -r '.tasks[-1].task')
  decision="$ASK_DIR/$id.close-$primary.txt"
  printf '%s' "$view" | jq -r --arg mode decision --arg task "$primary" -f "$JQ_PROG" > "$decision" \
    || die "cannot write the decision text $decision"
  dealt=$(printf '%s' "$view" | jq -r '.dealt[]')
  closed_before=$(printf '%s' "$view" | jq -r --argjson redo "$redo" \
    'if $redo then .closed_tasks - .dealt else .closed_tasks end | .[]')
  while IFS=$'\037' read -r task identity mode <&3; do
    [ -n "$task" ] || continue
    case "$leave" in *$'\n'"$task"$'\n'*) continue ;; esac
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
# One answer's event. On a card a record of the leader's own says `by: leader`,
# so it can be told from a press; the captain's own words and their digest go in
# the same line, so there is never one without the other.
record_answer() {  # <id> <key> <value> <note> <choices-only> <words-file|""> <has-card>
  local line by=''
  [ "$5" = true ] || [ "$7" != true ] || by=leader
  if [ -n "$6" ]; then
    line=$(jq -n -c --arg at "$(fm_ask_now)" --arg key "$2" --arg value "$3" --arg note "$4" \
      --rawfile text "$6" --arg sha "$WORDS_SHA" \
      '{at: $at, event: "card_answered", key: $key, value: $value, note: $note, text: $text, text_sha: $sha}') \
      || return 1
    fm_ask_event_line "$ASK_STATE" "$1" "$line"
    return
  fi
  if [ -n "$by" ]; then
    fm_ask_event "$ASK_STATE" "$1" card_answered key "$2" value "$3" note "$4" by "$by"
  else
    fm_ask_event "$ASK_STATE" "$1" card_answered key "$2" value "$3" note "$4"
  fi
}

# The captain's own words for a message come in a file, as the reader hands them
# over: the reply's last line says how many characters they are. The file is read
# by jq, which keeps the line breaks at its end and shows its words to no one.
words_line() {  # <reply> <file>; sets KEYED_REPLY and WORDS_SHA
  local reply=$1 file=$2 last n chars
  [ -f "$file" ] || die "--words-file does not exist: $file"
  last=${reply##*$'\n'}
  case "$last" in
    'Words: your version, '*' characters') n=${last#Words: your version, }; n=${n% characters} ;;
    *) die "with --words-file the reply ends with the line \"Words: your version, N characters\"" ;;
  esac
  case "$n" in ''|*[!0-9]*) die "the Words line must say the number of characters" ;; esac
  chars=$(jq -n --rawfile w "$file" '$w | length') || die "could not read $file"
  { [ "$chars" -ge 1 ] && [ "$chars" -le 4000 ]; } || die "the words must be 1 to 4000 characters, not $chars"
  [ "$chars" = "$n" ] || die "the reply says $n characters and the file holds $chars: they do not agree"
  WORDS_SHA=$(fm_ask_sha12 "$file") || die "cannot compute the sha-256 of $file"
  case "$reply" in *$'\n'*) KEYED_REPLY=${reply%$'\n'*} ;; *) die "the reply holds no answer before the Words line" ;; esac
}

# Whether a line of the captain's in a card's own talk, or one written in any
# talk since that card was first opened, holds `KEY=`: the words may have come
# from there. <keys> is the question's key, and those it had before, joined with
# "|". Prints true or false.
chat_names() {  # <records> <root> <keys>
  local since entries
  since=$(printf '%s' "$1" | jq -r --arg id "$2" '.[] | select(.id == $id) | .created_at') \
    || die "could not read $2"
  entries=$(talk_entries "$1") || die "could not read the talks"
  printf '%s' "$entries" | jq -s --arg root "$2" --arg since "$since" --arg k "$3" '
    any(.[]; .event == "chat" and .who == "owner" and (.root == $root or .at >= $since)
        and ([.text // "", (.on[]?.text // "")] | join("\n") | test("\\b(" + $k + ")\\s*="; "i")))' \
    || die "could not read the talks"
}

# The keys of the call <task> on card <id> answered by words that the captain
# wrote again after, or nothing. <n> is a message about to settle one of them (0:
# none) and <named> the keys a reply gives again. Words never close past that;
# the captain's own press does.
stale_words() {  # <records> <id> <task> <n> [<named-json>]
  local entries
  entries=$(talk_entries "$1") || die "could not read the talks"
  { printf '%s\n' "$1"; printf '%s' "$entries" | jq -s -c .; } \
    | jq -r -s --arg mode stale-words --arg id "$2" --arg task "$3" --argjson n "$4" \
      --argjson named "${5:-[]}" -f "$JQ_PROG" || die "could not read the talks"
}

# What an answer may not do to a card with a talk or a message, checked for
# every card of the reply before anything is written. Prints the keys that are
# answered that way already, so nothing is written for them again.
guard_answers() {  # <records> <matches> <note> <choices-only> <words-file|"">
  local records=$1 matches=$2 note=$3 choices_only=$4 words=$5 key value id view facts answer same button prev_text new_text form named
  local task again stale had
  while IFS=$'\037' read -r key value id; do
    [ -n "$key" ] || continue
    view=$(one_of "$records" "$id")
    form=$(printf '%s' "$view" | jq -r 'if .card == null then "" else .card.form // "decision" end')
    [ -n "$form" ] || { [ -z "$words" ] || die "--words-file goes only with a message"; continue; }
    new_text=''
    if [ -n "$words" ]; then
      { [ "$form" = words ] && { [ "$value" = 'save as a draft' ] || [ "$value" = 'send it for me' ]; }; } \
        || die "--words-file goes only with \"save as a draft\" or \"send it for me\" on a message"
      new_text=$WORDS_SHA
    fi
    answer=$(printf '%s' "$view" | jq -c --arg k "$key" '.cards[] | select(.key == $k)')
    prev_text=$(printf '%s' "$answer" | jq -r '.answer_event.text_sha // ""')
    same=$(printf '%s' "$answer" | jq -r --arg v "$value" --arg n "$note" --arg t "$new_text" \
      '.value == $v and (.note // "") == $n and (.answer_event.text_sha // "") == $t')
    if [ "$form" = words ] && [ "$same" = true ]; then
      printf '%s\n' "$id#$key"
      continue
    fi
    if [ "$(printf '%s' "$view" | jq -r '.taken != null or .sent != null')" = true ] \
      && { [ "$(printf '%s' "$answer" | jq -r '.value // ""')" != "$value" ] || [ "$prev_text" != "$new_text" ]; }; then
      die "$key on card $id: the leader has the text; ask on the card"
    fi
    talk_of "$records" "$id" || die "no record $id in this home"
    facts=''
    if [ "$(printf '%s' "$view" | jq -r '.has_chat or (.card.talk != null)')" = true ]; then
      facts=$(talk_facts "$TALK_ROOT") || exit 1
    fi
    if [ "$choices_only" = false ]; then
      [ -z "$facts" ] || [ "$(printf '%s' "$facts" | jq '.waiting | length')" -eq 0 ] \
        || die "The captain wrote on card $id. Words in the chat are not an answer. Use \`say\`"
      button=$(printf '%s' "$view" | jq -r --arg mode needs-button --arg key "$key" --arg value "$value" -f "$JQ_PROG") \
        || die "could not read $key of $id"
      if [ "$button" = true ]; then
        had=$(printf '%s' "$records" | jq -r --arg mode keys-had --arg id "$id" --arg key "$key" -f "$JQ_PROG") \
          || die "could not read $id"
        named=$(chat_names "$records" "$TALK_ROOT" "$had") || exit 1
        [ "$named" = false ] \
          || die "$key on card $id: These words came from the card's chat. The captain presses the button."
      fi
      task=$(printf '%s' "$answer" | jq -r '.gate.task // ""')
      if [ -n "$task" ]; then
        again=$(printf '%s' "$matches" | jq -c --arg id "$id" '[.[] | select(.hits == [$id]) | .key]') \
          || die "could not read the reply"
        stale=$(stale_words "$records" "$id" "$task" 0 "$again") || exit 1
        [ -z "$stale" ] \
          || die "$key on card $id: the captain wrote again after the words that answered $stale. The captain presses the button."
      fi
    fi
    [ -n "$facts" ] || continue
    if [ "$form" = words ] && { [ "$value" = 'save as a draft' ] || [ "$value" = 'send it for me' ]; }; then
      [ "$(printf '%s' "$facts" | jq -r '.remark')" != true ] \
        || die "open_remark: the captain's comment on the message of card $id has no answer yet; answer it with say, or write a new version with revise"
    fi
  done <<EOF
$(printf '%s' "$matches" | jq -r '.[] | select(.hits | length == 1) | [.key, .value, .hits[0]] | join("\u001f")')
EOF
}

cmd_answered() {
  local only='' choices_only=false words=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --choices-only) choices_only=true ;;
      --words-file) [ "$#" -ge 2 ] || usage; words=$2; shift ;;
      -*) usage ;;
      *) [ -z "$only" ] || usage; only=$1; require_id "$only" ;;
    esac
    shift
  done
  [ -z "$words" ] || { [ "$choices_only" = true ] && [ -n "$only" ]; } \
    || die "--words-file needs --choices-only and the id of the card"
  local reply pairs derived matches
  reply=$(cat)
  [ -n "$reply" ] || die "the captain's reply is empty; pass it on stdin"
  [ "$(printf '%s' "$reply" | wc -c | tr -d ' ')" -le 5000 ] || die "the reply is longer than 5000 bytes; pass the keyed part only"
  local KEYED_REPLY=$reply WORDS_SHA=''
  [ -z "$words" ] || words_line "$reply" "$words"
  pairs=$(printf '%s' "$KEYED_REPLY" | jq -R -s -c --arg mode reply --argjson choices_only "$choices_only" -f "$JQ_PROG") \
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
  local recorded
  recorded=$(guard_answers "$derived" "$matches" "$note" "$choices_only" "$words") || exit 1

  local STATUS=0 unmatched touched='' replied='' key value id last
  unmatched=$(printf '%s' "$matches" | jq -r '[.[] | select(.hits | length == 0) | .key] | join(" ")')
  for key in $unmatched; do
    printf 'fm-captain-ask: key %s matches no open card in this home\n' "$key" >&2
    STATUS=1
  done
  while IFS=$'\037' read -r key value id; do
    [ -n "$key" ] || continue
    case $'\n'"$recorded"$'\n' in
      *$'\n'"$id#$key"$'\n'*)
        case " $touched " in *" $id "*) ;; *) touched="$touched $id" ;; esac
        printf 'card %s=%s\n' "$key" "$value"
        continue
        ;;
    esac
    # The reply is kept verbatim, once per record per call, before its first card.
    case " $replied " in
      *" $id "*) ;;
      *)
        replied="$replied $id"
        case " $touched " in *" $id "*) ;; *) touched="$touched $id" ;; esac
        last=$(printf '%s' "$derived" | jq -r --arg id "$id" '.[] | select(.id == $id) | .replies | last // empty')
        if [ "$last" != "$reply" ]; then
          fm_ask_event "$ASK_STATE" "$id" replied text "$reply" || die "could not record the reply on $id"
        fi
        ;;
    esac
    record_answer "$id" "$key" "$value" "$note" "$choices_only" "$words" \
      "$(one_of "$derived" "$id" | jq -r '.card != null')" || die "could not record $key on $id"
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
  local n view why repeat input seq understood current task stale rc=0
  n=$(printf '%s' "$line" | jq -r '.seq')
  [ "$id" = "$newest" ] || die "--settles works on the newest version of the card: $newest"
  repeat=$(jq -R -r --arg k "$key" --arg v "$value" --argjson n "$n" \
    'fromjson? | select(.event == "card_answered" and .key == $k and .value == $v and .by == "words" and .re == $n) | .at' \
    "$(events_file "$id")" 2>/dev/null)
  if [ -n "$repeat" ]; then
    # A run cut before closing is not finished past what the captain said since.
    view=$(derived_record "$id")
    task=$(printf '%s' "$view" | jq -r --arg k "$key" \
      '.closed_tasks as $done | .cards[] | select(.key == $k) | .gate.task // empty
       | select(. as $t | $done | index($t) == null)')
    if [ -n "$task" ]; then
      [ "$(talk_facts "$root" | jq --argjson n "$n" '.newest > $n')" = false ] \
        || die "--settles: the captain wrote again after message $n, so these words close nothing: answer what waits, and the captain presses the button"
      stale=$(stale_words "$views" "$id" "$task" "$n") || exit 1
      [ -z "$stale" ] \
        || die "--settles: the captain wrote again after the words that answered $stale: the captain presses the button"
    fi
  else
    [ "$(printf '%s' "$line" | jq -r '.card // empty')" = "$id" ] \
      || die "--settles: message $n was written on another version of the card"
    view=$(resolved_view "$views" "$id")
    why=$(printf '%s' "$view" | jq -r --arg mode settle --arg key "$key" --arg value "$value" -f "$JQ_PROG") \
      || die "could not check the card"
    [ -z "$why" ] || die "--settles $key=$value: $why"
    task=$(printf '%s' "$view" | jq -r --arg k "$key" '.cards[] | select(.key == $k) | .gate.task')
    stale=$(stale_words "$views" "$id" "$task" "$n") || exit 1
    [ -z "$stale" ] \
      || die "--settles: the captain wrote again after the words that answered $stale: the captain presses the button"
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
  text=$(clean_answer "$input") || exit 1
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

# Every line of every talk, each marked with its root, read in one pass, so a
# long history of answered questions costs nothing more.
talk_entries() {  # <derived-records>
  local root
  set -- "$1"
  for root in $(printf '%s' "$1" | jq -r '.[] | select(.has_chat) | .id'); do
    set -- "$@" "$(events_file "$root")"
  done
  shift
  [ "$#" -gt 0 ] || return 0
  printf '%s\0' "$@" | LC_ALL=C xargs -0 awk "$FM_ASK_EVENT_LINES" \
    | jq -R -c 'index("\t") as $at | .[0:$at] as $f | (.[$at + 1:] | fromjson? // empty)
        | select(type == "object" and (.event == "chat" or .event == "chat_sent"))
        | . + {root: ($f | rtrimstr(".events"))}'
}

# The messages of the captain that no line answers, as rows.
waiting_rows() {  # <derived-records> <now-epoch>
  local views=$1 epoch=$2 entries talks
  entries=$(talk_entries "$views") || return 1
  [ -n "$entries" ] || { printf '[]'; return 0; }
  talks=$(printf '%s' "$entries" | jq -s -c --arg mode talk-waiting --argjson now "$epoch" -f "$JQ_PROG") || return 1
  printf '%s\n%s\n' "$views" "$talks" | jq -s -c --arg mode waiting-rows -f "$JQ_PROG"
}

cmd_guide_notes() {
  local json=0 views entries rows
  case "${1:-}" in '') ;; --json) json=1; shift ;; *) usage ;; esac
  [ "$#" -eq 0 ] || usage
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  entries=$(talk_entries "$views") || die "could not read the talks"
  rows=$(printf '%s\n%s\n' "$views" "$(printf '%s' "$entries" | jq -s -c .)" | jq -s -c --arg mode guide-notes -f "$JQ_PROG") \
    || die "could not read the talks"
  if [ "$json" = 1 ]; then
    printf '%s\n' "$rows"
  else
    printf '%s' "$rows" | jq -r '.[] | "\(.at)\t\(.card)\t\(.title)\t\(if .words != "" then "\(.words): " else "" end)\(.text // "" | gsub("\\s+"; " "))"'
  fi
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
  # A text taken and not recorded as saved or sent waits too.
  local texts
  texts=$(printf '%s' "$views" | jq -c --arg mode texts-out --argjson now "$epoch" -f "$JQ_PROG") \
    || die "could not read the texts that are out"
  rows=$(printf '%s\n%s\n' "$rows" "$texts" | jq -s -c 'add')
  if [ "$json" = 1 ]; then
    printf '%s\n' "$rows"
  elif [ "$(printf '%s' "$rows" | jq 'length')" -eq 0 ]; then
    printf 'fm-captain-ask: no message of the captain waits\n' >&2
  else
    printf '%s' "$rows" | jq -r '.[] | if .kind == "text" then
        "\(.card)\ttext taken\t\(.minutes) min\ttext taken at \(.taken), nothing recorded since. Look in the place first"
      else "\(.card)\tmessage \(.seq)\t\(.minutes) min\t"
      + (if .gone then "worker gone: answer it yourself" elif .to == "worker" then "worker \(.worker)"
         elif .to == null then "not handed over" else "leader" end) + "\t\(.text)" end'
  fi
}

# --- new versions ------------------------------------------------------------
# A new version is a new record that revises every question going on, made from
# the newest one. Its record says which call made it (`revision`), so the same
# call a second time finds it and writes only what is missing. The talk stays
# with the card, and code says in it what changed.

# The record an earlier run of the same call made, or nothing.
made_by() {  # <derived-records> <call>
  printf '%s' "$1" | jq -r --arg c "$2" \
    '[.[] | select(.withdrawn_reason == null and .revision.call == $c) | .id] | last // empty'
}

# The `opened` line of a version whose run was cut right after its record.
ensure_opened() {  # <id>
  local sha
  [ -z "$(jq -R -r 'fromjson? | select(.event == "opened") | .at' "$(events_file "$1")" 2>/dev/null)" ] || return 0
  sha=$(fm_ask_sha12 "$(record_file "$1")") || die "cannot compute a sha-256 (shasum or sha256sum is required)"
  fm_ask_event "$ASK_STATE" "$1" opened sha "$sha" || die "could not append the opened event of $1"
}

call_digest() {  # <json>
  fm_ask_sha12 <(printf '%s' "$1") || die "cannot compute a sha-256 (shasum or sha256sum is required)"
}

one_of() {  # <derived-records> <id>
  printf '%s' "$1" | jq -c --arg id "$2" '.[] | select(.id == $id)'
}

# Whether every call a card gates is still the one it asked about.
calls_current() {  # <view>
  local task identity current
  while IFS=$'\037' read -r task identity; do
    [ -n "$task" ] || continue
    current=$(hold_in_home open "$task" --identity </dev/null 2>/dev/null) || return 1
    [ "$current" = "$identity" ] || return 1
  done <<EOF
$(printf '%s' "$1" | jq -r '.cards[] | .gate | select(. != null) | [.task, .identity] | join("\u001f")')
EOF
}

# A call still held must still ask what the card asked: a new version would tie
# the card's answers to the new question. <own> ends the reason of a row that
# the same call holds again, so its repeat is not refused.
same_question() {  # <view> <gate-task> <rows-json> [<own>]
  local changed
  changed=$(gate_view "$1" "$2" "$3" false | jq -r --slurpfile rows <(printf '%s' "$3") --arg own "${4:-}" '
    [.reworded[] | . as $t
     | select($own == "" or (any($rows[0][]; .id == $t and ((.reason // "") | endswith($own))) | not))]
    | join(",")') || die "could not read gate $2"
  [ -z "$changed" ] || die "$changed is now held for another reason than this card asked about: open a new card"
}

# The questions of a card that go on: a gated one while its call is the one it
# asked about, an open one that has no gate. Prints their keys as a JSON array.
# A call that was closed and held again since, or asks something else now, is
# refused; with `leave` its questions are left out instead and named on stderr.
live_keys() {  # <view> [leave]
  local view=$1 leave=${2:-} key task identity state closed current rc keys='' rows other
  closed=$(printf '%s' "$view" | jq -r '(.closed_tasks - .dealt)[]')
  rows=$(ask_rows) || die "could not read the backlog"
  while IFS=$'\037' read -r key task identity state; do
    { [ -n "$key" ] && [ "$state" != superseded ]; } || continue
    if [ "$task" = - ]; then
      [ "$state" = open ] || continue
    else
      case $'\n'"$closed"$'\n' in *$'\n'"$task"$'\n'*) continue ;; esac
      rc=0
      current=$(hold_in_home open "$task" --identity </dev/null 2>/dev/null) || rc=$?
      case "$rc" in
        0)
          if [ "$leave" != leave ]; then
            [ "$current" = "$identity" ] \
              || die "the call of $key was closed and held again since this card asked about it: open a new card"
            same_question "$view" "$task" "$rows"
          else
            other=$task
            [ "$current" != "$identity" ] || other=$(gate_view "$view" "$task" "$rows" false \
              | jq -r '[.reworded[], (.tasks[] | select(.now != .mode) | .task)] | unique | join(",")') \
              || die "could not read gate $task"
            if [ -n "$other" ]; then
              printf 'fm-captain-ask: %s is left off the new card: %s asks something else now; open a new card on it\n' \
                "$key" "$other" >&2
              continue
            fi
          fi ;;
        1) continue ;;
        *) die "could not read the task $task" ;;
      esac
    fi
    keys="$keys$key"$'\n'
  done <<EOF
$(printf '%s' "$view" | jq -r '.cards[] | [.key, (.gate.task // "-"), (.gate.identity // "-"), .state] | join("\u001f")')
EOF
  printf '%s' "$keys" | jq -R -s -c 'split("\n") | map(select(. != ""))'
}

# Write the next version of the card <view> shows, and say it as `open` does.
# <view> is the derived record it is made from; a card taken from an older
# version is added to it with `src` naming that record. The caller holds the
# write lock and sets:
#   NEXT_KEYS    JSON array: the keys of <view> that go on
#   NEXT_CHANGES JSON object merged into `card`
#   NEXT_LINES   JSON array of the cards that replace a question
#   NEXT_TITLE   '' keeps the title
#   NEXT_DRAFT   the address of a draft just saved, or ''
#   NEXT_TASKS   JSON {gate task of <view>: the row it is now}
#   NEXT_RENAME  JSON {key of <view>: key it is now}
#   REVISION     what made this version
NEXT_KEYS='[]' NEXT_CHANGES='{}' NEXT_LINES='[]' NEXT_TITLE='' NEXT_DRAFT=''
NEXT_TASKS='{}' NEXT_RENAME='{}' NEXT_ALL=false NEXT_SKIP='[]'
revise_record() {  # <view>
  local view=$1 old_id stray next form fixed=false parsed err path file draft checked_at
  old_id=$(printf '%s' "$view" | jq -r '.id')
  stray=$(printf '%s' "$NEXT_LINES" | jq -r --argjson k "$NEXT_KEYS" \
    '[.[] | .key | select(. as $x | any($k[]; . == $x) | not)] | join(", ")') || die "could not read the cards"
  [ -z "$stray" ] || die "$stray: no open question of this card to replace; a new question is a new card"
  next=$(jq -n -c --slurpfile r <(printf '%s' "$view") --slurpfile changes <(printf '%s' "$NEXT_CHANGES") \
      --argjson keys "$NEXT_KEYS" --argjson rename "$NEXT_RENAME" \
      '{record: $r[0], changes: $changes[0], keys: $keys, rename: $rename}' \
    | jq -c --arg mode next-card -f "$JQ_PROG") || die "--card-file cannot be merged into the card"
  form=$(printf '%s' "$next" | jq -r '.file.form // "decision" | tostring')
  draft=$NEXT_DRAFT
  [ -n "$draft" ] || draft=$(printf '%s' "$next" | jq -r '.draft // ""')
  case "$form" in settled|words|live|you) fixed=true ;; esac

  # The questions, in their order; the choices code wrote are written again.
  local cards card title kind
  cards=$(printf '%s' "$view" | jq -c --argjson k "$NEXT_KEYS" --argjson lines "$NEXT_LINES" \
      --argjson rename "$NEXT_RENAME" --argjson fixed "$fixed" '
    [.cards[] | .key as $key | select(any($k[]; . == $key))
     | {key: ($rename[$key] // $key)}
       + (([$lines[] | select(.key == $key)] | .[0])
          // {question, options: (if $fixed then [] else [.options[] | del(.go, .wait)] end),
              recommended: (if $fixed then null else .recommended end)}
          | {question, options, recommended})]') || die "could not read the cards"
  parsed=$(printf '%s' "$cards" | jq -c --arg mode fixed --arg form "$form" \
    --argjson draft "$([ -n "$draft" ] && printf true || printf false)" -f "$JQ_PROG") \
    || die "could not read the cards"
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die_card "$err."
  cards=$(printf '%s' "$parsed" | jq -c '.cards')

  # The card, checked as a new one is, without what code fills.
  file=$(jq -n -c --slurpfile n <(printf '%s' "$next") --slurpfile changes <(printf '%s' "$NEXT_CHANGES") \
      --argjson cards "$cards" '{file: $n[0].file, changes: $changes[0], cards: $cards}' \
    | jq -c --arg mode dropped-rows -f "$JQ_PROG") || die "could not read the card"
  parsed=$(jq -n -c --arg mode card --slurpfile file <(printf '%s' "$file") --argjson flags '{}' -f "$JQ_PROG") \
    || die "could not check the card"
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die_card "$err."
  # A proof file the card named already may have moved since; a new one must be there.
  while IFS= read -r path; do
    [ -z "$path" ] || [ -f "$path" ] || die "proof file does not exist: $path"
  done <<EOF
$(jq -n -r --slurpfile new <(printf '%s' "$parsed") --slurpfile old <(printf '%s' "$view") \
    '[$new[0].card.proof[]?.path] - [$old[0].card.proof[]?.path] | .[]')
EOF
  checked_at=$(printf '%s' "$view" | jq -r '.card.checked_at // ""')
  card=$(printf '%s' "$parsed" | jq -c --arg at "$checked_at" --arg draft "$draft" '.card
    | if $at != "" then .checked_at = $at else . end
    | if $draft != "" and .message then .message.draft = $draft else . end') || die "could not check the card"

  # The calls, as `open` takes them: a gate on its row, and the go choice where
  # that row is still a piece of work.
  local rows gate_specs='' also_specs='' go_specs='' revise_specs='' key new task go src also row
  rows=$(ask_rows) || die "could not read the backlog"
  while IFS=$'\037' read -r key new src; do
    [ -n "$key" ] || continue
    revise_specs="$revise_specs$src#$key"$'\n'
  done <<EOF
$(printf '%s' "$view" | jq -r --argjson k "$NEXT_KEYS" --argjson rename "$NEXT_RENAME" --arg id "$old_id" '
    .cards[] | .key as $key | select(any($k[]; . == $key)) | [$key, ($rename[$key] // $key), (.src // $id)] | join("\u001f")')
EOF
  while IFS=$'\037' read -r new task go also; do
    [ -n "$new" ] || continue
    gate_specs="$gate_specs$new=$task"$'\n'
    row=$(row_kind "$rows" "$task")
    for src in $also; do
      case "$src" in *[!A-Za-z0-9._-]*) continue ;; esac
      hold_in_home open "$src" </dev/null >/dev/null 2>&1 || continue
      also_specs="$also_specs$new=$src"$'\n'
      [ "$(row_kind "$rows" "$src")" = captain ] || row=work
    done
    { [ "$go" != - ] && [ "$fixed" = false ] && [ "$row" != captain ]; } || continue
    printf '%s' "$cards" | jq -e --arg k "$new" --arg v "$go" \
      'any(.[]; .key == $k and any(.options[]; .value == $v))' >/dev/null \
      || die "the choice that starts the work, \"$go\", is not on the new line of $new: keep its words, or open a new card with --go and --revises $old_id#$new"
    go_specs="$go_specs$new=$go"$'\n'
  done <<EOF
$(printf '%s' "$view" | jq -r --argjson k "$NEXT_KEYS" --argjson rename "$NEXT_RENAME" --argjson tasks "$NEXT_TASKS" '
    .cards[] | .key as $key | select(any($k[]; . == $key) and .gate != null)
    | [($rename[$key] // $key), ($tasks[.gate.task] // .gate.task),
       (([.options[] | select(.go == true) | .value] | .[0]) // "-"),
       ([.gate.also[]?.task | $tasks[.] // .] | join(" "))] | join("\u001f")')
EOF

  local role=leader captain_driven=false expires_at origin_task origin_report again='[]' dry_run=0 checked=0 now
  if [ "$ASK_WORKER" = 1 ]; then
    role=worker
    ! fm_driver_marked "$ASK_STATE" "$FM_TASK_ID" || captain_driven=true
  fi
  title=$NEXT_TITLE
  [ -n "$title" ] || title=$(printf '%s' "$view" | jq -r '.title')
  kind=$(printf '%s' "$view" | jq -r '.kind')
  expires_at=$(printf '%s' "$view" | jq -c '.expires_at')
  # A worker's card stays about the worker's task, whoever writes its new version.
  origin_task=$(printf '%s' "$view" | jq -r '.origin.task // (select(.writer.role == "worker") | .writer.task_id) // ""')
  origin_report=$(printf '%s' "$view" | jq -r '.origin.report // ""')
  [ -z "$checked_at" ] || checked=1
  now=$(fm_ask_now)
  REVISING=$old_id
  OLD_VERSION=$(printf '%s' "$view" | jq -c --argjson rename "$NEXT_RENAME" \
    '{title, cards: [.cards[] | .key = ($rename[.key] // .key)], card}')
  open_record
}

# Close a question whose other answer was given on <id> while a copy had not been
# written yet. A call whose answers are all copies is left as it was, because the
# old version waited for the leader. A call that holds work is left to the leader
# too: no repeat starts it, and `missing` lists it as answer-waiting. So is one
# with words the captain wrote again after.
close_complete() {  # <id>
  local view tasks task views stale kept='' STATUS=0 CLOSED=''
  view=$(derived_record "$1")
  tasks=$(printf '%s' "$view" | jq -r '[.cards[] | select(.gate != null)] | group_by(.gate.task)[]
    | select(all(.[]; .state == "answered" and .gate_closed == false
                      and ([.gate, .gate.also[]?] | all(.mode != "release")))
             and any(.[]; .copied) and any(.[]; .copied | not)) | .[0].gate.task') \
    || die "could not read $1"
  if [ -n "$tasks" ]; then
    views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
    for task in $tasks; do
      stale=$(stale_words "$views" "$1" "$task" 0) || exit 1
      [ -n "$stale" ] || kept="$kept $task"
    done
  fi
  # shellcheck disable=SC2086 # one task slug per word
  close_gates "$1" "$view" true $kept
  return "$STATUS"
}

# The answers that go along from <view> to the new record <id>, with the replies
# they came with, each written only where it is not there yet.
carry_answers() {  # <view> <id>
  local view=$1 id=$2 events line key have text path sha pictures='{}'
  # A picture that cannot be read keeps its path, which no other version has.
  while IFS= read -r path; do
    { [ -n "$path" ] && sha=$(fm_ask_sha12 "$path"); } || continue
    pictures=$(printf '%s' "$pictures" | jq -c --arg p "$path" --arg s "$sha" '.[$p] = $s') \
      || die "could not carry the answers over"
  done <<EOF
$(card_pictures "$(printf '%s' "$view" | jq -c '.card')"; card_pictures "$(jq -c '.card' "$(record_file "$id")")")
EOF
  events=$(jq -n -c --slurpfile old <(printf '%s' "$view") --slurpfile new "$(record_file "$id")" \
      --argjson rename "$NEXT_RENAME" --argjson skip "$NEXT_SKIP" --argjson pictures "$pictures" \
      '{old: $old[0], new: ($new[0] | {cards, card, revises}), rename: $rename, skip: $skip, pictures: $pictures}' \
    | jq -c --arg mode carried --argjson all "$NEXT_ALL" -f "$JQ_PROG") || die "could not carry the answers over"
  [ "$events" != '[]' ] || return 0
  local named='if .event == "card_answered" then "answer \(.key)" elif .event == "gate_closed" then "call \(.task)" else empty end'
  have=$(jq -R -r "fromjson? | $named" "$(events_file "$id")" 2>/dev/null)
  if [ -z "$(jq -R -r 'fromjson? | select(.event == "replied") | .at' "$(events_file "$id")" 2>/dev/null)" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      fm_ask_event_line "$ASK_STATE" "$id" "$line" || die "could not record a reply on $id"
    done <<EOF
$(printf '%s' "$view" | jq -c --arg at "$(fm_ask_now)" '.id as $from | .replies[] | {at: $at, event: "replied", text: ., from: $from}')
EOF
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=$(printf '%s' "$line" | jq -r "$named")
    case $'\n'"$have"$'\n' in *$'\n'"$key"$'\n'*) continue ;; esac
    fm_ask_event_line "$ASK_STATE" "$id" "$line" || die "could not record the $key on $id"
  done <<EOF
$(printf '%s' "$events" | jq -c '.[]')
EOF
}

# One line code writes into a talk for a version of its card, once.
code_line() {  # <root> <card-id> <kind> <text>
  local root=$1 id=$2 kind=$3 text=$4
  [ -z "$(fm_ask_chat_lines "$(events_file "$root")" \
      | jq -r --arg c "$id" --arg k "$kind" --arg t "$text" \
        'select(.event == "chat" and .who == "code" and .kind == $k and .card == $c and .text == $t) | .seq')" ] \
    || return 0
  fm_ask_chat_append "$ASK_STATE" "$root" \
    "$(jq -n -c --arg k "$kind" --arg t "$text" --arg c "$id" '{who: "code", kind: $k, text: $t, card: $c}')" \
    >/dev/null || die "could not write to the talk of $root"
}

# What a talk holds, as talk-facts reads it.
talk_facts() {  # <root>
  fm_ask_chat_lines "$(events_file "$1")" | jq -s -c --arg mode talk-facts -f "$JQ_PROG" \
    || die "could not read the talk of $1"
}

# An answer's words from stdin or an option, on their lines and without controls.
clean_answer() {  # <text>
  local text
  text=$(printf '%s' "$1" | jq -R -s -r \
    'gsub("\r\n?"; "\n") | split("\n") | map(gsub("[\u0001-\u001f\u007f-\u009f]"; " ")) | join("\n")
     | gsub("^[[:space:]]+|[[:space:]]+$"; "")') || die "could not read the answer"
  [ -n "$text" ] || die "the answer is empty"
  [ "$(printf '%s' "$text" | jq -R -s 'length')" -le 1200 ] \
    || die "the answer is longer than 1200 characters; say it in one to three sentences"
  printf '%s' "$text"
}

# The answer and the `changed` line of a new version, after its record.
finish_revision() {  # <old-view> <new-id> <root> <re> <answer>
  local old=$1 id=$2 root=$3 re=$4 answer=$5 who=leader rc=0 changed
  carry_answers "$old" "$id"
  if [ -n "$re" ]; then
    [ "$ASK_WORKER" = 0 ] || who=worker
    append_say "$root" "$who" "$re" "$answer" >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      3) printf 'fm-captain-ask: message %s already had an answer\n' "$re" >&2 ;;
      *) die "could not record the answer on $root" ;;
    esac
  fi
  changed=$(jq -c '.card.changed // []' "$(record_file "$id")") || die "cannot read $id"
  [ "$changed" = '[]' ] || code_line "$root" "$id" changed \
    "Changed: $(printf '%s' "$changed" | jq -r --arg mode changed-words -f "$JQ_PROG")"
}

cmd_revise() {
  local id=${1:-} re='' say='' said=0 title='' file='' dash=0
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --re) [ "$#" -ge 2 ] || usage; re=$2; shift ;;
      --say) [ "$#" -ge 2 ] || usage; say=$2; said=1; shift ;;
      --title) [ "$#" -ge 2 ] || usage; title=$2; shift ;;
      --card-file) [ "$#" -ge 2 ] || usage; file=$2; shift ;;
      -) dash=1 ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  [ -z "$title" ] || one_line --title "$title" 120
  case "$re" in *[!0-9]*|0*) die "--re must be the number of the captain's message" ;; esac
  { [ -n "$re" ] && [ "$said" = 1 ]; } || { [ -z "$re" ] && [ "$said" = 0 ]; } || die "--re and --say go together"
  [ "$said" = 0 ] || say=$(clean_answer "$say") || exit 1
  local changes='{}' lines='[]' parsed err
  if [ -n "$file" ]; then
    [ -f "$file" ] || die "--card-file does not exist: $file"
    changes=$(jq -c -s 'if length == 1 and (.[0] | type) == "object" then .[0] else error("no object") end' \
      "$file" 2>/dev/null) || die "--card-file must hold one JSON object: $file"
  fi
  if [ "$dash" = 1 ]; then
    parsed=$(jq -R -s -c --arg mode cards -f "$JQ_PROG") || die "could not read the cards"
    err=$(printf '%s' "$parsed" | jq -r '.error // empty')
    [ -z "$err" ] || die "$err"
    lines=$(printf '%s' "$parsed" | jq -c '.cards')
  fi
  hold_write_lock

  local views root newest view digest made waiting keys
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  talk_of "$views" "$id" || die "no record $id in this home"
  root=$TALK_ROOT
  newest=$TALK_NEWEST
  view=$(one_of "$views" "$id")
  if [ "$ASK_WORKER" = 1 ]; then
    printf '%s' "$views" | jq -e --arg me "$FM_TASK_ID" --arg ids "$TALK_IDS" \
      '($ids | split("\n")) as $t | any(.[]; .id as $i | any($t[]; . == $i) and .writer.task_id == $me)' >/dev/null \
      || die "a worker revises only the cards it wrote"
  fi
  digest=$(call_digest "$(jq -n -c --arg of "$id" --arg title "$title" --arg re "$re" --arg say "$say" \
      --slurpfile changes <(printf '%s' "$changes") --argjson lines "$lines" \
      '{cmd: "revise", $of, $title, $re, $say, changes: $changes[0], $lines}')") || exit 1
  made=$(made_by "$views" "$digest")
  if [ -n "$made" ]; then
    ensure_opened "$made"
    finish_revision "$view" "$made" "$root" "$re" "$say"
    local closing=0
    close_complete "$made" || closing=$?
    print_recorded "$made"
    return "$closing"
  fi
  [ "$id" = "$newest" ] || die "$id is not the newest version of the card: revise $newest"
  [ "$(printf '%s' "$view" | jq -r '.withdrawn_reason == null')" = true ] \
    || die "$id is withdrawn: open a new card"
  [ "$(printf '%s' "$view" | jq '.card != null')" = true ] \
    || die "$id has no card to revise: open a new one with --revises $id#KEY"
  waiting=$(talk_facts "$root" | jq -r '.waiting | join(", ")') || exit 1
  [ -z "$waiting" ] || [ -n "$re" ] \
    || die "the captain wrote on this card and waits (message $waiting): answer with --re <number> --say <text>"
  if [ -n "$re" ]; then
    [ "$(talk_line "$root" "$re" | jq -r '.who')" = owner ] \
      || die "message $re is no message of the captain on this card"
  fi
  # A message that is out says so, before what its unfinished close looks like.
  local out
  out=$(text_is_out "$views" "$view") || exit 1
  [ -z "$out" ] || die "$out"
  keys=$(live_keys "$view") || exit 1
  [ "$keys" != '[]' ] || die "the call of this card is closed: open a new card"
  NEXT_KEYS=$keys NEXT_CHANGES=$changes NEXT_LINES=$lines NEXT_TITLE=$title
  REVISION=$(jq -n -c --arg of "$id" --arg call "$digest" '{of: $of, from: $of, call: $call}')
  REFUSE_UNCHANGED=1
  revise_record "$view"
  finish_revision "$view" "$RECORD_ID" "$root" "$re" "$say"
}

# --- the steps of a message --------------------------------------------------
# The words go out once: `take-text` gives the approved ones to the leader and
# `drafted` or `sent` records what became of them. Until then no card asks to
# send them again.
# A new card may not ask about a message that is out.
text_is_out() {  # <derived-records> <view>
  jq -n -c --slurpfile views <(printf '%s' "$1") --slurpfile v <(printf '%s' "$2") \
    '{views: $views[0], gates: [$v[0].cards[].gate | select(. != null)], revised: [$v[0].id], allow: ""}' \
    | jq -r --arg mode text-out -f "$JQ_PROG" || die "could not check for a message that is out"
}

require_link() {  # <link>
  case "$1" in
    *[[:space:]]*) die "--link must be an https:// address" ;;
    https://?*) [ "${#1}" -le 2000 ] || die "--link is longer than 2000 characters" ;;
    *) die "--link must be an https:// address" ;;
  esac
}

# The words the captain approved on <view>: their own, else the card's.
approved_text() {  # <view>
  printf '%s' "$1" | jq -j '([.cards[] | .own_text // empty] | .[0]) // .card.message.text // ""'
}

message_view() {  # <derived-records> <id>
  local view
  view=$(one_of "$1" "$2")
  [ -n "$view" ] || die "no record $2 in this home"
  [ "$(printf '%s' "$view" | jq -r '.card.form // ""')" = words ] || die "$2 has no message"
  printf '%s' "$view"
}

cmd_take_text() {
  local id=${1:-} where='' cancel=0
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --not-sent) [ "$#" -ge 2 ] || usage; where=$2; cancel=1; shift ;;
      *) usage ;;
    esac
    shift
  done
  leader_only take-text
  require_id "$id"
  [ "$cancel" = 0 ] || one_line --not-sent "$where" 300
  hold_write_lock

  local views view root session at since epoch out rows task
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  view=$(message_view "$views" "$id") || exit 1
  talk_of "$views" "$id" || die "no record $id in this home"
  root=$TALK_ROOT
  session=${FM_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}
  out=$(printf '%s' "$view" | jq -r 'if .sent != null then "This message went out at \(.sent.at): \(.sent.link)." else "" end')
  at=$(printf '%s' "$view" | jq -r '.taken.at // ""')
  if [ "$cancel" = 1 ]; then
    [ -z "$out" ] || die "$out Nothing to cancel."
    [ -n "$at" ] || die "no text is out on $id"
    [ "$(printf '%s' "$views" | jq --arg mode drafted-since --arg id "$id" -f "$JQ_PROG")" = false ] \
      || die "a draft was saved from this text; it did not go out"
    epoch=$(fm_ask_iso_epoch "$(fm_ask_now)") || die "cannot read the current time"
    since=$(fm_ask_iso_epoch "$at") || die "cannot read when the text was taken"
    [ "$(printf '%s' "$view" | jq -r '.taken.session')" = "$session" ] || [ $((epoch - since)) -ge 900 ] \
      || die "another session took this text less than 15 minutes ago and may still be sending it"
    fm_ask_event "$ASK_STATE" "$id" text_not_sent where "$where" || die "could not record it on $id"
    code_line "$root" "$id" changed "Not sent. The leader looked in $where."
    printf 'NOT_SENT v1 %s\n' "$id"
    return 0
  fi
  [ "$id" = "$TALK_NEWEST" ] || die "$id is not the newest version of the card: $TALK_NEWEST"
  [ -z "$out" ] || die "$out"
  [ -z "$at" ] || die "The text was taken at $at. Look in the place first; when it was not sent: take-text $id --not-sent \"<where you looked>\""
  out=$(text_is_out "$views" "$view") || exit 1
  [ -z "$out" ] || die "$out"
  # Only a choice the card offers approves: another word was typed, not picked.
  case "$(printf '%s' "$view" \
    | jq -r '.cards[0] | .value as $v | if any(.options[]?; .value == $v) then $v else "" end')" in
    'save as a draft'|'send it for me') ;;
    *) die "the captain has not approved this text" ;;
  esac
  { [ "$(printf '%s' "$view" | jq -r '.withdrawn_reason == null')" = true ] && calls_current "$view"; } \
    || die "This call is closed. Nothing may be sent."
  rows=$(ask_rows) || die "could not read the backlog"
  for task in $(printf '%s' "$view" | jq -r '[.cards[].gate | select(. != null) | .task] | unique | .[]'); do
    out=$(gate_view "$view" "$task" "$rows" false | jq -r '
      if (.reworded | length) > 0
      then "\(.reworded | join(",")) is now held for another reason than this card asked about"
      else [.tasks[] | select(.now != .mode)
            | "\(.task) is now \(if .now == "release" then "a piece of work" else "a question" end), unlike when the card asked"]
        | .[0] // ""
      end') || die "could not read gate $task of $id"
    [ -z "$out" ] || die "$out. Nothing may be sent."
  done
  out=$(talk_facts "$root" | jq -r '.waiting[0] // ""') || exit 1
  if [ -n "$out" ]; then
    talk_line "$root" "$out" | jq -r '"message \(.seq): \(.text // "")", (.on[]? | "on \(.where): \(.text)")' >&2
    die "Answer it first: fm-captain-ask.sh say $id --re $out -"
  fi
  fm_ask_event "$ASK_STATE" "$id" text_taken session "$session" || die "could not record it on $id"
  # Beside the text, never in it: stdout is what goes out.
  printf '%s' "$view" | jq -r '.cards[0].note // empty
    | "fm-captain-ask: the captain added a note to this answer: " + gsub("[\u0001-\u001f\u007f-\u009f]"; " ")' >&2
  approved_text "$view"
}

cmd_drafted() {
  local id=${1:-} link=''
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --link) [ "$#" -ge 2 ] || usage; link=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  leader_only drafted
  require_id "$id"
  require_link "$link"
  hold_write_lock

  local views view root digest made keys line out
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  view=$(message_view "$views" "$id") || exit 1
  talk_of "$views" "$id" || die "no record $id in this home"
  root=$TALK_ROOT
  line="Draft saved: $link Press \"I sent it\" after you send it."
  digest=$(call_digest "$(jq -n -c --arg of "$id" --arg link "$link" '{cmd: "drafted", $of, $link}')") || exit 1
  made=$(made_by "$views" "$digest")
  if [ -n "$made" ]; then
    ensure_opened "$made"
    code_line "$root" "$made" draft "$line"
    print_recorded "$made"
    return 0
  fi
  [ "$id" = "$TALK_NEWEST" ] || die "$id is not the newest version of the card: $TALK_NEWEST"
  [ "$(printf '%s' "$view" | jq -r '.card.message.draft == null')" = true ] || die "$id has a draft already"
  [ "$(printf '%s' "$view" | jq -r '.sent == null and .taken != null')" = true ] \
    || die "no text is out on $id: get it with fm-captain-ask.sh take-text $id first"
  [ "$(printf '%s' "$view" | jq -r '.withdrawn_reason == null')" = true ] || die "$id is withdrawn"
  keys=$(live_keys "$view") || exit 1
  [ "$keys" != '[]' ] || die "This call is closed."
  NEXT_KEYS=$keys
  NEXT_CHANGES=$(approved_text "$view" | jq -R -s -c '{message: {text: .}}') || die "could not read the message"
  NEXT_DRAFT=$link
  REVISION=$(jq -n -c --arg of "$id" --arg call "$digest" '{of: $of, from: $of, call: $call}')
  TEXT_OUT_ALLOW=$id
  revise_record "$view"
  code_line "$root" "$RECORD_ID" draft "$line"
}

cmd_sent() {
  local id=${1:-} link=''
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --link) [ "$#" -ge 2 ] || usage; link=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  leader_only sent
  require_id "$id"
  hold_write_lock

  local views view rows task gate changed other why key leave STATUS=0 CLOSED=''
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  view=$(message_view "$views" "$id") || exit 1
  if [ "$(printf '%s' "$view" | jq -r '.sent == null')" = true ]; then
    [ "$(printf '%s' "$view" | jq -r '.ever_taken')" = true ] \
      || die "no text was taken from $id: nothing to record as sent"
    [ "$(printf '%s' "$view" | jq -r '.cards[0].value // ""')" = 'send it for me' ] \
      || die "the captain did not say send it for me on $id"
    require_link "$link"
    fm_ask_event "$ASK_STATE" "$id" sent link "$link" || die "could not record it on $id"
  fi
  rows=$(ask_rows) || die "recorded it as sent, but could not read the backlog; run the same command again"
  for task in $(printf '%s' "$view" | jq -r '[.cards[].gate | select(. != null) | .task] | unique | .[]'); do
    gate=$(gate_view "$view" "$task" "$rows" false) || die "could not read gate $task of $id"
    # The message is out either way. A call that asks something else now, or
    # holds work that did not before, is not closed by it; the others are.
    changed=$(printf '%s' "$gate" | jq -r --argjson closed "$(printf '%s' "$view" | jq -c '.closed_tasks')" '
      def open: . as $t | $closed | index($t) == null;
      [(.reworded[] | select(open)
        | {task: ., why: "is now held for another reason than the card asked about"}),
       (.tasks[] | select((.task | open) and .now != .mode)
        | {task, why: "is now \(if .now == "release" then "a piece of work" else "a question" end)"})]
      | unique_by(.task)[] | [.task, .why] | join("\u001f")') \
      || die "could not read gate $task of $id"
    key=$(printf '%s' "$view" | jq -r --arg t "$task" \
      '[.cards[] | select(.gate != null and .gate.task == $t) | .key] | .[0]') || die "could not read $id"
    leave=''
    while IFS=$'\037' read -r other why; do
      [ -n "$other" ] || continue
      printf 'gate %s: not closed (%s %s); the link is recorded and the call stays held. Open a new card on it (--revises %s#%s keeps the talk), or answer it with bin/fm-captain-hold.sh answer\n' \
        "$other" "$other" "$why" "$id" "$key" >&2
      leave+=$other$'\n'
      STATUS=1
    done <<EOF
$changed
EOF
    close_gate "$id" "$view" "$gate" 1 false "$leave"
  done
  answered_line "$id" "$CLOSED"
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
  hold_write_lock
  local id=$ARG_ID rows gate work STATUS=0 CLOSED=''
  gate_of "$id" "$ARG_TASK"
  rows=$(ask_rows) || die "could not read the backlog"
  gate=$(gate_view "$GATE_VIEW" "$GATE_TASK" "$rows" false) || die "could not read gate $GATE_TASK of $id"
  ! printf '%s' "$GATE_VIEW" | jq -e --arg t "$GATE_TASK" \
    '.card.form == "you" and any(.cards[]; .gate != null and .gate.task == $t and .value == "I am stuck")' >/dev/null \
    || die "the captain is stuck on gate $GATE_TASK: help, then open the next version of the card"
  # A message that is owed is not closed past. Once it is out, the rules below hold.
  local owed
  owed=$(printf '%s' "$GATE_VIEW" | jq -r --arg t "$GATE_TASK" '
    if .card.form != "words" or .sent != null then ""
    else [.cards[] | select(.gate != null and .gate.task == $t)] | .[0] // {} | .value as $v
      | if $v != "save as a draft" and $v != "send it for me" then ""
        elif any(.options[]?; .value == $v) then $v else "typed \(.key)" end
    end') || die "could not read $id"
  case "$owed" in
    'save as a draft') die "the captain asked for a draft: take-text, save it, then fm-captain-ask.sh drafted $id --link <address>" ;;
    'send it for me') die "the captain asked you to send it: take-text, send it, then fm-captain-ask.sh sent $id --link <address>" ;;
    'typed '*) die "the captain typed a choice that card $id does not offer, so nothing is approved: open a new words card with --revises $id#${owed#typed } so they can press it" ;;
  esac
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
  if [ "$ARG_NOSTART" = 0 ]; then
    local views stale
    views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
    stale=$(stale_words "$views" "$id" "$GATE_TASK" 0) || exit 1
    [ -z "$stale" ] \
      || die "the captain wrote again after the words that answered $stale: the captain presses the button"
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

# Hold a closed task of a card for the captain again: a piece of work still
# open under its own row, a finished one under a new one. Records the row on
# <id>, sets BROUGHT to it and returns 1 when it could not be held.
bring_task() {  # <id> <view> <gate-task> <task> <rows>
  local id=$1 view=$2 gate_task=$3 task=$4 rows=$5 row state reason new stored title repo
  BROUGHT=''
  row=$(printf '%s' "$rows" | jq -c --arg t "$task" '[.[] | select(.id == $t)] | .[0] // {}')
  state=$(printf '%s' "$row" | jq -r '.state // "done"')
  reason=$(printf '%s' "$view" | jq -r --arg t "$gate_task" --arg id "$id" '
    def flat: gsub("\\s+"; " ");
    ([.cards[] | select(.gate != null and .gate.task == $t)
      | "\(.question) - recorded answer: \(.value)"] | join("; ")) as $asked
    | "Brought back after a wrong close. \($asked). Captain wrote: \((.replies | last // "") | flat | .[0:600]) (record \($id))"')
  local hold_args
  if [ "$state" = "done" ]; then
    # A run cut after the hold and before its event left the new row behind,
    # unless it was held for something else since.
    new=$(printf '%s' "$rows" | jq -r --arg t "$task" --arg by "(record $id)" \
      '[.[] | select(.captain and .origin == $t and (.id | startswith($t + "-back"))
                     and ((.reason // "") | endswith($by))) | .id] | .[0] // empty')
    if [ -n "$new" ]; then
      fm_ask_event "$ASK_STATE" "$id" brought_back task "$task" new "$new" \
        || die "$new is held but could not be recorded on $id"
      BROUGHT=$new
      return 0
    fi
    new=$(back_id "$task") || die "no free id to bring $task back under"
    # What `open` kept of the row stands in for one that has been archived.
    stored=$(printf '%s' "$view" | jq -c --arg t "$task" \
      '[.cards[].gate | select(. != null) | ., (.also[]?) | select(.task == $t)] | .[0] // {}')
    title=$(printf '%s' "$row" | jq -r 'if .cut then empty else .title // empty end')
    [ -n "$title" ] || title=$(printf '%s' "$stored" | jq -r '.title // empty')
    [ -n "$title" ] || title=$(printf '%s' "$view" | jq -r --arg t "$gate_task" \
      '[.cards[] | select(.gate != null and .gate.task == $t) | .question] | .[0][0:80]')
    repo=$(printf '%s' "$row" | jq -r '.repo // empty')
    [ -n "$repo" ] || repo=$(printf '%s' "$stored" | jq -r '.repo // empty')
    hold_args=(hold "$new" --title "$title" --reason "$reason" --origin "$task")
    [ -z "$repo" ] || hold_args+=(--repo "$repo")
  else
    new=$task
    hold_args=(hold "$task" --reason "$reason")
    [ ! -f "$ASK_STATE/$task.meta" ] \
      || printf 'fm-captain-ask: warning: a worker already runs %s; stop or steer it\n' "$task" >&2
  fi
  hold_in_home "${hold_args[@]}" </dev/null >/dev/null || return 1
  fm_ask_event "$ASK_STATE" "$id" brought_back task "$task" new "$new" \
    || die "held $new but could not record it on $id"
  BROUGHT=$new
}

# Hand a note to whoever wrote a card: its worker while it runs, else the leader.
tell_author() {  # <view> <note> <request-id>
  local task out
  task=$(printf '%s' "$1" | jq -r 'if .writer.role == "worker" then .writer.task_id // "" else "" end')
  case "$task" in *[!A-Za-z0-9._-]*) task='' ;; esac
  if [ -n "$task" ] && [ -f "$ASK_STATE/$task.meta" ]; then
    out=$(printf '%s' "$2" | run_in_home "$SCRIPT_DIR/fm-send.sh" "$task" --once --json 2>/dev/null) \
      && [ -n "$(printf '%s\n' "$out" | jq -R -r 'fromjson? | .recorded // empty')" ] && return 0
  fi
  printf '%s' "$2" | run_in_home "$SCRIPT_DIR/fm-inbox.sh" note --request-id "$3" --json - >/dev/null 2>&1
}

# What "not what I meant" on <key> of <of> is made from (mode taken-back).
taken_back_of() {  # <records> <of> <key> <newest>
  printf '%s' "$1" | jq -c --arg mode taken-back --arg of "$2" --arg key "$3" --arg newest "$4" -f "$JQ_PROG" \
    || die "could not read the card"
}

# "Not what I meant": the calls of one answer are open again, and the whole card
# gets one new version with that question open.
bring_back_card() {  # <id> <key> <json 0|1>
  local id=$1 key=$2 json=$3 views view root made digest newest base taken was live gate
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  view=$(one_of "$views" "$id")
  [ -n "$view" ] || die "no record $id in this home"
  [ "$(printf '%s' "$view" | jq '.card != null')" = true ] \
    || die "$id has no card to make again: use bring-back $id --gate <task-id>"
  [ "$(printf '%s' "$view" | jq --arg k "$key" 'any(.cards[]; .key == $k and .value != null and .gate != null)')" = true ] \
    || die "$key of $id has no answer on a gate to take back"
  talk_of "$views" "$id" || die "no record $id in this home"
  root=$TALK_ROOT
  newest=$TALK_NEWEST
  digest=$(call_digest "$(jq -n -c --arg of "$id" --arg key "$key" '{cmd: "bring-back", $of, $key}')") || exit 1
  made=$(made_by "$views" "$digest")
  # A repeat only finishes what it made, also after that card was answered.
  if [ -n "$made" ]; then
    ensure_opened "$made"
    finish_taken_back "$views" "$made" "$root" "$json"
    return 0
  fi

  # The newest version asks about the key on the row it has now; the answered
  # record stands in for one it no longer carries.
  base=$(one_of "$views" "$newest")
  [ "$(printf '%s' "$base" | jq '.card != null')" = true ] \
    || die "$newest, the newest version, has no card: use bring-back $id --gate <task-id>"
  [ "$(printf '%s' "$base" | jq -r '.withdrawn_reason == null')" = true ] || die "$newest is withdrawn: open a new card"
  taken=$(taken_back_of "$views" "$id" "$key" "$newest") || exit 1
  gate=$(printf '%s' "$taken" | jq -r '.gate')
  was=$(printf '%s' "$taken" | jq -r '.was')
  base=$(printf '%s' "$taken" | jq -c '.base')
  live=$(printf '%s' "$taken" | jq -r '.live | join(", ")')
  [ -z "$live" ] \
    || die "$live on $newest is another question by now, and one card cannot hold both: use bring-back $id --gate $(printf '%s' "$view" | jq -r --arg k "$key" '.cards[] | select(.key == $k) | .gate.task'), then open a new card on it"
  local out
  out=$(text_is_out "$views" "$base") || exit 1
  [ -z "$out" ] || die "$out"

  local rows closed task tasks map='{}' new row card
  rows=$(ask_rows) || die "could not read the backlog"
  closed=$(printf '%s' "$views" | jq -r --arg ids "$TALK_IDS" \
    '($ids | split("\n")) as $t | [.[] | select(.id as $i | any($t[]; . == $i)) | (.closed_tasks - .dealt)[]] | unique | .[]')
  tasks=$(printf '%s' "$base" | jq -r --arg t "$gate" \
    '[.cards[] | select(.gate != null and .gate.task == $t) | .gate.also[]?.task] + [$t] | unique | .[]')
  row=$(printf '%s' "$rows" | jq -r --arg t "$gate" '[.[] | select(.id == $t) | .state] | .[0] // "done"')
  if [ "$row" = "done" ] && [ "$(printf '%s' "$base" | jq --arg t "$gate" \
      'any(.cards[]; .gate != null and .gate.task == $t and .gate.mode == "release")')" = true ]; then
    die "the work of $gate is finished: bring it back with --gate, and open a new card for it"
  fi
  # Also when the call itself is closed: work it names with --also can be held anew.
  same_question "$base" "$gate" "$rows" "(record $id)"
  # Every record of this card, also one that keeps another talk.
  card=$(printf '%s' "$views" | jq -c --arg mode lineage --arg id "$id" --arg to "$newest" -f "$JQ_PROG") \
    || die "could not read the card"
  local keys others
  others=$(printf '%s' "$base" | jq -c --arg t "$gate" '.cards |= map(select((.gate.task // "") != $t))')
  keys=$(live_keys "$others" leave) || exit 1
  for task in $tasks; do
    case $'\n'"$closed"$'\n' in
      *$'\n'"$task"$'\n'*) ;;
      *) ! hold_in_home open "$task" </dev/null >/dev/null 2>&1 || continue ;;
    esac
    new=$(printf '%s' "$views" | jq -r --arg ids "$TALK_IDS" --arg t "$task" \
      '($ids | split("\n")) as $v | [.[] | select(.id as $i | any($v[]; . == $i)) | .brought_back[]? | select(.task == $t) | .new] | last // ""')
    if [ -z "$new" ] || ! hold_in_home open "$new" </dev/null >/dev/null 2>&1; then
      if hold_in_home open "$task" </dev/null >/dev/null 2>&1; then
        new=$task
      else
        bring_task "$id" "$base" "$gate" "$task" "$rows" || die "could not hold $task again"
        new=$BROUGHT
      fi
    elif [ "$new" != "$task" ]; then
      # The row still says which card brought it back, or it asks something else.
      printf '%s' "$views" | jq -e --slurpfile rows <(printf '%s' "$rows") --arg t "$new" '
        [.[] | select(any(.brought_back[]?; .new == $t)) | "(record \(.id))"] as $ours
        | any($rows[0][]; .id == $t and ((.reason // "") as $why | any($ours[]; . as $by | $why | endswith($by))))' \
        >/dev/null || die "$new is now held for another reason than this card asked about: open a new card"
    fi
    map=$(printf '%s' "$map" | jq -c --arg t "$task" --arg n "$new" '. + {($t): $n}')
  done

  # Every question that is still live, and those of the gate taken back.
  local mine had others_keys renamed k free value
  keys=$(printf '%s' "$base" | jq -c --arg t "$gate" --argjson live "$keys" \
    '[.cards[] | .key as $k | select((.gate.task // "") == $t or any($live[]; . == $k)) | $k]')
  # A key another card took since gets a free one, never one a question of this
  # card had, in any of its records.
  had=$(printf '%s' "$card" | jq -c '.keys') || die "could not read the card"
  others_keys=$(printf '%s' "$views" | jq -c --arg ids "$TALK_IDS" \
    '($ids | split("\n")) as $t | [.[] | select(.id as $i | any($t[]; . == $i) | not) | .cards[]? | select(.matchable) | .key] | unique')
  renamed='{}'
  for k in $(printf '%s' "$keys" | jq -r --argjson taken "$others_keys" '.[] | select(. as $k | any($taken[]; . == $k))'); do
    mine=$(printf '%s' "$had" | jq -c --argjson r "$renamed" '. + [$r[]]')
    free=$(printf '%s' "$views" | jq -c --argjson mine "$mine" '. + [{cards: [$mine[] | {key: ., matchable: true}]}]' \
      | jq -r --arg mode free --argjson n 1 -f "$JQ_PROG") || die "could not find a free key"
    [ -n "$free" ] || die "no free key for $k"
    renamed=$(printf '%s' "$renamed" | jq -c --arg k "$k" --arg f "$free" '. + {($k): $f}')
  done
  local new_key new_gate
  new_key=$(printf '%s' "$renamed" | jq -r --arg k "$was" '.[$k] // $k')
  new_gate=$(printf '%s' "$map" | jq -r --arg t "$gate" '.[$t] // $t')
  value=$(printf '%s' "$view" | jq -r --arg k "$key" '.cards[] | select(.key == $k) | .value')

  NEXT_KEYS=$keys NEXT_TASKS=$map NEXT_RENAME=$renamed NEXT_ALL=true
  NEXT_SKIP=$(jq -n -c --arg k "$was" '[$k]')
  # `renamed` is written down: `revises` is sorted by key, so its order does not
  # pair with the cards of the new record.
  REVISION=$(jq -n -c --arg of "$id" --arg from "$newest" --arg call "$digest" --arg key "$key" --arg now "$new_key" \
      --arg was "$was" --arg gate "$new_gate" --arg task "$gate" --arg value "$value" --argjson renamed "$renamed" \
      '{of: $of, from: $from, call: $call, renamed: $renamed,
        taken_back: {key: $key, was: $was, now: $now, gate: $gate, task: $task, value: $value}}')
  revise_record "$base" >/dev/null
  views=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  finish_taken_back "$views" "$RECORD_ID" "$root" "$json"
}

# What follows the new version of a card that took an answer back, each part
# only where it is not there yet: the answers that go along, the row it was
# brought back under, the line in the talk and the note to the author.
finish_taken_back() {  # <records> <new-id> <root> <json 0|1>
  local views=$1 made=$2 root=$3 json=$4 record of from key was now gate task value view base line
  record=$(one_of "$views" "$made")
  IFS=$'\037' read -r of from key was now gate task value <<EOF
$(printf '%s' "$record" | jq -r '.revision | [.of, .from, .taken_back.key, (.taken_back.was // .taken_back.key),
    .taken_back.now, .taken_back.gate, .taken_back.task, .taken_back.value] | join("\u001f")')
EOF
  view=$(one_of "$views" "$of")
  base=$(taken_back_of "$views" "$of" "$key" "$from" | jq -c '.base') || die "could not read the card"
  NEXT_ALL=true
  NEXT_SKIP=$(jq -n -c --arg k "$was" '[$k]')
  NEXT_RENAME=$(printf '%s' "$record" | jq -c '.revision.renamed // {}') || die "could not read $made"
  carry_answers "$base" "$made"
  close_complete "$made" >&2 || true
  if [ "$(printf '%s' "$view" | jq --arg r "$made" 'any(.brought_back[]?; .record == $r)')" != true ]; then
    fm_ask_event "$ASK_STATE" "$of" brought_back task "$task" new "$gate" key "$key" record "$made" \
      || die "could not record the new card on $of"
  fi
  line="Taken back: $key = $value"
  [ "$now" = "$key" ] || line="$line (now $now)"
  code_line "$root" "$made" taken-back "$line"
  tell_author "$view" "Taken back: $key = $value was not what the captain meant. Stop acting on it. Undo what can be undone, and say on the card what was already done.
(Card \"$(printf '%s' "$record" | jq -r '.title')\", now $made.)" "card-taken-back-$made" \
    || printf 'fm-captain-ask: could not tell the author of the card; tell them yourself\n' >&2
  if [ "$json" = 1 ]; then
    jq -n -c --arg id "$made" --arg gate "$gate" '{id: $id, gate: $gate}'
  else
    printf 'BROUGHT_BACK v1 %s gate=%s\n' "$made" "$gate"
  fi
}

cmd_bring_back() {
  local id=${1:-} task='' key='' card=0 json=0
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --gate) [ "$#" -ge 2 ] || usage; task=$2; shift ;;
      --key) [ "$#" -ge 2 ] || usage; key=$2; shift ;;
      --card) card=1 ;;
      --json) json=1 ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  if [ "$card" = 1 ]; then
    case "$key" in [A-Z][0-9]|[A-Z][0-9][0-9]) ;; *) usage ;; esac
    [ -z "$task" ] || usage
  else
    { [ -n "$task" ] && [ -z "$key" ] && [ "$json" = 0 ]; } || usage
    require_task_slug "$task" --gate
  fi
  leader_only bring-back
  hold_write_lock
  if [ "$card" = 1 ]; then
    bring_back_card "$id" "$key" "$json"
    return
  fi

  local rows gate closed prior STATUS=0 done_any=0
  gate_of "$id" "$task"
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
    if bring_task "$id" "$GATE_VIEW" "$GATE_TASK" "$task" "$rows"; then
      printf '%s\n' "$BROUGHT"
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
  revise) cmd_revise "$@" ;;
  take-text) cmd_take_text "$@" ;;
  drafted) cmd_drafted "$@" ;;
  sent) cmd_sent "$@" ;;
  say) cmd_say "$@" ;;
  waiting) cmd_waiting "$@" ;;
  guide-notes) cmd_guide_notes "$@" ;;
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
