#!/usr/bin/env python3
"""GitHub Actions runner job-completed hook: clean the finishing job's own _work.

Installed as /usr/local/sbin/gha-runner-job-cleanup.py and invoked through the
`gha-runner-job-completed.sh` wrapper set as ACTIONS_RUNNER_HOOK_JOB_COMPLETED
in each runner's .env (the runner only executes .sh/.ps1 hooks).

This is the after-job cleanup proven on contabo-ci (ci-slot.sh `cleanup_job`),
without contabo's host-wide one-job slot gate, so it can run on hosts where
runners execute jobs in parallel (Hetzner RMTHZ).

Isolation and safety:
  * The runner directory is derived from the owning Runner.Worker process
    (/proc/<pid>/exe), never from job-controlled env, and must be a direct,
    non-symlink child of RUNNER_BASE_DIR with a .runner marker.
  * Only entries inside that runner's _work are removed; other runners, the
    shared tool cache (/opt/hostedtoolcache) and Docker are never touched.
  * _tool, _actions, _PipelineMapping and the _temp directory itself are kept;
    _temp/_runner_file_commands (the hook step's own command files) is kept.
  * Symlinks are unlinked, never followed; path escapes are refused.
  * The job is never failed: every error becomes a ::warning:: and exit 0.
  * The hourly gha-runner-cleanup.timer stays as the periodic fallback.

Evidence: one line per job is appended to <runner>/_diag/gha-job-cleanup.log.
"""
import datetime
import os
from pathlib import Path
import stat
import subprocess
import sys

RUNNER_BASE_DIR = Path(os.environ.get('GHA_RUNNER_BASE_DIR', '/home/gha-runner/runners'))
PREJOB_GUARD = Path(os.environ.get('GHA_RUNNER_PREJOB_GUARD', '/usr/local/sbin/gha-runner-prejob-guard.sh'))
GUARD_TIMEOUT_SEC = 180
PRESERVED_WORK_ENTRIES = frozenset({'_tool', '_actions', '_temp', '_PipelineMapping'})
PRESERVED_TEMP_ENTRIES = frozenset({'_runner_file_commands'})
LOG_NAME = 'gha-job-cleanup.log'


def _is_worker(pid):
    try:
        fields = Path(f'/proc/{pid}/stat').read_text().split()
        if fields[2] in ('Z', 'X'):
            return False
        return Path(f'/proc/{pid}/comm').read_text().strip() == 'Runner.Worker'
    except (FileNotFoundError, ProcessLookupError, IndexError):
        return False


def owning_worker(start_pid=None):
    """Walk parents from this process to the Runner.Worker that runs the hook."""
    pid = start_pid or os.getpid()
    while pid > 1:
        if _is_worker(pid):
            return pid
        try:
            stat_text = Path(f'/proc/{pid}/stat').read_text()
        except (FileNotFoundError, ProcessLookupError):
            return None
        # comm may contain spaces; ppid is the 2nd field after the ')' close.
        pid = int(stat_text.rsplit(')', 1)[1].split()[1])
    return None


def validated_runner_dir(exe, base=None):
    """Return the runner directory owning Runner.Worker binary `exe`, validated."""
    base = (base or RUNNER_BASE_DIR).resolve()
    exe = Path(os.path.realpath(exe))
    if exe.name != 'Runner.Worker' or exe.parent.name != 'bin':
        raise RuntimeError(f'not a Runner.Worker binary: {exe}')
    runner_dir = exe.parent.parent
    if runner_dir.is_symlink() or runner_dir.resolve().parent != base:
        raise RuntimeError(f'runner directory outside {base}: {runner_dir}')
    marker = runner_dir / '.runner'
    if marker.is_symlink() or not marker.is_file():
        raise RuntimeError(f'missing .runner marker in {runner_dir}')
    work_dir = runner_dir / '_work'
    if work_dir.is_symlink() or not work_dir.is_dir() or work_dir.resolve() != runner_dir.resolve() / '_work':
        raise RuntimeError(f'invalid _work directory in {runner_dir}')
    return runner_dir


def _force_unlink(path, parent):
    try:
        os.unlink(path)
    except PermissionError:
        os.chmod(parent, stat.S_IRWXU)
        os.unlink(path)


def _rmtree(path, counter):
    """Remove a directory tree without following symlinks; count bytes freed."""
    try:
        entries = list(os.scandir(path))
    except PermissionError:
        os.chmod(path, stat.S_IRWXU)
        entries = list(os.scandir(path))
    for entry in entries:
        if entry.is_dir(follow_symlinks=False):
            _rmtree(entry.path, counter)
        else:
            try:
                counter[0] += entry.stat(follow_symlinks=False).st_size
            except OSError:
                pass
            _force_unlink(entry.path, path)
    try:
        os.rmdir(path)
    except PermissionError:
        os.chmod(os.path.dirname(path), stat.S_IRWXU)
        os.rmdir(path)


def safe_remove(path, expected_parent, counter):
    """Remove `path` only if it is a direct child of expected_parent."""
    path = Path(path)
    if path.parent != expected_parent:
        raise RuntimeError(f'refusing path outside {expected_parent}: {path}')
    if path.is_symlink() or not path.is_dir():
        try:
            counter[0] += path.lstat().st_size
        except OSError:
            pass
        _force_unlink(path, expected_parent)
        return
    if path.resolve().parent != expected_parent.resolve():
        raise RuntimeError(f'refusing path escape: {path}')
    _rmtree(str(path), counter)


def cleanup_work_dir(runner_dir):
    """Remove job-generated entries in _work and _work/_temp, keeping caches."""
    work_dir = runner_dir / '_work'
    temp_dir = work_dir / '_temp'
    counter = [0]
    removed = {'work': 0, 'temp': 0}
    errors = []
    if temp_dir.is_symlink():
        temp_dir.unlink()
        removed['temp'] += 1
    elif temp_dir.is_dir():
        for entry in sorted(temp_dir.iterdir()):
            if entry.name in PRESERVED_TEMP_ENTRIES:
                continue
            try:
                safe_remove(entry, temp_dir, counter)
                removed['temp'] += 1
            except Exception as exc:  # keep going; periodic fallback retries as root
                errors.append(f'{entry.name}: {exc}')
    for entry in sorted(work_dir.iterdir()):
        if entry.name in PRESERVED_WORK_ENTRIES:
            continue
        try:
            safe_remove(entry, work_dir, counter)
            removed['work'] += 1
        except Exception as exc:
            errors.append(f'{entry.name}: {exc}')
    return removed['work'], removed['temp'], counter[0], errors


def _append_log(runner_dir, line):
    diag = runner_dir / '_diag'
    try:
        if diag.is_dir() and not diag.is_symlink():
            with open(diag / LOG_NAME, 'a', encoding='utf-8') as handle:
                handle.write(line + '\n')
    except OSError:
        pass


def run_prejob_guard(cwd):
    """Approved rootless-docker guard: no-op unless / is below its free floor."""
    if PREJOB_GUARD.exists() and os.access(PREJOB_GUARD, os.X_OK):
        subprocess.run([str(PREJOB_GUARD)], cwd=cwd, timeout=GUARD_TIMEOUT_SEC, check=False)


def main():
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    job = ' '.join(f'{key}={os.environ.get(var, "-")}' for key, var in (
        ('repo', 'GITHUB_REPOSITORY'), ('run', 'GITHUB_RUN_ID'),
        ('attempt', 'GITHUB_RUN_ATTEMPT'), ('job', 'GITHUB_JOB')))
    pid = owning_worker()
    if pid is None:
        print('::warning::gha-job-cleanup: no owning Runner.Worker found; skipped', flush=True)
        return 0
    runner_dir = validated_runner_dir(f'/proc/{pid}/exe')
    work, temp, freed, errors = cleanup_work_dir(runner_dir)
    line = (f'{stamp} runner={runner_dir.name} worker={pid} {job} '
            f'removed_work={work} removed_temp={temp} freed_bytes={freed} errors={len(errors)}')
    print(f'gha-job-cleanup: {line}', flush=True)
    for err in errors[:10]:
        print(f'::warning::gha-job-cleanup: {runner_dir.name}: {err}', flush=True)
    _append_log(runner_dir, line)
    run_prejob_guard(str(runner_dir))
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as exc:  # never fail the job from the completion hook
        print(f'::warning::gha-job-cleanup: post-job cleanup failed: {exc}', flush=True)
        sys.exit(0)
