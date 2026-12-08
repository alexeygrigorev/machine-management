#!/usr/bin/env python3
"""Roll ACTIONS_RUNNER_HOOK_JOB_COMPLETED out to idle runners without interrupting jobs.

For every actions.runner.*.service whose WorkingDirectory is a runner under
RUNNER_BASE_DIR:
  * .env without a JOB_COMPLETED hook gets ours appended (owner/mode kept,
    one-time backup .env.bak-job-hook);
  * .env with a *different* hook (e.g. contabo-ci's ci-slot-release.sh) is
    left alone and reported as `foreign`;
  * a runner with our hook whose Runner.Listener started after the .env mtime
    has it loaded (the listener reads .env at start; workers inherit it);
  * otherwise, if a Runner.Worker is in the unit's cgroup the runner is busy
    and is deferred; the hourly gha-runner-cleanup.service re-runs this, so it
    is picked up once idle. An idle runner is re-checked and restarted once.

Exit codes: 0 all eligible runners loaded, 2 some deferred, 1 error.
Usage: gha-runner-hook-rollout.py [--check] [--dry-run]
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys

HOOK_VAR = 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED'
HOOK_PATH = os.environ.get('GHA_RUNNER_JOB_COMPLETED_HOOK', '/usr/local/sbin/gha-runner-job-completed.sh')
RUNNER_BASE_DIR = Path(os.environ.get('GHA_RUNNER_BASE_DIR', '/home/gha-runner/runners'))


def env_hook(text):
    value = None
    for line in text.splitlines():
        if line.startswith(HOOK_VAR + '='):
            value = line.split('=', 1)[1].strip()
    return value


def with_hook(text, hook=HOOK_PATH):
    if text and not text.endswith('\n'):
        text += '\n'
    return f'{text}{HOOK_VAR}={hook}\n'


def ensure_env(env_file, dry_run):
    """Return (state, changed). state in ours|foreign|added."""
    text = env_file.read_text() if env_file.exists() else ''
    current = env_hook(text)
    if current == HOOK_PATH:
        return 'ours', False
    if current:
        return 'foreign', False
    if dry_run:
        return 'added', True
    backup = env_file.with_name('.env.bak-job-hook')
    if env_file.exists() and not backup.exists():
        shutil.copy2(env_file, backup)
    st = env_file.stat() if env_file.exists() else None
    tmp = env_file.with_name('.env.job-hook-tmp')
    tmp.write_text(with_hook(text))
    if st is not None:
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, env_file)
    return 'added', True


def boot_time():
    for line in Path('/proc/stat').read_text().splitlines():
        if line.startswith('btime '):
            return int(line.split()[1])
    raise RuntimeError('no btime in /proc/stat')


def unit_processes(control_group):
    """[(comm, start_epoch)] for processes in the unit's cgroup."""
    boot, ticks, found = boot_time(), os.sysconf('SC_CLK_TCK'), []
    for comm in Path('/proc').glob('[0-9]*/comm'):
        try:
            cgroup = (comm.parent / 'cgroup').read_text()
            if not any(line.endswith(':' + control_group) for line in cgroup.splitlines()):
                continue
            stat_text = (comm.parent / 'stat').read_text()
            start = boot + int(stat_text.rsplit(')', 1)[1].split()[19]) / ticks
            found.append((comm.read_text().strip(), start))
        except (FileNotFoundError, ProcessLookupError, IndexError, ValueError):
            pass
    return found


def classify(processes, env_mtime):
    listeners = [start for name, start in processes if name == 'Runner.Listener']
    if listeners and min(listeners) >= env_mtime:
        return 'loaded'
    if any(name == 'Runner.Worker' for name, _ in processes):
        return 'busy'
    return 'stale'


def runner_units():
    out = subprocess.check_output(['systemctl', 'list-units', '--type=service', '--all',
                                   '--no-legend', '--plain', 'actions.runner.*'], text=True)
    return [line.split()[0] for line in out.splitlines() if line.strip()]


def unit_props(unit):
    out = subprocess.check_output(['systemctl', 'show', unit, '-p', 'WorkingDirectory',
                                   '-p', 'ControlGroup'], text=True)
    return dict(line.split('=', 1) for line in out.splitlines() if '=' in line)


def main(argv):
    check = '--check' in argv
    dry_run = check or '--dry-run' in argv
    base = RUNNER_BASE_DIR.resolve()
    pending = 0
    for unit in runner_units():
        props = unit_props(unit)
        directory = Path(props.get('WorkingDirectory', ''))
        if directory.is_symlink() or directory.resolve().parent != base or not (directory / '.runner').is_file():
            print(f'{unit}: not a runner under {base}; skipped', flush=True)
            continue
        env_file = directory / '.env'
        state, changed = ensure_env(env_file, dry_run)
        if state == 'foreign':
            print(f'{unit}: has a different {HOOK_VAR} ({env_hook(env_file.read_text())}); left unchanged', flush=True)
            continue
        if changed and not dry_run:
            print(f'{unit}: added {HOOK_VAR}={HOOK_PATH} to {env_file}', flush=True)
        env_mtime = env_file.stat().st_mtime if not (changed and dry_run) else float('inf')
        status = classify(unit_processes(props['ControlGroup']), env_mtime)
        if status == 'loaded':
            print(f'{unit}: hook loaded (listener started after .env change)', flush=True)
            continue
        if status == 'busy':
            print(f'{unit}: busy; deferred until the running job ends', flush=True)
            pending += 1
            continue
        if dry_run:
            print(f'{unit}: idle with stale listener; would restart once', flush=True)
            pending += 1
            continue
        # Re-check immediately before restarting so a just-assigned job is never cut.
        if classify(unit_processes(props['ControlGroup']), env_mtime) != 'stale':
            print(f'{unit}: picked up a job; deferred', flush=True)
            pending += 1
            continue
        subprocess.run(['systemctl', 'restart', unit], check=True)
        print(f'{unit}: idle listener restarted once to load the hook', flush=True)
    return 2 if pending else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
