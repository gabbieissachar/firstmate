---
name: card-guide
description: >-
  Load just before writing a card for the captain: any `fm-captain-ask.sh open` or `revise` with a `--form`.
user-invocable: false
metadata:
  internal: true
---

# Writing a card

The reader of a card did not follow the work and gives it one minute.

1. `fm-captain-ask.sh before <task>` prints what the captain already answered on this work. An answered question is not asked again.
2. The kind follows from what the captain has to do:
   `decision` answer one question. `compare` see choices side by side, or answer several questions. `work` start work.
   `settled` close what looks done. `words` approve a message. `live` a change to a live system. `you` do something only they can do.
3. `fm-captain-ask.sh template <kind>` prints the fields of that kind.
4. `open --dry-run` prints the card as the captain will read it. That text is read once, in full, before the card goes out.

What is true of a good card:

- The title is the question itself. It names the thing, never "decision needed".
- The advice is one sentence of at most 25 words, and it names the choice.
- "How serious" says low, medium or high, and why in a few words. "Notice" says what changes for the captain, also when that is nothing.
- Each choice says what it gets and what it gives up. A choice that gives up nothing is the only choice, and needs no card.
- The choice that keeps things as they are is marked `now`.
- Choices that differ in two or more qualities have a trade-off table. It uses the fewest qualities that show the difference. High is always good: "Save cost", never "Cost". A yes or no, and a choice about looks, have none.
- A number that is easier to see than to read has a drawing. A card has one drawing.
- `fits` names what exists and what is under way. When a search found nothing, it names the search.
- `undo` says how to go back. "It cannot be undone" is a full answer.
- An earlier answer is named with "keeps" or "changes".
- The card can be answered with every fold closed.
- What is not known is written as not known.
- On a `live` card the go is typed in the worker's tab, so nothing on the card is answered: record it with `fm-captain-hold.sh answer`.
- Names of tools, files and tasks stand in the folds, not in the question.
- Facts were checked today. A fact from an old report has its date.

Example, `open --form decision --card-file card.json --gate B1=weekly-copy`, with the card line on stdin:

    B1 | Where does the weekly copy go? | second disk* | cloud folder | leave it

    { "short": "Weekly copy: second disk or cloud", "why": "the old disk is full on Friday",
      "advice": "I recommend the second disk: it is here already and nobody else can read it.",
      "serious": { "level": "medium", "words": "Without a choice the copies stop on Friday" },
      "notice": "Nothing, as long as the disk stays plugged in",
      "q": { "B1": { "trade": ["Privacy", "Survives a fire"], "choices": {
        "second disk":  { "gets": "Works tonight, stays in the house", "gives": "A fire takes both copies",
                          "levels": ["high", "low"], "words": ["Only you", "Same room"] },
        "cloud folder": { "gets": "A copy somewhere else", "gives": "A company holds your files",
                          "levels": ["medium", "high"], "words": ["Locked, on their machines", "Other city"] },
        "leave it":     { "gets": "Nothing to set up", "gives": "No new copies after Friday", "now": true,
                          "levels": ["high", "low"], "words": ["Only you", "No new copy"] } } } },
      "folds": { "undo": ["Plug the old disk in again. The old copies are still on it."] } }
