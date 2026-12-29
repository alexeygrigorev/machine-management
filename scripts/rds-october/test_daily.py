import datetime as dt
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import daily


class DailyTest(unittest.TestCase):
    def test_manual_scope(self):
        for key, source, resource in [
            ("DBSnapshot", "website-production", "snapshot"),
            ("DBClusterSnapshot", "course-management-manual", "cluster-snapshot"),
        ]:
            field = (
                "DBInstanceIdentifier" if key == "DBSnapshot" else "DBClusterIdentifier"
            )
            item = {
                field: source,
                key + "Identifier": "sample",
                "SnapshotType": "manual",
                "SnapshotCreateTime": dt.datetime(2026, 10, 1, tzinfo=daily.UTC),
            }
            arn = daily.PREFIX + resource + ":sample"
            self.assertTrue(daily.manual_target(item, key, arn))
            self.assertFalse(
                daily.manual_target(
                    item, key, arn.replace(daily.ACCOUNT, "000000000000")
                )
            )
            for change in [
                {field: "other"},
                {"SnapshotType": "automated"},
                {"SnapshotCreateTime": dt.datetime(2026, 11, 1, tzinfo=daily.UTC)},
            ]:
                self.assertFalse(daily.manual_target(item | change, key, arn))

    def test_manual_apis(self):
        for key, method in [
            ("DBSnapshot", "delete_db_snapshot"),
            ("DBClusterSnapshot", "delete_db_cluster_snapshot"),
        ]:
            rds = Mock()
            getattr(rds, method).return_value = {
                "ResponseMetadata": {"RequestId": "test"}
            }
            item = {
                "kind": "manual",
                "key": key,
                "rds": "available",
                "identifier": "sample",
            }
            self.assertEqual(daily.delete(None, rds, "arn", item)["result"], "accepted")
            getattr(rds, method).assert_called_once_with(
                **{key + "Identifier": "sample"}
            )

    @patch("daily.allowlist", return_value={})
    @patch("daily.boto3.Session")
    def test_wrong_account(self, session, allowed):
        session.return_value.client.return_value.get_caller_identity.return_value = {
            "Account": "other"
        }
        with self.assertRaises(ValueError):
            daily.execute({})
        session.return_value.client.assert_called_once_with("sts")

    @patch("daily.allowlist", return_value={})
    @patch("daily.boto3.Session")
    @patch("daily.listing", side_effect=[{"a": {}, "b": {}}, {}])
    @patch(
        "daily.delete",
        side_effect=lambda b, r, a, item: {
            "result": "accepted" if a == "a" else "locked"
        },
    )
    def test_expired_is_not_deleted(self, delete, listing, session, allow):
        session.return_value.client.return_value.get_caller_identity.return_value = {
            "Account": daily.ACCOUNT
        }
        report = {}
        daily.execute(report)
        self.assertEqual(report["gone"], ["a"])
        self.assertEqual(report["other_disappearances"], ["b"])

    def test_retry_and_skip(self):
        def retry(report):
            report.update(requests={}, after={}, gone=[], counts={}, complete=True)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            status = root / "status"
            status.write_text(daily.MARK + "\n")
            with (
                patch.object(daily, "DAILY", root),
                patch.object(daily, "STATUS", status),
                patch.object(daily, "execute", side_effect=RuntimeError),
            ):
                self.assertEqual(daily.main(), 1)
                self.assertIn("unknown", status.read_text())
            with (
                patch.object(daily, "DAILY", root),
                patch.object(daily, "STATUS", status),
                patch.object(daily, "execute", side_effect=retry) as run,
            ):
                self.assertEqual(daily.main(), 0)
                self.assertEqual(daily.main(), 0)
                self.assertEqual(run.call_count, 1)
                self.assertNotIn("unknown", status.read_text())
                self.assertTrue(
                    json.loads(next(root.glob("*.json")).read_text())["complete"]
                )
