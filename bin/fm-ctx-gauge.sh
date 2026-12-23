#!/usr/bin/env bash
# fm-ctx-gauge.sh - read-only context gauge for Claude sessions: per-session
# context usage written where other processes can read it without opening the
# session, and a report over every session this home knows.
#
# Usage: fm-ctx-gauge.sh statusline <state-dir>
#        fm-ctx-gauge.sh stop <state-dir>
#        fm-ctx-gauge.sh session <state-dir> <session-id>
#        fm-ctx-gauge.sh task <state-dir> <task-id>
#        fm-ctx-gauge.sh report [--json] [--all]
#
# statusline  a Claude Code statusLine command. Reads the statusLine JSON on
#             stdin and prints the display "<model> | ctx: <N>% used" from
#             .model.display_name and .context_window.used_percentage, or only
#             "<model>" while used_percentage is null - the same output as the
#             command it wraps. It then replaces <state-dir>/ctx/<session>.json.
# stop        a Claude Code Stop-hook step. Reads the Stop input on stdin,
#             takes the input-side token count from the newest main-thread
#             usage line of the session's own transcript tail and the
#             background_tasks and session_crons counts from the input, with
#             what each of those is (below), and replaces
#             <state-dir>/ctx/<session>.stop.json. Prints nothing.
# session     prints one JSON object for one session from its two records
#             and, when neither is current, its transcript (the source rule
#             below): session_id, source, percent, window, window_inferred,
#             input_tokens, ts, background_tasks, stop_ts (the Stop record's
#             own time), usage_epoch (the session's last model call, from the
#             Stop record's usage_ts or the transcript; null when not known),
#             and cache_kind and cache_age_s (a transcript reading only: the
#             kind of its last prompt-cache write, 5m or 1h, and its age). It
#             reads no busy-state, and a transcript tail only when there is no
#             record or the file was written since, so a periodic check can
#             afford it; with no record and no transcript count every field but
#             session_id is null.
# task        prints the same object for a crewmate's or scout's current
#             session, which has no state/.lock-session to name it: the
#             session of the newest statusline record written since the task's
#             spawn (its meta spawn_gen) from a launch directory or cwd under
#             its meta worktree=. Only an interactive session renders a status
#             line, so a nested non-interactive run in the same worktree never
#             answers. With no such record every field is null.
# report     lists this home's sessions: the primary (the session id recorded
#             in state/.lock-session), the newest session of every task whose
#             meta it maps to, and every unmapped session seen in the last 24
#             hours (--all: every retained session). Columns: session, mapped
#             task or home, kind, percent, window, input-side tokens,
#             background tasks, busy-state, age, and source. --json prints one
#             JSON object per session instead.
#
# bin/fm-spawn.sh wires statusline and stop into every Claude launch it arms
# (a crewmate's .claude/settings.local.json, a secondmate's
# state/<id>.claude-settings.json), passing the launching home's state dir, so
# a session's records land in the home that supervises it. The primary runs on
# the operator's own Claude settings and is not wired by firstmate.
#
# Records (one JSON object per file, replaced atomically; v=1):
#   <session>.json       written by statusline: source "statusline",
#                        session_id, cwd, project_dir (where the session was
#                        launched), transcript_path, model, percent
#                        (used_percentage), window (context_window_size),
#                        input_tokens (input + cache creation + cache read of
#                        current_usage), ts (epoch seconds of the write).
#   <session>.stop.json  written by stop: source "stop", session_id, cwd,
#                        project_dir ($CLAUDE_PROJECT_DIR), transcript_path,
#                        model, input_tokens, usage_ts (the usage line's own
#                        timestamp), background_tasks, session_crons, ts, and
#                        background_task_list and session_cron_list, which say
#                        what the counted items are (bin/fm-roll-facts.sh):
#                        a task's type, status, description and command, a
#                        cron's schedule, recurring, loop and prompt, at most
#                        50 of each and each text cut to 200 characters.
# A field the source did not provide is null, and null always reads as unknown:
# used_percentage is null early in a session and after /compact, a compaction
# boundary after the newest usage line makes the transcript count unknown, and
# a Stop input without the background_tasks array leaves that count unknown.
# Claude Code documents that the transcript can lag the turn at Stop time, so
# the Stop count can be one API call old. Synthetic and API-error assistant
# lines carry no real usage and are skipped. The writers never fail the
# session: every error is swallowed, a session id that is not a plain
# [A-Za-z0-9_-] token writes nothing, and files older than seven days are
# pruned at most once a day.
#
# Sources, in order: the statusline record, the Stop record, and the session's
# own transcript, <config root>/projects/<folder>/<session>.jsonl (the path a
# record names, else found by the session id; the config roots are the worker
# account pin, CLAUDE_CONFIG_DIR, ~/.claude, and each ~/.claude-*). Both
# records come from hooks a launch wires, so a session reopened by hand without
# them stops writing. The transcript is therefore the source when there is no
# record, or when its last model call or compaction is more than
# CTX_HOOK_SLACK (60) seconds newer than the newer record. Such a reading is
# source "transcript"; it has no background-task count, which only a Stop record
# holds, so that reads null, and it claims a window only by the inference below.
#
# Report resolution, per session: the newer of its two records wins, under the
# source rule above. A statusline record gives the percent directly; a newer
# stop record gives tokens, sized by the session's own statusline window. A
# session or task with no record at all falls back to counts from its own
# transcript tail: the primary and a secondmate by the session id in their
# home's state/.lock-session, a crewmate by its worktree's Claude project
# directory (newest transcript written since its spawn). Only usage counts are
# read. With no recorded window, a count above 200000 can only be the 1000000 window
# (Claude Code documents those two sizes), so that window is inferred and the
# percent is marked with "~"; anything else stays unknown. Busy-state comes
# from bin/fm-busy-lib.sh for a mapped task and is unknown for the primary and
# for unmapped sessions. A task maps by its meta worktree= containing the
# session's launch directory or cwd; the newest spawn wins a shared slot.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

help_text() { sed -n '/^# Usage:/,/^# bin\/fm-spawn.sh wires/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
usage() { help_text >&2; exit 2; }

CTX_PRUNE_DAYS=7
CTX_UNMAPPED_WINDOW=86400
CTX_SMALL_WINDOW=200000
CTX_LARGE_WINDOW=1000000
CTX_HOOK_SLACK=60

ctx_mtime() {
  if [ "$(uname)" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

ctx_session_ok() {  # <session-id>
  case "$1" in
    '' | *[!A-Za-z0-9_-]*) return 1 ;;
  esac
  return 0
}

ctx_prune() {  # <ctx-dir>
  local dir=$1
  [ -n "$(find "$dir/.pruned" -mtime -1 2>/dev/null)" ] && return 0
  touch "$dir/.pruned" 2>/dev/null || return 0
  find "$dir" -maxdepth 1 -type f \( -name '*.json' -o -name '.tmp.*' \) -mtime +"$CTX_PRUNE_DAYS" -delete 2>/dev/null || true
}

ctx_write() {  # <state-dir> <file-name> <json>
  local dir="$1/ctx" tmp
  mkdir -p "$dir" 2>/dev/null || return 0
  tmp=$(mktemp "$dir/.tmp.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$3" >"$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$2" 2>/dev/null; then
    ctx_prune "$dir"
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}

# The last <bytes> of <file>, starting at a line boundary.
ctx_tail() {  # <file> <size> <bytes>
  if [ "$2" -gt "$3" ]; then
    tail -c "$3" "$1" 2>/dev/null | tail -n +2
  else
    cat "$1" 2>/dev/null
  fi
}

# Usage counts from the newest main-thread usage line of a Claude transcript,
# as one JSON object {model, input_tokens, usage_ts, usage_epoch, cwd,
# cache_kind, cache_epoch, seen_epoch}. cache_kind and cache_epoch describe the
# newest usage line that wrote to the prompt cache (5m when any of that write
# was the 5-minute kind, else 1h); seen_epoch is the time of the newest usage
# line or compaction. Every field is null when the transcript is missing or
# unreadable or holds neither in its last 32 MiB; a compaction after the newest
# usage line leaves only seen_epoch.
ctx_transcript_usage() {  # <transcript>
  local path=$1 size bytes last=
  if [ -n "$path" ] && [ -f "$path" ] && [ -r "$path" ]; then
    size=$(wc -c <"$path" 2>/dev/null | tr -d ' ')
    case "$size" in '' | *[!0-9]*) size=0 ;; esac
    for bytes in 262144 4194304 33554432; do
      last=$(ctx_tail "$path" "$size" "$bytes" | jq -R -c '
        fromjson? | select(type == "object")
        | if .type == "assistant" and .isSidechain != true and .isApiErrorMessage != true
             and (.message.model // "") != "<synthetic>" and (.message.usage | type) == "object" then
            .message.usage as $u
            | (($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0) + ($u.cache_read_input_tokens // 0)) as $t
            | if $t > 0 then {event: "usage", model: .message.model, input_tokens: $t, usage_ts: .timestamp, cwd: .cwd,
                write: (if ($u.cache_creation_input_tokens // 0) > 0 then
                    {ts: .timestamp, kind: (if ($u.cache_creation.ephemeral_5m_input_tokens // 0) > 0 then "5m"
                      elif ($u.cache_creation.ephemeral_1h_input_tokens // 0) > 0 then "1h" else null end)}
                  else null end)}
              else empty end
          elif .type == "system" and .subtype == "compact_boundary" then {event: "compact", usage_ts: .timestamp}
          else empty end' 2>/dev/null \
        | jq -s -c 'reduce .[] as $e (null; if $e.event == "compact" then $e else $e + {write: ($e.write // .write)} end)' 2>/dev/null)
      [ "${last:-null}" = null ] || break
      [ "$size" -gt "$bytes" ] || break
    done
  fi
  jq -n -c --argjson e "${last:-null}" '
    def epoch: if . == null then null else (try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) end;
    (if $e != null and $e.event == "usage" then $e else {} end) as $u
    | {model: ($u.model // null), input_tokens: ($u.input_tokens // null), usage_ts: ($u.usage_ts // null),
       usage_epoch: ($u.usage_ts | epoch), cwd: ($u.cwd // null), cache_kind: ($u.write.kind // null),
       cache_epoch: ($u.write.ts | epoch), seen_epoch: ($e.usage_ts | epoch)}' 2>/dev/null \
    || printf '%s\n' '{"model":null,"input_tokens":null,"usage_ts":null,"usage_epoch":null,"cwd":null,"cache_kind":null,"cache_epoch":null,"seen_epoch":null}'
}

cmd_statusline() {  # <state-dir>
  local state=${1:-} input model used rec sid
  input=$(cat)
  model=$(printf '%s' "$input" | jq -r '.model.display_name' 2>/dev/null)
  used=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty' 2>/dev/null)
  if [ -n "$used" ]; then
    printf '%s | ctx: %.0f%% used' "$model" "$used"
  else
    printf '%s' "$model"
  fi
  [ -n "$state" ] && [ -d "$state" ] || return 0
  rec=$(printf '%s' "$input" | jq -c '
    def num: if type == "number" then . else null end;
    def str: if type == "string" and . != "" then . else null end;
    (.context_window // {}) as $cw
    | ($cw.current_usage) as $u
    | {v: 1, source: "statusline",
       session_id: (.session_id | str),
       cwd: ((.cwd // .workspace.current_dir) | str),
       project_dir: (.workspace.project_dir | str),
       transcript_path: (.transcript_path | str),
       model: (.model.id | str),
       percent: ($cw.used_percentage | num),
       window: ($cw.context_window_size | num),
       input_tokens: (if ($u | type) == "object"
         then (($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0) + ($u.cache_read_input_tokens // 0))
         else null end),
       ts: (now | floor)}' 2>/dev/null) || return 0
  sid=$(printf '%s' "$rec" | jq -r '.session_id // empty' 2>/dev/null)
  ctx_session_ok "$sid" || return 0
  ctx_write "$state" "$sid.json" "$rec"
}

cmd_stop() {  # <state-dir>
  local state=${1:-} input part sid transcript usage rec
  input=$(cat)
  [ -n "$state" ] && [ -d "$state" ] || return 0
  part=$(printf '%s' "$input" | jq -c '
    def str: if type == "string" and . != "" then . else null end;
    def count: if type == "array" then length else null end;
    def short: if type == "string" and . != "" then .[0:200] else null end;
    def listed(f): if type == "array" then [.[0:50][] | if type == "object" then f else {} end] else null end;
    {session_id: (.session_id | str), cwd: (.cwd | str), transcript_path: (.transcript_path | str),
     background_tasks: (.background_tasks | count), session_crons: (.session_crons | count),
     background_task_list: (.background_tasks | listed({type: (.type | short), status: (.status | short),
       description: (.description | short), command: (.command | short)})),
     session_cron_list: (.session_crons | listed({schedule: (.schedule | short),
       recurring: (.recurring == true), loop: (.loop == true), prompt: (.prompt | short)}))}' 2>/dev/null) || return 0
  sid=$(printf '%s' "$part" | jq -r '.session_id // empty' 2>/dev/null)
  ctx_session_ok "$sid" || return 0
  transcript=$(printf '%s' "$part" | jq -r '.transcript_path // empty' 2>/dev/null)
  usage=$(ctx_transcript_usage "$transcript")
  rec=$(jq -n -c --argjson p "$part" --argjson u "$usage" --arg pd "${CLAUDE_PROJECT_DIR:-}" '
    {v: 1, source: "stop"} + $p
    + {project_dir: (if $pd == "" then null else $pd end), model: $u.model,
       input_tokens: $u.input_tokens, usage_ts: $u.usage_ts, ts: (now | floor)}' 2>/dev/null) || return 0
  ctx_write "$state" "$sid.stop.json" "$rec"
}

cmd_session() {  # <state-dir> <session-id>
  local state=${1:-} sid=${2:-} sl=null st=null f at path heard
  if [ -z "$state" ] || ! ctx_session_ok "$sid"; then usage; fi
  f="$state/ctx/$sid.json"
  [ -f "$f" ] && sl=$(jq -c 'select(type == "object")' "$f" 2>/dev/null) && [ -n "$sl" ] || sl=null
  f="$state/ctx/$sid.stop.json"
  [ -f "$f" ] && st=$(jq -c 'select(type == "object")' "$f" 2>/dev/null) && [ -n "$st" ] || st=null
  IFS=$'\t' read -r at path < <(jq -n -r --argjson sl "$sl" --argjson st "$st" '
    [([$sl.ts, $st.ts] | map(numbers | floor) | max // "-"), ($sl.transcript_path // $st.transcript_path // "-")]
    | map(tostring) | @tsv' 2>/dev/null)
  CONFIG=${FM_CONFIG_OVERRIDE:-${FM_HOME:-${state%/state}}/config}
  heard=$(ctx_newer_usage "$sid" "${at:--}" "${path:--}")
  jq -n -c --arg sid "$sid" --argjson sl "$sl" --argjson st "$st" --argjson u "${heard:-null}" \
    --argjson now "$(date +%s)" --argjson slack "$CTX_HOOK_SLACK" \
    --argjson small "$CTX_SMALL_WINDOW" --argjson large "$CTX_LARGE_WINDOW" "$CTX_GAUGE_JQ"'
    (if $sl == null and $st == null then null else gauge($sl; $st) end) as $hook
    | (if $hook == null then ($u.input_tokens // null) != null else outdates($u; $hook.ts; $slack) end) as $own
    | (if $own then from_transcript($u; $now)
       else ($hook // {source: null, percent: null, input_tokens: null, window: null, ts: null, window_inferred: false})
         + {cache_kind: null, cache_age_s: null} end)
    + {session_id: $sid, background_tasks: (if $own then null else ($st.background_tasks // null) end),
       stop_ts: ($st.ts // null),
       usage_epoch: (if $own then $u.usage_epoch
         else (try ($st.usage_ts | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) end)}'
}

cmd_task() {  # <state-dir> <task-id>
  local state=${1:-} id=${2:-} meta line wt='' real='' spawn='' sid=''
  case "$id" in '' | *[!A-Za-z0-9._-]*) usage ;; esac
  [ -n "$state" ] || usage
  meta="$state/$id.meta"
  if [ -f "$meta" ] && [ ! -L "$meta" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        worktree=*) wt=${line#*=} ;;
        spawn_gen=*) spawn=${line#*=} ;;
      esac
    done <"$meta"
  fi
  spawn=${spawn#s}
  spawn=${spawn%%.*}
  case "$spawn" in '' | *[!0-9]*) spawn=0 ;; esac
  [ -z "$wt" ] || real=$(cd -P -- "$wt" 2>/dev/null && pwd) || real=''
  if [ -n "$wt" ] && [ -d "$state/ctx" ]; then
    sid=$(find "$state/ctx" -maxdepth 1 -type f -name '*.json' ! -name '*.stop.json' -exec cat {} + 2>/dev/null \
      | jq -R -r -s --arg wt "$wt" --arg real "$real" --argjson since "$spawn" \
        --argjson small "$CTX_SMALL_WINDOW" --argjson large "$CTX_LARGE_WINDOW" "$CTX_GAUGE_JQ"'
        [split("\n")[] | fromjson? | select(type == "object" and .source == "statusline"
           and (.session_id | type) == "string" and (.ts // 0) >= $since)
         | select(any(.project_dir, .cwd; under($wt) or ($real != "" and under($real))))]
        | max_by(.ts) | .session_id // empty' 2>/dev/null)
  fi
  if ctx_session_ok "$sid"; then
    cmd_session "$state" "$sid"
  else
    printf '%s\n' '{"source":null,"percent":null,"input_tokens":null,"window":null,"ts":null,"window_inferred":false,"cache_kind":null,"cache_age_s":null,"session_id":null,"background_tasks":null,"stop_ts":null,"usage_epoch":null}'
  fi
}

# ---------------------------------------------------------------------------
# report

# The Claude config directories whose projects/ may hold this home's
# transcripts: the worker account pin, CLAUDE_CONFIG_DIR, ~/.claude, then each
# other ~/.claude-* account, since a reopened session may run under any of them.
ctx_claude_roots() {
  local acct='' r
  CTX_ROOTS=''
  [ -f "$CONFIG/claude-account" ] && IFS= read -r acct <"$CONFIG/claude-account"
  case "$acct" in /*) [ -d "$acct" ] || acct='' ;; *) acct='' ;; esac
  for r in "$acct" "${CLAUDE_CONFIG_DIR:-}" "$HOME/.claude" "$HOME"/.claude-*; do
    [ -n "$r" ] || continue
    case $'\n'"$CTX_ROOTS" in *$'\n'"$r"$'\n'*) continue ;; esac
    CTX_ROOTS="$CTX_ROOTS$r"$'\n'
  done
}

ctx_transcript_by_session() {  # <session-id>
  local root f
  ctx_session_ok "$1" || return 1
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    for f in "$root"/projects/*/"$1".jsonl; do
      [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
    done
  done <<<"$CTX_ROOTS"
  return 1
}

# The usage counts of a session's own transcript (ctx_transcript_usage), or
# null when it cannot be found or the records need no second reading: a
# transcript not written since the newer record, plus CTX_HOOK_SLACK, holds no
# later call. <record-ts> and <record-path> are "-" without a record.
ctx_newer_usage() {  # <session-id> <record-ts> <record-path>
  local path=$3 m
  case "$path" in /*.jsonl) [ -f "$path" ] || path='' ;; *) path='' ;; esac
  if [ -z "$path" ]; then
    ctx_claude_roots
    path=$(ctx_transcript_by_session "$1") || { printf 'null\n'; return 0; }
  fi
  case "$2" in
    '' | *[!0-9]*) ;;
    *)
      m=$(ctx_mtime "$path")
      case "$m" in '' | *[!0-9]*) m=0 ;; esac
      [ "$m" -gt $(($2 + CTX_HOOK_SLACK)) ] || { printf 'null\n'; return 0; }
      ;;
  esac
  ctx_transcript_usage "$path"
}

# The newest transcript in <dir>'s Claude project directory written at or
# after <since>; Claude names that directory after the launch path with every
# non-alphanumeric character replaced by "-".
ctx_transcript_by_dir() {  # <dir> <since-epoch>
  local slug root c cm f m
  slug=$(printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g')
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    f='' m=-1
    for c in "$root/projects/$slug"/*.jsonl; do
      [ -f "$c" ] || continue
      cm=$(ctx_mtime "$c")
      case "$cm" in '' | *[!0-9]*) continue ;; esac
      [ "$cm" -gt "$m" ] && { f=$c; m=$cm; }
    done
    [ -n "$f" ] && [ "$m" -ge "$2" ] || continue
    printf '%s\n' "$f"
    return 0
  done <<<"$CTX_ROOTS"
  return 1
}

# Every task meta as one JSON array, parsed in-process. A missing spawn_gen
# reads as spawn 0.
ctx_metas_json() {
  local here=$PWD m id line wt kind harness home remote spawn real
  for m in "$STATE"/*.meta; do
    [ -f "$m" ] || continue
    id=${m##*/}
    id=${id%.meta}
    wt='' kind='' harness='' home='' remote='' spawn='' real=''
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        worktree=*) wt=${line#*=} ;;
        kind=*) kind=${line#*=} ;;
        harness=*) harness=${line#*=} ;;
        home=*) home=${line#*=} ;;
        remote_host=*) remote=${line#*=} ;;
        spawn_gen=*) spawn=${line#*=} ;;
      esac
    done <"$m"
    spawn=${spawn#s}
    spawn=${spawn%%.*}
    case "$spawn" in '' | *[!0-9]*) spawn=0 ;; esac
    if [ -n "$wt" ] && cd -P -- "$wt" 2>/dev/null; then
      real=$PWD
      cd -- "$here" || return 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "${kind:--}" "${harness:--}" "${wt:--}" \
      "${real:--}" "${home:--}" "${remote:--}" "$spawn"
  done | jq -R -s -c '
    split("\n") | map(select(length > 0) | split("\t") | map(if . == "-" then null else . end)
      | {id: .[0], kind: (.[1] // "ship"), harness: .[2], worktree: .[3], worktree_real: .[4],
         home: .[5], remote: .[6], spawn: (.[7] | tonumber)})'
}

# The per-session resolution rule from the header, shared by report, session,
# and task: the newer of the two records wins, and a stop count is sized by the
# session's own statusline window or the one inferable window. Callers pass
# $small and $large. under($root) is the task mapping test: a directory at or
# below a task's worktree.
# shellcheck disable=SC2016 # a jq program: jq expands its own variables
CTX_GAUGE_JQ='
    def under($root): $root != null and . != null and (. == $root or startswith($root + "/"));
    def gauge($sl; $st):
      (if $sl != null and ($st == null or $sl.ts >= $st.ts) then
         {source: "statusline", percent: $sl.percent, input_tokens: $sl.input_tokens, window: $sl.window, ts: $sl.ts}
       else
         {source: "stop", percent: null, input_tokens: $st.input_tokens, window: ($sl.window // null), ts: $st.ts}
       end)
      | if .window == null and .input_tokens != null and .input_tokens > $small
        then .window = $large | .window_inferred = true else .window_inferred = false end
      | if .percent == null and .input_tokens != null and .window != null and .window > 0
        then .percent = (.input_tokens * 100 / .window) else . end;
    def from_transcript($u; $now):
      {source: "transcript", percent: null, input_tokens: $u.input_tokens, window: null, ts: $u.seen_epoch,
       window_inferred: false, cache_kind: $u.cache_kind,
       cache_age_s: (if $u.cache_epoch == null then null else ([$now - $u.cache_epoch, 0] | max) end)}
      | if .input_tokens != null and .input_tokens > $small
        then .window = $large | .window_inferred = true | .percent = (.input_tokens * 100 / .window) else . end;
    def outdates($u; $record_ts; $slack):
      $u != null and $u.seen_epoch != null and $u.seen_epoch > (($record_ts // 0) + $slack);'

# One JSON row per session the report shows, plus one "fallback" row for the
# primary and for every local Claude task that no record maps to.
ctx_rows() {  # <metas-json> <primary-session> <now> <all>
  local recs=
  if [ -d "$STATE/ctx" ]; then
    recs=$(find "$STATE/ctx" -maxdepth 1 -type f -name '*.json' -exec cat {} + 2>/dev/null \
      | jq -R -c 'fromjson? | select(type == "object" and (.session_id | type) == "string")' | jq -s -c .)
  fi
  jq -n -c --argjson metas "$1" --argjson recs "${recs:-[]}" --arg primary "$2" \
    --argjson now "$3" --argjson all "$4" --argjson small "$CTX_SMALL_WINDOW" \
    --argjson large "$CTX_LARGE_WINDOW" --argjson recent "$CTX_UNMAPPED_WINDOW" "$CTX_GAUGE_JQ"'
    def owner($dirs):
      [$metas[] | . as $m | select(any($dirs[]; under($m.worktree) or under($m.worktree_real)))]
      | max_by(.spawn);
    ($recs | group_by(.session_id) | map(
      . as $g
      | ([$g[] | select(.source == "statusline")] | max_by(.ts)) as $sl
      | ([$g[] | select(.source == "stop")] | max_by(.ts)) as $st
      | ([$sl.project_dir, $st.project_dir, $sl.cwd, $st.cwd] | map(select(. != null))) as $dirs
      | (if $g[0].session_id == $primary and $primary != "" then null else owner($dirs) end) as $m
      | gauge($sl; $st)
      + {session_id: $g[0].session_id,
         map: (if $g[0].session_id == $primary and $primary != "" then "primary" elif $m != null then $m.id else "unmapped" end),
         kind: (if $g[0].session_id == $primary and $primary != "" then "primary" elif $m != null then $m.kind else "unmapped" end),
         home: ($m.home // null), worktree: ($m.worktree // null),
         cwd: ([$sl.cwd, $st.cwd] | map(select(. != null)) | first // null),
         transcript_path: ($sl.transcript_path // $st.transcript_path // null),
         model: ($sl.model // $st.model // null),
         background_tasks: ($st.background_tasks // null), session_crons: ($st.session_crons // null),
         fallback: null}
    )) as $sessions
    | ($sessions | map(select(.kind != "primary" and .kind != "unmapped")) | group_by(.map)
       | map(max_by(.ts) | .session_id)) as $current
    | ($sessions | map(
        .current = (.kind == "primary" or (.session_id as $s | $current | index($s)) != null)
        | select($all or .current or (.kind == "unmapped" and ($now - .ts) <= $recent))
      )) as $shown
    | ($shown | map(.map)) as $mapped
    | (if $primary != "" and ($mapped | index("primary")) == null then
         [{session_id: $primary, map: "primary", kind: "primary", current: true, fallback: {by: "session", session: $primary}}]
       else [] end)
      + [$metas[] | select((.harness // "") | startswith("claude")) | select(.remote == null)
         | . as $m | select(($mapped | index($m.id)) == null)
         | (.worktree != null and any($metas[]; .id != $m.id and .spawn > $m.spawn
             and (.worktree == $m.worktree or (.worktree_real != null and .worktree_real == $m.worktree_real)))) as $reused
         | {session_id: null, map: .id, kind: .kind, home: .home, worktree: .worktree, current: ($reused | not),
            fallback: {by: (if $reused then "none" elif .kind == "secondmate" and .home != null then "home" else "dir" end),
              home: .home, worktree: .worktree, worktree_real: .worktree_real, spawn: .spawn}}]
      + $shown
    | .[]'
}

# Resolve a fallback row from its own transcript, and add busy-state.
ctx_finish_row() {  # <row-json> <now>
  local row=$1 now=$2 by session home wt real since id kind current sid='' transcript='' usage=null dir busy
  local rsid at path heard=null
  IFS=$'\t' read -r by session home wt real since id kind current < <(printf '%s' "$row" | jq -r '
    [(.fallback.by // "-"), (.fallback.session // "-"), (.fallback.home // "-"), (.fallback.worktree // "-"),
     (.fallback.worktree_real // "-"), (.fallback.spawn // 0), .map, .kind, .current] | map(tostring) | @tsv')
  case "$by" in
    session)
      sid=$session
      transcript=$(ctx_transcript_by_session "$sid") || transcript=''
      ;;
    home | dir)
      if [ "$by" = home ]; then
        sid=$(head -n 1 "$home/state/.lock-session" 2>/dev/null)
        ctx_session_ok "$sid" || sid=''
        [ -z "$sid" ] || transcript=$(ctx_transcript_by_session "$sid") || transcript=''
      fi
      if [ -z "$transcript" ]; then
        for dir in "$wt" "$real"; do
          [ "$dir" != - ] || continue
          transcript=$(ctx_transcript_by_dir "$dir" "$since") && break
          transcript=''
        done
        [ -z "$transcript" ] || { sid=${transcript##*/}; sid=${sid%.jsonl}; }
      fi
      ;;
    -)
      IFS=$'\t' read -r rsid at path < <(printf '%s' "$row" | jq -r '
        [.session_id, (.ts // 0 | floor), (.transcript_path // "-")] | map(tostring) | @tsv')
      heard=$(ctx_newer_usage "$rsid" "$at" "$path")
      ;;
  esac
  [ -z "$transcript" ] || usage=$(ctx_transcript_usage "$transcript")
  case "$kind" in
    primary) busy='unknown no-record' ;;
    unmapped) busy='unknown unmapped' ;;
    *)
      if [ "$current" != true ]; then
        busy='unknown superseded'
      else
        busy=$(fm_busy_classify_meta "$STATE/$id.meta" "$id" "$STATE" 2>/dev/null) || busy=''
        [ -n "$busy" ] || busy='unknown classify-failed'
      fi
      ;;
  esac
  printf '%s' "$row" | jq -c --argjson u "$usage" --arg tp "$transcript" --arg sid "$sid" \
    --arg busy "$busy" --argjson now "$now" --argjson small "$CTX_SMALL_WINDOW" --argjson large "$CTX_LARGE_WINDOW" \
    --argjson heard "${heard:-null}" --argjson slack "$CTX_HOOK_SLACK" "$CTX_GAUGE_JQ"'
    (if .fallback != null then
       . + {source: (if $tp == "" then "none" else "transcript" end),
            session_id: (if $sid == "" then .session_id else $sid end),
            transcript_path: (if $tp == "" then null else $tp end),
            input_tokens: ($u.input_tokens // null), model: ($u.model // null),
            cwd: ($u.cwd // null), ts: ($u.usage_epoch // null), percent: null, window: null,
            window_inferred: false, background_tasks: null, session_crons: null, cache_kind: ($u.cache_kind // null),
            cache_age_s: (if $u.cache_epoch == null then null else ([$now - $u.cache_epoch, 0] | max) end)}
       | if .input_tokens != null and .input_tokens > $small
         then .window = $large | .window_inferred = true | .percent = (.input_tokens * 100 / .window) else . end
     elif outdates($heard; .ts; $slack) then
       . + from_transcript($heard; $now) + {background_tasks: null, session_crons: null}
     else . end)
    | .cache_kind //= null | .cache_age_s //= null
    | del(.fallback)
    | .busy = $busy
    | .age_s = (if .ts == null then null else ($now - .ts) end)'
}

ctx_table() {
  jq -r -s '
    def unk: if . == null then "unknown" else tostring end;
    def age: if . == null then "unknown"
      elif . < 120 then "\(. | floor)s" elif . < 7200 then "\(. / 60 | floor)m"
      elif . < 172800 then "\(. / 3600 | floor)h" else "\(. / 86400 | floor)d" end;
    def mark: if .window_inferred then "~" else "" end;
    ([["SESSION", "MAP", "KIND", "PCT", "WINDOW", "TOKENS", "BG", "BUSY", "AGE", "SOURCE"]]
     + map([(.session_id // "unknown" | .[0:8]), .map, .kind,
       (if .percent == null then "unknown" else "\(.percent + 0.5 | floor)%\(mark)" end),
       (if .window == null then "unknown" else "\(.window)\(mark)" end),
       (.input_tokens | unk), (.background_tasks | unk), .busy, (.age_s | age), .source])) as $rows
    | [range(0; 10) as $i | $rows | map(.[$i] | length) | max] as $w
    | $rows[] | [range(0; 10) as $i | .[$i] + " " * ($w[$i] - (.[$i] | length))] | join("  ") | sub(" +$"; "")'
}

cmd_report() {
  local json=0 all=false now primary metas rows row n i
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --all) all=true ;;
      -h | --help) help_text; exit 0 ;;
      *) usage ;;
    esac
    shift
  done
  FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
  FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
  # shellcheck source=bin/fm-tmux-lib.sh
  . "$SCRIPT_DIR/fm-tmux-lib.sh"
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-busy-lib.sh
  . "$SCRIPT_DIR/fm-busy-lib.sh"
  now=$(date +%s)
  primary=$(head -n 1 "$STATE/.lock-session" 2>/dev/null)
  ctx_session_ok "$primary" || primary=
  ctx_claude_roots
  metas=$(ctx_metas_json)
  rows=$(ctx_rows "${metas:-[]}" "$primary" "$now" "$all") || { echo "fm-ctx-gauge: could not read the gauge records" >&2; exit 1; }
  # Each row reads a transcript tail and a busy record; four at a time.
  work=$(mktemp -d "${TMPDIR:-/tmp}/fm-ctx-gauge.XXXXXX") || exit 1
  trap 'rm -rf "$work"' EXIT
  n=0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n=$((n + 1))
    ctx_finish_row "$row" "$now" >"$work/$n" &
    [ $((n % 4)) -ne 0 ] || wait
  done <<<"$rows"
  wait
  i=0
  while [ "$i" -lt "$n" ]; do
    i=$((i + 1))
    cat "$work/$i"
    printf '\n'
  done >"$work/rows"
  if [ "$json" -eq 1 ]; then
    # grep exits 1 when there are no rows; that is an empty report, not a failure.
    grep -v '^$' "$work/rows" || [ $? -eq 1 ]
  else
    grep -v '^$' "$work/rows" | ctx_table
  fi
}

case "${1:-}" in
  statusline) shift; cmd_statusline "$@"; exit 0 ;;
  stop) shift; cmd_stop "$@"; exit 0 ;;
  session) shift; cmd_session "$@" ;;
  task) shift; cmd_task "$@" ;;
  report) shift; cmd_report "$@" ;;
  -h | --help) help_text ;;
  *) usage ;;
esac
