"""Offline tests of the exact shell steps from the patched website workflow."""

import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile
import textwrap
import unittest


HERE = Path(__file__).resolve().parent
REFERENCE = Path(os.environ.get(
    "WEBSITE_SYNC_REFERENCE", HERE.parents[3] / "cf-invalidation" / "website",
)).resolve()
WORKFLOW = ".github/workflows/content-sync.yml"
HEAD = "a" * 40
PRIOR = "b" * 40
REQUEST = "2026-12-29T10:00:00.000000Z"
START = "2026-12-29T10:00:00.000001Z"
FINISH = "2026-12-29T10:00:01.000000Z"
PREVIOUS_FINISH = "2026-12-28T10:00:01.000000Z"

STUB = r"""#!/usr/bin/python3 -B
import json
import os
from pathlib import Path
import sys
import urllib.parse

name = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["OFFLINE_DIR"])
data = json.loads((root / "fixture.json").read_text())
if name == "sleep":
    sys.exit(0)
if name == "gh":
    assert args == ["api", "repos/DataTalksClub/content/commits/HEAD", "--jq", ".sha"]
    print(data["head"])
elif name == "sudo":
    assert args == ["-n", "/usr/local/sbin/website-versioned-purge"]
    attempts = root / "attempts"
    n = int(attempts.read_text()) + 1 if attempts.exists() else 1
    attempts.write_text(str(n))
    sys.exit(int(n <= data["purge_failures"]))
elif name == "curl":
    url = urllib.parse.urlsplit(args[-1])
    if url.hostname == "offline.invalid":
        print('{"value":"offline"}')
    else:
        assert url.hostname == "datatalks.club" and url.path == "/api/content-sync/ci/"
        if "--data" in args:
            print(json.dumps({"requested_at": data["requested"]}))
        else:
            reads = root / "reads"
            n = int(reads.read_text()) if reads.exists() else 0
            reads.write_text(str(n + 1))
            states = [data["before"], *data["observations"]]
            print(json.dumps(states[min(n, len(states) - 1)]))
else:
    raise AssertionError(name)
"""


def shell_step(workflow, step):
    source = workflow.split(f"      - name: {step}\n", 1)[1]
    run = source.split("        run: |\n", 1)[1]
    lines = []
    for line in run.splitlines():
        if line.strip() and not line.startswith("          "):
            break
        lines.append(line)
    return textwrap.dedent("\n".join(lines))


def observation(commit=PRIOR, finished=PREVIOUS_FINISH, status="running"):
    return {
        "enabled": True,
        "source": "dtc-content",
        "last_sync_status": "success",
        "last_synced_commit": commit,
        "last_synced_at": finished,
        "latest_sync": {
            "status": status, "commit": HEAD, "started_at": START, "finished_at": FINISH,
        },
    }


class WorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not REFERENCE.is_dir():
            raise RuntimeError("Set WEBSITE_SYNC_REFERENCE to the website Git checkout")
        if not Path("/usr/bin/jq").is_file() and not Path("/bin/jq").is_file():
            raise RuntimeError("The offline workflow requires jq on the system PATH")
        scratch = tempfile.TemporaryDirectory(prefix="website-sync-")
        cls.addClassCleanup(scratch.cleanup)
        cls.root = Path(scratch.name)
        workflow = cls.root / WORKFLOW
        workflow.parent.mkdir(parents=True)
        workflow.write_bytes(subprocess.check_output(
            ["git", "-C", str(REFERENCE), "show", f"7975a352e:{WORKFLOW}"]
        ))
        subprocess.run(["git", "apply", str(HERE / "content-sync.patch")],
                       cwd=cls.root, check=True)
        candidate = workflow.read_text()
        cls.sync = shell_step(candidate, "Sync DataTalksClub/content into production")
        cls.purge = shell_step(candidate, "Rotate the local staged cache")
        job = candidate.split("\n  versioned-purge:\n", 1)[1]
        assert "vars.WEBSITE_VERSIONED_PURGE == 'true'" in job
        assert "!cancelled()" in job and "needs: sync" in job
        cls.gate_outputs = re.findall(r"needs\.sync\.outputs\.(purge_ready_\w+) == 'true'", job)
        assert len(cls.gate_outputs) == 4
        if shutil.which("actionlint"):
            config = cls.root / "actionlint.yml"
            config.write_text("self-hosted-runner:\n  labels: [website-versioned-purge]\n")
            subprocess.run(["actionlint", "-config-file", str(config), "-shellcheck=", str(workflow)],
                           cwd=cls.root, check=True)

    def simulate(self, observations, *, enabled=True, failures=0, force=False, prior=PRIOR):
        with tempfile.TemporaryDirectory(dir=self.root) as scratch:
            root = Path(scratch)
            stub = root / "stub"
            stub.write_text(STUB)
            stub.chmod(0o700)
            for name in ("curl", "gh", "sleep", "sudo"):
                (root / name).symlink_to(stub.name)
            (root / "fixture.json").write_text(json.dumps({
                "head": HEAD, "requested": REQUEST, "before": observation(prior),
                "observations": observations, "purge_failures": failures,
            }))
            output = root / "outputs"
            output.touch()
            env = {
                "PATH": f"{root}:/usr/bin:/bin", "OFFLINE_DIR": str(root),
                "VERSIONED_PURGE": "true" if enabled else "", "GITHUB_OUTPUT": str(output),
                "CONTENT_REPOSITORY": "DataTalksClub/content", "SOURCE": "dtc-content",
                "FORCE": "true" if force else "false",
                "AUDIENCE": "offline", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "offline",
                "ACTIONS_ID_TOKEN_REQUEST_URL": "https://offline.invalid/oidc",
                "ENDPOINT": "https://datatalks.club/api/content-sync/ci/",
            }
            sync = subprocess.run(["/bin/bash", "-c", self.sync], env=env, capture_output=True,
                                  cwd=root, timeout=15)
            outputs = output.read_text().splitlines()
            purge = None
            if enabled and any(f"{name}=true" in outputs for name in self.gate_outputs):
                purge = subprocess.run(["/bin/bash", "-c", self.purge], env=env, capture_output=True,
                                       cwd=root, timeout=15).returncode
            attempts = root / "attempts"
            return (sync.returncode, outputs, purge,
                    int(attempts.read_text()) if attempts.exists() else 0,
                    int((root / "reads").read_text()))

    def transaction_states(self, *, commit, terminal):
        with tempfile.TemporaryDirectory(dir=self.root) as scratch:
            db = Path(scratch) / "publication.sqlite3"
            writer, reader = sqlite3.connect(db), sqlite3.connect(db)
            try:
                writer.execute("CREATE TABLE source_marker (commit_sha TEXT, finished TEXT)")
                writer.execute("INSERT INTO source_marker VALUES (?, ?)", (HEAD, PREVIOUS_FINISH))
                writer.commit()
                writer.execute("UPDATE source_marker SET finished = ?", (FINISH,))
                pending = observation(*reader.execute("SELECT * FROM source_marker").fetchone(),
                                      status="success")
                if commit:
                    writer.commit()
                else:
                    writer.rollback()
                settled = observation(*reader.execute("SELECT * FROM source_marker").fetchone(),
                                      status=terminal)
                settled["latest_sync"]["warnings"] = []
                return pending, settled
            finally:
                reader.close()
                writer.close()

    def test_waits_until_commit_is_visible_to_a_separate_reader(self):
        uncommitted, committed = self.transaction_states(commit=True, terminal="success")
        status, outputs, purge, attempts, reads = self.simulate(
            [uncommitted, committed], failures=1, force=True, prior=HEAD,
        )
        self.assertEqual((status, purge, attempts, reads), (0, 0, 2, 3))
        self.assertIn("purge_ready_dtc_content=true", outputs)

    def test_rollback_failed_partial_and_skipped_never_call_purge(self):
        for state, expected in (("failed", 1), ("partial", 1), ("skipped", 0)):
            with self.subTest(state=state):
                states = self.transaction_states(commit=False, terminal=state)
                status, outputs, purge, attempts, reads = self.simulate(
                    states, force=True, prior=HEAD,
                )
                self.assertEqual((status, purge, attempts, reads), (expected, None, 0, 3))
                self.assertFalse(any(line.startswith("purge_ready_") for line in outputs))

    def test_unset_flag_preserves_existing_sync_output(self):
        status, outputs, purge, attempts, _ = self.simulate(
            [observation(HEAD, FINISH, status="success")], enabled=False,
        )
        self.assertEqual((status, purge, attempts), (0, None, 0))
        self.assertIn("synced_dtc_content=true", outputs)
        self.assertFalse(any(line.startswith("purge_ready_") for line in outputs))

    def test_retry_exhaustion_fails_only_the_purge_job(self):
        status, _, purge, attempts, _ = self.simulate(
            [observation(HEAD, FINISH, status="success")], failures=3,
        )
        self.assertEqual((status, purge, attempts), (0, 1, 3))


if __name__ == "__main__":
    unittest.main()
