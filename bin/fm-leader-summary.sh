#!/usr/bin/env bash
# fm-leader-summary.sh - Claude PreCompact hook that adds instructions for a
# leader to the summary Claude Code writes when it compacts that session.
#
# Claude Code adds the plain stdout of a PreCompact command hook to its own
# compaction instructions, for a typed /compact and for an automatic one.
# docs/configuration.md "Leader summary" owns the opt-in file. This script
# prints the quoted block below only when all of these hold, and otherwise
# prints nothing:
#   - the home has a config/leader-summary file (its content is not read);
#   - the payload is not Cursor's, and no Grok hook or agent variable is set;
#   - the home is a primary Firstmate home (bin/fm-primary-scope-lib.sh): a
#     marked secondmate home or a plain checkout, never a task worker;
#   - the payload's session_id is line 1 of state/.lock-session, so only the
#     session that leads the home is addressed;
#   - the payload has no agent_id: a subagent's own compaction carries the
#     leader's session_id, and the subagent is not the leader.
#
# It ALWAYS exits 0. Exit 2 from a PreCompact hook blocks compaction, and a full
# session that cannot compact is stuck. A missing jq or library, no input,
# broken JSON and an unknown argument are all silence. Nothing but the
# instructions ever reaches stdout, because every byte there becomes part of the
# summary prompt. The block stays under 4,000 characters, well inside the 10,000
# that Claude Code keeps of one hook's output.
#
# Usage: fm-leader-summary.sh         the hook; reads its payload on stdin
#        fm-leader-summary.sh --help  print this header
set -u
trap 'exit 0' EXIT

case "${1:-}" in
  "") ;;
  -h|--help)
    sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
    exit 0
    ;;
  *) exit 0 ;;
esac

[ -z "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ] || exit 0
[ ! -t 0 ] || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 0
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

[ -f "$CONFIG/leader-summary" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
payload=$(cat 2>/dev/null) || exit 0
[ -n "$payload" ] || exit 0

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" 2>/dev/null || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh" 2>/dev/null || exit 0
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh" 2>/dev/null || exit 0

! fm_hook_payload_is_foreign_host "$payload" || exit 0
sid=$(printf '%s' "$payload" | jq -r '
  select(type == "object" and ((.agent_id // "") == "")) | .session_id | strings
' 2>/dev/null) || exit 0
[ -n "$sid" ] || exit 0
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
leader=$(fm_session_lock_recorded_session_id "$STATE") || exit 0
[ "$sid" = "$leader" ] || exit 0

cat <<'EOF'
Added by the Firstmate home this session leads. These instructions add to your own summary. They replace no part of it.

This session leads a team of agents. It can read its files again after the summary, such as the backlog and the task records, so do not copy them out. Do keep what only this conversation holds, as the parts below ask.

Start the summary with the extra parts A to F below, before your usual first section, and make them complete. Write "none" under a part that has nothing.

A. Open asks from the captain (the user), and from a leader this home answers to. Every ask that is not yet answered or delivered, quoted in full, exactly as typed except that a secret inside it becomes [redacted], with who asked, its date if known and one line on where it stands. An ask that was only acknowledged, or is blocked or unfinished, is still open. Never shorten a quote, and never merge two asks. Leave out the answered ones.

B. Promises and waiting steps. Every "when X happens, do Y" that is still waiting, with the task id.

C. Decisions and "do not" rules the captain gave that are not written in a file yet, in the captain's own words.

D. Open work: one line for each task still under way and each question the captain has not answered yet: its id if it has one, what was done last, and what it is waiting for.

E. Exact names the next steps need: commit ids, branch names, and up to 30 file paths, each with one line on why it matters. Copy them character for character.

F. The next step.

Rules for the whole summary:
- After part F, write every section of your usual summary as you always do, also the list of the user's messages.
- If an earlier summary is in this conversation, go through it line by line and carry over everything that is still open.
- Other agents and the system also post messages in the user role. Say who sent such a message, and never give its words as the captain's.
- Put no secret, credential or token in the summary, also not inside a quote: write [redacted] in its place.
EOF
exit 0
