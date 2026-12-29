"""Offline checks with synthetic records only."""
import contextlib
import io
import json
import struct
import subprocess
import sys
import unittest
from unittest.mock import patch

from rehearse import (
    CANDIDATE_NS, CheckError, Record, aws, new_view, parse, rehearse, run,
    targets, validate_ds_absence,
)
from remote import BOOTSTRAP, SWAP_CHECK, archive, decode, encode, run_remote

ZONE = "aisl.click."


def demo():
    def record(owner, kind, ttl, *data):
        return Record(owner, kind, ttl, tuple(parse(kind, item) for item in data))

    rows = [
        record(ZONE, "NS", 3600, "source1.example.net.", "source2.example.net."),
        record(ZONE, "SOA", 900, "source1.example.net. ops.example.net. 1 3600 900 604800 900"),
        record(ZONE, "MX", 300, "10 mx.example.net."),
        record("www." + ZONE, "A", 900),
        record("test." + ZONE, "TXT", 300, '"fixture" "text"'),
        record("opaque." + ZONE, "CNAME", 300, "validation.example.net."),
    ]
    copies = {ZONE: {(r.owner, r.kind): r for r in rows}}
    negatives = {ZONE: [(ZONE, "DNSKEY"), ("www." + ZONE, "AAAA")]}
    return copies, negatives


class SandboxTest(unittest.TestCase):
    def test_refuse_dns_writes_and_unscoped_reads_before_cli(self):
        with patch("rehearse.subprocess.run") as command:
            for args in (
                ("route53", "change-resource-record-sets", "--hosted-zone-id", "Z05963572WVWFHDQZH5NE"),
                ("route53", "delete-hosted-zone", "--id", "Z05963572WVWFHDQZH5NE"),
                ("route53", "get-hosted-zone", "--id", "ZOTHER"),
                ("route53", "get-hosted-zone", "--id", "Z05963572WVWFHDQZH5NE", "--debug"),
            ):
                with self.assertRaisesRegex(CheckError, "read-only"):
                    aws(*args)
            command.assert_not_called()
            command.return_value = subprocess.CompletedProcess([], 0, stdout=b"{}")
            aws("route53", "list-resource-record-sets", "--hosted-zone-id", "Z05963572WVWFHDQZH5NE")
            command.assert_called_once()

    def test_baseline_does_not_change_and_private_rollback_passes(self):
        copies, negatives = demo()
        candidate = new_view(copies)
        self.assertEqual(targets(candidate[ZONE][ZONE, "NS"].data), set(CANDIDATE_NS))
        self.assertEqual(targets(copies[ZONE][ZONE, "NS"].data), {"source1.example.net.", "source2.example.net."})
        self.assertEqual(rehearse(copies, negatives, listeners=2), (32, 48, 32, 48))

    def test_interchange_preserves_txt_and_nodata(self):
        copies, negatives = demo()
        decoded, probes = decode(json.loads(encode(copies, negatives)))
        self.assertEqual(copies, decoded)
        self.assertEqual(negatives[ZONE], [tuple(key) for key in probes[ZONE]])

    def test_wrong_aws_account_fails_before_inventory(self):
        with patch("rehearse.no_swap"), patch("rehearse.aws", return_value={"Account": "387546586013"}) as aws:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(CheckError):
                run("127.0.0.1", [])
            aws.assert_called_once_with("sts", "get-caller-identity")

    def test_dnssec_client_exit_code_alone_is_not_validation(self):
        with patch("rehearse.subprocess.run") as command:
            command.return_value = subprocess.CompletedProcess([], 0, stdout="resolution failed", stderr="")
            self.assertFalse(validate_ds_absence(ZONE, "127.0.0.1"))
            command.return_value.stdout = "; negative response, fully validated\n; -DS ;-$NXRRSET\n"
            self.assertTrue(validate_ds_absence(ZONE, "127.0.0.1"))

    def test_streamed_worker_bootstrap_with_synthetic_bundle(self):
        copies, negatives = demo()
        code = archive()
        message = struct.pack("!I", len(code)) + code + encode(copies, negatives)
        result = subprocess.run(
            # Synthetic data can exercise the bootstrap on a workstation with swap.
            [sys.executable, "-B", "-c", BOOTSTRAP.removeprefix(SWAP_CHECK)],
            input=message, capture_output=True, timeout=20,
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["counts"], [16, 24, 16, 24])

    def test_both_remote_preflights_precede_any_transfer(self):
        copies, negatives = demo()
        with patch("remote.subprocess.run") as command:
            command.side_effect = [
                subprocess.CompletedProcess([], 0),
                subprocess.CompletedProcess([], 1),
            ]
            with self.assertRaisesRegex(CheckError, "no zone data sent"):
                run_remote(copies, negatives, ["one", "two"])
            self.assertEqual(command.call_count, 2)
            self.assertTrue(all("input" not in call.kwargs for call in command.call_args_list))


if __name__ == "__main__":
    unittest.main()
