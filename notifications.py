"""Combine saved unread flags, live approvals and pending questions."""
from contextlib import closing
import json
import re
import sqlite3



def async_reply_keys(text):
    """Only explicit Codex reply metadata resolves asynchronous questions."""
    result = set()
    for body in re.findall(r'<send_user_message_question_reply>(.*?)</send_user_message_question_reply>', text, re.S):
        try:
            replies = json.loads(body)
            for reply in replies if isinstance(replies, list) else []:
                ident = json.loads(reply.get('questionItemId', '')) if isinstance(reply, dict) else None
                if (isinstance(ident, list) and len(ident) >= 3 and ident[0] == 'request_user_input_async'
                        and isinstance(ident[1], str) and isinstance(ident[2], int) and 'answer' in reply):
                    result.add((ident[1], ident[2]))
        except (ValueError, TypeError):
            continue
    return result


def desktop_notifications(home, eligible_threads):
    """Read the desktop's saved read state; never mark anything read here."""
    notifications = {}
    errors = 0
    saved = home / '.codex-global-state.json'
    if saved.exists():
        try:
            data = json.loads(saved.read_text(encoding='utf-8-sig'))
            state = data.get('electron-thread-read-state-v1', {})
            if not isinstance(state, dict) or state.get('version') != 1:
                raise ValueError('Unsupported desktop read-state format')
            identities = state.get('unreadByIdentity', {})
            if not isinstance(identities, dict):
                raise ValueError('Invalid desktop read state')
            for hosts in identities.values():
                if not isinstance(hosts, dict):
                    continue
                for host, ids in hosts.items():
                    if host.startswith('local:') and isinstance(ids, list):
                        for ident in ids:
                            if isinstance(ident, str) and ident in eligible_threads:
                                notifications[ident] = 'Codex 消息'
        except (OSError, ValueError, AttributeError):
            errors += 1
    database = home / 'sqlite/codex-dev.db'
    if database.exists():
        try:
            with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=.2)) as con:
                for ident, title, thread_id in con.execute('SELECT id, title, thread_id FROM inbox_items WHERE read_at IS NULL ORDER BY created_at DESC'):
                    key = thread_id or ('inbox:' + str(ident))
                    notifications.setdefault(key, title or 'Codex 收件箱消息')
        except sqlite3.Error:
            errors += 1
    return notifications, errors


def resolve_notifications(home, eligible_threads, desktop, task_rollouts, excluded_ids):
    """Reconcile saved and live unread state without hiding newer output."""
    notifications, notification_errors = desktop_notifications(home, eligible_threads)
    notification_errors += desktop.get('waitingReadErrors', 0)
    for ident, unread in desktop.get('reads', {}).items():
        if ident not in eligible_threads:
            continue
        rollout = task_rollouts.get(ident)
        # Never let an earlier read confirmation suppress a newly completed turn.
        if not rollout or desktop.get('updatedAt', 0) >= rollout.last_event:
            if unread is True:
                notifications[ident] = 'Codex 消息'
            elif unread is False:
                notifications.pop(ident, None)
    return {key: title for key, title in notifications.items() if key not in excluded_ids}, notification_errors
