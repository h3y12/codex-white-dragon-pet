import datetime as dt
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import threading
import time
import queue
import argparse
from contextlib import closing
import sqlite3
import account
import collector
import usage

from usage import BEIJING, LocalTelemetry, Rollout


def setUpModule():
    (Path(__file__).parent / 'runtime').mkdir(exist_ok=True)


class NotificationTests(unittest.TestCase):
    def test_runtime_github_approval_overrides_read_state_and_clears_on_confirmation(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, [])
            desktop = {'connected': True, 'reads': {'one': False}, 'updatedAt': time.time(),
                'waiting': {'one': {'value': True, 'observedAt': time.time()}}}
            local = LocalTelemetry(root, lambda: desktop)
            state = local.snapshot()
            self.assertEqual(state['status'], 'needs_input')
            self.assertEqual(state['pendingInputCount'], 1)
            self.assertEqual(state['notificationCount'], 1)
            desktop['waiting']['one']['value'] = False
            self.assertEqual(local.snapshot()['notificationCount'], 0)

    def test_old_runtime_approval_does_not_survive_completed_turn(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, [])
            events = [self.event({'id': 'one'}, 'session_meta'), self.event({'type': 'task_complete'}, 'event_msg')]
            (root / 'one.jsonl').write_text(''.join(json.dumps(e) + '\n' for e in events), encoding='utf-8')
            desktop = {'waiting': {'one': {'value': True, 'observedAt': 1}}, 'connected': False}
            self.assertEqual(LocalTelemetry(root, lambda: desktop).snapshot()['pendingInputCount'], 0)

    def test_short_completed_task_retains_start_signal_for_auto_show(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root)
            events = [self.event({'id': 'one'}, 'session_meta'),
                self.event({'type': 'task_started'}, 'event_msg'),
                self.event({'type': 'task_complete'}, 'event_msg')]
            (root / 'one.jsonl').write_text(''.join(json.dumps(e) + '\n' for e in events), encoding='utf-8')
            state = LocalTelemetry(root).snapshot()
            self.assertEqual(state['activeCount'], 0)
            self.assertEqual(state['latestTaskStarted'], usage.timestamp('2026-10-06T01:00:00Z'))

    def test_archived_unfinished_log_does_not_count_as_a_running_chat(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root)
            path = root / 'old.jsonl'
            events = [self.event({'id': 'old'}, 'session_meta'), self.event({'type': 'task_started'}, 'event_msg')]
            path.write_text(''.join(json.dumps(e) + '\n' for e in events), encoding='utf-8')
            state = LocalTelemetry(root).snapshot(usage.timestamp('2026-10-06T01:01:00Z'))
            self.assertEqual(state['activeCount'], 0)
            self.assertEqual(state['status'], 'idle')

    def test_live_sidebar_read_clears_stale_legacy_and_can_become_unread_again(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            desktop = {'reads': {'one': False}, 'updatedAt': time.time(), 'connected': True}
            local = LocalTelemetry(root, lambda: desktop)
            self.assertEqual(local.snapshot()['unreadCount'], 0)
            desktop['reads']['one'] = True
            self.assertEqual(local.snapshot()['unreadCount'], 1)
            desktop['reads']['one'] = False
            self.assertEqual(local.snapshot()['unreadCount'], 0)
            # Threads outside the bounded sidebar response remain unknown.
            desktop['reads'].clear()
            self.assertEqual(local.snapshot()['unreadCount'], 1)

    def test_old_read_confirmation_cannot_hide_new_output_after_disconnect(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            path = root / 'one.jsonl'
            path.write_text(json.dumps(self.event({'id': 'one'}, 'session_meta')) + '\n', encoding='utf-8')
            desktop = {'reads': {'one': False}, 'updatedAt': usage.timestamp('2026-10-06T00:00:00Z'), 'connected': False}
            self.assertEqual(LocalTelemetry(root, lambda: desktop).snapshot()['unreadCount'], 1)

    def test_sidebar_read_never_dismisses_pending_question(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            path = root / 'one.jsonl'
            path.write_text(json.dumps(self.event({'id': 'one'}, 'session_meta')) + '\n', encoding='utf-8')
            desktop = {'reads': {'one': False}, 'updatedAt': time.time(), 'connected': True}
            local = LocalTelemetry(root, lambda: desktop); local.snapshot()
            self.ask(local.rollouts[path])
            self.assertEqual(local.snapshot()['status'], 'needs_input')


    def test_dismissal_only_removes_the_selected_question(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.setup_catalog(root)
            self.unread(root, [])
            path = root / 'one.jsonl'
            path.write_text(json.dumps(self.event({'id': 'one'}, 'session_meta')) + '\n', encoding='utf-8')
            local = LocalTelemetry(root)
            local.snapshot()
            rollout = local.rollouts[path]
            self.ask(rollout)
            local.dismissed_questions.add('ask')
            self.assertEqual(local.snapshot()['pendingInputCount'], 0)
            self.assertNotIn('ask', rollout.async_remaining)
            rollout.consume(self.event({'type': 'function_call', 'name': 'request_user_input_async',
                                        'call_id': 'next', 'arguments': '{}'}))
            self.assertEqual(local.snapshot()['pendingInputCount'], 1)

    def test_desktop_read_clears_even_when_inbox_is_unavailable(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            (root / 'sqlite').mkdir()
            db = root / 'sqlite/codex-dev.db'
            with closing(sqlite3.connect(db)) as con, con:
                con.execute('CREATE TABLE inbox_items(id,title,thread_id,read_at,created_at)')
            local = LocalTelemetry(root)
            self.assertEqual(local.snapshot()['status'], 'notification')
            with closing(sqlite3.connect(db)) as con, con:
                con.execute('DROP TABLE inbox_items')
            self.unread(root, [])
            state = local.snapshot()
            self.assertEqual(state['status'], 'idle')
            self.assertEqual(state['notificationCount'], 0)
            self.assertEqual(state['notificationReadErrors'], 1)

    def test_inbox_read_clears_even_when_desktop_state_is_unavailable(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, [])
            (root / 'sqlite').mkdir(); db = root / 'sqlite/codex-dev.db'
            with closing(sqlite3.connect(db)) as con, con:
                con.execute('CREATE TABLE inbox_items(id,title,thread_id,read_at,created_at)')
                con.execute('INSERT INTO inbox_items VALUES(?,?,?,?,?)', ('item', 'demo', None, None, 1))
            local = LocalTelemetry(root)
            self.assertEqual(local.snapshot()['status'], 'notification')
            (root / '.codex-global-state.json').write_text('{', encoding='utf-8')
            with closing(sqlite3.connect(db)) as con, con:
                con.execute('UPDATE inbox_items SET read_at=1')
            state = local.snapshot()
            self.assertEqual(state['status'], 'idle')
            self.assertEqual(state['notificationCount'], 0)
            self.assertEqual(state['notificationReadErrors'], 1)

    def event(self, payload, kind='response_item'):
        return {'timestamp': '2026-10-06T01:00:00Z', 'type': kind, 'payload': payload}

    def ask(self, rollout, count=1):
        rollout.consume(self.event({'type':'function_call', 'name':'request_user_input_async',
            'call_id':'ask', 'arguments':json.dumps({'questions':[{'title':'demo'}]*count})}))

    def answer(self, rollout, index=0, role='user'):
        text = '<send_user_message_question_reply>' + json.dumps([{
            'questionItemId':json.dumps(['request_user_input_async','ask',index]), 'answer':'yes'
        }]) + '</send_user_message_question_reply>'
        rollout.consume(self.event({'type':'message','role':role,'content':[{'type':'input_text','text':text}]}))

    def test_async_ack_and_turn_completion_do_not_dismiss_question(self):
        r = Rollout(Path('unused')); self.ask(r)
        r.consume(self.event({'type':'function_call_output','call_id':'ask','output':'{"accepted":true}'}))
        r.consume(self.event({'type':'task_complete'}, 'event_msg'))
        self.assertFalse(r.active); self.assertTrue(r.async_pending)
        self.answer(r,role='assistant'); self.assertTrue(r.async_pending)
        self.answer(r); self.assertFalse(r.async_pending)

    def test_next_turn_text_retires_old_question_only(self):
        r = Rollout(Path('unused'))
        self.ask(r)
        r.consume(self.event({'type':'task_complete'}, 'event_msg'))
        r.consume(self.event({'type':'task_started'}, 'event_msg'))
        def message(text):
            r.consume(self.event({'type':'message','role':'user','content':[{'text':text}]}))
        message('<environment_context>auto</environment_context>')
        self.assertTrue(r.async_pending)
        r.consume(self.event({'type':'function_call','name':'request_user_input_async',
                              'call_id':'new','arguments':'{}'}))
        message('已经完成，请继续')
        self.assertEqual(set(r.async_pending), {'new'})
        self.assertEqual(r.async_remaining, {'new': {0}})

    def test_same_turn_typed_answer_preserves_approval(self):
        r = Rollout(Path('unused'))
        r.consume(self.event({'type':'task_started'}, 'event_msg'))
        self.ask(r)
        r.consume(self.event({'type':'function_call', 'name':'request_permissions',
                              'call_id':'permission'}))
        reply = self.event({'type':'user_message', 'message':'已经完成'}, 'event_msg')
        reply['timestamp'] = '2026-10-06T01:00:01Z'
        r.consume(reply)
        self.assertFalse(r.async_pending)
        self.assertIn('permission', r.pending)

    def test_less_than_reply_and_injected_context(self):
        r = Rollout(Path('unused'))
        self.ask(r)
        r.consume(self.event({'type':'task_started'}, 'event_msg'))
        for text in ('<app-context>metadata</app-context>', '<5 分钟'):
            r.consume(self.event({'type':'message', 'role':'user', 'content':[{'text':text}]}))
            self.assertEqual(bool(r.async_pending), text.startswith('<app-context>'))

    def test_next_turn_partial_reply_preserves_other_items(self):
        r = Rollout(Path('unused'))
        self.ask(r, 2)
        r.consume(self.event({'type':'task_started'}, 'event_msg'))
        self.answer(r, 0)
        self.assertEqual(r.async_remaining, {'ask': {1}})

    def test_partial_answers_keep_remaining_questions(self):
        r=Rollout(Path('unused')); self.ask(r,2)
        self.answer(r,0); self.assertTrue(r.async_pending)
        self.answer(r,1); self.assertFalse(r.async_pending)

    def test_failed_request_and_interruption_clear_question(self):
        r=Rollout(Path('unused')); self.ask(r)
        r.consume(self.event({'type':'function_call_output','call_id':'ask','output':'{"accepted":false}'}))
        self.assertFalse(r.async_pending)
        self.ask(r); r.consume(self.event({'type':'turn_aborted'},'event_msg'))
        self.assertFalse(r.async_pending)

    def setup_catalog(self, root):
        with closing(sqlite3.connect(root/'state_5.sqlite')) as c, c:
            c.execute('CREATE TABLE threads(id,title,rollout_path,archived)')
            c.executemany('INSERT INTO threads VALUES(?,?,?,?)', [('one','演示任务',str(root/'one.jsonl'),0),('old','归档',str(root/'old.jsonl'),1)])

    def unread(self, root, ids):
        data={'electron-thread-read-state-v1':{'version':1,'unreadByIdentity':{'demo':{
            'local:host':ids, 'ssh:remote':['one']}}}}
        (root/'.codex-global-state.json').write_text(json.dumps(data),encoding='utf-8')

    def test_unread_priority_dedup_clear_and_partial_read(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); self.setup_catalog(root); self.unread(root,['one','one','old','unknown'])
            local=LocalTelemetry(root)
            s=local.snapshot(); self.assertEqual(s['status'],'notification')
            self.assertEqual(s['taskTitle'],'演示任务'); self.assertEqual(s['notificationCount'],1)
            (root/'.codex-global-state.json').write_text('{',encoding='utf-8')
            s=local.snapshot(); self.assertEqual(s['status'],'idle'); self.assertEqual(s['notificationReadErrors'],1)
            self.unread(root,[]); self.assertEqual(local.snapshot()['status'],'idle')

    def test_finished_unread_task_keeps_latest_request(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); self.setup_catalog(root); self.unread(root,[])
            path=root/'one.jsonl'
            events=[self.event({'id':'one'},'session_meta'),
                    self.event({'type':'user_message','message':'最初的请求'},'event_msg'),
                    self.event({'type':'task_complete'},'event_msg'),
                    self.event({'type':'user_message','message':'最新一轮的请求'},'event_msg'),
                    self.event({'type':'task_started'},'event_msg')]
            path.write_text(''.join(json.dumps(e)+'\n' for e in events),encoding='utf-8')
            local=LocalTelemetry(root)
            now=dt.datetime(2026,10,6,9,tzinfo=BEIJING).timestamp()
            self.assertEqual(local.snapshot(now)['taskTitle'],'最新一轮的请求')
            with path.open('a',encoding='utf-8') as f:
                f.write(json.dumps(self.event({'type':'task_complete'},'event_msg'))+'\n')
            self.unread(root,['one'])
            state=local.snapshot(now)
            self.assertEqual(state['status'],'notification')
            self.assertEqual(state['taskTitle'],'最新一轮的请求')

    def test_question_has_priority_over_unread_and_busy(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); self.setup_catalog(root); self.unread(root,['one'])
            (root/'one.jsonl').write_text(json.dumps(self.event({'id':'one'},'session_meta'))+'\n',encoding='utf-8')
            now=dt.datetime(2026,10,6,9,tzinfo=BEIJING).timestamp()
            local=LocalTelemetry(root); local.snapshot(now)
            r=local.rollouts[root/'one.jsonl']; self.ask(r)
            r.active=True
            s=local.snapshot(now); self.assertEqual(s['status'],'needs_input')
            self.assertEqual(s['notificationCount'],1)
            self.answer(r); self.assertEqual(local.snapshot(now)['status'],'working')
            self.unread(root,[]); self.assertEqual(local.snapshot(now)['status'],'working')

    def test_unread_inbox_disappears_when_codex_marks_it_read(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); (root/'sqlite').mkdir(); db=root/'sqlite/codex-dev.db'
            with closing(sqlite3.connect(db)) as c, c:
                c.execute('CREATE TABLE inbox_items(id,title,thread_id,read_at,created_at)')
                c.execute('INSERT INTO inbox_items VALUES(?,?,?,?,?)',('demo','演示收件箱',None,None,1))
            local=LocalTelemetry(root); self.assertEqual(local.snapshot()['status'],'notification')
            with closing(sqlite3.connect(db)) as c, c: c.execute('UPDATE inbox_items SET read_at=1')
            self.assertEqual(local.snapshot()['status'],'idle')

    def test_child_unread_is_not_a_user_notification(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            (root / 'one.jsonl').write_text(json.dumps(self.event(
                {'id': 'one', 'source': {'subagent': {'thread_spawn': {'parent_thread_id': 'parent'}}}},
                'session_meta')) + '\n', encoding='utf-8')
            state = LocalTelemetry(root).snapshot()
            self.assertEqual(state['notificationCount'], 0)
            self.assertEqual(state['status'], 'idle')

    def test_catalog_excludes_child_even_without_rollout_file(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            with closing(sqlite3.connect(root / 'state_5.sqlite')) as db, db:
                db.execute('ALTER TABLE threads ADD COLUMN source')
                db.execute('UPDATE threads SET source=? WHERE id=?', (json.dumps({'subagent': {}}), 'one'))
            state = LocalTelemetry(root).snapshot()
            self.assertEqual(state['notificationCount'], 0)

    def test_running_unread_waits_for_completion_before_alerting(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); self.setup_catalog(root); self.unread(root, ['one'])
            path = root / 'one.jsonl'
            events = [self.event({'id': 'one'}, 'session_meta'),
                self.event({'type': 'task_started'}, 'event_msg')]
            path.write_text(''.join(json.dumps(e) + '\n' for e in events), encoding='utf-8')
            local = LocalTelemetry(root)
            now = dt.datetime(2026, 10, 6, 9, tzinfo=BEIJING).timestamp()
            state = local.snapshot(now)
            self.assertEqual(state['activeCount'], 1)
            self.assertEqual(state['notificationCount'], 0)
            self.assertEqual(state['status'], 'thinking')
            with path.open('a', encoding='utf-8') as stream:
                stream.write(json.dumps(self.event({'type': 'task_complete'}, 'event_msg')) + '\n')
            state = local.snapshot(now)
            self.assertEqual(state['activeCount'], 0)
            self.assertEqual(state['notificationCount'], 1)
            self.assertEqual(state['status'], 'notification')


class TelemetryTests(unittest.TestCase):
    def test_effort_follows_turn_and_clears_when_unavailable(self):
        r = Rollout(Path('unused'))
        self.assertEqual(r.effort, '')
        for payload, expected in (({'model': 'demo', 'effort': 'high'}, 'high'),
                ({'effort': 'low'}, 'low'), ({'effort': 'none'}, 'none'),
                ({}, ''), ({'effort': None}, ''), ({'effort': 123}, '')):
            r.consume(self.event('2026-10-06T01:00:00Z', 'turn_context', payload))
            self.assertEqual(r.effort, expected)

    def test_model_follows_turn_context_and_does_not_guess_missing_values(self):
        r = Rollout(Path('unused'))
        self.assertEqual(r.model, '')
        for payload, expected in (({'model': 'gpt-demo-a'}, 'gpt-demo-a'),
                ({'model': 'gpt-demo-b'}, 'gpt-demo-b'), ({}, ''), ({'model': 123}, '')):
            r.consume(self.event('2026-10-06T01:00:00Z', 'turn_context', payload))
            self.assertEqual(r.model, expected)

    def test_model_matches_selected_conversation_and_updates_on_switch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'sessions').mkdir()
            for ident, stamp, model in (('a', '01', 'gpt-demo-a'), ('b', '02', 'gpt-demo-b')):
                self.write(root / 'sessions' / (ident + '.jsonl'), [
                    self.event('2026-10-06T' + stamp + ':00:00Z', 'session_meta', {'id': ident}),
                    self.event('2026-10-06T' + stamp + ':00:00Z', 'turn_context', {'model': model, 'effort': 'high' if ident == 'a' else 'low'}),
                    self.event('2026-10-06T' + stamp + ':00:00Z', 'event_msg', {'type': 'task_started'})])
            local = LocalTelemetry(root)
            now = dt.datetime(2026, 10, 6, 12, tzinfo=BEIJING).timestamp()
            self.assertEqual(local.snapshot(now)['taskModel'], 'gpt-demo-b')
            self.assertEqual(local.snapshot(now)['taskEffort'], 'low')
            with (root / 'sessions/b.jsonl').open('a', encoding='utf-8') as stream:
                stream.write(json.dumps(self.event('2026-10-06T02:01:00Z', 'event_msg', {'type': 'task_complete'})) + '\n')
            self.assertEqual(local.snapshot(now)['taskModel'], 'gpt-demo-a')
            self.assertEqual(local.snapshot(now)['taskEffort'], 'high')
            with (root / 'sessions/a.jsonl').open('a', encoding='utf-8') as stream:
                stream.write(json.dumps(self.event('2026-10-06T02:02:00Z', 'turn_context', {'model': 'gpt-demo-c'})) + '\n')
            self.assertEqual(local.snapshot(now)['taskModel'], 'gpt-demo-c')
            self.assertEqual(local.snapshot(now)['taskEffort'], '')

    def event(self, stamp, kind, payload):
        return {'timestamp': stamp, 'type': kind, 'payload': payload}

    def write(self, path, events):
        path.write_text(''.join(json.dumps(e) + '\n' for e in events), encoding='utf-8')

    def test_midnight_response_dedup_and_inclusive_output(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'sessions').mkdir()
            events = [
                self.event('2026-10-05T15:59:59Z', 'token_usage_record', {'response_id': 'before', 'usage': {'total_tokens': 999}}),
                self.event('2026-10-05T16:00:00Z', 'token_usage_record', {'response_id': 'at', 'usage': {'total_tokens': 120, 'input_tokens': 100, 'output_tokens': 20, 'reasoning_output_tokens': 10, 'cached_input_tokens': 70}}),
                self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': 1119}}}),
            ]
            self.write(root / 'sessions/a.jsonl', events)
            self.write(root / 'sessions/fork.jsonl', events)
            state = LocalTelemetry(root).snapshot(dt.datetime(2026, 10, 6, 12, tzinfo=BEIJING).timestamp())
            self.assertEqual(state['todayTokens'], 120)
            self.assertEqual(state['outputTokens'], 20)
            self.assertEqual(state['cachedTokens'], 70)

    def test_incomplete_line_retry_and_task_finish(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'a.jsonl'
            started = self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'task_started'})
            done = json.dumps(self.event('2026-10-06T01:01:00Z', 'event_msg', {'type': 'task_complete'}))
            self.write(path, [started])
            with path.open('a') as f:
                f.write(done[:25])
            r = Rollout(path); r.update()
            self.assertTrue(r.active)
            with path.open('a') as f:
                f.write(done[25:] + '\n')
            r.update()
            self.assertFalse(r.active)

    def test_legacy_repeated_cumulative_counter(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'a.jsonl'
            self.write(path, [self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': n}}}) for n in (100, 100, 150)])
            r = Rollout(path); r.update()
            self.assertEqual(sum(v[1]['total_tokens'] for v in r.legacy.values()), 150)

    def test_pending_input_resolves(self):
        with tempfile.TemporaryDirectory() as temp:
            r = Rollout(Path(temp) / 'a.jsonl')
            r.consume(self.event('2026-10-06T01:00:00Z', 'response_item', {'type': 'function_call', 'name': 'request_user_input', 'call_id': 'input'}))
            self.assertTrue(r.pending)
            r.consume(self.event('2026-10-06T01:00:10Z', 'response_item', {'type': 'function_call_output', 'call_id': 'input'}))
            self.assertFalse(r.pending)

    def test_code_mention_of_escalation_is_not_approval(self):
        with tempfile.TemporaryDirectory() as temp:
            r = Rollout(Path(temp) / 'a.jsonl')
            r.consume(self.event('2026-10-06T01:00:00Z', 'response_item', {'type': 'custom_tool_call', 'name': 'functions.exec', 'call_id': 'code', 'input': 'write file containing require_escalated'}))
            self.assertFalse(r.pending)


    def test_mirrored_logs_count_one_active_conversation(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); (root/'sessions').mkdir(); (root/'archived_sessions').mkdir()
            events=[self.event('2026-10-06T01:00:00Z','session_meta',{'id':'same'}),
                    self.event('2026-10-06T01:00:01Z','event_msg',{'type':'task_started'})]
            a=root/'sessions/a.jsonl'; b=root/'archived_sessions/mirror.jsonl'
            self.write(a,events); self.write(b,events)
            local=LocalTelemetry(root); now=dt.datetime(2026,10,6,10,tzinfo=BEIJING).timestamp()
            self.assertEqual(local.snapshot(now)['activeCount'],1)
            # The current copy's completion supersedes an older active mirror.
            self.write(a,events+[self.event('2026-10-06T01:01:00Z','event_msg',{'type':'task_complete'})])
            state=local.snapshot(now)
            self.assertEqual(state['activeCount'],0); self.assertEqual(state['status'],'idle')

    def test_latest_request_replaces_initial_title(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'sessions').mkdir()
            events = [
                self.event('2026-10-06T01:00:00Z', 'session_meta', {'id':'demo'}),
                self.event('2026-10-06T01:00:01Z', 'event_msg', {'type':'user_message','message':'old request'}),
                self.event('2026-10-06T02:00:00Z', 'event_msg', {'type':'task_started'}),
                self.event('2026-10-06T02:00:01Z', 'event_msg', {'type':'user_message','message':'add reset countdown'}),
            ]
            self.write(root / 'sessions/demo.jsonl', events)
            local = LocalTelemetry(root); local.titles['demo'] = 'initial conversation title'
            state = local.snapshot(dt.datetime(2026,10,6,12,tzinfo=BEIJING).timestamp())
            self.assertEqual(state['taskTitle'], 'add reset countdown')

    def test_request_summary_filters_metadata_and_file_list(self):
        summary = usage.request_summary('# Files mentioned by the user:\nsecret-path.png\n## My request:\nAdd countdown\nplease')
        self.assertEqual(summary, 'Add countdown please')
        self.assertEqual(usage.request_summary('<environment_context>metadata</environment_context>'), '')
        self.assertEqual(usage.request_summary('# AGENTS.md instructions\n<INSTRUCTIONS>defaults</INSTRUCTIONS>'), '')
        self.assertEqual(usage.request_summary('<send_user_message_question_reply>[]</send_user_message_question_reply>'), '')

class RegressionTests(unittest.TestCase):
    event = TelemetryTests.event
    write = TelemetryTests.write
    def test_missing_usage_does_not_reset_baseline(self):
        r = Rollout(Path('unused'))
        for n in (100, None, 150):
            r.consume(self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': None if n is None else {'total_token_usage': {'total_tokens': n}}}))
        self.assertEqual(sum(v[1]['total_tokens'] for v in r.legacy.values()), 150)

    def test_counter_reset_retains_both_epochs(self):
        r = Rollout(Path('unused'))
        for n in (100, 50, 100):
            r.consume(self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': n}}}))
        self.assertEqual(sum(v[1]['total_tokens'] for v in r.legacy.values()), 200)

    def test_migration_keeps_older_usage(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'sessions').mkdir()
            self.write(root / 'sessions/a.jsonl', [
                self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': 100}}}),
                self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'response_id': 'new', 'usage': {'total_tokens': 20}}),
                self.event('2026-10-06T01:00:01Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': 120}}})])
            self.assertEqual(LocalTelemetry(root).snapshot(dt.datetime(2026,10,6,12,tzinfo=BEIJING).timestamp())['todayTokens'], 120)

    def test_mirrored_transition_not_counted_twice(self):
        r = Rollout(Path('unused'))
        r.consume(self.event('2026-10-06T01:00:00Z', 'event_msg', {'type': 'token_count', 'info': {'total_token_usage': {'total_tokens': 20}}}))
        r.consume(self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'response_id': 'same', 'usage': {'total_tokens': 20}}))
        self.assertFalse(r.legacy)
        self.assertEqual(r.records['same'][1]['total_tokens'], 20)

    def test_same_length_rewrite_and_rewrite_plus_append(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'a.jsonl'
            a = self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'response_id': 'aaa', 'usage': {'total_tokens': 20}})
            b = self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'response_id': 'bbb', 'usage': {'total_tokens': 20}})
            self.write(path, [a]); r = Rollout(path); r.update()
            self.write(path, [b]); r.update()
            self.assertEqual(list(r.records), ['bbb'])
            self.write(path, [a, b]); r.update()
            self.assertEqual(set(r.records), {'aaa', 'bbb'})

    def test_malformed_json_structures_and_numbers(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'sessions').mkdir()
            events = [[], {'payload': []}, self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'usage': []}),
                self.event('2026-10-06T01:00:00Z', 'token_usage_record', {'response_id': 'a', 'usage': {'total_tokens': '100'}})]
            self.write(root / 'sessions/a.jsonl', events)
            state = LocalTelemetry(root).snapshot(dt.datetime(2026,10,6,12,tzinfo=BEIJING).timestamp())
            self.assertEqual(state['todayTokens'], 0)
            self.assertGreaterEqual(state['readErrors'], 2)

    def test_running_collector_crosses_midnight(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'sessions').mkdir()
            self.write(root / 'sessions/a.jsonl', [self.event('2026-10-05T15:59:59Z', 'token_usage_record', {'response_id': 'before', 'usage': {'total_tokens': 99}}),
                self.event('2026-10-05T16:00:00Z', 'token_usage_record', {'response_id': 'after', 'usage': {'total_tokens': 10}})])
            local = LocalTelemetry(root)
            midnight = dt.datetime(2026,10,6,tzinfo=BEIJING).timestamp()
            self.assertEqual(local.snapshot(midnight - 1)['todayTokens'], 99)
            self.assertEqual(local.snapshot(midnight)['todayTokens'], 10)

    def test_initialize_failure_closes_process(self):
        process = mock.Mock(); process.poll.return_value = None
        with mock.patch.object(account.shutil, 'which', return_value='codex'), mock.patch.object(account.subprocess, 'Popen', return_value=process), mock.patch.object(account.threading, 'Thread'), mock.patch.object(account.AccountReader, 'call', side_effect=TimeoutError):
            with self.assertRaises(TimeoutError):
                account.AccountReader(Path('.'))
        process.terminate.assert_called_once()
        process.wait.assert_called_once()

    def test_calls_cancel_and_eof_without_timeout(self):
        reader = account.AccountReader.__new__(account.AccountReader)
        reader.stop_event = threading.Event(); reader.closed = threading.Event()
        reader.messages = queue.Queue(); reader.serial = 0; reader.process = mock.Mock()
        reader.messages.put(None)
        start = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, 'closed'):
            reader.call('account/rateLimits/read')
        self.assertLess(time.monotonic() - start, .5)
        reader.stop_event.set()
        with self.assertRaisesRegex(RuntimeError, 'cancelled'):
            reader.call('account/rateLimits/read')

    def test_slow_initialize_does_not_block_snapshot_and_cancels(self):
        entered = threading.Event()
        def slow(home, stop):
            entered.set(); stop.wait(2)
            raise RuntimeError('cancelled')
        with mock.patch.object(account, 'AccountReader', side_effect=slow):
            poller = collector.AccountPoller(Path('.'))
            self.assertTrue(entered.wait(1))
            start = time.monotonic(); poller.snapshot()
            self.assertLess(time.monotonic() - start, .1)
            poller.close()
            self.assertFalse(poller.thread.is_alive())

    def test_atomic_write_retry_cleanup_and_distinct_names(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'state.json'
            replace = collector.os.replace
            names = []
            def flaky(src, dst):
                names.append(str(src))
                if len(names) == 1:
                    raise PermissionError('reader lock')
                replace(src, dst)
            with mock.patch.object(collector.os, 'replace', side_effect=flaky):
                collector.atomic_json(path, {'a': 1})
                collector.atomic_json(path, {'a': 2})
            self.assertEqual(json.loads(path.read_text()), {'a': 2})
            self.assertNotEqual(names[0], names[-1])
            with mock.patch.object(collector.os, 'replace', side_effect=PermissionError):
                with self.assertRaises(PermissionError):
                    collector.atomic_json(path, {'a': 3})
            self.assertEqual(list(Path(temp).glob('*.tmp')), [])

    def test_run_finally_closes_poller_on_local_failure(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(collector, 'AccountPoller') as poll, mock.patch.object(collector.LocalTelemetry, 'snapshot', side_effect=RuntimeError('bad')):
            args = argparse.Namespace(codex_home=temp, state=str(Path(temp)/'state.json'), stop=None, local_only=False, once=False)
            with self.assertRaises(RuntimeError): collector.run(args)
            poll.return_value.close.assert_called_once()

    def test_run_publishes_local_state_while_account_initializes(self):
        entered = threading.Event()
        def slow(home, stop):
            entered.set(); stop.wait(2)
            raise RuntimeError('cancelled')
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp) / 'state.json'; marker = Path(temp) / 'stop'
            original = collector.atomic_json
            def write_and_stop(path, data):
                original(path, data); marker.write_text('stop')
            args = argparse.Namespace(codex_home=temp, state=str(state), stop=str(marker), local_only=False, once=False)
            with mock.patch.object(account, 'AccountReader', side_effect=slow), mock.patch.object(collector, 'atomic_json', side_effect=write_and_stop):
                start = time.monotonic(); collector.run(args)
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - start, 1)
            self.assertEqual(json.loads(state.read_text())['status'], 'idle')
            self.assertFalse(marker.exists())

    def test_reset_credit_count_uses_authoritative_count(self):
        self.assertEqual(account.reset_credit_count({'rateLimitResetCredits': {'availableCount': 4, 'credits': [{}]}}), 4)
        self.assertEqual(account.reset_credit_count({'rateLimitResetCredits': {'availableCount': 0}}), 0)
        for value in (None, {}, {'credits': [{}]}, {'availableCount': -1}, {'availableCount': True}, {'availableCount': '2'}):
            self.assertIsNone(account.reset_credit_count({'rateLimitResetCredits': value}))

    def test_optional_usage_failure_preserves_quota(self):
        called = threading.Event()
        reader = mock.Mock()
        def call(method):
            if method == 'account/rateLimits/read':
                return {'rateLimits': {'primary': {'usedPercent': 10}}}
            called.set(); raise RuntimeError('not supported')
        reader.call.side_effect = call
        with mock.patch.object(account, 'AccountReader', return_value=reader):
            poller = collector.AccountPoller(Path('.'))
            self.assertTrue(called.wait(1))
            self.assertEqual(poller.snapshot()['rateLimits']['primary']['usedPercent'], 10)
            poller.close()
        reader.close.assert_called_once()


class AccountSafetyTests(unittest.TestCase):
    def test_error_numbers_are_not_mistaken_for_http_status(self):
        error = account.AccountReadError({'code': -32000,
            'message': 'request 403 failed after 429 bytes', 'data': {'requestId': 401}})
        self.assertIsNone(error.status)
        self.assertEqual(error.category, 'endpoint_error')
        structured = account.AccountReadError({'code': -32000, 'message': 'denied',
            'data': {'httpStatus': 403}})
        self.assertEqual(structured.category, 'auth_or_access')

    def poll_cycles(self, reader, count):
        clock = [0]
        delays = []
        with mock.patch.object(account.threading, 'Thread'):
            poller = collector.AccountPoller(Path('.'))
        def wait(delay=None):
            delays.append(delay)
            clock[0] += delay or 0
            if len(delays) >= count or delay is None:
                poller.stop_event.set()
            return poller.stop_event.is_set()
        poller.stop_event.wait = wait
        with mock.patch.object(account, 'AccountReader', return_value=reader), \
                mock.patch.object(account.time, 'monotonic', side_effect=lambda: clock[0]), \
                mock.patch.object(account.random, 'uniform', return_value=0):
            poller._poll()
        return poller.snapshot(), delays

    def test_failures_back_off_and_recovery_restores_interval(self):
        reader = mock.Mock()
        reader.call.side_effect = [TimeoutError(), TimeoutError(), TimeoutError(),
            {'rateLimits': {'primary': {'usedPercent': 10}}}, {'dailyUsageBuckets': []}]
        state, delays = self.poll_cycles(reader, 4)
        self.assertEqual(delays, [60, 120, 240, 60])
        self.assertTrue(state['accountConnected'])
        self.assertIn('resolvedAt', state['lastAccountError'])
        self.assertEqual(state['lastAccountError']['category'], 'timeout')

    def test_auth_error_pauses_without_reconnecting(self):
        reader = mock.Mock()
        reader.call.side_effect = account.AccountReadError({'code': -32000,
            'message': 'HTTP 401 refresh_token_reused secret-token'})
        state, delays = self.poll_cycles(reader, 10)
        self.assertEqual(delays, [None])
        self.assertTrue(state['accountPaused'])
        self.assertIsNone(state['accountNextRetryAt'])
        self.assertNotIn('secret-token', json.dumps(state))
        reader.call.assert_called_once_with('account/rateLimits/read')
        reader.close.assert_called_once()

    def test_unsupported_usage_is_disabled_and_quota_keeps_refreshing(self):
        reader = mock.Mock()
        def call(method):
            if method == 'account/usage/read':
                raise account.AccountReadError({'code': -32601, 'message': 'Method not found'})
            return {'rateLimits': {'primary': {'usedPercent': 10}}}
        reader.call.side_effect = call
        state, delays = self.poll_cycles(reader, 5)
        self.assertEqual(delays, [60] * 5)
        self.assertEqual(reader.call.call_args_list.count(mock.call('account/usage/read')), 1)
        self.assertTrue(state['accountConnected'])
        self.assertFalse(state['accountPaused'])

    def test_successful_queries_keep_original_one_minute_frequency(self):
        reader = mock.Mock(return_value={})
        reader.call.return_value = {}
        _, delays = self.poll_cycles(reader, 7)
        self.assertEqual(delays, [60] * 7)
        self.assertEqual(reader.call.call_args_list.count(mock.call('account/rateLimits/read')), 7)
        self.assertEqual(reader.call.call_args_list.count(mock.call('account/usage/read')), 7)

    def test_usage_access_denied_pauses_entire_account_connection(self):
        reader = mock.Mock()
        reader.call.side_effect = [{}, account.AccountReadError({'message': 'HTTP 403 Forbidden'})]
        state, delays = self.poll_cycles(reader, 4)
        self.assertEqual(delays, [None])
        self.assertTrue(state['accountPaused'])
        self.assertFalse(state['accountConnected'])
        self.assertEqual(state['lastUsageError']['httpStatus'], 403)

    def test_local_only_never_starts_account_poller(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(collector, 'AccountPoller') as poll:
            args = argparse.Namespace(codex_home=temp, state=str(Path(temp) / 'state.json'),
                stop=None, local_only=True, once=True)
            collector.run(args)
            poll.assert_not_called()
            self.assertTrue(json.loads(Path(args.state).read_text())['localOnly'])

    def test_rate_limit_waits_for_service_delay_then_recovers(self):
        reader = mock.Mock()
        reader.call.side_effect = [account.AccountReadError({'message': 'HTTP 429 Too Many Requests',
            'data': {'retryAfterSeconds': 1200}}), {}, {}]
        state, delays = self.poll_cycles(reader, 2)
        self.assertEqual(delays, [1200, 60])
        self.assertFalse(state['accountPaused'])
        self.assertTrue(state['accountConnected'])

    def test_repeated_failures_are_capped_and_optional_failure_backs_off(self):
        with mock.patch.object(account.random, 'uniform', return_value=15):
            self.assertEqual(account.retry_delay(100), 900)
        reader = mock.Mock()
        def call(method):
            if method == 'account/usage/read':
                raise TimeoutError('sensitive server text')
            return {}
        reader.call.side_effect = call
        state, delays = self.poll_cycles(reader, 7)
        self.assertEqual(delays, [60] * 7)
        self.assertEqual(reader.call.call_args_list.count(mock.call('account/usage/read')), 3)
        self.assertNotIn('sensitive server text', json.dumps(state))

    def test_rpc_error_keeps_only_safe_metadata(self):
        reader = account.AccountReader.__new__(account.AccountReader)
        reader.stop_event = threading.Event(); reader.closed = threading.Event()
        reader.messages = queue.Queue(); reader.serial = 0; reader.process = mock.Mock()
        reader.messages.put({'id': 1, 'error': {'code': -32000, 'message': 'HTTP 403 secret-value'}})
        with self.assertRaises(account.AccountReadError) as raised:
            reader.call('account/rateLimits/read')
        error = raised.exception
        self.assertEqual(error.category, 'auth_or_access')
        self.assertEqual(error.status, 403)
        self.assertNotIn('secret-value', str(error))


class CatalogSafetyTests(unittest.TestCase):
    def test_refresh_request_is_consumed_and_acknowledged_without_account_queries(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent / 'runtime') as temp, \
                mock.patch.object(collector, 'DesktopStateReader') as desktop, \
                mock.patch.object(collector, 'AccountPoller') as account:
            root = Path(temp); request = root / 'refresh'
            request.write_text('manual-refresh-test', encoding='utf-8-sig')
            desktop.return_value.snapshot.return_value = {'connected': True, 'reads': {}}
            args = argparse.Namespace(codex_home=temp, state=str(root / 'state.json'),
                stop=None, refresh=str(request), local_only=True, once=True)
            collector.run(args)
            state = json.loads((root / 'state.json').read_text(encoding='utf-8'))
            self.assertEqual(state['refreshRequestId'], 'manual-refresh-test')
            self.assertFalse(request.exists())
            desktop.return_value.request_refresh.assert_called_once()
            account.assert_not_called()

    def test_null_rollout_path_does_not_stop_local_telemetry(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with closing(sqlite3.connect(root / 'state_5.sqlite')) as db, db:
                db.execute('CREATE TABLE threads(id,title,rollout_path,archived)')
                db.execute('INSERT INTO threads VALUES(?,?,?,?)', ('cloud', None, None, 0))
            local = LocalTelemetry(root)
            self.assertEqual(local.snapshot()['status'], 'idle')
            self.assertIn('cloud', local.eligible_threads)

    def test_catalog_error_preserves_last_complete_catalog(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with closing(sqlite3.connect(root / 'state_5.sqlite')) as db, db:
                db.execute('CREATE TABLE threads(id,title,rollout_path,archived)')
                db.execute('INSERT INTO threads VALUES(?,?,?,?)', ('one', 'title', None, 0))
            local = LocalTelemetry(root); local.discover()
            with closing(sqlite3.connect(root / 'state_5.sqlite')) as db, db:
                db.execute('DROP TABLE threads')
            local.discover()
            self.assertEqual(local.eligible_threads, {'one'})
            self.assertEqual(local.titles, {'one': 'title'})
            self.assertGreater(local.read_errors, 0)


if __name__ == '__main__':
    unittest.main()
