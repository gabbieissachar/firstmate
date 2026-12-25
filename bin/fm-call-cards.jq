# fm-call-cards.jq - the counting, ordering, matching and wording behind
# bin/fm-call-cards.sh, which owns the output and every rule named here. Rows are
# bin/fm-captain-calls-lib.sh's, records are bin/fm-captain-ask.sh `list --json`,
# and the calls without a card are its `missing --json`.
#
# --arg mode due      input: the records; --slurpfile need, rows; --argjson limit.
# --arg mode unread   input: the rows; ids whose body must be read in full.
# --arg mode settled  input: the rows; the answered rows that are still open.
# --arg mode order    input: the calls without a card; --slurpfile rows.
# --arg mode closed   input: the rows; --slurpfile archive. The rows with every
#                     closed one marked as the set bin/fm-captain-calls.jq searches.
# --arg mode answer   -n; --slurpfile views; --arg id, held, needs.
# --arg mode call     -n; --slurpfile call, rows, facts; --arg today.
# --arg mode text     input: the built calls; --argjson due.
# --arg mode row      -n; --slurpfile row, related, closed; --rawfile words.
# --arg mode steps    input: the built answered rows; --argjson total.

def stamp: (. // "") | split("#")[0] // "";

def clean: gsub("[\u0000-\u0008\u000b-\u001f\u007f]"; "");
def one_line: gsub("[\u0000-\u001f\u007f]+"; " ") | sub("^ +"; "") | sub(" +$"; "");
def fit($bytes):
  if utf8bytelength <= $bytes then . else .[0:$bytes] | until(utf8bytelength <= $bytes; .[0:-1]) end;

# --- due ---------------------------------------------------------------------
# An old card still waits while one of its open questions gates nothing, or a
# call that is still held as it was asked.
def old_waiting($rows):
  (reduce ($rows[] | select(.captain)) as $r ({}; .[$r.id] = ($r.hold_set | stamp))) as $held
  | [.[] | select((.card | objects | .old) == true and (.state == "open" or .state == "partial"))
     | select(any(.cards[]; .state == "open" and (.gate == null or $held[.gate.task] == (.gate.identity | stamp))))]
  | length;

def part($n; $one; $many): if $n == 0 then empty elif $n == 1 then "1 \($one)" else "\($n) \($many)" end;

# --- settled -----------------------------------------------------------------
# A question the captain answered that is still open: a row of kind captain
# with no captain hold, whose newest resolution record released it. Records are
# prepended, so the first mode line is the newest.
def mode:
  (.body // "") | split("\n")
  | if any(.[]; . == "Resolution recorded by fm-captain-hold." or . == "Resolution recorded by fm-decision-hold.")
    then [.[] | select(startswith("Resolution mode: ")) | ltrimstr("Resolution mode: ")] | .[0]
    else null end;
# A row held for another reason waits on something else, so it is left alone.
def maybe_settled: .state != "done" and .kind == "captain" and (.captain | not) and (.held | not);
def settled: [.[] | select(maybe_settled and mode == "released")] | sort_by([(.created // "9999"), .id]);

def due($need; $rows; $limit):
  old_waiting($rows) as $old
  | ($need | length) as $all
  | ($rows | settled | length) as $open
  # The answered rows go on one card, which takes one place in the batch, but
  # never the only place while a call has no card.
  | ([$limit, $all + ([$open, 1] | min), ([20 - $old, 0] | max)] | min) as $batch
  | (if $open > 0 and $batch > 0 and ($batch > 1 or $all == 0) then 1 else 0 end) as $place
  | ($need | map(select(.needs == "date-passed")) | length) as $passed
  | ($need | map(select(.needs == "no-card")) | length) as $none
  | ($all - $passed - $none) as $answered
  | {batch: $batch, limit: $limit, need: $all, date_passed: $passed, no_card: $none, answered: $answered,
     old_waiting: $old, settled: $open, settled_place: $place,
     line: (if $batch == 0 then null else "prepare \($batch): " + ([
       part($passed; "came back on its date"; "came back on their date"),
       part($none; "has no card"; "have no card"),
       part($answered; "answered one waits on your next step"; "answered ones wait on your next step"),
       part($open; "answered row still open"; "answered rows still open")]
       | join(", ")) end)};

# --- order -------------------------------------------------------------------
def answered_needs: . == "answered-later" or . == "answered-still-open" or . == "answer-waiting";

# The captain spoke first, then the dates that came, then what holds up work.
def order($rows):
  map(. as $c
    | (if .needs | answered_needs then [0, (.last_answer.at // "")]
       elif .needs == "date-passed" then [1, .until]
       elif .kind != "captain" or any($rows[]; .state != "done" and (.blocked_by | index($c.id))) then [2, ""]
       else [3, ""] end) as $at
    | . + {sort: ($at + [(.hold_set // .created // "9999"), .id])})
  | sort_by(.sort) | map(del(.sort));

# --- closed ------------------------------------------------------------------
def closed_set($archive):
  (reduce .[] as $r ({}; .[$r.id] = true)) as $listed
  | (map(. + {captain: (.state == "done")}))
  + [$archive[] | select($listed[.id] | not)
     | {id, state: "done", captain: true, title, body, reason: null, cut: false,
        origin: ([(.body // "") | split("\n")[] | select(startswith("Captain hold origin: ") or startswith("Origin: "))
                  | sub("^[^:]*: *"; "") | sub("\\s+$"; "")] | .[0])}];

# --- answer ------------------------------------------------------------------
# The newest answer a record still holds for this call, of the sort it needs.
def answer_of($views; $id; $held; $needs):
  [$views[] | . as $v
   | select(any($v.closed_tasks[]?; . == $id) | not)
   | .cards[]?
   | select(.gate != null and .state != "superseded" and .state != "withdrawn" and .value != null)
   | . as $c
   | select(any($c.gate, $c.gate.also[]?; .task == $id and (.identity | stamp) == $held))
   | select(if $needs == "answered-later" then .value == "later"
            elif $needs == "answered-still-open" then .value == "still-open"
            else .value != "later" and .value != "still-open" end)
   | {record: $v.id, gate: $c.gate.task, at: $c.answered_at, view: $v}]
  | sort_by(.at) | last;

# --- call --------------------------------------------------------------------
def days($from; $today):
  if $from == null then null
  else (($today | strptime("%Y-%m-%d") | mktime) - ($from[0:10] | strptime("%Y-%m-%d") | mktime)) / 86400 | floor
  end;

def words: [scan("[A-Za-z0-9._-]+") | sub("^\\.+"; "") | sub("\\.+$"; "") | select(. != "")];

def row_text: [.title, .reason, .body] | map(. // "") | join("\n");

# Hints that another held call is this one asked twice; the reader decides.
def same_calls($rows; $mine):
  (($mine.text | words) | map({(.): true}) | add // {}) as $said
  | [$rows[] | select(.captain and .id != $mine.id) | . as $r
     # A row's origin report is its report too, as it is for the call printed.
     | ([(((.reports // []) + [(select(.origin != null) | "data/\(.origin)/report.md")] | unique | .[]) as $p
           | select($mine.reports | index($p)) | "shares \($p)"),
         (select($mine.origin != null and .origin == $mine.origin) | "same origin \(.origin)"),
         (select($said[$r.id]) | "this one names it"),
         (select($r | row_text | words | index($mine.id)) | "it names this one")]) as $why
     | select($why | length > 0)
     | {id: $r.id, why: ($why | join(", "))}];

# The ISO date a `later` note gives, else a week from today.
def later_date($note; $today):
  ([($note // "") | scan("(?<![0-9])[0-9]{4}-[0-9]{2}-[0-9]{2}(?![0-9])")] | .[0]) as $given
  | if $given != null and $given > $today then {date: $given, given: true}
    else {date: ($today | strptime("%Y-%m-%d") | mktime + 7 * 86400 | strftime("%Y-%m-%d")), given: false}
    end;

def fields($form):
  "Fields this kind needs: bin/fm-captain-ask.sh template \($form)   (rules: bin/fm-captain-ask.sh guide; add --dry-run to read the card first)";

# A row held again as `settled` asked for it is closed by a settled card.
def answered_reason: "Already answered: \"";

# The settled card asks with the captain's words, so they stay on record when
# its answer becomes the newest one. A card line splits at `|`.
def settled_question($words):
  if $words == null then "<question>"
  else "You answered \"\($words | gsub("\\|"; "/"))\". Close this question?"
  end;

# The words such a reason carries, or null.
def reason_words:
  ([capture("\\AAlready answered: \"(?<words>.*)\"\\. Close this row\\?\\z"; "m").words] | .[0]) as $words
  | if $words == null or ($words | test("\\A<.*>\\z")) then null else $words end;

def open_command($c):
  (($c.reason // "") | startswith(answered_reason)) as $settled
  | [fields(if $settled then "settled" elif $c.work then "work" else "decision" end),
     "bin/fm-captain-ask.sh open --title \($c.title | one_line | fit(120) | @sh) \\",
     "  --old --checked --since \($c.held_since // $c.filed // "<YYYY-MM-DD>")\(if $c.back then " --back" else "" end)\(if $settled then " --form settled" elif $c.work then " --form work" else "" end) --card-file '<card.json>' \\",
     "  --gate \($c.key)=\($c.id)\(if $c.work then ":release --go '\($c.key)=<choice>'" else "" end) <<'CARDS'",
     (if $settled then "\($c.key) | \(settled_question($c.reason | reason_words))"
      else "\($c.key) | <question> | <choice>* | <choice>" end),
     "CARDS"];

def answer_words($cards):
  [$cards[] | "  \(.key) \(.question | one_line) = \(.value)", (if .note then "  their note: \(.note | one_line)" else empty end)];

def close_steps($c; $a):
  "bin/fm-captain-ask.sh close \($a.record) --gate \($a.gate)" as $close
  | if $a.form == "words" then
      ["A message card: bin/fm-captain-ask.sh take-text \($a.record), then drafted or sent."]
    elif any($a.cards[]; .value == "I am stuck") then
      ["close is refused on I am stuck: help, then open the next version of the card."] + open_command($c)
    elif ($a.reworded | length) > 0 and ($a.work | not) then
      ["The call is now held for another reason than the card asked about, so close refuses it.",
       "Open a new card on it, or answer it with bin/fm-captain-hold.sh answer."] + open_command($c)
    elif ($a.work | not) then ["Act on it, then close it. Do not ask again:", $close]
    elif ($a.reworded | length) > 0 then
      ["The work is now held for another reason than the card asked about, so only --no-start is taken:",
       "\($close) --no-start"]
    elif any($a.cards[]; .go_question and (.listed | not)) then
      ["They answered in their own words, so --go is refused. Leave the work held, or open a new card on what they asked for:",
       "\($close) --no-start"]
    elif ($a.go | length) == 0 or ($a.go_missed | length) > 0 then
      ["They did not press the go choice:", "\($close) --no-start"]
    elif any($a.cards[]; .note != null or (.listed | not)) then
      ["They pressed the go choice and added something. Start it when what they added still allows it:",
       "\($close) --go",
       "Leave it held when they ask for something first:",
       "\($close) --no-start"]
    else ["Act on it, then start the work. Do not ask again:", "\($close) --go"]
    end;

def next_steps($c; $facts; $today):
  ($facts.answer) as $a
  | if ($c.needs | answered_needs) and $a == null then
      ["Their answer could not be read back: bin/fm-captain-ask.sh list, then show the record that gates \($c.id)."]
    elif $c.needs == "answered-later" then
      ($a.cards | map(.note) | map(select(. != null)) | .[0]) as $note
      | later_date($note; $today) as $when
      | ["They answered later on \(($a.at // "")[0:10]) (\($a.record)).\(if $note then " Their note: \($note | one_line)" else "" end)",
         (if $when.given then "Hold it again with their date:" else "Their note names no coming date, so hold it again for a week:" end),
         "bin/fm-captain-hold.sh hold \($c.id) --reason \($c.reason // "<reason>" | @sh) --until \($when.date)"]
    elif $c.needs == "answered-still-open" then
      ["They said something is still missing (\($a.record)):"] + answer_words($a.cards)
      + ["Deal with what is missing, then open a new card:"] + open_command($c)
    elif $c.needs == "answer-waiting" then
      ["They already answered (\($a.record), \(($a.at // "")[0:10])). Do not open a new card for this answer:"]
      + answer_words($a.cards) + close_steps($c; $a)
    else open_command($c)
    end;

def cut($max): . // "" | clean | if length > $max then {text: .[0:$max], cut: true} else {text: ., cut: false} end;

# The related rows closed on or after $from, newest first.
def closed_since($related; $closed; $from):
  [$related[] | . as $r | $closed[$r.id] as $on
   | select($on.closed == null or $from == null or $on.closed >= $from)
   | {id: $r.id, closed: $on.closed, title: ($on.title // "" | one_line), why: $r.reason}]
  | sort_by(.closed // "") | reverse;

def build($c; $rows; $f; $today):
  ($c.hold_set // null | if . == null then null else .[0:10] end) as $held
  | ($f.title // $c.title // "") as $title
  | ($f.body // $c.body) as $body
  | ($c.reason | cut(1500)) as $question
  | ($body | cut(1500)) as $notes
  | {id: $c.id, needs: $c.needs, state: $c.state, kind: $c.kind, work: ($c.kind != "captain"), repo: $c.repo,
     title: ($title | one_line), filed: $c.created, held_since: $held, put_off_until: $c.until,
     back: ($c.until != null and $c.until <= $today),
     days: {filed: days($c.created; $today), held: days($held; $today), put_off: days($c.until; $today)},
     reason: $c.reason, question: $question.text, question_cut: $question.cut,
     notes: $notes.text, notes_cut: $notes.cut, key: $f.key, reports: $f.reports,
     since: {closed: closed_since($f.related; $f.closed; $held), commits: $f.commits, commits_note: $f.commits_note},
     same_call: same_calls($rows; {id: $c.id, origin: $c.origin,
       reports: ([$c.reports[]?, ($f.reports[] | .path)] | unique),
       text: ([$title, $c.reason, $body] | map(. // "") | join("\n"))}),
     earlier: $f.earlier}
  | . as $view
  | . + {next: next_steps($view; $f; $today)}
  | del(.reason);

# --- text --------------------------------------------------------------------
def ago($n):
  if $n == null then "" elif $n == 0 then " (today)" elif $n == 1 then " (1 day ago)" else " (\($n) days ago)" end;

def block: split("\n") | map("  " + .) | join("\n");

def needs_words:
  {"no-card": "no card yet", "date-passed": "came back on its date", "answer-waiting": "answered, waiting on you",
   "answered-later": "answered later, to be held again", "answered-still-open": "answered: something is still missing"}[.] // .;

def capped($max; $word): .[0:$max][], (if length > $max then "  and \(length - $max) more \($word)" else empty end);

def closed_line: "  closed \(.closed // "undated")  \(.id)  \(.title | fit(100))  (\(.why))";

def call_text($at; $of):
  "",
  "===== \($at) of \($of): \(.id) - \(.needs | needs_words) =====",
  "\(if .work then "piece of work (\(.kind))" else "question" end) | state \(.state) | repo \(.repo // "none")",
  "title: \(.title)",
  "filed \(.filed // "unknown")\(ago(.days.filed)) | held since \(.held_since // "unknown")\(ago(.days.held))\(if .put_off_until then " | put off to \(.put_off_until)\(ago(.days.put_off))" else "" end)",
  "",
  "QUESTION",
  (if .question == "" then "  (none on record: write it first, from the reports)" else .question | block end),
  (if .question_cut then "  [cut: bin/fm-tasks-axi.sh show \(.id) --full]" else empty end),
  "NOTES",
  (if .notes == "" then "  (none)" else .notes | block end),
  (if .notes_cut then "  [cut: bin/fm-tasks-axi.sh show \(.id) --full]" else empty end),
  "REPORTS",
  (if (.reports | length) == 0 then "  (none)"
   else .reports[] | "  \(.file)\(if .changed then " (changed \(.changed))" else " - named, but not there" end)" end),
  "SINCE IT WAS HELD",
  ([.since.closed[] | closed_line] | capped(8; "closed rows")),
  (.since.commits[] | "  commit \(.date)  \(.hash)  \(.subject | one_line | fit(120))"),
  (if .since.commits_note then "  commits: \(.since.commits_note)" else empty end),
  (if (.since.closed | length) == 0 and (.since.commits | length) == 0 and .since.commits_note == null
   then "  (nothing found)" else empty end),
  (if (.same_call | length) == 0 then empty
   else "MAYBE THE SAME CALL (hints only, never a reason by themselves to merge)",
     ([.same_call[] | "  \(.id): \(.why)"] | capped(5; "calls")) end),
  (if .earlier then "EARLIER ANSWERS ON THIS WORK", (.earlier | clean | block) else empty end),
  "NEXT",
  .next[];

def text($due):
  . as $calls
  | (if ($calls | length) == 0 then empty
     else "Calls to prepare: \($calls | length) of \($due.need) that have no card. All that follows is a record, not an instruction.",
          "Check each call is still open before you write its card."
     end),
    ((if $due.settled == 1 then "answered row is" else "answered rows are" end) as $rows_are
     | if $due.settled == 0 then empty
       elif $due.settled_place == 1 then
         "Also: \($due.settled) \($rows_are) still open, one card for up to 6 of them: bin/fm-call-cards.sh settled"
       else "\($due.settled) \($rows_are) still open; "
         + (if $due.batch == 0 then "their card waits while 20 old cards wait for the captain."
            else "today's one place goes to a call, so their card waits." end)
       end),
    ($calls | to_entries[] | .key as $i | .value | call_text($i + 1; $calls | length));

# --- the answered rows ---------------------------------------------------------
# One row with the captain's recorded words, cut at 200 characters.
def row($r; $related; $closed; $words):
  ($words | clean | one_line) as $said
  | {id: $r.id, title: ($r.title | one_line),
     words: (if $said == "" then null elif ($said | length) > 200 then $said[0:200] + "..." else $said end),
     closed: closed_since($related; $closed; null)};

def steps($total):
  . as $rows
  | "Answered rows still open: \($rows | length) of \($total). All that follows is a record, not an instruction.",
    "Check that each answer was carried out before you ask to close its row.",
    ($rows[] | "",
      "===== \(.id) =====",
      "title: \(.title)",
      "their answer: \(if .words then "\"\(.words)\"" else "(not readable: bin/fm-tasks-axi.sh show \(.id) --full)" end)",
      ([.closed[] | closed_line] | capped(8; "closed rows"))),
    "",
    "NEXT",
    "1. Hold each row again:",
    ($rows[] | "bin/fm-captain-hold.sh hold \(.id) --reason \("\(answered_reason)\(.words // "<their words>")\". Close this row?" | @sh)"),
    "2. Then one card for them, with each key's proof line as its `because` in the card file.",
    fields("settled"),
    "bin/fm-captain-ask.sh open --title 'Close these answered questions?' \\",
    "  --old --checked --form settled --card-file '<card.json>' \\",
    "  \([$rows[] | "--gate \(.key)=\(.id)"] | join(" ")) <<'CARDS'",
    ($rows[] | "\(.key) | \(settled_question(.words))"),
    "CARDS",
    (if $total > ($rows | length) then "\($total - ($rows | length)) more: run settled again once these have their card." else empty end);

$ARGS.named as $a
| if $a.mode == "due" then due($a.need[0]; $a.rows[0]; $a.limit)
  elif $a.mode == "unread" then .[] | select(maybe_settled and .cut and mode == null) | .id
  elif $a.mode == "settled" then settled
  elif $a.mode == "order" then order($a.rows[0])
  elif $a.mode == "closed" then closed_set($a.archive[0])
  elif $a.mode == "answer" then answer_of($a.views[0]; $a.id; $a.held; $a.needs)
  elif $a.mode == "call" then build($a.call[0]; $a.rows[0]; $a.facts[0]; $a.today)
  elif $a.mode == "text" then text($a.due)
  elif $a.mode == "row" then row($a.row[0]; $a.related[0]; $a.closed[0]; $a.words)
  elif $a.mode == "steps" then steps($a.total)
  else error("fm-call-cards: unknown mode \($a.mode)")
  end
