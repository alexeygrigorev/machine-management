#!/usr/bin/env python3
"""Patch the tested Coolify 4.4.7 job; refuse any unreviewed source version.

Usage: patch-coolify-drain.py ORIGINAL OUTPUT. Mount OUTPUT over the original
job in the control-plane container; see coolify-rolling-web.md.
"""
import hashlib
from pathlib import Path
import sys

EXPECTED = 'd1b0549a351722f133556460534411fe436953e5eed7ea2fef0cc178004ab2e1'
PREVIOUS = '5f0ec6723e21408c760c6d307e5d5afc56cd34e131010dc204c25eb3eca030a0'
ANCHOR = '''    private function graceful_shutdown_container(string $containerName, bool $skipRemove = false)
    {
        try {
'''
HOOK = '''            // DTC web drain: the replacement is healthy before old traffic is withdrawn.
            if ($this->newVersionIsHealthy
                && $containerName !== $this->container_name
                && str_contains((string) $this->application->custom_docker_run_options, '/opt/rolling-launch.py')) {
                $this->application_deployment_queue->addLogEntry('Draining old web backend before termination.');
                $this->execute_remote_command([
                    'python3 /usr/local/sbin/coolify-web-drain.py '.escapeshellarg($containerName),
                    'hidden' => true,
                ]);
            }
'''


def drain_patch(original):
    digest = hashlib.sha256(original).hexdigest()
    if digest == PREVIOUS:
        old_hook = HOOK.replace("custom_docker_run_options, '/opt/rolling-launch.py'", "health_check_command, '8099/ready'")
        text = original.decode()
        if text.count(old_hook) != 1:
            raise ValueError('Previous drain hook is not unique')
        return text.replace(old_hook, HOOK).encode()
    if digest != EXPECTED:
        raise ValueError('Untested Coolify source; re-review the drain hook before upgrading')
    text = original.decode()
    if text.count(ANCHOR) != 1:
        raise ValueError('Drain insertion point is not unique')
    return text.replace(ANCHOR, ANCHOR + HOOK).encode()


DRAIN_ONLY = 'ab3a3e67ba3aa565a1521f6f484715629e37c4d473fc04c377dda3e28b11ce43'
METHOD = """    private function dtcWebsiteProbe(): bool
    {
        if ($this->pull_request_id !== 0 || ! in_array($this->application->uuid, ['nax9srpks6z7w1jgpebiuwuo', 'd18vjytnnuq6xyzi71ulnnhk'], true)) {
            return false;
        }
        if ($this->application->isHealthcheckDisabled() || $this->application->custom_healthcheck_found
            || $this->application->build_pack !== 'dockerimage'
            || $this->application->health_check_type !== 'cmd'
            || $this->application->health_check_command !== 'python /opt/coolify-healthcheck.py'
            || ! str_contains((string) $this->application->custom_docker_run_options, '/opt/rolling-launch.py')) {
            throw new DeploymentException('Unexpected website rolling configuration.');
        }

        return true;
    }

"""
PROBE = """$this->dtcWebsiteProbe()
                                    ? 'python3 /usr/local/sbin/coolify-web-drain.py --probe '.escapeshellarg($this->application->uuid).' '.$escapedContainerName
                                    : """
DRAIN = """ . ($this->dtcWebsiteProbe() ? ' '.escapeshellarg($this->container_name) : '')"""


def patch(original):
    if hashlib.sha256(original).hexdigest() != DRAIN_ONLY:
        original = drain_patch(original)
    if hashlib.sha256(original).hexdigest() != DRAIN_ONLY:
        raise ValueError('Unexpected base drain patch')
    text = original.decode()
    compose = "        if ($this->application->isHealthcheckDisabled()) {\n            data_forget($docker_compose, 'services.'.$this->container_name.'.healthcheck');"
    changes = [
        ('    private function health_check()', METHOD + '    private function health_check()'),
        (compose, """        if ($this->dtcWebsiteProbe()) {
            $docker_compose['services'][$this->container_name]['healthcheck'] = ['disable' => true];
        } else""" + compose.lstrip()),
        ('"docker inspect --format=\'{{json .State.Health.Status}}\' {$escapedContainerName}"',
         PROBE + '"docker inspect --format=\'{{json .State.Health.Status}}\' {$escapedContainerName}"'),
        ('"docker inspect --format=\'{{json .State.Health.Log}}\' {$escapedContainerName}"',
         """$this->dtcWebsiteProbe() ? "echo '[]'" : "docker inspect --format='{{json .State.Health.Log}}' {$escapedContainerName}" """.rstrip()),
        ("coolify-web-drain.py '.escapeshellarg($containerName)",
         "coolify-web-drain.py '.escapeshellarg($containerName)" + DRAIN),
    ]
    for anchor, replacement in changes:
        if text.count(anchor) != 1:
            raise ValueError('Website gate insertion point not unique')
        text = text.replace(anchor, replacement)
    return text.encode()


if __name__ == '__main__':
    Path(sys.argv[2]).write_bytes(patch(Path(sys.argv[1]).read_bytes()))
