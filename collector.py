"""Read-only Codex telemetry. No inference, key extraction, or account mutations."""
import argparse
import json
import tempfile
import os
from pathlib import Path
import time
from desktop_state import DesktopStateReader

from account import AccountPoller
from usage import LocalTelemetry, number


def atomic_json(path, value):
    handle, filename = tempfile.mkstemp(prefix=path.name + '-', suffix='.tmp', dir=path.parent)
    temp = Path(filename)
    try:
        with os.fdopen(handle, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False, allow_nan=False)
        for attempt in range(6):
            try:
                os.replace(temp, path)
                return
            except PermissionError:
                if attempt == 5:
                    raise
                time.sleep(.02 * (attempt + 1))
    finally:
        temp.unlink(missing_ok=True)


def run(args):
    home = Path(args.codex_home or os.environ.get('CODEX_HOME') or (Path.home() / '.codex')).resolve()
    destination = Path(args.state).resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)
    local = LocalTelemetry(home)
    try:
        local.dismissed_questions.update(
            destination.with_name('dismissed-questions.txt').read_text(encoding='utf-8-sig').split()
        )
    except (OSError, UnicodeError):
        pass
    poller = None
    desktop_reader = None
    stop = Path(args.stop) if args.stop else None
    refresh = Path(args.refresh) if getattr(args, 'refresh', None) else None
    refresh_id = None
    try:
        if not (stop and stop.exists()):
            desktop_reader = DesktopStateReader(home, Path(__file__).parent)
            local.desktop_state = desktop_reader.snapshot
            if args.once:
                desktop_reader.ready.wait(9)
        if not args.local_only and not (stop and stop.exists()):
            poller = AccountPoller(home)
            if args.once:
                poller.ready.wait(15)
        while not (stop and stop.exists()):
            if refresh and refresh.exists():
                try:
                    request_id = refresh.read_text(encoding='utf-8-sig').strip()[:80]
                    refresh.unlink()
                    refresh_id = request_id
                    local.next_discovery = 0
                    if desktop_reader:
                        desktop_reader.request_refresh()
                except (OSError, UnicodeError):
                    pass
            now = time.time()
            state = local.snapshot(now)
            state['refreshRequestId'] = refresh_id
            state.update(updatedAt=now, accountConnected=False, officialDayTokens=None, resetCreditCount=None)
            state.update(localOnly=args.local_only, accountPaused=False, accountNextRetryAt=None,
                lastAccountError=None, lastUsageError=None)
            if poller:
                account = poller.snapshot()
                for key in ('accountPaused', 'accountNextRetryAt', 'lastAccountError', 'lastUsageError'):
                    state[key] = account[key]
                state['accountConnected'] = account['accountConnected']
                state['resetCreditCount'] = account['resetCreditCount']
                if account['rateLimits'] and account['rateUpdatedAt'] >= state['rateUpdatedAt']:
                    state['rateLimits'] = account['rateLimits']
                    state['rateUpdatedAt'] = account['rateUpdatedAt']
                state['officialDayTokens'] = next((number(b.get('tokens')) for b in account['officialBuckets'] or []
                    if isinstance(b, dict) and b.get('startDate') == state['date']), None)
            if stop and stop.exists():
                break
            try:
                atomic_json(destination, state)
            except PermissionError:
                if args.once:
                    raise
                # A transient Windows reader handle must not stop telemetry.
            if args.once:
                return
            for _ in range(10):
                if stop and stop.exists():
                    break
                time.sleep(.1)
                if refresh and refresh.exists():
                    break
    finally:
        if desktop_reader:
            desktop_reader.close()
        if poller:
            poller.close()
        if stop:
            stop.unlink(missing_ok=True)
        if refresh:
            refresh.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--state', default=str(Path(__file__).with_name('runtime') / 'state.json'))
    parser.add_argument('--codex-home')
    parser.add_argument('--stop')
    parser.add_argument('--refresh')
    parser.add_argument('--once', action='store_true')
    parser.add_argument('--local-only', action='store_true')
    run(parser.parse_args())
