#!/usr/bin/env bash
# Tests for bin/fm-captain-calls-lib.sh and its bin/fm-captain-calls.jq: the rows
# of a home's backlog, and the calls that may belong to a task. Every case runs
# in a scratch home built here; nothing reads or writes a real home's backlog.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-captain-calls-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-captain-calls-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-captain-calls)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@" >/dev/null) || fail "fixture: tasks-axi $1 failed"
}

hold() {  # <home> <task> <reason> [hold args...]
  local home=$1 task=$2 reason=$3
  shift 3
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z \
    "$ROOT/bin/fm-captain-hold.sh" hold "$task" --reason "$reason" "$@" >/dev/null \
    || fail "fixture: could not hold $task"
}

row() {  # <rows-json> <id> <jq filter>
  printf '%s' "$1" | jq -r --arg id "$2" ".[] | select(.id == \$id) | $3"
}

test_rows_have_the_whole_shape() {
  local home rows reason got
  home=$(make_home shape)
  reason=$'Pick one (a or b), "soon":\nsee data/scout-a/report.md, then answer'
  hold "$home" gate-question "$reason" --title 'Which way, then?' --repo sample --origin scout-a
  axi "$home" add build-thing 'Build the thing' --kind ship --repo sample --priority 1
  axi "$home" start build-thing
  hold "$home" build-thing 'go or wait'
  axi "$home" add came-back 'Asked again' --kind captain
  hold "$home" came-back 'its date has come' --until 2020-01-01
  axi "$home" add put-off 'Asked later' --kind captain
  hold "$home" put-off 'not before then' --until 2999-01-01
  axi "$home" add outside 'Waits on somebody else'
  axi "$home" hold outside --reason 'a reply' --kind external
  axi "$home" add behind 'Waits for the thing'
  axi "$home" block behind --by build-thing
  axi "$home" add answered 'Settled' --kind captain
  hold "$home" answered 'was open'
  axi "$home" 'done' answered

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"

  got=$(printf '%s' "$rows" | jq -c '.[] | select(.id == "gate-question") | del(.created, .body)')
  assert_equals "$(jq -n -c --arg reason "$reason" '{
    id: "gate-question", state: "queued", kind: "captain", repo: "sample", title: "Which way, then?",
    captain: true, held: true, hold_kind: "captain", until: null, blocked_by: [], priority: null, reason: $reason,
    hold_set: "2026-02-03T04:05:06Z", origin: "scout-a", reports: ["data/scout-a/report.md"],
    cut: false, title_cut: false}')" "$got" "a held question has every field"
  assert_equals true "$(row "$rows" gate-question '.created | test("^\\d{4}-\\d\\d-\\d\\d$")')" "created is a date"
  assert_contains "$(row "$rows" gate-question .body)" 'Captain hold origin: scout-a' "body is the row's text"

  assert_equals 'in_flight,ship,true,true,1' \
    "$(row "$rows" build-thing '[.state, .kind, .captain, .held, .priority] | join(",")')" \
    "a work item held in flight is a call"
  assert_equals 'number' "$(row "$rows" build-thing '.priority | type')" "priority is a number"
  assert_equals 'true,false,2020-01-01' "$(row "$rows" came-back '[.captain, .held, .until] | join(",")')" \
    "a call whose date has come is still a call, and no longer held"
  assert_equals 'true,true,2999-01-01' "$(row "$rows" put-off '[.captain, .held, .until] | join(",")')" \
    "a call put off is still a call"
  assert_equals 'false,true' "$(row "$rows" outside '[.captain, .held] | join(",")')" \
    "another hold kind is not a call"
  assert_equals 'external,captain,captain' \
    "$(printf '%s' "$rows" | jq -r '[.[] | select(.id == "outside" or .id == "came-back" or .id == "put-off") | .hold_kind] | sort | reverse | join(",")')" \
    "the hold kind is listed, also on a hold whose date has come"
  assert_equals '{"blocked_by":["build-thing"],"repo":null,"reason":null,"hold_set":null,"origin":null,"reports":[],"body":true}' \
    "$(printf '%s' "$rows" | jq -c '.[] | select(.id == "behind")
      | {blocked_by, repo, reason, hold_set, origin, reports, body: (.body | type == "string" or . == null)}')" \
    "empty values are null and empty lists are empty"
  assert_equals 'done,false' "$(row "$rows" answered '[.state, .captain] | join(",")')" "a done row is not a call"
  pass "rows carry the whole shape, and only open captain holds are calls"
}

test_a_shortened_field_is_marked_and_cleaned() {
  local home rows long
  home=$(make_home cut)
  long=$(printf 'word %.0s' $(seq 1 200))
  printf 'Origin: scout-b\n\nRead data/scout-b/report.md first.\n%s\n' "$long" > "$home/body.txt"
  axi "$home" add long-one "$long" --kind captain --body-file "$home/body.txt"
  hold "$home" long-one 'a long one'
  axi "$home" add short-one 'Short' --body 'Small.'
  # The cut at 500 falls inside this body's Origin line.
  axi "$home" add half-line 'Half a line' --body "$(printf 'x%.0s' $(seq 1 480))"$'\nOrigin: scout-with-a-long-name'

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"
  assert_equals 'true,80,500' "$(row "$rows" long-one '[.cut, (.title | length), (.body | length)] | join(",")')" \
    "title and body are cut at their limits"
  assert_not_contains "$(row "$rows" long-one '.title + .body')" 'truncated' "the notice is removed"
  assert_equals '2026-02-03T04:05:06Z,scout-b,data/scout-b/report.md' \
    "$(row "$rows" long-one '[.hold_set, .origin, .reports[0]] | join(",")')" \
    "the lines at the top survive the cut"
  assert_equals 'false,Short,Small.' "$(row "$rows" short-one '[.cut, .title, .body] | join(",")')" \
    "a short row is not marked"
  assert_equals 'true,null' "$(row "$rows" half-line '[.cut, (.origin | tostring)] | join(",")')" \
    "a line the cut left unfinished is not read as a whole value"

  rows=$(fm_calls_rows_json "$home" half-line no-such-row) || fail "the named rows could not be read"
  assert_equals 'scout-with-a-long-name' "$(row "$rows" half-line .origin)" "a named row is read in full"
  assert_equals 'true,true' "$(row "$rows" long-one '[.cut, .title_cut] | join(",")')" "a cut title is marked"
  rows=$(fm_calls_rows_json "$home" long-one) || fail "the long row could not be read"
  assert_equals "false,false,${#long}" "$(row "$rows" long-one '[.cut, .title_cut, (.title | length) + 1] | join(",")')" \
    "a named row has its title in full"
  rows=$(fm_calls_rows_json "$home" half-line) || fail "the named row could not be read"
  assert_equals 500 "$(row "$rows" long-one '.body | length')" "a row not named is still cut"
  pass "a shortened title or body is marked, its notice removed, and a named row read in full"
}

test_body_lines_give_the_stamp_origin_and_reports() {
  local home rows
  home=$(make_home lines)
  axi "$home" add both 'Both origin lines' \
    --body $'Origin: first-scout\nCaptain hold origin: second-scout\nSee /made/up/data/one/report.md and data/two/report.md.'
  axi "$home" add plain 'Plain origin' \
    --body $'Recorded answer:\nCaptain hold set: 2026-01-01T00:00:00Z\n\nOrigin: third-scout\nNot metadata/x/report.md, data/y/report.mdx.'
  axi "$home" add dated 'Date stamp' --body 'Captain hold set: 2026-01-02'
  hold "$home" both 'compare data/two/report.md with data/three/report.md'

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"
  assert_equals 'second-scout' "$(row "$rows" both .origin)" "the captain-hold origin wins"
  assert_equals 'data/two/report.md data/three/report.md data/one/report.md' \
    "$(row "$rows" both '.reports | join(" ")')" "each report once, the reason's first"
  assert_equals '["third-scout",null,[]]' \
    "$(printf '%s' "$rows" | jq -c '.[] | select(.id == "plain") | [.origin, .hold_set, .reports]')" \
    "an Origin line counts, a stamp below the first line does not, and look-alike paths do not"
  assert_equals '2026-01-02' "$(row "$rows" dated .hold_set)" "an older date-only stamp is read"
  pass "the stamp, origin and report paths come from the body and reason"
}

test_an_unreadable_backlog_is_not_an_empty_one() {
  local home out rc
  home=$(make_home unreadable)
  assert_equals '[]' "$(fm_calls_rows_json "$home")" "an empty backlog has no rows"
  rm "$home/data/backlog.md"
  assert_equals '[]' "$(fm_calls_rows_json "$home")" "a home with no backlog file has no rows"

  printf '## Queued\n' > "$home/data/real.md"
  ln -s real.md "$home/data/backlog.md"
  out=$(fm_calls_rows_json "$home" 2>/dev/null) && rc=0 || rc=$?
  assert_not_equals 0 "$rc" "a refused read fails"
  assert_equals '' "$out" "a refused read prints no rows"

  out=$(fm_calls_rows_json "$TMP_ROOT/nowhere" 2>/dev/null) && rc=0 || rc=$?
  assert_not_equals 0 "$rc" "a missing home fails"
  assert_equals '' "$out" "a missing home prints no rows"

  rm "$home/data/backlog.md"
  printf '#!/bin/sh\nprintf "count: 2\\ntasks[2]{id,state}:\\n  only-one,queued\\n"\n' > "$home/fakebin/tasks-axi"
  chmod +x "$home/fakebin/tasks-axi"
  out=$(PATH="$home/fakebin:$PATH" fm_calls_rows_json "$home" 2>/dev/null) && rc=0 || rc=$?
  assert_not_equals 0 "$rc" "a list shorter than its count fails"
  assert_equals '' "$out" "a partial list prints no rows"
  pass "a backlog that cannot be read fails instead of reading as empty"
}

# A caller passes what fm_calls_rows_json printed, which is nothing when the read
# failed; "no calls" is only ever the answer to real rows.
test_related_refuses_rows_that_were_not_read() {
  local input out rc
  assert_equals '[]' "$(fm_calls_related '[]' job text)" "a home with no rows has no related calls"
  for input in '' ' ' 'not json' '{}' '[] []'; do
    out=$(fm_calls_related "$input" job text 2>/dev/null) && rc=0 || rc=$?
    assert_not_equals 0 "$rc" "rows '$input' are refused"
    assert_equals '' "$out" "rows '$input' print nothing"
  done
  pass "related fails on rows that were never read"
}

# tasks-axi cuts at UTF-16 units, where an emoji counts two.
test_a_word_split_by_the_cut_names_nothing() {
  local home rows pad
  home=$(make_home split-word)
  pad=$(printf 'x%.0s' $(seq 1 73))
  axi "$home" add cut-title "🔧 $pad api-gateway needs a decision" --kind captain
  hold "$home" cut-title 'a long title'
  # The hold's stamp takes the body's first 40 units.
  pad=$(printf 'x%.0s' $(seq 1 453))
  axi "$home" add cut-body 'Short' --kind captain --body "🔧 $pad api-gateway and more"
  hold "$home" cut-body 'a long body'

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"
  assert_equals 'true' "$(row "$rows" cut-title '.title | endswith(" api")')" "the title is cut inside the id"
  assert_equals 'true' "$(row "$rows" cut-body '.body | endswith(" api")')" "the body is cut inside the id"
  assert_equals '[]' "$(fm_calls_related "$rows" api 'The api')" "a half word names nothing"
  pass "a word split by the cut is not read as an id, also after an emoji"
}

# A release records its answer above the origin line, and a later hold without
# --origin leaves it there, past the point where the listing cuts the body.
test_a_released_and_reheld_call_keeps_its_origin() {
  local home rows answer
  home=$(make_home reheld)
  axi "$home" add work-item 'Build it' --kind ship
  hold "$home" work-item 'go or wait' --origin scout-a
  answer=$(printf 'go ahead %.0s' $(seq 1 80))
  printf '%s\n' "$answer" > "$home/answer.txt"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-captain-hold.sh" answer work-item --decision-file "$home/answer.txt" --release >/dev/null \
    || fail "fixture: could not release work-item"
  hold "$home" work-item 'go on or stop'

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"
  assert_equals '2026-02-03T04:05:06Z,scout-a,false' \
    "$(row "$rows" work-item '[.hold_set, .origin, .cut] | join(",")')" "the origin is read past the answer"
  assert_contains "$(row "$rows" work-item .body)" 'Captain hold origin: scout-a' "the body is read in full"
  assert_equals '[{"id":"work-item","reason":"origin scout-a"}]' \
    "$(fm_calls_related "$rows" other 'see data/scout-a/report.md')" "the scout's report leads to the call"
  pass "a released and re-held call still names its origin"
}

test_overrides_apply_only_to_the_callers_own_home() {
  local own other elsewhere
  own=$(make_home own)
  other=$(make_home other)
  elsewhere=$(make_home elsewhere)
  axi "$own" add in-own 'Own home'
  axi "$other" add in-other 'Other home'
  axi "$elsewhere" add in-elsewhere 'Moved data'

  assert_equals 'in-elsewhere' \
    "$(FM_HOME="$own" FM_DATA_OVERRIDE="$elsewhere/data" fm_calls_rows_json "$own" | jq -r '.[].id')" \
    "the caller's own home keeps its data override"
  assert_equals 'in-other' \
    "$(FM_HOME="$own" FM_DATA_OVERRIDE="$elsewhere/data" fm_calls_rows_json "$other" | jq -r '.[].id')" \
    "another home is read from itself"
  pass "a named home is the one that is read"
}

# A carrier row lands work whose own text never names the question: the shared id
# prefix leads to the work row, its report to the scout, the scout to the call.
test_related_follows_a_landing_back_to_its_question() {
  local home rows
  home=$(make_home related)
  axi "$home" add drip-scout 'Look into the drip' --kind scout
  axi "$home" 'done' drip-scout
  hold "$home" valve-fix 'replace the old valve or not' --title 'Old valve' --origin drip-scout
  axi "$home" add tap-repair 'Repair the tap' --body 'Build what data/drip-scout/report.md recommends.'
  axi "$home" add tap-repair-carry 'Carry the repair'
  hold "$home" unrelated 'something else' --title 'Unrelated'

  rows=$(fm_calls_rows_json "$home") || fail "the rows could not be read"
  assert_equals '[{"id":"valve-fix","reason":"origin drip-scout"}]' \
    "$(fm_calls_related "$rows" tap-repair-carry 'Carry the repair')" \
    "the landing names the call"
  pass "related finds a call through the id prefix, the report and the origin"
}

# Made-up rows: an id, its text, and for a call the origin it was filed from.
made_rows() {  # <id>|<call 0/1>|<title>|<body>|<origin> ...
  printf '%s\n' "$@" | jq -R -s -c 'split("\n") | map(select(. != "") | split("|")
    | {id: .[0], state: (if .[1] == "1" then "queued" else "done" end), captain: (.[1] == "1"),
       title: .[2], body: .[3], reason: null, origin: (if (.[4] // "") == "" then null else .[4] end),
       cut: false})'
}

related_ids() {  # <rows-json> <task> <text>
  fm_calls_related "$1" "$2" "$3" | jq -r '[.[] | "\(.id)=\(.reason)"] | join("; ")'
}

test_related_matches_whole_ids_only() {
  local rows
  rows=$(made_rows 'api|1|a|' 'web-api|1|a|' 'api.v2|1|a|' 'closed|0|a|')
  assert_equals 'web-api=named by job; api.v2=named by job' \
    "$(related_ids "$rows" job 'Change web-api and api.v2, not closed.')" \
    "a longer id is not the shorter one, and a done row is never listed"
  assert_equals 'api=named by job' "$(related_ids "$rows" job 'This is the api.')" \
    "a full stop ends a word"
  assert_equals 'api=this task' "$(related_ids "$rows" api '')" "a task that is a call lists itself"
  assert_equals '' "$(related_ids "$rows" job 'the apis and my-api')" "part of a word is not an id"
  pass "related matches whole ids only"
}

test_related_stops_after_two_steps() {
  local rows
  rows=$(made_rows 'hop-one|0|a|then hop-two' 'hop-two|1|a|then hop-three' 'hop-three|1|a|' \
    'm|1|a|' 'm-n-o|1|a|')
  assert_equals 'hop-two=named by hop-one' "$(related_ids "$rows" start 'see hop-one')" \
    "the ids just added are followed once"
  assert_equals 'm=id prefix of m-n-o; m-n-o=id prefix of m-n-o-z' "$(related_ids "$rows" m-n-o-z '')" \
    "the longest prefix is taken first"
  pass "related expands twice and no further"
}

test_related_reads_origins_paths_and_the_calls_own_text() {
  local rows cut
  rows=$(made_rows 'from-scout|1|a||gone-scout' 'says-so|1|a|waits for job.|' 'by-path|1|a|see data/job/notes|')
  assert_equals 'from-scout=origin gone-scout; says-so=names job; by-path=names job' \
    "$(related_ids "$rows" job 'per data/gone-scout/report.md')" \
    "a report path leads to its scout's calls, and a call that names the task is listed"

  rows=$(made_rows 'gone|1|a|' 'why|1|a|' | jq -c '.[1].reason = "after job"')
  assert_equals 'gone=id prefix of gone-x; why=names job' \
    "$(related_ids "$rows" job 'per data/gone-x/report.md')" \
    "a report path names its task even without a row, and a hold reason counts as the call's text"

  # A title cut at its 80 characters can end inside a longer id.
  cut=$(made_rows 'short-cut|1|t|' | jq -c '.[0].title = ("x" * 76 + " api") | .[0].cut = true')
  assert_equals '' "$(related_ids "$cut" api '')" "a half word left by the cut names nothing"
  pass "related reads origins, report paths and the call's own words"
}

test_rows_have_the_whole_shape
test_a_shortened_field_is_marked_and_cleaned
test_body_lines_give_the_stamp_origin_and_reports
test_an_unreadable_backlog_is_not_an_empty_one
test_overrides_apply_only_to_the_callers_own_home
test_related_refuses_rows_that_were_not_read
test_a_word_split_by_the_cut_names_nothing
test_a_released_and_reheld_call_keeps_its_origin
test_related_follows_a_landing_back_to_its_question
test_related_matches_whole_ids_only
test_related_stops_after_two_steps
test_related_reads_origins_paths_and_the_calls_own_text
