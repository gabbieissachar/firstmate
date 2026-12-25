# shellcheck shell=bash
# fm-review-only-lib.sh - the one owner of the review-only posture predicate.
# Usage: . bin/fm-review-only-lib.sh
#
# A home is in the review-only posture exactly while its local, gitignored
# config/review-only file exists as a regular file (never a symlink). The file's
# content is a free-form note and is never read for meaning.
#
# In that posture a session opening the home takes the lock, prints the review
# (bin/fm-review-only.sh review) and supervises nothing. Every place that would
# arm supervision stands down by asking this one predicate, directly or through
# bin/fm-supervision-lib.sh's fm_supervision_status, which reports the posture
# as "supervision not needed". docs/configuration.md ("Review-only posture")
# lists them all and owns the operator contract.
#
# The file is home-local and is not inherited by secondmate homes
# (bin/fm-config-inherit-lib.sh propagates an explicit allowlist only).

# fm_review_only_file <config-dir>: the path of the posture file.
fm_review_only_file() {
  printf '%s/review-only\n' "$1"
}

# fm_review_only_active <config-dir>: exit 0 exactly while the posture is on.
fm_review_only_active() {
  local file
  [ -n "${1:-}" ] || return 1
  file=$(fm_review_only_file "$1")
  [ -f "$file" ] && [ ! -L "$file" ]
}

# fm_review_only_config_for_state <state-dir>: the config directory a caller
# that only knows its state directory (bin/fm-supervision-lib.sh) should ask.
# The explicit overrides every script honours come first, then the home's own
# config/, then the directory beside the state directory.
fm_review_only_config_for_state() {
  local state_dir=${1:-}
  if [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    printf '%s\n' "$FM_CONFIG_OVERRIDE"
  elif [ -n "${FM_HOME:-}" ]; then
    printf '%s/config\n' "$FM_HOME"
  elif [ -n "$state_dir" ]; then
    printf '%s/config\n' "${state_dir%/*}"
  fi
}

# fm_review_only_active_for_state <state-dir>: the same predicate for a caller
# that only knows its state directory.
fm_review_only_active_for_state() {
  fm_review_only_active "$(fm_review_only_config_for_state "${1:-}")"
}

# fm_review_only_stand_down_line <what>: the one line a script that would arm
# supervision prints before it exits 0 without arming.
fm_review_only_stand_down_line() {
  printf 'review-only posture: %s not started - this home supervises nothing (config/review-only; bin/fm-review-only.sh off ends it)\n' "$1"
}
