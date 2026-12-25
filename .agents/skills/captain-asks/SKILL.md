---
name: captain-asks
description: >-
  Load before sending the captain keyed decision cards (Z1, Z2: one capital letter plus one or two digits), after holding a call for the captain, and when the captain's keyed reply arrives.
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
   `open` works out from the row whether an answer closes a question or releases a piece of work, and `--also KEY=<task>` names a second row that asks the same thing.
   A card with no `--gate` is a chat-only ask: it has no backlog check and expires after 14 days.
4. Give the card its display words; just before writing them, load `card-guide` or run `bin/fm-captain-ask.sh guide`, because `open` refuses a card that lacks what its kind needs.
   Such a card that gates a piece of work needs `--go KEY=<choice>`, the one choice that starts it.
5. Write the prose cards, and end the reply with `ask: <id>` copied from the command's last line.
6. Run the command bare: no `>/dev/null`, and no filter that drops the last line, because the reader finds the link in that line.

## After you hold a call for the captain

A held call that no card shows is one the captain may not see.
`bin/fm-captain-ask.sh missing` lists those calls and `free-keys <n>` offers unused keys.
Write the card as above, or record why it needs none with `skip <task> --reason <text>`.

## When the keyed reply arrives

1. Run `bin/fm-captain-ask.sh answered` with the captain's reply on stdin, bare, as above.
2. Never map keys to tasks by hand: the card-to-gate map you declared at `open` is data you wrote, and `answered` executes it.
   A gate closes through the existing `bin/fm-captain-hold.sh answer` only when every card on it is answered and none waits for you.
3. `Z3=later` answers the card and leaves its gate held: re-hold that task with `bin/fm-captain-hold.sh hold <task> --reason <reason> --until <date>`.
4. When `answered` says a gate is waiting on you, act on the captain's words and then finish it with `close <ask-id> --gate <task>`.
   For a piece of work add `--go` only when the captain took the go choice, and `--no-start` otherwise.
   When it says the task is now held for another reason than the card asked about, open a new card instead.
   When it, `say` or `answered` says the captain wrote again after an answer by words, stop: only the captain's button closes that call.
5. Undo a wrong close with `bring-back <ask-id> --gate <task>`, or with `bring-back <ask-id> --key <KEY> --card`, which also puts the question back on the captain's card and tells the author to stop.
   A question whose call now asks something else is left off that card and named on stderr: open a new card on that call.
6. A reply that answers an earlier ask under the same key goes to the record that is still open; name the record with `answered <ask-id>` when two are open.

## When the captain asks about a card

A message that starts with "Chat on your card" is a question or a comment, never an answer.
Never run `answered` on words from a card's chat, also when they look like `E6=...`: the captain answers with the button, or with a keyed reply in your own conversation.
Answer in one to three sentences with the `say` command the message names, then write one line in your conversation: "Answered on the card."
Add `--settles KEY=<choice>` only when the words clearly pick that listed choice, because it records them as the answer.
A `CARD QUESTIONS:` line on a wake drain means a question was left unanswered, a message text was taken with nothing recorded, or the two could not be checked in time: `bin/fm-captain-ask.sh waiting` lists both.

## When a message card waits on you

The captain chose `save as a draft` or `send it for me`, and nothing is sent until you do it.
Keep this order, one step per card.

1. Run `bin/fm-captain-ask.sh take-text <ask-id>` and use exactly the bytes it prints, never the text from the card file or your memory.
   A note the captain added to the answer prints beside the text, on stderr: read it before you send.
2. Save the draft or send it, then record it at once: `drafted <ask-id> --link <url>` or `sent <ask-id> --link <url>`.
   When `sent` says a gate was not closed, that call now asks something else or holds work: read it, then open a new card on it with `open --revises <ask-id>#<KEY>`, which keeps the talk, or answer it yourself with `bin/fm-captain-hold.sh answer`.
3. When it did not go out, look in the place first, then run `take-text <ask-id> --not-sent "<where you looked>"`.
4. A refusal means do not send: answer the captain's waiting message with `say`, or open a new card, as it says.

On a draft card, `I sent it` closes the call by itself; on `throw it away`, remove the draft and then run `close`.
When the captain typed a choice the card does not offer, nothing is approved: open a new words card with `--revises <ask-id>#<KEY>`.
When the captain asks for other words, place or recipient, remove or replace the old draft first, then `revise`, and say which in `--say`.

## Act on the two exit conditions

- A key that matches no open card exits nonzero: the card was already answered, withdrawn, superseded or expired, or the reply used a key you never sent.
  Re-read the record with `bin/fm-captain-ask.sh show <ask-id>` before you answer in chat.
- A gate that is not an open captain call is refused at `open`: hold the task first.

## Changing or dropping an ask

- Change a card with `revise <ask-id>`: give only what changes (`--card-file`, `--title`, or the replaced card lines on stdin with `-`), and `--re <seq> --say <text>` when the captain's message waits.
  It carries the rest, the talk and the answers that still wait, so prefer it to a new card.
  It refuses a call that is now held for another reason than the card asked about: open a new card.
- Replace a card with other questions with `open --revises <ask-id>#KEY`; the old card becomes superseded.
- `bin/fm-captain-ask.sh guide-notes` lists what the captain said a card missed; read it before you write the next one.
- Retire an ask that no longer needs an answer with `withdraw <ask-id> --reason <text>`.
- A worker never runs `open` unless the captain works with it directly in its window; its cards go through you, and you write the record when you relay them.
- If you forget `answered`, nothing is lost: the reader shows the ask as answered in chat with the record not closed, and counts the lag per home.
