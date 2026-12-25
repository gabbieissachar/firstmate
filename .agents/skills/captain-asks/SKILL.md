---
name: captain-asks
description: >-
  Load before sending the captain keyed decision cards (Z1, Z2: one capital letter plus one or two digits) and when the captain's keyed reply arrives.
user-invocable: false
metadata:
  internal: true
---

# Keyed asks to the captain are typed records

A leader that sends the captain keyed cards writes one typed record first and records the keyed reply when it arrives.
The record lets the reader link an ask to its answer by content instead of guessing from prose.
It is additive: write the prose cards exactly as before, including the `Reply with keyed answers:` line.
`bin/fm-captain-ask.sh --help` owns the grammar, the record schema and the lifecycle; `docs/captain-asks.md` is the maintainer overview.

## Before you send cards

1. Hold the task each card gates with `bin/fm-captain-hold.sh hold`, one held task per real gate; several cards may gate one task (`captain-hold-lifecycle` owns that rule).
2. Use a fresh letter for each group of cards, so a key never means two things at once.
3. Write the cards on stdin, one per line, as `KEY | question | choice* | choice -- note`, where a trailing `*` marks the recommended choice, and run `bin/fm-captain-ask.sh open --title <text>` once for the whole ask, with one `--gate KEY=<task>` for each gated card.
   A gate may end `:release` when the answer frees held work instead of closing a question.
   A card with no `--gate` is a chat-only ask: it has no backlog check and expires after 14 days.
4. Write the prose cards, and end the reply with `ask: <id>` copied from the command's last line.
5. Run the command bare: no `>/dev/null`, and no filter that drops the last line, because the reader finds the link in that line.

## When the keyed reply arrives

1. Run `bin/fm-captain-ask.sh answered` with the captain's reply on stdin, bare, as above.
2. Never map keys to tasks by hand: the card-to-gate map you declared at `open` is data you wrote, and `answered` executes it.
   A gate closes through the existing `bin/fm-captain-hold.sh answer` only when every card on it is answered.
3. `Z3=later` answers the card and leaves its gate held: re-hold that task with `bin/fm-captain-hold.sh hold <task> --reason <reason> --until <date>`.
4. A reply that answers an earlier ask under the same key goes to the record that is still open; name the record with `answered <ask-id>` when two are open.

## Act on the two exit conditions

- A key that matches no open card exits nonzero: the card was already answered, withdrawn, superseded or expired, or the reply used a key you never sent.
  Re-read the record with `bin/fm-captain-ask.sh show <ask-id>` before you answer in chat.
- A gate that is not an open captain call is refused at `open`: hold the task first.

## Changing or dropping an ask

- Replace a card with `open --revises <ask-id>#KEY`; the old card becomes superseded.
- Retire an ask that no longer needs an answer with `withdraw <ask-id> --reason <text>`.
- A worker never runs `open` unless the captain works with it directly in its window; its cards go through you, and you write the record when you relay them.
- A worker never runs `answered`, captain-driven or not: it puts the captain's words in its report and you record them.
- If you forget `answered`, nothing is lost: the reader shows the ask as answered in chat with the record not closed, and counts the lag per home.
