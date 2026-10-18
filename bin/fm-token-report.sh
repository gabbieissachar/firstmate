#!/usr/bin/env bash
# fm-token-report.sh - on-demand report of where this machine's Claude tokens
# go, by home, role, task, model, and supervisor wake turn.
#
# Usage:
#   FM_HOME=<home> fm-token-report.sh [--days <n>] [--through <YYYY-MM-DD>]
#                                     [--top <n>] [--weeks <n>]
#   fm-token-report.sh --help
#
#   --days     window length in local days, ending with --through (default 7)
#   --through  last local day of the window (default today)
#   --top      crew tasks to list (default 10)
#   --weeks    weekly-history rows to print (default 12)
#
# FM_HOME must be set explicitly; the report attributes sessions to that home
# and every local secondmate its data/secondmates.md registers, recursively.
# Remote secondmates run on another machine and are skipped. Every other
# session on this machine is "outside the fleet", so the totals are the whole
# machine's Claude usage from whichever home runs it.
#
# Read-only. It reads Claude Code transcripts under
# ${CLAUDE_CONFIG_DIR:-~/.claude}/projects and that directory's settings.json
# (only cleanupPeriodDays), Codex transcripts under
# ${CODEX_HOME:-~/.codex}/sessions and Pi transcripts under
# ${PI_CODING_AGENT_DIR:-~/.pi/agent}/sessions (counts only), and each known
# home's state/.watch-cycle-exits.log. It never changes a transcript, a Claude
# Code setting, or another home. It keeps only usage metadata and never prints
# or stores transcript text; bin/fm-token-report.py's header owns what is read
# from a line and every counting, pricing, and attribution rule.
#
# Output is Markdown on stdout. Its opening lines state the ruler (API list
# price, a proxy, not the subscription meter), coverage, a check of the
# arithmetic against Claude Code's own cost records, and the Claude seven-day
# limit. That limit comes from one quota-axi read, bounded to 30 seconds, with
# --no-credential-refresh and without --allow-keychain-prompt, so the report
# never prompts or renews a credential. When quota-axi is missing, older than
# bin/fm-quota-axi-lib.sh's floor, or has no Claude seven-day window, one line
# says why instead.
#
# History. The one write is token-report-history.json in this home's state
# directory (FM_STATE_OVERRIDE, else $FM_HOME/state, which also supplies this
# home's cycle log; FM_DATA_OVERRIDE likewise moves its registry), so weekly
# trends survive Claude Code's transcript deletion. This header owns its schema:
#   {"schema": 1,
#    "weeks": {"<Monday YYYY-MM-DD, local>": {"calls", "tokens", "list_usd",
#              "by_role": {"<role>": [calls, tokens, list_usd]},
#              "complete", "updated_at"}},
#    "limit_windows": {"<seven-day reset, UTC ISO>": {"used_pct",
#              "sampled_at", "calls", "tokens", "list_usd"}}}
# A week row is replaced only by a scan that counts at least as many calls, so
# it keeps its best total after its transcripts are deleted. complete means the
# week had ended and began inside the transcript retention window when it was
# recorded. A limit-window row keeps the latest reading of one seven-day window
# with this machine's totals since that window opened. The file grows by one
# row per week and per window; deleting it loses only history.
#
# Cost: zero model tokens. The scan is I/O bound; reading about 1.4 GB of
# transcripts takes 30-60 seconds.
#
# Exit status: 0 when the report was printed; 1 when FM_HOME is unusable or
# the scan failed; 2 for bad usage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die_usage() {
  printf 'fm-token-report: %s\n' "$1" >&2
  usage >&2
  exit 2
}

ENGINE_ARGS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --days|--top|--weeks)
      [ "$#" -ge 2 ] || die_usage "$1 needs a value"
      case "$2" in ''|*[!0-9]*|0*) die_usage "$1 needs a positive whole number" ;; esac
      ENGINE_ARGS+=("$1" "$2")
      shift 2
      ;;
    --through)
      [ "$#" -ge 2 ] || die_usage "--through needs a date"
      [[ "$2" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die_usage "--through needs a YYYY-MM-DD date"
      ENGINE_ARGS+=("$1" "$2")
      shift 2
      ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done

if [ -z "${FM_HOME:-}" ]; then
  echo "fm-token-report: FM_HOME is not set; name the firstmate home to report from" >&2
  exit 1
fi
if ! ROOT_HOME=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
  echo "fm-token-report: FM_HOME '$FM_HOME' is not a directory" >&2
  exit 1
fi
STATE_DIR=${FM_STATE_OVERRIDE:-$ROOT_HOME/state}
DATA_DIR=${FM_DATA_OVERRIDE:-$ROOT_HOME/data}
if [ ! -d "$STATE_DIR" ]; then
  echo "fm-token-report: state directory '$STATE_DIR' is missing for FM_HOME '$FM_HOME'" >&2
  exit 1
fi
PY=$(command -v python3 || true)
if [ -z "$PY" ]; then
  echo "fm-token-report: python3 is required" >&2
  exit 1
fi

# The root home first, then local secondmates breadth-first; a home already
# seen is not visited twice.
HOME_ARGS=(--home main "$ROOT_HOME")
SEEN_HOMES=("$ROOT_HOME")
QUEUE=("$ROOT_HOME")
while [ "${#QUEUE[@]}" -gt 0 ]; do
  current=${QUEUE[0]}
  QUEUE=("${QUEUE[@]:1}")
  registry="$current/data/secondmates.md"
  [ "$current" != "$ROOT_HOME" ] || registry="$DATA_DIR/secondmates.md"
  [ -f "$registry" ] || continue
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
    child=$(cd "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || continue
    seen=0
    for known in "${SEEN_HOMES[@]}"; do
      [ "$known" != "$child" ] || seen=1
    done
    [ "$seen" -eq 0 ] || continue
    SEEN_HOMES+=("$child")
    QUEUE+=("$child")
    HOME_ARGS+=(--home "$SECONDMATE_REGISTRY_ID" "$child")
  done < "$registry"
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-token-report.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

QUOTA_ARGS=()
if ! command -v quota-axi >/dev/null 2>&1; then
  QUOTA_ARGS=(--quota-note "quota-axi is not installed")
elif ! version=$(fm_run_timed 10 quota-axi --version 2>/dev/null </dev/null); then
  QUOTA_ARGS=(--quota-note "quota-axi --version did not answer")
elif ! fm_quota_axi_version_compatible "$version"; then
  QUOTA_ARGS=(--quota-note "quota-axi $version is older than the $FM_QUOTA_AXI_MIN firstmate requires")
else
  set +e
  fm_run_timed 30 quota-axi --provider claude --json --no-credential-refresh \
    >"$WORK/quota.json" 2>/dev/null </dev/null
  quota_status=$?
  set -e
  if fm_quota_json_valid <"$WORK/quota.json"; then
    QUOTA_ARGS=(--quota-file "$WORK/quota.json")
  elif [ "$quota_status" -eq 124 ]; then
    QUOTA_ARGS=(--quota-note "quota-axi did not answer within 30 seconds")
  else
    QUOTA_ARGS=(--quota-note "quota-axi returned no usable snapshot (exit $quota_status)")
  fi
fi

set +e
"$PY" -I "$SCRIPT_DIR/fm-token-report.py" "${HOME_ARGS[@]}" "${QUOTA_ARGS[@]}" \
  --state-dir "$STATE_DIR" "${ENGINE_ARGS[@]+"${ENGINE_ARGS[@]}"}"
engine_status=$?
set -e
case "$engine_status" in
  0) ;;
  2) exit 2 ;;
  *) echo "fm-token-report: the transcript scan failed" >&2; exit 1 ;;
esac
