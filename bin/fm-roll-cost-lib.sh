#!/usr/bin/env bash
# fm-roll-cost-lib.sh - what a context rollover cost, counted from Claude session
# logs. Source only: bin/fm-rollover.sh writes it into every roll's audit record
# and bin/fm-roll-payback.sh reads it back. It reads usage counts and looks for
# one file name; it never prints session text.
#
# A unit is one cached read at the session model's price, so units compare work
# at one model's prices, not dollars across models. A roll costs
#   units_spent = note read tokens
#               + note write tokens x (write price / read price)
#               + successor start size x (one-hour write price / read price)
# with each write priced by its cache kind, five minutes or one hour. Uncached
# input and output tokens are not priced.
#
# The note calls are the distinct main-thread model calls (by message id) the old
# session made from the moment the request reached it to the end of the roll.
# Every request names the roll's hand-off document, so the request reached the
# session at the first firstmate doorbell line delivered before its log first
# names that document, else at the last prompt delivered before then.
#
# Audit fields (fm_roll_cost_fields): note_calls, note_read_tokens,
# note_write_tokens, note_output_tokens, model, units_spent. A value that could
# not be counted is "-". A held or unanswered roll has no successor to add. It
# counts 0 only when its request is shown never to have been read: the session's
# log was written during the roll without naming the document, and there is no
# document. A log that is silent for the whole roll may be a stale gauge's
# session rather than the one that was asked, so it counts "-".
#
# Needs FM_TASK_INBOX_DOORBELL_HEAD (bin/fm-task-inbox-lib.sh) from its caller.

# Anthropic's published cache prices, as multiples of a model's base input price
# (platform.claude.com/docs/en/about-claude/pricing, read 2026-12-23): cache
# read 0.025 for Fable and Mythos 5.1 and 5.2, 0.05 for Opus and Sonnet 5.5 and
# 5.6 (the Sonnet 5.5 read price was cut from 0.20 to 0.10 dollars per million
# on 7 Oct 2026, base input 2), and 0.1 for every other model; cache write 1.25
# for five minutes and 2 for one hour. Prints "<read> <write-5m> <write-1h>".
fm_roll_cost_prices() {  # <model>
  case "$1" in
    *fable-5-[12]*|*mythos-5-[12]*) printf '0.025 1.25 2' ;;
    *opus-5-[56]*|*sonnet-5-[56]*) printf '0.05 1.25 2' ;;
    *) printf '0.1 1.25 2' ;;
  esac
}

# The Claude log of session <id>: the path its gauge record names under one of
# the <state-dir>s, else the file of that name under a Claude config directory's
# projects/ (gauge records are pruned after a week).
fm_roll_cost_transcript() {  # <session-id> <config-dir> <state-dir>...
  local sid=$1 config=$2 state f p root acct=''
  case "$sid" in ''|-|*[!A-Za-z0-9_-]*) return 1 ;; esac
  shift 2
  for state in "$@"; do
    for f in "$state/ctx/$sid.json" "$state/ctx/$sid.stop.json"; do
      [ -f "$f" ] || continue
      p=$(jq -r '.transcript_path // empty' "$f" 2>/dev/null) || p=
      case "$p" in /*.jsonl) [ ! -f "$p" ] || { printf '%s' "$p"; return 0; } ;; esac
    done
  done
  if [ -f "$config/claude-account" ]; then IFS= read -r acct < "$config/claude-account" || true; fi
  case "$acct" in /*) ;; *) acct='' ;; esac
  for root in "$acct" "${CLAUDE_CONFIG_DIR:-}" "${HOME:-}/.claude" "${HOME:-}"/.claude-*; do
    [ -n "$root" ] || continue
    for f in "$root"/projects/*/"$sid".jsonl; do
      [ ! -f "$f" ] || { printf '%s' "$f"; return 0; }
    done
  done
  return 1
}

# The note calls of one roll, tab-separated: "<calls> <read> <write> <write-5m>
# <output> <model>". Prints "unsent" when the log was written during the roll but
# never names <document>, and "silent" when it holds nothing from the roll. Fails
# when the log cannot be read.
fm_roll_cost_note() {  # <log> <start-epoch> <end-epoch> <document-name>
  [ -n "$1" ] && [ -f "$1" ] && [ -n "$4" ] || return 1
  jq -n -R -r --argjson start "$2" --argjson end "$3" --arg doc "$4" \
    --arg bell "$FM_TASK_INBOX_DOORBELL_HEAD" '
    def epoch: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
    def names($s): tostring | contains($s);
    [ inputs | fromjson? | select(type == "object" and .isSidechain != true and (.timestamp | type) == "string")
      | (.timestamp | epoch) as $t | select($t != null and $t >= $start and $t <= $end)
      | if .type == "assistant" then
          select(.isApiErrorMessage != true and (.message.model // "") != "<synthetic>" and (.message.usage | type) == "object")
          | .message.usage as $u
          | {k: "call", id: (.message.id // .uuid // "?"), model: .message.model, doc: (.message.content | names($doc)),
             read: ($u.cache_read_input_tokens // 0), write: ($u.cache_creation_input_tokens // 0),
             short: ($u.cache_creation.ephemeral_5m_input_tokens // 0), out: ($u.output_tokens // 0)}
        elif .type == "user" then
          .message.content as $c
          | {k: (if ($c | type) == "array" and any($c[]; .type? == "tool_result") then "result" else "prompt" end),
             bell: ($c | names($bell)), doc: names($doc)}
        elif .type == "attachment" and (.attachment.type == "queued_command"
              or .attachment.type == "hook_additional_context" or .attachment.type == "hook_blocking_error") then
          {k: (if .attachment.type == "queued_command" then "prompt" else "hook" end),
           bell: (.attachment | names($bell)), doc: names($doc)}
        else empty end ]
    | . as $ev
    | (first(range(0; length) | select($ev[.].doc)) // null) as $seen
    | if length == 0 then "silent"
      elif $seen == null then "unsent"
      else
        ([range(0; $seen + 1) | select($ev[.] | (.k == "prompt" or .k == "hook") and .bell)] | first) as $ring
        | ([range(0; $seen + 1) | select($ev[.].k == "prompt")] | last) as $prompt
        | ($ring // $prompt // $seen) as $from
        # One call is logged as one line per content block, all with its usage.
        | reduce range(0; $ev | length) as $i ({};
            $ev[$i] as $e
            | if $e.k != "call" then .
              else .[$e.id] |= (if . == null then $e + {at: $i}
                else .read = ([.read, $e.read] | max) | .write = ([.write, $e.write] | max)
                  | .short = ([.short, $e.short] | max) | .out = ([.out, $e.out] | max) end)
              end)
        | [.[] | select(.at >= $from)] | sort_by(.at)
        | [length, (map(.read) | add // 0), (map(.write) | add // 0), (map(.short) | add // 0), (map(.out) | add // 0),
           (last.model // "-" | if test("^[^[:space:]=]+$") then . else "-" end)]
        | @tsv
      end' "$1" 2>/dev/null
}

# The context size of each main-thread model call in a log, one per line, in order.
fm_roll_cost_call_sizes() {  # <log>
  [ -n "$1" ] && [ -f "$1" ] || return 1
  jq -n -R -r '
    reduce (inputs | fromjson?
        | select(type == "object" and .type == "assistant" and .isSidechain != true and .isApiErrorMessage != true
            and (.message.model // "") != "<synthetic>" and (.message.usage | type) == "object")
        | {id: (.message.id // .uuid // "?"), size: (.message.usage
            | (.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0))}
        | select(.size > 0)) as $c ({seen: {}, sizes: []};
      if .seen[$c.id] then . else .seen[$c.id] = true | .sizes += [$c.size] end)
    | .sizes[]' "$1" 2>/dev/null
}

# units_spent for a note's tokens plus a successor that started at <start-size>.
fm_roll_cost_units() {  # <model> <read-tokens> <write-tokens> <write-5m-tokens> <start-size>
  local rp p5 p1
  read -r rp p5 p1 <<EOF
$(fm_roll_cost_prices "$1")
EOF
  awk -v r="$2" -v w="$3" -v s="$4" -v n="$5" -v rp="$rp" -v p5="$p5" -v p1="$p1" \
    'BEGIN { printf "%.0f", r + (s * p5 + (w - s) * p1 + n * p1) / rp }'
}

# The audit record's cost fields for one roll, always the whole set.
fm_roll_cost_fields() {  # <log> <start-epoch> <end-epoch> <document-path> <start-size> <outcome>
  local out calls rd wr w5 op model units=- size=$5 none=0
  case "$6" in held|unanswered) none=1 size=0 ;; esac
  out=$(fm_roll_cost_note "$1" "$2" "$3" "${4##*/}") || out=
  # A roll that restarted or cleared had its answer, so only a held or unanswered
  # one can have cost nothing.
  if [ "$out" = unsent ] && [ "$none" = 1 ] && [ ! -s "$4" ]; then
    printf 'note_calls=0 note_read_tokens=0 note_write_tokens=0 note_output_tokens=0 model=- units_spent=0'
    return 0
  fi
  case "$out" in ''|unsent|silent) out= ;; esac
  if [ -z "$out" ]; then
    printf 'note_calls=- note_read_tokens=- note_write_tokens=- note_output_tokens=- model=- units_spent=-'
    return 0
  fi
  IFS=$'\t' read -r calls rd wr w5 op model <<EOF
$out
EOF
  case "$size" in ''|*[!0-9]*) ;; *) units=$(fm_roll_cost_units "$model" "$rd" "$wr" "$w5" "$size") ;; esac
  printf 'note_calls=%s note_read_tokens=%s note_write_tokens=%s note_output_tokens=%s model=%s units_spent=%s' \
    "$calls" "$rd" "$wr" "$op" "$model" "$units"
}
