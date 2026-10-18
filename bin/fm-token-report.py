#!/usr/bin/env python3
# fm-token-report.py - the transcript scanner behind bin/fm-token-report.sh.
#
# bin/fm-token-report.sh is the only supported caller. It owns usage, the
# output contract, and the history file schema; this header owns how a call is
# counted, priced, and attributed.
#
# Privacy. Only usage metadata is kept from a transcript line: token counts,
# model, speed, timestamps, session id, working directory, entrypoint, and the
# turn-origin kind. Message text is matched in memory against the fixed
# patterns named below (firstmate launch markers, supervision commands,
# status-file paths) and only the derived home or task id is kept. No text is
# printed or stored.
#
# Claude calls. Every *.jsonl under the Claude projects directory, including
# <session>/subagents/*.jsonl. An assistant record is one API call keyed by
# message.id (requestId as fallback); model "<synthetic>" is skipped. One
# response is written as several records, so each usage field keeps its
# maximum per key, and a key an earlier file (sorted path order) already holds
# is dropped as a duplicate. Context of a call = input + cache read + cache
# write. List price = input, output, cache read, and 5-minute and 1-hour cache
# writes at PRICES below; a write with no TTL split counts as 5-minute.
#
# Turns. A user record that is neither a tool result nor meta starts a turn.
# Its origin is origin.kind: task-notification is a monitoring wake, human is
# text typed into the pane (by the operator or a firstmate doorbell), peer is a
# peer message; a record without one is "unknown". A main-thread call joins the
# latest turn above it in its file; a subagent call joins its parent session's
# latest turn by time.
#
# Roles come from the session's working directory; subagents and nested runs
# inherit their parent's home, role, and task.
#   - Nested run: a Claude scratchpad <tmp>/claude-<uid>/<slug>/<parent>/scratchpad
#     takes its parent session's attribution, or, when the parent transcript is
#     gone, the attribution its parent's directory slug implies.
#   - Under a known home H (the longest match):
#       H itself              supervisor of H (main supervisor when H is FM_HOME)
#       H/state/.treehouse/   crew of H
#       anywhere else in H    hand-started in H, unless its first prompt is a
#                             firstmate launch (then crew)
#   - Anywhere else:
#       ran supervision commands (a tool command running fm-wake-drain,
#       fm-watch-arm, fm-session-start, fm-spawn, fm-send, fm-control, or
#       fm-teardown with FM_HOME=<known home>)
#                                           supervisor of the home it names most
#       first prompt is a firstmate launch  crew of the home its doorbell or
#                                           status-file paths name
#       under the legacy ~/.treehouse pool and naming a known home's status
#       file                                crew of that home
#       otherwise                           outside the fleet
# A firstmate launch is a first prompt carrying the operational-input doorbell
# or a FIRSTMATE_OP envelope (bin/fm-operational-input.sh owns both forms).
# Task of a crew session: its most frequent <home>/state/<task>.status path,
# preferring its own home and ignoring secondmate-* ids. A crew session without
# one, such as an SDK helper, takes the task of a crew session in the same
# directory whose span contains its first call.
# Wake reason: the last state/.watch-cycle-exits.log line of the supervised
# home whose ended_at is at most 5 s after the wake turn's start and at most
# 15 minutes before it.
import argparse
import bisect
import datetime as dt
import json
import os
import re
import statistics
import sys
import time
from collections import Counter, defaultdict

# Per million tokens: input, output, cache read, 5-minute write, 1-hour write.
# Anthropic first-party list prices from the claude-api reference cached
# 2026-10-06. Writes are 1.25x (5-minute) and 2x (1-hour) input; cache reads
# vary by model. Matched by longest model-id prefix, so dated ids such as
# claude-haiku-4-5-20251001 resolve.
PRICES_AS_OF = '2026-10-06'
PRICES = {
    'claude-fable-5-1': (10.0, 50.0, 0.25, 12.5, 20.0),
    'claude-mythos-5-1': (10.0, 50.0, 0.25, 12.5, 20.0),
    'claude-fable-5': (10.0, 50.0, 1.0, 12.5, 20.0),
    'claude-mythos-5': (10.0, 50.0, 1.0, 12.5, 20.0),
    'claude-opus-5-5': (4.0, 20.0, 0.20, 5.0, 8.0),
    'claude-opus-5': (5.0, 25.0, 0.50, 6.25, 10.0),
    'claude-opus-4-8': (5.0, 25.0, 0.50, 6.25, 10.0),
    'claude-opus-4-7': (5.0, 25.0, 0.50, 6.25, 10.0),
    'claude-opus-4-6': (5.0, 25.0, 0.50, 6.25, 10.0),
    'claude-opus-4-5': (5.0, 25.0, 0.50, 6.25, 10.0),
    'claude-sonnet-5-5': (2.0, 10.0, 0.20, 2.5, 4.0),
    'claude-sonnet-5': (2.0, 10.0, 0.20, 2.5, 4.0),
    'claude-sonnet-4': (3.0, 15.0, 0.30, 3.75, 6.0),
    'claude-haiku-5-5': (0.10, 0.50, 0.01, 0.125, 0.20),
    'claude-haiku-4-5': (1.0, 5.0, 0.10, 1.25, 2.0),
}
# Haiku 5.5 prompts above 100K tokens cost $0.50 / $2.50, five times the base,
# and fast mode (usage.speed "fast") costs twice standard. The reference prices
# only input and output for both; this script assumes the same multiplier for
# every token class.
LONG_PROMPT = {'claude-haiku-5-5': (100000, 5.0)}
FAST_MULTIPLIER = 2.0

ROLE_MAIN = 'main supervisor'
ROLE_SM = 'secondmate supervisor'
ROLE_CREW = 'crew'
ROLE_HAND = 'hand-started'
ROLE_OUT = 'outside the fleet'
ROLES = (ROLE_MAIN, ROLE_SM, ROLE_CREW, ROLE_HAND, ROLE_OUT)
SUPERVISOR_ROLES = (ROLE_MAIN, ROLE_SM)
OUTSIDE = '(outside)'

BANDS = ((150000, 'under 150k'), (300000, '150k-300k'), (600000, '300k-600k'),
         (None, '600k and over'))
COLD_REWRITE = 100000
WAKE = 'task-notification'
TYPED = 'human'

SID_RE = r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
NESTED_RE = re.compile(r'/claude-[0-9]+/([^/]+)/(' + SID_RE + r')/scratchpad(?:/|$)')
DOORBELL_RE = re.compile(r"Firstmate operational input waiting: read '([^']+)/state/operational-inbox/")
FM_HOME_RE = re.compile(r'FM_HOME=(\S+)')
SUPERVISION_RE = re.compile(r'fm-(?:wake-drain|watch-arm|session-start|spawn|send|control|teardown)\.sh')


def parse_ts(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp()
    except ValueError:
        return None


def slugify(path):
    return re.sub(r'[^A-Za-z0-9]', '-', path)


def price_for(model):
    best = None
    for prefix in PRICES:
        if model.startswith(prefix) and (best is None or len(prefix) > len(best)):
            best = prefix
    return best


class Call(object):
    __slots__ = ('ts', 'model', 'speed', 'inp', 'cr', 'cw', 'cw5', 'cw1', 'out',
                 'sid', 'turn', 'sub', 'usd', 'ctx', 'priced')

    def merge(self, other):
        for field in ('inp', 'cr', 'cw', 'cw5', 'cw1', 'out'):
            setattr(self, field, max(getattr(self, field), getattr(other, field)))
        if other.ts is not None and (self.ts is None or other.ts < self.ts):
            self.ts = other.ts
        self.speed = self.speed or other.speed

    def finish(self):
        self.ctx = self.inp + self.cr + self.cw
        prefix = price_for(self.model)
        self.priced = prefix is not None
        if not self.priced:
            self.usd = 0.0
            return
        p_in, p_out, p_read, p_w5, p_w1 = PRICES[prefix]
        cw5, cw1 = self.cw5, self.cw1
        if cw5 == 0 and cw1 == 0:
            cw5 = self.cw
        scale = 1.0
        if prefix in LONG_PROMPT and self.ctx > LONG_PROMPT[prefix][0]:
            scale = LONG_PROMPT[prefix][1]
        if self.speed == 'fast':
            scale *= FAST_MULTIPLIER
        self.usd = scale * (self.inp * p_in + self.out * p_out + self.cr * p_read +
                            cw5 * p_w5 + cw1 * p_w1) / 1e6


def call_tokens(c):
    return c.inp + c.cr + c.cw + c.out


class Session(object):
    def __init__(self, sid):
        self.sid = sid
        self.cwd = None
        self.launched = None
        self.doorbell_home = None
        self.status = Counter()
        self.supervised = Counter()
        self.turns = []
        self.home = None
        self.role = None
        self.task = None
        self.first = None
        self.last = None
        self.cost_segments = []


class Homes(object):
    """Known homes: the root (FM_HOME) first, then its registered secondmates."""

    def __init__(self, pairs, user_home):
        self.forms = []
        self.root = pairs[0][0]
        for hid, path in pairs:
            for form in {os.path.abspath(path), os.path.realpath(path)}:
                self.forms.append((form.rstrip('/') or '/', hid))
        self.forms.sort(key=lambda f: -len(f[0]))
        self.slugs = sorted(((slugify(f), hid) for f, hid in self.forms), key=lambda s: -len(s[0]))
        self.user_home = user_home
        alternatives = set()
        for form, _hid in self.forms:
            alternatives.add(re.escape(form))
            if user_home and form.startswith(user_home + '/'):
                alternatives.add(re.escape('~' + form[len(user_home):]))
        self.status_re = re.compile(
            r'(' + '|'.join(sorted(alternatives, key=len, reverse=True)) +
            r')/state/([A-Za-z0-9][A-Za-z0-9._-]*)\.status')
        self.legacy_pool = (user_home + '/.treehouse/') if user_home else None

    def lookup(self, path):
        """(home id, path relative to it) for the longest known home containing path."""
        if not path:
            return None
        for form, hid in self.forms:
            if path == form:
                return hid, ''
            if path.startswith(form + '/'):
                return hid, path[len(form) + 1:]
        return None

    def home_of(self, raw):
        """The home a path names exactly, accepting shell quoting and ~."""
        raw = raw.strip('\'"').rstrip(';').rstrip('/')
        if raw.startswith('~/') and self.user_home:
            raw = self.user_home + raw[1:]
        found = self.lookup(raw)
        return found[0] if found and found[1] == '' else None

    def role_for_rel(self, hid, rel):
        if rel == '':
            return ROLE_MAIN if hid == self.root else ROLE_SM
        if rel == 'state/.treehouse' or rel.startswith('state/.treehouse/'):
            return ROLE_CREW
        return ROLE_HAND


def first_prompt_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and block.get('type') == 'text':
                parts.append(block.get('text') or '')
        return '\n'.join(parts)
    return ''


def is_tool_result(record):
    if 'toolUseResult' in record:
        return True
    content = (record.get('message') or {}).get('content')
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get('type') == 'tool_result':
                return True
    return False


def scan_claude_file(path, sid, is_sub, sessions, homes, stats):
    session = sessions.get(sid)
    if session is None:
        session = sessions[sid] = Session(sid)
    local = {}
    turn = len(session.turns) - 1 if session.turns and not is_sub else None
    with open(path, 'rb') as fh:
        for line in fh:
            if line.startswith(b'{"type":"'):
                if line.startswith(b'{"type":"cost-state"'):
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    total = record.get('totalCostUSD')
                    if isinstance(total, (int, float)) and not is_sub:
                        segments = session.cost_segments
                        if segments and total >= segments[-1]:
                            segments[-1] = total
                        else:
                            segments.append(total)
                    continue
                if not (line.startswith(b'{"type":"user"') or line.startswith(b'{"type":"assistant"')):
                    continue
            if b'.status' in line:
                for form, task in homes.status_re.findall(line.decode('utf-8', 'replace')):
                    hid = homes.home_of(form)
                    if hid is not None:
                        session.status[(hid, task)] += 1
            is_user = b'"type":"user"' in line
            is_assistant = b'"type":"assistant"' in line
            if not (is_user or is_assistant):
                if session.cwd is None and b'"cwd":"' in line:
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    if not is_sub and isinstance(record.get('cwd'), str):
                        session.cwd = record['cwd']
                continue
            # A tool result is most of a transcript's bytes and never starts a
            # turn; the unescaped markers cannot occur inside a JSON string.
            if is_user and not is_assistant and (is_sub or session.cwd is not None) and (
                    is_sub or b'"toolUseResult"' in line or b'"type":"tool_result"' in line):
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            rtype = record.get('type')
            if not is_sub and session.cwd is None and isinstance(record.get('cwd'), str):
                session.cwd = record['cwd']
            if rtype == 'user':
                if is_sub or record.get('isMeta') or is_tool_result(record):
                    continue
                origin = record.get('origin')
                kind = origin.get('kind') if isinstance(origin, dict) else None
                session.turns.append((parse_ts(record.get('timestamp')), kind or 'unknown'))
                turn = len(session.turns) - 1
                if session.launched is None:
                    text = first_prompt_text((record.get('message') or {}).get('content'))
                    match = DOORBELL_RE.search(text)
                    session.launched = bool(match) or 'FIRSTMATE_OP:' in text
                    if match:
                        session.doorbell_home = homes.home_of(match.group(1))
            elif rtype == 'assistant':
                message = record.get('message') or {}
                model = message.get('model') or 'unknown'
                if model == '<synthetic>':
                    stats['synthetic'] += 1
                    continue
                if b'FM_HOME=' in line:
                    for block in message.get('content') or []:
                        if not isinstance(block, dict) or block.get('type') != 'tool_use':
                            continue
                        command = (block.get('input') or {}).get('command')
                        if not isinstance(command, str) or not SUPERVISION_RE.search(command):
                            continue
                        named = [homes.home_of(raw) for raw in FM_HOME_RE.findall(command)]
                        named = [hid for hid in named if hid is not None]
                        if named:
                            session.supervised[named[0]] += 1
                usage = message.get('usage')
                if not isinstance(usage, dict):
                    continue
                key = message.get('id') or record.get('requestId')
                if not key:
                    continue
                creation = usage.get('cache_creation') if isinstance(usage.get('cache_creation'), dict) else {}
                call = Call()
                call.ts = parse_ts(record.get('timestamp'))
                call.model = model
                call.speed = usage.get('speed')
                call.inp = int(usage.get('input_tokens') or 0)
                call.cr = int(usage.get('cache_read_input_tokens') or 0)
                call.cw = int(usage.get('cache_creation_input_tokens') or 0)
                call.cw5 = int(creation.get('ephemeral_5m_input_tokens') or 0)
                call.cw1 = int(creation.get('ephemeral_1h_input_tokens') or 0)
                call.out = int(usage.get('output_tokens') or 0)
                call.sid = sid
                call.turn = turn
                call.sub = is_sub
                if key in local:
                    local[key].merge(call)
                else:
                    local[key] = call
    return local


def claude_files(root):
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            if name.endswith('.jsonl'):
                files.append(os.path.join(dirpath, name))
    return files


def scan_claude(root, homes, stats):
    sessions = {}
    calls = {}
    if not os.path.isdir(root):
        return sessions, calls
    for path in claude_files(root):
        parts = path[len(root):].strip('/').split('/')
        if len(parts) >= 4 and parts[-2] == 'subagents':
            sid, is_sub = parts[-3], True
        elif len(parts) == 2:
            sid, is_sub = parts[1][:-len('.jsonl')], False
        else:
            continue
        stats['files'] += 1
        try:
            local = scan_claude_file(path, sid, is_sub, sessions, homes, stats)
        except OSError:
            stats['unreadable'] += 1
            continue
        for key, call in local.items():
            if key in calls:
                stats['duplicates'] += 1
                continue
            call.finish()
            calls[key] = call
    return sessions, calls


def classify(sessions, homes):
    def by_slug(slug):
        for home_slug, hid in homes.slugs:
            if slug == home_slug:
                return hid, homes.role_for_rel(hid, '')
            if slug.startswith(home_slug + '-state--treehouse-'):
                return hid, ROLE_CREW
            if slug.startswith(home_slug + '-'):
                return hid, ROLE_HAND
        return OUTSIDE, ROLE_OUT

    def best_status(session, prefer):
        options = [(count, hid, task) for (hid, task), count in session.status.items()
                   if not task.startswith('secondmate-')]
        if prefer is not None:
            own = [o for o in options if o[1] == prefer]
            options = own or options
        if not options:
            return None
        options.sort(key=lambda o: (-o[0], o[1], o[2]))
        return options[0][1], options[0][2]

    nested = {}
    for session in sessions.values():
        cwd = session.cwd or ''
        match = NESTED_RE.search(cwd)
        if match:
            nested[session.sid] = match
            continue
        found = homes.lookup(cwd)
        if found:
            hid, rel = found
            role = homes.role_for_rel(hid, rel)
            if role == ROLE_HAND and session.launched:
                role = ROLE_CREW
            session.home, session.role = hid, role
        else:
            status = best_status(session, None)
            if session.supervised:
                hid = sorted(session.supervised.items(), key=lambda kv: (-kv[1], kv[0]))[0][0]
                session.home, session.role = hid, homes.role_for_rel(hid, '')
            elif session.launched and (session.doorbell_home or status):
                session.home, session.role = session.doorbell_home or status[0], ROLE_CREW
            elif homes.legacy_pool and cwd.startswith(homes.legacy_pool) and status:
                session.home, session.role = status[0], ROLE_CREW
            else:
                session.home, session.role = OUTSIDE, ROLE_OUT
        if session.role == ROLE_CREW:
            status = best_status(session, session.home)
            if status:
                session.task = status[1]
    for _ in range(8):
        pending = False
        for sid, match in nested.items():
            session = sessions[sid]
            if session.role is not None:
                continue
            parent = sessions.get(match.group(2))
            if parent is not None and parent.sid != sid:
                if parent.role is None:
                    pending = True
                    continue
                session.home, session.role, session.task = parent.home, parent.role, parent.task
            else:
                session.home, session.role = by_slug(match.group(1))
        if not pending:
            break
    for session in sessions.values():
        if session.role is None:
            session.home, session.role = OUTSIDE, ROLE_OUT


def assign_spans(sessions, calls):
    for call in calls.values():
        session = sessions[call.sid]
        if call.ts is None:
            continue
        if session.first is None or call.ts < session.first:
            session.first = call.ts
        if session.last is None or call.ts > session.last:
            session.last = call.ts


def inherit_helper_tasks(sessions):
    by_cwd = defaultdict(list)
    for session in sessions.values():
        if session.role == ROLE_CREW and session.task and session.first is not None:
            by_cwd[session.cwd].append(session)
    for session in sessions.values():
        if session.role != ROLE_CREW or session.task or session.first is None:
            continue
        owners = [o for o in by_cwd.get(session.cwd, ()) if o.first <= session.first <= o.last]
        if owners:
            owner = max(owners, key=lambda o: o.first)
            session.task = owner.task


def assign_subagent_turns(sessions, calls):
    starts = {}
    for call in calls.values():
        if not call.sub or call.ts is None:
            continue
        session = sessions[call.sid]
        if session.sid not in starts:
            starts[session.sid] = [t[0] if t[0] is not None else float('-inf') for t in session.turns]
        index = bisect.bisect_right(starts[session.sid], call.ts) - 1
        call.turn = index if index >= 0 else None


def read_cycle_logs(home_pairs, root_state):
    logs = {}
    for index, (hid, path) in enumerate(home_pairs):
        rows = []
        state = root_state if index == 0 else os.path.join(path, 'state')
        try:
            with open(os.path.join(state, '.watch-cycle-exits.log'), 'r', errors='replace') as fh:
                for line in fh:
                    fields = dict(part.split('=', 1) for part in line.rstrip('\n').split('\t') if '=' in part)
                    try:
                        rows.append((int(fields['ended_at']), int(fields.get('started_at', fields['ended_at'])),
                                     fields.get('reason', 'unknown')))
                    except (KeyError, ValueError):
                        continue
        except OSError:
            pass
        rows.sort()
        logs[hid] = rows
    return logs


def count_other(totals, key, inp, cached, out):
    """Tally one non-Claude call as [calls, input, cached input, output, zero-usage calls]."""
    row = totals[key]
    row[0] += 1
    row[1] += inp
    row[2] += cached
    row[3] += out
    row[4] += 1 if inp + out == 0 else 0


def scan_codex(root, homes, start, end):
    totals = defaultdict(lambda: [0, 0, 0, 0, 0])
    if not os.path.isdir(root):
        return totals
    seen = set()
    for path in claude_files(root):
        try:
            if os.path.getmtime(path) < start:
                continue
            cwd = None
            with open(path, 'rb') as fh:
                for line in fh:
                    if cwd is None and line.startswith(b'{') and b'"session_meta"' in line:
                        try:
                            record = json.loads(line)
                        except ValueError:
                            continue
                        if record.get('type') == 'session_meta':
                            cwd = (record.get('payload') or {}).get('cwd')
                            continue
                    if not line.startswith(b'{') or b'"token_usage_record"' not in line:
                        continue
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    if record.get('type') != 'token_usage_record':
                        continue
                    ts = parse_ts(record.get('timestamp'))
                    payload = record.get('payload') or {}
                    key = payload.get('response_id') or (path, record.get('ordinal'))
                    if ts is None or not (start <= ts < end) or key in seen:
                        continue
                    seen.add(key)
                    usage = payload.get('usage') or {}
                    found = homes.lookup(cwd or '')
                    count_other(totals, ('codex', found[0] if found else OUTSIDE),
                                int(usage.get('input_tokens') or 0), int(usage.get('cached_input_tokens') or 0),
                                int(usage.get('output_tokens') or 0))
        except OSError:
            continue
    return totals


def scan_pi(root, homes, start, end):
    totals = defaultdict(lambda: [0, 0, 0, 0, 0])
    if not os.path.isdir(root):
        return totals
    for path in claude_files(root):
        try:
            if os.path.getmtime(path) < start:
                continue
            cwd = None
            seen = set()
            with open(path, 'rb') as fh:
                for line in fh:
                    if cwd is None and line.startswith(b'{"type":"session"'):
                        try:
                            cwd = json.loads(line).get('cwd')
                        except ValueError:
                            pass
                        continue
                    if b'"assistant"' not in line or b'"usage"' not in line:
                        continue
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    message = record.get('message') or {}
                    if record.get('type') != 'message' or message.get('role') != 'assistant':
                        continue
                    ts = parse_ts(record.get('timestamp'))
                    if ts is None or not (start <= ts < end) or record.get('id') in seen:
                        continue
                    seen.add(record.get('id'))
                    usage = message.get('usage') or {}
                    found = homes.lookup(cwd or '')
                    count_other(totals, ('pi ' + str(message.get('provider') or 'unknown'),
                                         found[0] if found else OUTSIDE),
                                sum(int(usage.get(k) or 0) for k in ('input', 'cacheRead', 'cacheWrite')),
                                int(usage.get('cacheRead') or 0), int(usage.get('output') or 0))
        except OSError:
            continue
    return totals


def quota_reading(path, note):
    """(reading dict or None, one-line note)."""
    if path is None:
        return None, note or 'quota-axi was not consulted'
    try:
        with open(path) as fh:
            snapshot = json.load(fh)
    except (OSError, ValueError):
        return None, 'quota-axi returned output this report could not read'
    rows = [p for p in snapshot.get('providers') or [] if p.get('provider') == 'claude']
    rows.sort(key=lambda p: p.get('accountKey') != 'default')
    if not rows:
        return None, 'quota-axi reported no Claude account on this machine'
    row = rows[0]
    state = row.get('state') or {}
    for window in row.get('windows') or []:
        if window.get('id') == 'seven_day' and isinstance(window.get('percentRemaining'), (int, float)):
            resets = parse_ts(window.get('resetsAt'))
            if resets is None:
                break
            used = round(100 - float(window['percentRemaining']), 1)
            return {
                'used_pct': int(used) if used == int(used) else used,
                'resets_at': resets,
                'sampled_at': parse_ts(state.get('refreshedAt')) or parse_ts(snapshot.get('generatedAt')) or time.time(),
                'stale': bool(state.get('stale')),
            }, None
    detail = ', '.join(str(v) for v in (state.get('status'), state.get('reason') or state.get('error')) if v)
    remedy = state.get('remedyCommand')
    line = 'quota-axi has no Claude seven-day reading' + (' (' + detail + ')' if detail else '')
    if remedy:
        line += '; running `' + remedy + '` once would allow it'
    return None, line


class Fmt(object):
    @staticmethod
    def n(value):
        return '{:,}'.format(int(value))

    @staticmethod
    def m(value):
        return '{:,.1f}'.format(value / 1e6)

    @staticmethod
    def usd(value):
        return '{:,.2f}'.format(value)

    @staticmethod
    def pct(part, whole):
        return '{:.1f}'.format(100.0 * part / whole) if whole else '-'

    @staticmethod
    def k(value):
        return '{:,}k'.format(int(round(value / 1000.0)))


def table(out, header, rows, right=None):
    right = set(range(1, len(header))) if right is None else set(right)
    out.append('| ' + ' | '.join(header) + ' |')
    out.append('| ' + ' | '.join('---:' if i in right else '---' for i in range(len(header))) + ' |')
    for row in rows:
        out.append('| ' + ' | '.join(str(cell) for cell in row) + ' |')
    out.append('')


def week_key(ts):
    day = dt.datetime.fromtimestamp(ts).date()
    return (day - dt.timedelta(days=day.weekday())).isoformat()


def week_bounds(key):
    start = dt.datetime.strptime(key, '%Y-%m-%d')
    return start.timestamp(), (start + dt.timedelta(days=7)).timestamp()


def fmt_local(ts):
    return dt.datetime.fromtimestamp(round(ts / 60.0) * 60).strftime('%Y-%m-%d %H:%M')


def utc_iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def tally(calls):
    total = [0, 0, 0.0]
    for c in calls:
        total[0] += 1
        total[1] += call_tokens(c)
        total[2] += c.usd
    return total


def load_history(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
        if isinstance(data, dict) and data.get('schema') == 1:
            data.setdefault('weeks', {})
            data.setdefault('limit_windows', {})
            return data, None
        return {'schema': 1, 'weeks': {}, 'limit_windows': {}}, 'ignored an unrecognised history file'
    except FileNotFoundError:
        return {'schema': 1, 'weeks': {}, 'limit_windows': {}}, None
    except (OSError, ValueError):
        return {'schema': 1, 'weeks': {}, 'limit_windows': {}}, 'ignored an unreadable history file'


def update_history(history, calls, sessions, now, retention_days, reading, window_tally):
    weeks = defaultdict(lambda: {'calls': 0, 'tokens': 0, 'list_usd': 0.0,
                                 'by_role': {r: [0, 0, 0.0] for r in ROLES}})
    for c in calls.values():
        if c.ts is None:
            continue
        row = weeks[week_key(c.ts)]
        role = sessions[c.sid].role
        row['calls'] += 1
        row['tokens'] += call_tokens(c)
        row['list_usd'] += c.usd
        cell = row['by_role'][role]
        cell[0] += 1
        cell[1] += call_tokens(c)
        cell[2] += c.usd
    horizon = now - retention_days * 86400
    for key, row in weeks.items():
        start, end = week_bounds(key)
        complete = end <= now and start >= horizon
        stored = history['weeks'].get(key)
        if stored is not None and stored.get('calls', 0) > row['calls']:
            continue
        if stored is not None and stored.get('complete'):
            complete = True
        history['weeks'][key] = {
            'calls': row['calls'], 'tokens': row['tokens'], 'list_usd': round(row['list_usd'], 4),
            'by_role': {r: [v[0], v[1], round(v[2], 4)] for r, v in row['by_role'].items() if v[0]},
            'complete': complete, 'updated_at': utc_iso(now),
        }
    if reading is not None:
        # quota-axi's reset time drifts by about a second between readings;
        # windows are seven days apart, so one within an hour is the same window.
        key = utc_iso(round(reading['resets_at'] / 60.0) * 60)
        for known in history['limit_windows']:
            known_ts = parse_ts(known)
            if known_ts is not None and abs(known_ts - reading['resets_at']) < 3600:
                key = known
                break
        stored = history['limit_windows'].get(key)
        if stored is None or stored.get('sampled_at', '') <= utc_iso(reading['sampled_at']):
            history['limit_windows'][key] = {
                'used_pct': reading['used_pct'], 'sampled_at': utc_iso(reading['sampled_at']),
                'calls': window_tally[0], 'tokens': window_tally[1], 'list_usd': round(window_tally[2], 4),
            }


def write_history(path, history):
    tmp = path + '.tmp.' + str(os.getpid())
    with open(tmp, 'w') as fh:
        json.dump(history, fh, indent=1, sort_keys=True)
        fh.write('\n')
    os.replace(tmp, path)


def add(cell, call):
    """Accumulate one call into a [sessions, calls, tokens, usd] cell."""
    cell[0].add(call.sid)
    cell[1] += 1
    cell[2] += call_tokens(call)
    cell[3] += call.usd


def new_cell():
    return [set(), 0, 0, 0.0]


class Report(object):
    def __init__(self, args):
        self.args = args
        self.began = time.time()
        self.cpu_began = time.process_time()
        self.user_home = os.path.expanduser('~')
        self.homes = Homes(args.home, self.user_home)
        self.stats = Counter()
        self.claude_dir = os.environ.get('CLAUDE_CONFIG_DIR') or os.path.join(self.user_home, '.claude')
        self.sessions, self.calls = scan_claude(os.path.join(self.claude_dir, 'projects'), self.homes, self.stats)
        classify(self.sessions, self.homes)
        assign_spans(self.sessions, self.calls)
        inherit_helper_tasks(self.sessions)
        assign_subagent_turns(self.sessions, self.calls)
        self.retention_days = self.read_retention()

        through = dt.datetime.strptime(args.through, '%Y-%m-%d') if args.through else dt.datetime.now()
        self.end = dt.datetime(through.year, through.month, through.day) + dt.timedelta(days=1)
        self.start = self.end - dt.timedelta(days=args.days)
        w_start, w_end = self.start.timestamp(), self.end.timestamp()
        self.now = time.time()
        self.window = [c for c in self.calls.values() if c.ts is not None and w_start <= c.ts < w_end]
        self.total_calls, self.total_tokens, self.total_usd = tally(self.window)
        self.crew_window = [c for c in self.window if self.role(c) == ROLE_CREW]
        self.crew_usd = sum(c.usd for c in self.crew_window)

        self.reading, self.quota_note = quota_reading(args.quota_file, args.quota_note)
        self.limit_tally = [0, 0, 0.0]
        if self.reading is not None:
            opened = self.reading['resets_at'] - 7 * 86400
            self.limit_tally = tally(c for c in self.calls.values() if c.ts is not None and opened <= c.ts <= self.now)

        history_path = os.path.join(args.state_dir, 'token-report-history.json')
        self.history, self.history_note = load_history(history_path)
        update_history(self.history, self.calls, self.sessions, self.now, self.retention_days, self.reading,
                       self.limit_tally)
        try:
            write_history(history_path, self.history)
        except OSError as err:
            self.history_note = 'could not write the history file ({})'.format(err.strerror)

        self.others = scan_codex(
            os.path.join(os.environ.get('CODEX_HOME') or os.path.join(self.user_home, '.codex'), 'sessions'),
            self.homes, w_start, w_end)
        self.others.update(scan_pi(
            os.path.join(os.environ.get('PI_CODING_AGENT_DIR') or os.path.join(self.user_home, '.pi', 'agent'),
                         'sessions'), self.homes, w_start, w_end))
        self.supervisor_turns = self.collect_supervisor_turns()
        self.out = []

    def read_retention(self):
        try:
            with open(os.path.join(self.claude_dir, 'settings.json')) as fh:
                configured = json.load(fh).get('cleanupPeriodDays')
            if isinstance(configured, int) and configured > 0:
                return configured
        except (OSError, ValueError, AttributeError):
            pass
        return 30

    def session(self, call):
        return self.sessions[call.sid]

    def role(self, call):
        return self.sessions[call.sid].role

    def collect_supervisor_turns(self):
        turns = {}
        for c in self.window:
            if self.role(c) in SUPERVISOR_ROLES and c.turn is not None:
                turns.setdefault((c.sid, c.turn), []).append(c)
        return turns

    def render(self):
        for section in (self.header, self.totals, self.by_role, self.by_home, self.by_model, self.by_band,
                        self.supervisors, self.wake_reasons, self.crew_tasks, self.other_harnesses, self.weekly):
            section()
        return '\n'.join(self.out).rstrip('\n') + '\n'

    def heading(self, title):
        self.out.extend(['## ' + title, ''])

    def header(self):
        out = self.out
        zone = dt.datetime.now().astimezone().strftime('%z')
        out.append('# Claude token report')
        out.append('')
        out.append('Window: {} to {} ({} days, local time {}). Scanned {} in {:.0f} s ({:.0f} s CPU).'.format(
            self.start.strftime('%Y-%m-%d'), (self.end - dt.timedelta(days=1)).strftime('%Y-%m-%d'), self.args.days,
            zone, fmt_local(self.now), time.time() - self.began, time.process_time() - self.cpu_began))
        out.append('Homes: ' + ', '.join('{}={}'.format(hid, path) for hid, path in self.args.home) + '.')
        out.append('')
        out.append('How to read these numbers:')
        out.append('- Dollars are API list price (Anthropic first-party rates cached {}), a proxy for weight, not the '
                   'subscription meter: how the weekly limit weighs cache reads, cache writes, and output is not '
                   'published. Compare the token % and $ % columns to see both rulers.'.format(PRICES_AS_OF))
        out.append('- Claude Code transcripts on this machine only: other machines and Claude Desktop or web use are '
                   'not counted, and Claude Code deletes transcripts after {} days.'.format(self.retention_days))
        out.append('- {} files, {} sessions, {} calls after removing {} duplicate message ids and {} synthetic records.'
                   .format(Fmt.n(self.stats['files']), Fmt.n(len(self.sessions)), Fmt.n(len(self.calls)),
                           Fmt.n(self.stats['duplicates']), Fmt.n(self.stats['synthetic'])))
        per_session = defaultdict(float)
        for c in self.calls.values():
            per_session[c.sid] += c.usd
        own = [(sum(s.cost_segments), per_session[s.sid]) for s in self.sessions.values() if s.cost_segments]
        own_total = sum(o for o, _mine in own)
        if own_total > 0:
            out.append("- Arithmetic check: for the {} sessions carrying Claude Code's own cost record, this report's "
                       "list price is {:.0f}% of Claude Code's figure (all retained history, not just this window)."
                       .format(len(own), 100.0 * sum(mine for _o, mine in own) / own_total))
        unpriced = Counter(c.model for c in self.window if not c.priced)
        if unpriced:
            out.append('- No list price known, counted at $0: ' + ', '.join(
                '{} ({} calls)'.format(m, Fmt.n(n)) for m, n in unpriced.most_common()) + '.')
        tasked = sum(c.usd for c in self.crew_window if self.session(c).task)
        out.append("- Home and role come from each session's working directory. Crew tasks are inferred from "
                   'status-file paths and cover {}% of crew dollars here.'.format(Fmt.pct(tasked, self.crew_usd)))
        out.append('')
        reading = self.reading
        if reading is None:
            out.append('Claude seven-day limit: not shown - {}.'.format(self.quota_note))
        else:
            out.append('Claude seven-day limit: {:g}% used, resets {} (quota-axi reading of {}{}).'.format(
                reading['used_pct'], fmt_local(reading['resets_at']), fmt_local(reading['sampled_at']),
                ', stale' if reading['stale'] else ''))
            per_point = ''
            if reading['used_pct'] > 0:
                per_point = ', about ${} list per 1% of the week'.format(
                    Fmt.usd(self.limit_tally[2] / reading['used_pct']))
            out.append('This machine since that window opened {}: {} calls, {}M tokens, ${} list price{}.'.format(
                fmt_local(reading['resets_at'] - 7 * 86400), Fmt.n(self.limit_tally[0]), Fmt.m(self.limit_tally[1]),
                Fmt.usd(self.limit_tally[2]), per_point))
        out.append('')

    def share_row(self, cell):
        return [Fmt.n(len(cell[0])), Fmt.n(cell[1]), Fmt.m(cell[2]), Fmt.pct(cell[2], self.total_tokens),
                Fmt.usd(cell[3]), Fmt.pct(cell[3], self.total_usd)]

    def totals(self):
        self.heading('Totals')
        table(self.out, ['Calls', 'Tokens (M)', 'List $'],
              [[Fmt.n(self.total_calls), Fmt.m(self.total_tokens), Fmt.usd(self.total_usd)]], right={0, 1, 2})

    def by_role(self):
        self.heading('By role')
        cells = defaultdict(new_cell)
        for c in self.window:
            add(cells[self.role(c)], c)
        table(self.out, ['Role', 'Sessions', 'Calls', 'Tokens (M)', 'Token %', 'List $', '$ %'],
              [[r] + self.share_row(cells[r]) for r in ROLES if r in cells])

    def by_home(self):
        self.heading('By home and role')
        cells = defaultdict(new_cell)
        for c in self.window:
            s = self.session(c)
            add(cells[(s.home, '(all)')], c)
            add(cells[(s.home, s.role)], c)
        rows = []
        for hid in sorted({k[0] for k in cells}, key=lambda h: -cells[(h, '(all)')][3]):
            for role in ('(all)',) + ROLES:
                if (hid, role) in cells:
                    rows.append([hid if role == '(all)' else '', role] + self.share_row(cells[(hid, role)]))
        table(self.out, ['Home', 'Role', 'Sessions', 'Calls', 'Tokens (M)', 'Token %', 'List $', '$ %'], rows,
              right=range(2, 8))

    def by_model(self):
        self.heading('By model')
        cells = defaultdict(new_cell)
        for c in self.window:
            add(cells[c.model], c)
        table(self.out, ['Model', 'Calls', 'Tokens (M)', 'Token %', 'List $', '$ %'],
              [[m] + self.share_row(v)[1:] for m, v in sorted(cells.items(), key=lambda kv: -kv[1][3])])
        sub_usd = sum(c.usd for c in self.window if c.sub)
        self.out.append('Task-tool subagents: {}% of list $; main threads: {}%.'.format(
            Fmt.pct(sub_usd, self.total_usd), Fmt.pct(self.total_usd - sub_usd, self.total_usd)))
        classes = (sum(c.inp for c in self.window), sum(c.cr for c in self.window), sum(c.cw for c in self.window),
                   sum(c.out for c in self.window))
        self.out.append('Raw tokens: input {}%, cache reads {}%, cache writes {}%, output {}%.'.format(
            *[Fmt.pct(v, self.total_tokens) for v in classes]))
        self.out.append('')

    def by_band(self):
        self.heading('By peak-context band')
        peaks = {}
        sessions = defaultdict(new_cell)
        for c in self.window:
            peaks[c.sid] = max(peaks.get(c.sid, 0), c.ctx)
            add(sessions[c.sid], c)
        bands = defaultdict(lambda: [0, 0, 0.0])
        for sid, peak in peaks.items():
            label = next(lbl for limit, lbl in BANDS if limit is None or peak < limit)
            bands[label][0] += 1
            bands[label][1] += sessions[sid][1]
            bands[label][2] += sessions[sid][3]
        table(self.out, ['Peak context', 'Sessions', 'Session %', 'Calls', 'List $', '$ %', 'Cents per call'],
              [[label, Fmt.n(v[0]), Fmt.pct(v[0], len(peaks)), Fmt.n(v[1]), Fmt.usd(v[2]),
                Fmt.pct(v[2], self.total_usd), '{:.1f}'.format(100.0 * v[2] / v[1]) if v[1] else '-']
               for label, v in ((lbl, bands[lbl]) for _limit, lbl in BANDS if lbl in bands)])
        by_role = defaultdict(list)
        for sid, peak in peaks.items():
            by_role[self.sessions[sid].role].append(peak)
        self.out.append('Median peak context by role: ' + ', '.join(
            '{} {}'.format(r, Fmt.k(statistics.median(by_role[r]))) for r in ROLES if by_role.get(r)) + '.')
        self.out.append('')

    def supervisors(self):
        self.heading('Supervisor turns')
        sup_usd = sum(c.usd for c in self.window if self.role(c) in SUPERVISOR_ROLES)
        origins = defaultdict(lambda: [0, 0.0])
        homes = defaultdict(lambda: {'wakes': 0, 'short': 0, 'ctx': [], 'wake_usd': 0.0, 'typed': 0,
                                     'typed_usd': 0.0, 'cold': 0, 'cold_usd': 0.0})
        for (sid, index), calls in self.supervisor_turns.items():
            origin = self.sessions[sid].turns[index][1]
            usd = sum(c.usd for c in calls)
            row = homes[self.sessions[sid].home]
            origins[origin][0] += 1
            origins[origin][1] += usd
            if origin == WAKE:
                row['wakes'] += 1
                row['short'] += 1 if len(calls) <= 2 else 0
                row['ctx'].append(min(calls, key=lambda c: c.ts).ctx)
                row['wake_usd'] += usd
            elif origin == TYPED:
                row['typed'] += 1
                row['typed_usd'] += usd
        for c in self.window:
            if self.role(c) in SUPERVISOR_ROLES and c.cw >= COLD_REWRITE:
                row = homes[self.session(c).home]
                row['cold'] += 1
                row['cold_usd'] += c.usd
        labels = {WAKE: 'wake (monitoring notification)', TYPED: 'typed into the pane', 'peer': 'peer message'}
        table(self.out, ['Turn origin', 'Turns', 'List $', 'Share of supervisor $'],
              [[labels.get(o, o), Fmt.n(v[0]), Fmt.usd(v[1]), Fmt.pct(v[1], sup_usd)]
               for o, v in sorted(origins.items(), key=lambda kv: -kv[1][1])])
        rows = []
        for hid, row in sorted(homes.items(), key=lambda kv: -kv[1]['wake_usd']):
            rows.append([hid, Fmt.n(row['wakes']), '{:.1f}'.format(row['wakes'] / float(self.args.days)),
                         Fmt.pct(row['short'], row['wakes']),
                         Fmt.k(statistics.median(row['ctx'])) if row['ctx'] else '-', Fmt.usd(row['wake_usd']),
                         Fmt.n(row['typed']), Fmt.usd(row['typed_usd']), Fmt.n(row['cold']), Fmt.usd(row['cold_usd'])])
        table(self.out, ['Home', 'Wake turns', 'Per day', '% with 1-2 calls', 'Median context at wake', 'Wake $',
                         'Typed turns', 'Typed $', 'Rewrites of 100k+', 'Rewrite $'], rows)

    def wake_reasons(self):
        self.heading('Wake turns by monitoring exit reason')
        logs = read_cycle_logs(self.args.home, self.args.state_dir)
        reasons = defaultdict(lambda: [0, 0.0])
        for (sid, index), calls in self.supervisor_turns.items():
            session = self.sessions[sid]
            started, origin = session.turns[index]
            if origin != WAKE:
                continue
            rows = logs.get(session.home) or []
            if started is None or not rows or started < rows[0][1]:
                label = "before this home's cycle log begins"
            else:
                pos = bisect.bisect_right(rows, (started + 5, float('inf'), '')) - 1
                if pos >= 0 and rows[pos][0] >= started - 900:
                    label = rows[pos][2]
                else:
                    label = 'no cycle exit within 15 minutes before'
            reasons[label][0] += 1
            reasons[label][1] += sum(c.usd for c in calls)
        table(self.out, ['Exit reason', 'Wake turns', 'List $'],
              [[r, Fmt.n(v[0]), Fmt.usd(v[1])] for r, v in sorted(reasons.items(), key=lambda kv: -kv[1][1])])

    def crew_tasks(self):
        self.heading('Top crew tasks')
        cells = defaultdict(new_cell)
        for c in self.crew_window:
            s = self.session(c)
            add(cells[(s.task or '(no task found)', s.home)], c)
        ranked = sorted(cells.items(), key=lambda kv: -kv[1][3])[:self.args.top]
        table(self.out, ['Task', 'Home', 'Sessions', 'Calls', 'List $', '% of crew $'],
              [[task, hid, Fmt.n(len(v[0])), Fmt.n(v[1]), Fmt.usd(v[3]), Fmt.pct(v[3], self.crew_usd)]
               for (task, hid), v in ranked], right=range(2, 6))

    def other_harnesses(self):
        self.heading('Other harnesses (counts only, not priced, not in the totals above)')
        if not self.others:
            self.out.extend(['No Codex or Pi calls in this window.', ''])
            return
        table(self.out, ['Harness', 'Home', 'Calls', 'Input (M)', 'Of which cached (M)', 'Output (M)',
                         'Calls with zero usage'],
              [[h, hid, Fmt.n(v[0]), Fmt.m(v[1]), Fmt.m(v[2]), Fmt.m(v[3]), Fmt.n(v[4])]
               for (h, hid), v in sorted(self.others.items(), key=lambda kv: (kv[0][0], -kv[1][0]))],
              right=range(2, 7))

    def weekly(self):
        self.heading('Weekly history')
        weeks = self.history['weeks']
        rows = []
        for key in sorted(weeks)[-self.args.weeks:]:
            row = weeks[key]
            usd = row.get('list_usd') or 0.0
            by_role = row.get('by_role') or {}
            shares = [Fmt.pct(sum((by_role.get(r) or [0, 0, 0.0])[2] for r in names), usd)
                      for names in (SUPERVISOR_ROLES, (ROLE_CREW,), (ROLE_HAND,), (ROLE_OUT,))]
            if row.get('complete'):
                coverage = 'complete'
            else:
                coverage = 'in progress' if week_bounds(key)[1] > self.now else 'partial'
            rows.append([key, Fmt.n(row.get('calls', 0)), Fmt.m(row.get('tokens', 0)), Fmt.usd(usd)] + shares +
                        [coverage])
        table(self.out, ['Week from', 'Calls', 'Tokens (M)', 'List $', 'Supervisors $ %', 'Crew $ %',
                         'Hand-started $ %', 'Outside $ %', 'Coverage'], rows, right=range(1, 8))
        self.out.append("Weeks start Monday, local time. Partial means some of that week's transcripts were "
                        'already deleted when it was first recorded.')
        self.out.append('')
        windows = self.history['limit_windows']
        if windows:
            rows = []
            for key in sorted(windows)[-self.args.weeks:]:
                row = windows[key]
                used = row.get('used_pct') or 0
                usd = row.get('list_usd') or 0.0
                rows.append([fmt_local(parse_ts(key)), '{:g}'.format(used), fmt_local(parse_ts(row.get('sampled_at'))),
                             Fmt.usd(usd), Fmt.usd(usd / used) if used else '-'])
            table(self.out, ['Limit window resets', 'Highest % used seen', 'Read at', 'List $ by then',
                             'List $ per 1%'], rows, right={1, 3, 4})
        if self.history_note:
            self.out.extend(['History: ' + self.history_note + '.', ''])


def main(argv):
    parser = argparse.ArgumentParser(prog='fm-token-report.py')
    parser.add_argument('--home', nargs=2, action='append', required=True, metavar=('ID', 'PATH'))
    parser.add_argument('--days', type=int, default=7)
    parser.add_argument('--through')
    parser.add_argument('--top', type=int, default=10)
    parser.add_argument('--weeks', type=int, default=12)
    parser.add_argument('--state-dir', required=True)
    parser.add_argument('--quota-file')
    parser.add_argument('--quota-note')
    args = parser.parse_args(argv)
    if not 1 <= args.days <= 400:
        parser.error('--days must be between 1 and 400')
    if args.through:
        try:
            dt.datetime.strptime(args.through, '%Y-%m-%d')
        except ValueError:
            parser.error('--through must be a YYYY-MM-DD date')
    sys.stdout.write(Report(args).render())
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
