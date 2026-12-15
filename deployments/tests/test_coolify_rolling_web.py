import copy
import base64
import importlib.util
import json
import io
import subprocess
import tempfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('rolling', Path(__file__).parents[1] / 'coolify-rolling-web.py')
rolling = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rolling)


class RollingTests(unittest.TestCase):
    def test_conflicting_live_service_probe_settings_are_rejected(self):
        config = {'app_uuid': 'native', 'ssh_host': 'node'}
        key = 'traefik.http.services.web.loadbalancer.healthcheck.interval'
        with patch.object(rolling.subprocess, 'check_output', return_value=json.dumps({key: '2s'}) + '\n'):
            with self.assertRaisesRegex(ValueError, 'conflicts'):
                rolling.verify_routing_overlap(config, key + '=5s')
        with patch.object(rolling.subprocess, 'check_output', return_value=json.dumps({key: '5s'}) + '\n'):
            rolling.verify_routing_overlap(config, key + '=5s')

    def test_metadata_match_does_not_hide_conflicting_live_routing(self):
        config = {**self.config, 'guard_routing_overlap': True}
        def new(config):
            return 'ghcr.io/org/web:20261110-120000-abcdef0', {'SECRET': 'private'}
        with patch.object(rolling, 'verify_routing_overlap', side_effect=ValueError('live conflict')):
            with self.assertRaisesRegex(ValueError, 'live conflict'):
                rolling.reconcile(config, self.call, new, True)
        self.assertEqual(self.writes, [])

    def setUp(self):
        self.config = {'source_uuid': 'source', 'app_uuid': 'native', 'image': 'ghcr.io/org/web'}
        self.app = {'build_pack': 'dockerimage', 'health_check_enabled': True,
                    'custom_labels': base64.b64encode(b'traefik.http.services.web.loadbalancer.healthcheck.path=/ready\ntraefik.http.services.web.loadbalancer.healthcheck.port=8099\ntraefik.http.services.web.loadbalancer.healthcheck.interval=5s\ntraefik.http.services.web.loadbalancer.healthcheck.timeout=3s\ndtc.rolling-web.application=native').decode(),
                    'health_check_command': 'python /opt/coolify-healthcheck.py',
                    'custom_docker_run_options': '--entrypoint "python /opt/rolling-launch.py"',
                    'settings': {}, 'docker_registry_image_name': 'ghcr.io/org/web',
                    'docker_registry_image_tag': '20261023-120000-abcdef0'}
        self.env = [{'key': 'SECRET', 'value': 'private', 'is_preview': False}]
        self.deployments = [{'status': 'finished'}]
        self.writes = []

    def call(self, method, path, data=None):
        if method != 'GET':
            self.writes.append((method, path, data))
            if path == '/api/v1/applications/native':
                self.app.update(data)
            return {}
        if '/deployments/' in path:
            return {'deployments': self.deployments}
        return self.env if path.endswith('/envs') else copy.deepcopy(self.app)

    def state(self, config):
        return 'ghcr.io/org/web:20261023-120000-abcdef0', {'SECRET': 'private'}

    def test_same_release_is_no_write_and_no_deploy(self):
        self.assertEqual(rolling.reconcile(self.config, self.call, self.state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_resource_budget_change_rolls_same_image_once(self):
        config = {**self.config, 'resource_limits': {'limits_cpus': '4', 'limits_memory': '1g', 'limits_cpu_shares': 4096}}
        self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'deployed')
        patch = next(data for method, path, data in self.writes if method == 'PATCH' and path.endswith('/native'))
        self.assertEqual(patch, config['resource_limits'])
        self.writes.clear()
        self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_empty_environment_roundtrip_does_not_redeploy(self):
        self.env.append({'key': 'ROLLING_ORIGINAL_ENTRYPOINT', 'value': None})
        def state(config):
            image, values = self.state(config)
            return image, {**values, 'ROLLING_ORIGINAL_ENTRYPOINT': ''}
        self.assertEqual(rolling.reconcile(self.config, self.call, state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_control_plane_checksum_must_match_before_reconciliation(self):
        config = {'control_plane': {'ssh_host': 'primary', 'job_sha256': 'expected'}}
        with patch.object(rolling.subprocess, 'check_output', return_value='different  job.php\n'):
            with self.assertRaises(ValueError):
                rolling.verify_control_plane(config)
        with patch.object(rolling.subprocess, 'check_output', return_value='expected  job.php\n') as run:
            rolling.verify_control_plane(config)
        command = run.call_args.args[0][-1]
        self.assertIn('/proc/$pid/root/', command)
        self.assertIn('.State.Running', command)
        self.assertNotIn('docker exec', command)

    def test_running_container_query_filters_on_daemon(self):
        command = rolling.running_containers({'label': ['a=b', 'c=d']}, '.Labels')
        self.assertIn('/containers/json', command)
        self.assertIn('filters={"label":["a=b","c=d"]}', command)
        self.assertIn('.[] | .Labels', command)
        self.assertNotIn('docker ps', command)

    def test_helper_binding_requires_exact_versioned_host_file(self):
        hashes = {name: 'a' * 64 for name in rolling.ASSET_TARGETS}
        config = {**self.config, 'asset_hashes': hashes}
        storages = [{'mount_path': target, 'fs_path': rolling.asset_path('native', name, hashes[name]),
                     'is_host_file': True} for name, target in rolling.ASSET_TARGETS.items()]
        call = lambda *args: {'file_storages': storages}
        rolling.verify_asset_bindings(config, call, '/api/v1/applications/native')
        for mutation in ({'fs_path': '/data/coolify/stale.py'}, {'is_host_file': False}):
            with self.subTest(mutation=mutation):
                original = storages[0].copy()
                storages[0].update(mutation)
                with self.assertRaises(ValueError):
                    rolling.verify_asset_bindings(config, call, '/api/v1/applications/native')
                storages[0] = original
        storages.pop()
        with self.assertRaises(ValueError):
            rolling.verify_asset_bindings(config, call, '/api/v1/applications/native')

    def test_host_helper_content_must_match_manifest(self):
        config = {'applications': [{'ssh_host': 'node', 'app_uuid': 'native'}],
                  'assets': {'rolling-readiness.py': 'a' * 64}}
        path = rolling.asset_path('native', 'rolling-readiness.py', 'a' * 64)
        with patch.object(rolling.subprocess, 'check_output', return_value='a' * 64 + '  ' + path + '\n'):
            rolling.verify_host_assets(config)
        with patch.object(rolling.subprocess, 'check_output', return_value='b' * 64 + '  ' + path + '\n'):
            with self.assertRaises(ValueError):
                rolling.verify_host_assets(config)

    def test_stale_helper_binding_refuses_deployment(self):
        config = {**self.config, 'asset_hashes': {name: 'a' * 64 for name in rolling.ASSET_TARGETS}}
        def call(method, path, data=None):
            if path.endswith('/storages'):
                return {'file_storages': [{'mount_path': target, 'fs_path': '/old/file', 'is_host_file': True}
                                         for target in rolling.ASSET_TARGETS.values()]}
            return self.call(method, path, data)
        with self.assertRaises(ValueError):
            rolling.reconcile(config, call, self.state, True)
        self.assertEqual(self.writes, [])

    def test_versioned_helper_bindings_allow_same_release_noop(self):
        config = {**self.config, 'asset_hashes': {name: 'a' * 64 for name in rolling.ASSET_TARGETS}}
        def call(method, path, data=None):
            if path.endswith('/storages'):
                return {'file_storages': [{'mount_path': target, 'fs_path': rolling.asset_path('native', name, 'a' * 64), 'is_host_file': True}
                                         for name, target in rolling.ASSET_TARGETS.items()]}
            return self.call(method, path, data)
        self.assertEqual(rolling.reconcile(config, call, self.state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_host_helper_hash_mismatch_refuses_reconciliation(self):
        config = {'applications': [{'app_uuid': 'native', 'ssh_host': 'node'}],
                  'assets': {name: 'a' * 64 for name in rolling.ASSET_TARGETS}}
        output = '\n'.join('b' * 64 + '  ' + rolling.asset_path('native', name, 'a' * 64)
                           for name in rolling.ASSET_TARGETS)
        with patch.object(rolling.subprocess, 'check_output', return_value=output):
            with self.assertRaises(ValueError):
                rolling.verify_host_assets(config)

    def test_new_release_updates_then_deploys_native_only(self):
        def new(config):
            return 'ghcr.io/org/web:20261023-130000-123abcd', {'SECRET': 'private'}
        self.assertEqual(rolling.reconcile(self.config, self.call, new, True), 'deployed')
        self.assertEqual([w[:2] for w in self.writes], [
            ('PATCH', '/api/v1/applications/native'), ('POST', '/api/v1/deploy?uuid=native')])

    def test_new_release_cannot_copy_development_database_or_send_policy(self):
        self.config['destination_environment'] = [
            'DATABASE_URL', 'DEPLOY_EXPECTED_DATABASE', 'DEPLOY_EXPECTED_ROLE',
            'RELAY_TRANSACTIONAL_DRY_RUN']
        self.env.extend([
            {'key': 'DATABASE_URL', 'value': 'production-database'},
            {'key': 'DEPLOY_EXPECTED_DATABASE', 'value': 'website'},
            {'key': 'DEPLOY_EXPECTED_ROLE', 'value': 'website_app'},
            {'key': 'RELAY_TRANSACTIONAL_DRY_RUN', 'value': '0'},
        ])
        def development(config):
            return 'ghcr.io/org/web:20261023-130000-123abcd', {
                'SECRET': 'private', 'DATABASE_URL': 'development-database',
                'DEPLOY_EXPECTED_DATABASE': 'website_dev', 'DEPLOY_EXPECTED_ROLE': 'website_dev',
                'RELAY_TRANSACTIONAL_DRY_RUN': '1', 'VERSION': 'new-release'}
        self.assertEqual(rolling.reconcile(self.config, self.call, development, True), 'deployed')
        env_write = next(data for method, path, data in self.writes if path.endswith('/envs/bulk'))
        self.assertEqual(env_write['data'], [
            {'key': 'VERSION', 'value': 'new-release', 'is_literal': True,
             'is_runtime': True, 'is_buildtime': False}])
        self.assertEqual(self.writes[-1][1], '/api/v1/deploy?uuid=native')

    def test_missing_destination_secret_blocks_all_promotion_writes(self):
        self.config['destination_environment'] = ['AWS_SECRET_ACCESS_KEY']
        def new(config):
            return 'ghcr.io/org/web:20261023-130000-123abcd', {'AWS_SECRET_ACCESS_KEY': 'source-secret'}
        for record in [None, {'key': 'AWS_SECRET_ACCESS_KEY', 'value': ''},
                       {'key': 'AWS_SECRET_ACCESS_KEY', 'value': 'preview-only', 'is_preview': True},
                       {'key': 'AWS_SECRET_ACCESS_KEY', 'value': 'build-only', 'is_runtime': False}]:
            with self.subTest(record=record):
                self.env = [] if record is None else [record]
                with self.assertRaisesRegex(ValueError, 'Destination environment is incomplete'):
                    rolling.reconcile(self.config, self.call, new, True)
                self.assertEqual(self.writes, [])

    def test_source_tokens_and_relay_identity_never_reach_destination(self):
        self.config['destination_environment'] = ['RELAY_API_KEY', 'RELAY_BASE_URL']
        self.config['destination_environment_optional'] = [
            'AWS_SESSION_TOKEN', 'AWS_SECURITY_TOKEN', 'RELAY_WEBHOOK_SECRET']
        self.env.extend([
            {'key': 'RELAY_API_KEY', 'value': 'production-key', 'is_runtime': True},
            {'key': 'RELAY_BASE_URL', 'value': 'production-relay', 'is_runtime': True}])
        def development(config):
            return 'ghcr.io/org/web:20261023-130000-123abcd', {
                'SECRET': 'private', 'RELAY_API_KEY': 'development-key',
                'RELAY_BASE_URL': 'development-relay', 'AWS_SESSION_TOKEN': 'source-session',
                'AWS_SECURITY_TOKEN': 'source-security', 'RELAY_WEBHOOK_SECRET': 'source-webhook'}
        self.assertEqual(rolling.reconcile(self.config, self.call, development, True), 'deployed')
        self.assertEqual([path for _, path, _ in self.writes], [
            '/api/v1/applications/native', '/api/v1/deploy?uuid=native'])

    def test_git_website_follows_only_the_healthy_source_commit(self):
        config = {**self.config, 'image': 'dtc-website', 'rollout_mode': 'git-commit'}
        self.app.update(build_pack='dockerfile', git_commit_sha='a' * 40)
        state = lambda c: ('dtc-website:' + 'b' * 40, {'SECRET': 'private'})
        self.assertEqual(rolling.reconcile(config, self.call, state, True), 'deployed')
        self.assertEqual(self.writes[0][2], {'git_commit_sha': 'b' * 40})
        self.writes.clear()
        self.assertEqual(rolling.reconcile(config, self.call, state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_git_website_rejects_a_mutable_source_tag(self):
        config = {**self.config, 'image': 'dtc-website', 'rollout_mode': 'git-commit'}
        with self.assertRaises(ValueError):
            rolling.reconcile(config, self.call, lambda c: ('dtc-website:latest', {}), True)
        self.assertEqual(self.writes, [])

    def test_github_run_source_tag_requires_attempt_and_full_commit(self):
        config = {**self.config, 'source_tag_format': 'github-run'}
        pattern = rolling.source_image_tag_pattern(config)
        self.assertRegex('deploy-42835507864-2-' + 'a' * 40, '^' + pattern + '$')
        for tag in ('latest', 'deploy-42835507864-2-abcdef0', 'deploy-main-1-' + 'a' * 40):
            with self.subTest(tag=tag):
                self.assertNotRegex(tag, '^' + pattern + '$')

    def test_timestamped_source_selects_latest_healthy_web(self):
        def container(created, health, image):
            return {'Created': created, 'State': {'Status': 'running', 'Health': {'Status': health}},
                    'Config': {'Image': image, 'Env': ['SECRET=private'],
                               'Entrypoint': ['./entrypoint.sh'], 'Cmd': ['web']}}
        containers = [container('1', 'healthy', 'dtc-website:' + 'a' * 40),
                      container('2', 'starting', 'dtc-website:' + 'b' * 40)]
        config = {'source_uuid': 'source', 'source_container_prefix': 'web-source-', 'ssh_host': 'node'}
        with patch.object(rolling.subprocess, 'check_output', return_value='a' * 12 + '\n' + 'b' * 12), \
                patch.object(rolling.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stderr='', stdout=json.dumps(containers))):
            image, env = rolling.source_state(config)
        self.assertEqual(image, 'dtc-website:' + 'a' * 40)
        self.assertEqual(json.loads(env['ROLLING_ORIGINAL_COMMAND']), ['web'])

    def test_failed_compose_source_retains_public_then_follows_healthy_release(self):
        config = {**self.config, 'image': 'dtc-website', 'rollout_mode': 'git-commit',
                  'source_container_prefix': 'web-source-', 'ssh_host': 'node'}
        self.app.update(build_pack='dockerfile', git_commit_sha='a' * 40)
        self.env.extend([{'key': 'ROLLING_ORIGINAL_ENTRYPOINT', 'value': ''},
                         {'key': 'ROLLING_ORIGINAL_COMMAND', 'value': '["web"]'}])
        container = {'Created': '2', 'State': {'Status': 'running', 'Health': {'Status': 'unhealthy'}},
                     'Config': {'Image': 'dtc-website:' + 'b' * 40,
                                'Env': ['SECRET=private'], 'Cmd': ['web']}}
        with patch.object(rolling.subprocess, 'check_output', return_value='b' * 12), \
                patch.object(rolling.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stderr='', stdout=json.dumps([container]))):
            try:
                rolling.reconcile(config, self.call, rolling.source_state, True)
            except rolling.SourceUnavailable as error:
                self.assertEqual(rolling.failure_reason(error),
                                 'SourceUnavailable; operation=source_state; source=no-healthy-container')
            else:
                self.fail('Unhealthy source was accepted')
        self.assertEqual(self.writes, [])
        container['State']['Health']['Status'] = 'healthy'
        with patch.object(rolling.subprocess, 'check_output', return_value='b' * 12), \
                patch.object(rolling.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stderr='', stdout=json.dumps([container]))):
            self.assertEqual(rolling.reconcile(config, self.call, rolling.source_state, True), 'deployed')
            self.writes.clear()
            self.assertEqual(rolling.reconcile(config, self.call, rolling.source_state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_missing_source_is_identified_without_inspecting_other_containers(self):
        config = {**self.config, 'source_container_prefix': 'web-source-', 'ssh_host': 'node'}
        with patch.object(rolling.subprocess, 'check_output', return_value=''), \
                patch.object(rolling.subprocess, 'run') as inspect:
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, rolling.source_state, True)
        inspect.assert_not_called()
        self.assertEqual(self.writes, [])

    def test_main_reports_failure_operation_without_exception_values(self):
        config = {'applications': [{'name': 'website'}], 'assets': {},
                  'base': 'local', 'token_file': 'private'}
        stderr = io.StringIO()
        with patch.object(rolling.sys, 'argv', ['follower', '--config', 'config']), \
                patch.object(rolling.Path, 'read_text', side_effect=[json.dumps(config), 'token']), \
                patch.object(rolling, 'verify_control_plane'), \
                patch.object(rolling, 'verify_host_assets'), \
                patch.object(rolling, 'active_rollout', return_value=None), \
                patch.object(rolling, 'reconcile', side_effect=ValueError('secret API body')), \
                redirect_stderr(stderr):
            self.assertEqual(rolling.main(), 1)
        self.assertEqual(stderr.getvalue(),
                         'website: failed (ValueError; operation=main); current public container retained.\n')

    def test_unfollowed_applications_are_never_reconciled_or_awaited(self):
        config = {'applications': [{'name': 'cmp', 'app_uuid': 'cmp-uuid'},
                                   {'name': 'website', 'app_uuid': 'web-uuid', 'follow': False}],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        stdout = io.StringIO()
        with patch.object(rolling.sys, 'argv', ['follower', '--config', 'config', '--apply']), \
                patch.object(rolling.Path, 'read_text', side_effect=[json.dumps(config), 'token']), \
                patch.object(rolling, 'verify_control_plane'), \
                patch.object(rolling, 'verify_host_assets'), \
                patch.object(rolling, 'active_rollout', return_value=None), \
                patch.object(rolling, 'reconcile', return_value='in-sync') as reconcile, \
                redirect_stdout(stdout):
            self.assertEqual(rolling.main(), 0)
        self.assertEqual([c.args[0]['name'] for c in reconcile.call_args_list], ['cmp'])
        self.assertNotIn('website', stdout.getvalue())
        polled = []
        busy = {'web-uuid': [{'status': 'in_progress'}], 'cmp-uuid': []}
        def call(method, path, payload=None):
            polled.append(path)
            return busy[path.rsplit('/', 1)[1]]
        self.assertIsNone(rolling.active_rollout(config, call))
        self.assertEqual(polled, ['/api/v1/deployments/applications/cmp-uuid'])

    def test_the_dtc_website_is_released_by_its_own_workflow(self):
        manifest = json.loads((Path(__file__).resolve().parents[1] / 'coolify-rolling-web.json').read_text())
        follow = {app['name']: app.get('follow', True) for app in manifest['applications']}
        self.assertIs(follow['website'], False)
        self.assertIs(follow['website-b'], False)
        self.assertIs(follow['cmp'], False)
        followed = {app['name'] for app in rolling.followed_applications(manifest)}
        self.assertNotIn('cmp', followed)
        self.assertEqual(followed, {name for name in follow if name not in {'cmp', 'website', 'website-b'}})

    def test_cmp_restarting_source_blocks_writes_until_healthy(self):
        config = {**self.config, 'ssh_host': 'node'}
        container = {'State': {'Status': 'restarting', 'Health': {'Status': 'unhealthy'}},
                     'Config': {'Image': 'ghcr.io/org/web:20261110-190327-71b75d6',
                                'Env': ['SECRET=private']}}
        with patch.object(rolling.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stderr='', stdout=json.dumps([container]))):
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, rolling.source_state, True)
        self.assertEqual(self.writes, [])
        container['State'] = {'Status': 'running', 'Health': {'Status': 'healthy'}}
        with patch.object(rolling.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stderr='', stdout=json.dumps([container]))):
            self.assertEqual(rolling.reconcile(config, self.call, rolling.source_state, True), 'deployed')
        self.assertEqual(self.writes[-1][1], '/api/v1/deploy?uuid=native')

    def test_main_isolates_unavailable_cmp_but_keeps_failure_and_rollout_guards(self):
        config = {'applications': [{'name': name} for name in ('cmp', 'website', 'later')],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        cases = [(rolling.SourceUnavailable('private source unavailable'), 'in-sync', 3),
                 (rolling.SourceUnavailable('private source unavailable'), 'deployed', 2),
                 (rolling.SourceUnavailable('private source unavailable'), 'busy', 2),
                 (ValueError('secret API body'), 'in-sync', 1)]
        for error, website_result, count in cases:
            with self.subTest(error=type(error).__name__, website_result=website_result):
                stdout, stderr = io.StringIO(), io.StringIO()
                with patch.object(rolling.sys, 'argv', ['follower', '--config', 'config', '--apply']), \
                        patch.object(rolling.Path, 'read_text', side_effect=[json.dumps(config), 'token']), \
                        patch.object(rolling, 'verify_control_plane'), \
                        patch.object(rolling, 'verify_host_assets'), \
                        patch.object(rolling, 'active_rollout', return_value=None), \
                        patch.object(rolling, 'reconcile', side_effect=[error, website_result, 'in-sync']) as reconcile, \
                        redirect_stdout(stdout), redirect_stderr(stderr):
                    self.assertEqual(rolling.main(), 1)
                self.assertEqual(reconcile.call_count, count)
                self.assertIn('cmp: failed (' + type(error).__name__, stderr.getvalue())
                self.assertNotIn(str(error), stderr.getvalue())
                if count > 1:
                    self.assertIn('website: ' + website_result, stdout.getvalue())
                else:
                    self.assertEqual(stdout.getvalue(), '')

    def test_0259_source_failure_retains_apps_then_resumes_validated_release(self):
        config = {'applications': [{**self.config, 'name': name}
                                   for name in ('aishl', 'relay', 'cmp', 'website')],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        original_reconcile = rolling.reconcile
        unavailable = True
        image = self.state(self.config)[0]

        def state(app):
            if unavailable and app['name'] == 'aishl':
                raise rolling.SourceUnavailable('private diagnostic value', reason='no-healthy-container')
            return image, {'SECRET': 'private'}

        def reconcile(app, api, apply):
            return original_reconcile(app, api, state, apply)

        def run():
            stdout, stderr = io.StringIO(), io.StringIO()
            with patch.object(rolling.sys, 'argv', ['follower', '--config', 'config', '--apply']), \
                    patch.object(rolling.Path, 'read_text', side_effect=[json.dumps(config), 'token']), \
                    patch.object(rolling, 'verify_control_plane'), \
                    patch.object(rolling, 'verify_host_assets'), \
                    patch.object(rolling, 'API', return_value=self.call), \
                    patch.object(rolling, 'reconcile', side_effect=reconcile), \
                    redirect_stdout(stdout), redirect_stderr(stderr):
                result = rolling.main()
            return result, stdout.getvalue(), stderr.getvalue()

        result, stdout, stderr = run()
        self.assertEqual(result, 1)
        self.assertEqual(stdout, 'relay: in-sync\ncmp: in-sync\nwebsite: in-sync\n')
        self.assertIn('aishl: failed (SourceUnavailable;', stderr)
        self.assertIn('source=no-healthy-container', stderr)
        self.assertNotIn('private diagnostic value', stderr)
        self.assertEqual(self.writes, [])

        unavailable = False
        image = 'ghcr.io/org/web:20261111-015939-abcdef0'
        self.assertEqual(run(), (0, 'aishl: deployed\n', ''))
        self.assertEqual(sum(method == 'POST' for method, _, _ in self.writes), 1)
        self.writes.clear()
        self.assertEqual(run(), (0, 'aishl: in-sync\nrelay: in-sync\ncmp: in-sync\nwebsite: in-sync\n', ''))
        self.assertEqual(self.writes, [])

    def run_with_state(self, config, state_path, reconcile, now):
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(rolling.sys, 'argv', ['follower', '--config', 'config', '--apply',
                                                '--state', str(state_path)]), \
                patch.object(rolling.Path, 'read_text', side_effect=[json.dumps(config), 'token']), \
                patch.object(rolling, 'verify_control_plane'), \
                patch.object(rolling, 'verify_host_assets'), \
                patch.object(rolling, 'API', return_value=self.call), \
                patch.object(rolling, 'reconcile', side_effect=reconcile), \
                patch.object(rolling.time, 'time', return_value=now), \
                redirect_stdout(stdout), redirect_stderr(stderr):
            result = rolling.main()
        return result, stdout.getvalue(), stderr.getvalue()

    def test_20261114_source_replacement_waits_then_alerts_only_if_it_persists(self):
        # 2026-11-14 08:13Z: AISL's own deploy force-recreated its private
        # source web; one follower poll saw no healthy container and paged
        # "production release follower failed" although the release then
        # promoted two minutes later. A replacement in progress must wait.
        config = {'applications': [{**self.config, 'name': name} for name in ('aishl', 'relay')],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        original_reconcile = rolling.reconcile
        unavailable = True
        image = self.state(self.config)[0]

        def state(app):
            if unavailable and app['name'] == 'aishl':
                raise rolling.SourceUnavailable('private diagnostic value', reason='no-healthy-container')
            return image, {'SECRET': 'private'}

        def reconcile(app, api, apply):
            return original_reconcile(app, api, state, apply)

        grace = rolling.SOURCE_UNAVAILABLE_GRACE_SECONDS
        with tempfile.TemporaryDirectory() as directory, patch.object(rolling, 'notify_source') as notify:
            path = Path(directory) / 'source.json'
            result, stdout, stderr = self.run_with_state(config, path, reconcile, 1000.0)
            self.assertEqual(result, 0)
            self.assertEqual(stderr, '')
            self.assertIn('aishl: waiting (SourceUnavailable; operation=reconcile; '
                          'source=no-healthy-container; source replacement in progress); '
                          'current public container retained.', stdout)
            self.assertIn('relay: in-sync', stdout)
            self.assertNotIn('private diagnostic value', stdout)
            self.assertEqual(json.loads(path.read_text()), {'aishl': {'since': 1000.0, 'seen': 1000.0}})
            # Still inside the window (polled each minute): first-seen is kept.
            for minute in range(1, grace // 60):
                result, stdout, _ = self.run_with_state(config, path, reconcile, 1000.0 + 60 * minute)
                self.assertEqual(result, 0)
            self.assertEqual(json.loads(path.read_text())['aishl']['since'], 1000.0)
            # The first persistent observation alerts; repeated polls and
            # gaps in observations leave that same outage open.
            result, stdout, stderr = self.run_with_state(config, path, reconcile, 1000.0 + grace)
            self.assertEqual(result, 0)
            self.assertEqual(stderr, '')
            self.assertIn('aishl: unavailable (SourceUnavailable;', stdout)
            self.assertIn('relay: in-sync', stdout)
            notify.assert_called_once_with('source-unavailable', 'aishl', 'no-healthy-container')
            for now in (1000.0 + grace + 60, 3000.0):
                result, stdout, stderr = self.run_with_state(config, path, reconcile, now)
                self.assertEqual((result, stderr), (0, ''))
                self.assertIn('already alerted', stdout)
            self.assertEqual(notify.call_count, 1)
            # Another failure still fails the unit and leaves the outage open.
            result, _, stderr = self.run_with_state(config, path, [ValueError('private')], 3060.0)
            self.assertEqual(result, 1)
            self.assertIn('aishl: failed (ValueError;', stderr)
            self.assertTrue(json.loads(path.read_text())['aishl']['alerted'])
            self.assertEqual(self.writes, [])
            # Recovery promotes the new release and clears the tracked outage.
            unavailable = False
            image = 'ghcr.io/org/web:20261114-081533-abcdef0'
            result, stdout, stderr = self.run_with_state(config, path, reconcile, 3120.0)
            self.assertEqual((result, stdout, stderr),
                             (0, 'aishl: source recovered; notice sent.\naishl: deployed\n', ''))
            self.assertEqual(notify.call_count, 2)
            notify.assert_called_with('source-recovered', 'aishl')
            self.assertEqual(json.loads(path.read_text()), {})
            # A later replacement gets a fresh window.
            unavailable = True
            result, stdout, _ = self.run_with_state(config, path, reconcile, 5000.0)
            self.assertEqual(result, 0)
            self.assertIn('aishl: waiting (', stdout)

    def test_cmp_source_alert_retries_failed_delivery_and_rearms_after_recovery(self):
        config = {'applications': [{**self.config, 'name': 'cmp'}],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        unavailable = rolling.SourceUnavailable('private', reason='no-running-container')
        grace = rolling.SOURCE_UNAVAILABLE_GRACE_SECONDS
        with tempfile.TemporaryDirectory() as directory, patch.object(rolling, 'notify_source') as notify:
            path = Path(directory) / 'source.json'
            path.write_text(json.dumps({'cmp': {'since': 1000, 'seen': 1000 + grace - 60}}))
            notify.side_effect = subprocess.CalledProcessError(1, 'mailer')
            result, _, stderr = self.run_with_state(config, path, [unavailable], 1000 + grace)
            self.assertEqual(result, 1)
            self.assertIn('cmp: source alert failed', stderr)
            self.assertNotIn('alerted', json.loads(path.read_text())['cmp'])
            notify.side_effect = None
            self.assertEqual(self.run_with_state(config, path, [unavailable], 1060 + grace)[0], 0)
            notify.side_effect = subprocess.CalledProcessError(1, 'mailer')
            self.assertEqual(self.run_with_state(config, path, ['in-sync'], 1120 + grace)[0], 1)
            self.assertTrue(json.loads(path.read_text())['cmp']['alerted'])
            notify.side_effect = None
            self.assertEqual(self.run_with_state(config, path, ['in-sync'], 1180 + grace)[0], 0)
            self.assertEqual(self.run_with_state(config, path, ['in-sync'], 1240 + grace)[0], 0)
            self.assertEqual(notify.call_count, 4)
            self.assertEqual(json.loads(path.read_text()), {})
            path.write_text(json.dumps({'cmp': {'since': 2000, 'seen': 2000 + grace - 60}}))
            self.assertEqual(self.run_with_state(config, path, [unavailable], 2000 + grace)[0], 0)
            self.assertEqual(notify.call_count, 5)
            notify.assert_called_with('source-unavailable', 'cmp', 'no-running-container')

    def test_cmp_maintenance_guard_checks_every_resource_and_requires_private_health(self):
        names = ('cmp-staging', 'cmp-dev', 'cmp-production-rolling-web')
        paths = ('services/avcfd5kwb7cj9r1tx4ygjs6v', 'services/qjnpmney8j8ehfuqcmzpjtzt',
                 'applications/9gqubsq4lxubaxm27v1mtq9u')
        for phase in ('stop', 'after-restore'):
            for stopped in (None, *names):
                with self.subTest(phase=phase, stopped=stopped), redirect_stdout(io.StringIO()):
                    resources = {f'/api/v1/{path}': {'name': name, 'status': (
                        'exited' if name == stopped else 'running:healthy')}
                        for name, path in zip(names, paths)}

                    def get(method, path):
                        self.assertEqual(method, 'GET')
                        return resources.pop(path)

                    allowed = stopped is None or (phase == 'stop' and stopped == names[-1])
                    self.assertEqual(rolling.check_cmp_maintenance(get, phase), int(not allowed))
                    self.assertFalse(resources)

    def test_source_grace_state_is_robust_and_other_failures_still_alert(self):
        config = {'applications': [{'name': 'aishl', 'app_uuid': 'native'}, {'name': 'relay', 'app_uuid': 'native'}],
                  'assets': {}, 'base': 'local', 'token_file': 'private'}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'source.json'
            for corrupt in ('not json', '[1, 2]', '{"aishl": "soon", "relay": true}'):
                with self.subTest(corrupt=corrupt):
                    path.write_text(corrupt)
                    unavailable = rolling.SourceUnavailable('private', reason='no-running-container')
                    result, stdout, _ = self.run_with_state(config, path, [unavailable, 'in-sync'], 50.0)
                    self.assertEqual(result, 0)
                    self.assertIn('aishl: waiting (', stdout)
                    self.assertEqual(json.loads(path.read_text()), {'aishl': {'since': 50.0, 'seen': 50.0}})
            # A first-seen time in the future (clock moved back) restarts the window.
            path.write_text(json.dumps({'aishl': {'since': 10_000.0, 'seen': 10_000.0}}))
            unavailable = rolling.SourceUnavailable('private', reason='no-running-container')
            result, _, _ = self.run_with_state(config, path, [unavailable, 'in-sync'], 50.0)
            self.assertEqual((result, json.loads(path.read_text())), (0, {'aishl': {'since': 50.0, 'seen': 50.0}}))
            # A stale outage (not observed for longer than the episode gap, e.g.
            # the loop stopped early on another app) must not alert immediately.
            gap = rolling.SOURCE_UNAVAILABLE_EPISODE_GAP_SECONDS
            path.write_text(json.dumps({'aishl': {'since': 0.0, 'seen': 10.0}}))
            now = 10.0 + gap + 1 + rolling.SOURCE_UNAVAILABLE_GRACE_SECONDS
            result, stdout, _ = self.run_with_state(config, path, [unavailable, 'in-sync'], now)
            self.assertEqual(result, 0)
            self.assertIn('aishl: waiting (', stdout)
            self.assertEqual(json.loads(path.read_text()), {'aishl': {'since': now, 'seen': now}})
            # Non-source failures are never deferred, and stop later apps.
            result, stdout, stderr = self.run_with_state(config, path, [ValueError('secret API body'), 'in-sync'], 60.0)
            self.assertEqual(result, 1)
            self.assertEqual(stdout, '')
            self.assertIn('aishl: failed (ValueError;', stderr)
            self.assertNotIn('secret API body', stderr)
            self.assertEqual(json.loads(path.read_text()), {})

    def test_source_removed_during_force_recreate_is_unavailable_not_an_error(self):
        config = {**self.config, 'ssh_host': 'node'}
        # Exact output of `sudo docker inspect web-<missing>` on contabo-b, 2026-11-14.
        for stderr in ('error: no such object: web-source\n', 'Error: No such object: web-source\n'):
            absent = SimpleNamespace(returncode=1, stdout='[]\n', stderr=stderr)
            with patch.object(rolling.subprocess, 'run', return_value=absent):
                with self.assertRaises(rolling.SourceUnavailable) as raised:
                    rolling.source_state(config)
            self.assertEqual(raised.exception.reason, 'no-running-container')
        broken = SimpleNamespace(returncode=255, stdout='', stderr='ssh: connect to host node: private detail')
        with patch.object(rolling.subprocess, 'run', return_value=broken):
            with self.assertRaises(rolling.subprocess.CalledProcessError) as raised:
                rolling.source_state(config)
        self.assertNotIn('private detail', str(raised.exception))
        stopped = SimpleNamespace(returncode=0, stderr='', stdout=json.dumps([
            {'State': {'Status': 'exited', 'Health': {'Status': 'healthy'}}}]))
        with patch.object(rolling.subprocess, 'run', return_value=stopped):
            with self.assertRaises(rolling.SourceUnavailable) as raised:
                rolling.source_state(config)
        self.assertEqual(raised.exception.reason, 'no-running-container')
        self.assertEqual(self.writes, [])

    def test_source_reason_rejects_arbitrary_diagnostic_values(self):
        error = rolling.SourceUnavailable('secret body', reason='secret reason')
        self.assertEqual(rolling.failure_reason(error), 'SourceUnavailable; operation=unknown')
        self.assertEqual(rolling.failure_reason(rolling.SourceUnavailable('private', reason='no-running-container')),
                         'SourceUnavailable; operation=unknown; source=no-running-container')

    def test_failed_release_is_retried_instead_of_false_convergence(self):
        self.deployments = [{'status': 'failed'}]
        self.assertEqual(rolling.reconcile(self.config, self.call, self.state, True), 'deployed')
        self.assertEqual(self.writes[-1][1], '/api/v1/deploy?uuid=native')

    def test_stopped_opted_in_app_redeploys_the_same_release_without_patching(self):
        config = {**self.config, 'recover_stopped': True, 'guard_routing_overlap': True}
        with patch.object(rolling, 'public_backend_exists', return_value=False), \
                patch.object(rolling, 'verify_routing_overlap') as overlap:
            self.assertEqual(rolling.reconcile(config, self.call, self.state), 'planned')
            self.assertEqual(self.writes, [])
            self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'deployed')
            overlap.assert_not_called()
        self.assertEqual(self.writes, [('POST', '/api/v1/deploy?uuid=native', None)])

    def test_stopped_cmp_recovers_pinned_release_without_source(self):
        config = {**self.config, 'recover_stopped': True,
                  'stopped_recovery_image_tag': self.app['docker_registry_image_tag']}
        tag = config['stopped_recovery_image_tag']
        self.env += [
            {'key': key, 'value': value, 'is_preview': False, 'is_runtime': True}
            for key, value in {'VERSION': tag, 'CMP_RUN_MIGRATIONS': '0',
                               'CMP_EMBEDDED_SCORING_WORKER': '0'}.items()
        ]
        unavailable = rolling.SourceUnavailable('source absent', reason='no-running-container')
        with patch.object(rolling, 'public_backend_exists', return_value=False) as backend:
            def source(config):
                raise unavailable

            self.assertEqual(rolling.reconcile(config, self.call, source), 'pinned-recovery-planned')
            self.assertEqual(self.writes, [])
            self.assertEqual(rolling.reconcile(config, self.call, source, True), 'pinned-recovery-deployed')
            self.assertEqual(self.writes, [('POST', '/api/v1/deploy?uuid=native', None)])
            self.writes.clear()

            recovery_only = {**config, 'follow': False}
            self.assertEqual(rolling.followed_applications({'applications': [recovery_only]}),
                             [recovery_only])
            with patch.object(rolling, 'source_state') as promotion_source:
                self.assertEqual(rolling.reconcile(recovery_only, self.call, promotion_source, True),
                                 'pinned-recovery-deployed')
                promotion_source.assert_not_called()
            self.assertEqual(self.writes, [('POST', '/api/v1/deploy?uuid=native', None)])
            self.writes.clear()

            for reason in ('no-healthy-container', None):
                unavailable.reason = reason
                with self.assertRaises(rolling.SourceUnavailable):
                    rolling.reconcile(config, self.call, source, True)
            unavailable.reason = 'no-running-container'
            backend.return_value = True
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, source, True)
            backend.return_value = False

            self.deployments = [{'status': 'in_progress'}]
            self.assertEqual(rolling.reconcile(config, self.call, source, True), 'busy')
            self.deployments = [{'status': 'failed'}]
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, source, True)
            self.deployments = [{'status': 'finished'}]
            self.env[-1]['value'] = '1'
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, source, True)
            self.env[-1]['value'] = '0'
            self.app['docker_registry_image_tag'] = '20261110-120000-abcdef0'
            with self.assertRaises(rolling.SourceUnavailable):
                rolling.reconcile(config, self.call, source, True)
            self.assertEqual(self.writes, [])

    def test_stopped_app_without_opt_in_is_left_stopped(self):
        with patch.object(rolling, 'public_backend_exists') as backend:
            self.assertEqual(rolling.reconcile(self.config, self.call, self.state, True), 'in-sync')
            backend.assert_not_called()
        self.assertEqual(self.writes, [])

    def test_running_container_overrides_stale_coolify_status(self):
        self.app['status'] = 'exited:unhealthy'
        config = {**self.config, 'recover_stopped': True}
        with patch.object(rolling, 'public_backend_exists', return_value=True):
            self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'in-sync')
        self.assertEqual(self.writes, [])

    def test_failed_backend_inspection_never_requests_recovery(self):
        config = {**self.config, 'recover_stopped': True, 'ssh_host': 'node'}
        error = subprocess.CalledProcessError(255, 'ssh')
        with patch.object(rolling.subprocess, 'check_output', side_effect=error):
            with self.assertRaises(subprocess.CalledProcessError):
                rolling.reconcile(config, self.call, self.state, True)
        self.assertEqual(self.writes, [])

    def test_busy_application_is_not_redeployed(self):
        self.deployments = [{'status': 'in_progress'}]
        config = {**self.config, 'recover_stopped': True}
        with patch.object(rolling, 'public_backend_exists') as backend:
            self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'busy')
            backend.assert_not_called()
        self.assertEqual(self.writes, [])

    def test_any_active_configured_rollout_blocks_a_new_follower_deploy(self):
        config = {'applications': [{'name': 'aishl', 'app_uuid': 'one'},
                                  {'name': 'relay', 'app_uuid': 'two'}]}
        def call(method, path, data=None):
            return {'deployments': [{'status': 'finished'}] if path.endswith('/one')
                    else [{'status': 'in_progress'}]}
        self.assertEqual(rolling.active_rollout(config, call), 'relay')

    def test_unsafe_settings_refuse_writes(self):
        for key, value in [('ports_mappings', '8000:8000'), ('health_check_enabled', False),
                           ('custom_docker_run_options', '--ip=10.0.0.2')]:
            with self.subTest(key=key):
                app = {**self.app, key: value}
                with self.assertRaises(ValueError):
                    rolling.rolling_guard(app)

    def test_mutable_or_foreign_source_refused(self):
        for image in ['ghcr.io/org/web:latest', 'ghcr.io/other/web:20261023-120000-abcdef0']:
            with self.assertRaises(ValueError):
                rolling.reconcile(self.config, self.call, lambda c: (image, {}), True)
        self.assertEqual(self.writes, [])

    def test_missing_traefik_healthgate_refuses_deploy(self):
        self.app['custom_labels'] = ''
        with self.assertRaises(ValueError):
            rolling.reconcile(self.config, self.call, self.state, True)
        self.assertEqual(self.writes, [])

    def test_unhealthy_source_cannot_modify_public_application(self):
        def unhealthy(config):
            raise ValueError('source unhealthy')
        with self.assertRaises(ValueError):
            rolling.reconcile(self.config, self.call, unhealthy, True)
        self.assertEqual(self.writes, [])

    def test_env_rotation_is_literal_and_does_not_delete_secrets(self):
        def changed(config):
            return self.state(config)[0], {'SECRET': 'new$literal'}
        self.assertEqual(rolling.reconcile(self.config, self.call, changed, True), 'deployed')
        self.assertEqual(self.writes[0][1], '/api/v1/applications/native/envs/bulk')
        self.assertTrue(self.writes[0][2]['data'][0]['is_literal'])
        self.assertFalse(any(w[0] == 'DELETE' for w in self.writes))

    def test_environment_rotation_preserves_build_secret_flag(self):
        self.env[0]['is_buildtime'] = True
        state = lambda c: (self.state(c)[0], {'SECRET': 'rotated'})
        rolling.reconcile(self.config, self.call, state, True)
        self.assertTrue(self.writes[0][2]['data'][0]['is_buildtime'])

    def test_proxy_labels_keep_origin_guard_priority_and_healthgate(self):
        labels = rolling.labels_for_web([
            'traefik.http.routers.http-source.rule=Host(`example.test`)',
            'traefik.http.routers.http-source.middlewares=gzip',
            'traefik.http.services.http-source.loadbalancer.server.port=8000',
            'coolify.managed=true'], 'source', 'native', '/ready', health_port=8099)
        self.assertIn('http-native.priority=100', labels)
        self.assertIn('http-native.loadbalancer.healthcheck.path=/ready', labels)
        self.assertIn('http-native.loadbalancer.healthcheck.hostname=localhost', labels)
        self.assertIn('http-native.loadbalancer.healthcheck.interval=5s', labels)
        self.assertIn('http-native.loadbalancer.healthcheck.timeout=3s', labels)
        self.assertIn('http-native.loadbalancer.serverstransport=rolling-web@file', labels)
        self.assertIn('http-native.middlewares=gzip,rolling-retry', labels)
        self.assertNotIn('coolify.managed', labels)

    def test_duplicate_router_services_collapse_and_retry_is_deduplicated(self):
        labels = rolling.labels_for_web([
            'traefik.http.routers.http-source.rule=Host(`example.test`)',
            'traefik.http.routers.http-source.middlewares=gzip,rolling-retry,rolling-retry@docker,rolling-retry',
            'traefik.http.routers.http-source.service=http-source',
            'traefik.http.routers.https-source.rule=Host(`www.example.test`)',
            'traefik.http.routers.https-source.service=https-source',
            'traefik.http.services.http-source.loadbalancer.server.port=8000',
            'traefik.http.services.https-source.loadbalancer.server.port=8000',
        ], 'source', 'native', '/ready', health_port=8099, collapse_services=True)
        self.assertIn('http-native.service=http-native', labels)
        self.assertIn('https-native.service=http-native', labels)
        self.assertEqual(labels.count('.loadbalancer.server.port=8000'), 1)
        router_middlewares = next(line.split('=', 1)[1] for line in labels.splitlines()
                                  if line.startswith('traefik.http.routers.http-native.middlewares='))
        self.assertEqual(router_middlewares.split(',').count('rolling-retry'), 1)

    def test_proxy_labels_add_only_requested_protection_and_preserve_priority(self):
        labels = rolling.labels_for_web([
            'traefik.http.routers.http-source.rule=Host(`example.test`)',
            'traefik.http.routers.http-source.priority=110',
            'traefik.http.routers.http-source.middlewares=gzip',
            'traefik.http.services.http-source.loadbalancer.server.port=8000',
        ], 'source', 'native', '/ready', health_port=8099,
           extra_middlewares=['aishl-rate-limit@file', 'aishl-in-flight@file'])
        self.assertIn('http-native.priority=110', labels)
        self.assertIn('http-native.middlewares=gzip,rolling-retry,aishl-rate-limit@file,aishl-in-flight@file', labels)

    def test_reconcile_updates_proxy_gate_labels_and_direct_docker_liveness(self):
        labels = '\n'.join([
            'traefik.http.routers.http-native.rule=Host(`example.test`)',
            'traefik.http.routers.http-native.middlewares=gzip,rolling-retry,rolling-retry,rolling-retry',
            'traefik.http.services.http-native.loadbalancer.server.port=8000',
            'dtc.rolling-web.application=native',
        ])
        self.app['custom_labels'] = base64.b64encode(labels.encode()).decode()
        self.app['health_check_command'] = 'python /opt/coolify-healthcheck.py http://127.0.0.1:8099/ready'
        config = {**self.config, 'manage_labels': True,
                  'health_check_command': 'python /opt/coolify-healthcheck.py',
                  'proxy_middlewares': ['aishl-rate-limit@file', 'aishl-in-flight@file']}
        self.assertEqual(rolling.reconcile(config, self.call, self.state, True), 'deployed')
        patch = next(data for method, path, data in self.writes if method == 'PATCH' and path == '/api/v1/applications/native')
        decoded = base64.b64decode(patch['custom_labels']).decode()
        router_middlewares = next(line.split('=', 1)[1] for line in decoded.splitlines()
                                  if line.startswith('traefik.http.routers.http-native.middlewares='))
        self.assertEqual(router_middlewares.split(',').count('rolling-retry'), 1)
        self.assertIn('healthcheck.interval=5s', decoded)
        self.assertIn('healthcheck.timeout=3s', decoded)
        self.assertIn('aishl-rate-limit@file', decoded)
        self.assertEqual(patch['health_check_command'], 'python /opt/coolify-healthcheck.py')
        self.assertEqual(self.writes[-1][1], '/api/v1/deploy?uuid=native')

    def test_draining_readiness_port_is_distinct_from_application_port(self):
        labels = rolling.labels_for_web([
            'traefik.http.routers.web-source.rule=Host(`example.test`)',
            'traefik.http.services.web-source.loadbalancer.server.port=8000'],
            'source', 'nativev3', '/ready', health_port=8099,
            application_uuid='native', priority=110)
        self.assertIn('web-nativev3.loadbalancer.server.port=8000', labels)
        self.assertIn('web-nativev3.loadbalancer.healthcheck.port=8099', labels)
        self.assertIn('web-nativev3.priority=110', labels)
        self.assertIn('dtc.rolling-web.application=native', labels)

    def test_github_green_source_state_skips_failed_gates_and_picks_newest_green(self):
        sha_bad = 'c' * 40
        sha_good = 'b' * 40
        digest_good = 'sha256:' + '2' * 64
        ver_good = f'20261207-160000-{sha_good[:7]}'
        runs = {
            'workflow_runs': [
                {'id': 2002, 'head_sha': sha_bad, 'conclusion': 'failure'},
                {'id': 2001, 'head_sha': sha_good, 'conclusion': 'failure'},
            ]
        }

        def fake_gh(args):
            path = args[1]
            if '/actions/workflows/' in path:
                return json.dumps(runs)
            if path.endswith('/runs/2002/jobs?per_page=100'):
                return json.dumps({'jobs': [
                    {'id': 1, 'name': 'Build & Deploy Dev (<=1m)', 'conclusion': 'success'},
                    {'id': 2, 'name': rolling.REQUIRED_CORE_GATE_JOB_NAMES[0], 'conclusion': 'failure'},
                ]})
            if path.endswith('/runs/2001/jobs?per_page=100'):
                return json.dumps({'jobs': [
                    {'id': 3, 'name': 'Build & Deploy Dev (<=1m)', 'conclusion': 'failure'},
                    *[
                        {'id': 10 + i, 'name': name, 'conclusion': 'success'}
                        for i, name in enumerate(rolling.REQUIRED_CORE_GATE_JOB_NAMES)
                    ],
                ]})
            if path.endswith('/jobs/3/logs'):
                return f'Built & pushed ghcr.io/datatalksclub/website:{ver_good} ({digest_good})'
            raise AssertionError(f'Unexpected gh args: {args}')

        cfg = {
            'source_kind': 'github-green-main',
            'github_repository': 'DataTalksClub/website',
            'image': 'ghcr.io/datatalksclub/website',
            'environment': {'ROLLING_ORIGINAL_COMMAND': '["web-migrate"]'},
        }
        image, env = rolling.github_green_source_state(cfg, gh_runner=fake_gh)
        self.assertEqual(image, f'ghcr.io/datatalksclub/website:{ver_good}')
        self.assertEqual(env['VERSION'], ver_good)
        self.assertEqual(env['SOURCE_SHA'], sha_good)
        self.assertEqual(env['IMAGE_DIGEST'], digest_good)
        self.assertEqual(env['ROLLING_ORIGINAL_COMMAND'], '["web-migrate"]')

    def test_github_green_source_state_uses_etag_and_run_cache(self):
        import subprocess
        import tempfile
        sha = 'd' * 40
        digest = 'sha256:' + '3' * 64
        ver = f'20261207-210000-{sha[:7]}'
        runs = json.dumps({'workflow_runs': [
            {'id': 3002, 'head_sha': 'e' * 40, 'conclusion': 'failure'},
            {'id': 3001, 'head_sha': sha, 'conclusion': 'failure'},
        ]})
        calls = []
        state = {'changed': False}

        def fake_gh(args):
            calls.append(args)
            if args[:2] == ['api', '-i']:
                if '-H' in args:
                    if state['changed']:
                        return 'HTTP/2.0 200 OK\nEtag: W/"two"\n\n' + runs
                    raise subprocess.CalledProcessError(1, 'gh', output='HTTP/2.0 304 Not Modified\nEtag: W/"one"\n\n')
                return 'HTTP/2.0 200 OK\r\nEtag: W/"one"\r\n\r\n' + runs
            path = args[1]
            if path.endswith('/runs/3002/jobs?per_page=100'):
                return json.dumps({'jobs': [
                    {'id': 1, 'name': rolling.REQUIRED_CORE_GATE_JOB_NAMES[0], 'conclusion': 'failure'}]})
            if path.endswith('/runs/3001/jobs?per_page=100'):
                return json.dumps({'jobs': [
                    {'id': 5, 'name': 'deploy', 'conclusion': 'failure'},
                    *[{'id': 20 + i, 'name': n, 'conclusion': 'success'}
                      for i, n in enumerate(rolling.REQUIRED_CORE_GATE_JOB_NAMES)]]})
            if path.endswith('/jobs/5/logs'):
                return f'IMAGE_TAG: {ver}\nIMAGE_DIGEST: {digest}\n'
            raise AssertionError(f'Unexpected gh args: {args}')

        cfg = {'source_kind': 'github-green-main', 'github_repository': 'DataTalksClub/website',
               'image': 'ghcr.io/datatalksclub/website', 'environment': {'X': '1'}}
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / 'cache.json'
            first = rolling.github_green_source_state(cfg, gh_runner=fake_gh, cache_path=cache)
            self.assertEqual(first[0], f'ghcr.io/datatalksclub/website:{ver}')
            self.assertEqual(len(calls), 4)
            # Unchanged list: one conditional request, nothing else.
            calls.clear()
            second = rolling.github_green_source_state(cfg, gh_runner=fake_gh, cache_path=cache)
            self.assertEqual(second, first)
            self.assertEqual(len(calls), 1)
            self.assertIn('If-None-Match: W/"one"', calls[0])
            # Changed list with the same runs: resolutions come from the cache.
            calls.clear()
            state['changed'] = True
            third = rolling.github_green_source_state(cfg, gh_runner=fake_gh, cache_path=cache)
            self.assertEqual(third, first)
            self.assertEqual(len(calls), 1)
            self.assertEqual(third[1]['X'], '1')
            self.assertNotIn('ghp_', cache.read_text())


if __name__ == '__main__':
    unittest.main()
