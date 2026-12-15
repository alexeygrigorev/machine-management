#!/usr/bin/env python3
"""Remote-host pre-stop hook: remove old web from traffic before SIGTERM."""
import json
import re
import subprocess
import sys
import time


def docker(*args):
    return subprocess.check_output(['docker', *args], text=True, timeout=15)


WEBSITES = {'nax9srpks6z7w1jgpebiuwuo', 'd18vjytnnuq6xyzi71ulnnhk'}


def website_ready(application, name, old_id=None):
    if application not in WEBSITES or not re.fullmatch(application + r'-[a-zA-Z0-9_.-]+', name):
        return False

    def identity():
        container = json.loads(docker('inspect', '--type', 'container', name))[0]
        state = container['State']
        if (container['Name'] != '/' + name or container['Id'] == old_id
                or container['Config']['Labels'].get('dtc.rolling-web.application') != application
                or state['Status'] != 'running' or state['Pid'] <= 1):
            raise ValueError('Candidate identity or state mismatch')
        return container['Id'], state['Pid'], state['StartedAt']

    before = identity()
    # Host curl uses only the candidate network namespace. The live app check
    # must pass too: /ready intentionally latches after the first success.
    for path in ('8001/health/ready', '8099/ready'):
        status = subprocess.check_output([
            'nsenter', '--target', str(before[1]), '--net', '--', 'curl', '-q',
            '--noproxy', '*', '--max-time', '2', '--silent', '--output', '/dev/null',
            '--write-out', '%{http_code}', 'http://127.0.0.1:' + path,
        ], text=True, timeout=4)
        if status != '200':
            return False
    return identity() == before


def main(name, candidate=None):
    if not re.fullmatch(r'[a-zA-Z0-9_.-]+', name):
        raise ValueError('Invalid container name')
    old = json.loads(docker('inspect', name))[0]
    application = old['Config']['Labels'].get('dtc.rolling-web.application')
    # First adoption replaces a legacy container without the readiness agent.
    # Use a distinct, higher-priority new namespace for that migration.
    if not application:
        if candidate is not None:
            raise ValueError('Expected website application label')
        return
    if candidate is not None:
        time.sleep(3)
        if not website_ready(application, candidate, old['Id']):
            raise ValueError('Website replacement not ready')
    else:
        candidates = docker('ps', '-q', '--filter', 'label=dtc.rolling-web.application=' + application).split()
        containers = json.loads(docker('inspect', *candidates))
        ready = [c for c in containers if c['Id'] != old['Id']
                 and c['State'].get('Health', {}).get('Status') == 'healthy']
        if not ready:
            raise ValueError('Refusing to drain the only healthy web replica')
        # Keep the serving process alive while the proxy discovers the replacement.
        time.sleep(3)
    docker('exec', name, 'python', '/opt/rolling-readiness.py', 'drain')
    # Active Traefik checks run every five seconds; allow three full intervals
    # before Docker sends TERM. In-flight application requests can finish.
    time.sleep(15)
    print('Old web backend drained; healthy replacement retained.', flush=True)


if __name__ == '__main__':
    try:
        if sys.argv[1] == '--probe':
            print('healthy' if website_ready(*sys.argv[2:]) else 'starting')
        else:
            main(*sys.argv[1:])
    except Exception as error:
        if sys.argv[1:2] == ['--probe']:
            print('starting')
            sys.exit(0)
        print('Web drain refused (' + type(error).__name__ + '); keep old container.', file=sys.stderr)
        sys.exit(1)
