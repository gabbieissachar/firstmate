#!/usr/bin/env bash
# fm-message-state-lib.sh - where one message between agents stands, read from
# the files that carry it. ONE owner of the message states and of how each is
# worked out.
#
# The words, in the order a message moves through them:
#   saved      the record is in the receiver's inbox
#   delivered  the receiver's own loop or hook showed it to the agent
#   handled    the receiver moved it to handled/
#   answered   a reply is recorded
#
# One function for each of the three kinds of message. Each prints one word and
# returns 0, or prints nothing and returns 1 when the message is gone: its inbox
# went away with the receiver, or no such record was ever written. The first
# word below whose file evidence holds wins.
#
#   fm_message_state_note <state-dir> <note-id>            a leader's inbox note
#     answered   inbox/.replies/<id>
#     handled    inbox/handled/<id>.note
#     delivered  inbox/<id>.note, and either the sequence of its `inbox:<id>`
#                wake row is listed in <state-dir>/.main-presented-rows, or it
#                was announced (inbox/.announced/<id>) and no such row is queued
#                any more, so an earlier acknowledgement consumed it. Nobody
#                records a delivery, so this is good evidence rather than proof.
#                Never while <state-dir>/.afk exists: the away daemon drains the
#                queue itself, before anything reaches the agent.
#     saved      inbox/<id>.note otherwise
#
#   fm_message_state_task <state-dir> <task-id> <record-name>    a worker's record
#     handled    <task-id>.inbox/handled/<record-name>
#     delivered  <record-name> listed in <task-id>.inbox/.woken: the worker's
#                Stop hook showed it
#     saved      <task-id>.inbox/<record-name>
#     A worker answers through the sender's inbox, which this cannot see, so a
#     caller that holds the reply says `answered` itself.
#
#   fm_message_state_session <registry> <name> <record-name> <request-id>
#     answered   <name>.replies/<request-id>
#     handled    <name>.inbox/handled/<record-name>
#     delivered  <name>.inbox/.shown/<record-name>: its hook showed it
#     saved      <name>.inbox/<record-name>
#
# Read-only, and no lock is taken: a reading that is a second stale is harmless.
# A record can move to handled/ between two reads, so handled/ is looked at once
# more before a message is called gone.
#
# Sourced, never executed.

# True when <value> names one file inside its directory.
_fm_message_state_name() {  # <value>
  case "${1:-}" in ''|.|..|*/*) return 1 ;; esac
}

# True when the wake queue shows that <note-id> reached the agent.
_fm_message_state_note_shown() {  # <state-dir> <note-id>
  local state=$1 id=$2 queue="$1/.wake-queue" presented="$1/.main-presented-rows"
  local announced=0 rows='' seq
  # An away or quiet home's daemon runs the drain itself, before anything reaches
  # the agent, so neither record then shows that the agent saw the note.
  [ ! -e "$state/.afk" ] || return 1
  # Read the marker before the queue: it is written after the row is appended,
  # so a marker seen here means a missing row was removed, not yet to come.
  [ ! -f "$state/inbox/.announced/$id" ] || announced=1
  if [ -f "$queue" ]; then
    rows=$(awk -F '\t' -v key="inbox:$id" \
      'NF >= 5 && $2 ~ /^[0-9]+$/ && $3 == "check" && $4 == key { print $2 }' \
      "$queue" 2>/dev/null) || return 1
  fi
  if [ -z "$rows" ]; then
    [ "$announced" -eq 1 ]
    return
  fi
  [ -f "$presented" ] || return 1
  for seq in $rows; do
    grep -Fqx -- "$seq" "$presented" 2>/dev/null && return 0
  done
  return 1
}

fm_message_state_note() {  # <state-dir> <note-id>
  local inbox="$1/inbox" id=${2:-}
  _fm_message_state_name "$id" || return 1
  if [ -f "$inbox/.replies/$id" ]; then
    printf 'answered'
  elif [ -f "$inbox/handled/$id.note" ]; then
    printf 'handled'
  elif [ -f "$inbox/$id.note" ]; then
    if _fm_message_state_note_shown "$1" "$id"; then
      printf 'delivered'
    else
      printf 'saved'
    fi
  elif [ -f "$inbox/handled/$id.note" ]; then
    printf 'handled'
  else
    return 1
  fi
}

fm_message_state_task() {  # <state-dir> <task-id> <record-name>
  local inbox="$1/${2:-}.inbox" name=${3:-}
  _fm_message_state_name "${2:-}" && _fm_message_state_name "$name" || return 1
  if [ -f "$inbox/handled/$name" ]; then
    printf 'handled'
  elif [ -f "$inbox/$name" ]; then
    if grep -Fqx -- "$name" "$inbox/.woken" 2>/dev/null; then
      printf 'delivered'
    else
      printf 'saved'
    fi
  elif [ -f "$inbox/handled/$name" ]; then
    printf 'handled'
  else
    return 1
  fi
}

fm_message_state_session() {  # <registry> <name> <record-name> <request-id>
  local inbox="$1/${2:-}.inbox" replies="$1/${2:-}.replies" record=${3:-} request=${4:-}
  _fm_message_state_name "${2:-}" && _fm_message_state_name "$record" || return 1
  if _fm_message_state_name "$request" && [ -f "$replies/$request" ]; then
    printf 'answered'
  elif [ -f "$inbox/handled/$record" ]; then
    printf 'handled'
  elif [ -f "$inbox/$record" ]; then
    if [ -e "$inbox/.shown/$record" ]; then
      printf 'delivered'
    else
      printf 'saved'
    fi
  elif [ -f "$inbox/handled/$record" ]; then
    printf 'handled'
  else
    return 1
  fi
}
