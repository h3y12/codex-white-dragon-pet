"""Read account quotas with a background poller and bounded retries."""
import json
import os
from pathlib import Path
import queue
import random
import re
import shutil
import subprocess
import threading
import time

from usage import number


class AccountReadError(RuntimeError):
    """Keep actionable error metadata without retaining server text or credentials."""
    def __init__(self, error):
        data = error if isinstance(error, dict) else {}
        code = data.get('code')
        self.code = code if type(code) is int else None
        detail = data.get('data') if isinstance(data.get('data'), dict) else {}
        message = data.get('message')
        text = message.lower() if isinstance(message, str) else ''
        statuses = (401, 403, 429, 500, 502, 503, 504)
        self.status = next((value for source in (detail, data)
            for key in ('httpStatus', 'statusCode', 'status_code', 'status')
            if type(value := source.get(key)) is int and value in statuses), None)
        if self.status is None and self.code in statuses:
            self.status = self.code
        if self.status is None:
            status = re.search(r'(?:\bhttp(?:/\d(?:\.\d)?)?\s+|\bstatus(?:\s+code)?\s*[:=]?\s*)(401|403|429|500|502|503|504)\b', text)
            self.status = int(status.group(1)) if status else None
        retry_after = detail.get('retryAfterSeconds', detail.get('retry_after', data.get('retryAfterSeconds')))
        self.retry_after = number(retry_after)
        if self.code == -32601:
            self.category = 'unsupported'
        elif self.status in (401, 403) or any(marker in text for marker in (
                'refresh_token_reused', 'refresh_token_expired', 'refresh_token_invalid',
                'unauthorized', 'not authenticated', 'authentication required', 'not logged in')):
            self.category = 'auth_or_access'
        elif self.status == 429:
            self.category = 'rate_limited'
        else:
            self.category = 'endpoint_error'
        super().__init__(self.category)


def account_error(method, error):
    return {'method': method, 'category': getattr(error, 'category',
        'timeout' if isinstance(error, TimeoutError) else 'connection'),
        'code': getattr(error, 'code', None), 'httpStatus': getattr(error, 'status', None),
        'occurredAt': time.time()}


def retry_delay(failures):
    # Jitter spreads reconnections across clients; even the first retry waits a minute.
    return min(900, 60 * 2 ** min(max(0, failures - 1), 4) + random.uniform(0, 15))


class AccountReader:
    """Bounded, cancellable read-only stdio connection."""
    def __init__(self, home, stop_event=None):
        self.stop_event = stop_event or threading.Event()
        self.process = self.reader = None
        self.closed = threading.Event()
        self.messages = queue.Queue()
        self.serial = 0
        executable = shutil.which('codex')
        if not executable:
            candidates = list((Path(os.environ.get('LOCALAPPDATA', '')) / 'OpenAI/Codex/bin').glob('*/codex.exe'))
            executable = str(max(candidates, key=lambda p: p.stat().st_mtime)) if candidates else None
        if not executable or self.stop_event.is_set():
            raise RuntimeError('Codex unavailable or reader cancelled')
        try:
            self.process = subprocess.Popen([executable, 'app-server', '--stdio'], stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding='utf-8',
                env=dict(os.environ, CODEX_HOME=str(home)), creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
            self.reader = threading.Thread(target=self._read, daemon=True)
            self.reader.start()
            self.call('initialize', {'clientInfo': {'name': 'white-dragon-pet', 'version': '1.0'}, 'capabilities': {'experimentalApi': True}})
            self.send({'method': 'initialized'})
        except BaseException:
            self.close()
            raise

    def _read(self):
        try:
            for line in self.process.stdout:
                try:
                    value = json.loads(line)
                    if isinstance(value, dict):
                        self.messages.put(value)
                except ValueError:
                    pass
        except (OSError, ValueError):
            pass
        finally:
            self.messages.put(None)

    def send(self, payload):
        if self.stop_event.is_set() or self.closed.is_set():
            raise RuntimeError('Reader cancelled')
        self.process.stdin.write(json.dumps(payload) + '\n')
        self.process.stdin.flush()

    def call(self, method, params=None):
        self.serial += 1
        ident = self.serial
        payload = {'id': ident, 'method': method}
        if params is not None:
            payload['params'] = params
        self.send(payload)
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if self.stop_event.is_set() or self.closed.is_set():
                raise RuntimeError('Reader cancelled')
            try:
                response = self.messages.get(timeout=min(.1, max(.001, deadline - time.monotonic())))
            except queue.Empty:
                continue
            if response is None:
                raise RuntimeError('Codex read connection closed')
            if response.get('id') == ident:
                if 'error' in response:
                    raise AccountReadError(response['error'])
                if not isinstance(response.get('result'), dict):
                    raise RuntimeError('Read endpoint unavailable or invalid result')
                return response.get('result', {})
        raise TimeoutError('Codex read timed out')

    def close(self):
        self.closed.set()
        if self.process is not None:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait(timeout=1)
            if self.reader is not None and self.reader is not threading.current_thread():
                self.reader.join(timeout=1)
            for stream in (self.process.stdin, self.process.stdout):
                if stream:
                    stream.close()


def reset_credit_count(reply):
    credits = reply.get('rateLimitResetCredits')
    count = credits.get('availableCount') if isinstance(credits, dict) else None
    # Detail rows can be capped: only the service's availableCount is authoritative.
    return count if type(count) is int and count >= 0 else None


class AccountPoller:
    """Account I/O never blocks the one-second local telemetry loop."""
    def __init__(self, home):
        self.home = home
        self.stop_event = threading.Event()
        self.ready = threading.Event()
        self.lock = threading.Lock()
        self.cache = {'rateLimits': None, 'rateUpdatedAt': 0, 'officialBuckets': None, 'accountConnected': False, 'resetCreditCount': None}
        self.cache.update(accountPaused=False, accountNextRetryAt=None,
            lastAccountError=None, lastUsageError=None)
        self.thread = threading.Thread(target=self._poll, daemon=True)
        self.thread.start()

    def snapshot(self):
        with self.lock:
            return dict(self.cache)

    def _poll(self):
        account = None
        failures = usage_failures = 0
        usage_due = 0
        usage_disabled = False
        try:
            while not self.stop_event.is_set():
                delay = 60
                method = 'initialize'
                try:
                    if account is None:
                        account = AccountReader(self.home, self.stop_event)
                    method = 'account/rateLimits/read'
                    reply = account.call('account/rateLimits/read')
                    limits = reply.get('rateLimitsByLimitId')
                    rate = (limits.get('codex') if isinstance(limits, dict) else None) or reply.get('rateLimits')
                    with self.lock:
                        self.cache.update(rateLimits=rate if isinstance(rate, dict) else None,
                            rateUpdatedAt=time.time(), accountConnected=True, resetCreditCount=reset_credit_count(reply))
                        if self.cache['lastAccountError'] and 'resolvedAt' not in self.cache['lastAccountError']:
                            self.cache['lastAccountError'] = dict(self.cache['lastAccountError'], resolvedAt=time.time())
                    failures = 0
                    self.ready.set()
                    if not usage_disabled and time.monotonic() >= usage_due:
                        method = 'account/usage/read'
                        try:
                            buckets = account.call(method).get('dailyUsageBuckets')
                            with self.lock:
                                self.cache['officialBuckets'] = buckets if isinstance(buckets, list) else None
                                if self.cache['lastUsageError'] and 'resolvedAt' not in self.cache['lastUsageError']:
                                    self.cache['lastUsageError'] = dict(self.cache['lastUsageError'], resolvedAt=time.time())
                            usage_failures = 0
                            usage_due = time.monotonic() + 60
                        except (OSError, RuntimeError, TimeoutError, queue.Empty) as error:
                            with self.lock:
                                self.cache['officialBuckets'] = None
                                self.cache['lastUsageError'] = account_error(method, error)
                            if getattr(error, 'category', None) == 'auth_or_access':
                                raise
                            usage_disabled = getattr(error, 'category', None) == 'unsupported'
                            usage_failures += 1
                            usage_delay = max(retry_delay(usage_failures), getattr(error, 'retry_after', 0))
                            usage_due = time.monotonic() + usage_delay
                            if getattr(error, 'category', None) == 'rate_limited':
                                delay = max(delay, usage_delay)
                except (OSError, RuntimeError, TimeoutError, queue.Empty) as error:
                    if account:
                        account.close()
                    account = None
                    with self.lock:
                        self.cache['accountConnected'] = False
                        self.cache['resetCreditCount'] = None
                        self.cache['officialBuckets'] = None
                        self.cache['lastAccountError'] = account_error(method, error)
                        self.cache['accountPaused'] = getattr(error, 'category', None) in ('auth_or_access', 'unsupported')
                    failures += 1
                    delay = max(retry_delay(failures), getattr(error, 'retry_after', 0))
                finally:
                    self.ready.set()
                with self.lock:
                    paused = self.cache['accountPaused']
                    self.cache['accountNextRetryAt'] = None if paused else time.time() + delay
                if paused:
                    self.stop_event.wait()
                else:
                    self.stop_event.wait(delay)
        finally:
            if account:
                account.close()

    def close(self):
        self.stop_event.set()
        self.thread.join(timeout=4)
