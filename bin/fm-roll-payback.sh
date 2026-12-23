#!/usr/bin/env bash
# fm-roll-payback.sh - did each context rollover of this home pay for itself?
#
# Usage: fm-roll-payback.sh
#
# Reads state/rollover/audit.log and, for each roll that restarted its session
# (outcome restarted, or cleared for the primary), the Claude log of its
# successor. It writes one JSON object per roll to state/rollover/payback.jsonl,
# rewritten whole on every run, then prints a table and totals. That file is the
# only thing it changes. FM_HOME selects the home.
#
# units_spent is the audit record's (bin/fm-roll-cost-lib.sh owns the unit, the
# prices, and the formula), or is counted the same way from the logs when the
# record has none, so earlier rolls are measured too. Every successor model call
# after its first (the first is the start write, already in units_spent) saves
# old_tokens - <its context size> units, and the running balance starts at
# -units_spent.
#   net_units          the balance after the last call
#   calls_to_payback   the later call at which the balance first reached zero
#   paid_back          yes      the balance reached zero
#                      not-yet  it has not, and the successor is still its
#                               owner's session, or nothing shows it ended
#                      no       it has not, and the successor has ended: a later
#                               roll replaced it, its task record is gone, or its
#                               owner runs another session
#                      unknown  the cost or the successor's log cannot be read;
#                               left out of the totals
# A roll whose logs can no longer be read keeps the line an earlier run wrote for
# it, because Claude deletes old session logs.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
RDIR="$STATE/rollover"
AUDIT="$RDIR/audit.log"
OUT="$RDIR/payback.jsonl"

usage() {
  sed -n '2,${/^#/!q;s/^# \{0,1\}//;p;}' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 1; }
# Before the libraries load: they create a missing state directory.
[ -f "$AUDIT" ] || { echo "no rolls to measure: there is no $AUDIT"; exit 0; }

# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-roll-cost-lib.sh
. "$SCRIPT_DIR/fm-roll-cost-lib.sh"

# The value of <key> among the key=value words of an audit record or cost line.
field() {  # <words> <key>
  local w words
  read -ra words <<< "$1"
  for w in "${words[@]}"; do
    case "$w" in "$2="*) printf '%s' "${w#*=}"; return 0 ;; esac
  done
}

is_count() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }

log_of() {  # <session-id>
  fm_roll_cost_transcript "$1" "$CONFIG" "$(fm_gauge_state_for_session "$FM_HOME" "$STATE" "$1")" "$STATE"
}

# Whether the successor <session> of <id>'s roll is known to have ended.
successor_ended() {  # <id> <kind> <session-id>
  local id=$1 kind=$2 sid=$3 meta="$STATE/$1.meta" cur='' home
  grep -E ' outcome=(restarted|cleared) ' "$AUDIT" | grep -qF -- " old_session=$sid " && return 0
  case "$kind" in
    primary) cur=$(sed -n '1p' "$STATE/.lock-session" 2>/dev/null) ;;
    secondmate)
      [ -f "$meta" ] || return 0
      home=$(fm_meta_get "$meta" home)
      cur=$(sed -n '1p' "$home/state/.lock-session" 2>/dev/null)
      ;;
    *)
      [ -f "$meta" ] || return 0
      cur=$("$SCRIPT_DIR/fm-ctx-gauge.sh" task "$STATE" "$id" 2>/dev/null | jq -r '.session_id // empty' 2>/dev/null)
      ;;
  esac
  [ -n "$cur" ] && [ "$cur" != "$sid" ]
}

# The JSON line for one audit record, given its part before " detail=".
measure() {  # <record-head>
  local head=$1 ts id kind outcome old new tokens new_tokens secs doc units model calls
  local sizes='' cost prev='' math later=null saved=null per_call=null net=null at=null paid=unknown
  ts=$(field "$head" ts) id=$(field "$head" id) kind=$(field "$head" kind)
  outcome=$(field "$head" outcome) old=$(field "$head" old_session) new=$(field "$head" new_session)
  tokens=$(field "$head" tokens) new_tokens=$(field "$head" new_tokens) secs=$(field "$head" secs)
  units=$(field "$head" units_spent) model=$(field "$head" model) calls=$(field "$head" note_calls)
  [ -n "$kind" ] || kind=primary
  is_count "$ts" && [ -n "$id" ] || return 0
  # handoff= is the last field before detail=, or before the cost fields.
  case "$head" in *' handoff='*) doc=${head##* handoff=} doc=${doc%% note_calls=*} ;; *) doc='' ;; esac

  case "$new" in ''|-|*[!A-Za-z0-9_-]*) ;; *) sizes=$(fm_roll_cost_call_sizes "$(log_of "$new")") || sizes='' ;; esac
  is_count "$new_tokens" || new_tokens=$(printf '%s\n' "$sizes" | sed -n '1p')
  if ! is_count "$units" && is_count "$secs" && is_count "$new_tokens" && [ -n "$doc" ]; then
    cost=$(fm_roll_cost_fields "$(log_of "$old")" "$(( ts - secs - 1 ))" "$ts" "$doc" "$new_tokens" "$outcome")
    units=$(field "$cost" units_spent)
    # A count that failed keeps what the roll itself recorded.
    ! is_count "$units" || model=$(field "$cost" model) calls=$(field "$cost" note_calls)
  fi

  if is_count "$units" && is_count "$tokens" && [ -n "$sizes" ]; then
    math=$(printf '%s\n' "$sizes" | jq -s -r --argjson old "$tokens" --argjson spent "$units" '
      reduce .[1:][] as $size ({n: 0, saved: 0, at: null};
        .n += 1 | .saved += ($old - $size) | if .at == null and .saved >= $spent then .at = .n else . end)
      | [.n, .saved, (if .n > 0 then (.saved / .n | round) else "null" end), .saved - $spent, (.at // "null")] | @tsv')
    IFS=$'\t' read -r later saved per_call net at <<EOF
$math
EOF
    if [ "$at" != null ]; then
      paid=yes
    elif successor_ended "$id" "$kind" "$new"; then
      paid=no
    else
      paid=not-yet
    fi
  fi

  if [ "$paid" = unknown ] && [ -f "$OUT" ]; then
    prev=$(jq -c --argjson ts "$ts" --arg id "$id" 'select(.ts == $ts and .id == $id and .paid_back != "unknown")' "$OUT" 2>/dev/null | sed -n '1p')
    if [ -n "$prev" ]; then
      if successor_ended "$id" "$kind" "$new"; then
        printf '%s\n' "$prev" | jq -c 'if .paid_back == "not-yet" then .paid_back = "no" else . end'
      else
        printf '%s\n' "$prev"
      fi
      return 0
    fi
  fi

  jq -n -c --argjson ts "$ts" --arg id "$id" --arg kind "$kind" --arg old "$old" --arg new "$new" \
    --arg model "$model" --arg old_tokens "$tokens" --arg new_tokens "$new_tokens" \
    --arg calls "$calls" --arg units "$units" --argjson later "$later" --argjson saved "$saved" \
    --argjson per_call "$per_call" --argjson net "$net" --argjson at "$at" --arg paid "$paid" '
    def text: if . == "" or . == "-" then null else . end;
    def num: tonumber? // null;
    {ts: $ts, id: $id, kind: $kind, old_session: ($old | text), new_session: ($new | text),
     model: ($model | text), old_tokens: ($old_tokens | num), new_tokens: ($new_tokens | num),
     note_calls: ($calls | num), units_spent: ($units | num), later_calls: $later,
     units_saved: $saved, units_saved_per_call: $per_call, net_units: $net,
     calls_to_payback: $at, paid_back: $paid}'
}

mkdir -p "$RDIR" || exit 1
tmp=$(mktemp "$RDIR/.payback.XXXXXX") || { echo "error: cannot write in $RDIR" >&2; exit 1; }
while IFS= read -r line || [ -n "$line" ]; do
  head=${line%% detail=*}
  case "$head " in *' outcome=restarted '*|*' outcome=cleared '*) ;; *) continue ;; esac
  measure "$head" >> "$tmp"
done < "$AUDIT"
mv -f "$tmp" "$OUT" || { echo "error: cannot replace $OUT; the new lines are in $tmp" >&2; exit 1; }

jq -r -s '
  def k: if . == null then "-" else "\(. / 1000 | round)k" end;
  def cell($n): tostring | . + (" " * ([$n - length, 1] | max));
  def row: (.[0] | cell(13)) + (.[1] | cell(30)) + (.[2] | cell(13)) + (.[3] | cell(9))
    + (.[4] | cell(7)) + (.[5] | cell(11)) + (.[6] | cell(9)) + .[7];
  def median: sort | if length == 0 then "-" elif length % 2 == 1 then .[length / 2 | floor]
    else (.[length / 2 - 1] + .[length / 2]) / 2 end;
  (["ENDED (UTC)", "ID", "TOKENS", "SPENT", "CALLS", "SAVED/CALL", "NET", "PAID BACK"] | row),
  (.[] | [(.ts | strftime("%m-%d %H:%M")), .id, "\(.old_tokens | k)>\(.new_tokens | k)", (.units_spent | k),
      (.later_calls // "-"), (.units_saved_per_call | k), (.net_units | k),
      (if .paid_back == "yes" then "yes, call \(.calls_to_payback)" else .paid_back end)] | row),
  ([.[] | select(.paid_back != "unknown")] as $m
   | "totals: rolls \($m | length), paid back \([$m[] | select(.paid_back == "yes")] | length)"
     + " (not yet \([$m[] | select(.paid_back == "not-yet")] | length), no \([$m[] | select(.paid_back == "no")] | length)),"
     + " median calls to pay back \([$m[] | .calls_to_payback | values] | median),"
     + " net units \([$m[] | .net_units] | add // 0 | k)"),
  (([.[] | select(.paid_back == "unknown")] | length) as $u
   | if $u > 0 then "not measured: \($u) (cost or successor log unreadable)" else empty end)
' "$OUT"
