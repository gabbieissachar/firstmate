# fm-captain-ask.jq - the jq programs behind bin/fm-captain-ask.sh.
#
# One file, one mode picked with `--arg mode <mode>`; bin/fm-captain-ask-lib.sh
# and bin/fm-captain-ask.sh own how each is called, and the latter the contract.
#   cards     raw text on stdin (-R -s): the card grammar -> {cards: [...]} or {error: ...}
#   card      -n: the `card` display object from --argjson flags and --slurpfile file
#             -> {card: {...}} or {error: ...}
#   fixed     cards on stdin, --arg form: the choices code writes for that kind
#   check     {card, cards} on stdin, --argjson checked: what the kind still lacks
#             -> {error: ...} or {warnings: [...]}
#   template  -n, --arg form: the card line and the fields of that kind
#   render    a record on stdin: the card as text, in the order it is drawn
#   answers   derived records on stdin, --argjson family: the captain's answers on
#             that work, newest first
#   before    those answers on stdin: the lines `before` prints
#   earlier   {views, card, cards, answers} on stdin, --arg since, --argjson again
#   largest   a record on stdin: its three largest fields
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
#   chat-input    the captain's message as JSON on stdin -> {text, on} or {error: ...}
#   talk          derived records on stdin, --arg id: {root, newest, say, ids} of
#                 that card's talk, or {error: "gone"}
#   talk-carry    derived records on stdin, --argjson rev, --slurpfile new: that
#                 card with the
#                 talk of what it replaces
#   chat-note     [newest record, message] on stdin (-s), --arg say, --arg ask: the
#                 words the card's author is given
#   talk-waiting  every talk's lines with their root on stdin (-s), --argjson now:
#                 the captain's messages that have no answer, per talk
#   waiting-rows  [derived records, talk-waiting's result] on stdin (-s): the rows
#                 `waiting` prints
#   settle        one derived record on stdin, --arg key, --arg value: why words
#                 may not settle that question, or nothing
#   needs-button  one derived record on stdin, --arg key, --arg value: whether
#                 words given past the captain may not pick that choice
#   next-card     {record, changes, keys, rename} on stdin: the next version's
#                 card file and the draft that still stands
#   dropped-rows  {file, changes, cards} on stdin: that file without the table
#                 rows of choices the new lines dropped
#   changed       {old, new} on stdin: the parts that differ, as contract K7 names them
#   changed-words those names on stdin: the same in words
#   carried       {old, new, rename, skip} on stdin, --argjson all: the answers
#                 that go along to the next version, as events
#   keys-had      derived records on stdin, --arg id, --arg key: that key and
#                 the ones its question had before, joined with "|"
#   lineage       derived records on stdin, --arg id, --arg to: {ids, keys} of
#                 the card, every record joined to these two by `revises`
#   taken-back    derived records on stdin, --arg of, --arg key, --arg newest:
#                 {gate, was, live, base} of "Not what I meant"
#   stale-words   [derived records, chat lines] on stdin (-s), --arg id, --arg
#                 task, --argjson n, --argjson named: the keys answered by words
#                 the captain wrote again after
#   text-out      {views, gates, revised, allow} on stdin: why a message is out,
#                 or ""
#   texts-out     derived records on stdin, --argjson now: texts taken with
#                 nothing recorded since
#   drafted-since derived records on stdin, --arg id: whether a version with a
#                 draft was made from that one
#   talk-facts    one talk's lines on stdin (-s): what waits and what was said
#   guide-notes   [derived records, chat lines] on stdin (-s): the comments for
#                 the next card, newest first
# Plain jq 1.6 constructs only, so the same file runs on every supported jq.

def trim: gsub("^[[:space:]]+"; "") | gsub("[[:space:]]+$"; "");
def clean: gsub("[\u0001-\u001f\u007f]"; " ");
# Lower case. jq lowers only ASCII, so the Latin blocks are done by hand: upper
# and lower case sit 32 apart or next to each other there.
def lower:
  explode
  | map(if . >= 65 and . <= 90 then . + 32
        elif . >= 192 and . <= 222 and . != 215 then . + 32
        elif ((. >= 256 and . <= 311) or (. >= 330 and . <= 375) or (. >= 7680 and . <= 7829)
              or (. >= 7840 and . <= 7935)) and . % 2 == 0 then . + 1
        elif . == 416 or . == 431 then . + 1
        else . end)
  | implode;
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

# --- the kinds ---------------------------------------------------------------
# One map owns the kinds: what each must have, the choices code writes, which of
# them wait, and the fields `template` prints. `open`, `template` and the text
# rendering all read it, so they cannot disagree.
def choice($value): {value: $value, note: "", recommended: false};
def waits($value): choice($value) + {wait: true};

def kinds: {
  decision: {keys: [1, 1], options: [2, 7], need: ["advice", "serious", "notice"]},
  compare: {keys: [1, 12], options: [2, 4], need: ["advice"]},
  work: {keys: [1, 12], need: []},
  settled: {keys: [1, 6], need: [], fixed: [choice("close it"), waits("still-open")], questions_only: true},
  words: {keys: [1, 1], need: [], fixed: [waits("save as a draft") + {recommended: true}, waits("send it for me"),
          choice("do not send")], questions_only: true},
  live: {keys: [1, 1], need: [], fixed: [waits("drop it")]},
  you: {keys: [1, 1], need: [], fixed: [waits("done"), waits("I am stuck")]}
};

def kind_names: "decision, compare, work, settled, words, live or you";

# The choices only code writes, the two that follow a draft (F12) with them.
# `later` and `still-open` keep a call open on any kind, so a leader may list them.
# A message with a saved draft asks what became of it.
def draft_choices: [choice("I sent it"), waits("throw it away")];

def reserved:
  [(kinds[] | .fixed // [] | .[] | .value), (draft_choices[] | .value)]
  | map(ascii_downcase) | unique - ["still-open"];

def fixed_mode($form; $draft):
  (if $draft then draft_choices else kinds[$form].fixed end) as $f
  | if $f == null then {cards: .}
    elif any(.[]; (.options | length) > 0)
    then {error: "the choices of this kind are fixed: give only `KEY | question`"}
    else {cards: map(.options = $f | .recommended = ([$f[] | select(.recommended) | .value] | .[0] // null))}
    end;

# --- the fields of a card ----------------------------------------------------
# A shape is a string limit ({s: n}, code points), a word limit, a list, an
# object with its fields, or one of the few special values below.
def fields: {
  form: {any: true}, short: {s: 64}, why: {s: 80}, facts: {list: {s: 200}, max: 6},
  proof: {list: {o: {label: {s: 60}, path: {path: true}}, need: ["label", "path"]}, max: 6},
  old: {bool: true}, since: {date: true}, rank: {any: true}, back: {bool: true},
  asked: {o: {words: {s: 300}, at: {date: true}}, need: ["words"]},
  advice: {words: 25},
  serious: {o: {level: {level: true}, words: {s: 120}}, need: ["level", "words"]},
  notice: {s: 200},
  earlier: {list: {o: {ask: {s: 40}, key: {s: 3}, fit: {one: ["keeps", "changes"]}, words: {s: 160}},
                   need: ["ask", "key", "fit", "words"]}, max: 4},
  drawing: {drawing: true},
  q: {map: {o: {trade: {list: {s: 40}, max: 5}, because: {s: 200},
                choices: {map: {o: {gets: {s: 120}, gives: {s: 120}, now: {bool: true},
                                    levels: {list: {level: true}, max: 5}, words: {list: {s: 60}, max: 5},
                                    picture: {path: true}}}}}}},
  work: {o: {builds: {s: 200}, where: {s: 80}, who: {s: 80}, stops: {s: 160}}},
  message: {o: {text: {text: 4000}, to: {s: 120}, place: {s: 200}, link: {link: true}, reply_to: {s: 300},
                readers: {s: 120}}},
  live: {o: {system: {s: 120}, changes: {s: 200}, left_out: {s: 200}, undo: {s: 200}, checked: {s: 120},
             type: {s: 60}, task: {slug: true}}},
  steps: {list: {o: {text: {s: 160}, unblocks: {s: 120}}, need: ["text"]}, max: 8},
  check: {s: 160},
  folds: {o: {fits: {list: {s: 300}, max: 8}, wrong: {list: {s: 300}, max: 8},
              undo: {list: {s: 300}, max: 8}, source: {list: {s: 300}, max: 8}}}
};

def drawings: {
  dots: {o: {type: {any: true}, total: {count: 60}, on: {count: 60}, words: {s: 160}}, need: ["type", "total", "on"]},
  bars: {o: {type: {any: true}, unit: {s: 40}, words: {s: 160},
             rows: {list: {o: {label: {s: 60}, value: {number: true}, words: {s: 60}}, need: ["label", "value"]}, max: 8}},
         need: ["type", "rows"]},
  picture: {o: {type: {any: true}, path: {path: true}, words: {s: 160}}, need: ["type", "path"]}
};

def levels: ["low", "medium", "high"];
def blank_value: type == "string" and test("^\\s*<[^<>]+>\\s*$");

# Every way a value breaks its shape, each named by where it sits.
def shape_errors($shape; $at):
  def bad($what): "card \($at) \($what)";
  if blank_value then bad("still holds a <...> placeholder; fill it in")
  elif $shape.any then empty
  elif $shape.s then
    if type == "string" and ((clean | trim) | length > 0 and length <= $shape.s) then empty
    else bad("must be 1 to \($shape.s) characters") end
  elif $shape.text then
    if type == "string" and (trim | length > 0 and length <= $shape.text) then empty
    else bad("must be 1 to \($shape.text) characters") end
  elif $shape.words then
    if type == "string" and (trim | length > 0) and ([scan("[^[:space:]]+")] | length) <= $shape.words then empty
    else bad("must be one sentence of at most \($shape.words) words") end
  elif $shape.bool then if type == "boolean" then empty else bad("must be true or false") end
  elif $shape.date then
    if type == "string" and test("^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$") then empty
    else bad("must be a YYYY-MM-DD date") end
  elif $shape.level then
    . as $v | if any(levels[]; . == $v) then empty else bad("must be low, medium or high") end
  elif $shape.one then
    . as $v | if any($shape.one[]; . == $v) then empty else bad("must be \($shape.one | join(" or "))") end
  elif $shape.count then
    if type == "number" and . >= 0 and . <= $shape.count and . == floor then empty
    else bad("must be a whole number from 0 to \($shape.count)") end
  elif $shape.number then if type == "number" then empty else bad("must be a number") end
  elif $shape.link then
    if type == "string" and length <= 2000 and test("^https://[^[:space:]]+$") then empty
    else bad("must be an https:// address") end
  elif $shape.slug then
    if type == "string" and test("^[A-Za-z0-9._-]+$") then empty else bad("must be a task id") end
  elif $shape.path then
    if type == "string" and startswith("/") and (test("[\u0001-\u001f]") | not) then empty
    else bad("must be an absolute path") end
  elif $shape.list then
    if type != "array" then bad("must be a list")
    elif length > $shape.max then bad("takes at most \($shape.max)")
    else .[] | shape_errors($shape.list; $at) end
  elif $shape.map then
    if type != "object" then bad("must be an object")
    else to_entries[] | .key as $k | .value | shape_errors($shape.map; "\($at).\($k)") end
  elif $shape.drawing then
    if type == "array" then "a card has one drawing"
    elif type != "object" or (.type | type) != "string" or (.type as $t | drawings | has($t) | not)
    then bad("type must be dots, bars or picture")
    else shape_errors(drawings[.type]; $at) end
  else
    if type != "object" then bad("must be an object")
    else
      . as $v
      | (($v | keys_unsorted[]) as $k | select($shape.o | has($k) | not) | bad("has no field \($k)")),
        ((($shape.need // [])[]) as $k | select($v | has($k) | not) | bad("needs \($k)")),
        (($v | keys_unsorted[]) as $k | select($shape.o | has($k))
         | $v[$k] | shape_errors($shape.o[$k]; "\($at) \($k)"))
    end
  end;

# One-line fields are cleaned; the words of a message keep their line breaks.
def tidy($shape):
  if $shape.s then clean | trim
  elif $shape.text then gsub("[\u0001-\u0009\u000b-\u001f\u007f]"; " ")
  elif $shape.words then clean | trim
  elif $shape.list then map(tidy($shape.list))
  elif $shape.map then with_entries(.value |= tidy($shape.map))
  elif $shape.drawing then tidy(drawings[.type])
  elif $shape.o then with_entries(.key as $k | .value |= tidy($shape.o[$k]))
  else . end;

def card_errors:
  . as $c
  | (.form | select(. as $f | kinds | has($f | tostring) | not) | "--form must be \(kind_names)"),
    (keys_unsorted[] as $k | select(fields | has($k) | not) | "a card has no field \($k)"),
    (select(has("rank") and .rank != 1 and .rank != 2 and .rank != 3) | "card rank must be 1, 2 or 3"),
    (keys_unsorted[] as $k | select(fields | has($k)) | $c[$k] | shape_errors(fields[$k]; $k));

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
            {card: ($c | with_entries(.key as $k | .value |= tidy(fields[$k])))}
          end
      end
  end;

# --- mode: check -------------------------------------------------------------
# What each kind must still have, once the gates and go choices are known.
def listed: [.options[]? | select(.value != "later" and .value != "still-open")];

def work_gate: .gate != null and (.gate.mode == "release" or any(.gate.also[]?; .mode == "release"));
# The same for the whole call of a question: closing it starts what any of its
# questions names, so an answer to one of the others can be the one that does.
def call_holds_work($cards): .gate.task as $t
  | $t != null and any($cards[]; .gate != null and .gate.task == $t and work_gate);

def bare_qualities: ["cost", "price", "risk", "effort", "work", "time", "complexity", "delay"];

def trade_errors($key; $entry; $values):
  $entry.trade as $t
  | if $t == null then
      ($values[] as $v | select($entry.choices[$v].levels != null or $entry.choices[$v].words != null)
       | "\($key) has levels but no trade: name the qualities in q.\($key).trade")
    elif ($t | length) < 2 or ($t | length) > 5 then "the trade-off table of \($key) needs 2 to 5 qualities"
    elif ($t | map(lower | trim) | unique | length) != ($t | length)
    then "the trade-off table of \($key) names one quality twice"
    else
      ($t[] | select((ascii_downcase | trim) as $w | any(bare_qualities[]; . == $w))
       | "\"\(.)\" on \($key): high must be good: write what is gained, as in 'Save cost'"),
      ($values[] as $v | ($entry.choices[$v] // {}) as $row
       | select(($row.levels // [] | length) != ($t | length) or ($row.words // [] | length) != ($t | length))
       | "the trade-off table of \($key) needs one level and a few words for each quality of \"\($v)\""),
      (range(0; $t | length) as $i
       | [$values[] as $v | $entry.choices[$v].levels[$i]? // empty] as $column
       | select(($values | length) > 1 and ($column | length) == ($values | length) and ($column | unique | length) == 1)
       | "\"\($t[$i])\" on \($key) does not tell the choices apart")
    end;

def card_key_errors($form; $kind; $q):
  .key as $k | (listed | map(.value)) as $values | ($q[$k] // {}) as $e
  | ($e.choices // {} | keys_unsorted[] | . as $v | select(any($values[]; . == $v) | not)
     | "q.\($k) names \"\($v)\", which is no choice of that card"),
    (select($kind.options != null and $form != "work"
            and (($values | length) < $kind.options[0] or ($values | length) > $kind.options[1]))
     | "a \($form) card takes \($kind.options[0]) to \($kind.options[1]) choices on each question, and \($k) has \($values | length)"),
    (select(([$values[] as $v | select($e.choices[$v].now == true)] | length) > 1)
     | "only one choice of \($k) can be marked now"),
    trade_errors($k; $e; $values),
    (select($form == "decision" or $form == "compare")
     | listed[] | . as $o | ($e.choices[$o.value] // {}) as $row
     | select((($row.gets != null and $row.gives != null) or $row.picture != null
               or ($form == "compare" and $o.note != "")) | not)
     | "\"\($o.value)\" on \($k) needs gets and gives, or a picture"),
    (select($form == "settled" and $e.because == null) | "\($k) needs because: the proof that it is done");

def check_mode($checked; $revising):
  .card as $card | .cards as $cards | $card.form as $form | kinds[$form] as $kind | ($card.q // {}) as $q
  | any($cards[].options[]?; .recommended == true) as $advised
  | [(("short", "why") as $k | select($card[$k] == null) | "a card needs \($k)"),
     (select(($cards | length) > $kind.keys[1])
      | if $form == "decision" then "a decision card asks one question: use --form compare for more"
        else "a \($form) card takes at most \($kind.keys[1]) key\(if $kind.keys[1] == 1 then "" else "s" end)" end),
     ($q | keys_unsorted[] | . as $k | select(any($cards[]; .key == $k) | not)
      | "q names \($k), which is no card of this record"),
     (select($kind.fixed != null) | $cards[] | select(.gate == null)
      | "a \($form) card needs --gate on every key, and \(.key) has none"),
     (select($kind.questions_only == true or $form == "decision") | $cards[] | select(work_gate)
      | ([(.gate | select(.mode == "release") | .task), (.gate.also[]? | select(.mode == "release") | .task)]
         | .[0]) as $t
      | "\($t) is a piece of work: use --form work, compare, live or you"),
     # A new version may outlive its work: that was closed, or left off.
     (select($form == "work" and ($revising | not) and (any($cards[]; work_gate) | not))
      | "--form work starts a piece of work: gate one with --gate, or use --form decision"),
     (select($kind.fixed == null) | $cards[] | .key as $k | .options[]?
      | (.value | ascii_downcase) as $v
      | if any(reserved[]; . == $v)
        then "\"\(.value)\" on \($k) is a choice only code writes, on settled, words, live and you: use that --form, or other words"
        elif .recommended == true and ($v == "later" or $v == "still-open")
        then "\($k) recommends \(.value), which answers nothing: recommend another choice"
        else empty end),
     ($cards[] | card_key_errors($form; $kind; $q)),
     (select($advised) | $kind.need[] | . as $f | select($card[$f] == null)
      | "a \($form) card with a recommendation needs \($f)"),
     (select($kind.fixed == null and $card.advice == null
             and any($cards[].options[]?; .go == true and .recommended == true))
      | "a recommended go needs advice"),
     (select($form == "work" and $card.work.builds == null) | "a work card needs work.builds"),
     (select($form == "words") | ("text", "to", "place", "readers") as $f | select($card.message[$f] == null)
      | "a words card needs message.\($f)"),
     (select($form == "words" and ($checked | not)) | "a words card needs --checked"),
     (select($form == "live") | ("system", "changes", "undo", "checked", "type", "task") as $f
      | select($card.live[$f] == null) | "a live card needs live.\($f)"),
     (select($form == "you" and ($card.steps // [] | length) == 0) | "a you card needs steps, 1 to 8"),
     (select($form == "you" and $card.check == null) | "a you card needs check"),
     (select($card.drawing.type == "bars" and ($card.drawing.rows | length) == 0) | "drawing rows must not be empty"),
     (select($card.drawing.type == "dots" and $card.drawing.on > $card.drawing.total)
      | "drawing on is more than its total")]
  | if length > 0 then {error: .[0]}
    else {warnings: [select($form == "decision" or $form == "work") | select(($card.folds.fits // [] | length) == 0)
                     | "no folds.fits: say what exists and what is under way, or name the search that found nothing"]}
    end;

# --- mode: template ----------------------------------------------------------
# The card line and the fields of one kind, required ones first, each limit in
# the place of its value, so an unfilled one is refused.
def template_mode($form):
  "<up to 64>" as $short | "<up to 80>" as $why
  | {level: "<low, medium or high>", words: "<up to 120>"} as $serious
  | {fits: ["<up to 300>"], wrong: ["<up to 300>"], undo: ["<up to 300>"], source: ["<up to 300>"]} as $folds
  | def choices($a; $b): {("<choice>"): $a, ("<another choice>"): $b};
    def table: {
      trade: ["<up to 40>", "<up to 40>"],
      choices: choices(
        {gets: "<up to 120>", gives: "<up to 120>", levels: ["<high, medium or low>", "<high, medium or low>"],
         words: ["<up to 60>", "<up to 60>"]};
        {gets: "<up to 120>", gives: "<up to 120>", now: true,
         levels: ["<low, medium or high>", "<low, medium or high>"], words: ["<up to 60>", "<up to 60>"]})
    };
    (if $form == "decision" then
       ["B1 | <the question, up to 400> | <choice>* | <another choice>",
        {short: $short, why: $why, advice: "<up to 25 words>", serious: $serious, notice: "<up to 200>",
         q: {B1: table}, folds: $folds}]
     elif $form == "compare" then
       ["B1 | <the question, up to 400> | <choice>* -- <up to 200> | <another choice> -- <up to 200>",
        {short: $short, why: $why, advice: "<up to 25 words>", q: {B1: table}, folds: $folds}]
     elif $form == "work" then
       ["B1 | <the question, up to 400> | <choice>* | <another choice>",
        {short: $short, why: $why,
         work: {builds: "<up to 200>", where: "<up to 80>", who: "<up to 80>", stops: "<up to 160>"},
         advice: "<up to 25 words>", serious: $serious, notice: "<up to 200>", folds: $folds}]
     elif $form == "settled" then
       ["B1 | <the question, up to 400>",
        {short: $short, why: $why, q: {B1: {because: "<up to 200>"}}, folds: $folds}]
     elif $form == "words" then
       ["B1 | <the question, up to 400>",
        {short: $short, why: $why,
         message: {text: "<up to 4000>", to: "<up to 120>", place: "<up to 200>", readers: "<up to 120>",
                   reply_to: "<up to 300>"},
         folds: $folds}]
     elif $form == "live" then
       ["B1 | <the question, up to 400>",
        {short: $short, why: $why,
         live: {system: "<up to 120>", changes: "<up to 200>", undo: "<up to 200>", checked: "<up to 120>",
                type: "<up to 60>", task: "<task id>", left_out: "<up to 200>"},
         folds: $folds}]
     else
       ["B1 | <the question, up to 400>",
        {short: $short, why: $why, steps: [{text: "<up to 160>", unblocks: "<up to 120>"}], check: "<up to 160>",
         folds: $folds}]
     end)
    | .[0], (.[1] | tojson);

# --- mode: render ------------------------------------------------------------
# The card as text, in the order card-design draws it.
def effect($form; $cards):
  if any($cards[].options[]?; .go == true and .wait != true) then "Starts the work"
  elif any($cards[]; .gate != null) | not then "Records the answer"
  elif ($form == "words" or $form == "live" or $form == "you" or any($cards[]; work_gate)) | not then "Closes the call"
  else "Waits for you" end;

def section($title; $lines): if ($lines | length) == 0 then empty else $title, ($lines[] | "- \(.)") end;

def drawing_lines:
  if . == null then empty
  elif .type == "dots" then "Drawing: \(.on) of \(.total) dots\(if .words then " - \(.words)" else "" end)"
  elif .type == "bars" then
    "Drawing: bars\(if .unit then " in \(.unit)" else "" end)\(if .words then " - \(.words)" else "" end)",
    (.rows[] | "  \(.label): \(.value)\(if .words then " (\(.words))" else "" end)")
  else "Drawing: picture \(.path)\(if .words then " - \(.words)" else "" end)" end;

def render_question($card):
  .key as $k | ($card.q[$k] // {}) as $e
  | "", "\($k)  \(.question)",
    (if $e.because then "  Because: \($e.because)" else empty end),
    (.options[] | select(.value != "later") | . as $o | ($e.choices[$o.value] // {}) as $row
     | ([(if $o.recommended then "Recommended" else empty end),
         (if $row.now then "As it is now" else empty end),
         (if $o.go == true and $o.wait != true then "Starts the work" else empty end)] | .[0:2]) as $marks
     | "  ( ) \($o.value)" + (if ($marks | length) > 0 then "  [\($marks | join("] ["))]" else "" end),
       (if ($o.note // "") != "" then "      \($o.note)" else empty end),
       (if $row.gets then "      Gets: \($row.gets)" else empty end),
       (if $row.gives then "      Gives up: \($row.gives)" else empty end),
       (if $row.picture then "      Picture: \($row.picture)" else empty end)),
    (if $e.trade then
       "  Trade-offs (high is always good):",
       "    choice | " + ($e.trade | join(" | ")),
       (listed[] | .value as $v | ($e.choices[$v] // {}) as $row
        | "    \($v) | " + ([range(0; $e.trade | length) as $i
                             | "\($row.levels[$i] // "-") (\($row.words[$i] // "-"))"] | join(" | ")))
     else empty end);

def render_mode:
  . as $r | ($r.card) as $c | $r.cards as $cards
  | (if $c.asked then "\($c.asked.words)\(if $c.asked.at then " (\($c.asked.at))" else "" end)", "" else empty end),
    $r.title,
    ($c.advice // empty),
    (if $c.serious then "How serious: \($c.serious.level) - \($c.serious.words)" else empty end),
    (if $c.notice then "You would notice: \($c.notice)" else empty end),
    ($c.earlier[]? | "Your earlier answer (\(.fit))\(if .at then ", \(.at)" else "" end): \(.value // "-") - \(.words)"),
    ($c.drawing | drawing_lines),
    section("Facts:"; $c.facts // []),
    (if $c.work then
       section("The work:"; [($c.work | (if .builds then "Builds: \(.builds)" else empty end),
                              (if .where then "Where: \(.where)" else empty end),
                              (if .who then "Who: \(.who)" else empty end),
                              (if .stops then "Stops: \(.stops)" else empty end))])
     else empty end),
    (if $c.message then
       ([$cards[] | .own_text // empty] | .[0]) as $own
       | "The message\(if $c.message.to then " to \($c.message.to)" else "" end)\(if $c.message.place then ", in \($c.message.place)" else "" end)\(if $c.message.readers then ", read by \($c.message.readers)" else "" end)\(if $own then ", in the captain's words" else "" end):",
       (($own // $c.message.text // "") | sub("\n+$"; "") | split("\n")[] | if . == "" then ">" else "> \(.)" end),
       (if $c.message.reply_to then "It replies to: \($c.message.reply_to)" else empty end),
       (if $c.message.link then "Link: \($c.message.link)" else empty end)
     else empty end),
    (if $c.live then
       section("The live change:"; [($c.live | to_entries[] | "\(.key): \(.value)")])
     else empty end),
    (if $c.steps then "Steps:",
       (range(0; $c.steps | length) as $i | $c.steps[$i]
        | "\($i + 1). \(.text)\(if .unblocks then " (unblocks: \(.unblocks))" else "" end)")
     else empty end),
    (if $c.check then "Checked by: \($c.check)" else empty end),
    ($cards[] | render_question($c)),
    (if [($c.folds // {})[][], ($c.proof // [])[]] | length > 0 then "" else empty end),
    section("How This Fits:"; $c.folds.fits // []),
    section("What Could Go Wrong:"; $c.folds.wrong // []),
    section("How to Undo It:"; $c.folds.undo // []),
    section("Where This Comes From:"; ($c.folds.source // []) + [($c.proof // [])[] | "\(.label): \(.path)"]),
    "",
    "Answer line: " + ([$cards[] | "\(.key)=\(.recommended // "...")"] | join("; "))
      + (if any($cards[]; any(.options[]?; .value == "later")) then "   (Not now: KEY=later)" else "" end),
    effect($c.form; $cards);

# --- earlier answers ---------------------------------------------------------
# The same words: lower case, without punctuation and double spaces.
def plain: lower | gsub("[[:punct:]]+"; " ") | gsub("[[:space:]]+"; " ") | trim;

# The captain's answers on the records of $family, newest first. `later` is no
# answer, an answer taken back with `bring-back` is gone, and one copied from an
# older version is not one of its own. A call the leader dealt with and left held
# (`close --no-start`) was answered all the same.
# A newer version holds a copy of an answer that waited: the copy and its first
# one are one answer, closed or taken back when any version says so.
def answers_mode($family):
  (reduce $family[] as $id ({}; .[$id] = true)) as $in
  | [.[] | . as $v
     | select(any(($v.cards[]?.gate | select(. != null) | .task, (.also[]?.task)),
                  ($v.card | objects | .covers[]?), ($v.origin.task // empty), ($v.writer.task_id // empty);
                  $in[.] == true))
     | ($v.closed_tasks // []) as $closed
     | ([$v.brought_back[]?.task]) as $back
     | $v.cards[]? | select(.value != null and .value != "later")
     | {ask: (.answer_event.from // $v.id), key: .key, copied: (.copied == true), at: .answered_at,
        question: .question, value: .value, note: .note,
        form: (($v.card | objects | .form | strings) // null),
        back: (.gate != null and (.gate.task as $t | any($back[]; . == $t))),
        closed: (.gate != null and (.gate.task as $t | any($closed[]; . == $t))),
        tasks: [.gate | select(. != null) | .task, (.also[]?.task)],
        work: (.gate != null and (.gate.mode == "release" or any(.gate.also[]?; .mode == "release")))}]
  | group_by([.ask, .key])
  | map(select(any(.[]; .back) | not)
        | any(.[]; .closed) as $closed | any(.[]; .work) as $work | [.[].tasks[]] as $tasks
        | (map(select(.copied | not)) | .[0] // empty)
        | .closed = $closed | .work = $work
        | .tasks = reduce $tasks[] as $t (.tasks; if index([$t]) then . else . + [$t] end)
        | del(.copied, .back))
  | sort_by(.at) | reverse;

def before_lines:
  .[0:10][] | "\(.ask) \(.key) \((.at // "")[0:10]) \(.question) = \(.value)",
    (if .note then "Their words: \(.note | gsub("\n"; " "))" else empty end);

# What `open` does with the earlier answers: fill the ones the card names, refuse
# a question answered in the last 30 days unless --again says why, and hint at the
# rest. $since is the start of those days.
def earlier_mode($since; $again):
  .views as $views | .card as $card | .cards as $cards | .answers as $answers
  | ($again | map(.reason |= (clean | trim))) as $again
  | ([$again[] | select((.reason | length) == 0 or (.reason | length) > 160 or (.reason | blank_value))] | .[0].key) as $bare
  | [($card.earlier // [])[] | . as $e
     | ([$views[] | select(.id == $e.ask) | .cards[]?
          | select(.key == $e.key and .value != null and .value != "later")] | .[0]) as $a
     | if $a == null then {bad: "earlier names \($e.ask)#\($e.key), which has no recorded answer"}
       else $e + {value: $a.value, at: (($a.answered_at // "")[0:10])} end] as $named
  | ($named | map(select(.bad)) | .[0].bad) as $bad
  | if $bare then {error: "--again \($bare) needs a reason of 1 to 160 characters"}
    elif $bad then {error: $bad}
    else
      # "Start this work?" is asked of many tasks, so an answer on a piece of
      # work stops only a question on that same task. On a related task it is
      # hinted like any other earlier answer.
      [select($card.form != "settled") | $cards[] | . as $c | ($c.question | plain) as $q
       | [$c.gate | select(. != null) | .task, (.also[]?.task)] as $mine
       | ([$answers[] | select(.form != "settled" and .closed and (.at // "") >= $since
                               and (.question | plain) == $q
                               and ((.work | not) or any(.tasks[]; . as $t | any($mine[]; . == $t))))] | .[0]) as $m
       | select($m != null) | {key: $c.key, match: $m}] as $asked
      | ([$asked[] | select(.key as $k | any($again[]; .key == $k) | not)] | .[0]) as $refused
      | if $refused
        then {error: "\($refused.key) was answered on \($refused.match.at[0:10]) (\($refused.match.ask) \($refused.match.key), task \($refused.match.tasks[0])): \($refused.match.value). An answered question is not asked again; --again \($refused.key)=<reason> asks it anyway"}
        else
          ([$named[] | . as $n
            | ([$asked[] | select(.match.ask == $n.ask and .match.key == $n.key) | .key] | .[0]) as $k
            | ([$again[] | select(.key == $k)] | .[0].reason) as $r
            | if $r then . + {fit: "changes", words: $r} else . end]) as $named
          | ($named + [$asked[] | .key as $k | .match as $m
                     | select(any($named[]; .ask == $m.ask and .key == $m.key) | not)
                     | {ask: $m.ask, key: $m.key, fit: "changes",
                        words: ([$again[] | select(.key == $k)] | .[0].reason), value: $m.value, at: $m.at[0:10]}]) as $all
          | if ($all | length) > 4 then {error: "a card takes at most 4 earlier answers"}
            else
              {earlier: $all,
               unused: [$again[] | .key as $k | select(any($asked[]; .key == $k) | not) | $k],
               others: ([$answers[] | select(. as $a | any($all[]; .ask == $a.ask and .key == $a.key) | not)
                         | "\(.ask) \(.key) \((.at // "")[0:10]) \(.question[0:80]) = \(.value)"] | .[0:3])}
            end
        end
    end;

def largest:
  [((.card // {}) | to_entries[] | {name: "card.\(.key)", bytes: (.value | tojson | utf8bytelength)}),
   {name: "the questions", bytes: (.cards | tojson | utf8bytelength)}]
  | sort_by(-.bytes) | .[0:3] | map("\(.name) (\(.bytes) bytes)") | join(", ");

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
        ({value: $e.value,
          note: (if ($e | has("note")) then (if $e.note == "" then null else $e.note end) else .note end)}
         + (if ($e.text | type) == "string" then {text: $e.text} else {} end)) as $now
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
      copied: (($ans | length) > 0 and ($ans | last | .from) != null),
      answer_event: (if ($ans | length) > 0 then ($ans | last | del(.event, .key)) else null end),
      note: ($said.answers[$c.key].note // null),
      gate_closed: ($done or ($c.gate != null and $said.nostart[$c.gate.task // ""] != null)),
      matchable: ($state == "open" or ($state == "answered" and $c.gate != null and ($done | not)))
    }
  # Code wrote these choices, so a typed reply may spell them in any case.
  + (if kinds[($r.card | objects | .form | strings) // ""].fixed != null then {spelled: true} else {} end)
  # The captain's own words for a message, which came with the newest answer.
  + (if ($said.answers[$c.key].text | type) == "string" then {own_text: $said.answers[$c.key].text} else {} end);

# Where the text of a message is: taken and not put back, and sent.
def text_state:
  ([.[] | select(.event == "text_taken" or .event == "text_not_sent")] | last) as $last
  | {ever_taken: any(.[]; .event == "text_taken"),
     taken: (if $last.event == "text_taken" then {at: $last.at, session: ($last.session // "")} else null end),
     sent: ([.[] | select(.event == "sent")] | first
            | if . == null then null else {at: .at, link: (.link // "")} end)};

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
          brought_back: ($events | map(select(.event == "brought_back") | {task, new, key, record})),
          opened_sha: ($events | map(select(.event == "opened")) | (first // {}) | .sha // null)
        } + ($events | text_state))) as $views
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
  | (kinds[(.card | objects | .form | strings) // ""].fixed != null) as $fixed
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
       (if ($choices_only or $fixed) and ($unlisted | length) > 0
        then "free text on \($unlisted | join(","))" else empty end),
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

# --- the talk ----------------------------------------------------------------
# The captain's questions about a card stay beside it and are never an answer.
# The lines are kept in the events file of the card's first record (contract K7).

def where_named:
  test("^(title|asked|advice|serious|notice|earlier|facts|drawing|work|live|steps|check|trade|message|card|guide|fold\\.(fits|wrong|undo|source)|chat\\.[0-9]{1,2}|[A-Z][0-9]{1,2}(\\..{1,60})?)$");

# Words that may reach a terminal lose the second range of control characters,
# and what breaks a line or turns its direction around.
def talk_clean: gsub("[\u0001-\u001f\u007f-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]"; " ");
def one_line_text: talk_clean | trim;

def chat_input_mode:
  if type != "object" or ((.text // "") | type) != "string" or ((.on // []) | type) != "array"
     or ((.on // []) | any(type != "object" or ((.where // "") | type) != "string"
                           or ((.words // "") | type) != "string" or ((.text // "") | type) != "string"))
  then {error: "the message must be a JSON object {text, on: [{where, words, text}]}"}
  else
    {text: ((.text // "") | gsub("\r\n?"; "\n") | split("\n") | map(talk_clean) | join("\n") | trim),
     on: [(.on // [])[] | {where: ((.where // "") | one_line_text), words: ((.words // "") | one_line_text),
                          text: ((.text // "") | one_line_text)}]}
    | if (.text | length) > 2000 then {error: "the message is longer than 2000 characters"}
      elif (.on | length) > 12 then {error: "a message takes at most 12 comments"}
      elif .on | any(.where | where_named | not) then {error: "a comment names a part no card has"}
      elif .on | any((.words | length) > 300) then {error: "the words under a comment are longer than 300 characters"}
      elif .on | any(.text == "" or (.text | length) > 1000) then {error: "each comment takes 1 to 1000 characters"}
      elif .text == "" and (.on | length) == 0 then {error: "the message is empty"}
      else . end
  end;

# A card's talk is kept with its first record: the one `card.talk` names, when
# it is of this home and in the record's own chain of `revises`, else the record
# itself (contract K7; the reader uses the same rule). So a wrong value can never
# write into another card's talk. `open` writes `card.talk` on every newer
# version, so every version finds one talk.
def talk_ancestors($by): . as $have
  | ($have + [$have[] | $by[.] // empty | .revises[]?.id | strings] | unique)
  | if length == ($have | length) then . else talk_ancestors($by) end;
def talk_root($by; $id):
  ($by[$id].card.talk? // null) as $talk
  | if ($talk | type) == "string" and $by[$talk] != null and (([$id] | talk_ancestors($by)) | index($talk)) != null
    then $talk else $id end;

# The last of the records that revise this one in turn.
def talk_newest($views; $seen): . as $cur
  | ([$views[] | select(.withdrawn_reason == null and any(.revises[]?; .id == $cur))
      | select(.id as $i | $seen | index($i) | not)] | sort_by([.created_at, .id]) | last) as $next
  | if $next == null then $cur else $next.id | talk_newest($views; $seen + [$next.id]) end;

# `say` is the id a command must name to write into the talk <root>: the newest
# version, unless that one keeps another talk (it replaced two cards).
def talk_say($by; $root; $newest):
  if talk_root($by; $newest) == $root then $newest else $root end;

def talk_mode($id):
  . as $views
  | (INDEX($views[]; .id)) as $by
  | $by[$id] as $r
  | if $r == null or $r.state == "unreadable" or $r.state == "unsupported" then {error: "gone"}
    else talk_root($by; $id) as $root
      | ($id | talk_newest($views; [$id])) as $newest
      | {root: $root, newest: $newest, say: talk_say($by; $root; $newest),
         ids: [$views[] | select($by[.id] != null) | .id | select(talk_root($by; .) == $root)]}
    end;

# The card of a new version names the talk of what it replaces.
def talk_carry_mode($rev; $card):
  (INDEX(.[]; .id)) as $by
  | [$rev[].id | select($by[.] != null) | . as $i | talk_root($by; $i)] as $roots
  | (([$roots[] | select($by[.].has_chat == true)] | .[0]) // $roots[0]) as $talk
  | $card + (if $talk then {talk: $talk} else {} end);

# A comment meant for the author's next card asks for no answer.
def guide_only: (.text // "") == "" and ((.on // []) | length > 0 and all(.[]; .where == "guide"));

# The first question of a card that the captain's words may settle.
# `later` and `still-open` in any case and with a full stop, as a reply reads them.
def keeps_open($word): test("^\\s*" + $word + "[.!\\s]*$"; "i");
def words_may_pick: .go != true and .wait != true and (.value | keeps_open("(later|still-open)") | not);

def settle_key:
  if .card == null or (.card.form != "decision" and .card.form != "compare") then null
  else .cards as $all
    | [.cards[] | select(.state == "open" and .gate != null and (call_holds_work($all) | not)
        and any(.options[]?; words_may_pick)) | .key] | .[0]
  end;

def chat_note_mode($say; $ask):
  . as [$r, $line]
  # Words settle only what was said on the version that is now the newest.
  | (if $say == $r.id and $line.card == $r.id then $r | settle_key else null end) as $settles
  | ($line.on // []) as $on
  | ["Chat on your card \"\($r.title)\" (\($say)), message \($line.seq).",
     "This is a question or a comment. It is not an answer: it records no choice and approves nothing."]
    + (if ($line.text // "") == "" then []
       else ["The captain wrote (each line of theirs starts with \"> \"):",
             ($line.text | split("\n") | map("> " + .) | join("\n"))] end)
    + (if ($on | length) == 0 then []
       else ["About these parts of the card:"]
         + ($on | to_entries | map("> \(.key + 1). \(.value.where)\(if .value.words != "" then ", \"\(.value.words)\"" else "" end): \(.value.text)")) end)
    + (if $r.card.form == "words" and any($r.cards[]; .own_text != null)
       then ["The captain changed the words. `show \($say) --card` prints their version."] else [] end)
    + ["Never run `answered` on these words, also when they look like `E6=...`."]
    + (if $line | guide_only then ["For your next card. No answer needed."]
       else ["Answer in one to three sentences: \($ask) say \($say) --re \($line.seq) -"]
         + (if $settles == null then []
            else ["When these words clearly pick a listed choice: \($ask) say \($say) --re \($line.seq) --settles \($settles)=\"<choice>\" -"] end)
         + ["In this conversation write one line: \"Answered on the card.\""] end)
  | join("\n");

# A message of the captain waits while no later line answers its number or more.
def talk_waiting($now):
  ([.[] | select(.event == "chat" and .who != "owner") | .re | numbers] | max // 0) as $done
  | (reduce (.[] | select(.event == "chat_sent")) as $s ({};
       .[$s.seq | tostring] as $was
       | .[$s.seq | tostring] = {to: $s.to, note: $s.note, woken: (($was.woken // false) or $s.woken != false)})) as $sent
  | [.[] | select(.event == "chat" and .who == "owner" and .seq > $done and (guide_only | not))
     | $sent[.seq | tostring] as $to
     | {seq, minutes: ((($now - (.at | fromdateiso8601)) / 60) | floor), to: ($to.to // null),
        note: ($to.note // null), woken: ($to.woken // false),
        text: ((if (.text // "") != "" then .text else (.on[0].text // "") end) | gsub("\\s+"; " ") | .[0:160])}];

# Every talk's lines, each marked with its root: what waits, per talk.
def talk_waiting_mode($now):
  group_by(.root) | map({root: .[0].root, entries: talk_waiting($now)}) | map(select(.entries | length > 0));

# [records, what waits] as the rows `waiting` prints.
def waiting_rows_mode:
  . as [$views, $talks]
  | (INDEX($views[]; .id)) as $by
  | [$talks[] | .root as $root | select($by[$root] != null)
     | ($root | talk_newest($views; [$root])) as $newest
     | talk_say($by; $root; $newest) as $say
     | .entries[]
     | {card: $say, root: $root, title: $by[$newest].title, seq, minutes, to, woken,
        worker: (if .to == "worker" then ((.note // "") | sub("\\.inbox/.*$"; "")) else null end),
        gone: false, text}]
  | sort_by([-.minutes, .card, .seq]);

# Words settle only a plain question that nothing starts from and that has no
# answer yet. Everything else needs the button.
def settle_mode($key; $value):
  ([.cards[] | select(.key == $key)] | .[0]) as $c
  | ([$c.options[]? | select(.value == $value)] | .[0]) as $o
  | if .card == null or (.card.form != "decision" and .card.form != "compare")
    then "words settle only a decision or a compare card; the captain presses the button"
    elif $c == null then "no question \($key) on this card"
    elif $o == null then "\($value) is no listed choice of \($key)"
    elif ($value | keeps_open("later")) then "later needs the button"
    elif $o.go == true then "\($value) starts work, which needs the button"
    elif ($o | words_may_pick) | not then "\($value) leaves the call with you, so it needs the button"
    elif $c.gate == null then "\($key) has no gate, so it needs the button"
    elif (.cards as $all | $c | call_holds_work($all))
    then "\($key) is on a call that holds a piece of work, which needs the button"
    elif $c.state != "open" then "\($key) has an answer or is closed (\($c.state)); an answer by button is never replaced by words"
    else empty end;

# Words given past the captain (`answered` without --choices-only) may pick only a
# plain question of a decision or a compare card. A go, and any question of a call
# that holds work, can start it; the other kinds start, send, settle or close; and
# an answer given by button is never replaced.
def needs_button($key; $value):
  (.card.form // "decision") as $form | .cards as $all
  | any(.cards[] | select(.key == $key);
      ($form != "decision" and $form != "compare") or any(.options[]?; .value == $value and .go == true)
      or call_holds_work($all)
      or (.value != null and .value != $value and .answer_event.by != "words"));

# --- a new version -----------------------------------------------------------
# Objects field by field, lists as a whole, and null removes a field.
def merged($change):
  if ($change | type) != "object" or type != "object" then $change
  else reduce ($change | keys_unsorted[]) as $k (.;
    if $change[$k] == null then del(.[$k])
    else .[$k] = (.[$k] | merged($change[$k])) end)
  end;

# A stored card as a writer would give it: without what code fills.
def as_written:
  del(.covers, .checked_at, .changed, .talk)
  | if .message then del(.message.draft) else . end
  | if .earlier then .earlier |= map(del(.value, .at)) else . end;

def draft_keeps: ["text", "to", "place", "link", "reply_to"];

# {record, changes, keys, rename} -> {file, draft}: the card file of the next
# version and the draft that still stands. $own is the captain's own words for
# the message, $keys the questions that go on.
def next_card:
  .record as $r | .changes as $change | .rename as $rename | .keys as $keys
  | ([$r.cards[] | .own_text // empty] | .[0]) as $own
  | ($r.card | as_written) as $old
  | ($old
     | if .q then
         .q |= (with_entries(select(.key as $k | any($keys[]; . == $k)))
                | with_entries(.key |= ($rename[.] // .)))
       else . end
     | if $own and .message then .message.text = $own else . end) as $base
  | ($base | merged($change)) as $new
  | {file: $new,
     draft: (if $r.card.message.draft != null
                and all(draft_keeps[]; . as $f | $new.message[$f] == $r.card.message[$f])
             then $r.card.message.draft else null end)};

# A choice the new lines dropped takes its table row with it, unless the writer
# names it. {file, changes, cards} -> file.
def without_dropped_rows:
  .changes as $change | .cards as $cards | .file
  | if .q then
      .q |= with_entries(.key as $k
        | ([$cards[] | select(.key == $k) | .options[]?.value]) as $values
        | if .value.choices then
            .value.choices |= with_entries(select(.key as $v
              | any($values[]; . == $v) or ($change.q[$k].choices // {} | has($v))))
          else . end)
    else . end;

# What differs between two versions, in the names a comment uses (contract K7).
# {old, new: {title, cards, card}}
def changed_names:
  .old as $o | .new as $n | ($o.card // {}) as $a | ($n.card // {}) as $b
  | def card_fields: ["asked", "advice", "serious", "notice", "earlier", "facts", "drawing", "work",
                      "live", "steps", "check", "message"];
    def plain_earlier: (. // []) | map(del(.value, .at));
    ([(if $o.title != $n.title then "title" else empty end),
      (card_fields[] as $f
       | if $f == "earlier" then (if ($a.earlier | plain_earlier) != ($b.earlier | plain_earlier) then $f else empty end)
         elif $a[$f] != $b[$f] then $f else empty end),
      ($n.cards[] as $c | ([$o.cards[] | select(.key == $c.key)] | .[0]) as $was
       | select($was != null)
       | (if $was.question != $c.question or ($a.q[$c.key].because != $b.q[$c.key].because) then $c.key else empty end),
         (([$was.options[]?.value, $c.options[]?.value]
           | reduce .[] as $v ([]; if index([$v]) then . else . + [$v] end))[] as $v
          | ([$was.options[]? | select(.value == $v) | del(.wait)] | .[0]) as $x
          | ([$c.options[]? | select(.value == $v) | del(.wait)] | .[0]) as $y
          | select($x != $y or $a.q[$c.key].choices[$v] != $b.q[$c.key].choices[$v])
          | "\($c.key).\($v)"),
         (if $a.q[$c.key].trade != $b.q[$c.key].trade then "trade" else empty end)),
      (("fits", "wrong", "undo", "source") as $f
       | if ($a.folds[$f] // []) != ($b.folds[$f] // []) then "fold.\($f)" else empty end),
      (if any(("form", "short", "why", "proof", "rank", "back", "old", "since"); $a[.] != $b[.])
       then "card" else empty end)]
     | reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end) | .[0:12]);

def changed_words:
  {title: "the title", asked: "what you asked", advice: "the advice", serious: "how serious it is",
   notice: "what you would notice", earlier: "your earlier answers", facts: "the facts", drawing: "the drawing",
   work: "the work", live: "the live change", steps: "the steps", check: "the check", trade: "the trade-offs",
   message: "the message", "fold.fits": "How This Fits", "fold.wrong": "What Could Go Wrong",
   "fold.undo": "How to Undo It", "fold.source": "Where This Comes From", card: "the card"} as $words
  | map($words[.]
        // (if test("^[A-Z][0-9]{1,2}$") then "question \(.)"
            else "the choice \"\(sub("^[A-Z][0-9]{1,2}\\."; ""))\"" end))
  | join(", ");

# What an answer to <key> stands on: the card's drawing, the proof under the
# question, the names of its table, and the picked choice with its note and its
# row. A picture is told by its content, because every version keeps its own copy.
def stands_on($card; $options; $key; $value; $pictures):
  ($card.q[$key] // {}) as $q
  | {because: $q.because, trade: $q.trade,
     note: ([$options[]? | select(.value == $value) | .note] | .[0]),
     row: ($q.choices[$value] | if .picture? then .picture |= ($pictures[.] // .) else . end),
     drawing: ($card.drawing | if .path? then .path |= ($pictures[.] // .) else . end)};

# The events that carry the answers of <old record> to its next version. Work the
# leader left not started stays so there while every answer on it goes along. An
# answer goes along while its gate still waits for another question, unless the
# question or what the answer stands on changed. When every question of a gate
# has its answer, all start open. $all carries every answer ($skip aside), as a
# taken-back one needs.
# {old, new: {cards, card, revises}, rename, skip, pictures} with --argjson all
def carried($all):
  .old as $old | .new as $new | .rename as $rename | .skip as $skip | .pictures as $pictures
  | ($old.card.form == "words" and $old.card.message != ($new.card.message | del(.draft))) as $reworded
  | ($old.card.work != $new.card.work) as $reworked
  | [$old.cards[] | . as $c | ($rename[$c.key] // $c.key) as $key
     | ([$new.cards[] | select(.key == $key)] | .[0]) as $now
     # Only along `revises`: a question that stays behind gives no answer to
     # another one that took its key.
     | select($now != null and any($new.revises[]?; .key == $c.key and .id == ($c.src // $old.id)))
     | {c: $c, now: $now, key: $key}] as $pairs
  | [$pairs[] | . as $p
     | $p.c as $c | $p.now as $now
     | select($c.value != null and (any($skip[]; . == $c.key) | not))
     | select($all or ($c.gate != null
              and any($pairs[]; .c.gate.task == $c.gate.task and .c.value == null)))
     | ([$c.options[]? | select(.value == $c.value)] | .[0]) as $chosen
     | select($all or ($c.question == $now.question
              and ($chosen == null or any($now.options[]?; .value == $c.value))
              and stands_on($old.card; $c.options; $c.key; $c.value; $pictures)
                  == stands_on($new.card; $now.options; $p.key; $c.value; $pictures)
              and ($reworded | not)
              and ($chosen.go != true or ($reworked | not))))
     | ($c.answer_event // {}) as $e
     | {event: "card_answered", key: $p.key, value: $c.value, note: ($c.note // ""),
        at: $e.at, from: ($e.from // $old.id)}
       + ($e | with_entries(select(.key == "by" or .key == "re" or .key == "text" or .key == "text_sha")))]
  | . as $events
  | . + [($old.dealt_at // {}) | to_entries[] | .key as $t | .value as $at
         | [$pairs[] | select(.c.gate != null and any(.c.gate, .c.gate.also[]?; .task == $t)) | .key] as $keys
         | select(($keys | length) > 0 and all($keys[]; . as $k | any($events[]; .key == $k)))
         | {event: "gate_closed", task: $t, outcome: "no-start", at: $at}];

# Whether a message of this home's records is out, so no new card may ask to
# send it again. {views, gates, revised, allow}: the records behind `revised`
# are the same card, the others only share a call; `allow` is the record a draft
# is being recorded from.
def made_from($views; $id; $seen):
  [$views[] | select(.withdrawn_reason == null and any(.revises[]?; .id == $id)) | .id
   | select(. as $i | $seen | index($i) | not)]
  | . as $next | . + [$next[] as $n | made_from($views; $n; $seen + $next)[]] ;

def drafted_since($views; $id):
  made_from($views; $id; [$id]) as $ids
  | any($views[]; .id as $i | ($ids | index($i)) != null and .card.message.draft != null);

def stamp_of: (. // "") | split("#")[0];

def text_out:
  .views as $views | INDEX($views[]; .id) as $by | (.revised | talk_ancestors($by)) as $chain
  | ([.gates[] | ., (.also[]?) | {key: .task, value: {identity, mode, asked}}] | from_entries) as $tasks
  | .allow as $allow
  | [$views[] | . as $v | select($v.taken != null or $v.sent != null)
     | select($v.id != $allow or $v.sent != null)
     | (any($chain[]; . == $v.id)) as $same
     | ([$v.cards[]?.gate | select(. != null) | ., (.also[]?) | select($tasks[.task] != null)]) as $shared
     | if $v.sent != null then
         # A message that is out holds back only a call that still asks what its
         # card asked, and, with no call in common, the card's own next version.
         select(if ($shared | length) == 0 then $same
                else any($shared[]; . as $g | $tasks[.task] as $now
                  | ($g.identity | stamp_of) == ($now.identity | stamp_of) and $g.mode == $now.mode
                    and ($g.asked == null or $now.asked == null or $g.asked == $now.asked))
                end)
         | "This message went out at \($v.sent.at): \($v.sent.link). Run `sent \($v.id)` again to close each call that still asks what the card asked; one that asks something else now takes a new card (`open`, with --revises \($v.id)#<KEY> to keep the talk)."
       else
         select($same or ($shared | length) > 0)
         | select(drafted_since($views; $v.id) | not)
         | "The text was taken at \($v.taken.at). Look in the place first. When it was sent: `sent \($v.id) --link <address>`. When it was not: `take-text \($v.id) --not-sent \"<where you looked>\"`"
       end]
  | .[0] // "";

# Texts that were taken and nothing was recorded about since, oldest first.
def texts_out($now):
  . as $views
  | [.[] | select(.taken != null and .sent == null) | select(drafted_since($views; .id) | not)
     | {card: .id, title, kind: "text", taken: .taken.at,
        minutes: ((($now - (.taken.at | fromdateiso8601)) / 60) | floor)}
     | select(.minutes >= 15)]
  | sort_by([-.minutes, .card]);

# What one talk holds against an answer given past the captain: the lines of it
# (-s) -> {waiting: [seq], remark: bool}.
def talk_facts:
  ([.[] | select(.event == "chat" and .who != "owner") | .re | numbers] | max // 0) as $done
  | [.[] | select(.event == "chat" and .who == "owner")] as $mine
  | [$mine[] | select(.seq > $done and (guide_only | not))] as $waiting
  | {waiting: [$waiting[] | .seq],
     newest: ([$mine[] | select(guide_only | not) | .seq] | max // 0),
     remark: any($waiting[]; any(.on[]?; .where == "message"))};

# "This card missed something": the captain's comments for the next card.
def guide_notes:
  . as [$views, $lines]
  | (INDEX($views[]; .id)) as $by
  | [$lines[] | select(.event == "chat" and .who == "owner") | . as $l
     | select($by[$l.root] != null)
     | $l.on[]? | select(.where == "guide")
     | {card: ($l.root | . as $root | talk_newest($views; [$root])), at: $l.at, seq: $l.seq, words: (.words // ""), text}
     | . + {title: $by[.card].title}]
  | sort_by([.at, .seq]) | reverse;

# --- "not what I meant" ------------------------------------------------------
# The records of one card: <ids> and every record joined to them by `revises`,
# either way. A card that replaced two is joined to both.
def lineage($ids):
  . as $views
  | ($ids
     + [$views[] | select(.id as $i | $ids | index($i) != null) | .revises[]?.id]
     + [$views[] | select(any(.revises[]?; .id as $r | $ids | index($r) != null)) | .id]
     | unique) as $more
  | if ($more | length) == ($ids | unique | length) then $more else lineage($more) end;

# The key the question <key> of record <id> has, and every key it had before a
# version renamed it.
def keys_had($by; $id; $key):
  ((($by[$id].revision.renamed? // {}) | [to_entries[] | select(.value == $key) | .key] | .[0]) // $key) as $old
  | $key, ($by[$id].revises[]? | select(.key == $old) | keys_had($by; .id; $old));

# The key the question <key> of record <id> has on record <to>, followed through
# `revises` and each version's renames; nothing when no version leads there. A
# card `open` wrote names no new key, so it counts only when it keeps the call
# or the words.
def key_on($by; $id; $key; $to; $seen):
  if $id == $to then $key
  else ($by[$id].cards[]? | select(.key == $key)) as $was
    | first($by[]
        | select(.withdrawn_reason == null and any(.revises[]?; .id == $id and .key == $key))
        | . as $next | select($seen | index($next.id) | not)
        | (($next.revision.renamed? // {})[$key] // $key) as $k
        | ($next.cards[] | select(.key == $k)) as $now
        | select($next.revision != null or $now.gate.task == $was.gate.task or $now.question == $was.question)
        | key_on($by; $next.id; $k; $to; $seen + [$next.id]))
  end;

# "Not what I meant" on <key> of record <of>: the newest version with the
# questions of the taken-back call that it no longer carries. A question is told
# by where it came from, not by its key: the newest version may ask another one
# under a key that is free again, or the same one under a new key. `was` is the
# taken-back question's key on `base`, and `live` the other questions under its
# call's keys that still wait, which one card cannot hold beside them.
def taken_back($of; $key; $newest):
  . as $views
  | INDEX($views[]; .id) as $by
  | $by[$of] as $v | $by[$newest] as $n
  | def on_newest($c):
      [key_on($by; $of; $c.key; $newest; [$of]),
       ($n.cards[] | select(.key == $c.key and .gate != null and .gate.identity == $c.gate.identity) | .key)]
      | .[0];
    ([$v.cards[] | select(.key == $key)] | .[0]) as $taken
  | on_newest($taken) as $there
  | (([$n.cards[] | select(.key == $there) | .gate.task // empty] | .[0]) // $taken.gate.task) as $gate
  | [$v.cards[] | select(.gate != null and .gate.task == $gate) | . as $c
     | select(on_newest($c) == null) | . + {src: $of}] as $old
  | [$old[].key] as $keys
  | {gate: $gate, was: ($there // $key),
     live: [$n.cards[] | select(.matchable and (.key as $k | $keys | index($k) != null)) | .key],
     base: ($n
       | .cards = ([.cards[] | select(.key as $k | $keys | index($k) | not)] + $old)
       | if ($old | length) > 0 then .replies = ($v.replies + .replies | unique) else . end
       | if .card and (.card.q != null or $v.card.q != null) then
           .card.q = (((.card.q // {}) | with_entries(select(.key as $k | $keys | index($k) | not)))
                      + (($v.card.q // {}) | with_entries(select(.key as $k | $keys | index($k) != null))))
         else . end)};

# --- words the captain wrote again after ------------------------------------
# The answers by words on the call <task> of card <id> that the captain wrote
# again after: a message later than the answer's own one that answered no
# question of that call by words. A comment for the next card is no message
# here, <n> is the one about to settle a question, and the keys <named> are
# given again by the reply at hand.
def stale_words($id; $task; $n; $named):
  . as [$views, $lines]
  | INDEX($views[]; .id) as $by
  | talk_root($by; $id) as $root
  | [$by[$id].cards[] | select(.gate != null and .gate.task == $task and .answer_event.by == "words")
     | {key, root: talk_root($by; .answer_event.from // $id), seq: .answer_event.re}] as $words
  | [$lines[] | select(.event == "chat" and .who == "owner" and (guide_only | not))] as $mine
  | [$words[] | select(.key as $k | $named | index($k) | not)
     | . as $w
     | (([$mine[] | select(.root == $w.root and .seq == $w.seq) | .at] | .[0]) // "") as $when
     # A version that replaced two cards keeps one talk; there, later is by time.
     | select(any($mine[]; . as $m
         | (($m.root == $w.root and $m.seq > $w.seq)
            or ($w.root != $root and $m.root == $root and $m.at >= $when))
           and ($m.root != $root or $m.seq != $n)
           and (any($words[]; .root == $m.root and .seq == $m.seq) | not)))
     | .key]
  | join(",");

$ARGS.named as $a
| if $a.mode == "cards" then cards_mode
  elif $a.mode == "card" then card_mode($a.file; $a.flags)
  elif $a.mode == "fixed" then fixed_mode($a.form; $a.draft // false)
  elif $a.mode == "check" then check_mode($a.checked; $a.revising // false)
  elif $a.mode == "template" then template_mode($a.form)
  elif $a.mode == "render" then render_mode
  elif $a.mode == "answers" then answers_mode($a.family)
  elif $a.mode == "before" then before_lines
  elif $a.mode == "earlier" then earlier_mode($a.since; $a.again)
  elif $a.mode == "largest" then largest
  elif $a.mode == "reply" then reply_mode($a.choices_only // false)
  elif $a.mode == "gate" then gate_mode($a.task; $a.rows[0]; $a.choices_only // false)
  elif $a.mode == "asked" then asked_mode($a.rows[0])
  elif $a.mode == "decision" then decision_mode($a.task)
  elif $a.mode == "missing" then missing_mode($a.rows[0]; $a.views[0]; $a.skips; $a.today; $a.since; $a.only)
  elif $a.mode == "free" then free_mode($a.n)
  elif $a.mode == "chat-input" then chat_input_mode
  elif $a.mode == "talk" then talk_mode($a.id)
  elif $a.mode == "chat-note" then chat_note_mode($a.say; $a.ask)
  elif $a.mode == "talk-carry" then talk_carry_mode($a.rev; $a.new[0])
  elif $a.mode == "waiting-rows" then waiting_rows_mode
  elif $a.mode == "talk-waiting" then talk_waiting_mode($a.now)
  elif $a.mode == "settle" then settle_mode($a.key; $a.value)
  elif $a.mode == "needs-button" then needs_button($a.key; $a.value)
  elif $a.mode == "next-card" then next_card
  elif $a.mode == "dropped-rows" then without_dropped_rows
  elif $a.mode == "changed" then changed_names
  elif $a.mode == "changed-words" then changed_words
  elif $a.mode == "carried" then carried($a.all)
  elif $a.mode == "lineage" then lineage([$a.id, $a.to]) as $ids
    | {ids: $ids, keys: ([.[] | select(.id as $i | $ids | index($i) != null) | .cards[]?.key] | unique)}
  elif $a.mode == "keys-had" then INDEX(.[]; .id) as $by | [keys_had($by; $a.id; $a.key)] | unique | join("|")
  elif $a.mode == "taken-back" then taken_back($a.of; $a.key; $a.newest)
  elif $a.mode == "stale-words" then stale_words($a.id; $a.task; $a.n; $a.named)
  elif $a.mode == "text-out" then text_out
  elif $a.mode == "texts-out" then texts_out($a.now)
  elif $a.mode == "drafted-since" then drafted_since(.; $a.id)
  elif $a.mode == "talk-facts" then talk_facts
  elif $a.mode == "guide-notes" then guide_notes
  else derive_mode($a.now // ""; $a.gates // {})
  end
