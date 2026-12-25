#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh --help
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from one
# rewrite that keeps file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
#
# `add` (and its `create` alias) also records a UTC creation time: the new
# task's body leads with `Created: <YYYY-MM-DDTHH:MM:SSZ>`, ahead of any --body
# or --body-file text the caller passed, which tasks-axi receives as one --body
# argument. The markdown backlog row keeps only a date, so this line is what a
# reader uses to place a task in time; bin/fm-task-created-lib.sh owns the line
# and its reader (fm_task_created_from_body). Older tasks and tasks created by
# a bare tasks-axi carry no line and read as unknown. On a Beads backend the
# line is a harmless extra body line beside the adapter's own creation time.
#
# `add` takes two flags of its own, neither of which reaches tasks-axi:
#   --outcome <slug>    the row belongs to this outcome (bin/fm-outcome.sh). The
#                       outcome must exist, which is checked before the row is
#                       written; the row is assigned to it after. A row that was
#                       written but could not be assigned stays, and the exit is
#                       1. Refused with --mint.
#   --settles <call-id> the work settles this captain call. It must be a row held
#                       for the captain; the body gets the line
#                       `Settles call: <call-id>` below the creation line, which
#                       `fm-outcome.sh landed` reads.
# tasks-axi answers an `add` of an id the backlog already has with success and
# writes nothing, so with either flag such an `add` is refused.
# With config/task-rules in the home, `add`, and `update` with --title, print one
# warning on stderr for a title over 64 characters, and `add` with no --outcome,
# in a home that has outcomes, prints one naming them. Neither refuses. Rows that
# scripts file with --mint get no warning: their callers read stderr.
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Refusals (exit 2, nothing run):
#   - tasks-axi missing from PATH;
#   - `add` with an --outcome that does not exist or is given with --mint, a
#     --settles that is not a captain call, either flag without a value, or
#     either flag for an id the backlog already has;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-task-created-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-task-created-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
path_value_next=0
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  case "$arg" in
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

warn() {
  printf 'fm-tasks-axi: warning: %s\n' "$*" >&2
}

# Warn about a title over 64 characters. jq counts characters in any locale.
warn_long_title() {  # <title>
  local length
  length=$(jq -rn --arg title "$1" '$title | length' 2>/dev/null) || return 0
  [ "$length" -le 64 ] || warn "the title is $length characters; keep a title to 64 or fewer"
}

# `add`: take --outcome and --settles out of ARGS, and note the row's id and title.
ADD_OUTCOME=''
ADD_SETTLES=''
ADD_ID=''
read_add_args() {
  local kept=() words=() arg value_of='' mint=0 help=0 index=0 title='' has_title=0 rc=0
  for arg in "${ARGS[@]}"; do
    index=$((index + 1))
    case "$value_of" in
      outcome) [ -n "$arg" ] || fail "--outcome needs a slug"; ADD_OUTCOME=$arg; value_of=''; continue ;;
      settles) [ -n "$arg" ] || fail "--settles needs a task id"; ADD_SETTLES=$arg; value_of=''; continue ;;
      title) title=$arg; has_title=1; kept+=("$arg"); value_of=''; continue ;;
      other) kept+=("$arg"); value_of=''; continue ;;
    esac
    case "$arg" in
      --outcome) value_of=outcome; continue ;;
      --settles) value_of=settles; continue ;;
      --outcome=*) ADD_OUTCOME=${arg#*=}; [ -n "$ADD_OUTCOME" ] || fail "--outcome needs a slug"; continue ;;
      --settles=*) ADD_SETTLES=${arg#*=}; [ -n "$ADD_SETTLES" ] || fail "--settles needs a task id"; continue ;;
      --kind|--repo|--body|--body-file|--blocked-by|--pr|--report|--priority|--prefix|--backend) value_of=other ;;
      # tasks-axi also takes the title as a flag, with the id as the only word.
      --title) value_of=title ;;
      --title=*) title=${arg#*=}; has_title=1 ;;
      --mint) mint=1 ;;
      -h|--help) help=1 ;;
      -*) ;;
      *) [ "$index" = 1 ] || words+=("$arg") ;;
    esac
    kept+=("$arg")
  done
  case "$value_of" in
    outcome) fail "--outcome needs a slug" ;;
    settles) fail "--settles needs a task id" ;;
  esac
  ARGS=("${kept[@]}")
  if [ "$help" = 1 ]; then
    ADD_OUTCOME=''
    ADD_SETTLES=''
    return 0
  fi
  [ -z "$ADD_OUTCOME" ] || [ "$mint" = 0 ] || fail "--outcome cannot be used with --mint; assign the row after it has its id"
  if [ -n "$ADD_SETTLES" ]; then
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ADD_SETTLES" >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      1) fail "--settles $ADD_SETTLES: that is not a row held for the captain" ;;
      *) fail "--settles $ADD_SETTLES: cannot tell whether that row is held for the captain" ;;
    esac
  fi
  [ "$mint" = 0 ] || return 0
  ADD_ID=${words[0]-}
  [ "$has_title" = 1 ] || title=${words[1]-}
  local slugs=''
  if [ -n "$ADD_OUTCOME" ]; then
    slugs=$("$SCRIPT_DIR/fm-outcome.sh" slugs) || fail "--outcome $ADD_OUTCOME: the outcomes cannot be read"
    printf '%s\n' "$slugs" | grep -Fxq -- "$ADD_OUTCOME" \
      || fail "--outcome $ADD_OUTCOME: there is no such outcome (bin/fm-outcome.sh list)"
  fi
  [ -f "$CONFIG/task-rules" ] || return 0
  warn_long_title "$title"
  [ -z "$ADD_OUTCOME" ] || return 0
  if ! slugs=$("$SCRIPT_DIR/fm-outcome.sh" slugs 2>/dev/null); then
    warn "the outcomes file cannot be read; run bin/fm-outcome.sh check"
  elif [ -n "$slugs" ]; then
    warn "no outcome named (one of: $(printf '%s' "$slugs" | tr '\n' ' ')); assign one with bin/fm-outcome.sh assign ${ADD_ID:-<id>} --to <slug>"
  fi
}

case "${1:-}" in
  add|create)
    read_add_args
    fm_task_created_inject_add_args
    if [ -n "$ADD_SETTLES" ]; then
      # The creation line was just put first; the settles line goes right below it.
      last=$((${#ARGS[@]} - 1))
      case "${ARGS[$last]}" in
        "Created: "*) ;;
        *) fail "cannot add the settles line to this body" ;;
      esac
      created=${ARGS[$last]%%$'\n'*}
      ARGS[last]="$created"$'\n\n'"Settles call: $ADD_SETTLES${ARGS[$last]#"$created"}"
    fi
    ;;
  update|edit)
    if [ -f "$CONFIG/task-rules" ]; then
      title_next=0
      for arg in "${ARGS[@]}"; do
        if [ "$title_next" = 1 ]; then
          warn_long_title "$arg"
          title_next=0
          continue
        fi
        case "$arg" in
          --title) title_next=1 ;;
          --title=*) warn_long_title "${arg#*=}" ;;
        esac
      done
    fi
    ;;
esac

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
esac
if [ -n "$ADD_ID" ] && [ -n "$ADD_OUTCOME$ADD_SETTLES" ] \
  && tasks-axi show "$ADD_ID" </dev/null >/dev/null 2>&1; then
  fail "the backlog already has $ADD_ID, so add would write nothing and --outcome or --settles would not apply (for an outcome: bin/fm-outcome.sh assign $ADD_ID --to <slug>)"
fi
[ -n "$ADD_OUTCOME" ] || exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
tasks-axi "${ARGS[@]}" || exit $?
# From the caller's directory, so a relative home still names the same one.
if ! (cd "$CALLER_DIR" && "$SCRIPT_DIR/fm-outcome.sh" assign "$ADD_ID" --to "$ADD_OUTCOME" >/dev/null); then
  printf 'fm-tasks-axi: row %s was written but not assigned; run bin/fm-outcome.sh assign %s --to %s\n' \
    "$ADD_ID" "$ADD_ID" "$ADD_OUTCOME" >&2
  exit 1
fi
