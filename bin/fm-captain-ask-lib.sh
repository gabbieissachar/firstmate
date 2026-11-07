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
#   fm_ask_event <state> <id> <event> [<field> <value>]...   append one event line under the record's lock
#   fm_ask_local_homes <home> <data>        this home, then each local registered secondmate home

FM_ASK_SCHEMA=fm-ask.v1
FM_ASK_ID_PATTERN='^ask-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4}$'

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
fm_ask_load_stream() {  # <state>
  local dir file base
  dir=$(fm_ask_dir "$1")
  [ -d "$dir" ] || return 0
  for file in "$dir"/ask-*.json; do
    [ -f "$file" ] || continue
    base=${file##*/}
    jq -c --arg f "$base" '{file: $f, record: .}' "$file" 2>/dev/null \
      || printf '{"file":"%s","unreadable":true}\n' "$base"
  done
  for file in "$dir"/ask-*.events; do
    [ -f "$file" ] || continue
    base=${file##*/}
    jq -c --arg f "$base" '{file: $f, event: .}' "$file" 2>/dev/null || true
  done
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

# Append one event line: {at, event} plus the field/value pairs given. Events are
# append-only JSONL and the only mutable part of a record, so the append is
# serialized by a lock beside the home's other per-record locks and never
# rewrites what is already there.
fm_ask_event() {  # <state> <id> <event> [<field> <value>]...
  local state=${1%/} id=$2 event=$3 lock file line
  shift 3
  file="$state/ask-records/$id.events"
  line=$(jq -n -c --arg at "$(fm_ask_now)" --arg event "$event" \
    '$ARGS.positional as $p | {at: $at, event: $event}
     + ([range(0; ($p | length); 2) | {($p[.]): $p[. + 1]}] | add // {})' --args "$@") || return 1
  lock="$state/.ask-record-$id.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if printf '%s\n' "$line" >> "$file"; then
    fm_lock_release "$lock"
  else
    fm_lock_release "$lock"
    return 1
  fi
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
