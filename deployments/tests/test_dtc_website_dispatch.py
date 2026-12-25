"""DTC website timers must dispatch without a human or agent session alive.

24 Dec 2026: the units ran `~/.local/bin/gh`, which resolved to the agent
push-hold shim on the user manager's PATH. Its 24-hour hold cache, refreshed
only by agent shells, ran out after the Hub human session expired, and every
production release, content sync and mail canary watch dispatch was refused
for four hours.
"""
import configparser
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

DEPLOYMENTS = Path(__file__).resolve().parents[1]
DISPATCH = DEPLOYMENTS / 'dtc-website-dispatch.py'
UNITS = {
    'dtc-website-promote.service': '--honour-hold deploy-coolify-prod.yml -f scheduled=true',
    'dtc-website-content-sync.service': '--honour-hold content-sync.yml',
    'dtc-website-mail-canary-watch.service': 'mail-canary-watch.yml -f drill=false',
}
HELD = [{'project': 'DataTalksClub/website', 'aliases': ['datatalksclub/website'], 'reason': 'owner freeze'}]


def exec_start(name):
    parser = configparser.ConfigParser(strict=False, interpolation=None)
    parser.optionxform = str
    parser.read_string((DEPLOYMENTS / name).read_text())
    return parser['Service']['ExecStart']


class UnitTests(unittest.TestCase):
    def test_units_use_the_dispatcher_not_a_path_gh(self):
        prefix = '/usr/bin/python3 %h/.local/lib/dtc-website-dispatch/dtc-website-dispatch.py '
        for name, arguments in UNITS.items():
            with self.subTest(unit=name):
                self.assertEqual(exec_start(name), prefix + arguments)

    def test_installers_ship_the_dispatcher(self):
        for installer in ('install-dtc-website-promote.sh', 'install-dtc-website-content-sync.sh',
                          'install-dtc-website-mail-canary-watch.sh'):
            with self.subTest(installer=installer):
                self.assertIn('"$here/dtc-website-dispatch.py" '
                              '"$operator_home/.local/lib/dtc-website-dispatch/dtc-website-dispatch.py"',
                              (DEPLOYMENTS / installer).read_text())


class DispatchTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.calls = self.root / 'gh-calls'
        self.gh = self.root / 'gh'
        self.gh.write_text(f'#!/bin/sh\necho "$*" >> "{self.calls}"\n')
        self.gh.chmod(0o755)
        self.hub = self.root / 'hub'
        self.state = self.root / 'state'
        self.guard_cache = self.root / 'push-holds-cache.json'

    def hub_answers(self, items=None):
        """Hub reports `items`; None makes it fail like an expired session."""
        body = 'exit 1' if items is None else f"cat <<'EOF'\n{json.dumps({'items': items})}\nEOF"
        self.hub.write_text(f'#!/bin/sh\n{body}\n')
        self.hub.chmod(0o755)

    def run_dispatch(self, *args):
        # A guard-like `gh` first on PATH that refuses everything: the
        # dispatcher must never reach it.
        shim_dir = self.root / 'guard-bin'
        shim_dir.mkdir(exist_ok=True)
        shim = shim_dir / 'gh'
        shim.write_text('#!/bin/sh\necho "push-hold-guard: REFUSED" >&2\nexit 1\n')
        shim.chmod(0o755)
        env = {'HOME': str(self.root), 'PATH': f'{shim_dir}:/usr/bin:/bin',
               'DTC_DISPATCH_GH': str(self.gh), 'DTC_DISPATCH_HUB': str(self.hub),
               'DTC_DISPATCH_STATE_DIR': str(self.state), 'DTC_DISPATCH_GUARD_CACHE': str(self.guard_cache)}
        return subprocess.run([sys.executable, str(DISPATCH), *args], env=env, capture_output=True, text=True)

    def dispatched(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_dispatches_the_workflow_on_main(self):
        self.hub_answers([])
        result = self.run_dispatch('--honour-hold', 'deploy-coolify-prod.yml', '-f', 'scheduled=true')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatched(), ['workflow run deploy-coolify-prod.yml --repo DataTalksClub/website '
                                             '--ref main -f scheduled=true'])
        self.assertEqual(json.loads((self.state / 'push-holds.json').read_text())['items'], [])

    def test_unreadable_hub_and_expired_cache_still_dispatches(self):
        # The 24 Dec state: Hub session expired, guard cache older than 24 h.
        self.hub_answers(None)
        self.guard_cache.write_text(json.dumps({'at': time.time() - 30 * 3600, 'items': []}))
        result = self.run_dispatch('--honour-hold', 'deploy-coolify-prod.yml', '-f', 'scheduled=true')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.dispatched()), 1)
        self.assertIn('unreadable', result.stderr)
        self.assertIn('has no hold on DataTalksClub/website', result.stderr)

    def test_no_hub_binary_and_no_stored_list_still_dispatches(self):
        result = self.run_dispatch('--honour-hold', 'content-sync.yml')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatched(), ['workflow run content-sync.yml --repo DataTalksClub/website --ref main'])
        self.assertIn('no hold list was ever stored', result.stderr)

    def test_live_hold_skips_without_failing(self):
        self.hub_answers(HELD)
        result = self.run_dispatch('--honour-hold', 'deploy-coolify-prod.yml', '-f', 'scheduled=true')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.dispatched(), [])
        self.assertIn('owner freeze', result.stderr)

    def test_last_known_hold_skips_at_any_age_when_hub_is_unreadable(self):
        self.hub_answers(None)
        self.guard_cache.write_text(json.dumps({'at': time.time() - 90 * 3600, 'items': []}))
        self.state.mkdir()
        (self.state / 'push-holds.json').write_text(json.dumps({'at': time.time() - 60 * 3600, 'items': HELD}))
        result = self.run_dispatch('--honour-hold', 'content-sync.yml')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.dispatched(), [])

    def test_hold_on_another_project_does_not_skip(self):
        self.hub_answers([{'project': 'alexeygrigorev/agent-hub', 'aliases': [], 'reason': 'x'}])
        self.assertEqual(self.run_dispatch('--honour-hold', 'content-sync.yml').returncode, 0)
        self.assertEqual(len(self.dispatched()), 1)

    def test_monitoring_dispatch_ignores_holds(self):
        self.hub_answers(HELD)
        result = self.run_dispatch('mail-canary-watch.yml', '-f', 'drill=false')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.dispatched(), ['workflow run mail-canary-watch.yml --repo DataTalksClub/website '
                                             '--ref main -f drill=false'])

    def test_failed_dispatch_fails_the_unit(self):
        self.hub_answers([])
        self.gh.write_text('#!/bin/sh\nexit 4\n')
        self.assertEqual(self.run_dispatch('--honour-hold', 'content-sync.yml').returncode, 4)

    def test_usage_error_without_a_workflow(self):
        self.assertEqual(self.run_dispatch('--honour-hold').returncode, 2)
        self.assertEqual(self.dispatched(), [])


if __name__ == '__main__':
    unittest.main()
