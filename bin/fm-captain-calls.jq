# fm-captain-calls.jq - row shaping and related-call matching for
# bin/fm-captain-calls-lib.sh, which owns the row shape and the matching rule.
#
# --arg mode rows     input: the `tasks-axi list` table as objects of strings.
# --arg mode reread   input: the same; prints the ids of the calls to read in full.
# --arg mode related  -n, input: the shaped rows; also --arg task, --rawfile text.
# --arg mode family   the same input; the ids related builds on its way.

# tasks-axi prints "-" for a value a row does not have.
def none: if . == null or . == "" or . == "-" then null else . end;

# A shortened field ends with a notice that names its own task.
def uncut($id):
  "\n... (truncated, " as $mark
  | if endswith(" chars total - use show \($id) --full to see complete text)") and contains($mark)
    then {text: (split($mark) | .[:-1] | join($mark)), cut: true}
    else {text: ., cut: false}
    end;

# The first nonblank value that follows $prefix at the start of a line.
def line_value($prefix):
  [.[] | select(startswith($prefix)) | ltrimstr($prefix)
   | sub("^\\s+"; "") | sub("\\s+$"; "") | select(. != "")] | .[0];

def report_paths:
  [scan("(?<![A-Za-z0-9_-])data/[A-Za-z0-9_][A-Za-z0-9._-]*/report\\.md(?![A-Za-z0-9_-])")];

def unique_in_order: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);

def shape:
  .id as $id
  | ((.title // "") | uncut($id)) as $title
  | ((.body // "") | uncut($id)) as $body
  # A shortened body ends part way through a line, which is not a whole value.
  | ($body.text | split("\n") | if $body.cut then .[:-1] else . end) as $lines
  | (.hold_reason | none) as $reason
  | {
      id: $id,
      state,
      kind,
      repo: (.repo | none),
      title: $title.text,
      captain: (.state != "done" and .hold_kind == "captain"),
      held: (.held == "yes"),
      until: (.hold_until | none),
      created: (.created | none),
      blocked_by: (if .blocked_by == "none" then [] else (.blocked_by // "") | split(",") end),
      priority: (.priority | none | if . == null then null else tonumber? // . end),
      reason: $reason,
      hold_set: ([$body.text | split("\n") | .[0] // ""
        | capture("^Captain hold set: (?<at>[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
        | .at] | .[0]),
      origin: ($lines | line_value("Captain hold origin: ") // line_value("Origin: ")),
      reports: ([($reason // ""), $body.text | report_paths | .[]] | unique_in_order),
      body: ($body.text | none),
      cut: ($title.cut or $body.cut)
    };

# Whole words in the sense of task ids: a sentence's full stop is not part of one.
def words: [scan("[A-Za-z0-9._-]+") | sub("^\\.+"; "") | sub("\\.+$"; "") | select(. != "")];

def path_ids: [scan("(?<![A-Za-z0-9_-])data/([A-Za-z0-9_][A-Za-z0-9._-]*)/") | .[0]];

# tasks-axi counts UTF-16 units, so a character such as an emoji counts two.
def units: [explode[] | if . > 65535 then 2 else 1 end] | add // 0;

# A shortened field can end part way through a word, which must not read as the
# id it happens to spell. Only a field right at its limit (title 80, body 500)
# was cut: a body read in full is longer.
def whole_words($cut; $limit):
  (. // "") | if $cut and units == $limit then sub("[A-Za-z0-9._-]+$"; "") else . end;

def row_text:
  [(.cut as $cut | .title | whole_words($cut; 80)),
   (.reason // ""),
   (.cut as $cut | .body | whole_words($cut; 500))]
  | join("\n");

# The ids one id leads to: those its text names, and the longest other row id that
# it extends.
def leads($rows; $known; $id; $text):
  [(($text | words | map(select($known[.]))) + ($text | path_ids))[]
   | {id: ., why: "named by \($id)"}]
  + ([$rows[].id | select(. as $short | $id | startswith($short + "-"))]
     | if length == 0 then [] else [{id: max_by(length), why: "id prefix of \($id)"}] end);

def add_new: reduce .[] as $lead ({}; if has($lead.id) then . else .[$lead.id] = $lead.why end);

# The task, the ids its text names and its prefix parent, then the same once
# more for those, each with why it is there.
def found($task; $text):
  . as $rows
  | ([$rows[] | .id, (.origin // empty) | {(.): true}] | add // {}) as $known
  | (INDEX($rows[]; .id)) as $by_id
  | {($task): "this task"} as $start
  | (leads($rows; $known; $task; $text) | add_new) as $first
  | ($start + ($first | del(.[$task]))) as $near
  | ([$first | keys_unsorted[] | select(. != $task)
      | . as $id
      | leads($rows; $known; $id; ($by_id[$id] // null | if . == null then "" else row_text end))[]]
     | add_new) as $second
  | $second + $near;

def related($task; $text):
  . as $rows
  | found($task; $text) as $found
  | [$rows[] | select(.captain)
     | . as $row
     | (if $found[$row.id] then $found[$row.id]
        elif $row.origin != null and $found[$row.origin] then "origin \($row.origin)"
        elif ($row | row_text | words | index($task)) then "names \($task)"
        else null
        end) as $why
     | select($why != null)
     | {id: $row.id, reason: $why}];

# The same work: that set and the origins of the rows in it.
def family($task; $text):
  . as $rows
  | found($task; $text) as $found
  | [($found | keys[]), ($rows[] | select($found[.id]) | .origin // empty)] | unique;

# The calls whose recorded answer sits above an origin the listing may have cut.
def reread:
  .[]
  | select(shape | .captain and .cut
      and ((.body // "") | contains("Resolution recorded by fm-captain-hold.")))
  | .id;

# No rows at all is a failed read, never an empty backlog.
def one_home_rows:
  [inputs]
  | if length == 1 and (.[0] | type) == "array" then .[0]
    else error("fm-captain-calls: related needs the rows of one home") end;

if $mode == "rows" then map(shape)
elif $mode == "reread" then reread
elif $mode == "family" then one_home_rows | family($ARGS.named.task; $ARGS.named.text)
else one_home_rows | related($ARGS.named.task; $ARGS.named.text)
end
