import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import standby as s


def sample():
    out = []

    def add(n, k, v, **kw):
        out.append(dict(name=n.rstrip("."), type=k, content=v, ttl=300, **kw))

    for n, ip in s.NS.items():
        add(n, "A", ip)
    for n in s.WEB:
        add(n, "A", s.ORIGIN, proxied=True)
    for n in (s.ZONE, "mail." + s.ZONE):
        add(n, "MX", "mail.example.com", priority=10)
    for n in (s.ZONE, "_dmarc." + s.ZONE):
        add(n, "TXT", '"part one" "part two"')
    for i in range(37):
        add("r%d." % i + s.ZONE, "CNAME", "cdn.example.com")
    return out


class TestSync(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        for k, v in (("BASE", base), ("FILE", base / "dtc.zone")):
            p = patch.object(s, k, v)
            p.start()
            self.addCleanup(p.stop)
        (base / "zone-id").write_text("1" * 32)
        (base / "token").write_text("fixture")

    def test_api_proxy_normalization_and_ttl(self):
        rows = sample()
        meta = dict(
            name=s.ZONE[:-1],
            type="full",
            status="active",
            plan=dict(price=0, legacy_id="free"),
        )

        def reply(data):
            return dict(
                success=True,
                result=data,
                result_info=dict(total_pages=1, total_count=len(data)),
            )

        with patch.object(s, "fetch", side_effect=[reply(meta), reply(rows)]) as get:
            r = s.cloudflare()
            self.assertEqual(get.call_count, 2)
        for name in s.WEB:
            self.assertEqual(r[name, "A"], (60, {s.ORIGIN}))
        self.assertIn('TXT "part one" "part two"', s.render(r))
        self.assertIn("MX 10 mail.example.com.", s.render(r))
        self.assertEqual(s.render(r), s.render(s.cf_records(list(reversed(rows)))))

    def test_incomplete_or_wrong_api_result(self):
        meta = dict(
            name=s.ZONE[:-1],
            type="full",
            status="active",
            plan=dict(price=0, legacy_id="free"),
        )
        ok = dict(success=True, result=meta)
        for replies in [
            [dict(success=False)],
            [dict(success=True, result=dict(meta, name="datatalksclub.com"))],
            [
                dict(
                    success=True,
                    result=dict(meta, plan=dict(price=20, legacy_id="pro")),
                )
            ],
            [ok, dict(success=True, result=sample(), result_info=dict(total_pages=2))],
            [
                ok,
                dict(success=True, result=sample(), result_info=dict(total_count=100)),
            ],
        ]:
            with (
                patch.object(s, "fetch", side_effect=replies),
                self.assertRaises(ValueError),
            ):
                s.cloudflare()
        self.assertFalse(s.FILE.exists())

    def test_bad_inventory(self):
        for index, change in [
            (0, dict(name="other.example")),
            (1, dict(proxied=True)),
            (2, dict(content="192.0.2.3")),
            (6, dict(content='"bad"\nother. IN A 192.0.2.1')),
        ]:
            rows = sample()
            rows[index].update(change)
            with self.assertRaises(ValueError):
                s.cf_records(rows)
        with self.assertRaises(ValueError):
            s.cf_records(sample()[:-10])

    def test_reload_rollback_and_idempotence(self):
        records = s.cf_records(sample())
        with patch.object(s.subprocess, "run") as run:
            s.publish(records, s.ORIGIN, True)
            old = s.FILE.read_bytes()
            run.reset_mock()
            with patch.object(s, "verify"):
                s.publish(records, s.ORIGIN)
            run.assert_not_called()
            updated = copy.deepcopy(records)
            updated[s.ZONE, "TXT"] = (300, {'"new"'})
            with (
                patch.object(s, "answer", side_effect=TimeoutError),
                patch.object(s.time, "sleep"),
                self.assertRaises(TimeoutError),
            ):
                s.publish(updated, s.ORIGIN)
            self.assertEqual(s.FILE.read_bytes(), old)
            self.assertEqual(
                sum(call.args[0][0] == "systemctl" for call in run.call_args_list), 2
            )
