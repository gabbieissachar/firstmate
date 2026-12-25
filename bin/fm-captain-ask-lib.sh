#!/usr/bin/env bash
# shellcheck disable=SC2034 # FM_ASK_SCHEMA is read by the sourcing command.
# fm-captain-ask-lib.sh - storage and derived-state primitives for typed asks.
#
# Sourced by bin/fm-captain-ask.sh, which owns the contract, the record schema
# (`fm-ask.v1`), the lifecycle and every command. This file holds only what more
# than one command needs: where a home keeps its records, how they are read back
# with their derived state (bin/fm-captain-ask.jq owns the state rules), and how
# a gate task is resolved against the backlog through bin/fm-captain-hold.sh.
#
# Callers set FM_ASK_SCRIPT_DIR (this directory) and STATE before using it.
# Nothing here writes outside <state>/ask-records, and every read is by file
# name, never by time, so a record is found the way it was written.
#
# Functions:
#   fm_ask_now                              the current UTC time, or FM_CAPTAIN_ASK_NOW
#   fm_ask_epoch_iso <epoch>                an epoch as UTC ISO 8601
#   fm_ask_iso_epoch <iso>                  a UTC ISO 8601 time as an epoch
#   fm_ask_dir <state>                      <state>/ask-records
#   fm_ask_id_valid <id>                    the record id shape
#   fm_ask_sha12 <file>                     first 12 hex of the file's sha-256
#   fm_ask_derive <state> [<gates-json>]    every record of one home as a JSON array
#   fm_ask_gate_tasks <derived-json>        gate tasks of cards still open, one per line
#   fm_ask_hold_open <home> <task>          print the call's lifecycle identity; 0/1/2 as `open`
#   fm_ask_resolve_gates <home> <tasks...>  a gates object for fm_ask_derive
#   fm_ask_write_lock <state>               take the home's one write lock; 1 after 20 seconds
#   fm_ask_write_unlock <state>             release it
#   fm_ask_write_line <file> <line>         append one JSONL line; the caller holds the lock
#   fm_ask_append <file> <lock> <line>      append one JSONL line under <lock>
#   fm_ask_event <state> <id> <event> [<field> <value>]...   append one event line under the record's lock
#   fm_ask_event_line <state> <id> <line>   the same for a line made already
#   fm_ask_local_homes <home> <data>        this home, then each local registered secondmate home
#   fm_ask_chat_lines <events-file>         the chat and chat_sent lines of one events file
#   fm_ask_chat_append <state> <root> <message-json>
#                                           add one line to a talk and print its seq
#   fm_ask_chat_sent <state> <root> <line>  say once where a message was saved
#   fm_ask_settle_write <state> <root> <id> <n> <key> <value>
#                                           record words as an answer; {words, answer} on stdin

FM_ASK_SCHEMA=fm-ask.v1
FM_ASK_ID_PATTERN='^ask-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4}$'
# Each event line behind its file's name. awk ends every line it prints, so a
# file cut mid-write never joins the next.
# shellcheck disable=SC2016 # $0 is awk's.
FM_ASK_EVENT_LINES='FNR == 1 { n = split(FILENAME, part, "/"); name = part[n] } { print name "\t" $0 }'

fm_ask_now() {
  if [ -n "${FM_CAPTAIN_ASK_NOW:-}" ]; then
    printf '%s' "$FM_CAPTAIN_ASK_NOW"
  else
    date -u +%Y-%m-%dT%H:%M:%SZ
  fi
}

fm_ask_epoch_iso() {  # <epoch>
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

fm_ask_iso_epoch() {  # <iso>
  date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null || date -u -d "$1" +%s
}

fm_ask_dir() {  # <state>
  printf '%s/ask-records' "${1%/}"
}

fm_ask_id_valid() {  # <id>
  [[ "${1-}" =~ $FM_ASK_ID_PATTERN ]]
}

fm_ask_sha12() {  # <file>
  local sum
  if command -v shasum >/dev/null 2>&1; then
    sum=$(shasum -a 256 "$1" 2>/dev/null) || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    sum=$(sha256sum "$1" 2>/dev/null) || return 1
  else
    return 1
  fi
  printf '%s' "${sum:0:12}"
}

# Wrap every record and events file of one home as a JSONL stream, so a single
# unreadable file is reported as unreadable instead of failing the whole read.
# All records are read by one jq; only when that fails is each file read on its
# own, to name the broken one. An events file is read line by line, so a broken
# line loses itself alone.
fm_ask_load_stream() {  # <state>
  local dir file base out
  dir=$(fm_ask_dir "$1")
  [ -d "$dir" ] || return 0
  set -- "$dir"/ask-*.json
  if [ -e "${1-}" ]; then
    if out=$(jq -c '{file: (input_filename | split("/") | last), record: .}' "$@" 2>/dev/null); then
      [ -z "$out" ] || printf '%s\n' "$out"
    else
      for file in "$@"; do
        [ -f "$file" ] || continue
        base=${file##*/}
        jq -c --arg f "$base" '{file: $f, record: .}' "$file" 2>/dev/null \
          || printf '{"file":"%s","unreadable":true}\n' "$base"
      done
    fi
  fi
  set -- "$dir"/ask-*.events
  [ -e "${1-}" ] || return 0
  # Through xargs, because a large store holds more names than one command takes;
  # file by file when that fails, so an unreadable one loses only itself.
  if ! out=$(printf '%s\0' "$@" | LC_ALL=C xargs -0 awk "$FM_ASK_EVENT_LINES" 2>/dev/null); then
    out=$(for file in "$@"; do LC_ALL=C awk "$FM_ASK_EVENT_LINES" "$file" 2>/dev/null; done)
  fi
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" \
    | jq -R -c 'index("\t") as $at | .[0:$at] as $f | (.[$at + 1:] | fromjson? // empty) | {file: $f, event: .}' \
    2>/dev/null || true
}

fm_ask_derive() {  # <state> [<gates-json>]
  local gates=${2:-}
  [ -n "$gates" ] || gates='{}'
  fm_ask_load_stream "$1" \
    | jq -n -c --arg mode derive --arg now "$(fm_ask_now)" --argjson gates "$gates" \
        -f "$FM_ASK_SCRIPT_DIR/fm-captain-ask.jq"
}

# Gate tasks of cards that are still open in an open or partial record: the only
# cards whose state can change when the backlog is consulted.
fm_ask_gate_tasks() {  # <derived-json>
  printf '%s' "$1" | jq -r '
    [.[] | select(.state == "open" or .state == "partial")
     | .cards[] | select(.state == "open" and .gate != null) | .gate.task] | unique | .[]'
}

# `fm-captain-hold.sh open <task> --identity` against <home>'s backlog: prints the
# lifecycle identity and returns 0 for an open captain call, 1 for anything else,
# 2 when it could not be established. The caller's own home keeps the caller's
# environment; another home is addressed by FM_HOME alone.
fm_ask_hold_open() {  # <home> <task>
  local home=$1 task=$2
  if [ "$home" = "${FM_ASK_HOME:-}" ]; then
    "$FM_ASK_SCRIPT_DIR/fm-captain-hold.sh" open "$task" --identity 2>/dev/null
  else
    env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" \
      "$FM_ASK_SCRIPT_DIR/fm-captain-hold.sh" open "$task" --identity 2>/dev/null
  fi
}

fm_ask_resolve_gates() {  # <home> <task>...
  local home=$1 task identity rc gates='{}'
  shift
  for task in "$@"; do
    [ -n "$task" ] || continue
    identity=$(fm_ask_hold_open "$home" "$task") && rc=0 || rc=$?
    case "$rc" in
      0) gates=$(printf '%s' "$gates" | jq -c --arg t "$task" --arg i "$identity" '. + {($t): {open: true, identity: $i}}') ;;
      1) gates=$(printf '%s' "$gates" | jq -c --arg t "$task" '. + {($t): {open: false, identity: ""}}') ;;
      *) gates=$(printf '%s' "$gates" | jq -c --arg t "$task" '. + {($t): {open: null, identity: ""}}') ;;
    esac
  done
  printf '%s' "$gates"
}

# The one write lock of a home's records, held by a command from its last check
# to its last write. It is taken once, by the command function of
# fm-captain-ask.sh after it has its options and stdin, never by a helper: a
# second take by the same process succeeds silently in the lock library, and its
# release would leave the outer command without one.
fm_ask_write_lock() {  # <state>
  fm_lock_acquire_wait_max "${1%/}/.ask-write.lock" 20
}

fm_ask_write_unlock() {  # <state>
  fm_lock_release "${1%/}/.ask-write.lock"
}

# A write cut by a crash leaves no line break, and a line glued to that half
# line would be lost with it, so one is added first.
fm_ask_write_line() {  # <file> <line>
  local file=$1
  { [ ! -s "$file" ] || [ -z "$(tail -c 1 "$file")" ] || printf '\n' >> "$file"; } \
    && printf '%s\n' "$2" >> "$file"
}

# Append one JSONL line under a lock, so two writers never tear a line.
fm_ask_append() {  # <file> <lock> <line>
  local file=$1 lock=$2 line=$3 rc=0
  fm_lock_acquire_wait "$lock" || return 1
  fm_ask_write_line "$file" "$line" || rc=1
  fm_lock_release "$lock"
  return "$rc"
}

# Append one event line: {at, event} plus the field/value pairs given. Events are
# append-only JSONL and the only mutable part of a record, so the append is
# serialized by a lock beside the home's other per-record locks and never
# rewrites what is already there.
fm_ask_event() {  # <state> <id> <event> [<field> <value>]...
  local state=${1%/} id=$2 event=$3 line
  shift 3
  line=$(jq -n -c --arg at "$(fm_ask_now)" --arg event "$event" \
    '$ARGS.positional as $p | {at: $at, event: $event}
     + ([range(0; ($p | length); 2) | {($p[.]): $p[. + 1]}] | add // {})' --args -- "$@") || return 1
  fm_ask_event_line "$state" "$id" "$line"
}

# Append one event line made already, for one that holds numbers or a message.
fm_ask_event_line() {  # <state> <id> <line-json>
  local state=${1%/}
  fm_ask_append "$state/ask-records/$2.events" "$state/.ask-record-$2.lock" "$3"
}

# This home first, then every local secondmate home its registry names. A remote
# home is not readable from here and is skipped.
fm_ask_local_homes() {  # <home> <data>
  local home=$1 data=$2 registry line
  printf '%s\n' "$home"
  registry="$data/secondmates.md"
  [ -f "$registry" ] || return 0
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$FM_ASK_SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] || continue
    [ -n "$SECONDMATE_REGISTRY_HOME" ] && [ -d "$SECONDMATE_REGISTRY_HOME" ] || continue
    [ "$SECONDMATE_REGISTRY_HOME" != "$home" ] || continue
    printf '%s\n' "$SECONDMATE_REGISTRY_HOME"
  done < "$registry"
}

# The talk's lines of one events file: `chat`, and `chat_sent`, which says where
# a message was saved. A broken line loses itself alone.
fm_ask_chat_lines() {  # <events-file>
  [ -f "$1" ] || return 0
  jq -R -c 'fromjson? // empty | select(type == "object" and (.event == "chat" or .event == "chat_sent"))' "$1"
}

# Add one line to the talk kept in <root>'s events file, under that record's
# lock, and print its seq. <message> is the line without event, at and seq. A
# line with the same `request`, or an answer to the same `re` with the same
# text, is there already: its seq is printed and nothing is written. Returns 3
# when another answer covers `re`, printing its time, and 4 when the talk takes
# no more of the captain's messages.
fm_ask_chat_append() {  # <state> <root> <message-json>
  local state=${1%/} root=$2 message=$3 file lock found line rc=0
  file="$state/ask-records/$root.events"
  lock="$state/.ask-record-$root.lock"
  fm_lock_acquire_wait "$lock" || return 1
  # The captain's words go by stdin: an argument can be read by other programs.
  found=$({ fm_ask_chat_lines "$file"; printf '%s\n' "$message" | jq -c '{incoming: .}'; } | jq -r -s '
    (map(.incoming // empty) | .[0]) as $m
    | map(select(.event == "chat"))
    | (([.[] | .seq | numbers] | max // 0) + 1) as $next
    | (if $m.request then ([.[] | select(.request == $m.request)] | first) else null end) as $same
    | (if $m.re then ([.[] | select(.who != "owner" and (.re // 0) >= $m.re)] | first) else null end) as $answer
    | if $same then "old \($same.seq)"
      elif $answer then (if $answer.text == $m.text then "old \($answer.seq)" else "taken \($answer.at)" end)
      elif $m.who == "owner" and length >= 56 then "full -"
      else "new \($next)" end') || found=''
  case "$found" in
    "old "*) printf '%s\n' "${found#old }" ;;
    "taken "*) printf '%s\n' "${found#taken }"; rc=3 ;;
    "full "*) rc=4 ;;
    "new "*)
      if line=$(printf '%s' "$message" | jq -c --arg at "$(fm_ask_now)" --argjson seq "${found#new }" \
          '{event: "chat", at: $at, seq: $seq} + .') && fm_ask_write_line "$file" "$line"; then
        printf '%s\n' "${found#new }"
      else
        rc=1
      fi
      ;;
    *) rc=1 ;;
  esac
  fm_lock_release "$lock"
  return "$rc"
}

# Say once where message <seq> of a talk was saved: under the talk's lock, and
# not again when a line with a woken reader is there.
fm_ask_chat_sent() {  # <state> <root> <line-json>
  local state=${1%/} root=$2 record=$3 file lock rc=0
  file="$state/ask-records/$root.events"
  lock="$state/.ask-record-$root.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if [ -z "$(fm_ask_chat_lines "$file" | jq -r --argjson m "$record" \
      'select(.event == "chat_sent" and .seq == $m.seq and (.woken != false or $m.woken == false)) | .seq')" ]; then
    fm_ask_write_line "$file" "$record" || rc=1
  fi
  fm_lock_release "$lock"
  return "$rc"
}

# The captain's words as the answer of one question: `replied`, then
# `card_answered` marked `by: words` with `re`, written to <id> under the talk's
# lock, so no message of the captain lands between the check and the write. The
# same `re`, key and value a second time write nothing. {words, answer} on
# stdin. Returns 3 and prints why when the words are no longer the newest.
fm_ask_settle_write() {  # <state> <root> <id> <n> <key> <value>
  local state=${1%/} root=$2 id=$3 n=$4 key=$5 value=$6 file lock input why='' line rc=0
  file="$state/ask-records/$id.events"
  lock="$state/.ask-record-$root.lock"
  input=$(cat)
  fm_lock_acquire_wait "$lock" || return 1
  if [ -z "$(jq -R -r --arg k "$key" --arg v "$value" --argjson n "$n" \
      'fromjson? | select(.event == "card_answered" and .key == $k and .value == $v and .by == "words" and .re == $n) | .at' \
      "$file" 2>/dev/null)" ]; then
    why=$({ fm_ask_chat_lines "$state/ask-records/$root.events"; printf '%s\n' "$input" | jq -c '{incoming: .}'; } \
      | jq -r -s --argjson n "$n" '
        (map(.incoming // empty) | .[0].answer) as $answer
        | map(select(.event == "chat"))
        | if any(.[]; .who == "owner" and .seq > $n) then "the captain wrote again after message \($n)"
          elif any(.[]; .seq > $n and .who == "code" and (.kind == "changed" or .kind == "taken-back"))
          then "the card changed after message \($n)"
          elif any(.[]; .who != "owner" and .who != "code" and (.re // 0) >= $n and .text != $answer)
          then "message \($n) was already answered"
          else "" end') || rc=1
    if [ "$rc" = 0 ] && [ -n "$why" ]; then
      printf '%s\n' "$why"
      rc=3
    fi
    if [ "$rc" = 0 ] && [ "$(jq -R -r 'fromjson? | select(.event == "replied") | .text | tojson' "$file" 2>/dev/null | tail -n 1)" \
        != "$(printf '%s' "$input" | jq -c '.words')" ]; then
      line=$(printf '%s' "$input" | jq -c --arg at "$(fm_ask_now)" '{at: $at, event: "replied", text: .words}') \
        && fm_ask_write_line "$file" "$line" || rc=1
    fi
    if [ "$rc" = 0 ]; then
      line=$(jq -n -c --arg at "$(fm_ask_now)" --arg k "$key" --arg v "$value" --argjson n "$n" \
        '{at: $at, event: "card_answered", key: $k, value: $v, note: "", by: "words", re: $n}') \
        && fm_ask_write_line "$file" "$line" || rc=1
    fi
  fi
  fm_lock_release "$lock"
  return "$rc"
}
