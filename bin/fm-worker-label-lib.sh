#!/usr/bin/env bash
# fm-worker-label-lib.sh - the one rule for a worker's visible label: the tab,
# window, or terminal name a ship, scout, or crewmate is launched under, built
# from its task id and parsed back to the task id.
#
# The label is `<prefix><task-id>`. The prefix is `fm-` unless this home's
# optional `config/worker-name-prefix` names another one (for example `on-`).
# docs/configuration.md "Worker name prefix" owns the operator-facing contract.
#
#   Default      An absent or empty file means `fm-`: exactly the behavior
#                from before the setting existed.
#   Validation   One line, a short lowercase slug ending in `-` (a letter,
#                then lowercase letters, digits and single dashes, ending in
#                one dash, at most 16 characters), and not a role-shaped word
#                (leader-, secondmate-, scout-, crewmate-, session-) that
#                fm-who and fm-ask already read as something else. An invalid
#                value is refused loudly, naming the file and the rule; it
#                never falls back silently.
#   Live workers fm-spawn.sh records the label a worker was launched with as
#                `worker_label=` in state/<id>.meta, and every later
#                operation reads it back, so changing the setting never
#                strands a live worker. A record with no `worker_label=`
#                predates the setting, so its label is `fm-<id>`.
#                The legacy `fm-<id>` spelling stays accepted as an input
#                alias for every worker.
#   Secondmates  A persistent secondmate keeps `fm-<id>` (or its leader label
#                on Herdr) whatever the setting says.
#   Home-local   The key is deliberately absent from the inherited-material
#                allowlist (bin/fm-config-inherit-lib.sh), so a secondmate or
#                another home never receives it.
#
# No side effects on source. Pure helpers.

FM_WORKER_LABEL_LEGACY_PREFIX='fm-'

# fm_worker_label_config_file: the path of this home's prefix file.
fm_worker_label_config_file() {
  local lib_dir root
  if [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    printf '%s/worker-name-prefix' "$FM_CONFIG_OVERRIDE"
    return 0
  fi
  if [ -n "${FM_HOME:-}" ]; then
    printf '%s/config/worker-name-prefix' "$FM_HOME"
    return 0
  fi
  lib_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  root=${FM_ROOT_OVERRIDE:-${FM_ROOT:-$(dirname -- "$lib_dir")}}
  printf '%s/config/worker-name-prefix' "$root"
}

# fm_worker_label_prefix_valid <prefix>: the validation rule above.
fm_worker_label_prefix_valid() {
  case "$1" in
    ''|*--*|*[!a-z0-9-]*|[!a-z]*|*[!-]) return 1 ;;
    leader-|secondmate-|scout-|crewmate-|session-) return 1 ;;
  esac
  [ "${#1}" -le 16 ]
}

# fm_worker_label_configured_prefix: prints this home's prefix (`fm-` when the
# file is absent or empty). Returns 1 after printing the refusal when the value
# is invalid or the file is unreadable, so a bad value is never used and never
# silently replaced.
fm_worker_label_configured_prefix() {
  local file value
  file=$(fm_worker_label_config_file)
  if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
    echo "error: $file must be a regular file holding one worker label prefix (a short lowercase slug ending in '-', such as 'on-'); remove it to get the default 'fm-'" >&2
    return 1
  fi
  if [ ! -e "$file" ]; then
    printf '%s' "$FM_WORKER_LABEL_LEGACY_PREFIX"
    return 0
  fi
  if ! value=$(cat -- "$file" 2>/dev/null); then
    echo "error: $file is unreadable; fix its permissions or remove it to get the default worker label prefix 'fm-'" >&2
    return 1
  fi
  # Trailing blanks and a CR are not part of the value; interior ones are.
  value=${value%"${value##*[![:space:]]}"}
  value=${value#"${value%%[![:space:]]*}"}
  if [ -z "$value" ]; then
    printf '%s' "$FM_WORKER_LABEL_LEGACY_PREFIX"
    return 0
  fi
  if ! fm_worker_label_prefix_valid "$value"; then
    echo "error: invalid worker label prefix in $file: it must be one line holding a short lowercase slug that ends in '-' (a letter, then lowercase letters, digits and single dashes; at most 16 characters; not leader-, secondmate-, scout-, crewmate- or session-), such as 'on-'; remove the file to get the default 'fm-'" >&2
    return 1
  fi
  printf '%s' "$value"
}

# fm_worker_label_new <task-id> [kind]: the label a task launched now gets.
# A secondmate always keeps the legacy `fm-<id>`; every other kind gets the
# configured prefix. Returns 1 (with the refusal) on an invalid setting.
fm_worker_label_new() {
  local id=$1 kind=${2:-} prefix
  if [ "$kind" = secondmate ]; then
    printf '%s%s' "$FM_WORKER_LABEL_LEGACY_PREFIX" "$id"
    return 0
  fi
  prefix=$(fm_worker_label_configured_prefix) || return 1
  printf '%s%s' "$prefix" "$id"
}

# fm_worker_label_meta_value <meta> <key>: the last value of <key>= in a record.
# Read with the shell's own loop: this runs once per task record on every
# session start and every journal check, and the awk it replaces was a process
# start each time. A line counts when the text before its first = is the key
# (a bare key line counts too, as awk's field test always allowed).
fm_worker_label_meta_value() {
  local line value=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$2"=*) value=${line#*=} ;;
      "$2") value=$line ;;
    esac
  done 2>/dev/null < "$1"
  [ -z "$value" ] || printf '%s\n' "$value"
}

# fm_worker_label_of_meta <meta> [task-id]: the label the record was launched
# with. A record without `worker_label=` predates the setting (or is a
# secondmate), so its label is `fm-<id>`; the id is <task-id> when the caller
# knows it (a scratch copy of a record is not named <id>.meta), else the
# record's file name.
fm_worker_label_of_meta() {
  local meta=$1 label id=${2:-}
  label=$(fm_worker_label_meta_value "$meta" worker_label)
  if [ -z "$label" ]; then
    if [ -z "$id" ]; then
      id=${meta##*/}
      id=${id%.meta}
    fi
    label="$FM_WORKER_LABEL_LEGACY_PREFIX$id"
  fi
  printf '%s' "$label"
}

# fm_worker_label_of_task <state-dir> <task-id>: the label of a task. The
# record wins; a task with no record gets the label a new task would, and an
# invalid setting then falls back to `fm-` with a warning, because this reader
# runs on cleanup and observation paths that must not stop on a config typo
# (fm-spawn.sh is the gate that refuses it).
fm_worker_label_of_task() {
  local state=$1 id=$2 label
  if [ -f "$state/$id.meta" ]; then
    fm_worker_label_of_meta "$state/$id.meta"
    return 0
  fi
  if label=$(fm_worker_label_new "$id" ""); then
    printf '%s' "$label"
    return 0
  fi
  printf '%s%s' "$FM_WORKER_LABEL_LEGACY_PREFIX" "$id"
}

# fm_worker_label_task_id <label> [state-dir]: the task id a label names.
# With a state dir the id must have a record there: the legacy `fm-<id>`
# spelling or the configured prefix first, then a record whose `worker_label=`
# equals <label> (a worker launched under an earlier prefix). Without one the
# parse is lexical (legacy, then configured prefix). Returns 1 when nothing
# matches.
fm_worker_label_task_id() {
  local label=$1 state=${2:-} id prefix hit
  for prefix in "$FM_WORKER_LABEL_LEGACY_PREFIX" "$(fm_worker_label_configured_prefix 2>/dev/null || true)"; do
    [ -n "$prefix" ] || continue
    case "$label" in
      "$prefix"?*) ;;
      *) continue ;;
    esac
    id=${label#"$prefix"}
    if [ -n "$state" ]; then
      [ -f "$state/$id.meta" ] || continue
    fi
    printf '%s' "$id"
    return 0
  done
  if [ -n "$state" ]; then
    hit=$(grep -lxF -- "worker_label=$label" "$state"/*.meta 2>/dev/null | sed -n '1p')
    if [ -n "$hit" ]; then
      id=${hit##*/}
      printf '%s' "${id%.meta}"
      return 0
    fi
  fi
  return 1
}

# fm_worker_label_plain_id <label> [state-dir]: like fm_worker_label_task_id
# (a record in the state dir first, then a lexical parse), but a label that
# names no task is returned unchanged. For adapters that derive a home-scoped
# title from a label and must give `fm-X` and `on-X` the same title, including
# before the task's record exists. The state dir defaults to this home's.
fm_worker_label_plain_id() {
  local label=$1 state=${2:-${FM_STATE_OVERRIDE:-${FM_HOME:+$FM_HOME/state}}}
  if [ -n "$state" ] && fm_worker_label_task_id "$label" "$state" 2>/dev/null; then
    return 0
  fi
  fm_worker_label_task_id "$label" 2>/dev/null || printf '%s' "$label"
}

# fm_worker_label_is_worker_label <label> [state-dir]: true when <label> is the
# worker label of a task (any spelling the parse accepts).
fm_worker_label_is_worker_label() {
  fm_worker_label_task_id "$@" >/dev/null 2>&1
}

# fm_worker_label_collides_with_session <label>: true when a plain agent
# session is registered under <label> (bin/fm-session-lib.sh). A custom prefix
# puts worker labels in the same name space as registered sessions such as
# `on-learning`, and a name must never mean both. fm-spawn refuses to launch
# a worker whose label is taken, fm-session refuses to register a name that is
# a worker label in this home, and fm-who reports the clash instead of picking.
fm_worker_label_collides_with_session() {
  local label=$1 lib_dir registry
  if ! type -t fm_session_meta_path >/dev/null 2>&1; then
    lib_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    # shellcheck source=bin/fm-session-lib.sh
    . "$lib_dir/fm-session-lib.sh" || return 1
  fi
  registry=$(fm_session_registry_dir 2>/dev/null) || return 1
  [ -f "$(fm_session_meta_path "$registry" "$label")" ]
}
