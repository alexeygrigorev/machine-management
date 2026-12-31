#!/usr/bin/env bash
set -euo pipefail
repo=$(realpath "$(dirname "$0")/../..")
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$repo/backups/pg-backbone"
python3 - <<'PY'
import os
from pathlib import Path
import tempfile
import time
import unittest

import backup

BASE = "20261229T010000Z-000001"
DUMP = "dataops-" + BASE
FIRST = "000000010000000000000002"
NEEDED = "000000020000000000000003"
OLD = "000000010000000000000001"
NOW = int(time.time())
RECOVERY_SETTINGS = {
    "max_connections": 150,
    "max_locks_per_transaction": 64,
    "max_prepared_transactions": 0,
    "max_wal_senders": 10,
    "max_worker_processes": 8,
    "track_commit_timestamp": "off",
}


class ArchiveTest(unittest.TestCase):
    def setUp(self):
        os.umask(0o077)
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.source = self.root / "source"
        self.archive = self.root / "archive"

    def put(self, root, kind, name, created, **extra):
        with backup.staging(root, kind) as stage:
            payload = stage / backup.FILENAMES[kind]
            payload.write_bytes(b"test artifact")
            info = dict(name=name, created=created, sha256=backup.digest(payload), **extra)
            path = backup.publish(root, kind, stage, info)
        return path, info

    def test_retention_uses_first_wal_position_across_timelines(self):
        base, _ = self.put(self.archive, "base", BASE, NOW - 31 * backup.DAY, start=FIRST)
        obsolete, _ = self.put(self.archive, "wal", OLD, NOW - 32 * backup.DAY)
        needed, _ = self.put(self.archive, "wal", NEEDED, NOW - 32 * backup.DAY)
        history, _ = self.put(self.archive, "wal", "00000002.history", NOW - 50 * backup.DAY)
        backup.prune(self.archive, 30, local=False)
        self.assertTrue(base.is_dir(), "preserve the last recoverable base during an outage")
        self.assertFalse(obsolete.exists())
        self.assertTrue(needed.is_dir())
        self.assertTrue(history.is_dir())

    def test_role_definitions_never_carry_a_password(self):
        good = "CREATE ROLE dapier_api;\nALTER ROLE dapier_api WITH LOGIN;\n"
        self.assertEqual(backup.roles_sql(good), good)
        for bad in ("", "ALTER ROLE x WITH LOGIN;",
                    good + "ALTER ROLE x WITH LOGIN PASSWORD 'SCRAM-SHA-256$4096:abc';"):
            with self.assertRaises(ValueError):
                backup.roles_sql(bad)
        path, info = self.put(self.source, "dump", DUMP, NOW, roles_sql=good)
        self.assertEqual(backup.metadata(path, "dump")["roles_sql"], good)

    def test_local_prune_only_deletes_acknowledged_artifacts(self):
        old, _ = self.put(self.source, "wal", OLD, NOW - 3 * backup.DAY)
        pending, _ = self.put(self.source, "wal", FIRST, NOW - 3 * backup.DAY)
        backup.atomic_json(old / ".acked", NOW)
        backup.prune(self.source, 2, local=True)
        self.assertFalse(old.exists())
        self.assertTrue(pending.is_dir())

    def test_failed_transfer_receives_no_ack_or_heartbeat(self):
        path, info = self.put(self.source, "wal", FIRST, NOW)
        calls = []

        class FakeRemote:
            bad = True

            def call(self, operation, *args, stdout=None, **options):
                calls.append(operation)
                if operation == "inventory":
                    return backup.json.dumps([info])
                if operation == "read":
                    stdout.write(b"bad transfer" if self.bad else (path / "segment.gz").read_bytes())

        remote = FakeRemote()
        with self.assertRaisesRegex(ValueError, "checksum mismatch"):
            backup.pull(self.archive, remote, "wal")
        self.assertEqual(calls, ["inventory", "read"])
        self.assertFalse((self.archive / "wal" / FIRST).is_dir())
        self.assertFalse((self.archive / ".last-wal-poll").exists())
        self.assertEqual(list((self.archive / "wal").iterdir()), [])
        remote.bad = False
        calls.clear()
        backup.pull(self.archive, remote, "wal")
        self.assertEqual(calls, ["inventory", "read", "ack", "heartbeat"])
        calls.clear()
        backup.pull(self.archive, remote, "wal")
        self.assertEqual(calls, ["inventory", "ack", "heartbeat"])
        payload = self.archive / "wal" / FIRST / "segment.gz"
        self.assertEqual(payload.stat().st_mode & 0o777, 0o600)
        self.assertEqual(payload.parent.stat().st_mode & 0o777, 0o700)

    def test_freshness_requires_both_dumps_base_and_recent_wal_poll(self):
        self.assertEqual(len(backup.freshness(self.archive)), 4)
        self.put(self.archive, "dump", DUMP, NOW - 100)
        self.put(self.archive, "dump", "dapier-" + BASE, NOW - 100)
        self.put(self.archive, "base", "drill-" + BASE, NOW - 100, start=FIRST)
        backup.atomic_json(self.archive / ".last-wal-poll", NOW - 241)
        self.assertEqual(len(backup.freshness(self.archive)), 2)
        self.put(self.archive, "base", BASE, NOW - 100, start=FIRST)
        backup.atomic_json(self.archive / ".last-wal-poll", NOW - 100)
        self.assertEqual(backup.freshness(self.archive), [])

    def test_base_carries_and_validates_recovery_settings(self):
        path, info = self.put(self.archive, "base", BASE, NOW, start=FIRST,
                              recovery_settings=RECOVERY_SETTINGS)
        settings = backup.metadata(path, "base")["recovery_settings"]
        self.assertEqual(backup.recovery_settings(settings), RECOVERY_SETTINGS)
        for invalid in (
            None,
            {},
            {**RECOVERY_SETTINGS, "archive_command": "unexpected"},
            {**RECOVERY_SETTINGS, "max_connections": True},
            {**RECOVERY_SETTINGS, "max_connections": 0},
            {**RECOVERY_SETTINGS, "max_worker_processes": "8"},
            {**RECOVERY_SETTINGS, "track_commit_timestamp": "invalid"},
        ):
            with self.subTest(invalid=invalid):
                backup.atomic_json(path / "metadata.json", dict(info, recovery_settings=invalid))
                with self.assertRaises(ValueError):
                    backup.metadata(path, "base")


unittest.main()
PY

work=$(mktemp -d)
trap 'find "$work" -depth -delete' EXIT
cat > "$work/backup" <<'STUB'
#!/usr/bin/env bash
echo 'mock stale'
exit 1
STUB
chmod 700 "$work/backup"
cat > "$work/alert" <<'STUB'
printf '%s\n' called > "$PG_BACKBONE_HEALTH_STATE/alert-invoked"
STUB
status=0
DRY_RUN=1 RELAY_ALERT_LIB="$work/alert" PG_BACKBONE_HEALTH_STATE="$work" \
  PG_BACKBONE_BACKUP_PROGRAM="$work/backup" "$repo/monitors/pg-backbone-healthcheck.sh" archive-health || status=$?
test "$status" = 1
test ! -e "$work/alert-invoked"
echo "PASS dry-run never called Relay"
