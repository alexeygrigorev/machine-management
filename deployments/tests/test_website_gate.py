import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch

HERE = Path(__file__).parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


drain = load('coolify-web-drain')
patcher = load('patch-coolify-drain')
APP = 'nax9srpks6z7w1jgpebiuwuo'
NAME = APP + '-20261215T000000'


def inspect(pid=42, app=APP, identity='new', status='running'):
    return json.dumps([{'Name': '/' + NAME, 'Id': identity,
                        'State': {'Status': status, 'Pid': pid, 'StartedAt': 'now'},
                        'Config': {'Labels': {'dtc.rolling-web.application': app}}}])


class WebsiteGateTests(unittest.TestCase):
    def test_exact_application_and_proxy_must_both_be_ready(self):
        for codes, expected in [(['200', '200'], True), (['503'], False),
                                (['200', '302'], False), (['200', '503'], False)]:
            with patch.object(drain, 'docker', return_value=inspect()), \
                    patch.object(drain.subprocess, 'check_output', side_effect=codes) as probe:
                self.assertEqual(drain.website_ready(APP, NAME), expected)
                commands = [c.args[0] for c in probe.call_args_list]
                self.assertEqual(commands[0][-1], 'http://127.0.0.1:8001/health/ready')
                self.assertEqual(commands[0][:5], ['nsenter', '--target', '42', '--net', '--'])
                if expected:
                    self.assertEqual(commands[1][-1], 'http://127.0.0.1:8099/ready')

    def test_no_reused_names_wrong_labels_stopped_or_old_candidate(self):
        with patch.object(drain, 'docker', side_effect=[inspect(), inspect(pid=53)]), \
                patch.object(drain.subprocess, 'check_output', return_value='200'):
            self.assertFalse(drain.website_ready(APP, NAME))
        for bad in (inspect(app='other'), inspect(status='restarting'), inspect(identity='old')):
            with patch.object(drain, 'docker', return_value=bad), self.assertRaises(ValueError):
                drain.website_ready(APP, NAME, 'old')
        self.assertFalse(drain.website_ready('other', NAME))
        self.assertFalse(drain.website_ready(APP, 'unrelated'))

    def test_health_loss_before_drain_keeps_old_serving(self):
        for ready in (False, True):
            with patch.object(drain, 'docker', return_value=inspect(identity='old')) as docker, \
                    patch.object(drain.time, 'sleep'), patch.object(drain, 'website_ready', return_value=ready) as gate:
                if ready:
                    drain.main('old', NAME)
                else:
                    with self.assertRaises(ValueError):
                        drain.main('old', NAME)
                gate.assert_called_once_with(APP, NAME, 'old')
                self.assertEqual(any(c.args[0] == 'exec' for c in docker.call_args_list), ready)

    def test_only_pinned_source_and_both_website_uuids(self):
        with self.assertRaises(ValueError):
            patcher.patch(b'unknown')
        config = json.loads((HERE / 'coolify-rolling-web.json').read_text())
        self.assertEqual(drain.WEBSITES, {a['app_uuid'] for a in config['applications']
                                          if a['name'] in ('website', 'website-b')})
        for app in config['applications']:
            self.assertEqual(app['app_uuid'] in patcher.METHOD, app['app_uuid'] in drain.WEBSITES)
