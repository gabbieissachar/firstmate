#!/usr/bin/env bash
# Behavior tests for bin/fm-token-report.sh.
# Builds a fixture machine (user home, firstmate home tree, Claude, Codex, and
# Pi transcripts, a cycle log, and a fake quota-axi), runs the public command,
# and checks attribution, pricing, the quota line, the history file, and that
# no transcript text reaches the output or the history.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REPORT="$ROOT/bin/fm-token-report.sh"
LAB=$(fm_test_tmproot fm-token-report)
USER_HOME="$LAB/user"
FM="$USER_HOME/fm-home"
SM="$USER_HOME/sm-one"
FAKEBIN=$(fm_fakebin "$LAB")
SECRET=ZEBRA-PRIVATE-7731
mkdir -p "$FM/state" "$FM/data" "$SM/state" "$SM/data" "$USER_HOME/.claude/projects"

cat > "$FM/data/secondmates.md" <<EOF
- secondmate-one - test charter mentioning ($SECRET) (home: $SM; scope: tests only; projects: ; added 2026-10-19)
- secondmate-far - remote charter (host: far-box; root: /far; home: /far/home; scope: remote; projects: ; added 2026-10-19)
EOF

cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_QUOTA_LOG"
if [ "${1:-}" = "--version" ]; then
  if [ "${FAKE_QUOTA_MODE:-ok}" = old ]; then echo 0.1.44; else echo 0.1.64; fi
  exit 0
fi
cat "$FAKE_QUOTA_SNAPSHOT"
SH
chmod +x "$FAKEBIN/quota-axi"

# Every fixture timestamp sits a few hours before now, so the default window
# holds all of it on any run date.
python3 -I - "$LAB" "$USER_HOME" "$FM" "$SM" "$SECRET" <<'PY'
import json, os, sys, time
lab, user_home, fm, sm, secret = sys.argv[1:]
now = time.time()
def iso(offset_minutes):
    return time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime(now - 300 * 60 + offset_minutes * 60))
def slug(path):
    return ''.join(c if c.isalnum() else '-' for c in path)
def line(obj):
    return json.dumps(obj, separators=(',', ':'))
def user(cwd, sid, ts, text, kind='human'):
    return line({'parentUuid': None, 'isSidechain': False, 'type': 'user',
                 'message': {'role': 'user', 'content': text}, 'timestamp': iso(ts),
                 'origin': {'kind': kind}, 'entrypoint': 'cli', 'cwd': cwd, 'sessionId': sid})
def tool_result(cwd, sid, ts, text):
    return line({'parentUuid': 'x', 'isSidechain': False, 'type': 'user',
                 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': 't', 'content': text}]},
                 'toolUseResult': {'stdout': text}, 'timestamp': iso(ts), 'cwd': cwd, 'sessionId': sid})
def assistant(cwd, sid, ts, mid, model, inp=0, cr=0, cw=0, cw1=0, out=0, content=None, entrypoint='cli'):
    usage = {'input_tokens': inp, 'cache_creation_input_tokens': cw, 'cache_read_input_tokens': cr,
             'output_tokens': out, 'cache_creation': {'ephemeral_1h_input_tokens': cw1,
                                                      'ephemeral_5m_input_tokens': cw - cw1},
             'speed': 'standard'}
    return line({'parentUuid': 'u', 'isSidechain': False,
                 'message': {'model': model, 'id': mid, 'type': 'message', 'role': 'assistant',
                             'content': content or [{'type': 'text', 'text': 'reply ' + secret}], 'usage': usage},
                 'requestId': 'req-' + mid, 'type': 'assistant', 'timestamp': iso(ts),
                 'entrypoint': entrypoint, 'cwd': cwd, 'sessionId': sid})
dirs = {}
def write(cwd, sid, lines, sub=None):
    # The scan reads each working directory from records, never from this
    # name, so a short ordered name keeps paths valid and file order known:
    # a message id repeated in a later file is the duplicate.
    name = dirs.setdefault(cwd, '%02d%s' % (len(dirs), slug(cwd)[-100:]))
    directory = os.path.join(user_home, '.claude', 'projects', name)
    path = os.path.join(directory, sid + '.jsonl')
    if sub:
        directory = os.path.join(directory, sid, 'subagents')
        path = os.path.join(directory, sub + '.jsonl')
    os.makedirs(directory, exist_ok=True)
    with open(path, 'w') as fh:
        fh.write('\n'.join(lines) + '\n')

OPUS, SONNET = 'claude-opus-5-5', 'claude-sonnet-5-5'
sids = {name: '%08d-0000-4000-8000-%012d' % (i, i) for i, name in enumerate(
    ['sup', 'mate', 'crew', 'helper', 'nested', 'outside', 'hand'], 1)}

# Main supervisor, outside every home, recognised by its wake drain for FM_HOME.
workspace = os.path.join(user_home, 'workspace')
drain = [{'type': 'tool_use', 'id': 't1', 'name': 'Bash',
          'input': {'command': 'FM_HOME=' + fm + ' bin/fm-wake-drain.sh'}}]
write(workspace, sids['sup'], [
    line({'type': 'last-prompt', 'lastPrompt': secret, 'sessionId': sids['sup']}),
    user(workspace, sids['sup'], 0, 'wake ' + secret, kind='task-notification'),
    assistant(workspace, sids['sup'], 1, 'msg-a1', OPUS, cr=400000, out=500, content=drain),
    assistant(workspace, sids['sup'], 1, 'msg-a1', OPUS, cr=400000, out=1000),
    assistant(workspace, sids['sup'], 2, 'msg-syn', '<synthetic>', out=10),
    line({'type': 'cost-state', 'sessionId': sids['sup'], 'totalCostUSD': 0.5}),
    line({'type': 'cost-state', 'sessionId': sids['sup'], 'totalCostUSD': 1.0}),
    user(workspace, sids['sup'], 10, 'typed ' + secret),
    assistant(workspace, sids['sup'], 11, 'msg-a2', OPUS, inp=1000, cw=200000, cw1=200000),
    assistant(workspace, sids['sup'], 12, 'msg-a3', OPUS, cr=200000),
    line({'type': 'cost-state', 'sessionId': sids['sup'], 'totalCostUSD': 0.744}),
])
# Secondmate supervisor: its working directory is the secondmate home.
write(sm, sids['mate'], [
    user(sm, sids['mate'], 20, 'charter'),
    assistant(sm, sids['mate'], 21, 'msg-b1', SONNET, cr=1000000),
])
# Crew launched by the doorbell; its task comes from a status path that only a
# tool result carries.
crew_cwd = os.path.join(fm, 'state', '.treehouse', 'firstmate-abc', '1', 'firstmate')
doorbell = ": Firstmate operational input waiting: read '%s/state/operational-inbox/1-a.msg' and handle its contents as Firstmate operational input." % fm
write(crew_cwd, sids['crew'], [
    user(crew_cwd, sids['crew'], 30, doorbell),
    assistant(crew_cwd, sids['crew'], 31, 'msg-c1', OPUS, cr=100000, out=1000),
    tool_result(crew_cwd, sids['crew'], 32, secret + ' echo done >> ' + fm + '/state/2026-10-19-demo-task.status'),
    assistant(crew_cwd, sids['crew'], 60, 'msg-c3', SONNET, out=10000),
])
write(crew_cwd, sids['crew'], [
    user(crew_cwd, sids['crew'], 33, 'subagent prompt ' + secret),
    assistant(crew_cwd, sids['crew'], 34, 'msg-c2', SONNET, cr=500000),
], sub='agent-1')
# An SDK helper in the same copy, with no status path, inherits the task.
write(crew_cwd, sids['helper'], [
    user(crew_cwd, sids['helper'], 40, 'review'),
    assistant(crew_cwd, sids['helper'], 41, 'msg-d1', SONNET, inp=10000, entrypoint='sdk-py'),
])
# A nested run from the crew's scratchpad inherits the crew's attribution.
nested_cwd = os.path.join(lab, 'tmp', 'claude-501', slug(crew_cwd), sids['crew'], 'scratchpad', 'probe')
write(nested_cwd, sids['nested'], [
    user(nested_cwd, sids['nested'], 45, 'probe'),
    assistant(nested_cwd, sids['nested'], 46, 'msg-e1', OPUS, inp=5000),
])
# Hand-started in a project clone of the main home.
hand_cwd = os.path.join(fm, 'projects', 'firstmate')
write(hand_cwd, sids['hand'], [
    user(hand_cwd, sids['hand'], 50, 'please continue ' + secret),
    assistant(hand_cwd, sids['hand'], 51, 'msg-f1', SONNET, cr=300000),
])
# Outside the fleet; it also repeats the crew's msg-c1, which counts once.
outside = os.path.join(user_home, 'zz-elsewhere')
write(outside, sids['outside'], [
    user(outside, sids['outside'], 55, 'hello'),
    assistant(outside, sids['outside'], 56, 'msg-g1', OPUS, out=500),
    assistant(outside, sids['outside'], 57, 'msg-c1', OPUS, cr=100000, out=1000),
])

# The wake turn starts 10 s after a cycle exit.
wake_start = now - 300 * 60
with open(os.path.join(fm, 'state', '.watch-cycle-exits.log'), 'w') as fh:
    fh.write('arm_pid=1\twatcher_pid=2\torigin=started\tstarted_at=%d\tended_at=%d\texit_code=0\treason=actionable-signal\n'
             % (wake_start - 600, wake_start - 10))

codex = os.path.join(user_home, '.codex', 'sessions', '2026', '10', '19')
os.makedirs(codex)
with open(os.path.join(codex, 'rollout-test.jsonl'), 'w') as fh:
    fh.write(line({'timestamp': iso(0), 'type': 'session_meta', 'payload': {'cwd': crew_cwd}}) + '\n')
    for rid in ('r1', 'r1', 'r2'):
        fh.write(line({'timestamp': iso(5), 'type': 'token_usage_record', 'payload': {
            'response_id': rid, 'usage': {'input_tokens': 1000000, 'cached_input_tokens': 800000,
                                          'output_tokens': 100000}}}) + '\n')
pi = os.path.join(user_home, '.pi', 'agent', 'sessions', 'slug')
os.makedirs(pi)
with open(os.path.join(pi, 'session.jsonl'), 'w') as fh:
    fh.write(line({'type': 'session', 'version': 3, 'id': 's', 'timestamp': iso(0), 'cwd': sm}) + '\n')
    fh.write(line({'type': 'message', 'id': 'm1', 'timestamp': iso(5), 'message': {
        'role': 'assistant', 'provider': 'deepseek', 'content': [{'type': 'text', 'text': secret}],
        'usage': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0}}}) + '\n')

resets = time.strftime('%Y-%m-%dT%H:%M:%S.000000+00:00', time.gmtime(now + 86400))
known = {'scope': 'all_models', 'status': 'known', 'effectivePercentRemaining': 40,
         'runway': {'status': 'through_reset'}}
snapshots = {
    'ok': {'schemaVersion': 5, 'generatedAt': iso(300), 'providers': [{
        'provider': 'claude', 'windows': [{'id': 'seven_day', 'percentRemaining': 40, 'resetsAt': resets}],
        'state': {'status': 'fresh', 'stale': False},
        'quotaSemantics': {'status': 'known', 'effectiveAvailability': [known]}}]},
    'auth': {'schemaVersion': 5, 'generatedAt': iso(300), 'providers': [{
        'provider': 'claude', 'windows': [],
        'state': {'status': 'auth_required', 'reason': 'keychain_access_required',
                  'remedyCommand': 'quota-axi --provider claude --allow-keychain-prompt'},
        'quotaSemantics': {'status': 'unknown',
                           'effectiveAvailability': [{'scope': 'all_models', 'status': 'unknown'}]}}]},
}
for name, snapshot in snapshots.items():
    with open(os.path.join(lab, 'quota-' + name + '.json'), 'w') as fh:
        json.dump(snapshot, fh)
PY

run_report() {  # <quota-mode> [args...]
  local mode=$1
  shift
  env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE \
    HOME="$USER_HOME" TZ=UTC PATH="$FAKEBIN:$PATH" FM_HOME="$FM" \
    FAKE_QUOTA_MODE="$mode" FAKE_QUOTA_SNAPSHOT="$LAB/quota-$mode.json" FAKE_QUOTA_LOG="$LAB/quota.log" \
    bash "$REPORT" "$@"
}

HISTORY="$FM/state/token-report-history.json"
out=$(run_report ok)

# Totals: 11 priced calls; 13 transcript records collapse by message id, the
# synthetic record is skipped, and the outside copy of msg-c1 is a duplicate.
assert_contains "$out" "| 11 | 2.7 | 2.29 |" "totals count each API call once at list price"
assert_contains "$out" "after removing 1 duplicate message ids and 1 synthetic records" "header states the dedup"
assert_contains "$out" "a proxy for weight, not the subscription meter" "header keeps the ruler honest"
assert_contains "$out" "list price is 100% of Claude Code's figure" "arithmetic check sums cost-state segments"
pass "totals, dedup, and the ruler"

assert_contains "$out" "| main supervisor | 1 | 3 | 0.8 | 29.4 | 1.74 | 76.0 |" "wake-drain session is the main supervisor"
assert_contains "$out" "| secondmate supervisor | 1 | 1 | 1.0 | 36.7 | 0.20 | 8.7 |" "secondmate home root is its supervisor"
assert_contains "$out" "| crew | 3 | 5 | 0.6 | 22.9 | 0.28 | 12.2 |" "crew includes its subagent, helper, and nested run"
assert_contains "$out" "| hand-started | 1 | 1 | 0.3 | 11.0 | 0.06 | 2.6 |" "a project clone session is hand-started"
assert_contains "$out" "| outside the fleet | 1 | 1 | 0.0 | 0.0 | 0.01 | 0.4 |" "other directories are outside the fleet"
assert_contains "$out" "| secondmate-one | (all) |" "registered local secondmate is a home"
assert_not_contains "$out" "secondmate-far" "remote secondmates are skipped"
pass "roles and homes"

assert_contains "$out" "| 2026-10-19-demo-task | main | 3 | 5 | 0.28 | 100.0 |" "crew task from its status path covers helper and nested run"
assert_contains "$out" "cover 100.0% of crew dollars" "task coverage is reported"
assert_contains "$out" "Task-tool subagents: 4.4% of list \$" "subagent share is reported"
pass "crew task attribution"

assert_contains "$out" "| wake (monitoring notification) | 1 | 0.10 | 5.1 |" "wake turn share of supervisor spend"
assert_contains "$out" "| typed into the pane | 2 | 1.84 | 94.9 |" "typed turns across both supervisors"
assert_contains "$out" "| main | 1 | 0.1 | 100.0 | 400k | 0.10 | 1 | 1.64 | 1 | 1.60 |" "per-home wake measures"
assert_contains "$out" "| actionable-signal | 1 | 0.10 |" "wake turn joins the preceding cycle exit"
assert_contains "$out" "| 600k and over | 1 |" "sessions fall into peak-context bands"
pass "supervisor wake turns"

assert_contains "$out" "| codex | main | 2 | 2.0 | 1.6 | 0.2 | 0 |" "codex counts deduplicate responses"
assert_contains "$out" "| pi deepseek | secondmate-one | 1 | 0.0 | 0.0 | 0.0 | 1 |" "pi counts include zero-usage calls"
pass "other harness counts"

assert_contains "$out" "Claude seven-day limit: 60% used" "seven-day percent comes from quota-axi"
assert_contains "$out" "11 calls, 2.7M tokens, \$2.29 list price, about \$0.04 list per 1% of the week" \
  "limit window totals sit next to the reading"
assert_grep "--provider claude --json --no-credential-refresh" "$LAB/quota.log" "quota read never renews a credential"
assert_no_grep "allow-keychain-prompt" "$LAB/quota.log" "quota read never prompts the Keychain"
pass "quota reading"

assert_not_contains "$out" "$SECRET" "no transcript text reaches the report"
assert_present "$HISTORY" "history file is written in the home's state"
assert_no_grep "$SECRET" "$HISTORY" "no transcript text reaches the history"
weekly_calls=$(jq '[.weeks[].calls] | add' "$HISTORY")
assert_equals 11 "$weekly_calls" "history weeks hold every call"
assert_equals 60 "$(jq '[.limit_windows[].used_pct] | max' "$HISTORY")" "history keeps the limit reading"
pass "privacy and history"

# Claude Code deleting a transcript must not shrink a week already recorded.
rm -rf "$USER_HOME/.claude/projects/"*zz-elsewhere
run_report ok >/dev/null
assert_equals 11 "$(jq '[.weeks[].calls] | add' "$HISTORY")" "a week keeps its best total after deletion"
assert_equals 1 "$(jq '.limit_windows | length' "$HISTORY")" "repeat readings of one window share one row"
pass "history survives transcript deletion"

out=$(run_report auth)
assert_contains "$out" "Claude seven-day limit: not shown - quota-axi has no Claude seven-day reading (auth_required, keychain_access_required); running \`quota-axi --provider claude --allow-keychain-prompt\` once would allow it." \
  "an unreadable window prints one line saying why"
out=$(run_report old)
assert_contains "$out" "Claude seven-day limit: not shown - quota-axi 0.1.44 is older than the 0.1.51 firstmate requires." \
  "an old quota-axi prints one line saying why"
pass "quota unavailable lines"

out=$(run_report ok --days 1 --through 2001-01-01)
assert_contains "$out" "Window: 2001-01-01 to 2001-01-01 (1 days" "window follows --days and --through"
assert_contains "$out" "| 0 | 0.0 | 0.00 |" "an empty window has zero totals"
pass "window selection"

set +e
help=$(bash "$REPORT" --help)
help_status=$?
env -u FM_HOME bash "$REPORT" >/dev/null 2>&1
unset_status=$?
FM_HOME="$FM" bash "$REPORT" --days soon >/dev/null 2>&1
usage_status=$?
set -e
expect_code 0 "$help_status" "--help"
assert_contains "$help" "Usage:" "--help prints usage"
expect_code 1 "$unset_status" "missing FM_HOME"
expect_code 2 "$usage_status" "bad --days"
pass "usage and refusals"
