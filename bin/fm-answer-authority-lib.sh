#!/usr/bin/env bash
# fm-answer-authority-lib.sh - who may record the captain's answer.
#
# Sourced, never executed. A recorded answer speaks in the captain's name, so
# bin/fm-captain-hold.sh `answer` and `answers` and bin/fm-captain-ask.sh
# `answered` ask here before they read or change anything.
# bin/fm-captain-hold.sh `bind` asks too, because binding a source is what makes
# its results count as the captain's own answers, and so do `reconcile close` and
# `reconcile note`, which settle or mark a call the captain asked to have checked.
#
# This adds no identity of its own. It applies three rules Firstmate already has:
#   1. A no-mistakes gate agent is refused (bin/fm-gate-refuse-lib.sh).
#   2. A task worker is refused. FM_TASK_ID is the mark bin/fm-spawn.sh gives
#      every ship and scout. A captain-driven worker is refused too: a worker can
#      set that mark on itself (bin/fm-driver.sh), so it proves nothing here. It
#      puts the captain's words in its report and its supervisor records them.
#   3. The supervision branch is refused while the home is attended and passes
#      under the away record, as for any decision answer (bin/fm-lease-lib.sh).
#      `bind` and `reconcile close|note` skip this rule: arming a board records no
#      answer, and the branch may have to work off a reconcile request.
# Everyone else passes: the home's supervisor, a second mate in its own home, and
# the processes they start. The runner that feeds a captured answer passes
# whoever started it: bin/fm-procevent.sh clears the task and actor marks there,
# because the binding of the source is the authority.
#
# CONFUSED-AGENT GRADE, as bin/fm-lease-lib.sh defines it. The marks are
# environment variables and the records are ordinary files, so a process on the
# same user account that sets out to forge an answer can still clear a mark or
# write the records itself.
#
# Usage: the caller has $STATE resolved, and stops on a nonzero status so that a
# library which failed to load can never let an answer through:
#   fm_answer_require_authority <action> || exit 1   # gate, worker and branch
#   fm_answer_refuse_worker <action> || exit 1       # gate and worker
# A refusal exits: 3 for a gate agent, 1 for a task worker, 6 for the branch.

FM_ANSWER_AUTHORITY_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$FM_ANSWER_AUTHORITY_LIB_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$FM_ANSWER_AUTHORITY_LIB_DIR/fm-lease-lib.sh"

fm_answer_refuse_worker() {  # <action>
  fm_refuse_if_gate_agent || return 1
  [ -n "${FM_TASK_ID:-}" ] || return 0
  printf 'error: %s refused: this is task worker %s, and only the home'\''s supervisor records the captain'\''s answer; put the captain'\''s exact words in your report or status line\n' \
    "$1" "$FM_TASK_ID" >&2
  exit 1
}

fm_answer_require_authority() {  # <action>
  fm_answer_refuse_worker "$1" || return 1
  fm_lease_forbid_branch "$1" --away-relocated
}
