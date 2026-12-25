#!/usr/bin/env bash
# Tests for bin/fm-call-cards.sh and its bin/fm-call-cards.jq: the day's number
# of held calls to prepare cards for, and what `next` hands a leader for each.
# Every case runs in a scratch home built here, with made-up rows and pinned
# clocks; nothing reads or writes a real home's backlog, records or projects.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CARDS="$ROOT/bin/fm-call-cards.sh"
ASK="$ROOT/bin/fm-captain-ask.sh"
TMP_ROOT=$(fm_test_tmproot fm-call-cards)
fm_git_identity

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

NOW=2026-03-10T12:00:00Z
HELD_AT=2026-02-03T04:05:06Z

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# The scratch home's own environment, with the clock pinned at $NOW.
env_of() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CAPTAIN_ASK_NOW="$NOW" "$@"
}

cards() {  # <home> <args...>
  local home=$1
  shift
  env_of "$home" "$CARDS" "$@"
}

ask() {  # <home> <args...>   (stdin passes through)
  local home=$1
  shift
  env_of "$home" "$ASK" "$@"
}

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@" >/dev/null) || fail "fixture: tasks-axi $1 failed"
}

hold() {  # <home> <task> <reason> [hold args...]
  local home=$1 task=$2 reason=$3
  shift 3
  FM_CAPTAIN_HOLD_NOW=$HELD_AT env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold "$task" \
    --reason "$reason" "$@" >/dev/null || fail "fixture: could not hold $task"
}

question() {  # <home> <task> <reason> [hold args...]
  local home=$1 task=$2 reason=$3
  shift 3
  hold "$home" "$task" "$reason" --title "Title of $task" --repo sample "$@"
}

work() {  # <home> <task> <reason>
  axi "$1" add "$2" "Work of $2" --kind ship --repo sample
  hold "$1" "$2" "$3"
}

all_calls() {  # <home>: `next --json` of every call
  cards "$1" next --limit 99 --json 2>/dev/null || fail "next failed"
}

of() {  # <next-json> <task> <jq filter>
  printf '%s' "$1" | jq -r --arg id "$2" ".[] | select(.id == \$id) | $3"
}

steps() {  # <next-json> <task>: the NEXT lines
  of "$1" "$2" '.next[]'
}

# Write a card file that holds what its kind needs, and print its path.
card_file() {  # <home> <decision|work> <key>
  local file="$1/card-$3.json"
  case "$2" in
    work)
      jq -n '{short: "Start it", why: "it is ready", work: {builds: "a shed"}, advice: "I recommend yes."}' ;;
    *)
      jq -n --arg k "$3" '{short: "Which one", why: "work waits", advice: "I recommend yes.",
        serious: {level: "low", words: "nothing breaks"}, notice: "nothing",
        q: {($k): {choices: {yes: {gets: "it", gives: "time"}, no: {gets: "time", gives: "it"}}}}}' ;;
  esac > "$file"
  printf '%s' "$file"
}

# Fill the blanks of the printed `open` command and run it.
open_printed() {  # <home> <next-json> <task>
  local home=$1 command key form=decision
  command=$(steps "$2" "$3" | sed -n '/^bin\/fm-captain-ask.sh open /,/^CARDS$/p')
  [ -n "$command" ] || fail "next printed no open command for $3"
  key=$(key_of "$2" "$3")
  case "$command" in *'--form work'*) form=work ;; esac
  command=$(printf '%s\n' "$command" \
    | sed -e "1s|^bin/|$ROOT/bin/|" -e "s|'<card.json>'|'$(card_file "$home" "$form" "$key")'|" \
      -e 's/<question>/Which one?/' -e 's/<choice>\*/yes*/' -e 's/| <choice>$/| no/' -e "s/=<choice>'/=yes'/")
  env_of "$home" bash -c "$command" >/dev/null 2>&1 || fail "the printed open command for $3 was refused: $command"
}

answer() {  # <home> <reply> [answered args...]
  local home=$1 reply=$2
  shift 2
  printf '%s\n' "$reply" | ask "$home" answered "$@" >/dev/null 2>&1 || fail "fixture: could not answer $reply"
}

key_of() {  # <next-json> <task>: the free key next gave the call
  of "$1" "$2" '.key'
}

# The key an opened card got, read back from the records.
key_for() {  # <home> <task>
  ask "$1" list --json | jq -r --arg t "$2" '.[] | .cards[] | select(.gate.task == $t) | .key'
}

task_state() {  # <home> <task>
  (cd "$1" && tasks-axi show "$2" 2>/dev/null) | sed -n 's/^ *state: *//p' | head -1
}

test_a_home_with_nothing_to_prepare_is_silent() {
  local home out err
  home=$(make_home empty)
  out=$(cards "$home" due 2>/dev/null) || fail "due failed in a home with no records"
  assert_equals '' "$out" "a home with no calls printed a batch"
  assert_equals 0 "$(cards "$home" due --json | jq -r '.batch')" "the JSON did not say 0"
  err=$(cards "$home" next 2>&1 >/dev/null) || fail "next failed in a home with no calls"
  assert_contains "$err" "nothing to prepare" "next did not say why it printed nothing"
  assert_equals '[]' "$(cards "$home" next --json 2>/dev/null)" "next --json is not an empty list"

  question "$home" put-off 'ask again much later' --until 2999-01-01
  question "$home" set-aside 'not one for a card'
  ask "$home" skip set-aside --reason 'not a question' >/dev/null || fail "fixture: skip failed"
  out=$(cards "$home" due 2>/dev/null) || fail "due failed"
  assert_equals '' "$out" "a call put off to a later date or skipped was counted"
  pass "a home with nothing to prepare is silent, and put-off and skipped calls never count"
}

test_the_batch_is_the_smallest_of_three_limits() {
  local home out i
  home=$(make_home limits)
  question "$home" first 'one'
  question "$home" second 'two'
  question "$home" came 'its date came' --until 2026-03-01

  assert_equals 'prepare 3: 1 came back on its date, 2 have no card' "$(cards "$home" due)" \
    "without config the calls decide"
  printf '2\n' > "$home/config/call-cards"
  assert_equals 'prepare 2: 1 came back on its date, 2 have no card' "$(cards "$home" due)" \
    "the configured number did not decide"
  : > "$home/config/call-cards"
  assert_equals 3 "$(cards "$home" due --json | jq -r '.batch')" "an empty config is 10"

  # 19 old cards wait, so there is room for one more; a card that is not old
  # takes no room.
  for i in $(seq 1 19); do
    printf 'Z%s | Old question %s? | yes* | no\n' "$i" "$i" \
      | ask "$home" open --title "Old $i" --old --checked --card-file "$(card_file "$home" decision "Z$i")" \
        >/dev/null 2>&1 || fail "fixture: old card $i"
  done
  printf 'Y1 | New question?\n' | ask "$home" open --title New >/dev/null 2>&1 || fail "fixture: new card"
  out=$(cards "$home" due --json)
  assert_equals '1,19' "$(printf '%s' "$out" | jq -r '[.batch, .old_waiting] | join(",")')" \
    "old cards that wait did not take the room"

  # The twentieth is gated: it takes the last place, and the batch stops.
  printf 'X1 | Old and gated? | yes* | no\n' \
    | ask "$home" open --title Gated --old --checked --card-file "$(card_file "$home" decision X1)" --gate X1=first \
      >/dev/null 2>&1 || fail "fixture: gated old card"
  out=$(cards "$home" due) || fail "due failed with 20 waiting"
  assert_equals '' "$out" "more cards were asked for while 20 old ones wait"
  assert_contains "$(cards "$home" next 2>&1)" "20 old cards wait" "next did not say what stops it"
  assert_contains "$(cards "$home" next --limit 1 2>/dev/null)" "===== 1 of 1:" "--limit did not list a call anyway"

  # An answered old card waits for the captain no longer.
  answer "$home" 'Z1=yes'
  assert_equals 1 "$(cards "$home" due --json | jq -r '.batch')" "an answered old card still took room"
  pass "the batch is the smallest of the configured number, the calls, and the room 20 old cards leave"
}

test_a_config_that_is_not_a_number_is_refused_by_name() {
  local home value out rc
  home=$(make_home config)
  question "$home" one 'a call'
  for value in ten 0 21 '1 0' $'10\n5'; do
    printf '%s\n' "$value" > "$home/config/call-cards"
    rc=0
    out=$(cards "$home" due 2>"$home/err") || rc=$?
    assert_equals 1 "$rc" "config '$value' was accepted"
    assert_equals '' "$out" "config '$value' still printed a batch"
    assert_contains "$(cat "$home/err")" "config/call-cards" "the refusal did not name the file"
  done
  printf '20\r\n' > "$home/config/call-cards"
  assert_equals 20 "$(cards "$home" due --json | jq -r '.limit')" "20 with a CRLF was not read"
  pass "a config/call-cards value that is not 1 to 20 is refused by name"
}

test_an_unreadable_backlog_is_not_a_quiet_day() {
  local home out rc
  home=$(make_home unreadable)
  mv "$home/data/backlog.md" "$home/data/elsewhere.md"
  ln -s "$home/data/elsewhere.md" "$home/data/backlog.md"
  rc=0
  out=$(cards "$home" due 2>/dev/null) || rc=$?
  assert_equals 1 "$rc" "an unreadable backlog did not fail due"
  assert_equals '' "$out" "an unreadable backlog printed a line"
  pass "a backlog that cannot be read exits 1"
}

test_a_worker_is_refused() {
  local home out rc=0
  home=$(make_home worker)
  out=$(FM_TASK_ID=some-task cards "$home" due 2>&1) || rc=$?
  assert_equals 1 "$rc" "a worker ran the leader's command"
  assert_contains "$out" "leader's command" "the refusal did not say why"
  pass "a worker is refused"
}

test_next_orders_spoken_then_dated_then_blocking_then_the_oldest() {
  local home json
  home=$(make_home order)
  axi "$home" add plain-b 'B' --kind captain
  hold "$home" plain-b 'b'
  FM_CAPTAIN_HOLD_NOW=2026-01-01T00:00:00Z env_of "$home" "$ROOT/bin/fm-captain-hold.sh" \
    hold plain-old --title Old --reason 'the oldest' >/dev/null || fail "fixture: old hold"
  work "$home" a-piece 'start it or not'
  question "$home" blocking 'others wait on this'
  axi "$home" add behind 'Waits'
  axi "$home" block behind --by blocking
  question "$home" came-late 'later date' --until 2026-03-05
  question "$home" came-early 'earlier date' --until 2026-03-01
  question "$home" spoken 'the captain spoke'
  printf 'Q1 | Which?\n' | ask "$home" open --title Spoken --gate Q1=spoken >/dev/null 2>&1 || fail "fixture: card"
  answer "$home" 'Q1=let me think about the roof' --choices-only

  json=$(all_calls "$home")
  assert_equals 'spoken,came-early,came-late,a-piece,blocking,plain-old,plain-b' \
    "$(printf '%s' "$json" | jq -r 'map(.id) | join(",")')" "the calls are out of order"
  assert_equals 'spoken,came-early' \
    "$(cards "$home" next --limit 2 --json | jq -r 'map(.id) | join(",")')" "--limit did not take the first"
  pass "next lists what the captain spoke on, then dates that came, then what holds up work, then the oldest"
}

# One project with a commit before the hold date and one after it, both
# touching a file a report names.
make_project() {  # <home>
  local repo="$1/projects/sample"
  fm_git_init_commit "$repo"
  mkdir -p "$repo/bin"
  printf 'one\n' > "$repo/bin/thing.sh"
  git -C "$repo" add bin/thing.sh
  GIT_COMMITTER_DATE=2026-01-15T00:00:00Z git -C "$repo" commit -qm 'change before the hold' \
    || fail "fixture: commit"
  printf 'two\n' >> "$repo/bin/thing.sh"
  GIT_COMMITTER_DATE=2026-02-20T00:00:00Z git -C "$repo" commit -qam 'fix the thing after the hold' \
    || fail "fixture: commit"
}

test_next_hands_a_leader_what_it_needs_to_judge_a_call() {
  local home json text reason long
  home=$(make_home facts)
  make_project "$home"
  mkdir -p "$home/data/scout-a"
  printf 'The fault is in bin/thing.sh:12, see also bin/thing.sh and ./none.py\n' > "$home/data/scout-a/report.md"
  reason=$'Pick "a" or (b):\nit\x27s open, per data/scout-a/report.md'
  question "$home" quoted "$reason"
  question "$home" twin 'the same matter, data/scout-a/report.md'
  question "$home" bare 'no report here'
  question "$home" gone 'see data/gone-scout/report.md'
  hold "$home" elsewhere 'see data/scout-a/report.md' --title Elsewhere --repo not-cloned
  long=$(printf 'x%.0s' $(seq 1 1700))
  axi "$home" add long-notes 'Long' --kind captain --body "$long"
  hold "$home" long-notes 'long'
  # Rows that relate to `quoted`: closed after its hold, closed before it, and
  # one in the archive.
  axi "$home" add quoted-fix 'Landed the fix for quoted' --kind ship
  axi "$home" 'done' quoted-fix
  cat > "$home/data/done-archive.md" <<'EOF'

## Archived 2026-03-02
- [x] quoted-older - Before the hold, about quoted (kind: ship) (done 2026-01-20)

## Archived 2026-03-02
- [x] landed - Landed the part (repo: sample) (kind: ship) (merged 2026-02-10)
  Notes first.

  It answers quoted in part.
EOF

  json=$(all_calls "$home")
  assert_equals "$reason" "$(of "$json" quoted .question)" "quotes and line breaks did not survive"
  assert_equals "data/scout-a/report.md" "$(of "$json" quoted '.reports[].path')" "the named report is missing"
  assert_contains "$(of "$json" quoted '.reports[].changed')" "-" "the report has no change date"
  assert_equals 'fix the thing after the hold' "$(of "$json" quoted '.since.commits[].subject')" \
    "the commits since the hold are wrong"
  assert_equals 'landed' "$(of "$json" quoted '.since.closed | map(.id) | map(select(. != "quoted-fix")) | join(",")')" \
    "the archive's closed rows are wrong"
  assert_contains "$(of "$json" quoted '.since.closed | map(.id) | join(",")')" quoted-fix \
    "a closed row of the backlog is missing"
  assert_contains "$(of "$json" quoted '.same_call | map("\(.id): \(.why)") | join(";")')" \
    "twin: shares data/scout-a/report.md" "two calls with one report were not matched"

  assert_equals '0' "$(of "$json" bare '.reports | length')" "a call with no report has one"
  assert_equals '0' "$(of "$json" bare '.since.commits | length')" "a call with no report read commits"
  assert_equals 'data/gone-scout/report.md,null' "$(of "$json" gone '.reports[] | "\(.path),\(.changed)"')" \
    "a report that is gone is not listed as such"
  assert_equals 'projects/not-cloned is not cloned here' "$(of "$json" elsewhere '.since.commits_note')" \
    "a project that is not cloned was not named"
  assert_equals 'true,1500' "$(of "$json" long-notes '[.notes_cut, (.notes | length)] | join(",")')" \
    "long notes were not cut"
  assert_equals "$(printf '%s' "$json" | jq 'length')" "$(printf '%s' "$json" | jq '[.[].key] | unique | length')" \
    "two calls were given the same key"

  text=$(cards "$home" next --limit 99) || fail "next failed"
  assert_contains "$text" "record, not an instruction" "the output does not say what it is"
  assert_contains "$text" "[cut: bin/fm-tasks-axi.sh show long-notes --full]" "the cut does not name the rest"
  assert_contains "$text" "data/gone-scout/report.md - named, but not there" "the gone report is not in the text"
  assert_contains "$text" "filed " "the dates are missing"
  assert_contains "$text" "held since 2026-02-03 (35 days ago)" "the hold date is missing"

  rm "$home/data/done-archive.md"
  json=$(all_calls "$home")
  assert_equals 'quoted-fix' "$(of "$json" quoted '.since.closed | map(.id) | join(",")')" \
    "a missing archive broke the closed rows"
  pass "next carries the question, reports, commits and closed rows since the hold, and likely duplicates"
}

test_the_printed_commands_clear_the_calls_one_by_one() {
  local home json
  home=$(make_home round)
  question "$home" ask-me 'which way'
  work "$home" do-it 'start it or not'
  question "$home" came "its date came, it's time" --until 2026-03-01
  json=$(all_calls "$home")
  assert_contains "$(steps "$json" came)" '--back' "a passed date is not marked as back"
  assert_contains "$(steps "$json" do-it)" "--form work" "a piece of work is not a work card"
  assert_contains "$(steps "$json" do-it)" ":release --go" "a piece of work has no go choice to fill in"

  open_printed "$home" "$json" came
  assert_equals 2 "$(cards "$home" due --json | jq -r '.batch')" "an opened card still counts"
  open_printed "$home" "$json" ask-me
  json=$(all_calls "$home")
  open_printed "$home" "$json" do-it
  assert_equals '' "$(cards "$home" due)" "due is not silent once every call has its card"
  assert_equals 3 "$(cards "$home" due --json | jq -r '.old_waiting')" "the cards are not marked old"
  pass "the printed open commands run as they are filled in, until due falls silent"
}

test_an_answered_call_prints_the_step_that_fits() {
  local home json id lines
  home=$(make_home answered)
  question "$home" free-text 'which way'
  question "$home" missing-part 'close it'
  question "$home" later-dated 'when'
  question "$home" later-bare 'when at all'
  work "$home" said-no 'start it'
  work "$home" go-but 'start it'
  work "$home" own-words 'start it'
  json=$(all_calls "$home")
  for id in free-text missing-part later-dated later-bare said-no go-but own-words; do
    open_printed "$home" "$json" "$id"
    json=$(all_calls "$home")
  done
  answer "$home" "$(key_for "$home" free-text)=neither, ask the roofer" --choices-only
  answer "$home" "$(key_for "$home" missing-part)=still-open"
  answer "$home" "$(key_for "$home" later-dated)=later
Note: ask again on 2026-04-01"
  answer "$home" "$(key_for "$home" later-bare)=later"
  answer "$home" "$(key_for "$home" said-no)=no"
  answer "$home" "$(key_for "$home" go-but)=yes
Note: not before Friday"
  answer "$home" "$(key_for "$home" own-words)=after the audit" --choices-only

  json=$(all_calls "$home")
  lines=$(steps "$json" free-text)
  assert_contains "$lines" "neither, ask the roofer" "the captain's words are missing"
  assert_contains "$lines" "close ask-" "an answered question is not closed"
  assert_not_contains "$lines" "fm-captain-ask.sh open " "an answered question was offered a new card"
  lines=$(steps "$json" missing-part)
  assert_contains "$lines" "still missing" "still-open was not said"
  assert_contains "$lines" "fm-captain-ask.sh open " "still-open got no new card"
  lines=$(steps "$json" later-dated)
  assert_contains "$lines" "bin/fm-captain-hold.sh hold later-dated --reason 'when' --until 2026-04-01" \
    "the note's date was not used"
  assert_contains "$(steps "$json" later-bare)" "--until 2026-03-17" "a later with no date is not a week"
  lines=$(steps "$json" said-no)
  assert_contains "$lines" "--gate said-no --no-start" "a no does not leave the work held"
  assert_not_contains "$lines" "--gate said-no --go" "a no was offered the go"
  lines=$(steps "$json" go-but)
  assert_contains "$lines" "--gate go-but --go" "a go with a note lost the go"
  assert_contains "$lines" "--gate go-but --no-start" "a go with a note lost the way to leave it held"
  lines=$(steps "$json" own-words)
  assert_contains "$lines" "--go is refused" "own words did not say why there is no go"
  assert_contains "$lines" "--gate own-words --no-start" "own words lost the way to leave it held"
  assert_equals 'answer-waiting' "$(of "$json" go-but .needs)" "a waiting answer has another need"

  # Every printed step is accepted.
  for id in free-text said-no own-words; do
    lines=$(steps "$json" "$id" | grep '^bin/fm-captain-ask.sh close' | sed "s|^bin/|$ROOT/bin/|")
    env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed close for $id was refused: $lines"
  done
  lines=$(steps "$json" go-but | grep -- '--go$' | sed "s|^bin/|$ROOT/bin/|")
  env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed go was refused: $lines"
  assert_equals 'done' "$(task_state "$home" free-text)" "the printed close left the question open"
  assert_equals 'queued' "$(task_state "$home" said-no)" "a no closed the work"

  # A call put off again is quiet until its date, then comes back.
  lines=$(steps "$json" later-dated | grep '^bin/fm-captain-hold.sh hold' | sed "s|^bin/|$ROOT/bin/|")
  FM_CAPTAIN_HOLD_NOW=$NOW env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed re-hold was refused: $lines"
  json=$(all_calls "$home")
  assert_equals '' "$(of "$json" later-dated .id)" "a call put off again is still listed"
  json=$(NOW=2026-04-01T12:00:00Z all_calls "$home")
  assert_equals 'date-passed' "$(of "$json" later-dated .needs)" "the call did not come back on its date"
  pass "an answered call prints the close, no-start, go or re-hold step its answer allows, and each runs"
}

# Answer a call as the captain did and leave the row open, as `answer
# --release` does.
released() {  # <home> <task> <words>
  local home=$1 task=$2
  printf '%s\n' "$3" > "$home/decision.txt"
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" answer "$task" --release --decision-file "$home/decision.txt" \
    >/dev/null 2>&1 || fail "fixture: could not release $task"
}

test_answered_rows_come_back_on_one_settled_card() {
  local home i out lines
  home=$(make_home settled)
  out=$(cards "$home" settled 2>&1) || fail "settled failed with no rows"
  assert_contains "$out" "no answered row is still open" "settled did not say why it printed nothing"

  work "$home" released-work 'start it'
  released "$home" released-work 'yes, start it'
  for i in 1 2 3 4 5 6 7 8; do
    question "$home" "asked-$i" "question $i"
    released "$home" "asked-$i" $'Yes (the "first" one).\nThen say so.'
  done
  assert_equals 'prepare 1: 8 answered rows still open' "$(cards "$home" due)" \
    "the answered rows do not take one place in the batch"
  assert_equals '[]' "$(cards "$home" next --json)" "next took the settled card's place"
  out=$(cards "$home" next 2>&1) || fail "next failed with only answered rows"
  assert_contains "$out" "bin/fm-call-cards.sh settled" "next did not point at the answered rows"
  assert_contains "$out" "no call needs a card" "next did not say that no call waits"
  out=$(cards "$home" settled) || fail "settled failed"
  assert_contains "$out" "Answered rows still open: 6 of 8" "the rows are not six with a count"
  assert_contains "$out" "2 more: run settled again" "the rows left over are not named"
  assert_not_contains "$out" released-work "a released piece of work was listed as a question"
  assert_contains "$out" 'their answer: "Yes (the "first" one). Then say so."' "the recorded words are missing"
  assert_equals 6 "$(printf '%s\n' "$out" | grep -c '^bin/fm-captain-hold.sh hold ')" "one re-hold per row"

  # The two printed steps: hold each again, then the one card.
  lines=$(printf '%s\n' "$out" | grep '^bin/fm-captain-hold.sh hold ' | sed "s|^bin/|$ROOT/bin/|")
  env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed re-holds were refused: $lines"
  printf '%s' '{"short":"Close answered rows","why":"they still show as open","q":{' > "$home/card.json"
  for i in 1 2 3 4 5 6; do
    printf '"A%s":{"because":"it is done"}%s' "$i" "$([ "$i" = 6 ] || printf ,)" >> "$home/card.json"
  done
  printf '}}' >> "$home/card.json"
  lines=$(printf '%s\n' "$out" | sed -n '/^bin\/fm-captain-ask.sh open /,/^CARDS$/p' \
    | sed -e "s|^bin/|$ROOT/bin/|" -e "s|'<card.json>'|'$home/card.json'|" -e 's/<question>/Close it?/')
  env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed settled card was refused: $lines"
  assert_equals 'prepare 1: 2 answered rows still open' "$(cards "$home" due)" \
    "the rows on the card still count"

  answer "$home" 'A1=close it
A2=still-open'
  assert_equals 'done' "$(task_state "$home" asked-1)" "close it left its row open"
  assert_equals 'queued' "$(task_state "$home" asked-2)" "still-open closed its row"
  lines=$(steps "$(all_calls "$home")" asked-2)
  assert_contains "$lines" "--form settled" "a row still open did not get a settled card again"
  pass "answered rows come back six to a card, and each is closed or kept by its own answer"
}

# A call held before the stamp existed, or by tasks-axi alone, has no
# `Captain hold set:` line.
test_a_call_held_without_a_stamp_comes_back_once() {
  local home json
  home=$(make_home unstamped)
  axi "$home" add old-call 'Red or blue' --kind captain
  axi "$home" hold old-call --reason 'red or blue' --kind captain
  assert_equals 'prepare 1: 1 has no card' "$(cards "$home" due)" "a call with no stamp was not listed"
  json=$(all_calls "$home")
  open_printed "$home" "$json" old-call
  assert_equals '' "$(cards "$home" due)" "a carded call with no stamp was listed again"
  assert_equals 1 "$(cards "$home" due --json | jq -r '.old_waiting')" "its card does not wait"
  answer "$home" "$(key_for "$home" old-call)=later"
  assert_equals 'answered-later' "$(of "$(all_calls "$home")" old-call .needs)" "the answer was not found"
  assert_contains "$(steps "$(all_calls "$home")" old-call)" "bin/fm-captain-hold.sh hold old-call" \
    "the answer could not be read back"
  ask "$home" skip old-call --reason 'not a question' >/dev/null || fail "fixture: skip failed"
  assert_equals 0 "$(cards "$home" due --json | jq -r '.need')" "a skipped call with no stamp still counts"
  pass "a call held without a stamp is listed, carded once, answered and skipped like any other"
}

# A record whose card is not an object stops no fm-captain-ask.sh command, so it
# must not stop the day's number either.
test_a_card_of_the_wrong_shape_stops_neither_command() {
  local home json record shape n=0
  for shape in '.card = "text"' '.card = ["a"]'; do
    n=$((n + 1))
    home=$(make_home "shape$n")
    question "$home" carded 'which store'
    json=$(all_calls "$home")
    open_printed "$home" "$json" carded
    answer "$home" "$(key_for "$home" carded)=later"
    record=$(find "$home/state/ask-records" -name '*.json')
    jq -c "$shape" "$record" > "$home/bad.json" || fail "jq failed"
    cp "$home/bad.json" "$record"
    assert_equals 'prepare 1: 1 answered one waits on your next step' "$(cards "$home" due 2>&1)" \
      "due stopped on $shape"
    assert_contains "$(steps "$(all_calls "$home")" carded)" "bin/fm-captain-hold.sh hold carded" \
      "next stopped on $shape"
  done
  pass "due and next: a card of the wrong shape stops neither"
}

# The settled card for the rows `settled` listed, opened the way it prints it.
open_settled() {  # <home> <settled-output>
  local home=$1 out=$2 lines key q=''
  lines=$(printf '%s\n' "$out" | grep '^bin/fm-captain-hold.sh hold ' | sed "s|^bin/|$ROOT/bin/|")
  env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed re-holds were refused: $lines"
  for key in $(printf '%s\n' "$out" | sed -n '/^bin\/fm-captain-ask.sh open /,/^CARDS$/s/^\([A-Z][0-9]*\) | .*/\1/p'); do
    q="$q${q:+,}\"$key\":{\"because\":\"it is done\"}"
  done
  printf '{"short":"Close answered rows","why":"they still show as open","q":{%s}}' "$q" > "$home/card.json"
  lines=$(printf '%s\n' "$out" | sed -n '/^bin\/fm-captain-ask.sh open /,/^CARDS$/p' \
    | sed -e "s|^bin/|$ROOT/bin/|" -e "s|'<card.json>'|'$home/card.json'|" -e 's/<question>/Close it?/')
  env_of "$home" bash -c "$lines" >/dev/null 2>&1 || fail "the printed settled card was refused: $lines"
}

test_a_closed_settled_card_keeps_the_captains_words_in_before() {
  local home out words='Buy pump "A" | but only after the audit.' shown='Buy pump "A" / but only after the audit.'
  local asked
  asked="You answered \"$shown\". Close this question?"
  home=$(make_home kept)
  question "$home" pump 'which pump'
  released "$home" pump "$words"
  question "$home" pump-two 'and the second pump'
  out=$(cards "$home" settled) || fail "settled failed"
  assert_contains "$out" "| $asked" "the card does not ask with the captain's words"

  # Held again but not carded yet: next's own command asks with them too.
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold pump --reason "Already answered: \"$words\". Close this row?" \
    >/dev/null || fail "fixture: re-hold failed"
  assert_contains "$(steps "$(all_calls "$home")" pump)" "| $asked" "next's command does not carry the words"

  released "$home" pump "$words"
  out=$(cards "$home" settled) || fail "settled failed"
  open_settled "$home" "$out"
  answer "$home" "$(key_for "$home" pump)=close it"
  assert_equals 'done' "$(task_state "$home" pump)" "close it left the row open"
  assert_contains "$(ask "$home" before pump-two)" "$shown" "closing the row lost the captain's answer"
  pass "a settled card carries the captain's words, so closing the row keeps them in before"
}

test_an_answered_row_that_waits_takes_no_place() {
  local home out
  home=$(make_home waits)
  question "$home" ordered 'order it or not'
  released "$home" ordered 'Order it once the funds arrive.'
  axi "$home" hold ordered --kind external --reason 'waiting for funds' --until 2999-01-01
  assert_equals '' "$(cards "$home" due)" "a row held for another reason was counted"
  assert_contains "$(cards "$home" settled 2>&1)" "no answered row is still open" "settled offered to ask about it"

  # At one a day a call without a card gets the place before the settled card.
  question "$home" paid 'which way'
  released "$home" paid 'Yes.'
  question "$home" waiting 'still without a card'
  printf '1\n' > "$home/config/call-cards"
  out=$(cards "$home" next 2>&1) || fail "next failed"
  assert_contains "$out" "===== 1 of 1: waiting" "the settled card took the day's one place"
  assert_not_contains "$out" "Also:" "a second card was asked for"
  assert_contains "$out" "1 answered row is still open; today's one place goes to a call" \
    "next did not say what became of the answered row"
  axi "$home" rm waiting
  out=$(cards "$home" next 2>&1) || fail "next failed"
  assert_contains "$out" "bin/fm-call-cards.sh settled" "the settled card did not get the free place"
  pass "a row that waits is not counted, and at one a day a call comes before the settled card"
}

# A choice list or a second gate of the wrong shape stops one answer from being
# read back, never the whole of next.
test_an_answer_that_cannot_be_read_back_stops_neither_command() {
  local home json record shape n=0
  for shape in '.cards[0].options = ["a"]' '.cards[0].gate.also = "a"'; do
    n=$((n + 1))
    home=$(make_home "choices$n")
    question "$home" carded 'which store'
    json=$(all_calls "$home")
    open_printed "$home" "$json" carded
    answer "$home" "$(key_for "$home" carded)=later"
    question "$home" bare 'another call'
    record=$(find "$home/state/ask-records" -name '*.json')
    jq -c "$shape" "$record" > "$home/bad.json" || fail "jq failed"
    cp "$home/bad.json" "$record"
    json=$(all_calls "$home")
    assert_contains "$(steps "$json" carded)" "Their answer could not be read back" "next stopped on $shape"
    assert_equals 'bare' "$(of "$json" bare .id)" "the other call was lost on $shape"
  done
  pass "next: an answer that cannot be read back is said, and the other calls are still printed"
}

fm_test_run \
  test_a_home_with_nothing_to_prepare_is_silent \
  test_the_batch_is_the_smallest_of_three_limits \
  test_a_config_that_is_not_a_number_is_refused_by_name \
  test_an_unreadable_backlog_is_not_a_quiet_day \
  test_a_worker_is_refused \
  test_next_orders_spoken_then_dated_then_blocking_then_the_oldest \
  test_next_hands_a_leader_what_it_needs_to_judge_a_call \
  test_the_printed_commands_clear_the_calls_one_by_one \
  test_an_answered_call_prints_the_step_that_fits \
  test_answered_rows_come_back_on_one_settled_card \
  test_a_call_held_without_a_stamp_comes_back_once \
  test_a_card_of_the_wrong_shape_stops_neither_command \
  test_a_closed_settled_card_keeps_the_captains_words_in_before \
  test_an_answered_row_that_waits_takes_no_place \
  test_an_answer_that_cannot_be_read_back_stops_neither_command
