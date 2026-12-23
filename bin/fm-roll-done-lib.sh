# shellcheck shell=bash
# fm-roll-done-lib.sh - what a home's own session did since its last context
# roll, and what its /stow pass would otherwise look up, read from records only.
# bin/fm-roll-facts.sh prints both blocks for a second mate and for this home's
# own session (the primary, or a leader rolling itself); a crewmate or scout
# gets neither. Functions only, with no side effect when sourced; they change
# nothing.
#
# The session's records, as the callers name them:
#   <home>       the session's own operational home
#   <home-state> <data> <config>  that home's state/, data/ and config/
#   <work>       the session's working copy
#   <up-state> <up-id>  where the session is supervised: the parent home's state
#                directory and the session's task id there; empty for a main
#                session.
#
# Since (this header owns the rule): the start of the newest roll of this
# session that dropped its conversation (outcome restarted or cleared, or a
# passed successor check), read from the home's own state/rollover/audit.log
# (id primary) and the supervising home's (the task id). With none, the last
# FM_ROLL_DONE_WINDOW_SECS (259200, 72 hours).
#
# Done since (fm_roll_done_block), newest first, each list capped:
#   - captain calls answered: card_answered events of state/ask-records, and
#     closed captain-held items whose newest resolution record carries the
#     captain's answer (reconciled, forge-closed, and forge-released records
#     carry evidence instead). An answer that released a task which is still
#     open is not listed, because its record carries no time;
#   - work items closed: Done rows of data/backlog.md and data/done-archive.md.
#     Those rows carry a date only, so every item closed on the day of the last
#     roll is listed, some possibly closed before it. A backend other than
#     markdown is not read;
#   - done and resolved status events with an [at=] time, from the home's status
#     logs, its archived ones (data/<task>/status*.log), and the session's own
#     log in the supervising home;
#   - notes and replies handled: captain notes received since and handled,
#     replies this home published, steering messages from the supervising home,
#     and pending replies resolved. A decision log of its own does not exist:
#     decisions are the resolution records and resolved events above;
#   - commits: what landed on local main (by the reflog, else by commit date)
#     and local branches with newer commits not on it, in the working copy, the
#     home, and each repository under <home>/projects.
# An absolute path a line names that no longer exists is printed without its
# leading slash, because the primary's gate refuses a pointer document that
# names a missing one.
#
# For /stow (fm_roll_stow_block): the home's open backlog items (in flight,
# held for the captain, queued), where durable knowledge goes (AGENTS.md section
# 6), and bin/fm-startup-memory-budget.sh report. The knowledge destinations and
# the report come first and are never shortened.
#
# Size (fm_roll_home_blocks): one tool result shows 30000 characters, so the two
# blocks get what the facts before them leave under FM_ROLL_FACTS_MAX_BYTES. The
# lists of a block share its bytes, and a shortened list says how many more there
# are and where to see them.
#
# Needs the status readers (bin/fm-classify-lib.sh), fm_pending_reply_dir and
# fm_pending_reply_get (bin/fm-pending-reply-lib.sh), fm_task_inbox_body
# (bin/fm-task-inbox-lib.sh), and jq from the caller.

FM_ROLL_DONE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$FM_ROLL_DONE_LIB_DIR/fm-tasks-axi-lib.sh"
FM_ROLL_DONE_WINDOW_SECS=259200
# The whole facts result, and the most and the least each block may take of it.
FM_ROLL_FACTS_MAX_BYTES=28000
FM_ROLL_DONE_MAX_BYTES=12000
FM_ROLL_DONE_MIN_BYTES=3000
FM_ROLL_STOW_MAX_BYTES=5000
FM_ROLL_STOW_MIN_BYTES=2500

fm_roll_iso() {  # <epoch>
  date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

# The local date, which is how tasks-axi stamps a closed item.
fm_roll_day() {  # <epoch>
  date -r "$1" +%Y-%m-%d 2>/dev/null || date -d "@$1" +%Y-%m-%d
}

# A list for fm_roll_fit: stdin's non-blank lines under <title>, at most <cap>
# of them (0 for no cap), and <rest>, where to see those left out. A line that is
# already indented is kept as it is.
fm_roll_list() {  # <title> <cap> <rest>
  printf 'L\t%s\t%s\t%s\n' "$1" "$2" "$3"
  awk 'NF { print "I\t" (/^ / ? $0 : "    " substr($0, 1, 200)) }'
}

# A line fm_roll_fit prints as it is.
fm_roll_line() {  # <text>
  printf 'T\t%s\n' "$1"
}

# The lists and lines on stdin in at most <max-bytes> bytes. Every list keeps its
# title; the items share what is left, a short list giving its spare share to the
# long ones.
fm_roll_fit() {  # <max-bytes>
  LC_ALL=C awk -F'\t' -v max="$1" '
    BEGIN { left = max }
    $1 == "L" { n++; title[n] = $2; cap[n] = $3 + 0; rest[n] = $4; open++; left -= length($2) + length($4) + 40; next }
    $1 == "T" { n++; text[n] = substr($0, 3); left -= length(text[n]) + 1; next }
    $1 == "I" && n {
      total[n]++
      if (!cap[n] || total[n] <= cap[n]) { item[n, ++kept[n]] = substr($0, 3); want[n] += length($0) - 1 }
    }
    END {
      do {
        moved = 0
        share = open ? int(left / open) : 0
        for (i = 1; i <= n; i++)
          if ((i in title) && !(i in room) && want[i] + 0 <= share) { room[i] = want[i] + 0; left -= room[i]; open--; moved = 1 }
      } while (moved && open)
      share = open ? int(left / open) : 0
      for (i = 1; i <= n; i++) {
        if (i in text) { print text[i]; continue }
        if (!total[i]) { print "  " title[i] ": none"; continue }
        print "  " title[i] ":"
        limit = (i in room) ? room[i] : share
        used = 0; shown = 0
        for (j = 1; j <= kept[i]; j++) {
          used += length(item[i, j]) + 1
          if (used > limit) break
          print item[i, j]
          shown++
        }
        if (shown < total[i]) print "    ... and " (total[i] - shown) " more: " rest[i]
      }
    }'
}

# stdin with each absolute path that no longer exists written without its
# leading slash. A path starts a line or follows a space, quote, backtick, ( or <,
# as the primary's gate reads them (bin/fm-primary-control.sh handoff_paths).
fm_roll_live_paths() {
  local line rest out match head path bare re
  re="(^|[[:space:]\`\"(<'])(/[^[:space:]\`\"()<>']+)"
  while IFS= read -r line || [ -n "$line" ]; do
    out='' rest=$line
    while [[ $rest =~ $re ]]; do
      match=${BASH_REMATCH[0]}
      path=${BASH_REMATCH[2]}
      head=${rest%%"$match"*}
      rest=${rest#*"$match"}
      bare=$path
      while :; do
        case "$bare" in *[.,:\;!?]) bare=${bare%?} ;; *) break ;; esac
      done
      [ -e "$bare" ] || path=${path#/}
      out="$out$head${BASH_REMATCH[1]}$path"
    done
    printf '%s\n' "$out$rest"
  done
}

# "<start-epoch><TAB><pointer document>" of the newest roll of <id> in <state>'s
# audit log that dropped its conversation; nothing when there is none.
fm_roll_last_in() {  # <state-dir> <id>
  [ -f "$1/rollover/audit.log" ] || return 0
  awk -v id=" id=$2 " '
    {
      cut = index($0, " handoff=")
      head = cut ? substr($0, 1, cut - 1) : $0
      if (index(head " ", id) == 0) next
      if (head !~ / outcome=(restarted|cleared) / && head !~ / verify=pass /) next
      if (!match(head, /^ts=[0-9]+/)) next
      ts = substr(head, 4, RLENGTH - 3) + 0
      secs = 0
      if (match(head, / secs=[0-9]+/)) secs = substr(head, RSTART + 6, RLENGTH - 6) + 0
      start = ts - secs
      if (start <= best) next
      best = start
      note = ""
      if (cut) {
        note = substr($0, cut + 9)
        if (match(note, / [a-z_]+=/)) note = substr(note, 1, RSTART - 1)
      }
    }
    END { if (best) printf "%d\t%s\n", best, note }' "$1/rollover/audit.log"
}

# Sets FM_ROLL_SINCE, FM_ROLL_SINCE_NOTE, and FM_ROLL_SINCE_ROLLED (1 when a
# roll was found).
fm_roll_since() {  # <now> <home-state> <up-state> <up-id>
  local newest
  newest=$({
    fm_roll_last_in "$2" primary
    [ -z "$4" ] || fm_roll_last_in "$3" "$4"
  } | sort -t"$(printf '\t')" -k1,1n | tail -n 1)
  if [ -n "$newest" ]; then
    FM_ROLL_SINCE=${newest%%$'\t'*} FM_ROLL_SINCE_NOTE=${newest#*$'\t'} FM_ROLL_SINCE_ROLLED=1
  else
    FM_ROLL_SINCE=$(($1 - FM_ROLL_DONE_WINDOW_SECS)) FM_ROLL_SINCE_NOTE='' FM_ROLL_SINCE_ROLLED=0
  fi
}

# "D<TAB>date<TAB>item" for each Done item closed on or after <day>, and
# "C<TAB>date<TAB>answer" for each of them the captain answered. A newer
# resolution record is written above an older one, so the first one in the body
# is the one that stands.
fm_roll_closed_items() {  # <data-dir> <day>
  local f
  local -a files=()
  for f in "$1/backlog.md" "$1/done-archive.md"; do
    [ ! -f "$f" ] || files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  awk -v day="$2" '
    function flush(   answer) {
      if (id != "" && date >= day && !(id in seen)) {
        seen[id] = 1
        printf "D\t%s\t%s (%s %s)\n", date, title, verb, date
        if (rec && mode !~ /^(reconciled|forge-closed|forge-released)$/) {
          answer = (sel != "" ? sel : first)
          printf "C\t%s\t%s: %s%s\n", date, id, answer, (mode != "" ? " (" mode ")" : "")
        }
      }
      id = ""; rec = 0; older = 0; sel = ""; first = ""; mode = ""; want = 0
    }
    FNR == 1 { flush(); sec = "" }
    /^## / { flush(); sec = $0; next }
    /^- \[/ {
      flush()
      if (sec !~ /^## (Done|Archived)/ || substr($0, 1, 5) != "- [x]") next
      line = substr($0, 7)
      if (!match(line, /\((done|merged|reported) [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/)) next
      title = substr(line, 1, RSTART - 1)
      sub(/[[:space:]]+$/, "", title)
      split(substr(line, RSTART + 1, RLENGTH - 2), stamp, " ")
      verb = stamp[1]; date = stamp[2]
      id = title; sub(/ - .*/, "", id)
      next
    }
    /^- / { flush(); next }
    id != "" {
      t = $0; sub(/^[[:space:]]+/, "", t)
      if (t ~ /^Resolution recorded by fm-(captain|decision)-hold\.$/) { if (rec) older = 1; rec = 1 }
      else if (older) next
      else if (rec && t ~ /^Resolution mode: /) mode = substr(t, 18)
      else if (rec && t ~ /^Selected answer: /) sel = substr(t, 18)
      else if (rec && t == "Captain decision:") want = 1
      else if (want && t != "") { first = t; want = 0 }
    }
    END { flush() }' "${files[@]}"
}

# Card answers recorded since <since> (bin/fm-captain-ask.sh records).
fm_roll_card_answers() {  # <home-state> <since> <minutes>
  local events record
  [ -d "$1/ask-records" ] || return 0
  find "$1/ask-records" -maxdepth 1 -name 'ask-*.events' -mmin "-$3" 2>/dev/null | sort -r \
    | while IFS= read -r events; do
      record=${events%.events}.json
      [ -f "$record" ] || continue
      jq -r --argjson since "$2" --slurpfile record "$record" '
        select(.event == "card_answered" and ((.at // "" | fromdateiso8601?) // 0) >= $since)
        | . as $a | $record[0] as $r
        | "\($a.key)=\($a.value): \($r.title) - \([$r.cards[]? | select(.key == $a.key) | .question] | first // "")"
        | gsub("\\s+"; " ")' "$events" 2>/dev/null
    done
}

# "<task>: <event>" for the done and resolved status events since <since>,
# newest first.
fm_roll_status_events() {  # <since> <status-file>...
  local since=$1 at file line task shown
  shift
  [ "$#" -gt 0 ] || return 0
  awk -v since="$since" '
    /^[[:space:]]*(done|resolved)([^A-Za-z_-]|$)/ {
      head = $0; sub(/:.*/, "", head)
      if (match(head, /\[at=[0-9]+\]/)) {
        at = substr(head, RSTART + 4, RLENGTH - 5) + 0
        if (at >= since) printf "%d\t%s\t%s\n", at, FILENAME, $0
      }
    }' "$@" 2>/dev/null \
    | sort -t"$(printf '\t')" -k1,1nr \
    | while IFS=$'\t' read -r at file line; do
      _fm_status_at_epoch "$line" at || continue
      case "$file" in
        */status.log|*/status.[0-9]*.log) task=${file%/*} task=${task##*/} ;;
        *) task=${file##*/} task=${task%.status} ;;
      esac
      _fm_status_unstamped "$line" shown
      printf '%s: %s\n' "$task" "$shown"
    done
}

# The first non-blank body line of a record whose header ends at a "--" line.
fm_roll_first_body_line() {  # <record>
  awk 'found && NF { print; exit } /^--$/ { found = 1 }' "$1"
}

# 0 when the record's header carries an at= time at or after <since-iso>.
fm_roll_record_since() {  # <record> <since-iso>
  local at
  at=$(sed -n '/^--$/q;s/^at=//p' "$1" | sed -n '1p')
  [ -n "$at" ] && [[ ! $at < $2 ]]
}

# Notes and replies this session has already dealt with since <since>.
fm_roll_handled() {  # <home-state> <up-state> <up-id> <since> <minutes>
  local iso f body name task summary
  iso=$(fm_roll_iso "$4")
  if [ -d "$1/inbox/handled" ]; then
    find "$1/inbox/handled" -maxdepth 1 -name '*.note' -mmin "-$5" 2>/dev/null | sort -r \
      | while IFS= read -r f; do
        fm_roll_record_since "$f" "$iso" || continue
        name=${f##*/}
        printf 'captain note %s: %s\n' "${name%.note}" "$(fm_roll_first_body_line "$f")"
      done
  fi
  if [ -d "$1/inbox/.replies" ]; then
    find "$1/inbox/.replies" -maxdepth 1 -type f ! -name '.*' -mmin "-$5" 2>/dev/null | sort -r \
      | while IFS= read -r f; do
        fm_roll_record_since "$f" "$iso" || continue
        printf 'you replied to note %s: %s\n' "${f##*/}" "$(fm_roll_first_body_line "$f")"
      done
  fi
  if [ -n "$3" ] && [ -d "$2/$3.inbox/handled" ]; then
    find "$2/$3.inbox/handled" -maxdepth 1 -name '*.msg' -mmin "-$5" 2>/dev/null | sort -r \
      | while IFS= read -r f; do
        fm_roll_record_since "$f" "$iso" || continue
        body=$(fm_task_inbox_body "$f" 2>/dev/null)
        case "$body" in *'Context rollover: your session has passed'*) continue ;; esac
        printf 'message from your supervisor, handled: %s\n' "$(printf '%s\n' "$body" | sed -n '/./{p;q;}')"
      done
  fi
  fm_roll_resolved_replies "$1" "$4" | while IFS=$'\t' read -r task summary; do
    printf '%s answered your request: %s\n' "$task" "$summary"
  done
  [ -z "$3" ] || fm_roll_resolved_replies "$2" "$4" | while IFS=$'\t' read -r task summary; do
    [ "$task" != "$3" ] || printf 'you answered your supervisor: %s\n' "$summary"
  done
}

# "<task><TAB><request>" for each pending reply of <state> resolved since <since>.
fm_roll_resolved_replies() {  # <state-dir> <since>
  local f epoch
  for f in "$(fm_pending_reply_dir "$1")"/*; do
    [ -f "$f" ] || continue
    [ "$(fm_pending_reply_get "$f" phase)" = resolved ] || continue
    epoch=$(fm_pending_reply_get "$f" resolved_epoch)
    case "$epoch" in ''|*[!0-9]*) continue ;; esac
    [ "$epoch" -ge "$2" ] || continue
    printf '%s\t%s\n' "$(fm_pending_reply_get "$f" task_id)" "$(fm_pending_reply_get "$f" request_summary)"
  done
}

# The git directory <repo> shares with its linked worktrees.
fm_roll_common_dir() {  # <repo>
  local dir
  dir=$(git -C "$1" rev-parse --git-common-dir 2>/dev/null) || return 1
  case "$dir" in /*) ;; *) dir=$1/$dir ;; esac
  (cd "$dir" 2>/dev/null && pwd -P)
}

# What landed on <repo>'s local main since <since>, and its local branches with
# newer commits not on main. Prints nothing when there is neither.
fm_roll_repo_commits() {  # <repo> <label> <since>
  local r=$1 label=$2 since=$3 main='' b old n list name when ahead shown=0 more=0 branches=''
  for b in main master; do
    git -C "$r" rev-parse -q --verify "refs/heads/$b^{commit}" >/dev/null 2>&1 && { main=$b; break; }
  done
  [ -n "$main" ] || return 0
  old=$(git -C "$r" rev-parse --verify "$main@{@$since}" 2>&1) || old=''
  case "$old" in
    ''|*[!0-9a-f]*)  # the reflog does not reach back that far: go by commit dates
      n=$(git -C "$r" rev-list --count --since="@$since" "$main" 2>/dev/null)
      list=$(git -C "$r" log --since="@$since" --format='%h %s' -n 6 "$main" -- 2>/dev/null)
      ;;
    *)
      n=$(git -C "$r" rev-list --count "$old..$main" 2>/dev/null)
      list=$(git -C "$r" log --format='%h %s' -n 6 "$old..$main" -- 2>/dev/null)
      ;;
  esac
  while IFS=$'\t' read -r name when; do
    [ "${when:-0}" -ge "$since" ] || break
    [ "$name" != "$main" ] || continue
    ahead=$(git -C "$r" rev-list --count "$main..refs/heads/$name" -- 2>/dev/null)
    [ "${ahead:-0}" -gt 0 ] || continue
    if [ "$shown" -ge 5 ]; then more=$((more + 1)); continue; fi
    shown=$((shown + 1))
    branches="$branches      $name ($ahead not on $main, newest: $(git -C "$r" log -n 1 --format='%h %s' "refs/heads/$name" -- 2>/dev/null))"$'\n'
  done < <(git -C "$r" for-each-ref --sort=-committerdate --format='%(refname:short)%09%(committerdate:unix)' refs/heads 2>/dev/null)
  if [ "${n:-0}" -gt 0 ]; then
    printf '    %s, landed on local %s (%s, from any source):\n' "$label" "$main" "$n"
    printf '%s\n' "$list" | awk 'NF { print "      " substr($0, 1, 160) }'
    [ "$n" -le 6 ] || printf '      ... and %s more\n' "$((n - 6))"
  fi
  if [ -n "$branches" ]; then
    printf '    %s, branches with newer commits:\n' "$label"
    printf '%s' "$branches" | awk '{ print substr($0, 1, 180) }'
    [ "$more" -eq 0 ] || printf '      ... and %s more\n' "$more"
  fi
}

fm_roll_commits() {  # <since> <home> <work>
  local since=$1 home=$2 work=$3 repo label dir seen=$'\n' out='' one
  local -a repos=()
  [ -z "$work" ] || repos+=("$work")
  [ -z "$home" ] || repos+=("$home")
  if [ -n "$home" ]; then
    for repo in "$home"/projects/*; do
      [ ! -d "$repo" ] || repos+=("$repo")
    done
  fi
  [ "${#repos[@]}" -gt 0 ] || return 0
  for repo in "${repos[@]}"; do
    git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || continue
    dir=$(fm_roll_common_dir "$repo") || continue
    case "$seen" in *$'\n'"$dir"$'\n'*) continue ;; esac
    seen="$seen$dir"$'\n'
    case "$repo" in
      "$work") label="your working copy (${repo##*/})" ;;
      "$home") label="your home (${repo##*/})" ;;
      *) label="projects/${repo##*/}" ;;
    esac
    one=$(fm_roll_repo_commits "$repo" "$label" "$since")
    [ -z "$one" ] || out="$out$one"$'\n'
  done
  printf '%s' "$out"
}

# The answered captain calls, closed work items, status events, handled
# messages, and commits since the last roll.
fm_roll_done_block() {  # <max-bytes> <home> <home-state> <data> <work> <up-state> <up-id>
  fm_roll_done_lines "$@" | fm_roll_live_paths
}

fm_roll_done_lines() {  # <max-bytes> <home> <home-state> <data> <work> <up-state> <up-id>
  local max=$1 home=$2 state=$3 data=$4 work=$5 up_state=$6 up_id=$7 now minutes day backend closed head f
  local -a logs=()
  now=$(date +%s)
  fm_roll_since "$now" "$state" "$up_state" "$up_id"
  minutes=$(((now - FM_ROLL_SINCE) / 60 + 2))
  day=$(fm_roll_day "$FM_ROLL_SINCE")
  if [ "$FM_ROLL_SINCE_ROLLED" = 1 ]; then
    head="done since the last roll (since $(fm_roll_iso "$FM_ROLL_SINCE"), when your last roll began${FM_ROLL_SINCE_NOTE:+; its note: $FM_ROLL_SINCE_NOTE}):"
  else
    head="done since the last roll (no previous roll on record for this session, so the last $((FM_ROLL_DONE_WINDOW_SECS / 3600)) hours, since $(fm_roll_iso "$FM_ROLL_SINCE")):"
  fi
  printf '%s\n' "$head"

  closed=$(fm_roll_closed_items "$data" "$day" | sort -t"$(printf '\t')" -k2,2r -s)
  backend=$(fm_tasks_axi_backend_resolve "${data%/*}" 2>/dev/null) || backend=markdown
  for f in "$state"/*.status "$data"/*/status*.log; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    case "$f" in
      */status*.log) [ -n "$(find "$f" -mmin "-$minutes" 2>/dev/null)" ] || continue ;;
    esac
    logs+=("$f")
  done
  [ -z "$up_id" ] || [ ! -f "$up_state/$up_id.status" ] || logs+=("$up_state/$up_id.status")

  {
    {
      fm_roll_card_answers "$state" "$FM_ROLL_SINCE" "$minutes"
      printf '%s\n' "$closed" | awk -F'\t' '$1 == "C" { print $3 }'
    } | fm_roll_list 'captain calls answered (not those that released a task still open: their records carry no time)' 10 \
      'bin/fm-tasks-axi.sh list --state done, and state/ask-records'

    if [ -n "$backend" ] && [ "$backend" != markdown ]; then
      fm_roll_line "  work items closed: not read (the backlog backend is $backend; check bin/fm-tasks-axi.sh list --state done)"
    else
      printf '%s\n' "$closed" | awk -F'\t' '$1 == "D" { print $3 }' \
        | fm_roll_list "work items closed (by date, so some closed on $day may predate the last roll)" 20 \
          'bin/fm-tasks-axi.sh list --state done'
    fi

    if [ "${#logs[@]}" -gt 0 ]; then
      fm_roll_status_events "$FM_ROLL_SINCE" "${logs[@]}"
    fi | fm_roll_list 'done and resolved status events' 20 'your status logs'

    fm_roll_handled "$state" "$up_state" "$up_id" "$FM_ROLL_SINCE" "$minutes" \
      | fm_roll_list 'notes and replies handled (of those that arrived since)' 15 \
        'the handled records under state/inbox and your supervisor inbox'

    fm_roll_commits "$FM_ROLL_SINCE" "$home" "$work" | fm_roll_list commits 0 'git log in each repository'
  } | fm_roll_fit "$((max - ${#head} - 1))"
}

# "F|H|Q<TAB>item" for each open backlog item: in flight, held for the captain,
# or queued and not held.
fm_roll_open_records() {  # <data-dir>
  [ -f "$1/backlog.md" ] || return 0
  awk '
    /^## / { sec = $0; next }
    (sec == "## In flight" || sec == "## Queued") && /^- \[ \]/ {
      line = substr($0, 7)
      kind = (line ~ /\(hold-kind: captain\)/) ? "H" : (sec == "## In flight" ? "F" : "Q")
      print kind "\t" line
    }' "$1/backlog.md"
}

# The open records and knowledge destinations a /stow pass would look up.
fm_roll_stow_block() {  # <max-bytes> <home> <data> <config>
  # The heading stays out of the path filter, which would read /stow as a path.
  local head='for your /stow pass (already gathered; do not look up again what is printed here):'
  echo "$head"
  fm_roll_stow_lines "$(($1 - ${#head} - 1))" "$2" "$3" "$4" | fm_roll_live_paths
}

fm_roll_stow_lines() {  # <max-bytes> <home> <data> <config>
  local max=$1 home=$2 data=$3 config=$4 records fixed backend
  fixed=$(fm_roll_stow_fixed "$home" "$data" "$config")
  printf '%s\n' "$fixed"
  backend=$(fm_tasks_axi_backend_resolve "${data%/*}" 2>/dev/null) || backend=markdown
  if [ -n "$backend" ] && [ "$backend" != markdown ]; then
    printf '  open work records: not read (the backlog backend is %s; check bin/fm-tasks-axi.sh list)\n' "$backend"
    return 0
  fi
  records=$(fm_roll_open_records "$data")
  {
    printf '%s\n' "$records" | awk -F'\t' '$1 == "F" { print $2 }' \
      | fm_roll_list 'open work, in flight' 15 'bin/fm-tasks-axi.sh list --state in_flight'
    printf '%s\n' "$records" | awk -F'\t' '$1 == "H" { print $2 }' \
      | fm_roll_list 'held for the captain' 15 'bin/fm-tasks-axi.sh list --state held'
    printf '%s\n' "$records" | awk -F'\t' '$1 == "Q" { print $2 }' \
      | fm_roll_list 'queued, not held' 8 'bin/fm-tasks-axi.sh list --state queued'
  } | fm_roll_fit "$((max - $(printf '%s\n' "$fixed" | wc -c)))"
}

# Where durable knowledge goes, and the startup memory budget report.
fm_roll_stow_fixed() {  # <home> <data> <config>
  local home=$1 data=$2 config=$3 file present tiers=''
  echo '  where durable knowledge goes (AGENTS.md section 6):'
  for file in captain.md captain-shared.md learnings.md; do
    present=absent
    [ ! -f "$data/$file" ] || present=present
    case "$file" in
      captain.md) printf '    data/%s (%s): this home'"'"'s captain preferences and working style\n' "$file" "$present" ;;
      captain-shared.md) printf '    data/%s (%s): captain preferences shared across homes; read-only in a second mate'"'"'s home\n' "$file" "$present" ;;
      *) printf '    data/%s (%s): home-local facts no declared memory tier owns\n' "$file" "$present" ;;
    esac
    [ "$present" = absent ] || ! grep -q 'Memory layering' "$data/$file" 2>/dev/null \
      || tiers="$tiers${tiers:+, }data/$file"
  done
  echo '    a backlog item note (bin/fm-tasks-axi.sh show <id> --full, then update <id> --body-file): task-scoped notes'
  echo '    data/<task>/report.md: investigation findings'
  echo '    a project'"'"'s AGENTS.md: human edits only, so propose one as a captain-held item'
  [ -z "$tiers" ] || tiers="a Memory layering section in $tiers - read it first"
  printf '    declared memory tiers: %s\n' "${tiers:-none declared}"
  echo '  startup memory budget report (run before any write):'
  FM_HOME="$home" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config" \
    bash "$FM_ROLL_DONE_LIB_DIR/fm-startup-memory-budget.sh" report 2>&1 | awk '{ print "    " $0 }'
}

# Both blocks, sized to what the <used> bytes of facts before them leave: the
# /stow block up to half of it, and the done block the rest. Each keeps a floor,
# so a session whose other facts are already long still gets both.
fm_roll_home_blocks() {  # <used> <home> <home-state> <data> <config> <work> <up-state> <up-id>
  local room=$((FM_ROLL_FACTS_MAX_BYTES - $1)) max stow
  max=$((room / 2))
  [ "$max" -ge "$FM_ROLL_STOW_MIN_BYTES" ] || max=$FM_ROLL_STOW_MIN_BYTES
  [ "$max" -le "$FM_ROLL_STOW_MAX_BYTES" ] || max=$FM_ROLL_STOW_MAX_BYTES
  stow=$(fm_roll_stow_block "$max" "$2" "$4" "$5")
  max=$((room - $(printf '%s\n' "$stow" | wc -c)))
  [ "$max" -ge "$FM_ROLL_DONE_MIN_BYTES" ] || max=$FM_ROLL_DONE_MIN_BYTES
  [ "$max" -le "$FM_ROLL_DONE_MAX_BYTES" ] || max=$FM_ROLL_DONE_MAX_BYTES
  fm_roll_done_block "$max" "$2" "$3" "$4" "$6" "$7" "$8"
  printf '%s\n' "$stow"
}
