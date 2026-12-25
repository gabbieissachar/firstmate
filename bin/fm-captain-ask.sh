#!/usr/bin/env bash
# fm-captain-ask.sh - typed records for keyed asks to the captain.
#
# A leader writes one record before it sends keyed cards, and records the
# captain's keyed reply when it arrives, so a reader can link the ask to its
# answer by content instead of guessing from prose. The record is additive: the
# leader still writes the prose cards, and a record never replaces them.
# .agents/skills/captain-asks/SKILL.md is the leader-facing rule and
# docs/captain-asks.md the maintainer overview; this header owns the grammar,
# the schema and the lifecycle.
#
# Usage:
#   fm-captain-ask.sh open --title <text> [--kind decision|approval|question]
#       [--gate KEY=task-id[:release]]... [--revises ask-id#KEY]... [--expires <N>d]
#       [--origin-task <id>] [--origin-report <path>]            (cards on stdin)
#   fm-captain-ask.sh answered [<ask-id>]                  (the captain's reply on stdin)
#   fm-captain-ask.sh withdraw <ask-id> --reason <text>
#   fm-captain-ask.sh show <ask-id> [--json] [--markdown]
#   fm-captain-ask.sh list [--open] [--all-homes] [--json] [--resolve]
#   fm-captain-ask.sh check <ask-id> [--printed-sha <sha>]
#
# CARDS, one per stdin line:  KEY | question | choice* | choice -- note
#   KEY is one capital letter and one or two digits (Z1, A12). A trailing `*` on a
#   choice marks the recommended one; ` -- note` adds a note. A card needs at least
#   KEY and a question, and a question with no choices is free text. Choice values
#   may not contain `;` or `|`, so `Z1=<value>` stays unambiguous. Limits: 12
#   cards, 8 choices per card, 400 characters per question, 60 per choice value,
#   200 per note, 16 KB per record; control characters become spaces. Blank lines
#   and lines starting with `#` are skipped.
#
# RECORDS live in the writing home's state/ask-records/ (directory 0700, files
# 0600, never deleted by this command). Two files per ask:
#   <id>.json    immutable after `open`; schema `fm-ask.v1`; the sha covers it.
#   <id>.events  append-only JSONL under a per-record lock: opened, card_answered,
#                gate_closed, gate_later, withdrawn.
# <id> is ask-<UTC yyyymmddThhmmssZ>-<4 hex>. The record holds schema, id,
# created_at, home {path, label, role main|leader}, writer {session_id, harness,
# pane, task_id, role leader|worker, captain_driven}, title, kind, cards [{key,
# question, options [{value, note, recommended}], recommended, gate {task, mode
# done|release, identity}}], revises [{id, key}], expires_at and optional origin
# {task, report}. The origin report is each card's report link. Unknown fields
# are ignored by readers; a record with another schema is counted as unsupported.
# A breaking change is `fm-ask.v2` with its own `v2` token.
#
# open refuses, with a reason, when: the caller is a worker whose task is not
# marked captain-driven (bin/fm-driver.sh; a worker's cards go through firstmate,
# which writes the record when it relays them); a key repeats or is still open or
# awaiting its gate in another record of this home and `--revises` does not name
# it; a --gate names a key that has no card, or a task that is not an open
# captain call (`fm-captain-hold.sh open <task> --identity`, so hold the task
# first); or a limit is exceeded. Cards without --gate are allowed: they have
# provenance and linkage but no backlog cross-check, and expire after 14 days
# unless --expires says otherwise.
#
# CARDINALITY. One held task per real gate; the record owns the cards. Several
# cards may gate one task. `answered` records each card's answer and calls the
# existing `fm-captain-hold.sh answer` for a gate only when every card gated on
# it has an answer and none of them is `later`. fm-captain-hold.sh and its keyed
# intake are unchanged; the map from card to gate is declared by the leader at
# `open`, so `answered` executes data the leader wrote and never infers keys.
# A `:release` gate frees held work (`answer --release`, attended-only) instead
# of closing it. A gate whose task is no longer the open captain call the cards
# were asked against (closed elsewhere, or released and re-held) is not closed.
# The decision text handed to `answer` holds the answered cards
# and every reply the record received, verbatim, and is kept beside the record
# as <id>.close-<task>.txt.
#
# Only the home's supervisor records a reply: `answered` is refused for a task
# worker, captain-driven or not, and for the attended supervision branch, before
# anything is written (bin/fm-answer-authority-lib.sh owns the rule).
#
# ANSWERED reads the reply with the reader's grammar (`\b(KEY)\s*=\s*([^;\n]*)`)
# and finds the open cards in this home that carry those keys, so no id is
# remembered; give <ask-id> to restrict it. A key that matches no open card makes
# the exit status nonzero, and a key that matches cards in two records is refused
# before anything is written. An answer to an already-answered card is accepted
# while its gate is still open (both events are kept, the later wins). `Z3=later`
# records the card and leaves the gate held: re-hold with
# `bin/fm-captain-hold.sh hold <task> --reason <reason> --until <date>`.
#
# STATE is derived at read time from the record, its events, newer records and,
# with `list --resolve`, the backlog; it is never stored. Per card, first match
# wins: superseded (a record of this home revises it), withdrawn, answered, stale
# (the gate task is open again with a different lifecycle identity), closed-
# elsewhere (the gate task is no longer an open captain call and nothing was
# recorded), expired, open. Record states: open, partial, then terminal answered,
# superseded, withdrawn, stale, closed-elsewhere, expired. Only the leader's
# `answered`, `withdraw` and `open --revises` write; the rest are read-time facts.
#
# IN-BAND LINES. `open` and `answered` end with one self-describing last line, so
# a reader links a record to its exchange by the id and sha in the tool result:
#   ASK_RECORD v1 <id> cards=Z1,Z2 gates=2 sha=<12 hex> home=<label>
#   ASK_ANSWERED v1 <id> state=partial answered=Z1 open=Z2 closed=<tasks|-> sha=<12 hex>
# `answered` prints one ASK_ANSWERED line per record it touched. Run both bare:
# a filter that drops the last line hides the link. `open` also asks the leader
# to end its prose reply with `ask: <id>`.
#
# check recomputes the file's sha-256 prefix and compares it with --printed-sha, or
# with the sha the `opened` event holds: `-> OK` (exit 0), `-> MODIFIED` or
# `-> UNVERIFIED` (exit 1). list reads this home's records; --all-homes adds every
# local secondmate home its registry names, and --resolve consults each home's
# backlog (one `fm-captain-hold.sh open --identity` per open gate task) so stale and
# closed-elsewhere cards show; without it those two states cannot appear.
#
# A forged record can at worst show a misleading sheet. Nothing in a record names
# where an answer goes, so it cannot redirect an answer or close a task: closing
# goes only through the guarded `answer` path of the home that owns the task.
#
# Test seam: FM_CAPTAIN_ASK_NOW pins the UTC time (YYYY-MM-DDTHH:MM:SSZ).
# Exit codes: 0 done; 1 refused or failed (including an unmatched key or a gate
# that did not close); 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
FM_ASK_SCRIPT_DIR=$SCRIPT_DIR

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-driver-lib.sh
. "$SCRIPT_DIR/fm-driver-lib.sh"
# shellcheck source=bin/fm-leader-label-lib.sh
. "$SCRIPT_DIR/fm-leader-label-lib.sh"
# shellcheck source=bin/fm-captain-ask-lib.sh
. "$SCRIPT_DIR/fm-captain-ask-lib.sh"
# This script runs without errexit, so a missing authority rule must stop it here.
# shellcheck source=bin/fm-answer-authority-lib.sh
. "$SCRIPT_DIR/fm-answer-authority-lib.sh" || exit 1

print_header() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

usage() {
  print_header >&2
  exit 2
}

die() {
  printf 'fm-captain-ask: %s\n' "$*" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || die "jq is required"

case "${1:-}" in
  -h|--help) print_header; exit 0 ;;
esac
CMD=${1:-}
[ -n "$CMD" ] || usage
shift

# The home the records belong to. A worker the captain works with directly runs
# with a cleared environment, so its dispatching home is read from the steering
# inbox path it was given (<home>/state/<id>.inbox); everything else is the
# caller's own home.
FM_ASK_HOME=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || die "cannot resolve the home $FM_HOME"
ASK_STATE=$STATE
ASK_HOME=$FM_ASK_HOME
ASK_WORKER=0
if [ -n "${FM_TASK_ID:-}" ]; then
  ASK_WORKER=1
  case "${FM_TASK_INBOX:-}" in
    */state/*.inbox)
      worker_state=$(CDPATH='' cd -- "$(dirname "${FM_TASK_INBOX%/}")" 2>/dev/null && pwd -P) \
        || die "cannot resolve the state directory of $FM_TASK_INBOX"
      ASK_STATE=$worker_state
      ASK_HOME=$(dirname "$worker_state")
      ;;
  esac
fi
ASK_DIR=$(fm_ask_dir "$ASK_STATE")
HOLD="$SCRIPT_DIR/fm-captain-hold.sh"

# Run fm-captain-hold.sh against the home the records belong to.
hold_in_home() {  # <hold args...>
  if [ "$ASK_HOME" = "$FM_ASK_HOME" ]; then
    "$HOLD" "$@"
  else
    env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$ASK_HOME" "$HOLD" "$@"
  fi
}

require_id() {  # <id>
  fm_ask_id_valid "${1-}" || die "not a typed-ask id: ${1:-}"
}

record_file() { printf '%s/%s.json' "$ASK_DIR" "$1"; }

# One derived record of this home, as JSON, or nothing when it does not exist.
derived_record() {  # <id> [<gates-json>]
  fm_ask_derive "$ASK_STATE" "${2:-}" | jq -c --arg id "$1" '.[] | select(.id == $id)'
}

one_line() {  # <label> <value> <max>
  local label=$1 value=$2 max=$3
  case "$value" in *$'\n'*|*$'\r'*) die "$label must be one line" ;; esac
  [ -n "$value" ] || die "$label must not be empty"
  [ "${#value}" -le "$max" ] || die "$label is longer than $max characters"
}

home_label() {
  local marker_id label
  if [ -f "$ASK_HOME/.fm-secondmate-home" ]; then
    marker_id=$(sed -n '1p' "$ASK_HOME/.fm-secondmate-home")
    label=$(fm_leader_label_fallback "$marker_id")
    printf '%s' "${label:-$marker_id}"
  else
    printf '%s' "$FM_LEADER_PRIMARY_LABEL"
  fi
}

# --- open --------------------------------------------------------------------
cmd_open() {
  local title='' kind=decision expires='' origin_task='' origin_report=''
  local gate_specs='' revise_specs='' spec key task mode
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) [ "$#" -ge 2 ] || usage; title=$2; shift ;;
      --kind) [ "$#" -ge 2 ] || usage; kind=$2; shift ;;
      --gate) [ "$#" -ge 2 ] || usage; gate_specs="$gate_specs$2"$'\n'; shift ;;
      --revises) [ "$#" -ge 2 ] || usage; revise_specs="$revise_specs$2"$'\n'; shift ;;
      --expires) [ "$#" -ge 2 ] || usage; expires=$2; shift ;;
      --origin-task) [ "$#" -ge 2 ] || usage; origin_task=$2; shift ;;
      --origin-report) [ "$#" -ge 2 ] || usage; origin_report=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  [ -n "$title" ] || usage
  one_line title "$title" 120
  case "$kind" in decision|approval|question) ;; *) die "--kind must be decision, approval or question" ;; esac
  [ -z "$origin_task" ] || one_line --origin-task "$origin_task" 128
  [ -z "$origin_report" ] || one_line --origin-report "$origin_report" 300

  # 1. Caller role.
  local role=leader captain_driven=false
  if [ "$ASK_WORKER" = 1 ]; then
    role=worker
    if fm_driver_marked "$ASK_STATE" "$FM_TASK_ID"; then
      captain_driven=true
    else
      die "a worker may open a record only while the captain works with it directly in its window (bin/fm-driver.sh); send the cards in your report and firstmate writes the record when it relays them"
    fi
  fi

  # 2. Cards, keys and gates.
  local cards parsed err
  parsed=$(jq -R -s -c --arg mode cards -f "$SCRIPT_DIR/fm-captain-ask.jq") || die "could not read the cards"
  err=$(printf '%s' "$parsed" | jq -r '.error // empty')
  [ -z "$err" ] || die "$err"
  cards=$(printf '%s' "$parsed" | jq -c '.cards')

  local gates='{}' tasks_seen=' ' identity rc
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    case "$spec" in
      [A-Z][0-9]=*|[A-Z][0-9][0-9]=*) ;;
      *) die "--gate must be KEY=task-id[:release]: $spec" ;;
    esac
    key=${spec%%=*}
    task=${spec#*=}
    mode='done'
    case "$task" in
      *:release) mode=release; task=${task%:release} ;;
    esac
    case "$task" in ''|*[!A-Za-z0-9._-]*) die "--gate task id must be a slug: $spec" ;; esac
    printf '%s' "$cards" | jq -e --arg k "$key" 'any(.[]; .key == $k)' >/dev/null \
      || die "--gate names $key, which has no card"
    printf '%s' "$gates" | jq -e --arg k "$key" 'has($k)' >/dev/null && die "card $key has two --gate values"
    identity=$(hold_in_home open "$task" --identity 2>/dev/null) && rc=0 || rc=$?
    case "$rc" in
      0) ;;
      1) die "task $task is not an open captain call in this home; hold it first with bin/fm-captain-hold.sh hold $task --reason <reason>" ;;
      *) die "could not establish whether $task is an open captain call (fm-captain-hold.sh open exited $rc)" ;;
    esac
    gates=$(printf '%s' "$gates" | jq -c --arg k "$key" --arg t "$task" --arg m "$mode" --arg i "$identity" \
      '. + {($k): {task: $t, mode: $m, identity: $i}}')
    tasks_seen="$tasks_seen$task "
  done <<EOF
$gate_specs
EOF
  cards=$(printf '%s' "$cards" | jq -c --argjson g "$gates" 'map(. + {gate: ($g[.key] // null)})')

  # 3. Revisions and key collisions with the records already in this home.
  local existing revises='[]' rid rkey
  existing=$(fm_ask_derive "$ASK_STATE") || die "could not read the existing records"
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    case "$spec" in *'#'*) ;; *) die "--revises must be <ask-id>#KEY: $spec" ;; esac
    rid=${spec%%#*}
    rkey=${spec#*#}
    require_id "$rid"
    printf '%s' "$existing" | jq -e --arg i "$rid" --arg k "$rkey" \
      'any(.[]; .id == $i and any(.cards[]?; .key == $k))' >/dev/null \
      || die "--revises $spec names no card in this home"
    revises=$(printf '%s' "$revises" | jq -c --arg i "$rid" --arg k "$rkey" '. + [{id: $i, key: $k}]')
  done <<EOF
$revise_specs
EOF
  local clash
  clash=$(jq -n -r --argjson cards "$cards" --argjson existing "$existing" --argjson rev "$revises" '
    [$existing[] | .id as $id | .cards[]? | select(.matchable) | {id: $id, key: .key}] as $live
    | [$cards[].key as $k | $live[] | select(.key == $k)
       | select(. as $l | $rev | any(.id == $l.id and .key == $l.key) | not)
       | "\(.key) in \(.id)"] | unique | join(", ")')
  [ -z "$clash" ] || die "key already open in this home: $clash; use a fresh letter, or --revises <ask-id>#KEY to replace it, or withdraw it first"

  # 4. Expiry, assemble, size.
  local now expires_at=null epoch days
  now=$(fm_ask_now)
  if [ -n "$expires" ]; then
    case "$expires" in
      [0-9]d|[0-9][0-9]d|[0-9][0-9][0-9]d) ;;
      *) die "--expires must be <N>d, for example 14d: $expires" ;;
    esac
    days=${expires%d}
    [ "$days" -ge 1 ] || die "--expires must be at least 1d"
    epoch=$(fm_ask_iso_epoch "$now") || die "cannot read the current time"
    expires_at=$(jq -n -c --arg t "$(fm_ask_epoch_iso $((epoch + days * 86400)))" '$t')
  fi

  local label home_path home_role=main harness session pane writer home_json origin id record
  home_path=$ASK_HOME
  [ ! -f "$ASK_HOME/.fm-secondmate-home" ] || home_role=leader
  label=$(home_label)
  home_json=$(jq -n -c --arg p "$home_path" --arg l "$label" --arg r "$home_role" '{path: $p, label: $l, role: $r}')
  session=${FM_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}
  harness=${FM_HARNESS:-}
  [ -n "$harness" ] || { [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || harness=claude; }
  pane=${HERDR_PANE_ID:-}
  writer=$(jq -n -c --arg s "$session" --arg h "$harness" --arg p "$pane" --arg t "${FM_TASK_ID:-}" \
    --arg r "$role" --argjson d "$captain_driven" \
    '{session_id: $s, harness: $h, role: $r, captain_driven: $d}
     + (if $p == "" then {} else {pane: $p} end) + (if $t == "" then {} else {task_id: $t} end)')
  origin=$(jq -n -c --arg t "$origin_task" --arg r "$origin_report" \
    '(if $t == "" then {} else {task: $t} end) + (if $r == "" then {} else {report: $r} end)')

  local attempt=0 hex file created=0
  umask 077
  mkdir -p "$ASK_DIR" || die "cannot create $ASK_DIR"
  chmod 0700 "$ASK_DIR" 2>/dev/null || true
  while [ "$attempt" -lt 8 ]; do
    attempt=$((attempt + 1))
    hex=$(printf '%02x%02x' $((RANDOM % 256)) $((RANDOM % 256)))
    id="ask-$(printf '%s' "$now" | tr -d ':-')-$hex"
    record=$(jq -n -c --arg schema "$FM_ASK_SCHEMA" --arg id "$id" --arg at "$now" \
      --argjson home "$home_json" --argjson writer "$writer" --arg title "$title" --arg kind "$kind" \
      --argjson cards "$cards" --argjson revises "$revises" --argjson expires "$expires_at" \
      --argjson origin "$origin" \
      '{schema: $schema, id: $id, created_at: $at, home: $home, writer: $writer, title: $title,
        kind: $kind, cards: $cards, revises: $revises, expires_at: $expires}
       + (if ($origin | length) > 0 then {origin: $origin} else {} end)') || die "could not build the record"
    [ "$(printf '%s\n' "$record" | wc -c | tr -d ' ')" -le 16384 ] || die "the record is larger than 16 KB"
    file=$(record_file "$id")
    if ( set -o noclobber; printf '%s\n' "$record" > "$file" ) 2>/dev/null; then
      created=1
      break
    fi
  done
  [ "$created" = 1 ] || die "could not create a record in $ASK_DIR"

  local sha count gate_count keys
  sha=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256 (shasum or sha256sum is required)"
  fm_ask_event "$ASK_STATE" "$id" opened sha "$sha" \
    || die "recorded $id but could not append its opened event"
  count=$(printf '%s' "$cards" | jq 'length')
  gate_count=$(printf '%s' "$cards" | jq '[.[] | select(.gate != null)] | length')
  keys=$(printf '%s' "$cards" | jq -r 'map(.key) | join(",")')
  printf 'fm-captain-ask: recorded %s cards (%s gated). Put the id from the last line in your reply footer as %s.\n' \
    "$count" "$gate_count" "\`ask: $id\`"
  printf 'ASK_RECORD v1 %s cards=%s gates=%s sha=%s home=%s\n' "$id" "$keys" "$gate_count" "$sha" \
    "$(printf '%s' "$label" | tr -c 'A-Za-z0-9._-' '_')"
}

# A card closes its gate only against the lifecycle it was asked about: the task
# must still be an open captain call and carry the identity every card stored at
# `open`. A task released and re-held since, or closed elsewhere, is a different
# call, so an old reply must not close it.
gate_still_current() {  # <task> <gate-cards-json>
  local current rc=0
  current=$(hold_in_home open "$1" --identity 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 1
  printf '%s' "$2" | jq -e --arg cur "$current" 'all(.[]; .gate.identity == $cur)' >/dev/null
}

# --- answered ----------------------------------------------------------------
cmd_answered() {
  local only=''
  fm_answer_require_authority "fm-captain-ask.sh answered" || exit 1
  case "${1:-}" in
    '') ;;
    *) only=$1; require_id "$only"; shift ;;
  esac
  [ "$#" -eq 0 ] || usage
  local reply pairs derived matches
  reply=$(cat)
  [ -n "$reply" ] || die "the captain's reply is empty; pass it on stdin"
  [ "$(printf '%s' "$reply" | wc -c | tr -d ' ')" -le 5000 ] || die "the reply is longer than 5000 bytes; pass the keyed part only"
  pairs=$(printf '%s' "$reply" | jq -R -s -c --arg mode reply -f "$SCRIPT_DIR/fm-captain-ask.jq") || die "could not read the reply"
  [ "$(printf '%s' "$pairs" | jq '.pairs | length')" -gt 0 ] \
    || die "no keyed answers (KEY=value) found in the reply"
  derived=$(fm_ask_derive "$ASK_STATE") || die "could not read the records"
  matches=$(printf '%s' "$derived" | jq -c --argjson p "$pairs" --arg only "$only" '
    [.[] | select($only == "" or .id == $only)] as $recs
    | $p.pairs | map(. as $pair | $pair + {hits: [$recs[] | . as $r | $r.cards[]? | select(.key == $pair.key and .matchable) | $r.id]})')
  local ambiguous
  ambiguous=$(printf '%s' "$matches" | jq -r '[.[] | select(.hits | length > 1) | "\(.key) in \(.hits | join(" and "))"] | join(", ")')
  [ -z "$ambiguous" ] || die "key matches cards in two records ($ambiguous); name the record: fm-captain-ask.sh answered <ask-id>"

  local status=0 unmatched touched='' line key value id
  unmatched=$(printf '%s' "$matches" | jq -r '[.[] | select(.hits | length == 0) | .key] | join(" ")')
  for key in $unmatched; do
    printf 'fm-captain-ask: key %s matches no open card in this home\n' "$key" >&2
    status=1
  done
  while IFS=$'\037' read -r key value id; do
    [ -n "$key" ] || continue
    # The reply is kept verbatim, once per record per call, before its first card.
    case " $touched " in
      *" $id "*) ;;
      *)
        fm_ask_event "$ASK_STATE" "$id" replied text "$reply" || die "could not record the reply on $id"
        touched="$touched $id"
        ;;
    esac
    fm_ask_event "$ASK_STATE" "$id" card_answered key "$key" value "$value" || die "could not record $key on $id"
    printf 'card %s=%s\n' "$key" "$value"
  done <<EOF
$(printf '%s' "$matches" | jq -r '.[] | select(.hits | length == 1) | [.key, .value, .hits[0]] | join("\u001f")')
EOF

  local final_lines='' task gate_cards state_line answered_keys open_keys closed sha view
  for id in $touched; do
    view=$(derived_record "$id")
    [ -n "$view" ] || die "record $id disappeared"
    closed=''
    # Gates of the cards this reply touched, once each, in card order.
    for task in $(printf '%s' "$view" | jq -r --argjson m "$matches" --arg id "$id" '
        [.cards[] | select(.gate != null and (.key as $k | $m | any(.key == $k and (.hits | index($id) != null)))) | .gate.task]
        | unique | .[]'); do
      gate_cards=$(printf '%s' "$view" | jq -c --arg t "$task" '[.cards[] | select(.gate != null and .gate.task == $t)]')
      if printf '%s' "$gate_cards" | jq -e 'any(.[]; .state != "answered")' >/dev/null; then
        printf 'gate %s: waiting on %s\n' "$task" \
          "$(printf '%s' "$gate_cards" | jq -r '[.[] | select(.state != "answered") | .key] | join(",")')"
      elif printf '%s' "$gate_cards" | jq -e 'any(.[]; .value == "later")' >/dev/null; then
        fm_ask_event "$ASK_STATE" "$id" gate_later task "$task" || true
        printf 'gate %s: answered %s; re-hold with bin/fm-captain-hold.sh hold %s --reason <reason> --until <date>, not closed\n' "$task" "\`later\`" "$task"
      elif ! gate_still_current "$task" "$gate_cards"; then
        printf 'gate %s: not closed (it is no longer the open captain call these cards were asked against; the answer is recorded, so re-ask or answer the task directly with bin/fm-captain-hold.sh answer)\n' "$task" >&2
        status=1
      else
        local decision hold_args
        decision="$ASK_DIR/$id.close-$task.txt"
        hold_args=(answer "$task" --decision-file "$decision")
        if [ "$(printf '%s' "$gate_cards" | jq -r '.[0].gate.mode')" = release ]; then hold_args+=(--release); fi
        {
          printf 'Typed ask %s: %s\n' "$id" "$(printf '%s' "$view" | jq -r '.title')"
          printf '%s' "$gate_cards" | jq -r '.[] | "\(.key) (\(.question[0:120])) = \(.value)"'
          printf '%s' "$view" | jq -r '.replies | map("Captain reply (verbatim):\n" + .) | join("\n")'
        } > "$decision" || die "cannot write the decision text $decision"
        if hold_in_home "${hold_args[@]}" >/dev/null; then
          fm_ask_event "$ASK_STATE" "$id" gate_closed task "$task" \
            || die "closed $task but could not record it on $id"
          printf 'gate %s: closed\n' "$task"
          closed="${closed:+$closed,}$task"
        else
          printf 'gate %s: not closed (fm-captain-hold.sh answer refused); run answered again once that is fixed\n' "$task" >&2
          status=1
        fi
      fi
    done
    view=$(derived_record "$id")
    sha=$(fm_ask_sha12 "$(record_file "$id")" 2>/dev/null || printf '%s' -)
    answered_keys=$(printf '%s' "$view" | jq -r '.answered | if length == 0 then "-" else join(",") end')
    open_keys=$(printf '%s' "$view" | jq -r '.open | if length == 0 then "-" else join(",") end')
    state_line=$(printf '%s' "$view" | jq -r '.state')
    final_lines="${final_lines}ASK_ANSWERED v1 $id state=$state_line answered=$answered_keys open=$open_keys closed=${closed:--} sha=$sha"$'\n'
  done
  [ -z "$final_lines" ] || printf '%s' "$final_lines"
  exit "$status"
}

# --- withdraw ----------------------------------------------------------------
cmd_withdraw() {
  local id=${1:-} reason=''
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || usage; reason=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  one_line --reason "$reason" 300
  local view
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  [ "$(printf '%s' "$view" | jq -r '.state')" != withdrawn ] || die "$id is already withdrawn"
  fm_ask_event "$ASK_STATE" "$id" withdrawn reason "$reason" \
    || die "could not record the withdrawal"
  printf 'fm-captain-ask: withdrew %s\n' "$id"
}

# --- show --------------------------------------------------------------------
cmd_show() {
  local id=${1:-} fmt=text view
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) fmt=json ;;
      --markdown) fmt=markdown ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  view=$(derived_record "$id")
  [ -n "$view" ] || die "no record $id in this home"
  case "$fmt" in
    json) printf '%s\n' "$view" ;;
    markdown)
      printf '| Key | Decision | Choices | Recommended | Why |\n| --- | --- | --- | --- | --- |\n'
      printf '%s' "$view" | jq -r '
        .cards[] | "| \(.key) | \(.question) | \(.options | map("`" + .value + "`") | join(", ")) | \(if .recommended then "`" + .recommended + "`" else "" end) | \(([.options[] | select(.recommended) | .note] | .[0]) // "") |"'
      printf '\nReply with keyed answers: %s\n' "$(printf '%s' "$view" | jq -r '.cards | map(.key + "=...") | join("; ")')"
      ;;
    text)
      printf '%s' "$view" | jq -r '
        "ask \(.id)  state=\(.state)  \(.title)",
        "home \(.home.path)  written \(.created_at) by \(.writer.role)\(if .writer.session_id != "" then " session " + .writer.session_id else "" end)",
        (.cards[] | "card \(.key)  \(.state)  \(.question)",
          (if (.options | length) > 0 then "  choices: " + (.options | map(.value + (if .recommended then "*" else "" end)) | join(", ")) else empty end),
          (if .gate then "  gate: \(.gate.task) (\(.gate.mode))" + (if .gate_closed then " closed" else "" end) else empty end),
          (if .value != null then "  answer: \(.value)" else empty end))'
      ;;
  esac
}

# --- list --------------------------------------------------------------------
cmd_list() {
  local only_open=0 all=0 json=0 resolve=0 homes home state derived tasks gates out='[]'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --open) only_open=1 ;;
      --all-homes) all=1 ;;
      --json) json=1 ;;
      --resolve) resolve=1 ;;
      *) usage ;;
    esac
    shift
  done
  if [ "$all" = 1 ]; then
    homes=$(fm_ask_local_homes "$ASK_HOME" "$DATA")
  else
    homes=$ASK_HOME
  fi
  while IFS= read -r home; do
    [ -n "$home" ] || continue
    if [ "$home" = "$ASK_HOME" ]; then state=$ASK_STATE; else state="$home/state"; fi
    derived=$(fm_ask_derive "$state") || continue
    if [ "$resolve" = 1 ]; then
      tasks=$(fm_ask_gate_tasks "$derived")
      if [ -n "$tasks" ]; then
        # shellcheck disable=SC2086 # one task slug per word
        gates=$(fm_ask_resolve_gates "$home" $tasks)
        derived=$(fm_ask_derive "$state" "$gates") || continue
      fi
    fi
    out=$(printf '%s\n%s' "$out" "$(printf '%s' "$derived" | jq -c --arg h "$home" 'map(. + {listed_from: $h})')" | jq -s -c 'add')
  done <<EOF
$homes
EOF
  if [ "$only_open" = 1 ]; then
    out=$(printf '%s' "$out" | jq -c 'map(select(.state == "open" or .state == "partial"))')
  fi
  if [ "$json" = 1 ]; then
    printf '%s\n' "$out"
  else
    printf '%s' "$out" | jq -r '.[] | [.id, .state, (.open // [] | if length == 0 then "-" else join(",") end),
      (.home.label // .listed_from), (.title // "-")] | @tsv'
  fi
}

# --- check -------------------------------------------------------------------
cmd_check() {
  local id=${1:-} printed='' file actual verdict view
  [ -n "$id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --printed-sha) [ "$#" -ge 2 ] || usage; printed=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  require_id "$id"
  file=$(record_file "$id")
  [ -f "$file" ] || { printf 'fm-captain-ask: no record %s in this home\n' "$id" >&2; exit 2; }
  actual=$(fm_ask_sha12 "$file") || die "cannot compute the record's sha-256"
  if [ -z "$printed" ]; then
    view=$(derived_record "$id")
    printed=$(printf '%s' "$view" | jq -r '.opened_sha // empty')
  fi
  printed=${printed:0:12}
  if [ -z "$printed" ]; then
    printf 'check %s: file sha=%s printed sha=- -> UNVERIFIED\n' "$id" "$actual"
    exit 1
  fi
  if [ "$actual" = "$printed" ]; then verdict=OK; else verdict=MODIFIED; fi
  printf 'check %s: file sha=%s printed sha=%s -> %s\n' "$id" "$actual" "$printed" "$verdict"
  [ "$verdict" = OK ]
}

case "$CMD" in
  open) cmd_open "$@" ;;
  answered) cmd_answered "$@" ;;
  withdraw) cmd_withdraw "$@" ;;
  show) cmd_show "$@" ;;
  list) cmd_list "$@" ;;
  check) cmd_check "$@" ;;
  *) usage ;;
esac
