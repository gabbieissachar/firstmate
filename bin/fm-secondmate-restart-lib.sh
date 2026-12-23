# shellcheck shell=bash disable=SC2034
# fm-secondmate-restart-lib.sh - the shared contract for restarting a second
# mate onto the current instruction surface and launch-time wiring, the request
# text of its context-rollover variant, and the restart-list contract every
# rollover variant shares. Source only.
#
# Two consumers, one owner:
#   - bin/fm-update.sh decides WHICH live mates belong in the restart set, so it
#     needs the capability test before it prints its action lines.
#   - bin/fm-secondmate-restart.sh performs the pass, so it needs the same test
#     again on its own argv rather than trusting a caller's list.
#
# The capability test is the pre-stop half of the control plane's own refusals
# (bin/fm-control-lib.sh owns those tables): a mate whose recorded backend has
# no recovery-grade agent-state classifier or cannot launch a replacement agent,
# or whose harness has no verified control mechanics, can never have "the old
# agent stopped and the replacement came up" proven for it. Asking here keeps
# that verdict on the side of the transaction where nothing has been touched
# yet, so an incapable mate is routed to the ordinary re-read nudge instead of
# being stopped for a launch that must be refused.
#
# Placement is resolved from the same remote_host= signal bin/fm-send.sh routes
# on, and it changes only the transport: the restart itself is bin/fm-control.sh
# <id> relaunch either way, run here for a local mate and run on the host over
# bin/fm-on.sh for a remote one.

_FM_SECONDMATE_RESTART_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-backend.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-roll-request-lib.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-roll-request-lib.sh"

# The persist request the primary sends before it restarts anything. It is the
# open-record half of /stow and nothing more: a restart needs the state of work
# written down, not a memory curation pass, and bundling one would make every
# instruction update cost far more than the reload it is paying for.
# The mate answers through its parent channel, which is what resolves the
# parent-owned reply expectation fm-send arms for a marked request; that
# correlated answer, never the wall clock, is what releases the restart.
FM_SECONDMATE_PERSIST_REQUEST='Firstmate was updated and I am about to restart your agent so it comes up on the current instructions and launch-time settings, which drops your conversation but keeps every durable record. Before that, persist the open work you are holding only in this conversation, following the /stow skill'"'"'s "Open-record persistence" section and nothing else from that skill: file a task for each open record that exists only in this conversation, including any captain call you had formed but never registered, and correct any task whose status no longer reflects what you now know. Do NOT run the memory, learnings, or captain-preference sweeps. Then reply on your parent channel saying it is done, or saying what you deliberately left alone and why.'

# The context-rollover variant of the persist request, sent by
# fm-secondmate-restart.sh --rollover for bin/fm-rollover.sh. A rollover is
# paid for with the conversation it discards, so it asks for the WHOLE /stow
# rather than the open-record half above, plus a thin pointer document the
# successor reads first. It says outright that what the captain told the mate
# directly is conversation-only knowledge, because the captain talks to
# secondmates and no record holds those instructions yet. The user-level
# handoff skill is not agent-invocable (disable-model-invocation), so the
# pointer document's contract is spelled out here as prose. The mate reads the
# facts in one call (bin/fm-roll-facts.sh, which names the full case)
# and finishes in one call (bin/fm-roll-finish.sh, which sends its done line),
# because every model call of a session being rolled re-reads its whole
# conversation. A blocked answer is the mate's way to stop the restart;
# fm-rollover.sh gate honors it. <dirty-paths> is the home's uncommitted paths,
# one per line, which the pointer document must name before the restart may
# run. <background-tasks> is the gauge's count of the mate's background tasks
# when the request goes out (fm-secondmate-restart.sh reads it from
# FM_ROLLOVER_BG); the mate is asked to stop those it can and to list how to
# start each again.
fm_secondmate_rollover_request() {  # <handoff-path> [<dirty-paths>] [<background-tasks>] [<inbox>]
  local handoff=$1 dirty=${2:-} bg=${3:-} inbox=${4:-} named finish
  finish=$(fm_roll_command fm-roll-finish.sh "$handoff" ${inbox:+"FM_TASK_INBOX=$inbox"})
  printf '%s\n' "Context rollover: your session has passed its context threshold, so I am about to restart your agent to save tokens. The restart drops this conversation and keeps every durable record. Before that, do these in order. Every model call now re-reads your whole conversation, so use as few as you can: put independent commands and checks in the same turn."
  printf '%s\n' "1. Run this once: $(fm_roll_command fm-roll-facts.sh "$handoff" ${inbox:+"FM_TASK_INBOX=$inbox"})"
  printf '%s\n' "   It acknowledges this message, so do not do that yourself. $(fm_roll_facts_text)"
  printf '%s\n' "2. $(fm_roll_stow_text)"
  printf '%s\n' "3. Write a short pointer document for your successor at $handoff: the next step; every item that existed only in this conversation, including each direct captain instruction, with where you persisted it; pointers to the records and files that hold your state; the skills your successor should load first; any recurring loop or scheduled job you run, so your successor can start it again; and nothing sensitive - no secrets, credentials, tokens, or personal data."
  printf '%s\n' "   $(fm_roll_document_text)"
  if [ -n "$dirty" ]; then
    named=$(printf '%s\n' "$dirty" | sed '/^$/d' | paste -sd ',' - | sed 's/,/, /g')
    printf '%s\n' "   Your home has uncommitted changes. Under a heading \"## Uncommitted changes\" in that document, name each of these paths and why it stays uncommitted: $named."
  fi
  printf '%s\n' "   $(fm_rollover_restart_list_text "that document" "$bg")"
  printf '%s\n' "4. Stop the background tasks and monitors you can stop without losing work (any still running when you reply ends with the restart, so it must be on the restart list)."
  printf '%s\n' "5. Finish with this command, in the same turn as writing the document and after it: $finish"
  printf '%s\n' "   It checks the document and sends your done line on your parent channel, so do not send that yourself. If you deliberately left something out, say what and why in quotes as a second argument. If it refuses, it says why and changes nothing: do what it says. If something you hold cannot be persisted, do not run it: reply on your parent channel with a blocked line naming it instead, and I will not restart you. Start no new work after replying."
  printf '%s\n' "   If a command cannot run at all (your permission mode refuses it), do its part by hand: check what it would print or check yourself, and reply done on your parent channel yourself, naming the document."
}

# The three sentences a second mate's request and the primary's
# (bin/fm-primary-control.sh cmd_request) share: what the facts command prints
# (bin/fm-roll-facts.sh owns the output), the /stow pass, and what the document
# carries. Both keep the whole /stow and the full document every time, so the
# knowledge and what was done reach the successor even when nothing is open.
# A crewmate's or scout's request is bin/fm-rollover.sh worker_request.
fm_roll_facts_text() {
  printf '%s' "It prints in one result what your note needs - the git state, status lines, open decisions, unread messages, pending replies, background tasks and cron jobs, a \"done since the last roll\" block, and what your /stow pass would otherwise look up. Load the /stow skill in that same turn. Do not check or search for any of those one by one."
}

fm_roll_stow_text() {
  printf '%s' "Run the whole /stow skill: every pass, not only its open-record persistence. Count everything the captain told you directly in this conversation - instructions, preferences, decisions, and corrections - as conversation-only knowledge that must be persisted to its durable home. The facts already give what was done, your open records, where knowledge goes and the budget report to read before writing: do not look up again what is printed (a shortened list says how to see the rest), read the memory files it needs in one turn, and stow the knowledge that is not yet in a file."
}

fm_roll_document_text() {
  printf '%s' "Write it in full every time, even when nothing is open. Under a heading \"## Done since the last roll\" in it, put what that block lists, cut to what your successor needs (keep ids, commits and the captain's answers), and add what you did that no record shows. Give the reasoning behind the next step and anything surprising, and say what each uncommitted change, running job, open decision and pending reply the facts name is for, and what happens to it next."
}

# The restart-list contract every rollover variant shares (bin/fm-rollover.sh
# for second mates and workers, bin/fm-primary-control.sh for the primary): a
# session lists its background tasks and monitors under a "## Restart list"
# heading in its pointer document or note. Two variants, by what the roll does
# to them:
#   - a second mate or worker is restarted, which ends them: it is asked to
#     stop the ones it can, and to list every one it started, each with the
#     exact command its successor runs to start it again, or "not needed:
#     <why>";
#   - a session cleared in place (the primary, or a leader rolling itself) keeps
#     them through /clear: it stops nothing and lists each one still running,
#     cron jobs included, with what it is for.
# Each gate needs a gauge Stop record written since the answer, and needs the
# list to have at least as many non-empty entries as tasks that record counts
# still running, and as the gauge counted when the request went out. It counts
# entries and never matches one to a task, and it does not ask for 0 running.
# <background-tasks> is the gauge's count as the request went out: a number, or
# "-" when the session had no Stop record yet (a worker held in one long turn).
fm_rollover_restart_list_text() {  # <where> [<background-tasks>]
  local where=$1
  printf '%s' "Under a heading \"## Restart list\" in $where, list every background task and monitor you started, one entry per line, each giving the exact command your successor runs to start it again, or \"not needed: <why>\" (finished, or one that survives the restart). Stop the ones you can stop without losing work; any still running when you answer ends with the restart, so each of those needs an entry. $(fm_rollover_restart_count_text "${2:-}")"
}

fm_rollover_running_list_text() {  # <where> [<background-tasks>]
  local where=$1
  printf '%s' "Stop no background task, monitor or cron job: they keep running through the clear. Under a heading \"## Restart list\" in $where, list every one still running, those started since your last turn ended included, one entry per line, as \"not needed: survives the clear - <what it is for>\". $(fm_rollover_restart_count_text "${2:-}")"
}

fm_rollover_restart_count_text() {  # [<background-tasks>]
  local bg=${1:-}
  case "$bg" in
    -) printf '%s' "Your context gauge has no count yet, so list every one you started." ;;
    ''|0|*[!0-9]*) printf '%s' "Leave the heading out if you started none." ;;
    *) printf '%s' "Your context gauge shows $bg running, so list at least $bg entries." ;;
  esac
}

# The number of non-empty entries under the "## Restart list" heading of <file>:
# the lines after it up to the next heading of its own level or above, with
# deeper headings and code fence lines excluded. 0 when there is no such
# heading or file.
fm_rollover_restart_list_entries() {  # <file>
  local n
  n=$(awk '
    tolower($0) ~ /^##[[:space:]]+restart list[[:space:]]*$/ { on = 1; next }
    /^##?[^#]/ { on = 0 }
    /^#/ { next }
    on && NF && $0 !~ /^[[:space:]]*(```|~~~)/ { n++ }
    END { print n + 0 }' "$1" 2>/dev/null)
  printf '%s' "${n:-0}"
}

# Resolve one mate's restart capability from its durable record alone.
# Publishes, on success:
#   FM_SECONDMATE_RESTART_PLACEMENT  local|remote
#   FM_SECONDMATE_RESTART_BACKEND    the backend whose classifier must prove the stop
#   FM_SECONDMATE_RESTART_HARNESS    the verified control adapter it runs on
#   FM_SECONDMATE_RESTART_HOST       the configured host (remote placement only)
# and on failure sets FM_SECONDMATE_RESTART_REASON to one operator-readable line.
FM_SECONDMATE_RESTART_PLACEMENT=""
FM_SECONDMATE_RESTART_BACKEND=""
FM_SECONDMATE_RESTART_HARNESS=""
FM_SECONDMATE_RESTART_HOST=""
FM_SECONDMATE_RESTART_REASON=""
fm_secondmate_restart_capable() {  # <meta-file>
  local meta=$1 kind window remote_host backend harness family
  FM_SECONDMATE_RESTART_PLACEMENT=""
  FM_SECONDMATE_RESTART_BACKEND=""
  FM_SECONDMATE_RESTART_HARNESS=""
  FM_SECONDMATE_RESTART_HOST=""
  FM_SECONDMATE_RESTART_REASON=""

  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    FM_SECONDMATE_RESTART_REASON="no durable record for this second mate in this home"
    return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  if [ "$kind" != secondmate ]; then
    FM_SECONDMATE_RESTART_REASON="the durable record is not a second mate's"
    return 1
  fi
  window=$(fm_meta_get "$meta" window)
  if [ -z "$window" ]; then
    FM_SECONDMATE_RESTART_REASON="the durable record names no endpoint, so there is no agent to replace"
    return 1
  fi
  harness=$(fm_meta_get "$meta" harness)
  remote_host=$(fm_meta_get "$meta" remote_host)
  if [ -n "$remote_host" ]; then
    FM_SECONDMATE_RESTART_PLACEMENT=remote
    FM_SECONDMATE_RESTART_HOST=$remote_host
    # A remote mate's endpoint record lives on its host; the parent's own record
    # names the backend that launch established there, and the remote route
    # accepts only herdr or rex.
    backend=$(fm_meta_get "$meta" remote_backend)
    [ -n "$backend" ] || backend=herdr
  else
    FM_SECONDMATE_RESTART_PLACEMENT=local
    backend=$(fm_backend_of_meta "$meta")
  fi
  FM_SECONDMATE_RESTART_BACKEND=$backend
  if ! fm_control_backend_state_verified "$backend"; then
    FM_SECONDMATE_RESTART_REASON="its runtime cannot prove an agent stopped and came back (backend $backend)"
    return 1
  fi
  if ! fm_control_backend_relaunch_supported "$backend"; then
    FM_SECONDMATE_RESTART_REASON="its runtime cannot launch a replacement agent (backend $backend)"
    return 1
  fi
  if ! family=$(fm_control_harness_family "$harness") \
    || ! fm_control_harness_supported "$family" \
    || ! fm_control_harness_supports_kind "$family" secondmate; then
    FM_SECONDMATE_RESTART_REASON="its worker runtime '${harness:-none}' has no verified restart mechanics for a second mate"
    return 1
  fi
  FM_SECONDMATE_RESTART_HARNESS=$family
  return 0
}
