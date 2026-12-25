# fm-captain-ask.jq - the jq programs behind bin/fm-captain-ask.sh.
#
# One file, one mode picked with `--arg mode <mode>`; bin/fm-captain-ask-lib.sh
# and bin/fm-captain-ask.sh own how each is called, and the latter the contract.
#   cards     raw text on stdin (-R -s): the card grammar -> {cards: [...]} or {error: ...}
#   card      -n: the `card` display object from --argjson flags and --slurpfile file
#             -> {card: {...}} or {error: ...}
#   reply     raw text on stdin (-R -s): the captain's reply ->
#             {pairs: [{key, value}, ...], note: text or null};
#             with --argjson choices_only true a `Note:` line ends the keyed part
#   asked     gates on stdin, --slurpfile rows: what `open` keeps of each gated row
#   derive    a JSONL stream of {file, record} and {file, event} items on stdin (-n):
#             every record of one home with its derived state; see "derive" below
#   gate      one derived record on stdin, --arg task, --slurpfile rows,
#             --argjson choices_only: what the cards of one gate say
#   decision  one derived record on stdin, --arg task: the decision text for that gate
#   missing   -n: the held calls without a live card, from --slurpfile rows, views and skips
#   free      derived records on stdin, --argjson n: n keys no live card uses
# Plain jq 1.6 constructs only, so the same file runs on every supported jq.

def trim: gsub("^[[:space:]]+"; "") | gsub("[[:space:]]+$"; "");
def clean: gsub("[\u0001-\u001f\u007f]"; " ");
# A short stable digest of a hold reason, so a card can tell that its call now
# asks something else. Plain arithmetic, so every jq computes the same one.
def digest:
  (. // "") | explode
  | reduce .[] as $c ({n: 0, a: 0, b: 0};
      {n: (.n + 1), a: ((.a * 131 + $c) % 2147483647), b: ((.b * 137 + $c) % 2147483629)})
  | "\(.n)-\(.a)-\(.b)";

# --- mode: cards -------------------------------------------------------------
# `KEY | question | choice* | choice -- note`, one card per line. A trailing `*`
# on a choice marks the recommended one. Blank lines and `#` lines are skipped.
def parse_option:
  (split(" -- ") | {value: (.[0] | trim), note: ((.[1:] | join(" -- ")) | trim)}) as $p
  | ($p.value | test("\\*$")) as $rec
  | ($p.value | sub("\\*$"; "") | trim) as $value
  | {value: $value, note: $p.note, recommended: $rec};

def parse_card:
  (split("|") | map(trim)) as $f
  | if ($f | length) < 2 then {error: "card needs at least `KEY | question`: \(.[0:60])"}
    elif ($f[0] | test("^[A-Z][0-9]{1,2}$") | not) then {error: "card key must be one capital letter and one or two digits: \($f[0][0:20])"}
    elif ($f[1] | length) == 0 then {error: "card \($f[0]) has an empty question"}
    elif ($f[1] | length) > 400 then {error: "card \($f[0]) question is longer than 400 characters"}
    else
      ($f[2:] | map(parse_option)) as $opts
      | if ($opts | length) > 8 then {error: "card \($f[0]) has more than 8 choices"}
        elif ($opts | any(.value == "")) then {error: "card \($f[0]) has an empty choice"}
        elif ([$f[1]] + ($opts | map(.value)) | any(test("^<[^<>]+>$"))) then {error: "card \($f[0]) still holds a <...> placeholder; fill it in"}
        elif ($opts | any(.value | length > 60)) then {error: "card \($f[0]) has a choice longer than 60 characters"}
        elif ($opts | any(.value | test("[;|]"))) then {error: "card \($f[0]) has a choice with `;` or `|`"}
        elif ($opts | any(.note | length > 200)) then {error: "card \($f[0]) has a choice note longer than 200 characters"}
        elif ($opts | map(select(.recommended)) | length) > 1 then {error: "card \($f[0]) marks more than one recommended choice"}
        elif (($opts | map(.value) | unique | length) != ($opts | length)) then {error: "card \($f[0]) repeats a choice"}
        else {card: {key: $f[0], question: $f[1], options: $opts,
                     recommended: (($opts | map(select(.recommended) | .value) | .[0]) // null)}}
        end
    end;

def cards_mode:
  split("\n") | map(clean | trim) | map(select(length > 0 and (test("^#") | not))) as $lines
  | if ($lines | length) == 0 then {error: "no cards on stdin"}
    elif ($lines | length) > 12 then {error: "more than 12 cards"}
    else
      ($lines | map(parse_card)) as $parsed
      | ($parsed | map(select(.error)) | .[0].error) as $err
      | if $err then {error: $err}
        else
          ($parsed | map(.card)) as $cards
          | if (($cards | map(.key) | unique | length) != ($cards | length)) then {error: "a card key appears twice"}
            else {cards: $cards}
            end
        end
    end;

# --- mode: card --------------------------------------------------------------
# The display object of one record (K1): `form`, `short`, `why`, `facts`,
# `proof`, `old`, `since`, `rank` and `back` are checked here, and every other
# field of the file is passed on as it is. Flags win over the file.
def filled_by_code:
  [(("covers", "checked_at", "changed", "talk") as $k | select(has($k)) | $k),
   (select((.message | type) == "object" and (.message | has("draft"))) | "message.draft"),
   (select((.earlier | type) == "array" and any(.earlier[]; type == "object" and (has("value") or has("at"))))
    | "earlier value and at")];

def words($max): type == "string" and ((clean | trim) | length > 0 and length <= $max);

def card_errors:
  . as $c
  | (.form
     | select(. != "decision" and . != "work" and . != "compare")
     | if . == "settled" or . == "words" or . == "live" or . == "you" then "this kind needs the card guide (F11)"
       else "--form must be decision, work or compare" end),
    (select(has("short") and (.short | words(64) | not)) | "card short must be 1 to 64 characters"),
    (select(has("why") and (.why | words(80) | not)) | "card why must be 1 to 80 characters"),
    (("short", "why") as $k | select(($c[$k] | type) == "string" and ($c[$k] | trim | test("^<[^<>]+>$")))
     | "card \($k) still holds a <...> placeholder; fill it in"),
    (select(has("facts") and ((.facts | type) != "array" or (.facts | length) > 6))
     | "a card takes at most 6 facts"),
    (select((.facts | type) == "array" and (.facts | any(words(200) | not)))
     | "each card fact must be 1 to 200 characters"),
    (select(has("proof") and ((.proof | type) != "array" or (.proof | length) > 6))
     | "a card takes at most 6 proofs"),
    (select((.proof | type) == "array" and (.proof | any((type != "object") or (.label | words(60) | not))))
     | "each proof needs a label of 1 to 60 characters"),
    (select((.proof | type) == "array"
            and (.proof | any(type == "object" and ((.path | type) != "string" or (.path | startswith("/") | not)
                                                    or (.path | test("[\u0001-\u001f]"))))))
     | "each proof path must be absolute"),
    (("old", "back") as $k | select($c | has($k) and (.[$k] | type) != "boolean") | "card \($k) must be true or false"),
    (select(has("rank") and .rank != 1 and .rank != 2 and .rank != 3) | "card rank must be 1, 2 or 3"),
    (select(has("since") and ((.since | type) != "string" or (.since | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") | not)))
     | "card since must be a YYYY-MM-DD date");

def card_mode($file; $flags):
  if ($file | length) != 1 or ($file[0] | type) != "object" then {error: "--card-file must hold one JSON object"}
  else
    $file[0] as $f
    | ($f | filled_by_code) as $filled
    | if ($filled | length) > 0 then {error: "the card file may not hold \($filled | join(", ")): code fills these"}
      else
        ($f + $flags) as $c
        | ($c + (if ($c | has("form")) then {} else {form: "decision"} end)
           | if .form == "returned" then . + {form: "decision", back: true} else . end) as $c
        | ([$c | card_errors] | .[0]) as $err
        | if $err then {error: $err}
          else
            {card: ($c
              | (if has("short") then .short |= (clean | trim) else . end)
              | (if has("why") then .why |= (clean | trim) else . end)
              | (if has("facts") then .facts |= map(clean | trim) else . end)
              | (if has("proof") then .proof |= map(.label |= (clean | trim)) else . end))}
          end
      end
  end;

# --- mode: reply -------------------------------------------------------------
# The captain's keyed reply, read with the reader's grammar
# `\b(KEY)\s*=\s*([^;\n]*)`, except that nothing here crosses a line break, so a
# key with no value (`Z1=`) is no answer instead of taking the next line. A
# later pair for the same key wins, and `later` and `still-open` are read in any
# case. The note is a line starting `Note:` (any case) with all after it, and
# before that line any words outside the pairs.
def pair_re: "\\b([A-Z][0-9]{1,2})[^\\S\\r\\n]*=[^\\S\\r\\n]*([^;\\n]*)";

def reply_parts:
  split("\n") as $l
  | ([range(0; $l | length) | select($l[.] | test("^\\s*note:"; "i"))] | .[0]) as $i
  | if $i == null then {keyed: ., noted: null}
    else {keyed: ($l[0:$i] | join("\n")), noted: ($l[$i:] | join("\n") | sub("^\\s*note:\\s*"; ""; "i"))}
    end;

def note_of:
  reply_parts
  | (.keyed | gsub(pair_re; " ")) as $rest
  | [(if ($rest | test("[^[:space:];,.*-]"))
      then $rest | gsub("\\s+"; " ") | sub("^[ ;,.]+"; "") | sub("[ ;,]+$"; "") else empty end),
     (.noted | select(. != null) | trim)]
  | map(select(. != "")) | if length == 0 then null else join("\n") end;

def canonical:
  if test("^(later|still-open)[.!]*$"; "i") then ascii_downcase | sub("[.!]+$"; "") else . end;

def reply_mode($choices_only):
  note_of as $note
  | (if $choices_only then reply_parts | .keyed else . end)
  | {pairs: ([scan(pair_re)
              | {key: .[0], value: (.[1] | clean | trim | canonical | .[0:200])}]
             | map(select(.value != ""))
             | reduce .[] as $p ([]; map(select(.key != $p.key)) + [$p])),
     note: $note};

# --- mode: derive ------------------------------------------------------------
# Derived state is never stored. Per card, first match wins: superseded (a record
# of this home revises it), withdrawn, answered, stale (the gate task is still an
# open captain call with a different lifecycle identity), closed-elsewhere (the
# gate task is no longer an open captain call and no answer is recorded),
# expired, open. $gates maps a gate task to {open: bool, identity: text} and is
# empty when the caller did not resolve against the backlog, so the two
# backlog-dependent states cannot occur without --resolve.
def fkey: sub("\\.(json|events)$"; "");

def plus_days($iso; $days): ($iso | fromdateiso8601) + $days * 86400 | todateiso8601;

# What the events of one record say, read in order. An answer carries the note
# of its reply; one written before answers did takes the last reply stored before
# it. `close --no-start` settles a gate only until an answer on it changes.
def read_events($cards):
  (reduce ($cards[] | select(.gate != null)) as $c ({}; .[$c.key] = [$c.gate.task, ($c.gate.also[]?.task)])) as $tasks_of
  | reduce .[] as $e ({note: null, answers: {}, real: {}, nostart: {}};
      if $e.event == "replied" then .note = (($e.text // "") | note_of)
      elif $e.event == "card_answered" and ($e.key | type) == "string" then
        {value: $e.value,
         note: (if ($e | has("note")) then (if $e.note == "" then null else $e.note end) else .note end)} as $now
        | (if .answers[$e.key] != null and .answers[$e.key] != $now
           then reduce ($tasks_of[$e.key] // [])[] as $t (.; del(.nostart[$t]))
           else . end)
        | .answers[$e.key] = $now
      elif $e.event == "gate_closed" and ($e.task | type) == "string" then
        if $e.outcome == "no-start" then .nostart[$e.task] = ($e.at // "")
        else .real[$e.task] = true | del(.nostart[$e.task]) end
      else . end);

# A card is superseded when a live record revises it. A withdrawn record's
# revision still stands for the questions nobody had answered, but gives back a
# gate that had an answer waiting, with all its questions.
def card_view($r; $events; $said; $revised; $dropped; $now; $gates):
  . as $c
  | ($events | map(select(.event == "card_answered" and .key == $c.key))) as $ans
  | (if $c.gate then ($gates[$c.gate.task] // null) else null end) as $g
  | ($r.expires_at // (if $c.gate then null else plus_days($r.created_at; 14) end)) as $exp
  | ([$r.cards[]
      | select(if $c.gate then .gate.task == $c.gate.task else .key == $c.key end)
      | $said.answers[.key] | select(. != null)] | length > 0) as $waiting
  | (if ($revised | any(.id == $r.id and .key == $c.key)) then "superseded"
     elif ($waiting | not) and ($dropped | any(.id == $r.id and .key == $c.key)) then "superseded"
     elif ($events | any(.event == "withdrawn")) then "withdrawn"
     elif ($ans | length) > 0 then "answered"
     elif $g != null and $g.open == true and ($g.identity // "") != ($c.gate.identity // "") then "stale"
     elif $g != null and $g.open == false then "closed-elsewhere"
     elif $exp != null and $exp < $now then "expired"
     else "open" end) as $state
  | ($c.gate != null and $said.real[$c.gate.task // ""] == true) as $done
  | $c + {
      state: $state,
      value: (if ($ans | length) > 0 then ($ans | last | .value) else null end),
      answered_at: (if ($ans | length) > 0 then ($ans | last | .at) else null end),
      note: ($said.answers[$c.key].note // null),
      gate_closed: ($done or ($c.gate != null and $said.nostart[$c.gate.task // ""] != null)),
      matchable: ($state == "open" or ($state == "answered" and $c.gate != null and ($done | not)))
    };

def record_state($cards):
  ($cards | map(select(.state == "open")) | length) as $open
  | ($cards | map(select(.state == "answered")) | length) as $answered
  | if $open > 0 then (if $answered > 0 then "partial" else "open" end)
    elif $answered > 0 then "answered"
    else
      ($cards | map(.state)) as $s
      | ["superseded", "withdrawn", "stale", "closed-elsewhere", "expired"]
      | map(select(. as $k | $s | index($k))) | (.[0] // "open")
    end;

def derive_mode($now; $gates):
  [inputs] as $items
  | ($items | map(select(has("record") or has("unreadable")))) as $recs
  | ($items | map(select(has("event")))) as $evs
  | ($recs | map(select(.record? and (.record | type) == "object" and .record.schema == "fm-ask.v1"))) as $good
  | ([$evs[] | select(.event.event == "withdrawn") | .file | fkey]) as $gone
  | ([$good[] | (.file | fkey) as $i | select(any($gone[]; . == $i) | not) | (.record.revises // [])[]]) as $revised
  | ([$good[] | (.file | fkey) as $i | select(any($gone[]; . == $i)) | (.record.revises // [])[]]) as $dropped
  | ($good | map(
      .file as $file | (.record + {id: ($file | fkey)}) as $r
      | ($evs | map(select(.file == (($file | fkey) + ".events")) | .event)) as $events
      | ($events | read_events($r.cards)) as $said
      | ($r.cards | map(card_view($r; $events; $said; $revised; $dropped; $now; $gates))) as $cards
      | $r + {
          cards: $cards,
          state: record_state($cards),
          withdrawn_reason: ($events | map(select(.event == "withdrawn")) | (last // {}) | .reason // null),
          replies: ($events | map(select(.event == "replied") | .text)),
          answered: ($cards | map(select(.state == "answered") | .key)),
          open: ($cards | map(select(.state == "open") | .key)),
          closed_tasks: (($said.real | keys) + ($said.nostart | keys) | unique),
          has_chat: ($events | any(.event == "chat")),
          dealt: ($said.nostart | keys),
          dealt_at: $said.nostart,
          brought_back: ($events | map(select(.event == "brought_back") | {task, new})),
          opened_sha: ($events | map(select(.event == "opened")) | (first // {}) | .sha // null)
        })) as $views
  | ($recs - $good | map({id: ((.file // "unknown") | fkey), state: (if .unreadable then "unreadable" else "unsupported" end),
                          schema: (.record.schema? // null), cards: []})) as $skipped
  | ($views + $skipped) | sort_by([(.created_at // ""), .id]);

# --- mode: gate --------------------------------------------------------------
# What the cards of one gate say, against the rows as they are now. `tasks` lists
# the gate's duplicates first and the gate task last, which is the order they are
# closed in; `now` is what an answer does to that row today. `wait` is why the
# answers are left for the leader, or null when they close the gate.
def gate_cards($task):
  [.cards[] | select(.gate != null and .gate.task == $task)
   | . as $c | . + {chosen: ([$c.options[]? | select(.value == $c.value)] | .[0])}];

def mode_for($kind): if $kind == "captain" then "done" else "release" end;

# The row is still held, but for another reason than the card asked about.
def reworded($rows):
  . as $t
  | $t.asked != null and any($rows[]; .id == $t.task and .captain and (.reason | digest) != $t.asked);

def gate_mode($task; $rows; $choices_only):
  (reduce $rows[] as $r ({}; .[$r.id] = $r.kind)) as $kind
  | gate_cards($task) as $cards
  | ((([$cards[] | .gate.also // [] | .[]] | unique_by(.task))
      + [$cards[0].gate | {task, identity, mode, asked}])
     | map(. + {now: (if $kind[.task] then mode_for($kind[.task]) else .mode end)})) as $tasks
  | [$tasks[] | select(reworded($rows)) | .task] as $reworded
  | [$cards[] | select(.chosen == null) | .key] as $unlisted
  | [$cards[] | select(any(.options[]?; .go == true)) | .key] as $go
  | [$cards[] | select(any(.options[]?; .go == true) and .chosen.go != true) | .key] as $go_missed
  | [$cards[] | select(.note != null) | .key] as $noted
  | (.card != null) as $has_card
  | any($cards[]; .gate.computed == true or any(.gate.also[]?; .mode == "release")) as $computed
  # Work starts only on the go choice when the record has a card, when nobody
  # typed `:release`, and always under --choices-only.
  | (any($tasks[]; .now == "release") and ($choices_only or $has_card or $computed)) as $strict
  | {tasks: $tasks,
     missing: [$cards[] | select(.state != "answered") | .key],
     later: ($cards | any(.value == "later")),
     unsettled: [$cards[] | select(.value == "later" or .value == "still-open") | .key],
     go: $go,
     go_missed: $go_missed,
     reworded: $reworded,
     wait: ([
       ($cards[] | select(.value == "still-open" or .chosen.wait == true) | "\(.value) on \(.key)"),
       ($reworded[] | "\(.) is now held for another reason than the card asked about"),
       ($tasks[] | select(.now != .mode)
        | "\(.task) is now \(if .now == "release" then "a piece of work" else "a question" end)"),
       (if $choices_only and ($unlisted | length) > 0 then "free text on \($unlisted | join(","))" else empty end),
       (if $strict | not then empty
        elif ($go | length) == 0 then "no choice is marked as the go"
        elif ($go_missed | length) > 0 then "not the go choice on \($go_missed | join(","))"
        elif ($unlisted | length) > 0 then "free text on \($unlisted | join(","))"
        elif ($noted | length) > 0 then "note on \($noted | join(","))"
        else empty end)
     ] | .[0])};

# --- mode: decision ----------------------------------------------------------
# The text handed to `fm-captain-hold.sh answer`, which takes at most 8192 bytes:
# the gate's answered cards, then every reply verbatim. When that is too long the
# newest reply comes first, the rest is cut, and the text names the record.
def fit($bytes):
  if utf8bytelength <= $bytes then .
  else .[0:$bytes] | until(utf8bytelength <= $bytes; .[0:(length - ((utf8bytelength - $bytes + 3) / 4 | floor))])
  end;

def decision_mode($task):
  . as $v
  | ("Typed ask \($v.id): \($v.title)\n"
     + (gate_cards($task) | map("\(.key) (\(.question[0:120])) = \(.value)") | join("\n")) + "\n") as $head
  | def said: map("Captain reply (verbatim):\n" + .) | join("\n");
    ($head + ($v.replies | said)) as $all
  | if ($all | utf8bytelength) <= 8000 then $all
    else ($head + ($v.replies | reverse | said) | fit(7800))
      + "\n(Cut to fit. Every reply is on record \($v.id): fm-captain-ask.sh show \($v.id) --json)"
    end;

# --- mode: missing -----------------------------------------------------------
# One entry per held call that no live card shows, with why it needs one. The
# stamp of a call is the part of its identity before `#`, so a new hold on the
# same task is a new call.
def stamp: (. // "") | split("#")[0] // "";

def latest_skips:
  reduce .[] as $s ({};
    if ($s | type) != "object" or ($s.task | type) != "string" then .
    elif $s.off then del(.[$s.task])
    elif ($s.hold_set | type) == "string" then .[$s.task] = ($s.hold_set | stamp)
    else . end);

# Each record's live cards on this call, with whether it closed or dealt with it.
def on_call($views; $id; $held; $reason):
  [$views[] | . as $v
   | ([.cards[]?
       | select(.gate != null and .state != "superseded" and .state != "withdrawn")
       | . as $c
       | ([$c.gate | {task, identity, asked}, (.also[]?)]
          | map(select(.task == $id and (.identity | stamp) == $held)) | .[0]) as $g
       | select($g != null)
       | $c + {reworded: ($g.asked != null and $g.asked != ($reason | digest))}]) as $cards
   | select($cards | length > 0)
   | {cards: $cards,
      dealt_at: ($v.dealt_at[$id] // null),
      closed: any($v.closed_tasks[]?; . == $id)}];

# The newest answer a record holds for this call; `later` and `still-open` on any
# of its cards speak for the whole record.
def last_answer:
  [.[] | select(.closed | not) | [.cards[] | select(.value != null)] | select(length > 0)
   | sort_by(.answered_at) as $a
   | (([$a[] | select(.value == "later")] | last) // ([$a[] | select(.value == "still-open")] | last) // ($a | last))
   | {at: .answered_at, value, note}]
  | sort_by(.at) | last;

def needs($until):
  if . != null and .value == "later" and ($until == null or (.at // "")[0:10] >= $until) then "answered-later"
  elif . != null and .value == "still-open" then "answered-still-open"
  elif . != null and .value != "later" then "answer-waiting"
  elif $until != null then "date-passed"
  else "no-card" end;

def missing_mode($rows; $views; $skips; $today; $since; $only):
  ($skips | latest_skips) as $skip
  | reduce ($rows[] | select(.captain)
            | select($only == "" or .id == $only)
            | select($since == "" or (.hold_set // "")[0:10] >= $since)) as $row
      ({rows: [], put_off: 0, skipped: 0, dealt: 0};
       ($row.hold_set | stamp) as $held
       | on_call($views; $row.id; $held; $row.reason) as $on
       | if $skip[$row.id] == $held then .skipped += 1
         elif any($on[]; any(.cards[]; .state == "open" and (.reworded | not))) then .
         elif $row.until != null and $row.until > $today then .put_off += 1
         # Dealt with by `--no-start`, unless its date came or it asks anew since.
         elif any($on[]; .dealt_at != null and ($row.until == null or .dealt_at[0:10] >= $row.until)
                         and any(.cards[]; .reworded | not)) then .dealt += 1
         else ($on | last_answer) as $last
           | .rows += [$row + {needs: ($last | needs($row.until)), last_answer: $last}]
         end);

# --- mode: free --------------------------------------------------------------
# $n keys of one letter that no live card uses; else the first free run of
# numbers of any letter.
def free_mode($n):
  ([.[] | .cards[]? | select(.matchable) | .key] | unique) as $live
  | ([range(65; 91) | [.] | implode]) as $letters
  | ([$letters[] | . as $l | select($live | any(startswith($l)) | not)] | .[0]) as $unused
  | if $unused then [range(1; $n + 1) | "\($unused)\(.)"]
    else
      first($letters[] as $l | range(1; 101 - $n) as $from
            | [range($from; $from + $n) | "\($l)\(.)"]
            | select(. - $live == .)) // []
    end
  | join(" ");

# --- mode: asked -------------------------------------------------------------
# What `open` keeps of each gated row: a digest of the reason it is held for, and
# the title and project a brought-back row needs once the old one is archived.
def asked_mode($rows):
  (reduce $rows[] as $r ({};
     .[$r.id] = ({asked: ($r.reason | digest), title: $r.title, repo: $r.repo}
                 | with_entries(select(.value != null))))) as $by
  | map_values(. + ($by[.task] // {}) | if .also then .also |= map(. + ($by[.task] // {})) else . end);

$ARGS.named as $a
| if $a.mode == "cards" then cards_mode
  elif $a.mode == "card" then card_mode($a.file; $a.flags)
  elif $a.mode == "reply" then reply_mode($a.choices_only // false)
  elif $a.mode == "gate" then gate_mode($a.task; $a.rows[0]; $a.choices_only // false)
  elif $a.mode == "asked" then asked_mode($a.rows[0])
  elif $a.mode == "decision" then decision_mode($a.task)
  elif $a.mode == "missing" then missing_mode($a.rows[0]; $a.views[0]; $a.skips; $a.today; $a.since; $a.only)
  elif $a.mode == "free" then free_mode($a.n)
  else derive_mode($a.now // ""; $a.gates // {})
  end
