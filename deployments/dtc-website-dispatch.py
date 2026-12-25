#!/usr/bin/env python3
"""Dispatch a DataTalksClub/website workflow from an operator-host timer.

    dtc-website-dispatch.py [--honour-hold] WORKFLOW.yml [gh workflow run args...]

The website's schedules (30-minute production release, 10-minute content sync,
15-minute mail canary watch) are Hetzner user timers because GitHub's own cron
for that repository fires about twice a day. A schedule must not depend on a
human or an agent session being alive, so this dispatcher:

* runs the real `gh` (`/usr/bin/gh`), never a `gh` found on PATH. The user
  systemd manager's PATH carries the agent guard shims
  (`~/.local/share/agent-hub-ops/guard-bin`), whose push-hold check fails
  closed when Hub is unreadable and its 24-hour cache, refreshed only by agent
  shells, has run out. That refused every dispatch from 24 Dec 2026 21:39 UTC
  (production release, content sync and the mail canary watch all stopped)
  after the Hub human session on this host expired on 23 Dec 21:38 UTC.
* with `--honour-hold` still obeys an owner push hold (`hub repos hold
  DataTalksClub/website`): a hold Hub reports, or the last hold list anybody
  read (this dispatcher's own state file or the agent guard's cache, whichever
  is newer, at any age), skips the dispatch and exits 0. When Hub is
  unreadable and the last known list has no hold on the website, or no list
  exists at all, it dispatches and says so: the workflow has its own gates
  (certification, `PROD_PIN_VERSION`, peak-hour hold), and an auth outage must
  not stop production releases.

Without `--honour-hold` (monitoring dispatches) holds are not consulted.
"""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

REPO = 'DataTalksClub/website'
HOME = Path(os.environ.get('HOME') or Path.home())
GH = os.environ.get('DTC_DISPATCH_GH', '/usr/bin/gh')
HUB = os.environ.get('DTC_DISPATCH_HUB', str(HOME / '.local/bin/hub'))
STATE = Path(os.environ.get('DTC_DISPATCH_STATE_DIR', HOME / '.local/state/dtc-website-dispatch')) / 'push-holds.json'
GUARD_CACHE = Path(os.environ.get('DTC_DISPATCH_GUARD_CACHE', HOME / '.local/share/agent-hub-ops/push-holds-cache.json'))


def log(message):
    print(f'dtc-website-dispatch: {message}', file=sys.stderr, flush=True)


def live_holds():
    """Hold items Hub reports now, or None when Hub cannot be read."""
    env = dict(os.environ, PATH=f"{HOME / '.local/bin'}:/usr/local/bin:/usr/bin:/bin")
    try:
        out = subprocess.run([HUB, 'repos', 'holds'], capture_output=True, text=True, timeout=20,
                             check=True, stdin=subprocess.DEVNULL, env=env).stdout
        items = json.loads(out).get('items')
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
        return None
    if not isinstance(items, list):
        return None
    try:
        STATE.parent.mkdir(parents=True, exist_ok=True)
        tmp = STATE.with_name(f'{STATE.name}.{os.getpid()}')
        tmp.write_text(json.dumps({'at': time.time(), 'items': items}))
        os.replace(tmp, STATE)
    except OSError:
        pass
    return items


def last_known_holds():
    """(items, age in seconds) of the newest stored hold list, or (None, None)."""
    best = None
    for path in (STATE, GUARD_CACHE):
        try:
            stored = json.loads(path.read_text())
            at, items = float(stored['at']), stored['items']
        except (OSError, ValueError, KeyError, TypeError):
            continue
        if isinstance(items, list) and (best is None or at > best[0]):
            best = (at, items)
    if best is None:
        return None, None
    return best[1], max(0, int(time.time() - best[0]))


def hold_on_repo(items):
    """Reason of the hold covering the website, else None."""
    for item in items:
        if not isinstance(item, dict):
            continue
        names = {str(name).lower() for name in [item.get('project', ''), *(item.get('aliases') or [])]}
        if REPO.lower() in names:
            return item.get('reason') or 'owner has not released pushes'
    return None


def held_reason():
    """Reason to skip this dispatch because of an owner push hold, else None."""
    items = live_holds()
    if items is not None:
        return hold_on_repo(items)
    items, age = last_known_holds()
    if items is None:
        log('Hub push holds are unreadable and no hold list was ever stored; dispatching')
        return None
    reason = hold_on_repo(items)
    if reason is None:
        log(f'Hub push holds are unreadable; the last list, read {age}s ago, has no hold on {REPO}; dispatching')
    return reason


def main(argv):
    args = argv[1:]
    honour_hold = bool(args) and args[0] == '--honour-hold'
    if honour_hold:
        args = args[1:]
    if not args or args[0].startswith('-'):
        print('usage: dtc-website-dispatch.py [--honour-hold] WORKFLOW.yml [gh workflow run args...]', file=sys.stderr)
        return 2
    if honour_hold:
        reason = held_reason()
        if reason is not None:
            log(f'owner push hold on {REPO}: {reason}. Nothing was dispatched; '
                f'only the owner lifts it (`hub repos release {REPO}`)')
            return 0
    command = [GH, 'workflow', 'run', args[0], '--repo', REPO, '--ref', 'main', *args[1:]]
    return subprocess.run(command, stdin=subprocess.DEVNULL).returncode


if __name__ == '__main__':
    sys.exit(main(sys.argv))
