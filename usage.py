"""Incrementally read local session logs and aggregate daily usage and task state."""
from contextlib import closing
import datetime as dt
import json
import math
from pathlib import Path
import re
import sqlite3
import time

from notifications import async_reply_keys, resolve_notifications


BEIJING = dt.timezone(dt.timedelta(hours=8))


def timestamp(value):
    try:
        parsed = dt.datetime.fromisoformat(value.replace('Z', '+00:00'))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.timestamp()
    except (ValueError, AttributeError, OverflowError, OSError):
        return 0


def number(value, default=0):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and value >= 0 else default


def valid_usage(value):
    if not isinstance(value, dict):
        return None
    fields = ('total_tokens', 'input_tokens', 'output_tokens', 'cached_input_tokens')
    if not any(k in value for k in fields):
        return None
    clean = {k: value[k] for k in fields if k in value and number(value[k], None) is not None}
    return clean or None


def request_summary(text):
    """Use the latest human request, without injected app context or file lists."""
    if text.startswith('# AGENTS.md instructions') and '<INSTRUCTIONS>' in text:
        return ''
    for tag in ('environment_context', 'external_codex_apps_open_page', 'send_user_message_question_reply'):
        text = re.sub(r'<' + tag + r'>.*?</' + tag + r'>', '', text, flags=re.S)
    marker = re.search(r'^## My request:\s*', text, re.M | re.I)
    if marker:
        text = text[marker.end():]
    text = re.sub(r'\s+', ' ', text).strip()
    return text[:180] + ('…' if len(text) > 180 else '')


class Rollout:
    def __init__(self, path):
        self.path = path
        self.offset = 0
        self.records = {}
        self.legacy = {}
        self.previous_total = 0
        self.has_records = False
        self.session_id = str(path)
        self.active = False
        self.stage = 'working'
        self.last_event = 0
        self.current_request = ''
        self.model = ''
        self.effort = ''
        self.request_time = 0
        self.started = 0
        self.pending = {}
        self.async_pending = {}
        self.async_remaining = {}
        self.prior_questions = set()
        self.rate = None
        self.rate_time = 0
        self.child = False
        self.epoch = 0
        self.signature = None
        self.head = b''
        self.tail = b''
        self.bad_records = 0

    def update(self):
        stat = self.path.stat()
        signature = (stat.st_dev, stat.st_ino, stat.st_mtime_ns, stat.st_size)
        with self.path.open('rb') as stream:
            changed = self.signature is not None and signature != self.signature
            rewrite = stat.st_size < self.offset
            if self.signature:
                rewrite |= signature[:2] != self.signature[:2]
                rewrite |= changed and stat.st_size <= self.signature[3]
                # Fixed anchors at the already-read boundary detect prefix rewrites
                # without re-reading an ever-growing history on each poll.
                stream.seek(0)
                rewrite |= stream.read(len(self.head)) != self.head
                stream.seek(max(0, self.offset - len(self.tail)))
                rewrite |= stream.read(len(self.tail)) != self.tail
            if rewrite:
                self.__init__(self.path)
            stream.seek(self.offset)
            while True:
                position = stream.tell()
                line = stream.readline()
                if not line or not line.endswith(b'\n'):
                    self.offset = position
                    break
                self.offset = stream.tell()
                try:
                    self.consume(json.loads(line))
                except (ValueError, TypeError, KeyError, AttributeError, OverflowError):
                    self.bad_records += 1
            stream.seek(0)
            self.head = stream.read(min(256, self.offset))
            stream.seek(max(0, self.offset - 256))
            self.tail = stream.read(min(256, self.offset))
            self.signature = signature

    def dismiss_question(self, ident):
        self.async_pending.pop(ident, None)
        self.async_remaining.pop(ident, None)
        self.prior_questions.discard(ident)

    def handle_followup(self, text, summary, ts):
        if (not summary or ts < self.started or '<send_user_message_question_reply>' in text
                or re.match(r'^</?[a-zA-Z][\w.-]*(?:\s|/?>)', summary)):
            return
        # Prefer previous turns. Within a turn only infer a typed answer
        # when there is a single outstanding question.
        if self.prior_questions:
            for ident in self.prior_questions.copy():
                self.dismiss_question(ident)
        elif len(self.async_pending) == 1:
            ident, asked = next(iter(self.async_pending.items()))
            if ts > asked and len(self.async_remaining[ident]) == 1:
                self.dismiss_question(ident)

    def consume(self, event):
        if not isinstance(event, dict) or not isinstance(event.get('payload', {}), dict):
            raise ValueError('Invalid event structure')
        p = event.get('payload') or {}
        kind = p.get('type', event.get('type'))
        ts = timestamp(event.get('timestamp'))
        if event.get('type') == 'turn_context':
            model = p.get('model')
            self.model = model.strip()[:120] if isinstance(model, str) else ''
            effort = p.get('effort')
            self.effort = effort.strip()[:40] if isinstance(effort, str) else ''
        if event.get('type') == 'session_meta':
            ident = p.get('id', p.get('session_id'))
            if isinstance(ident, str):
                self.session_id = ident
            source = p.get('source')
            self.child = source == 'subagent' or isinstance(source, dict) and 'subagent' in source
        if event.get('type') == 'token_usage_record':
            usage = valid_usage(p.get('usage'))
            if usage is not None:
                # Legacy snapshots after migration describe the same responses.
                # Keep older deltas, but remove an exact mirrored first delta.
                if not self.has_records:
                    for oldkey, (oldts, oldusage) in list(self.legacy.items()):
                        if oldts == ts and oldusage.get('total_tokens') == usage.get('total_tokens'):
                            del self.legacy[oldkey]
                self.has_records = True
                key = p.get('response_id')
                if not isinstance(key, str):
                    key = self.session_id + ':' + str(event.get('ordinal', ts))
                self.records[key] = (ts, usage)
        if kind == 'token_count':
            info = p.get('info')
            usage = valid_usage(info.get('total_token_usage')) if isinstance(info, dict) else None
            if usage is not None and 'total_tokens' in usage:
                total = usage['total_tokens']
                if total < self.previous_total:
                    self.epoch += 1
                    self.previous_total = 0
                delta = total - self.previous_total
                self.previous_total = total
                if delta and not self.has_records:
                    key = (self.session_id, self.epoch, total)
                    self.legacy[key] = (ts, {'total_tokens': delta})
            if isinstance(p.get('rate_limits'), dict):
                self.rate, self.rate_time = p['rate_limits'], ts
        if kind == 'task_started':
            self.prior_questions = set(self.async_pending)
            self.active = True
            self.stage = 'thinking'
            self.started = ts
            self.pending.clear()
        elif kind in ('task_complete', 'turn_aborted'):
            self.active = False
            self.pending.clear()
            if kind == 'turn_aborted':
                for ident in list(self.async_pending):
                    self.dismiss_question(ident)
        elif kind in ('error', 'task_failed'):
            self.active = False
            self.stage = 'error'
        if event.get('type') == 'response_item':
            if kind in ('function_call', 'custom_tool_call'):
                self.stage = 'working'
                name = p.get('name', '')
                args = str(p.get('arguments', p.get('input', '')))
                approval = False
                if name.endswith('exec_command'):
                    try:
                        approval = json.loads(args).get('sandbox_permissions') == 'require_escalated'
                    except (ValueError, AttributeError):
                        pass
                if 'request_user_input_async' in name:
                    ident = p.get('call_id', name)
                    try:
                        parsed_args = json.loads(args)
                        questions = parsed_args.get('questions', []) if isinstance(parsed_args, dict) else []
                        count = len(questions) if isinstance(questions, list) else 0
                    except (ValueError, TypeError):
                        count = 0
                    self.async_pending[ident] = ts
                    self.async_remaining[ident] = set(range(max(1, count)))
                elif 'request_user_input' in name or name.endswith('request_permissions') or approval:
                    self.pending[p.get('call_id', name)] = ts
            elif kind in ('function_call_output', 'custom_tool_call_output'):
                self.pending.pop(p.get('call_id'), None)
                if p.get('call_id') in self.async_pending:
                    try:
                        reply = json.loads(p.get('output', ''))
                        if isinstance(reply, dict) and (reply.get('accepted') is False or 'error' in reply):
                            self.dismiss_question(p.get('call_id'))
                    except (ValueError, TypeError):
                        pass
            elif kind == 'reasoning':
                self.stage = 'thinking'
        text = ''
        if event.get('type') == 'response_item' and kind == 'message' and p.get('role') == 'user':
            content = p.get('content', [])
            text = '\n'.join(c.get('text', '') for c in content if isinstance(c, dict) and isinstance(c.get('text'), str)) if isinstance(content, list) else ''
        elif kind == 'user_message' and isinstance(p.get('message'), str):
            text = p['message']
        summary = request_summary(text)
        if self.async_pending:
            self.handle_followup(text, summary, ts)
        if summary and ts >= self.request_time:
            self.current_request = summary
            self.request_time = ts
        for ident, index in async_reply_keys(text):
            remaining = self.async_remaining.get(ident)
            if remaining is not None:
                remaining.discard(index)
                if not remaining:
                    self.dismiss_question(ident)
        if ts:
            self.last_event = max(self.last_event, ts)


class LocalTelemetry:
    def __init__(self, home, desktop_state=None):
        self.home = home
        self.desktop_state = desktop_state
        self.rollouts = {}
        self.dismissed_questions = set()
        self.titles = {}
        self.next_discovery = 0
        self.read_errors = 0
        self.eligible_threads = set()
        self.catalog_available = False
        self.child_threads = set()

    def discover(self):
        paths = set()
        self.read_errors = 0
        for folder in ('sessions', 'archived_sessions'):
            base = self.home / folder
            if base.exists():
                paths.update(base.rglob('*.jsonl'))
        database = self.home / 'state_5.sqlite'
        if database.exists():
            try:
                with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=1)) as con:
                    eligible = set()
                    titles = {}
                    child_threads = set()
                    columns = {row[1] for row in con.execute('PRAGMA table_info(threads)')}
                    source_column = 'source' if 'source' in columns else 'NULL'
                    for row in con.execute('SELECT id, title, rollout_path, archived, ' + source_column + ' FROM threads'):
                        if not isinstance(row[0], str):
                            self.read_errors += 1
                            continue
                        titles[row[0]] = row[1] if isinstance(row[1], str) else ''
                        source = row[4]
                        if isinstance(source, str):
                            try:
                                source = json.loads(source)
                            except ValueError:
                                pass
                        child = source == 'subagent' or isinstance(source, dict) and 'subagent' in source
                        if child:
                            child_threads.add(row[0])
                        if not row[3] and not child:
                            eligible.add(row[0])
                        if isinstance(row[2], str) and row[2]:
                            try:
                                path = Path(row[2])
                                if path.is_file():
                                    paths.add(path)
                            except (OSError, ValueError):
                                self.read_errors += 1
                    self.eligible_threads = eligible
                    self.titles = titles
                    self.catalog_available = True
                    self.child_threads = child_threads
            except sqlite3.Error:
                self.read_errors += 1
        # Archived and active copies can coexist; response IDs are deduplicated later.
        for path in paths:
            self.rollouts.setdefault(path, Rollout(path))
        for path in list(self.rollouts):
            if not path.exists():
                del self.rollouts[path]

    def snapshot(self, now=None):
        now = now or time.time()
        if now >= self.next_discovery:
            self.discover()
            self.next_discovery = now + 15
        day = dt.datetime.fromtimestamp(now, BEIJING).date()
        seen = set()
        total = cached = output = 0
        active = []
        waiting = []
        recent_error = None
        latest_requests = {}
        task_rollouts = {}
        child_threads = set(self.child_threads)
        rate = None
        rate_time = 0
        errors = self.read_errors
        for rollout in self.rollouts.values():
            try:
                rollout.update()
            except OSError:
                errors += 1
                continue
            errors += rollout.bad_records
            for ident in self.dismissed_questions.intersection(rollout.async_pending):
                rollout.dismiss_question(ident)
            records = {**rollout.legacy, **rollout.records}
            for key, (ts, usage) in records.items():
                if key in seen:
                    continue
                seen.add(key)
                if dt.datetime.fromtimestamp(ts, BEIJING).date() == day and ts <= now:
                    total += usage.get('total_tokens', usage.get('input_tokens', 0) + usage.get('output_tokens', 0))
                    cached += usage.get('cached_input_tokens', 0)
                    output += usage.get('output_tokens', 0)
            if rollout.rate_time > rate_time:
                rate, rate_time = rollout.rate, rollout.rate_time
            if rollout.child or rollout.session_id in child_threads:
                child_threads.add(rollout.session_id)
                continue
            if rollout.session_id and rollout.current_request:
                previous = latest_requests.get(rollout.session_id)
                if previous is None or rollout.request_time > previous[0]:
                    latest_requests[rollout.session_id] = (rollout.request_time, rollout.current_request)
            identity = rollout.session_id or ('file', str(rollout.path))
            previous = task_rollouts.get(identity)
            # Mirrored files describe one conversation; use its newest task state.
            if previous is None or (rollout.last_event, rollout.request_time, not rollout.active) > (previous.last_event, previous.request_time, not previous.active):
                task_rollouts[identity] = rollout
        desktop = self.desktop_state() if self.desktop_state else {}
        live_waiting = {ident: event['value'] for ident, event in desktop.get('waiting', {}).items()
            if ident in self.eligible_threads and type(event.get('value')) is bool
            and event.get('observedAt', 0) >= (task_rollouts[ident].last_event if ident in task_rollouts else 0)}
        for rollout in task_rollouts.values():
            if self.catalog_available and rollout.session_id not in self.eligible_threads:
                continue
            if (rollout.async_pending or rollout.pending and live_waiting.get(rollout.session_id, True)
                    or live_waiting.get(rollout.session_id, False)) and (not self.catalog_available or rollout.session_id in self.eligible_threads):
                waiting.append(rollout)
            if rollout.active and now - rollout.last_event < 86400:
                active.append(rollout)
            elif rollout.stage == 'error' and now - rollout.last_event < 120:
                recent_error = rollout
        def priority(r):
            return (bool(r.pending or r.async_pending), r.last_event)
        current = max(waiting or active, key=priority) if waiting or active else recent_error
        status = 'idle'
        title = ''
        model = ''
        effort = ''
        stale = False
        if current:
            status = 'needs_input' if current in waiting else current.stage
            title = current.current_request or self.titles.get(current.session_id, 'Codex 任务')
            model = current.model
            effort = current.effort
            stale = now - current.last_event > 600
        # Running conversations may still carry an unread flag from a previous turn.
        excluded_ids = child_threads.union(r.session_id for r in active)
        notifications, notification_errors = resolve_notifications(
            self.home, self.eligible_threads, desktop, task_rollouts, excluded_ids)
        if self.desktop_state and not desktop.get('connected'):
            notification_errors += 1
        waiting_ids = {r.session_id for r in waiting}
        waiting_ids.update(ident for ident, value in live_waiting.items() if value)
        if waiting_ids and status != 'needs_input':
            ident = next(iter(waiting_ids))
            status = 'needs_input'
            title = latest_requests.get(ident, (0, ''))[1] or self.titles.get(ident, 'Codex 任务')
            model = task_rollouts[ident].model if ident in task_rollouts else ''
            effort = task_rollouts[ident].effort if ident in task_rollouts else ''
            stale = False
        # A pending question takes precedence over unread results and busy work.
        if status != 'needs_input' and notifications:
            status = 'notification'
            ident, title = next(iter(notifications.items()))
            # Completed rollouts retain their request even after leaving the active list.
            title = latest_requests.get(ident, (0, ''))[1] or self.titles.get(ident, title)
            model = task_rollouts[ident].model if ident in task_rollouts else ''
            effort = task_rollouts[ident].effort if ident in task_rollouts else ''
            stale = False
        return {
            'date': str(day), 'todayTokens': total, 'cachedTokens': cached,
            'outputTokens': output, 'status': status, 'taskTitle': title, 'taskModel': model, 'taskEffort': effort,
            'activeCount': len(active), 'statusStale': stale,
            'latestTaskStarted': max((r.started for ident, r in task_rollouts.items()
                if not self.catalog_available or ident in self.eligible_threads), default=0),
            'notificationCount': len(waiting_ids | set(notifications)),
            'unreadCount': len(notifications), 'pendingInputCount': len(waiting_ids),
            'notificationReadErrors': notification_errors,
            'desktopStateConnected': bool(desktop.get('connected')),
            'desktopStateUpdatedAt': desktop.get('updatedAt', 0),
            'rateLimits': rate, 'rateUpdatedAt': rate_time,
            'localCoverage': len(self.rollouts), 'readErrors': errors,
        }
