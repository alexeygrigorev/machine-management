#!/usr/bin/env python3
"""Follow promoted Compose web releases with native Coolify rolling applications.

No secret values or API bodies are logged. See coolify-rolling-web.md.
"""
import argparse
import base64
import json
import math
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time
import urllib.request

# Private release deployments force-recreate their source web container, which
# is briefly absent or unhealthy while it migrates and boots. Within this window
# the follower waits (public web retained); a source that stays unavailable
# longer sends one alert and stays open until observed recovery.
SOURCE_UNAVAILABLE_GRACE_SECONDS = 900
# A gap in observations restarts the grace period for unalerted outages.
SOURCE_UNAVAILABLE_EPISODE_GAP_SECONDS = 300

CMP_RESOURCES = (
    ('cmp-staging', 'services/avcfd5kwb7cj9r1tx4ygjs6v'),
    ('cmp-dev', 'services/qjnpmney8j8ehfuqcmzpjtzt'),
    ('cmp-production-rolling-web', 'applications/9gqubsq4lxubaxm27v1mtq9u'),
)

ASSET_TARGETS = {'rolling-healthcheck.py': '/opt/coolify-healthcheck.py',
                 'rolling-readiness.py': '/opt/rolling-readiness.py',
                 'rolling-launch.py': '/opt/rolling-launch.py'}


class SourceUnavailable(ValueError):
    """The private release has no healthy web container to promote."""

    def __init__(self, message, *, reason=None):
        super().__init__(message)
        # Only fixed codes may reach logs; never expose container/API text.
        self.reason = reason if reason in ('no-running-container', 'no-healthy-container') else None


def failure_reason(error):
    """Identify the failing operation without exposing exception text or values."""
    frames = []
    traceback = error.__traceback__
    while traceback:
        if traceback.tb_frame.f_code.co_filename == __file__:
            frames.append(traceback.tb_frame.f_code.co_name)
        traceback = traceback.tb_next
    operation = frames[-1] if frames else 'unknown'
    result = type(error).__name__ + '; operation=' + operation
    if isinstance(error, SourceUnavailable) and error.reason:
        result += '; source=' + error.reason
    return result


def asset_path(uuid, filename, digest):
    if not re.fullmatch('[a-z0-9]+', uuid) or filename not in ASSET_TARGETS or not re.fullmatch('[a-f0-9]{64}', digest):
        raise ValueError('Invalid versioned helper reference')
    return f'/data/coolify/rolling-assets/{uuid}/{digest}/{filename}'


def verify_asset_bindings(config, call, app_path):
    storages = call('GET', app_path + '/storages')['file_storages']
    for filename, target in ASSET_TARGETS.items():
        storage = next((s for s in storages if s['mount_path'] == target), {})
        expected = asset_path(config['app_uuid'], filename, config['asset_hashes'][filename])
        if storage.get('fs_path') != expected or not storage.get('is_host_file'):
            raise ValueError('Helper binding is stale; keep current public release')


def collapse_duplicate_services(labels):
    """Point equivalent routers at one backend service and remove duplicates."""
    properties = {}
    for key, value in labels.items():
        match = re.fullmatch(r'traefik\.http\.services\.([^.]+)\.(.+)', key)
        if match:
            properties.setdefault(match.group(1), {})[match.group(2)] = value
    if len(properties) < 2:
        return
    fingerprints = list(properties.values())
    if any(fingerprint != fingerprints[0] for fingerprint in fingerprints[1:]):
        return

    names = set(properties)
    canonical = sorted(names)[0]
    for key in list(labels):
        match = re.fullmatch(r'traefik\.http\.routers\.([^.]+)\.service', key)
        if not match:
            continue
        router = match.group(1)
        reference = labels[key]
        name, separator, provider = reference.partition('@')
        if name in names:
            labels[key] = canonical + (separator + provider if separator else '')
        elif not separator and router in names:
            labels[key] = canonical

    for key in list(labels):
        match = re.fullmatch(r'traefik\.http\.services\.([^.]+)\..+', key)
        if match and match.group(1) in names - {canonical}:
            del labels[key]


def labels_for_web(source_labels, source_uuid, app_uuid, path, health_port=None,
                   application_uuid=None, priority=None, extra_middlewares=(),
                   preserve_non_traefik=False, collapse_services=False):
    """Set resilient proxy labels and collapse identical per-domain backends."""
    labels = {}
    for line in source_labels:
        key, _, value = line.partition('=')
        if key.startswith('traefik.'):
            labels[key.replace(source_uuid, app_uuid)] = value.replace(source_uuid, app_uuid)
        elif preserve_non_traefik and key:
            labels[key] = value
    labels['traefik.docker.network'] = 'coolify'
    if application_uuid:
        labels['dtc.rolling-web.application'] = application_uuid
    labels['traefik.http.middlewares.rolling-retry.retry.attempts'] = '3'
    labels['traefik.http.middlewares.rolling-retry.retry.initialinterval'] = '100ms'

    if collapse_services:
        collapse_duplicate_services(labels)
    for key in list(labels):
        if key.startswith('traefik.http.routers.') and key.endswith('.rule'):
            prefix = key.removesuffix('.rule')
            if priority is not None or prefix + '.priority' not in labels:
                labels[prefix + '.priority'] = str(priority if priority is not None else 100)
            middlewares = []
            seen = set()
            for item in labels.get(prefix + '.middlewares', '').split(','):
                item = item.strip()
                if not item:
                    continue
                identity = 'rolling-retry' if item.split('@', 1)[0] == 'rolling-retry' else item
                if identity not in seen:
                    seen.add(identity)
                    middlewares.append(item)
            serving_router = not any('redirect-to-https' in item for item in middlewares)
            additions = ['rolling-retry', *extra_middlewares] if serving_router else []
            for middleware in additions:
                identity = 'rolling-retry' if middleware.split('@', 1)[0] == 'rolling-retry' else middleware
                if identity not in seen:
                    seen.add(identity)
                    middlewares.append(middleware)
            if middlewares:
                labels[prefix + '.middlewares'] = ','.join(middlewares)
        if key.endswith('.loadbalancer.server.port'):
            prefix = key.removesuffix('.server.port')
            labels[prefix + '.healthcheck.path'] = path
            if health_port:
                labels[prefix + '.healthcheck.port'] = str(health_port)
            labels[prefix + '.healthcheck.hostname'] = 'localhost'
            labels[prefix + '.healthcheck.interval'] = '5s'
            labels[prefix + '.healthcheck.timeout'] = '3s'
            labels[prefix + '.serverstransport'] = 'rolling-web@file'
    return '\n'.join(k + '=' + str(v) for k, v in sorted(labels.items()))


def rolling_guard(app, allowed_build_packs=('dockerimage',)):
    settings = app.get('settings') or {}
    labels = base64.b64decode(app.get('custom_labels') or '').decode()
    if (app.get('build_pack') not in allowed_build_packs or app.get('ports_mappings')
            or settings.get('is_consistent_container_name_enabled')
            or settings.get('custom_internal_name')
            or re.search(r'--(?:ip6?|name|publish)(?:[=\s]|$)|(?:^|\s)-p(?:\s|$)', app.get('custom_docker_run_options') or '')
            or not app.get('health_check_enabled')
            or '.loadbalancer.healthcheck.path=/ready' not in labels
            or '.loadbalancer.healthcheck.port=8099' not in labels
            or '.loadbalancer.healthcheck.interval=5s' not in labels
            or '.loadbalancer.healthcheck.timeout=3s' not in labels
            or 'dtc.rolling-web.application=' not in labels
            or '/opt/coolify-healthcheck.py' not in (app.get('health_check_command') or '')
            or '8099/ready' in (app.get('health_check_command') or '')
            or '/opt/rolling-launch.py' not in (app.get('custom_docker_run_options') or '')):
        raise ValueError('Native application is not eligible for health-gated rolling updates')


REQUIRED_CORE_GATE_JOB_NAMES = (
    'Core Static & Contract Checks',
    'Core Backend & Integration (shard 1/2)',
    'Core Backend & Integration (shard 2/2)',
    'Core PostgreSQL 16 Gate',
    'Core Playwright User Journeys',
)
_BUILT_PUSHED_RE = re.compile(
    r'Built & pushed [^\s:]+:(\d{8}-\d{6}-[a-f0-9]{7}) \((sha256:[a-f0-9]{64})\)'
)
_IMAGE_TAG_LINE_RE = re.compile(r'\bIMAGE_TAG:\s*(\d{8}-\d{6}-[a-f0-9]{7})\b')
_IMAGE_DIGEST_LINE_RE = re.compile(r'\bIMAGE_DIGEST:\s*(sha256:[a-f0-9]{64})\b')


def _gh_cli(args):
    return subprocess.check_output(['gh', *args], text=True, stderr=subprocess.DEVNULL, timeout=30)


_HTTP_STATUS_RE = re.compile(r'^HTTP/[0-9.]+ (\d{3})')
GITHUB_CACHE_MAX_RUNS = 60


def _split_http_response(text):
    """Split `gh api -i` output into (status, headers, body)."""
    head, sep, body = text.replace('\r\n', '\n').partition('\n\n')
    lines = head.split('\n')
    m = _HTTP_STATUS_RE.match(lines[0] if lines else '')
    status = int(m.group(1)) if m else 0
    headers = {}
    for line in lines[1:]:
        key, _, value = line.partition(':')
        headers[key.strip().lower()] = value.strip()
    return status, headers, body if sep else ''


def _load_github_cache(path):
    if path is None:
        return {}
    try:
        data = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _save_github_cache(path, data):
    if path is None:
        return
    path = Path(path)
    resolved = data.get('resolved') or {}
    if len(resolved) > GITHUB_CACHE_MAX_RUNS:
        keep = sorted(resolved, key=lambda k: int(k) if k.isdigit() else 0)[-GITHUB_CACHE_MAX_RUNS:]
        data['resolved'] = {k: resolved[k] for k in keep}
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name + '.')
        with os.fdopen(fd, 'w') as handle:
            json.dump(data, handle)
        os.replace(temporary, path)
    except OSError:
        pass


def _github_runs_conditional(gh_runner, path, cache):
    """Fetch the runs list with If-None-Match; a 304 is free of rate limit.

    Returns (raw_json, unchanged).
    """
    etag = cache.get('etag')
    body = cache.get('runs_raw')
    if not etag or not body:
        out = gh_runner(['api', '-i', path])
        status, headers, raw = _split_http_response(out)
        if status != 200:
            raise subprocess.CalledProcessError(1, 'gh api')
        cache['etag'] = headers.get('etag') or ''
        cache['runs_raw'] = raw
        return raw, False
    try:
        out = gh_runner(['api', '-i', '-H', 'If-None-Match: ' + etag, path])
    except subprocess.CalledProcessError as error:
        status, _, _ = _split_http_response(error.output or '')
        if status == 304:
            return body, True
        raise
    status, headers, raw = _split_http_response(out)
    if status == 304:
        return body, True
    if status != 200:
        raise subprocess.CalledProcessError(1, 'gh api')
    cache['etag'] = headers.get('etag') or ''
    cache['runs_raw'] = raw
    return raw, False


def github_green_source_state(config, gh_runner=_gh_cli, cache_path=None):
    """Return the newest green main image & env without following unverified staging.

    With cache_path, the runs list is a conditional request and each completed
    run's resolution (immutable once completed) is cached, so an unchanged
    main costs no counted GitHub API calls (b5b1d794: the periodic poll and
    artifact/log downloads exhausted the shared 5000/h budget).
    """
    repo = config['github_repository']
    workflow = config.get('github_workflow', 'deploy-coolify.yml')
    if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo) or not re.fullmatch(r'[A-Za-z0-9_.-]+', workflow):
        raise ValueError('Invalid GitHub repository or workflow identifier')
    runs_path = f'repos/{repo}/actions/workflows/{workflow}/runs?branch=main&status=completed&per_page=10'
    cache = _load_github_cache(cache_path)
    if cache.get('runs_path') != runs_path:
        cache = {'runs_path': runs_path}
    if cache_path is None:
        raw = gh_runner(['api', runs_path])
        unchanged = False
    else:
        raw, unchanged = _github_runs_conditional(gh_runner, runs_path, cache)
    cached_result = cache.get('result')
    if unchanged and isinstance(cached_result, list) and len(cached_result) == 2:
        env = dict(cached_result[1])
        env.update(config.get('environment', {}))
        return cached_result[0], env
    resolved = cache.setdefault('resolved', {})
    try:
        result = _github_green_from_runs(config, repo, json.loads(raw or '{}').get('workflow_runs') or [],
                                         gh_runner, resolved)
    except SourceUnavailable:
        cache.pop('result', None)
        _save_github_cache(cache_path, cache)
        raise
    image, env = result
    cache['result'] = [image, {k: env[k] for k in ('VERSION', 'SOURCE_SHA', 'IMAGE_DIGEST')}]
    _save_github_cache(cache_path, cache)
    return result


def _github_green_from_runs(config, repo, runs, gh_runner, resolved):
    for run in runs:
        conclusion = str(run.get('conclusion') or '')
        if conclusion not in ('success', 'failure'):
            continue
        run_id = str(run.get('id') or '')
        head_sha = str(run.get('head_sha') or '')
        if not run_id or not re.fullmatch(r'[a-f0-9]{40}', head_sha):
            continue
        hit = resolved.get(run_id)
        if hit == 'reject':
            continue
        if isinstance(hit, list) and len(hit) == 2:
            version, digest = hit
            env = {'VERSION': version, 'SOURCE_SHA': head_sha, 'IMAGE_DIGEST': digest}
            env.update(config.get('environment', {}))
            return f"{config['image']}:{version}", env
        version = ''
        digest = ''
        if conclusion == 'success':
            with tempfile.TemporaryDirectory() as tmp:
                try:
                    gh_runner(['run', 'download', run_id, '--repo', repo, '-n', 'certified-release', '-D', tmp])
                    record = json.loads((Path(tmp) / 'certified-release.json').read_text())
                    if record.get('source_sha') == head_sha and str(record.get('dev_run_id')) == run_id:
                        version = str(record.get('version') or '')
                        digest = str(record.get('image_digest') or '')
                except (subprocess.CalledProcessError, OSError, ValueError):
                    pass
        if not version or not digest:
            try:
                jobs_raw = gh_runner(['api', f'repos/{repo}/actions/runs/{run_id}/jobs?per_page=100'])
            except subprocess.CalledProcessError:
                continue
            jobs = json.loads(jobs_raw or '{}').get('jobs') or []
            by_name = {str(j.get('name') or ''): j for j in jobs}
            if conclusion == 'failure' and not all(
                (j := by_name.get(name)) is not None and j.get('conclusion') == 'success'
                for name in REQUIRED_CORE_GATE_JOB_NAMES
            ):
                resolved[run_id] = 'reject'
                continue
            for job_name in ('Build & Deploy Dev (<=1m)', 'deploy', 'build-and-push'):
                job = by_name.get(job_name)
                if not job or not job.get('id'):
                    continue
                try:
                    log_text = gh_runner(['api', f"repos/{repo}/actions/jobs/{job['id']}/logs"])
                except subprocess.CalledProcessError:
                    continue
                m = _BUILT_PUSHED_RE.search(log_text)
                if m:
                    version, digest = m.group(1), m.group(2)
                else:
                    tm = _IMAGE_TAG_LINE_RE.search(log_text)
                    dm = _IMAGE_DIGEST_LINE_RE.search(log_text)
                    if tm and dm:
                        version, digest = tm.group(1), dm.group(1)
                if version and digest:
                    break
        if (
            version
            and digest
            and version.endswith('-' + head_sha[:7])
            and re.fullmatch(r'sha256:[a-f0-9]{64}', digest)
        ):
            resolved[run_id] = [version, digest]
            env = {'VERSION': version, 'SOURCE_SHA': head_sha, 'IMAGE_DIGEST': digest}
            env.update(config.get('environment', {}))
            return f"{config['image']}:{version}", env
    raise SourceUnavailable('No green main release available', reason='no-healthy-container')


def running_containers(filters, field='.Id'):
    """Query the local Docker API on the SSH host, returning only selected fields."""
    query = shlex.quote('filters=' + json.dumps(filters, separators=(',', ':')))
    return ('response=$(sudo curl -fsS --max-time 15 --unix-socket /var/run/docker.sock '
            'http://localhost/containers/json -G --data-urlencode ' + query +
            ') && printf %s "$response" | jq -cr ' + shlex.quote('.[] | ' + field))


def source_state(config):
    if config.get('source_kind') == 'github-green-main':
        cache_path = config.get('github_cache_file')
        if cache_path is None:
            name = str(config.get('name', ''))
            cache_path = (Path.home() / f'.local/state/coolify-rolling-web-github-{name}.json'
                          if re.fullmatch(r'[A-Za-z0-9_.-]+', name) else None)
        return github_green_source_state(config, cache_path=cache_path)
    uuid = config['source_uuid']
    if not re.fullmatch('[a-z0-9]+', uuid):
        raise ValueError('Invalid source identifier')
    ssh = ['ssh', '-F', config.get('ssh_config', '/home/alexey/.ssh/config'),
        '-i', config.get('ssh_identity', '/home/alexey/.ssh/id_contabo'),
        '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', config['ssh_host']]
    if config.get('source_container_prefix'):
        prefix = config['source_container_prefix']
        if not re.fullmatch(r'[a-zA-Z0-9_.-]+', prefix):
            raise ValueError('Invalid source container prefix')
        ids = subprocess.check_output(ssh + [running_containers({'name': [prefix]})], text=True, timeout=30).split()
        if not ids:
            raise SourceUnavailable('No running source web container', reason='no-running-container')
        if not all(re.fullmatch('[a-f0-9]{12,64}', item) for item in ids):
            raise ValueError('Invalid source container ID')
        cmd = 'sudo docker inspect ' + ' '.join(ids)
    else:
        cmd = 'sudo docker inspect ' + shlex.quote('web-' + uuid)
    result = subprocess.run(ssh + [cmd],
        check=False, capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        # Compose force-recreate removes web-<uuid> before creating it again.
        # docker inspect then prints [] and "no such object"; treat that like
        # an unhealthy source. Any other SSH/docker error stays a failure.
        if result.stdout.strip() == '[]' and 'no such object' in result.stderr.lower():
            raise SourceUnavailable('No running source web container', reason='no-running-container')
        raise subprocess.CalledProcessError(result.returncode, 'docker inspect')
    running = [c for c in json.loads(result.stdout) if c['State']['Status'] == 'running']
    if not running:
        raise SourceUnavailable('No running source web container', reason='no-running-container')
    healthy = [c for c in running if c['State'].get('Health', {}).get('Status') == 'healthy']
    if not healthy:
        raise SourceUnavailable('Source web is not healthy; keeping public application',
                                reason='no-healthy-container')
    container = max(healthy, key=lambda c: c.get('Created', ''))
    env = dict(item.split('=', 1) for item in container['Config']['Env'])
    # Deployment metadata belongs to the new application, not the source stack.
    env = {k: v for k, v in env.items() if not k.startswith(('COOLIFY_', 'SERVICE_'))}
    env['ROLLING_ORIGINAL_ENTRYPOINT'] = shlex.join(container['Config'].get('Entrypoint') or [])
    env['ROLLING_ORIGINAL_COMMAND'] = json.dumps(container['Config'].get('Cmd') or [])
    env.update(config.get('environment', {}))
    return container['Config']['Image'], env


def source_image_tag_pattern(config):
    """Return the configured immutable source tag format."""
    if config.get('rollout_mode') == 'git-commit':
        return r'[a-f0-9]{40}'
    formats = {
        'dated': r'\d{8}-\d{6}-[a-f0-9]{7,40}',
        # AISHL deploy-dev.yml tags every image with the immutable workflow
        # run, attempt and full Git commit SHA.
        'github-run': r'deploy-\d+-\d+-[a-f0-9]{40}',
    }
    tag_format = config.get('source_tag_format', 'dated')
    if tag_format not in formats:
        raise ValueError('Unknown immutable source tag format')
    return formats[tag_format]


def public_backend_exists(config):
    uuid = config['app_uuid']
    if not re.fullmatch('[a-z0-9]+', uuid):
        raise ValueError('Invalid application identifier')
    output = subprocess.check_output(
        ['ssh', '-o', 'BatchMode=yes', config['ssh_host'],
         running_containers({'label': ['coolify.applicationUuid=' + uuid, 'coolify.pullRequestId=0']})],
        text=True, stderr=subprocess.DEVNULL, timeout=30)
    return bool(output.strip())


def verify_routing_overlap(config, desired_labels):
    """Traefik rejects duplicate named definitions when properties differ."""
    uuid = config['app_uuid']
    if not re.fullmatch('[a-z0-9]+', uuid):
        raise ValueError('Invalid application identifier')
    output = subprocess.check_output(['ssh', '-o', 'BatchMode=yes', config['ssh_host'],
        running_containers({'label': ['dtc.rolling-web.application=' + uuid]}, '.Labels')],
        text=True, stderr=subprocess.DEVNULL, timeout=30)

    def definitions(labels):
        result = {}
        for key, value in labels.items():
            if re.match(r'traefik\.http\.(services|routers|middlewares)\.', key):
                entity, property = '.'.join(key.split('.')[:4]), '.'.join(key.split('.')[4:])
                result.setdefault(entity, {})[property] = str(value)
        return result

    desired = definitions(dict(line.split('=', 1) for line in desired_labels.splitlines() if '=' in line))
    live_rows = [json.loads(line) for line in output.splitlines() if line.strip()]
    if not live_rows:
        raise ValueError('Cannot verify live routing overlap; retain current release')
    for labels in live_rows:
        live = definitions(labels)
        if any(live[name] != desired[name] for name in live.keys() & desired.keys()):
            raise ValueError('Routing configuration conflicts with live replica; separate namespace migration required')


def recover_pinned_release(config, call, apply):
    """Restart a known public release when its private source has disappeared."""
    tag = config.get('stopped_recovery_image_tag', '')
    if not config.get('recover_stopped') or not re.fullmatch(source_image_tag_pattern(config), tag):
        return None

    uuid = config['app_uuid']
    app_path = '/api/v1/applications/' + uuid
    if public_backend_exists(config):
        return None
    queues = call('GET', '/api/v1/deployments/applications/' + uuid)
    deployments = queues.get('deployments', []) if isinstance(queues, dict) else queues
    if any(d.get('status') in ('queued', 'in_progress') for d in deployments):
        return 'busy'
    if not deployments or deployments[0].get('status') != 'finished':
        return None

    app = call('GET', app_path)
    if (app.get('docker_registry_image_name') != config['image']
            or app.get('docker_registry_image_tag') != tag):
        return None
    rolling_guard(app)
    if config.get('asset_hashes'):
        verify_asset_bindings(config, call, app_path)
    env = {e['key']: e.get('value') for e in call('GET', app_path + '/envs')
           if not e.get('is_preview') and e.get('is_runtime', True)}
    if (env.get('VERSION'), env.get('CMP_RUN_MIGRATIONS'),
            env.get('CMP_EMBEDDED_SCORING_WORKER')) != (tag, '0', '0'):
        return None
    if not apply:
        return 'pinned-recovery-planned'
    call('POST', '/api/v1/deploy?uuid=' + uuid)
    return 'pinned-recovery-deployed'


def reconcile(config, call, state=source_state, apply=False):
    if config.get('follow') is False:
        return recover_pinned_release(config, call, apply) or 'pinned-recovery-idle'
    try:
        image, env = state(config)
    except SourceUnavailable as error:
        if error.reason == 'no-running-container':
            recovery = recover_pinned_release(config, call, apply)
            if recovery:
                return recovery
        raise
    git_mode = config.get('rollout_mode') == 'git-commit'
    tag_pattern = source_image_tag_pattern(config)
    if not re.fullmatch(re.escape(config['image']) + ':' + tag_pattern, image):
        raise ValueError('Source image is outside the promoted immutable repository')
    app_path = '/api/v1/applications/' + config['app_uuid']
    app = call('GET', app_path)
    allowed_build_packs = ('dockerfile',) if git_mode else ('dockerimage',)

    desired_labels = app.get('custom_labels') or ''
    desired_health_check = app.get('health_check_command')
    if config.get('manage_labels'):
        current_label_lines = base64.b64decode(desired_labels).decode().splitlines()
        label_text = labels_for_web(
            current_label_lines, config['app_uuid'], config['app_uuid'], '/ready',
            health_port=8099, application_uuid=config['app_uuid'],
            extra_middlewares=config.get('proxy_middlewares', ()),
            preserve_non_traefik=True,
            collapse_services=config.get('collapse_services', False))
        desired_labels = base64.b64encode(label_text.encode()).decode()
        desired_health_check = config.get('health_check_command', desired_health_check)
    guarded_app = {**app, 'custom_labels': desired_labels,
                   'health_check_command': desired_health_check}
    rolling_guard(guarded_app, allowed_build_packs)
    if config.get('asset_hashes'):
        verify_asset_bindings(config, call, app_path)
    queues = call('GET', '/api/v1/deployments/applications/' + config['app_uuid'])
    deployments = queues.get('deployments', []) if isinstance(queues, dict) else queues
    if any(d.get('status') in ('queued', 'in_progress') for d in deployments):
        return 'busy'
    # Coolify serializes an empty literal as null on readback. Normalize that
    # roundtrip so images without an entrypoint do not redeploy every minute.
    env_records = call('GET', app_path + '/envs')
    current_env = {e['key']: e.get('value') or '' for e in env_records
                   if not e.get('is_preview')}
    # A development release can supply code without supplying production's
    # database, credentials or send policy. These values belong to the native
    # destination's normal secrets/configuration path, never the source stack.
    env = dict(env)
    runtime_env = {e['key']: e.get('value') or '' for e in env_records
                   if not e.get('is_preview') and e.get('is_runtime', True)}
    for key in config.get('destination_environment', []):
        if not runtime_env.get(key):
            raise ValueError('Destination environment is incomplete; keep current public release')
        env.pop(key, None)
    for key in config.get('destination_environment_optional', []):
        env.pop(key, None)
    build_flags = {e['key']: bool(e.get('is_buildtime')) for e in env_records if not e.get('is_preview')}
    changed_env = {k: v for k, v in env.items() if current_env.get(k) != v}
    changed_labels = desired_labels != (app.get('custom_labels') or '')
    changed_health_check = desired_health_check != app.get('health_check_command')
    changed_limits = {key: value for key, value in config.get('resource_limits', {}).items()
                      if app.get(key) != value}
    tag = image.rsplit(':', 1)[1]
    changed_image = app.get('git_commit_sha') != tag if git_mode else (
        app.get('docker_registry_image_tag') != tag or app.get('docker_registry_image_name') != config['image'])
    # Reconcile failed or interrupted deployments too, even when desired metadata
    # already has the target tag. Never let a failed rollout look converged.
    last = deployments[0] if deployments else {}
    needs_retry = last.get('status') in ('failed', 'cancelled', 'cancelled-by-user')
    # A Stop removes the backend without changing the last deployment record.
    stopped = config.get('recover_stopped') is True and not public_backend_exists(config)
    if not any((changed_env, changed_image, changed_labels, changed_health_check,
                changed_limits, needs_retry, stopped)):
        return 'in-sync'
    if config.get('guard_routing_overlap') and not stopped:
        verify_routing_overlap(config, base64.b64decode(desired_labels).decode())
    if not apply:
        return 'planned'
    if changed_env:
        call('PATCH', app_path + '/envs/bulk', {'data': [
            {'key': k, 'value': v, 'is_literal': True, 'is_runtime': True, 'is_buildtime': build_flags.get(k, False)}
            for k, v in sorted(changed_env.items())]})
    app_patch = dict(changed_limits)
    if changed_image:
        app_patch.update({'git_commit_sha': tag} if git_mode else {
            'docker_registry_image_name': config['image'], 'docker_registry_image_tag': tag})
    if changed_labels:
        app_patch['custom_labels'] = desired_labels
    if changed_health_check:
        app_patch['health_check_command'] = desired_health_check
    if app_patch:
        call('PATCH', app_path, app_patch)
    rolling_guard(call('GET', app_path), allowed_build_packs)
    call('POST', '/api/v1/deploy?uuid=' + config['app_uuid'])
    return 'deployed'


def followed_applications(config):
    """Applications this follower releases.

    ``"follow": false`` keeps an application in the manifest (the drain and
    web-asset installers still read it) while another owner releases it: the
    DTC website promotes from its own workflow every 30 minutes, migrating
    replica first (DataTalksClub/website intake 0f5c8c4d). An explicit pinned
    recovery tag keeps only stopped-backend recovery active.
    """
    return [app for app in config['applications']
            if app.get('follow') is not False or app.get('stopped_recovery_image_tag')]


def active_rollout(config, call):
    """Return the first active follower application before starting another."""
    for app in followed_applications(config):
        response = call('GET', '/api/v1/deployments/applications/' + app['app_uuid'])
        deployments = response.get('deployments', []) if isinstance(response, dict) else response
        if any(d.get('status') in ('queued', 'in_progress') for d in deployments):
            return app['name']
    return None


class API:
    def __init__(self, base, token):
        self.base = base.rstrip('/')
        self.token = token

    def __call__(self, method, path, payload=None):
        req = urllib.request.Request(self.base + path, method=method,
            data=None if payload is None else json.dumps(payload).encode(),
            headers={'Authorization': 'Bearer ' + self.token,
                     'Accept': 'application/json', 'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=40) as response:
            data = response.read()
            return json.loads(data) if data else {}


def verify_control_plane(config):
    expected = config['control_plane']
    output = subprocess.check_output(['ssh', '-F', '/home/alexey/.ssh/config',
        '-i', '/home/alexey/.ssh/id_contabo', '-o', 'BatchMode=yes', expected['ssh_host'],
        """pid=$(sudo curl -fsS --max-time 15 --unix-socket /var/run/docker.sock http://localhost/containers/coolify/json |
            jq -er 'select(.State.Running and .State.Pid > 1) | .State.Pid') &&
            sudo sha256sum -- "/proc/$pid/root/var/www/html/app/Jobs/ApplicationDeploymentJob.php" """],
        text=True, stderr=subprocess.DEVNULL, timeout=30)
    if output.split()[0] != expected['job_sha256']:
        raise ValueError('Control-plane drain hook is missing or changed; keep current public release')


def verify_host_assets(config):
    hosts = {}
    for app in config['applications']:
        for filename, digest in config['assets'].items():
            path = asset_path(app['app_uuid'], filename, digest)
            hosts.setdefault(app['ssh_host'], {})[path] = digest
    for host, expected in hosts.items():
        output = subprocess.check_output(['ssh', '-F', '/home/alexey/.ssh/config',
            '-i', '/home/alexey/.ssh/id_contabo', '-o', 'BatchMode=yes', host,
            'sudo sha256sum -- ' + shlex.join(sorted(expected))], text=True,
            stderr=subprocess.DEVNULL, timeout=30)
        actual = {line.split(maxsplit=1)[1].strip(): line.split()[0] for line in output.splitlines()}
        if actual != expected:
            raise ValueError('Host helper content does not match manifest; keep current public release')


def load_unavailable_since(path):
    """Load outage timestamps and preserve acknowledged notifications across polls."""
    if path is None:
        return {}
    try:
        with open(path) as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}

    def number(value):
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)

    entries = {}
    for name, entry in data.items():
        if not isinstance(entry, dict) or not number(entry.get('since')) or not number(entry.get('seen')):
            continue
        entries[name] = {'since': float(entry['since']), 'seen': float(entry['seen'])}
        if entry.get('alerted') is True:
            entries[name]['alerted'] = True
    return entries


def save_unavailable_since(path, since):
    if path is None:
        return
    path = Path(path)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name + '.')
    try:
        with os.fdopen(fd, 'w') as handle:
            json.dump(since, handle, sort_keys=True)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def notify_source(event, name, reason=None):
    command = ['bash', str(Path(__file__).with_name('rolling-follower-failure.sh')), event, name]
    if reason:
        command.append(reason)
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)


def check_cmp_maintenance(api, phase):
    """Check all CMP resources through Coolify before a maintenance handoff."""
    ready = True
    for name, path in CMP_RESOURCES:
        resource = api('GET', '/api/v1/' + path)
        if resource.get('name') != name:
            raise ValueError('CMP resource identity does not match the runbook')
        healthy = resource.get('status') == 'running:healthy'
        print(f'{name}: ' + ('running:healthy' if healthy else 'not running:healthy'), flush=True)
        public = path.startswith('applications/')
        if not healthy and (not public or phase == 'after-restore'):
            ready = False
    return 0 if ready else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True, type=Path)
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--state', type=Path,
                        help='Track first-unavailable times so a source replacement in progress is not a failure.')
    parser.add_argument('--check-cmp-maintenance', choices=('stop', 'after-restore'),
                        help='Read Coolify status for the three CMP resources and exit.')
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    if args.check_cmp_maintenance:
        if args.apply or args.state is not None:
            parser.error('--check-cmp-maintenance cannot be combined with --apply or --state')
        api = API(config['base'], Path(config['token_file']).read_text().strip())
        return check_cmp_maintenance(api, args.check_cmp_maintenance)
    verify_control_plane(config)
    verify_host_assets(config)
    api = API(config['base'], Path(config['token_file']).read_text().strip())
    active = active_rollout(config, api)
    if active:
        print(active + ': busy (another configured rollout is active)', flush=True)
        return 0
    failed = False
    tracked = load_unavailable_since(args.state)
    unavailable_since = dict(tracked)
    now = time.time()
    try:
        for app in followed_applications(config):
            name = app['name']
            entry = unavailable_since.get(name)
            try:
                app = {**app, 'asset_hashes': config['assets']}
                result = reconcile(app, api, apply=args.apply)
                if result in ('pinned-recovery-planned', 'pinned-recovery-deployed'):
                    print(name + ': ' + result + ' (private release source unavailable).', flush=True)
                    break
                if entry and entry.get('alerted'):
                    if args.apply:
                        notify_source('source-recovered', name)
                        unavailable_since.pop(name)
                        save_unavailable_since(args.state, unavailable_since)
                        tracked = dict(unavailable_since)
                        print(name + ': source recovered; notice sent.', flush=True)
                else:
                    unavailable_since.pop(name, None)
                print(name + ': ' + result, flush=True)
                # Promote or mutate one public app per cron run. On the next run,
                # a queued/in-progress deployment stops the remaining apps too.
                if result in ('deployed', 'busy'):
                    break
            except SourceUnavailable as error:
                # Raised before any promotion writes. A broken private release
                # must not starve later independent applications.
                alerted = bool(entry and entry.get('alerted'))
                if not alerted and (entry is None or entry['since'] > now or entry['seen'] > now
                                    or now - entry['seen'] > SOURCE_UNAVAILABLE_EPISODE_GAP_SECONDS):
                    entry = {'since': now}
                since = entry['since']
                updated = {**(entry or {}), 'since': since, 'seen': now}
                unavailable_since[name] = updated
                diagnostic = failure_reason(error)
                if alerted:
                    print(name + ': unavailable (' + diagnostic + '; already alerted); current public container retained.', flush=True)
                    continue
                if args.state is not None and 0 <= now - since < SOURCE_UNAVAILABLE_GRACE_SECONDS:
                    print(name + ': waiting (' + diagnostic + '; source replacement in progress); current public container retained.', flush=True)
                    continue
                if args.state is not None and args.apply:
                    try:
                        notify_source('source-unavailable', name, error.reason)
                    except (OSError, subprocess.SubprocessError) as notification_error:
                        failed = True
                        print(name + ': source alert failed (' + failure_reason(notification_error) + ').', file=sys.stderr, flush=True)
                        continue
                    updated['alerted'] = True
                    save_unavailable_since(args.state, unavailable_since)
                    tracked = dict(unavailable_since)
                    print(name + ': unavailable (' + diagnostic + '; alert sent); current public container retained.', flush=True)
                    continue
                failed = True
                print(name + ': failed (' + diagnostic + '); current public container retained.', file=sys.stderr, flush=True)
            except Exception as error:
                if not (entry and entry.get('alerted')):
                    unavailable_since.pop(name, None)
                failed = True
                print(name + ': failed (' + failure_reason(error) + '); current public container retained.', file=sys.stderr, flush=True)
                # Other failures may follow a partial write, so stop on those.
                break
    finally:
        if unavailable_since != tracked:
            save_unavailable_since(args.state, unavailable_since)
    return int(failed)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as error:
        print('Rolling follower failed (' + type(error).__name__ + ').', file=sys.stderr)
        sys.exit(1)
