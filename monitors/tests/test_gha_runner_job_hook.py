"""Offline tests for the per-runner after-job cleanup hook and its rollout."""
import importlib.util
import os
from pathlib import Path
import stat
import subprocess
import sys

import pytest

MON = Path(__file__).resolve().parent.parent


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, MON / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


job = _load('gha_runner_job_cleanup', 'gha-runner-job-cleanup.py')
rollout = _load('gha_runner_hook_rollout', 'gha-runner-hook-rollout.py')


def make_runner(base, name):
    rdir = base / name
    (rdir / 'bin').mkdir(parents=True)
    (rdir / 'bin' / 'Runner.Worker').write_text('')
    (rdir / '.runner').write_text('{}')
    (rdir / '_diag').mkdir()
    work = rdir / '_work'
    for keep in ('_tool/python/3.12', '_actions/actions/checkout', '_PipelineMapping/o/r',
                 '_temp/_runner_file_commands'):
        (work / keep).mkdir(parents=True)
        (work / keep / 'f').write_text('keep')
    (work / 'repo' / 'repo' / '.git').mkdir(parents=True)
    (work / 'repo' / 'repo' / 'big.bin').write_bytes(b'x' * 4096)
    (work / '_temp' / 'job-script.sh').write_text('echo hi')
    (work / '_temp' / 'scratch').mkdir()
    return rdir


def test_validated_runner_dir_accepts_runner_under_base(tmp_path):
    rdir = make_runner(tmp_path, 'bm-1')
    assert job.validated_runner_dir(rdir / 'bin' / 'Runner.Worker', tmp_path) == rdir


@pytest.mark.parametrize('breakage', ['outside', 'symlink', 'marker', 'workdir', 'binary'])
def test_validated_runner_dir_refuses_unsafe(tmp_path, breakage):
    base = tmp_path / 'runners'
    base.mkdir()
    if breakage == 'outside':
        rdir = make_runner(tmp_path / 'elsewhere', 'x')
    elif breakage == 'symlink':
        real = make_runner(tmp_path / 'elsewhere', 'x')
        rdir = base / 'x'
        rdir.symlink_to(real)
    else:
        rdir = make_runner(base, 'x')
        if breakage == 'marker':
            (rdir / '.runner').unlink()
        elif breakage == 'workdir':
            os.rename(rdir / '_work', rdir / '_work.real')
            (rdir / '_work').symlink_to(rdir / '_work.real')
    exe = rdir / 'bin' / ('Runner.Listener' if breakage == 'binary' else 'Runner.Worker')
    exe.write_text('')
    with pytest.raises(RuntimeError):
        job.validated_runner_dir(exe, base)


def test_cleanup_only_touches_own_runner_and_preserves_caches(tmp_path):
    own = make_runner(tmp_path, 'bm-1')
    other = make_runner(tmp_path, 'bm-2')
    shared = tmp_path / 'hostedtoolcache'
    shared.mkdir()
    (shared / 'node').write_text('shared')
    work = own / '_work'
    (work / 'link-to-shared').symlink_to(shared)
    (work / '_temp' / 'link-file').symlink_to(shared / 'node')
    ro = work / 'gomod' / 'pkg'
    ro.mkdir(parents=True)
    (ro / 'mod.go').write_text('m')
    os.chmod(ro, stat.S_IRUSR | stat.S_IXUSR)

    removed_work, removed_temp, freed, errors = job.cleanup_work_dir(own)

    assert errors == []
    assert sorted(p.name for p in work.iterdir()) == ['_PipelineMapping', '_actions', '_temp', '_tool']
    assert sorted(p.name for p in (work / '_temp').iterdir()) == ['_runner_file_commands']
    assert removed_work == 3 and removed_temp == 3
    assert freed >= 4096
    for keep in ('_tool/python/3.12/f', '_actions/actions/checkout/f', '_PipelineMapping/o/r/f',
                 '_temp/_runner_file_commands/f'):
        assert (work / keep).read_text() == 'keep'
    # symlink targets and the other runner's in-progress job are untouched
    assert (shared / 'node').read_text() == 'shared'
    assert (other / '_work' / 'repo' / 'repo' / 'big.bin').exists()
    assert (other / '_work' / '_temp' / 'job-script.sh').exists()


def test_safe_remove_refuses_non_child(tmp_path):
    rdir = make_runner(tmp_path, 'bm-1')
    with pytest.raises(RuntimeError):
        job.safe_remove(rdir / '_work' / 'repo' / 'repo', rdir / '_work', [0])
    assert (rdir / '_work' / 'repo' / 'repo').exists()


def test_hook_outside_managed_runner_never_fails(tmp_path):
    # Locally there is no Runner.Worker ancestor; under GitHub-hosted CI the
    # ancestor worker lives outside GHA_RUNNER_BASE_DIR. Both must refuse, exit 0.
    (tmp_path / 'keep').write_text('x')
    env = dict(os.environ, GHA_RUNNER_BASE_DIR=str(tmp_path), GHA_RUNNER_PREJOB_GUARD=str(tmp_path / 'none'))
    out = subprocess.run([sys.executable, str(MON / 'gha-runner-job-cleanup.py')],
                         capture_output=True, text=True, env=env, check=False)
    assert out.returncode == 0
    assert ('no owning Runner.Worker' in out.stdout
            or 'runner directory outside' in out.stdout), out.stdout
    assert (tmp_path / 'keep').read_text() == 'x'


def test_wrapper_always_exits_zero():
    text = (MON / 'gha-runner-job-completed.sh').read_text()
    assert '/usr/local/sbin/gha-runner-job-cleanup.py' in text
    assert text.rstrip().endswith('exit 0')


def test_rollout_env_states(tmp_path):
    env = tmp_path / '.env'
    env.write_text('LANG=C.UTF-8')
    os.chmod(env, 0o640)
    assert rollout.ensure_env(env, dry_run=True) == ('added', True)
    assert rollout.env_hook(env.read_text()) is None
    assert rollout.ensure_env(env, dry_run=False) == ('added', True)
    assert env.read_text() == f'LANG=C.UTF-8\n{rollout.HOOK_VAR}={rollout.HOOK_PATH}\n'
    assert stat.S_IMODE(env.stat().st_mode) == 0o640
    assert (tmp_path / '.env.bak-job-hook').read_text() == 'LANG=C.UTF-8'
    assert rollout.ensure_env(env, dry_run=False) == ('ours', False)

    foreign = tmp_path / 'foreign.env'
    foreign.write_text(f'{rollout.HOOK_VAR}=/usr/local/bin/ci-slot-release.sh\n')
    assert rollout.ensure_env(foreign, dry_run=False) == ('foreign', False)
    assert foreign.read_text() == f'{rollout.HOOK_VAR}=/usr/local/bin/ci-slot-release.sh\n'


def test_rollout_classify_never_restarts_busy():
    assert rollout.classify([('Runner.Listener', 200.0)], 100.0) == 'loaded'
    assert rollout.classify([('Runner.Listener', 50.0), ('Runner.Worker', 150.0)], 100.0) == 'busy'
    assert rollout.classify([('Runner.Listener', 50.0), ('runsvc.sh', 50.0)], 100.0) == 'stale'
