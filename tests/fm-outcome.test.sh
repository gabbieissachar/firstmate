#!/usr/bin/env bash
# Tests for bin/fm-outcome.sh and its bin/fm-outcome.jq: the outcomes file, who
# moves next, and what `landed` offers. Every case runs in a scratch home built
# here; nothing reads or writes a real home's records.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OUTCOME="$ROOT/bin/fm-outcome.sh"
TMP_ROOT=$(fm_test_tmproot fm-outcome)
unset FM_HOME FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config"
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

outcome() {  # <home> <args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_OUTCOME_NOW="${NOW:-2026-03-01T10:00:00Z}" "$OUTCOME" "$@"
}

ok() {  # <home> <args...>: the command must succeed
  outcome "$@" >/dev/null || fail "fm-outcome.sh ${*:2} failed"
}

refused() {  # <home> <needle> <args...>: exit 1, says why, writes nothing
  local home=$1 needle=$2 before after out rc=0
  shift 2
  before=$(cat "$home/data/outcomes.json" 2>/dev/null)
  out=$(outcome "$home" "$@" 2>&1) || rc=$?
  assert_equals 1 "$rc" "fm-outcome.sh $* was not refused"
  assert_contains "$out" "$needle" "the refusal of $* did not say why"
  after=$(cat "$home/data/outcomes.json" 2>/dev/null)
  assert_equals "$before" "$after" "a refused $* changed the file"
  assert_absent "$home/state/.outcomes.lock" "a refused $* kept the lock"
}

doc() {  # <home> <jq filter>
  jq -r "$2" "$1/data/outcomes.json"
}

test_no_file() {
  local home out
  home=$(make_home none)
  axi "$home" add lone 'A row with no outcome'
  out=$(outcome "$home" list) || fail "list without a file failed"
  assert_contains "$out" 'no outcomes yet' "list did not say there are none"
  assert_contains "$out" 'no outcome: 1 open rows' "the open row was not counted"
  assert_equals '' "$(outcome "$home" slugs)" "slugs listed something in an empty home"
  out=$(outcome "$home" check) || fail "check without a file failed"
  assert_contains "$out" 'open rows with no outcome: 1' "check did not name the row"
  assert_contains "$out" 'titles over 64: not checked' "titles were checked without the flag"
  assert_absent "$home/data/outcomes.json" "a read wrote the file"
  pass "a home without an outcomes file reads as empty and reading writes nothing"
}

test_add_set_retire() {
  local home long
  home=$(make_home write)
  ok "$home" add one --name 'First' --next 'write it' --who person:Sam
  assert_equals 'outcomes.v1|one|First|write it|person|Sam|2026-03-01T10:00:00Z' \
    "$(doc "$home" '[.schema, (.outcomes[0] | .slug, .name, .next, .who.kind, .who.label, .moved_at)] | join("|")')" \
    "add stored the wrong fields"
  case "$(ls -l "$home/data/outcomes.json")" in
    -rw-------*) ;;
    *) fail "the outcomes file is not private" ;;
  esac
  refused "$home" 'already an outcome one' add one --name again
  refused "$home" 'a slug is' add 'bad_slug' --name x
  refused "$home" 'a slug is' add none --name x
  refused "$home" 'there is no outcome two' set two --name x
  refused "$home" 'who is owner' set one --who person:
  refused "$home" 'who is owner' set one --who date:2026-02-30
  refused "$home" 'one line' set one --next $'two\nlines'

  # A name is counted in characters, not bytes, in any locale.
  long=$(jq -rn '"é" * 64')
  LC_ALL=C ok "$home" set one --name "$long"
  assert_equals 64 "$(doc "$home" '.outcomes[0].name | length')" "a 64 character name with accents was not kept"
  refused "$home" 'a name is 1 to 64' set one --name "${long}é"

  NOW=2026-03-05T00:00:00Z ok "$home" set one --name 'First, renamed'
  assert_equals 2026-03-01T10:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "a rename counted as progress"
  NOW=2026-03-06T00:00:00Z ok "$home" set one --next 'ship it'
  assert_equals 2026-03-06T00:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "a new next move did not count"
  NOW=2026-03-07T00:00:00Z ok "$home" set one --who agent
  assert_equals 2026-03-07T00:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "a new who did not count"
  assert_equals big-boss "$(doc "$home" '.home')" "the main home's label is wrong"
  printf 'secondmate-sample\n' > "$home/.fm-secondmate-home"
  ok "$home" set one --name 'First'
  assert_equals secondmate-sample "$(doc "$home" '.home')" "a second mate home's label is wrong"

  ok "$home" retire one
  assert_equals 0 "$(doc "$home" '.outcomes | length')" "retire kept the outcome"
  pass "add, set and retire check what they are given and refuse without writing"
}

test_bad_file_is_left_alone() {
  local home bad out rc
  home=$(make_home bad)
  for bad in 'not json' '{"schema":"outcomes.v2","outcomes":[],"items":{}}' \
    '{"schema":"outcomes.v1","outcomes":[{"slug":"a"}],"items":{}}' \
    '{"schema":"outcomes.v1","outcomes":[],"items":[]}'; do
    printf '%s' "$bad" > "$home/data/outcomes.json"
    refused "$home" 'left as it is' add one --name One
    rc=0
    out=$(outcome "$home" list 2>&1) || rc=$?
    assert_equals 1 "$rc" "list accepted $bad"
    assert_contains "$out" 'left as it is' "list did not say the file is bad"
  done

  rm "$home/data/outcomes.json"
  printf 'elsewhere\n' > "$home/elsewhere"
  ln -s "$home/elsewhere" "$home/data/outcomes.json"
  refused "$home" 'symlink' add one --name One
  assert_equals elsewhere "$(cat "$home/elsewhere")" "the link target was written"
  pass "a malformed or linked outcomes file is refused and left as it is"
}

test_writers_do_not_lose_each_other() {
  local home n pids=()
  home=$(make_home race)
  for n in 1 2 3 4 5 6; do
    outcome "$home" add "goal-$n" --name "Goal $n" >/dev/null 2>&1 &
    pids+=("$!")
  done
  for n in "${pids[@]}"; do
    wait "$n" || fail "a concurrent add failed"
  done
  assert_equals 6 "$(doc "$home" '.outcomes | length')" "concurrent writes lost an outcome"
  assert_absent "$home/state/.outcomes.lock" "the lock stayed after the writes"
  pass "writes at the same time are serialized and none is lost"
}

test_assign_and_closed_rows() {
  local home out
  home=$(make_home assign)
  axi "$home" add first 'First row'
  axi "$home" add second 'Second row'
  ok "$home" add goal --name Goal
  ok "$home" add other --name Other
  refused "$home" 'not an open row' assign first nosuch --to goal
  refused "$home" 'there is no outcome nowhere' assign first --to nowhere
  NOW=2026-03-04T00:00:00Z ok "$home" assign first second --to goal
  assert_equals 2026-03-01T10:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "sorting counted as progress"
  axi "$home" start first
  assert_equals '2 1' "$(outcome "$home" list --json | jq -r '.outcomes[0].counts | "\(.open) \(.in_flight)"')" \
    "a queued row was counted as in flight"
  assert_equals 'goal goal' "$(doc "$home" '[.items.first.outcome, .items.second.outcome] | join(" ")')" \
    "assign did not store the outcome"
  refused "$home" 'open rows still name goal: first second' retire goal
  ok "$home" assign second --to none
  assert_equals null "$(doc "$home" '.items.second')" "assign to none left an entry"

  axi "$home" 'done' first
  out=$(outcome "$home" list --json) || fail "list --json failed"
  assert_equals '0' "$(printf '%s' "$out" | jq '.outcomes[0].counts.open')" "a closed row is still counted"
  refused "$home" 'not an open row' assign first --to goal
  ok "$home" set other --name 'Another'
  assert_equals null "$(doc "$home" '.items.first')" "a closed row kept its entry after a write"
  ok "$home" retire goal
  pass "assign needs open rows and outcomes, and a closed row drops out"
}

test_who_moves_next() {
  local home out got want
  home=$(make_home movers)
  axi "$home" add stored 'Set by hand'
  hold "$home" dated-call 'not before then' --title 'Asked later' --until 2999-01-01
  hold "$home" call 'pick' --title 'Pick one'
  hold "$home" came-back 'its date has come' --title 'Asked again' --until 2020-01-01
  axi "$home" add outside 'Waits on somebody else'
  axi "$home" hold outside --reason 'a reply' --kind external
  axi "$home" add blocker 'The blocker'
  axi "$home" add behind 'Waits for the blocker'
  axi "$home" block behind --by blocker
  axi "$home" add loaded 'Held for load'
  axi "$home" hold loaded --reason 'no room' --kind load
  axi "$home" add rest 'Paused with nothing named'
  axi "$home" add job 'Waits for its own job'
  axi "$home" add named 'Waits on a named thing'
  axi "$home" add timed 'Waits until a time'
  axi "$home" add live 'Has a worker'
  axi "$home" add lost 'Has no worker'
  for out in rest job named timed live lost; do
    axi "$home" start "$out"
  done
  for out in rest job named timed live; do
    : > "$home/state/$out.meta"
  done
  printf 'paused [at=1790000000]: waiting\n' > "$home/state/rest.status"
  printf 'paused [wait=job] [at=1790000000]: the build is running\n' > "$home/state/job.status"
  printf 'paused [on=partner] [at=1790000000]: their answer\n' > "$home/state/named.status"
  printf 'paused [at=1790000000]: until 2999-01-01T00:00:00Z\n' > "$home/state/timed.status"
  ok "$home" who stored person:Alex

  got=$(outcome "$home" list --json | jq -r '.unsorted | map("\(.id)=\(.who.kind):\(.who.label // "")") | sort | .[]') \
    || fail "list --json failed"
  want=$(printf '%s\n' \
    'behind=agent:after blocker' 'blocker=nobody:not started' 'call=owner:' 'came-back=owner:' \
    'dated-call=date:2999-01-01' 'job=agent:job' 'live=agent:live' 'loaded=nobody:load' \
    'lost=nobody:no worker' 'named=agent:named' 'outside=person:outside' 'rest=nobody:resting' \
    'stored=person:Alex' 'timed=agent:timed')
  assert_equals "$want" "$got" "the next mover is wrong for a row"

  ok "$home" who stored auto
  assert_equals null "$(doc "$home" '.items.stored')" "auto left the hand-set value"
  out=$(outcome "$home" check) || fail "check failed"
  assert_contains "$out" 'rows nobody moves next: 5' "check miscounted the rows nobody moves"
  pass "every row gets the next mover its hold, blocker and live state say"
}

test_check_names_and_titles() {
  local home out n long
  home=$(make_home checks)
  ok "$home" add empty --name 'Nothing yet'
  for n in 01 02 03 04 05 06 07 08 09 10 11 12; do
    axi "$home" add "row-$n" "Row $n"
  done
  long=$(jq -rn '"é" * 65')
  axi "$home" add wordy "$long"
  : > "$home/config/task-rules"
  touch -t 202001010000 "$home/config/task-rules"
  out=$(LC_ALL=C outcome "$home" check) || fail "check failed"
  assert_contains "$out" 'open rows with no outcome: 13' "the count is wrong"
  assert_contains "$out" '(and 3 more)' "a long list was not cut at ten"
  assert_contains "$out" 'outcomes with no open row: 1' "the empty outcome was not named"
  assert_contains "$out" $'titles over 64 filed on or after 2020-01-01: 1\n  wordy' "the long title was not named"
  touch -t 210001010000 "$home/config/task-rules"
  out=$(outcome "$home" check) || fail "check failed"
  assert_contains "$out" 'titles over 64 filed on or after 2100-01-01: 0' \
    "a title filed before the flag was named"
  pass "check names each gap with a count, and long titles only once the rules are on"
}

# The shape the command exists for: a scout raised a call, one row did the work
# and a second row carried it to where it counts.
landed_home() {  # <name>
  local home
  home=$(make_home "$1")
  axi "$home" add look-signin 'Look at partner sign-in' --kind scout --repo sample
  hold "$home" pick-signin 'pick one of the two ways' --title 'Which way do partners sign in?' \
    --repo sample --origin look-signin
  axi "$home" add build-signin 'Build partner sign-in' --kind ship --repo sample \
    --body 'Follows data/look-signin/report.md'
  axi "$home" add carry-signin 'Carry partner sign-in to the live site' --kind ship --repo sample \
    --body 'Carries build-signin.'
  axi "$home" add release-signin 'Release the sign-in page | today' --kind ship --repo sample
  hold "$home" release-signin 'go when it works' --origin look-signin
  mkdir -p "$home/data/look-signin" "$home/data/carry-signin"
  printf '# Report\n' > "$home/data/carry-signin/report.md"
  printf '%s\n' "$home"
}

# The printed lines, from the first one that does something.
card_command() {  # <landed output>
  printf '%s\n' "$1" | sed -n '/^  mkdir/,$p'
}

test_landed_offers_and_never_closes() {
  local home out before stub cmd
  home=$(landed_home landed)
  ok "$home" add signin --name 'Partners sign in' --next 'carry it over'
  ok "$home" assign carry-signin --to signin
  before=$(cat "$home/data/backlog.md")

  out=$(NOW=2026-03-09T00:00:00Z TMPDIR="$home" outcome "$home" landed carry-signin) || fail "landed failed"
  assert_contains "$out" 'calls this work may settle (carry-signin):' "nothing was offered"
  assert_contains "$out" 'pick-signin (' "the question the carried work came from was not named"
  assert_contains "$out" 'release-signin (' "the held work item was not named"
  assert_contains "$out" 'a piece of work held for the captain, so no card' \
    "a work item was offered as a question"
  assert_contains "$out" 'open --form settled' "no command was filled in"
  assert_not_contains "$out" 'release-signin'\''' "a work item was put on a card"
  assert_equals 2026-03-09T00:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "landing did not move the outcome"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "landed changed the backlog"

  # The printed lines run as they stand, against a stand-in for the ask command.
  stub="$home/fakebin/ask-stub"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_STUB_OUT/args"
cat > "$FM_STUB_OUT/cards"
printf '%s\n' "$FM_HOME" > "$FM_STUB_OUT/home"
while [ "$#" -gt 0 ]; do
  [ "$1" != --card-file ] || cp "$2" "$FM_STUB_OUT/card.json"
  shift
done
SH
  chmod +x "$stub"
  cmd=$(card_command "$out")
  cmd=${cmd//"$ROOT/bin/fm-captain-ask.sh"/$stub}
  FM_HOME=/nowhere FM_STUB_OUT="$home" bash -c "$cmd" || fail "the printed command did not run"
  assert_equals "$home" "$(cat "$home/home")" "the command did not address this home"
  assert_grep "$home/data/carry-signin/settled-card.json" "$home/args" "the card file is not under the home"
  assert_equals 'K1 | Is this settled: Which way do partners sign in?' "$(cat "$home/cards")" \
    "the card line is wrong"
  assert_equals K1 "$(jq -r '.q | keys | join(",")' "$home/card.json")" "the card file has other keys"
  assert_grep 'K1=pick-signin' "$home/args" "the card does not gate the call"
  assert_grep "Report=$home/data/carry-signin/report.md" "$home/args" "the report was not offered as proof"
  pass "landing the carrier names the call and prints a command that asks, not one that closes"
}

test_landed_leaves_out() {
  local home out
  home=$(landed_home quiet)
  out=$(outcome "$home" landed look-signin) || fail "landed failed"
  assert_equals '' "$out" "a scout was offered the calls it raised"

  axi "$home" add unrelated 'Unrelated work'
  out=$(outcome "$home" landed unrelated) || fail "landed failed"
  assert_equals '' "$out" "unrelated work was offered a call"
  out=$(outcome "$home" landed no-such-row) || fail "landed failed for a row that is gone"
  assert_equals '' "$out" "a gone row was offered a call"

  axi "$home" 'done' build-signin
  out=$(outcome "$home" landed build-signin) || fail "landed failed for a row already Done"
  assert_contains "$out" 'pick-signin (' "a Done row no longer led to its call"

  out=$(outcome "$home" landed pick-signin) || fail "landed failed for the call itself"
  assert_not_contains "$out" 'pick-signin (' "a call was offered itself"
  pass "landed leaves out the scout's own calls, unrelated work and the row itself"
}

# A record as the ask command writes it: card Z1 gates `settle-me` and also covers
# `also-me`, and card Z2 stays open so an answer to Z1 leaves the record partial.
card_record() {  # <home> <form> <identity> <also-identity>
  mkdir -p "$1/state/ask-records"
  jq -n --arg path "$1" --arg form "$2" --arg identity "$3" --arg also "$4" '{
    schema: "fm-ask.v1", id: "ask-20260301T000000Z-0001", created_at: "2026-03-01T00:00:00Z",
    home: {path: $path, label: "sample", role: "main"}, title: "Looks settled", kind: "question",
    form: $form, card: {form: $form},
    cards: [{key: "Z1", question: "Is this settled?", options: [],
             gate: {task: "settle-me", mode: "done", identity: $identity,
                    also: [{task: "also-me", identity: $also}]}},
            {key: "Z2", question: "Anything else?", options: []}],
    revises: [], expires_at: "2999-01-01T00:00:00Z"}' \
    > "$1/state/ask-records/ask-20260301T000000Z-0001.json"
  printf '{"event":"opened","at":"2026-03-01T00:00:00Z"}\n' \
    > "$1/state/ask-records/ask-20260301T000000Z-0001.events"
}

offered() {  # <home> <why>: landing says-so offers both calls
  local out
  out=$(outcome "$1" landed says-so) || fail "landed failed: $2"
  assert_contains "$out" 'settle-me (' "$2"
  assert_contains "$out" 'also-me (' "$2"
}

test_landed_skips_a_call_already_on_a_card() {
  local home out identity also
  home=$(landed_home carded)
  axi "$home" add settle-me 'Named by the row' --kind captain
  hold "$home" settle-me 'is this done'
  axi "$home" add also-me 'Covered by the same card' --kind captain
  hold "$home" also-me 'and this'
  axi "$home" add says-so 'Says which call it settles' --body $'Settles call: settle-me\nSee also-me'
  out=$(outcome "$home" landed says-so) || fail "landed failed"
  assert_contains "$out" 'settle-me (this row says it settles it)' "the named call was not shown"

  identity=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-captain-hold.sh" open settle-me --identity) || fail "fixture: no identity"
  also=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-captain-hold.sh" open also-me --identity) || fail "fixture: no identity"
  card_record "$home" settled "$identity" "$also"
  out=$(outcome "$home" landed says-so) || fail "landed failed with a card open"
  assert_not_contains "$out" 'settle-me' "a call already on an open card was offered again"
  assert_not_contains "$out" 'also-me (' "a call the card also covers was offered again"

  card_record "$home" decision "$identity" "$also"
  offered "$home" "a card of another form hid the calls"
  card_record "$home" settled "2020-01-01T00:00:00Z#${identity#*#}" "2020-01-01T00:00:00Z#${also#*#}"
  offered "$home" "a card on an earlier hold hid the calls"
  card_record "$home" settled "$identity" "$also"
  printf '{"event":"card_answered","key":"Z1","value":"still-open","at":"2026-03-02T00:00:00Z"}\n' \
    >> "$home/state/ask-records/ask-20260301T000000Z-0001.events"
  offered "$home" "an answered card still hid the calls"
  pass "only an open settled card on this hold keeps a call from being offered again"
}

test_landed_reports_a_failed_write() {
  local home out rc=0
  home=$(landed_home broken)
  printf 'not json' > "$home/data/outcomes.json"
  out=$(outcome "$home" landed carry-signin 2>&1) || rc=$?
  assert_equals 1 "$rc" "a bad outcomes file went unreported"
  assert_contains "$out" 'left as it is' "the reason was not said"
  assert_contains "$out" 'pick-signin (' "the calls were not shown when the file is bad"
  pass "landed still shows the calls when the outcomes file cannot be moved on"
}

test_a_missing_backlog_does_not_empty_the_file() {
  local home
  home=$(make_home missing)
  axi "$home" add kept 'A row that stays'
  ok "$home" add goal --name Goal
  ok "$home" assign kept --to goal
  mv "$home/data/backlog.md" "$home/backlog.away"
  refused "$home" 'lists no rows' add two --name Two
  refused "$home" 'lists no rows' set goal --next 'go'
  refused "$home" 'lists no rows' retire goal
  mv "$home/backlog.away" "$home/data/backlog.md"
  ok "$home" add two --name Two
  assert_equals goal "$(doc "$home" '.items.kept.outcome')" "the assignment was lost"

  rmdir "$home/config"
  mv "$home/data" "$home/data.away"
  refused "$home" 'no data directory' add three --name Three
  assert_absent "$home/data" "a write made a data directory"
  pass "a missing backlog or data directory refuses the write instead of emptying the file"
}

# A title is what somebody typed, and the listing cuts a long one at 80.
test_landed_shows_whole_titles_as_data() {
  local home out cmd stub pad question
  home=$(make_home titles)
  pad=$(printf 'é%.0s' $(seq 1 90))
  question="It's \"\$(touch $home/ran)\" \`touch $home/ran\` $pad | the end"
  axi "$home" add long-call "$question" --kind captain
  hold "$home" long-call 'say'
  # The id stands past the eightieth character of the landed row's title.
  axi "$home" add carrier "Carry what $pad was asked in long-call"
  out=$(outcome "$home" landed carrier) || fail "landed failed"
  assert_contains "$out" 'long-call (named by carrier)' "an id late in a long title was not read"
  cmd=$(card_command "$out")
  stub="$home/fakebin/ask-stub"
  # shellcheck disable=SC2016  # The stand-in expands it when it runs.
  printf '#!/usr/bin/env bash\ncat > "$FM_STUB_OUT/cards"\n' > "$stub"
  chmod +x "$stub"
  cmd=${cmd//"$ROOT/bin/fm-captain-ask.sh"/$stub}
  FM_STUB_OUT="$home" bash -c "$cmd" || fail "the printed command did not run"
  assert_equals "K1 | Is this settled: ${question//|//}?" "$(cat "$home/cards")" "the question was cut or changed"
  assert_absent "$home/ran" "a title was run as code"
  out=$(outcome "$home" list --json) || fail "list --json failed"
  assert_equals true "$(printf '%s' "$out" | jq '.unsorted[] | select(.id == "long-call") | .title | endswith("...")')" \
    "a cut title is not marked"
  pass "the card asks with the whole title, printed as data"
}

test_landed_lists_ten_and_cards_six() {
  local home out n names=''
  home=$(make_home many)
  for n in 01 02 03 04 05 06 07 08 09 10 11 12; do
    axi "$home" add "call-$n" "Question $n" --kind captain
    hold "$home" "call-$n" 'say'
    names="$names call-$n"
  done
  # The twelfth is named by the line, so it comes first whatever its place.
  axi "$home" add says "After$names" --body 'Settles call: call-12'
  out=$(outcome "$home" landed says) || fail "landed failed"
  assert_equals 10 "$(printf '%s\n' "$out" | grep -c '^  call-')" "the list was not cut at ten"
  assert_contains "$out" '(and 2 more)' "the rest was not counted"
  assert_contains "$out" '(the first 6 of 12)' "the card's share was not said"
  assert_equals 'call-12 call-01' \
    "$(printf '%s\n' "$out" | sed -n 's/^  \(call-[0-9]*\) .*/\1/p' | head -n 2 | tr '\n' ' ' | sed 's/ $//')" \
    "the call the row says it settles did not come first"
  assert_equals 6 "$(printf '%s\n' "$out" | grep -o -- '--gate ' | grep -c .)" "the card did not take six"

  # Every key letter taken: say so, and print no half command.
  mkdir -p "$home/state/ask-records"
  jq -n --arg path "$home" '{
    schema: "fm-ask.v1", id: "ask-20260301T000000Z-0002", created_at: "2026-03-01T00:00:00Z",
    home: {path: $path, label: "sample", role: "main"}, title: "Full", kind: "question",
    cards: [("ABCDEFGHJKLMNPQRSTUVWXYZ" / "")[] | {key: "\(.)1", question: "?", options: []}],
    revises: [], expires_at: "2999-01-01T00:00:00Z"}' \
    > "$home/state/ask-records/ask-20260301T000000Z-0002.json"
  printf '{"event":"opened","at":"2026-03-01T00:00:00Z"}\n' \
    > "$home/state/ask-records/ask-20260301T000000Z-0002.events"
  out=$(outcome "$home" landed says) || fail "landed failed with every letter taken"
  assert_contains "$out" 'No card key letter is free' "nothing said why there is no command"
  assert_not_contains "$out" 'fill in' "a heading was printed with no command under it"
  pass "landed lists ten calls, cards six and says when it can print no command"
}

# A line that names the call wins over leaving out what a scout raised.
test_a_scout_that_says_it_settles_its_call() {
  local home out
  home=$(landed_home named)
  axi "$home" add recheck 'Check it again' --kind scout
  hold "$home" from-recheck 'still so?' --title 'Is it still so?' --origin recheck
  axi "$home" update recheck --body 'Settles call: from-recheck'
  out=$(outcome "$home" landed recheck) || fail "landed failed"
  assert_contains "$out" 'from-recheck (this row says it settles it)' "the named call was left out"
  pass "a scout row that names a call is offered it"
}

test_landed_says_when_its_time_is_up() {
  local home out rc=0
  home=$(landed_home slow)
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$home/fakebin/tasks-axi"
  out=$(outcome "$home" landed carry-signin --bound 1 2>&1) || rc=$?
  assert_equals 1 "$rc" "a run out of time was reported as done"
  assert_contains "$out" 'were not checked within 1 s; run: bin/fm-outcome.sh landed carry-signin' \
    "it did not say the calls were not checked"
  pass "a landing that runs out of time says so and how to check"
}

# A landing runs under a time limit and one listing of a long backlog can take
# half of it, so a row with an outcome must not cost a second one.
test_landed_reads_the_backlog_once() {
  local home out real
  home=$(landed_home once)
  ok "$home" add signin --name 'Partners sign in'
  ok "$home" assign build-signin carry-signin --to signin
  axi "$home" 'done' build-signin

  real=$(command -v tasks-axi)
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != list ] || echo list >> "$home/listings"
exec "$real" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"

  out=$(NOW=2026-03-09T00:00:00Z outcome "$home" landed carry-signin) || fail "landed failed"
  assert_contains "$out" 'pick-signin (' "the call was not offered"
  assert_equals 1 "$(grep -c . "$home/listings")" "landed listed the backlog more than once"
  assert_equals 2026-03-09T00:00:00Z "$(doc "$home" '.outcomes[0].moved_at')" "landing did not move the outcome"

  # Its rows were read before the lock, so it must not judge from them which
  # rows are closed: an entry written in between would be lost.
  assert_equals signin "$(doc "$home" '.items["build-signin"].outcome')" "landed dropped an entry"
  ok "$home" set signin --name 'Partners can sign in'
  assert_equals null "$(doc "$home" '.items["build-signin"]')" "the next write kept a closed row's entry"
  pass "a landing lists the backlog once and leaves the entries to the next write"
}

# Whether this code's ask command knows the card form or not, the printed line
# either opens a card or changes nothing.
test_the_printed_line_against_the_real_ask_command() {
  local home out cmd rc=0 records
  home=$(landed_home real-ask)
  out=$(outcome "$home" landed carry-signin) || fail "landed failed"
  cmd=$(card_command "$out")
  cmd=${cmd//'<what shows it is settled>'/it shipped}
  PATH="$home/fakebin:$PATH" bash -c "$cmd" >/dev/null 2>&1 || rc=$?
  records=$(find "$home/state" -path '*ask-records*' -name '*.json' | wc -l | tr -d ' ')
  if [ "$rc" = 0 ]; then
    assert_equals 1 "$records" "an accepted line opened no card"
  else
    assert_equals 0 "$records" "a refused line left a record"
  fi
  pass "the printed line opens a card or changes nothing"
}

fm_test_run test_no_file test_add_set_retire test_bad_file_is_left_alone \
  test_writers_do_not_lose_each_other test_assign_and_closed_rows test_who_moves_next \
  test_check_names_and_titles test_landed_offers_and_never_closes test_landed_leaves_out \
  test_landed_skips_a_call_already_on_a_card test_landed_reports_a_failed_write \
  test_a_missing_backlog_does_not_empty_the_file test_landed_shows_whole_titles_as_data \
  test_landed_lists_ten_and_cards_six test_a_scout_that_says_it_settles_its_call \
  test_landed_says_when_its_time_is_up test_landed_reads_the_backlog_once \
  test_the_printed_line_against_the_real_ask_command
