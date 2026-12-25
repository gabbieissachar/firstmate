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

# Fill the blanks of the printed `open` command and run it.
open_printed() {  # <home> <next-json> <task>
  local home=$1 command
  command=$(steps "$2" "$3" | sed -n '/^bin\/fm-captain-ask.sh open /,/^CARDS$/p')
  [ -n "$command" ] || fail "next printed no open command for $3"
  command=$(printf '%s\n' "$command" \
    | sed -e "1s|^bin/|$ROOT/bin/|" -e 's/<question>/Which one?/' -e 's/<choice>\*/yes*/' \
      -e 's/| <choice>$/| no/' -e "s/=<choice>'/=yes'/")
  env_of "$home" bash -c "$command" >/dev/null 2>&1 || fail "the printed open command for $3 was refused: $command"
}

answer() {  # <home> <reply> [answered args...]
  local home=$1 reply=$2
  shift 2
  printf '%s\n' "$reply" | ask "$home" answered "$@" >/dev/null 2>&1 || fail "fixture: could not answer $reply"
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
    printf 'Z%s | Old question %s?\n' "$i" "$i" \
      | ask "$home" open --title "Old $i" --old --checked >/dev/null 2>&1 || fail "fixture: old card $i"
  done
  printf 'Y1 | New question?\n' | ask "$home" open --title New --checked >/dev/null 2>&1 || fail "fixture: new card"
  out=$(cards "$home" due --json)
  assert_equals '1,19' "$(printf '%s' "$out" | jq -r '[.batch, .old_waiting] | join(",")')" \
    "old cards that wait did not take the room"

  # The twentieth is gated: it takes the last place, and the batch stops.
  printf 'X1 | Old and gated?\n' | ask "$home" open --title Gated --old --checked --gate X1=first >/dev/null 2>&1 \
    || fail "fixture: gated old card"
  out=$(cards "$home" due) || fail "due failed with 20 waiting"
  assert_equals '' "$out" "more cards were asked for while 20 old ones wait"
  assert_contains "$(cards "$home" next 2>&1)" "20 old cards wait" "next did not say what stops it"
  assert_contains "$(cards "$home" next --limit 1 2>/dev/null)" "===== 1 of 1:" "--limit did not list a call anyway"

  # An answered old card waits for the captain no longer.
  answer "$home" 'Z1=done with it'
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
  # The keys the open cards got, read back from the records.
  key_for() {
    ask "$home" list --json | jq -r --arg t "$1" '.[] | .cards[] | select(.gate.task == $t) | .key'
  }
  answer "$home" "$(key_for free-text)=neither, ask the roofer" --choices-only
  answer "$home" "$(key_for missing-part)=still-open"
  answer "$home" "$(key_for later-dated)=later
Note: ask again on 2026-04-01"
  answer "$home" "$(key_for later-bare)=later"
  answer "$home" "$(key_for said-no)=no"
  answer "$home" "$(key_for go-but)=yes
Note: not before Friday"
  answer "$home" "$(key_for own-words)=after the audit" --choices-only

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

fm_test_run \
  test_a_home_with_nothing_to_prepare_is_silent \
  test_the_batch_is_the_smallest_of_three_limits \
  test_a_config_that_is_not_a_number_is_refused_by_name \
  test_an_unreadable_backlog_is_not_a_quiet_day \
  test_a_worker_is_refused \
  test_next_orders_spoken_then_dated_then_blocking_then_the_oldest \
  test_next_hands_a_leader_what_it_needs_to_judge_a_call \
  test_the_printed_commands_clear_the_calls_one_by_one \
  test_an_answered_call_prints_the_step_that_fits
