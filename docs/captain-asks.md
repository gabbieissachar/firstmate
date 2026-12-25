# Typed asks to the captain

A typed ask is a small record that a leader writes before it sends the captain keyed cards, plus a second call when the keyed reply arrives.
`bin/fm-captain-ask.sh` owns the grammar, the schema `fm-ask.v1` and the lifecycle in its header, and `.agents/skills/captain-asks/SKILL.md` is the leader-facing rule.
This page records how the pieces fit and where each early design choice can be changed.

## Pieces

- **Record and events.**
  One immutable JSON file and one append-only events file per ask, under the writing home's `state/ask-records/`.
  Current state is derived at read time from the file, its events, newer records and, on request, the backlog; it is never stored.
  The optional `card` object holds the words a surface shows for the call.
- **Gate close.**
  A held task is one real gate, and the record owns the cards.
  `answered` closes a gate through the existing `bin/fm-captain-hold.sh answer` only when every card on it is answered, so the keyed intake of `fm-captain-hold.sh answers` is unchanged.
  The kind of the row decides what an answer does, so an answer never marks unfinished work as done, and work starts from a card only on the choice marked as its go.
  An answer that does not settle a gate is recorded and waits for the leader, who finishes it with `close`, and `bring-back` undoes a wrong close.
  A card also keeps what its row was held for, so an answer never settles a question the call has since been re-held with.
  Every command that writes a record or an answer takes the home's one write lock, so an answer and a new version cannot cross.
- **Kinds of card.**
  A card has one of seven kinds, and one map in `bin/fm-captain-ask.jq` owns what each must hold, so `open`, `template` and the card as text cannot disagree.
  Code writes the choices of `settled`, `words`, `live` and `you`; a choice that waits is recorded and leaves its call held for the leader.
  `open` refuses only what it can check by shape or count, never wording; the judgement is in the `card-guide` skill, which `guide` prints for a writer in another repository.
  A `words` card can be drawn with `--dry-run` but not opened yet.
- **New versions.**
  A record is never edited: `revise` writes the next one from the newest, carries the answers that still wait for another question, and lets code say what changed.
  `bring-back <id> --key K --card` is the same step after a wrong answer: the whole card comes back as one live version with that question open, and its author is told to stop.
- **Steps of a message.**
  The approved words leave the record once, through `take-text`, and what happened next is recorded with `drafted`, `sent` or `take-text --not-sent`.
  While a text is out nothing else may ask to send it, and a sent message is never asked about again.
  The captain's own wording travels in the answer's event, so the leader sends what the captain read.
- **Chat on a card.**
  The captain's question about a card is kept as `chat` lines in the events file of the card's first record, and a newer version keeps the same talk.
  It goes to the task inbox of a worker that still runs, else to the leader's notes, never into a tab, and it is never an answer.
  `say` answers it, and settles only a plain question from the captain's own words; `waiting` and one wake-drain line catch a question nobody answered.
  They also catch a message text taken with nothing recorded since, and `guide-notes` lists what the captain said a card missed.
- **Earlier answers.**
  `before` shows what the captain already answered on the same work, and `open` refuses the same question from the last 30 days unless `--again` says why.
- **Calls with no card.**
  `missing` lists the held calls that no live card shows, and `skip` sets one aside until it is held anew.
  A home with [`config/call-records`](configuration.md#call-records-configcall-records) is told about them when it holds a call and on every wake drain.
- **Linkage.**
  `open` and `answered` end with a self-describing last line (`ASK_RECORD v1 ...`, `ASK_ANSWERED v1 ...`) carrying the record id and sha, so a reader links a record to its exchange by content and never by time.
- **Wake marker.**
  `bin/fm-wake-drain.sh --ack-through` ends with `WAKE_ACK: nothing-new through=<N>` or `WAKE_ACK: news through=<N>` when it can say what the drain it follows found, and prints nothing when it cannot.
  The plain drain decides the verdict and keeps it in `state/.wake-drain-verdict.<actor>.<generation>`; the drain header owns the rule for what counts as news.
  The marker shares the in-band line grammar of the ask lines but has no record and no lifecycle.
- **Integrity.**
  A record carries the writer's session, role and a sha-256 prefix that `check` recomputes.
  Nothing in a record names where an answer goes, and closing goes only through the guarded `answer` path of the home that owns the task, so a forged record can at worst show a misleading sheet.
- **Structured calls.**
  A call's question, choices, recommended choice and report link are the card's fields and the ask's `origin.report`, and each call is closed as it is answered while the rest stay held.
  A board that shows calls reads these records and does not add its own intake.

## Delivery to leaders

Leaders get the rule through the `captain-asks` skill, whose description loads it before cards are sent, after a call is held and when a keyed reply arrives, not through full text in an always-loaded file, because the startup memory budget has no room for it.
A file change reaches a running leader only at its next session start, so firstmate also sends each live leader a one-line steer.

## Early choices and where to change them

These six choices were taken on low confidence and are meant to be revisited after real use.
Each lives in one place.

| Choice | Where it lives |
| --- | --- |
| The record owns the cards and a gate closes once all its cards are answered | `cmd_answered` in `bin/fm-captain-ask.sh` and the `gate` mode of `bin/fm-captain-ask.jq` |
| The leader's `answered` call closes a record, with no prompt hook | the skill and `cmd_answered`; a hook would call the same command |
| A skill instead of full text in an always-loaded file | the `captain-asks` skill |
| The wake marker ships with the first slice | `print_ack_marker` and `drain_verdict_begin` in `bin/fm-wake-drain.sh` |
| Only leaders and captain-driven workers write records | the role check in `cmd_open` |
| The Firstmate half ships before the reader | not a code choice |

## Verification

`tests/fm-captain-ask.test.sh` covers a two-card gate, a partial reply, `later`, tampering, a key collision, a key that matches no open card, a gate that is not an open captain call, the worker rule, the derived states and `list --all-homes`.
It also covers the `card` object, duplicate rows, the go choice, `--choices-only`, `close`, `bring-back`, `missing`, `skip` and `free-keys`.
`tests/fm-captain-ask-card.test.sh` covers each kind and its refusals, the fixed choices, pictures, the size limit, earlier answers and the card as text.
`tests/fm-captain-ask-chat.test.sh` covers the chat: delivery to a leader and a worker, repeats after a cut, the refusals, `say`, words that settle, `waiting`, the drain line and the write lock.
It also covers what follows: `revise`, the steps of a message, the captain's own words, `bring-back --card` and `guide-notes`.
`tests/fm-captain-hold-lifecycle.test.sh` runs the card command that `hold` prints, and `tests/fm-wake-drain-open-decisions.test.sh` covers the drain's line for calls with no card.
`tests/fm-wake-drain-ack-marker.test.sh` covers the marker verdicts for the main and branch actors.
