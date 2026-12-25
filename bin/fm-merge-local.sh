#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's landing branch to local_done_head= in state/<task-id>.meta,
# recorded when the done report was accepted by bin/fm-dod-lib.sh. Missing or
# malformed heads refuse. Legacy tasks with no head must report readiness again
# before approval. The recorded ship branch must still point at that exact commit.
# The landing branch is the task's recorded base_branch= (bin/fm-spawn.sh writes
# it from --base-branch) when there is one, read from the task record and never
# from the clone's origin/HEAD record, so a task based on a named feature or
# release branch lands on that branch without anyone re-pointing the clone's
# default-branch record by hand; a task with no recorded base lands on the
# default branch exactly as before. The project's main checkout must be on that
# landing branch and clean; a checkout on any other branch, including the
# default branch when the task recorded a base, is refused by name rather than
# landed somewhere else.
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A diverged branch needs a
# rebase and a new task/approval record under bin/fm-dod-lib.sh's head-latching
# contract before landing. See AGENTS.md prime directives,
# project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# A per-checkout lock in the project's Git directory serializes different
# tasks across the checks, checkout update, ref transaction, and rollback.
# tests/fm-merge-local.test.sh covers pinned-head landing and race refusals.
#
# LOCAL PATCH, not upstream (see the commit body). After the fast-forward
# above, $PROJ (this home's fleet clone) still has not reached the captain:
# for every local-only project here, $PROJ's own "origin" IS the captain's
# real working clone. This delivers the merged commit there as a
# fm-delivery/<task-id> branch and attempts to land it directly, reporting one
# of three outcomes (merged / pending (overlapping local edits) / failed).
# bin/fm-teardown.sh's local-only landed check reads that same clone rather
# than $PROJ, which is the defect this closes. A second lock, keyed on the
# resolved captain-clone path rather than this task, serializes that
# delivery: two homes (main plus any secondmate) can share one captain clone,
# and the per-task lock above does not cover that race. The project lock is
# released before this delivery starts, so the two locks never nest.
# Usage: fm-merge-local.sh <task-id>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# Role partition: landing local-only work is MAIN-owned; the Pi supervision
# branch reports readiness and never lands (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). This action is deliberately NOT
# relocated under the away-posture record: unlike the PR merge it has no
# record-side grant gate of its own, so a parked main keeps it held for the
# captain's return. This precedes reading the task record, because the wrong
# actor is refused for its role whatever it says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
MERGE_EXPECTED_HEAD=$(fm_dod_local_done_head "$META") || {
  echo "error: missing or malformed local done head for task $ID; report readiness before approval" >&2
  exit 1
}

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_PROJECT_LOCK=
CLONE_DELIVERY_LOCK=
merge_control_cleanup() {
  [ -z "$MERGE_PROJECT_LOCK" ] || fm_lock_release "$MERGE_PROJECT_LOCK" || true
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
  [ -z "$CLONE_DELIVERY_LOCK" ] || fm_lock_release "$CLONE_DELIVERY_LOCK" || true
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
MERGE_META_LOCK=$(fm_meta_lock_path "$META")
fm_lock_acquire_wait "$MERGE_META_LOCK"
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi
MERGE_HEAD=$(fm_dod_local_done_head "$META") || {
  echo "error: missing or malformed local done head for task $ID" >&2
  exit 1
}
[ "$MERGE_HEAD" = "$MERGE_EXPECTED_HEAD" ] || {
  echo "error: task $ID local done head changed while waiting to merge; refusing" >&2
  exit 1
}

PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge PR tasks with bin/fm-pr-merge.sh <id> <PR url> after approval" >&2; exit 1; }

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)
BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
  exit 1
fi
local_head_matches() {
  [ "$(git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}")" = "$MERGE_HEAD" ]
}
project_git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || {
  echo "error: cannot determine the project checkout's Git directory" >&2
  exit 1
}
MERGE_PROJECT_LOCK="$project_git_dir/fm-local-landing.lock"
fm_lock_acquire_wait "$MERGE_PROJECT_LOCK"
local_head_matches || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }

# The landing branch: the task's recorded base when it has one, else the
# project's default branch. A recorded base is read from the task record only.
if [ -n "$BASE_BRANCH" ]; then
  fm_base_branch_valid "$BASE_BRANCH" local-only none "fm-merge-local.sh $ID" || exit 1
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BASE_BRANCH" >/dev/null || {
    echo "error: task $ID lands on its recorded base branch '$BASE_BRANCH', but $PROJ has no local branch of that name; create or check it out there, then retry" >&2
    exit 1
  }
  DEFAULT=$BASE_BRANCH
else
  DEFAULT=$(default_branch) || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }
fi

# The project's main checkout must be on the landing branch and clean, so the
# fast-forward lands predictably (firstmate never writes here otherwise).
cur=$(git -C "$PROJ" symbolic-ref HEAD 2>/dev/null || echo "")
cur=${cur#refs/heads/}
if [ "$cur" != "$DEFAULT" ]; then
  if [ -n "$BASE_BRANCH" ]; then
    echo "error: $PROJ is on '$cur', but task $ID lands on its recorded base branch '$BASE_BRANCH'; check out $BASE_BRANCH in $PROJ before retrying, because the base named at intake is the landing branch and is not re-pointed here" >&2
  else
    echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2
  fi
  exit 1
fi
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

# Clean fast-forward only: DEFAULT must be an ancestor of BRANCH.
before=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT^{commit}")
if ! git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD"; then
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT, then retry." >&2
  exit 1
fi

hold_status=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
case "$hold_status" in
  0)
    echo "error: task $ID is still held for the captain; release it before merging" >&2
    exit 1
    ;;
  1|3) ;;
  *)
    echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
    exit 1
    ;;
esac
# Recheck after the approval read. Git's ref transaction below verifies and
# locks the worker head together with the landing-branch update.
if [ "$(fm_dod_local_done_head "$META")" != "$MERGE_HEAD" ] || ! local_head_matches; then
  echo "error: local done head or branch changed during approval check; refusing" >&2
  exit 1
fi
merge_status=0
# Stage the fast-forward with Git's two-tree checkout, which preserves local
# changes made since the clean-tree check and refuses obstructing files.
git -C "$PROJ" read-tree -m -u "$before" "$MERGE_HEAD" || exit $?
git -C "$PROJ" update-ref -m "merge $BRANCH: Fast-forward" --stdin >/dev/null <<EOF || merge_status=$?
start
verify refs/heads/$BRANCH $MERGE_HEAD
update refs/heads/$DEFAULT $MERGE_HEAD $before
prepare
commit
EOF
if [ "$merge_status" -ne 0 ]; then
  # The transaction left the landing branch untouched. Undo only the staged fast-forward;
  # the two-tree checkout also protects any intervening local edits here.
  git -C "$PROJ" read-tree -m -u "$MERGE_HEAD" "$before" || {
    echo "error: local merge refused and checkout restoration failed in $PROJ" >&2
    exit 1
  }
fi
fm_lock_release "$MERGE_META_LOCK" || true
MERGE_META_LOCK=
fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --short "refs/heads/$DEFAULT")
after_full=$(git -C "$PROJ" rev-parse "refs/heads/$DEFAULT")
fm_lock_release "$MERGE_PROJECT_LOCK" || true
MERGE_PROJECT_LOCK=
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
echo "merged $BRANCH into local $DEFAULT ($before -> $after) in $PROJ"

# Resolve $PROJ's own origin as a local filesystem path. Every local-only
# project's origin here is the captain's own working clone (fm-home-seed.sh's
# source_origin_url inherits it), never a hosted remote, so a non-local-path
# origin is a misconfiguration to report rather than guess past.
# safe.bareRepository=all is passed on every command that reads $CAPTAIN_CLONE
# directly: a captain clone is never bare in this fleet (G8), but this path
# came from our own fleet configuration, not an untrusted argument, so
# overriding a workstation's own bare-repository safety default for it is not
# a new trust boundary - it only changes how a repo we already resolved as
# this project's configured origin gets inspected.
resolve_captain_clone() {
  local proj=$1 url path
  url=$(git -C "$proj" remote get-url origin 2>/dev/null || true)
  [ -n "$url" ] || { echo "error: $proj has no origin remote; cannot deliver to the captain's clone" >&2; return 1; }
  case "$url" in
    file://*) path=${url#file://} ;;
    /*) path=$url ;;
    *) echo "error: origin of $proj ($url) is not a local filesystem path; cannot deliver to the captain's clone" >&2; return 1 ;;
  esac
  [ -d "$path" ] || { echo "error: captain clone $path (origin of $proj) does not exist" >&2; return 1; }
  git -c safe.bareRepository=all -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "error: $path (origin of $proj) is not a git repository" >&2; return 1; }
  ( cd "$path" && pwd -P )
}

CAPTAIN_CLONE=$(resolve_captain_clone "$PROJ") || exit 1
PROJ_ABS=$(cd "$PROJ" && pwd -P)
[ "$CAPTAIN_CLONE" != "$PROJ_ABS" ] || { echo "error: origin of $PROJ resolves back to $PROJ itself; refusing to deliver to itself" >&2; exit 1; }
CAPTAIN_GIT_DIR=$(git -c safe.bareRepository=all -C "$CAPTAIN_CLONE" rev-parse --absolute-git-dir 2>/dev/null) \
  || { echo "error: cannot resolve the git directory of $CAPTAIN_CLONE" >&2; exit 1; }

DELIVERY_BRANCH="fm-delivery/$ID"

# Two homes can deliver into the same captain clone; the per-task lock above
# does not cover that race, so lock on the clone's own git directory instead
# of the task, and hold it for this whole push-and-merge-attempt sequence.
# The captain clone's checked-out branch is read fresh once, under this lock,
# and used for both checks below rather than trusting an earlier snapshot.
CLONE_DELIVERY_LOCK="$CAPTAIN_GIT_DIR/fm-delivery.lock"
fm_lock_acquire_wait "$CLONE_DELIVERY_LOCK"

captain_cur=$(git -c safe.bareRepository=all -C "$CAPTAIN_CLONE" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

# The delivery branch name must never collide with whatever the captain has
# checked out. Git already refuses that push unconditionally with no config
# change (decision-ledger.md G11 TEST 1), but task ids are assumed unique -
# assert it rather than trust the assumption.
if [ "$captain_cur" = "$DELIVERY_BRANCH" ]; then
  fm_lock_release "$CLONE_DELIVERY_LOCK" || true
  CLONE_DELIVERY_LOCK=
  echo "error: refusing to deliver: $DELIVERY_BRANCH would collide with the captain clone's checked-out branch" >&2
  exit 1
fi

push_status=0
push_err=$(git -C "$PROJ" push --quiet origin "$after_full:refs/heads/$DELIVERY_BRANCH" 2>&1) || push_status=$?
if [ "$push_status" -ne 0 ]; then
  fm_lock_release "$CLONE_DELIVERY_LOCK" || true
  CLONE_DELIVERY_LOCK=
  echo "failed: could not deliver $after_full to $CAPTAIN_CLONE (push to $DELIVERY_BRANCH failed)" >&2
  [ -z "$push_err" ] || printf '%s\n' "$push_err" >&2
  exit 1
fi

# Only attempt the automatic merge when the captain clone actually has the
# expected destination branch checked out. Merging into whatever happens to
# be checked out ("ambient HEAD") can fast-forward and report success on the
# wrong branch while $DEFAULT never moves, and can touch unrelated active
# work on that branch (adversarial review, 2026-09-17, MEDIUM). A mismatch is
# not a failure - the delivery branch is safely pushed either way - so it
# takes the same safe "pending" outcome as a genuine merge conflict, just
# without ever running the merge.
capt_merge_status=0
pending_label="overlapping local edits"
merge_err=
if [ "$captain_cur" != "$DEFAULT" ]; then
  capt_merge_status=1
  pending_label="destination mismatch"
  merge_err="captain clone has '$captain_cur' checked out, not the expected destination '$DEFAULT'; leaving $DELIVERY_BRANCH in place rather than merging into an unexpected branch"
else
  merge_err=$(git -c safe.bareRepository=all -C "$CAPTAIN_CLONE" merge --ff-only "$DELIVERY_BRANCH" 2>&1) || capt_merge_status=$?
fi
if [ "$capt_merge_status" -eq 0 ]; then
  git -c safe.bareRepository=all -C "$CAPTAIN_CLONE" branch -d "$DELIVERY_BRANCH" >/dev/null 2>&1 || true
  git -C "$PROJ" update-ref -d "refs/remotes/origin/$DELIVERY_BRANCH" >/dev/null 2>&1 || true
fi
fm_lock_release "$CLONE_DELIVERY_LOCK" || true
CLONE_DELIVERY_LOCK=
if [ "$capt_merge_status" -eq 0 ]; then
  echo "merged: $DELIVERY_BRANCH landed in $CAPTAIN_CLONE"
  # The captain calls this work may settle. The landing has happened, so nothing
  # here may make it read as failed.
  if [ -f "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/task-rules" ]; then
    # shellcheck source=bin/fm-timeout-lib.sh
    { . "$SCRIPT_DIR/fm-timeout-lib.sh" \
      && fm_run_timed 10 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
        "$SCRIPT_DIR/fm-outcome.sh" landed "$ID"; } || true
  fi
else
  echo "pending ($pending_label): $DELIVERY_BRANCH delivered to $CAPTAIN_CLONE but not yet integrated; it stays in place until the captain resolves it" >&2
  printf '%s\n' "$merge_err" >&2
fi
