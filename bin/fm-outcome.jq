# fm-outcome.jq - the outcomes file's checks, edits and views for
# bin/fm-outcome.sh, whose header owns the format, the limits and the
# next-mover rule.
#
# --arg mode validate   -s, input: the file's text. Prints why it is malformed,
#                       or nothing.
# --arg mode who        -n, --arg value <w>. Prints the who object, or nothing.
# --arg mode fields     -n, --argjson p {name?, next?}. Prints why a value is
#                       refused, or nothing.
# --arg mode apply      input: a valid document. --arg op, --argjson p,
#                       --arg now, --arg home, --slurpfile open (an object whose
#                       keys are the open row ids). Prints the new document, or
#                       ["refused", why].
# --arg mode list|check|json  input: the document. --arg home, --slurpfile rows,
#                       --slurpfile live, and for check --arg since.
# --arg mode calls      -n. --arg task, --slurpfile rows, related, carded.
#                       Prints {total, questions, shown[]}: the calls `landed`
#                       shows, of how many.
# --arg mode landed     -n. --arg task, --slurpfile calls (as `calls` printed
#                       it), used; --arg home_dir, ask, report, dir. Prints the
#                       lines `landed` shows.

def kinds: ["owner", "agent", "person", "date", "nobody"];

def line_of($max): type == "string" and length <= $max and (test("[[:cntrl:]]") | not);
def text_of($max): line_of($max) and test("\\S");
def slug_ok: type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9-]{0,63}\\z") and . != "none";
def stamp_ok: type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z");

def date_ok:
  . as $d
  | type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}\\z")
    and ((try ($d + "T00:00:00Z" | fromdateiso8601 | todateiso8601 | .[:10]) catch "") == $d);

def who_ok:
  type == "object"
  and (.kind as $k | any(kinds[]; . == $k))
  and ((has("label") | not) or (.label | line_of(64)))
  and (.kind != "person" or (.label | text_of(64)))
  and (.kind != "date" or (.label | date_ok));

def problem:
  if type != "object" then "it is not a JSON object"
  elif .schema != "outcomes.v1" then "its schema is not outcomes.v1"
  elif (.outcomes | type) != "array" then "its outcomes are not a list"
  elif (.items | type) != "object" then "its items are not an object"
  else first(
    (.outcomes[]
     | if type != "object" then "an outcome is not an object"
       elif (.slug | slug_ok | not) then "an outcome has no usable slug"
       elif (.name | text_of(64) | not) then "outcome \(.slug) has a bad name"
       elif (.next | line_of(120) | not) then "outcome \(.slug) has a bad next move"
       elif (.who | who_ok | not) then "outcome \(.slug) has a bad who"
       elif (.moved_at | stamp_ok | not) then "outcome \(.slug) has a bad moved_at"
       else empty end),
    (if ([.outcomes[].slug] | length != (unique | length)) then "a slug is listed twice" else empty end),
    (.items | to_entries[]
     | if (.value | type) != "object" then "item \(.key) is not an object"
       elif (.value | has("outcome")) and (.value.outcome | slug_ok | not) then "item \(.key) has a bad outcome"
       elif (.value | has("who")) and (.value.who | who_ok | not) then "item \(.key) has a bad who"
       else empty end),
    "")
  end;

def parse_who($w):
  (if $w == "owner" or $w == "agent" or $w == "nobody" then {kind: $w}
   elif $w | startswith("person:") then {kind: "person", label: ($w | ltrimstr("person:"))}
   elif $w | startswith("date:") then {kind: "date", label: ($w | ltrimstr("date:"))}
   else null end)
  | select(. != null and who_ok);

def field_problem($p):
  if ($p | has("name")) and ($p.name | text_of(64) | not) then "a name is 1 to 64 characters on one line"
  elif ($p | has("next")) and ($p.next | line_of(120) | not) then "a next move is at most 120 characters on one line"
  else empty end;

def some($ids):
  ($ids[:10] | join(" "))
  + (if ($ids | length) > 10 then " (and \(($ids | length) - 10) more)" else "" end);

def at_index($slug): .outcomes | map(.slug) | index($slug);

def refused($why): ["refused", $why];

def change($op; $p; $now; $open):
  ([($p.ids // [])[] | select($open[.] | not)]) as $gone
  | if ($gone | length) > 0 then refused("not an open row of this backlog: \(some($gone))")
    elif $op == "add" then
      if at_index($p.slug) != null then refused("there is already an outcome \($p.slug)")
      else .outcomes += [{slug: $p.slug, name: $p.name, next: ($p.next // ""),
                          who: ($p.who // {kind: "nobody"}), moved_at: $now}]
      end
    elif $op == "set" then
      at_index($p.slug) as $i
      | if $i == null then refused("there is no outcome \($p.slug)")
        else .outcomes[$i] as $old
          | ($old + ($p | {name, next, who} | with_entries(select(.value != null)))) as $new
          | .outcomes[$i] =
              (if $new.next != $old.next or $new.who != $old.who then $new + {moved_at: $now} else $new end)
        end
    elif $op == "retire" then
      at_index($p.slug) as $i
      | if $i == null then refused("there is no outcome \($p.slug)")
        else [.items | to_entries[] | select(.value.outcome == $p.slug and $open[.key]) | .key] as $named
          | if ($named | length) > 0 then refused("open rows still name \($p.slug): \(some($named))")
            else del(.outcomes[$i])
              | .items |= with_entries(if .value.outcome == $p.slug then .value |= del(.outcome) else . end)
            end
        end
    elif $op == "assign" then
      if $p.to != "none" and at_index($p.to) == null then refused("there is no outcome \($p.to)")
      else reduce $p.ids[] as $id
             (.; if $p.to == "none" then del(.items[$id].outcome) else .items[$id].outcome = $p.to end)
      end
    elif $op == "who" then
      reduce $p.ids[] as $id
        (.; if $p.who == null then del(.items[$id].who) else .items[$id].who = $p.who end)
    elif $op == "landed" then
      (.items[$p.id].outcome // null) as $slug
      | (if $slug == null then null else at_index($slug) end) as $i
      | if $i == null then . else .outcomes[$i].moved_at = $now end
    else refused("unknown change \($op)")
    end;

# A row closed since it was assigned loses its entry at the next write, unless
# that write is `landed`: its open set was read before the lock.
def write_change($op; $p; $now; $home; $open):
  change($op; $p; $now; $open)
  | if type == "array" then .
    else
      (if $op == "landed" then .
       else .items |= with_entries(select($open[.key] and (.value | type) == "object" and .value != {}))
       end)
      | .schema = "outcomes.v1" | .home = $home | .at = $now
    end;

# Who moves next for one open row; first match wins.
def mover($item; $live):
  if $item.who then $item.who
  elif .held and .until != null then {kind: "date", label: .until}
  elif .captain then {kind: "owner"}
  elif .held and .hold_kind == "external" then {kind: "person", label: "outside"}
  elif (.blocked_by | length) > 0 then {kind: "agent", label: ("after \(.blocked_by[0])" | .[:64])}
  elif .held then {kind: "nobody", label: (.hold_kind // "none")}
  elif .state != "in_flight" then {kind: "nobody", label: "not started"}
  elif $live[.id].resting then {kind: "nobody", label: "resting"}
  elif $live[.id].meta then {kind: "agent", label: (.id | .[:64])}
  else {kind: "nobody", label: "no worker"}
  end;

def view($home; $rows; $live):
  . as $doc
  | ([$doc.outcomes[] | {(.slug): true}] | add // {}) as $known
  | [$rows[] | select(.state != "done")
     | ($doc.items[.id] // {}) as $item
     | {id, title: (.title + (if .title_cut then "..." else "" end)), state, call: .captain,
        who: mover($item; $live),
        outcome: (if $item.outcome != null and $known[$item.outcome] then $item.outcome else null end)}] as $items
  | {schema: "outcomes-list.v1", home: $home, at: ($doc.at // null),
     outcomes: [$doc.outcomes[] | .slug as $slug | [$items[] | select(.outcome == $slug)] as $mine
       | . + {counts: {open: ($mine | length),
                       in_flight: ([$mine[] | select(.state == "in_flight")] | length),
                       calls: ([$mine[] | select(.call)] | length)},
              items: [$mine[] | del(.outcome)]}],
     unsorted: [$items[] | select(.outcome == null) | del(.outcome)]};

def who_text: if .label then "\(.kind) (\(.label))" else .kind end;

def list_text:
  (if (.outcomes | length) == 0 then "no outcomes yet; add one with: bin/fm-outcome.sh add <slug> --name '<text>'"
   else .outcomes[]
     | "\(.slug) - \(.name)\n"
       + "  next: \(if .next == "" then "-" else .next end)\n"
       + "  who: \(.who | who_text) | moved \(.moved_at[:10])"
       + " | open \(.counts.open), in flight \(.counts.in_flight), calls \(.counts.calls)"
   end),
  "no outcome: \(.unsorted | length) open rows";

def group($label): "\($label): \(length)", (if length > 0 then "  " + some(.) else empty end);

def check_text($rows; $since):
  ([.unsorted[].id] | group("open rows with no outcome")),
  ([(.outcomes[].items[]), .unsorted[] | select(.who.kind == "nobody") | .id] | group("rows nobody moves next")),
  ([.outcomes[] | select(.counts.open == 0) | .slug] | group("outcomes with no open row")),
  (if $since == "" then "titles over 64: not checked without config/task-rules"
   else [$rows[] | select(.state != "done" and (.title | length) > 64 and (.created // "") >= $since) | .id]
     | group("titles over 64 filed on or after \($since)")
   end);

# --- landed ------------------------------------------------------------------

def one_cut($n): if length > $n then .[:$n - 3] + "..." else . end;

# The calls to show: those the row says it settles, then those tied to the row
# itself, then those one step further, ten in all.
def settle_calls($task; $rows; $related; $carded):
  (INDEX($rows[]; .id)) as $by_id
  | ($by_id[$task] // {}) as $row
  | [($row.body // "") | split("\n")[] | select(startswith("Settles call: "))
     | ltrimstr("Settles call: ") | sub("\\s+$"; "")] as $named
  | [$related[]
     | select(.id != $task)
     | .id as $id
     | .reason as $reason
     | $by_id[$id] as $call
     | any($named[]; . == $id) as $says
     # A scout raises calls; it does not settle the ones that came out of it.
     | select($says or $row.kind != "scout"
              or ($call.origin != $task and ($call.reports | index("data/\($task)/report.md") | not)))
     # The stamp ties a card to this hold: a card on an earlier hold does not count.
     | select(any($carded[]; .task == $id and .stamp == ($call.hold_set // "")) | not)
     | {id: $id, question: ($call.kind == "captain"), title: $call.title, hold: ($call.reason // ""),
        cut: ($call.title_cut // false),
        why: (if $says then "this row says it settles it" else $reason end),
        near: (if $says then 0 elif $reason | endswith(" \($task)") then 1 else 2 end)}]
  | {total: length, questions: ([.[] | select(.question)] | length),
     shown: (sort_by([.near, (if .question then 0 else 1 end)]) | .[:10])};

def free_letter($used):
  [("KLMNPQRSTUVWXYZABCDEFGHJ" / "")[] | . as $letter | select(any($used[]; startswith($letter)) | not)][0];

def settled_command($task; $calls; $letter; $home_dir; $ask; $report; $dir):
  [$calls[:6] | to_entries[] | .value + {key: "\($letter)\(.key + 1)"}] as $keyed
  | ("\($dir)/settled-card.json" | @sh) as $file
  | ({q: ([$keyed[] | {(.key): {because: "<what shows it is settled>"}}] | add)} | tojson | @sh) as $card
  | "  mkdir -p \($dir | @sh) && printf '%s' \($card) > \($file)",
    "  printf '%s\\n' "
      + ([$keyed[] | "\(.key) | Is this settled: \(.title | gsub("\\|"; "/") | sub("[?.!\\s]+$"; "") | one_cut(300))?"
          | @sh] | join(" "))
      + " \\",
    "    | FM_HOME=\($home_dir | @sh) \($ask | @sh) open --form settled"
      + " --title \("Looks settled after \($task)" | one_cut(120) | @sh) \\",
    "      --short \("Looks settled after \($task)" | one_cut(64) | @sh)"
      + " --why \("\($task) is finished and these are still open" | one_cut(80) | @sh)"
      + (if $report == "" then "" else " --proof \("Report=\($report)" | @sh)" end)
      + " --card-file \($file)"
      + ([$keyed[] | " --gate " + ("\(.key)=\(.id)" | @sh)] | join(""));

def landed_text($task; $calls; $used; $home_dir; $ask; $report; $dir):
  [$calls.shown[] | select(.question)] as $questions
  | [$calls.shown[] | select(.question | not)] as $work
  | ($calls.total - ($calls.shown | length)) as $more
  | free_letter($used) as $letter
  | if $calls.total == 0 then empty
    else
      "calls this work may settle (\($task)):",
      ($questions[] | "  \(.id) (\(.why)): \(.title | one_cut(120))",
        (if .hold == "" then empty else "    held: \(.hold | gsub("\\s+"; " ") | one_cut(200))" end)),
      ($work[] | "  \(.id) (\(.why)): \(.title | one_cut(120))",
        "    a piece of work held for the captain, so no card: an answer must never mark work as Done"),
      (if $more > 0 then "  (and \($more) more)" else empty end),
      (if ($questions | length) == 0 then empty
       elif $letter == null then
         "No card key letter is free, so there is no command: answer or close an open card,"
           + " then run bin/fm-outcome.sh landed \($task)"
       else "Check each against what landed. To ask the captain whether they are settled"
              + (if $calls.questions > 6 then " (the first 6 of \($calls.questions))" else "" end)
              + ", fill in the <...> and run:",
         settled_command($task; $questions; $letter; $home_dir; $ask; $report; $dir)
       end)
    end;

$ARGS.named as $a
| if $a.mode == "validate" then
    if length != 1 then "it is not one JSON document" else .[0] | problem end
  elif $a.mode == "who" then parse_who($a.value)
  elif $a.mode == "fields" then field_problem($a.p)
  elif $a.mode == "apply" then write_change($a.op; $a.p; $a.now; $a.home; $a.open[0])
  elif $a.mode == "json" then view($a.home; $a.rows[0]; $a.live[0])
  elif $a.mode == "list" then view($a.home; $a.rows[0]; $a.live[0]) | list_text
  elif $a.mode == "check" then view($a.home; $a.rows[0]; $a.live[0]) | check_text($a.rows[0]; $a.since)
  elif $a.mode == "calls" then settle_calls($a.task; $a.rows[0]; $a.related[0]; $a.carded[0])
  elif $a.mode == "landed" then
    landed_text($a.task; $a.calls[0]; $a.used[0]; $a.home_dir; $a.ask; $a.report; $a.dir)
  else error("fm-outcome: unknown mode")
  end
