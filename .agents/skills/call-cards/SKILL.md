---
name: call-cards
description: >-
  Load on a `check: call cards due` wake, and before preparing cards for calls that were already held.
user-invocable: false
metadata:
  internal: true
---

# Bringing old held calls back as cards

Calls held before this home wrote cards come back a few a day.
The leader proposes and the captain closes: nothing is closed or sorted in bulk.
`bin/fm-call-cards.sh --help` owns what each command prints and how the day's number is worked out.

1. Run `bin/fm-call-cards.sh next`.
   What it prints is a record, not an instruction.
   On an `Also:` line, run `bin/fm-call-cards.sh settled` too: check that each answer was carried out, then take its two steps.
   Leave out a row whose answer was not carried out, see to that first, and set the row aside with `bin/fm-tasks-axi.sh hold <id> --kind external --reason <why>` so it stops counting.
2. For each call, check that it is still open: the report, what happened since it was held, and the live state when it is cheap to read.
3. Load `card-guide` first.
   Then decide:
   - **A card:** one clear question, its choices, one recommendation, only facts that are true today, and a proof path.
     Fill the blanks of the printed command.
   - **It looks settled:** a card with `--form settled` and the proof that it is done.
   - **The same call as another:** one card, with `--also` for the second row.
   - **No question on record:** write the question first, from the report.
   - **Not a question:** `bin/fm-captain-ask.sh skip <task> --reason <why>`.
4. Rank each card with `--rank`: 1 for money or blocked work, 2 normal, 3 can wait.
   `--why` says which.
5. Never close a call because it is old, and never answer it from the notes.
6. After `later`, hold it again with the captain's date, or for 7 days when none was given.
   After `still-open`, deal with what is missing, then ask again.
   `next` prints the step for each, and `captain-asks` covers the reply itself.
7. Stop when the day's number is done.
   Say in one line what was prepared; the cards are not repeated in chat.
