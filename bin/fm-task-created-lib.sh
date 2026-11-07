#!/usr/bin/env bash
# fm-task-created-lib.sh - the one definition of a backlog task's creation time.
#
# Sourced, never executed. A task created through bin/fm-tasks-axi.sh `add` (or
# its `create` alias) or through bin/fm-captain-hold.sh `hold` when that
# command creates the missing row carries a first body line
#   Created: <YYYY-MM-DDTHH:MM:SSZ>
# in UTC. The markdown backlog row records only a date (`(since YYYY-MM-DD)`),
# so this line is what lets a reader place a task in time. A task created
# before this line existed, or by a bare `tasks-axi add`, carries none, and
# fm_task_created_from_body then reports unknown; nothing backfills or infers
# one. On a Beads backend the line is a harmless extra body line beside the
# adapter's own native creation time.
#
# `Captain hold set:` stays the first body line of a held task:
# bin/fm-captain-hold.sh prepends its stamp ahead of everything else, so the
# creation line simply sits below it.
#
# Functions:
#   fm_task_created_now                     prints the UTC creation stamp
#   fm_task_created_body <stamp> [<body>]   prints the body with the line first
#   fm_task_created_from_body <body>        prints the stamp; 1 when absent
#   fm_task_created_inject_add_args         rewrites the global ARGS array of an
#                                           `add` call so its body carries the line
#
# FM_TASK_CREATED_NOW (a UTC YYYY-MM-DDTHH:MM:SSZ stamp) pins the clock for tests.

fm_task_created_stamp_ok() {  # <stamp>
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;;
  esac
  return 1
}

fm_task_created_now() {
  local now=${FM_TASK_CREATED_NOW:-}
  [ -n "$now" ] || now=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
  fm_task_created_stamp_ok "$now" || return 1
  printf '%s' "$now"
}

fm_task_created_body() {  # <stamp> [<body>]
  if [ -n "${2:-}" ]; then
    printf 'Created: %s\n\n%s' "$1" "$2"
  else
    printf 'Created: %s' "$1"
  fi
}

fm_task_created_from_body() {  # <decoded-task-body> -> stamp
  local stamp
  stamp=$(printf '%s\n' "$1" \
    | sed -n 's/^Created: \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\)$/\1/p' \
    | head -1)
  [ -n "$stamp" ] || return 1
  printf '%s' "$stamp"
}

# Rewrites the global ARGS array (an `add` or `create` argument list, command
# first) so the caller's --body or --body-file text, or none, goes out as one
# --body argument led by the creation line. A help request, an unreadable body
# file, or a clock that cannot be read leaves ARGS exactly as given.
fm_task_created_inject_add_args() {
  local out=() arg pending='' body='' now path
  now=$(fm_task_created_now) || return 0
  for arg in ${ARGS[@]+"${ARGS[@]}"}; do
    case "$pending" in
      btext) body=$arg; pending=; continue ;;
      bfile)
        path=$arg
        if [ "$path" = - ]; then body=$(cat) || return 0
        else body=$(cat -- "$path" 2>/dev/null) || return 0
        fi
        pending=
        continue
        ;;
    esac
    case "$arg" in
      -h|--help) return 0 ;;
      --body) pending=btext ;;
      --body-file) pending=bfile ;;
      --body=*) body=${arg#--body=} ;;
      --body-file=*)
        path=${arg#--body-file=}
        body=$(cat -- "$path" 2>/dev/null) || return 0
        ;;
      *) out+=("$arg") ;;
    esac
  done
  [ -z "$pending" ] || return 0
  out+=(--body "$(fm_task_created_body "$now" "$body")")
  ARGS=("${out[@]}")
}
