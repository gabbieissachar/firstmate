# fm-captain-ask.jq - the jq programs behind bin/fm-captain-ask.sh.
#
# One file, three modes picked with `--arg mode <mode>`; bin/fm-captain-ask-lib.sh
# owns how each is called and bin/fm-captain-ask.sh owns the contract.
#   cards   raw text on stdin (-R -s): the card grammar -> {cards: [...]} or {error: ...}
#   reply   raw text on stdin (-R -s): the captain's reply -> {pairs: [{key, value}, ...]}
#   derive  a JSONL stream of {file, record} and {file, event} items on stdin (-n):
#           every record of one home with its derived state; see "derive" below.
# Plain jq 1.6 constructs only, so the same file runs on every supported jq.

def trim: gsub("^[[:space:]]+"; "") | gsub("[[:space:]]+$"; "");
def clean: gsub("[\u0001-\u001f\u007f]"; " ");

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

# --- mode: reply -------------------------------------------------------------
# The captain's keyed reply, read with the same grammar the reader uses:
# `\b(KEY)\s*=\s*([^;\n]*)`. A later pair for the same key wins, and a key with
# no value (`Z1=`) is no answer.
def reply_mode:
  {pairs: ([scan("\\b([A-Z][0-9]{1,2})\\s*=\\s*([^;\\n]*)")
            | {key: .[0], value: (.[1] | clean | trim | .[0:200])}]
           | map(select(.value != ""))
           | reduce .[] as $p ([]; map(select(.key != $p.key)) + [$p]))};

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

def card_view($r; $events; $revised; $now; $gates):
  . as $c
  | ($events | map(select(.event == "card_answered" and .key == $c.key))) as $ans
  | (if $c.gate then ($gates[$c.gate.task] // null) else null end) as $g
  | ($r.expires_at // (if $c.gate then null else plus_days($r.created_at; 14) end)) as $exp
  | (if ($revised | any(.id == $r.id and .key == $c.key)) then "superseded"
     elif ($events | any(.event == "withdrawn")) then "withdrawn"
     elif ($ans | length) > 0 then "answered"
     elif $g != null and $g.open == true and ($g.identity // "") != ($c.gate.identity // "") then "stale"
     elif $g != null and $g.open == false then "closed-elsewhere"
     elif $exp != null and $exp < $now then "expired"
     else "open" end) as $state
  | ($c.gate != null and ($events | any(.event == "gate_closed" and .task == $c.gate.task))) as $closed
  | $c + {
      state: $state,
      value: (if ($ans | length) > 0 then ($ans | last | .value) else null end),
      gate_closed: $closed,
      matchable: ($state == "open" or ($state == "answered" and $c.gate != null and ($closed | not)))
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
  | ([$good[] | (.record.revises // [])[]]) as $revised
  | ($good | map(
      .file as $file | (.record + {id: ($file | fkey)}) as $r
      | ($evs | map(select(.file == (($file | fkey) + ".events")) | .event)) as $events
      | ($r.cards | map(card_view($r; $events; $revised; $now; $gates))) as $cards
      | $r + {
          cards: $cards,
          state: record_state($cards),
          withdrawn_reason: ($events | map(select(.event == "withdrawn")) | (last // {}) | .reason // null),
          replies: ($events | map(select(.event == "replied") | .text)),
          answered: ($cards | map(select(.state == "answered") | .key)),
          open: ($cards | map(select(.state == "open") | .key)),
          opened_sha: ($events | map(select(.event == "opened")) | (first // {}) | .sha // null)
        })) as $views
  | ($recs - $good | map({id: ((.file // "unknown") | fkey), state: (if .unreadable then "unreadable" else "unsupported" end),
                          schema: (.record.schema? // null), cards: []})) as $skipped
  | ($views + $skipped) | sort_by([(.created_at // ""), .id]);

$ARGS.named as $a
| if $a.mode == "cards" then cards_mode
  elif $a.mode == "reply" then reply_mode
  else derive_mode($a.now // ""; $a.gates // {})
  end
