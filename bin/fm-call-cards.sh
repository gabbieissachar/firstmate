#!/usr/bin/env bash
# fm-call-cards.sh - the calls already held that still need a card.
#
# Calls held for the captain before their home wrote cards come back as cards, a
# few a day. This command gathers and checks what a leader needs to write each
# one; the leader's judgement writes it. It only reads: nothing here holds,
# closes, edits or answers a call, and nothing it prints is an instruction of the
# captain's.
#
# Usage:
#   fm-call-cards.sh next [--limit N] [--json]
#   fm-call-cards.sh settled
#   fm-call-cards.sh due [--json]
#
# DUE prints the day's batch as one line, for example
#   prepare 10: 19 came back on their date, 60 have no card
# and nothing when the batch is 0. The batch is the smallest of
#   (a) the number in config/call-cards (1 to 20; an empty or absent file is 10),
#   (b) the calls `fm-captain-ask.sh missing` lists, so a skipped call and one
#       put off to a later date never count, plus one when `settled` has rows,
#   (c) 20 minus the old cards (`card.old`) of this home that still wait for the
#       captain: with 20 unanswered, nothing more is prepared.
# The one card for the rows `settled` lists takes one of those places, except
# that a batch of one goes to a call without a card while there is one.
# --json prints {batch, limit, need, date_passed, no_card, answered, old_waiting,
# settled, settled_place, line}, also when the batch is 0; settled_place is 1
# when that card has a place. config/call-cards also puts the line
# in the session-start digest and has the watcher wake the leader with it once a
# UTC day; every command works without the file.
#
# SETTLED prints the questions the captain has answered that are still open: rows
# of kind captain with no hold whose newest resolution record released them; a
# row held for another reason waits on that and is left alone. Six at most,
# oldest first, with the recorded answer (cut at 200 characters) and the related
# closed rows, then the two steps: hold each again, then one `settled` card with
# one key and one gate per row, on which the captain closes each row or says it
# is still open. Each question carries the recorded answer, so it stays on record
# once the card's own answer is the newest one.
#
# NEXT prints the calls of that batch, less the place the settled card takes, or
# the first N with --limit. First those
# the captain has spoken on (oldest answer first), then those whose date came
# (oldest date first), then those that hold up work (a piece of work, or a row
# that blocks another), then the rest, oldest first. Each call carries:
#   - its kind, state and project, and when it was filed, held and put off to;
#   - the question and the notes, each cut at 1500 characters;
#   - the data/<id>/report.md files its text names, its own and its origin's,
#     with the day each last changed;
#   - what happened since it was held: related rows closed, in the backlog and in
#     data/done-archive.md (bin/fm-captain-calls-lib.sh owns the relation), and
#     up to 8 commits of projects/<repo> touching the files its reports name most
#     (10 of them at most; each git call is bounded, and nothing is fetched);
#   - other held calls that may be the same one: a shared report or origin, or an
#     id one names of the other. A hint, never a reason to merge;
#   - the captain's earlier answers on the same work
#     (`fm-captain-ask.sh before`);
#   - the next step, with a free key: the `open` command to fill in, or for an
#     answered call the `close` or re-hold command that fits the answer, or that
#     the answer could not be read back.
# --json prints the same as one array.
#
# This is the leader's command; a worker is refused. A backlog, a record store or
# a config value that cannot be read exits 1 and prints no batch.
#
# Test seam: FM_CAPTAIN_ASK_NOW pins the UTC time, as for fm-captain-ask.sh.
# Exit codes: 0 done, also with nothing to prepare; 1 refused or failed; 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
# fm-captain-ask-lib.sh reads its own directory from this name.
FM_ASK_SCRIPT_DIR=$SCRIPT_DIR
ASK="$SCRIPT_DIR/fm-captain-ask.sh"
JQ_PROG="$SCRIPT_DIR/fm-call-cards.jq"
ASK_JQ="$SCRIPT_DIR/fm-captain-ask.jq"
GIT_BOUND=5
# The commits read per call, and the report-named files they must touch.
COMMITS=8
PATHS=10

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-captain-ask-lib.sh
. "$SCRIPT_DIR/fm-captain-ask-lib.sh"
# shellcheck source=bin/fm-captain-calls-lib.sh
. "$SCRIPT_DIR/fm-captain-calls-lib.sh"

print_header() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

usage() {
  print_header >&2
  exit 2
}

die() {
  printf 'fm-call-cards: %s\n' "$*" >&2
  exit 1
}

# The number config/call-cards asks for.
batch_limit() {
  local file="$CONFIG/call-cards" value='' more=''
  if [ -e "$file" ]; then
    { [ -f "$file" ] && [ -r "$file" ]; } || die "cannot read $file"
    { read -r value; read -r more; } < "$file" || true
    value=${value%$'\r'}
    more=${more%$'\r'}
  fi
  [ -z "$more" ] || die "$file must hold one number from 1 to 20, or nothing for 10"
  case "$value" in
    '') printf '10' ;;
    [1-9]|1[0-9]|20) printf '%s' "$value" ;;
    *) die "$file must hold a number from 1 to 20, or nothing for 10, not: $value" ;;
  esac
}

# The calls without a card, as fm-captain-ask.sh lists them.
missing_json() {
  local out rows
  out=$("$ASK" missing --json 2>&1) || { printf '%s\n' "$out" >&2; die "could not list the calls without a card"; }
  rows=$(printf '%s\n' "$out" | grep -m 1 '^\[') || die "could not read the calls without a card"
  printf '%s' "$rows"
}

# Sets LIMIT, NEED, ROWS, VIEWS and DUE.
read_due() {
  LIMIT=$(batch_limit) || exit 1
  NEED=$(missing_json) || exit 1
  read_rows
  VIEWS=$("$ASK" list --json) || die "could not read the records"
  DUE=$(printf '%s' "$VIEWS" | jq -c --arg mode due --slurpfile need <(printf '%s' "$NEED") \
    --slurpfile rows <(printf '%s' "$ROWS") --argjson limit "$LIMIT" -f "$JQ_PROG") \
    || die "could not work out the day's batch"
}

# Sets ROWS, with the body of any row in full where the listing cut off what
# says whether it was answered.
read_rows() {
  local id text
  ROWS=$(fm_calls_rows_json "$FM_HOME") || die "could not read the backlog"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    text=$(show_full "$id") || die "could not read $id"
    ROWS=$(printf '%s' "$ROWS" | jq -c --arg id "$id" --slurpfile text <(printf '%s' "$text") \
      'map(if .id == $id then .body = $text[0].body else . end)') || die "could not read $id"
  done < <(printf '%s' "$ROWS" | jq -r --arg mode unread -f "$JQ_PROG")
}

# The day each closed row of the listing was closed, and the archived rows.
read_closed() {
  local listing
  listing=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" list --state 'done' --fields closed </dev/null) \
    || die "could not list the closed rows"
  # A row line is `  <id>,done,<kind>,<repo>,<title>,<closed>`.
  LISTED_CLOSED=$(printf '%s\n' "$listing" | sed -n 's/^  \([A-Za-z0-9._-]*\),.*,\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)$/\1 \2/p' \
    | jq -R -s -c '[split("\n")[] | select(. != "") | split(" ") | {(.[0]): .[1]}] | add // {}') \
    || die "could not read the closed rows"
  ARCHIVE='[]'
  [ -f "$DATA/done-archive.md" ] || return 0
  ARCHIVE=$(perl -MJSON::PP -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my (%rows, @ids, $row);
    while (my $line = <STDIN>) {
      chomp $line;
      if ($line =~ /^- \[x\] (\S+) - (.*)$/) {
        my ($id, $title) = ($1, $2);
        my ($closed) = $title =~ /.*\((?:reported|merged|done) (\d{4}-\d\d-\d\d)\)/;
        $title =~ s/\s*\((?:repo|kind|since|reported|merged|done|priority|hold[a-z-]*|blocked-by)\b[^()]*\)//g;
        push @ids, $id unless $rows{$id};
        $row = $rows{$id} = {id => $id, title => $title, body => "", closed => $closed};
      } elsif ($row && ($line eq "" || $line =~ s/^  //)) {
        $row->{body} .= "$line\n";
      } else {
        undef $row;
      }
    }
    s/\s+\z// for map { $_->{body} } values %rows;
    print JSON::PP->new->encode([map { $rows{$_} } @ids]);
  ' < "$DATA/done-archive.md") || die "could not read $DATA/done-archive.md"
}

# Sets ROWS_CLOSED, the rows a closed relative is looked for in, and
# CLOSED_BY_ID, the day and title of each.
read_closed_rows() {
  read_closed
  ROWS_CLOSED=$(printf '%s' "$ROWS" | jq -c --arg mode closed --slurpfile archive <(printf '%s' "$ARCHIVE") -f "$JQ_PROG") \
    || die "could not read the closed rows"
  CLOSED_BY_ID=$(printf '%s' "$ARCHIVE" | jq -c --slurpfile listed <(printf '%s' "$LISTED_CLOSED") \
    --slurpfile rows <(printf '%s' "$ROWS") '
    (reduce .[] as $a ({}; .[$a.id] = {closed: $a.closed, title: $a.title}))
    + (reduce ($rows[0][] | select(.state == "done")) as $r ({}; .[$r.id] = {closed: $listed[0][$r.id], title: $r.title}))') \
    || die "could not read the closed rows"
}

# <n> card keys no record of this home uses; sets the array KEYS.
free_keys() {  # <n>
  KEYS=()
  [ "$1" -gt 0 ] || return 0
  # shellcheck disable=SC2207 # keys are single words.
  KEYS=($(fm_ask_derive "$STATE" | jq -r --arg mode free --argjson n "$1" -f "$ASK_JQ")) \
    || die "could not read the records"
}

# {title, body} of one row in full.
show_full() {  # <id>
  local out
  out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" --full </dev/null) || return 1
  printf '%s\n' "$out" | perl -MJSON::PP -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my $json = JSON::PP->new->allow_nonref;
    my %got;
    while (my $line = <STDIN>) {
      chomp $line;
      next unless $line =~ /^  (title|body): (.*)$/;
      my ($name, $value) = ($1, $2);
      $got{$name} = $value =~ /^"/ ? $json->decode($value) : $value;
    }
    print $json->encode(\%got);
  '
}

file_day() {  # <path>
  perl -e 'my @t = gmtime((stat $ARGV[0])[9]); printf "%04d-%02d-%02d", $t[5] + 1900, $t[4] + 1, $t[3]' "$1"
}

# Sets REPORTS to [{file, changed}] and REPORT_FILES to those that exist. A named
# report that is gone is listed; the call's own and its origin's only when there.
read_reports() {  # <named-report-lines> <own-id> <origin>
  local named=$1 rel file id changed seen=' '
  REPORTS='[]'
  REPORT_FILES=()
  for id in "$2" "$3"; do
    case "$id" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
    [ ! -f "$DATA/$id/report.md" ] || named="$named"$'\n'"data/$id/report.md"
  done
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$seen" in *" $rel "*) continue ;; esac
    seen="$seen$rel "
    file="$DATA/${rel#data/}"
    changed=''
    if [ -f "$file" ]; then
      changed=$(file_day "$file")
      REPORT_FILES+=("$file")
    fi
    REPORTS=$(printf '%s' "$REPORTS" | jq -c --arg f "$file" --arg r "$rel" --arg c "$changed" \
      '. + [{path: $r, file: $f, changed: (if $c == "" then null else $c end)}]') || die "could not list the reports"
  done <<EOF
$named
EOF
}

# The files the reports name most that exist in the project, one per line.
named_paths() {  # <repo> <report-file>...
  local repo=$1 path n=0
  shift
  while IFS= read -r path; do
    [ -f "$PROJECTS/$repo/$path" ] || continue
    printf '%s\n' "$path"
    n=$((n + 1))
    [ "$n" -lt "$PATHS" ] || break
  done < <(perl -e '
    use strict;
    use warnings;
    my $repo = shift;
    my (%count, %first, $n);
    for my $file (@ARGV) {
      open my $in, "<", $file or next;
      while (my $line = <$in>) {
        while ($line =~ m{([A-Za-z0-9_./-]*[A-Za-z0-9_-]\.(?:sh|bash|py|js|mjs|cjs|jsx|ts|tsx|swift|rs|go|rb|java|kt|c|h|cc|cpp|hpp|m|jq|sql|css|html|md|json|toml|yaml|yml|txt))(?![A-Za-z0-9_-])}g) {
          my $path = $1;
          $path =~ s{^.*/projects/\Q$repo\E/}{};
          $path =~ s{^(?:\./)+}{};
          next if $path =~ m{^[/-]} || $path =~ m{(?:^|/)\.\.(?:/|$)};
          $first{$path} //= $n++;
          $count{$path}++;
        }
      }
    }
    print "$_\n" for sort { $count{$b} <=> $count{$a} || $first{$a} <=> $first{$b} } keys %count;
  ' "$repo" "$@")
}

# Sets COMMITS_JSON and COMMITS_NOTE (why none could be read, or empty).
read_commits() {  # <repo> <since> (uses REPORT_FILES)
  local repo=$1 since=$2 dir out rc=0 path
  local -a paths=()
  COMMITS_JSON='[]'
  COMMITS_NOTE=''
  [ "${#REPORT_FILES[@]}" -gt 0 ] || return 0
  case "$repo" in ''|.*|*[!A-Za-z0-9._-]*) return 0 ;; esac
  dir="$PROJECTS/$repo"
  if [ ! -e "$dir/.git" ]; then
    COMMITS_NOTE="projects/$repo is not cloned here"
    return 0
  fi
  [ -n "$since" ] || { COMMITS_NOTE="no date on record to read them from"; return 0; }
  while IFS= read -r path; do
    paths+=("$path")
  done < <(named_paths "$repo" "${REPORT_FILES[@]}")
  [ "${#paths[@]}" -gt 0 ] || return 0
  out=$(fm_run_timed "$GIT_BOUND" env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
    GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1 \
    git --literal-pathspecs -C "$dir" log --no-show-signature --since="$since" -n "$COMMITS" \
    --date=short --format='%h%x09%cd%x09%s' -- "${paths[@]}" </dev/null 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    COMMITS_NOTE="git did not answer for projects/$repo"
    return 0
  fi
  COMMITS_JSON=$(printf '%s' "$out" | jq -R -s -c \
    '[split("\n")[] | select(. != "") | split("\t") | {hash: .[0], date: .[1], subject: (.[2:] | join(" "))}]') \
    || die "could not read the commits of projects/$repo"
}

# What the newest answer on an answered call says, with the gate as
# fm-captain-ask.sh reads it now.
read_answer() {  # <id> <held-stamp> <needs>
  local found record gate_task view gate
  ANSWER=null
  case "$3" in answered-later|answered-still-open|answer-waiting) ;; *) return 0 ;; esac
  # A record of the wrong shape leaves this one answer unread; `next` says so.
  found=$(jq -n -c --arg mode answer --slurpfile views <(printf '%s' "$VIEWS") \
    --arg id "$1" --arg held "$2" --arg needs "$3" -f "$JQ_PROG" 2>/dev/null) || return 0
  [ "$found" != null ] || return 0
  record=$(printf '%s' "$found" | jq -r '.record')
  gate_task=$(printf '%s' "$found" | jq -r '.gate')
  view=$(printf '%s' "$found" | jq -c '.view')
  gate=$(printf '%s' "$view" | jq -c --arg mode gate --arg task "$gate_task" --slurpfile rows <(printf '%s' "$ROWS") \
    --argjson choices_only false -f "$ASK_JQ" 2>/dev/null) || return 0
  ANSWER=$(printf '%s' "$view" | jq -c --slurpfile gate <(printf '%s' "$gate") --arg record "$record" \
    --arg task "$gate_task" --arg at "$(printf '%s' "$found" | jq -r '.at // ""')" '
    $gate[0] as $gate
    | {record: $record, gate: $task, form: ((.card | objects | .form | strings) // null), at: (if $at == "" then null else $at end),
     work: any($gate.tasks[]; .now == "release"), go: $gate.go, go_missed: $gate.go_missed,
     reworded: $gate.reworded,
     cards: [.cards[] | select(.gate != null and .gate.task == $task) | . as $c
       | {key, question, value, note, go_question: any($c.options[]?; .go == true),
          listed: any($c.options[]?; .value == $c.value)}]}' 2>/dev/null) || ANSWER=null
}

cmd_due() {
  local json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      *) usage ;;
    esac
    shift
  done
  read_due
  if [ "$json" = 1 ]; then
    printf '%s\n' "$DUE"
  else
    printf '%s' "$DUE" | jq -r '.line // empty'
  fi
}

cmd_settled() {
  local open total count i row id words text related built rows='[]'
  [ "$#" -eq 0 ] || usage
  read_rows
  open=$(printf '%s' "$ROWS" | jq -c --arg mode settled -f "$JQ_PROG") || die "could not find the answered rows"
  total=$(printf '%s' "$open" | jq 'length')
  if [ "$total" = 0 ]; then
    printf 'fm-call-cards: no answered row is still open\n' >&2
    return 0
  fi
  count=$total
  [ "$count" -le 6 ] || count=6
  read_closed_rows
  free_keys "$count"
  i=0
  while [ "$i" -lt "$count" ]; do
    row=$(printf '%s' "$open" | jq -c ".[$i]")
    id=$(printf '%s' "$row" | jq -r '.id')
    # The command that records an answer also reads it back.
    words=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" resolution "$id" 2>/dev/null </dev/null) || words=''
    text=$(printf '%s' "$row" | jq -r '[.title, .body] | map(. // "") | join("\n")')
    related=$(fm_calls_related "$ROWS_CLOSED" "$id" "$text") || die "could not match the closed rows of $id"
    built=$(jq -n -c --arg mode row --slurpfile row <(printf '%s' "$row") --slurpfile related <(printf '%s' "$related") \
      --slurpfile closed <(printf '%s' "$CLOSED_BY_ID") --rawfile words <(printf '%s' "$words") -f "$JQ_PROG") \
      || die "could not put $id together"
    rows=$(printf '%s\n%s' "$rows" "$built" | jq -s -c --arg key "${KEYS[$i]:-<KEY>}" '.[0] + [.[1] + {key: $key}]') \
      || die "could not put $id together"
    i=$((i + 1))
  done
  printf '%s' "$rows" | jq -r --arg mode steps --argjson total "$total" -f "$JQ_PROG"
}

cmd_next() {
  local json=0 limit='' today ordered count i call id needs origin repo stamp since
  local text body related nkeys=0 key earlier facts built calls='[]'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --limit) [ "$#" -ge 2 ] || usage; limit=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  case "$limit" in ''|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) die "--limit takes a number from 1 to 999" ;; esac
  read_due
  if [ -z "$limit" ]; then
    if [ "$(printf '%s' "$DUE" | jq -r '.batch')" = 0 ]; then
      printf '%s' "$DUE" | jq -r '"fm-call-cards: nothing to prepare: \(.need) calls have no card and \(.old_waiting) old cards wait for the captain"
        + (if .need > 0 then "; --limit N lists calls anyway" else "" end)' >&2
      [ "$json" = 0 ] || printf '[]\n'
      return 0
    fi
    limit=$(printf '%s' "$DUE" | jq -r '.batch - .settled_place')
  fi

  ordered=$(printf '%s' "$NEED" | jq -c --arg mode order --slurpfile rows <(printf '%s' "$ROWS") -f "$JQ_PROG" \
    | jq -c --argjson n "$limit" '.[0:$n]') || die "could not order the calls"
  count=$(printf '%s' "$ordered" | jq 'length')
  if [ "$count" -gt 0 ]; then
    read_closed_rows
    nkeys=$(printf '%s' "$ordered" | jq '[.[] | select(.needs == "no-card" or .needs == "date-passed" or .needs == "answered-still-open" or .needs == "answer-waiting")] | length')
    [ "$nkeys" -le 99 ] || nkeys=99
  fi
  free_keys "$nkeys"
  today=$(fm_ask_now)
  today=${today:0:10}

  nkeys=0
  i=0
  while [ "$i" -lt "$count" ]; do
    call=$(printf '%s' "$ordered" | jq -c ".[$i]")
    i=$((i + 1))
    id=$(printf '%s' "$call" | jq -r '.id')
    needs=$(printf '%s' "$call" | jq -r '.needs')
    origin=$(printf '%s' "$call" | jq -r '.origin // ""')
    repo=$(printf '%s' "$call" | jq -r '.repo // ""')
    stamp=$(printf '%s' "$call" | jq -r '.hold_set // "" | split("#")[0] // ""')
    since=$(printf '%s' "$call" | jq -r '(.hold_set // .created // "") | if . == "" or contains("T") then . else . + "T00:00:00Z" end')
    text=$(show_full "$id") || die "could not read $id"
    body=$(printf '%s' "$text" | jq -r --slurpfile call <(printf '%s' "$call") \
      '[.title // $call[0].title, $call[0].reason, .body // $call[0].body] | map(. // "") | join("\n")')
    related=$(fm_calls_related "$ROWS_CLOSED" "$id" "$body") || die "could not match the closed rows of $id"
    read_reports "$(printf '%s' "$call" | jq -r '.reports[]?')" "$id" "$origin"
    read_commits "$repo" "$since"
    read_answer "$id" "$stamp" "$needs"
    key='<KEY>'
    case "$needs" in
      no-card|date-passed|answered-still-open|answer-waiting)
        [ -z "${KEYS[$nkeys]:-}" ] || key=${KEYS[$nkeys]}
        nkeys=$((nkeys + 1))
        ;;
    esac
    earlier=$("$ASK" before "$id" 2>/dev/null) || earlier="could not be read: bin/fm-captain-ask.sh before $id"
    # Everything that can grow long is read from a descriptor, never an argument.
    facts=$(jq -n -c --slurpfile text <(printf '%s' "$text") --slurpfile related <(printf '%s' "$related") \
      --slurpfile closed <(printf '%s' "$CLOSED_BY_ID") --slurpfile reports <(printf '%s' "$REPORTS") \
      --slurpfile commits <(printf '%s' "$COMMITS_JSON") --arg note "$COMMITS_NOTE" \
      --slurpfile answer <(printf '%s' "$ANSWER") --arg key "$key" --rawfile earlier <(printf '%s' "$earlier") '
      {title: $text[0].title, body: $text[0].body, related: $related[0], closed: $closed[0], reports: $reports[0],
       commits: $commits[0], commits_note: (if $note == "" then null else $note end), answer: $answer[0],
       key: $key, earlier: (if $earlier == "" then null else $earlier end)}') || die "could not put $id together"
    built=$(jq -n -c --arg mode call --slurpfile call <(printf '%s' "$call") --slurpfile rows <(printf '%s' "$ROWS") \
      --slurpfile facts <(printf '%s' "$facts") --arg today "$today" -f "$JQ_PROG") \
      || die "could not put $id together"
    calls=$(printf '%s\n%s' "$calls" "$built" | jq -s -c '.[0] + [.[1]]') || die "could not put $id together"
  done

  if [ "$json" = 1 ]; then
    printf '%s\n' "$calls"
  else
    printf '%s' "$calls" | jq -r --arg mode text --argjson due "$DUE" -f "$JQ_PROG"
    # A batch keeps a place for a call that has no card, so none listed means none.
    [ "$count" -ne 0 ] || printf 'fm-call-cards: no call needs a card\n' >&2
  fi
}

case "${1:-}" in
  -h|--help) print_header; exit 0 ;;
esac
CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in due|next|settled) ;; *) usage ;; esac
command -v jq >/dev/null 2>&1 || die "jq is required"
[ -z "${FM_TASK_ID:-}" ] || die "$CMD is the leader's command; a worker reports to firstmate instead"
"cmd_$CMD" "$@"
