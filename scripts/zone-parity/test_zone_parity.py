import contextlib
from dataclasses import replace
import io
import unittest
from unittest.mock import patch

import dns.flags
import dns.rcode

from cloudflare_stage import Cloudflare, compare, desired_records, guard, run, wire_check
from zone_parity import (
    CheckError, Record, Zone, check_replica, local_authority, parse, query,
    row_labels, rrset,
)


def fixture(apex="example.test."):
    def record(owner, kind, ttl, *values):
        return Record(owner, kind, ttl, tuple(parse(kind, item) for item in values))

    target = "example-distribution.cloudfront.net."
    records = [
        record(apex, "NS", 172800, "ns1.example.net."),
        record(apex, "SOA", 900, "ns1.example.net. ops.example.net. 1 3600 900 604800 900"),
        record(apex, "MX", 300, "10 mx1.example.net.", "20 mx2.example.net."),
        record(apex, "TXT", 60, '"abc" "def"', '"' + "a" * 250 + '" "' + "b" * 250 + '"'),
        record("_abcdefghijklmnopqrstuvwxyz." + apex, "CNAME", 300, "validation.example.net."),
        record("a.b." + apex, "A", 300, "192.0.2.3"),
        Record(apex, "A", 60, (parse("A", "192.0.2.1"),), target),
        Record(apex, "AAAA", 59, (parse("AAAA", "2001:db8::1"),), target),
        Record("media." + apex, "A", 60, (parse("A", "192.0.2.2"),), target),
    ]
    keyed = {(r.owner, r.kind): r for r in records}
    return Zone(apex, keyed, ("ns1.example.net.",))


def metadata(zone, **overrides):
    return {
        "id": zone.name.rstrip("."),
        "type": "full",
        "status": "pending",
        "name_servers": ["ns1.cloudflare.example", "ns2.cloudflare.example"],
        "plan": {"legacy_id": "pro"},
        **overrides,
    }


SAFE_SETTINGS = {"multi_provider": False, "flatten_all_cnames": False}


class LocalTest(unittest.TestCase):
    def test_exact_positive_wire_and_negative_answers(self):
        zones = [fixture(), fixture("other.test.")]
        records = {zone.name: zone.records for zone in zones}
        with local_authority(records, 0) as port:
            for zone in zones:
                check_replica(zone.name, zone.records, port)
                alias = query("127.0.0.1", "media." + zone.name, "AAAA", port=port)
                self.assertEqual(alias.rcode(), dns.rcode.NOERROR)
                self.assertFalse(alias.answer)
                self.assertTrue(alias.flags & dns.flags.AA)
                self.assertFalse(alias.flags & dns.flags.RA)
                self.assertTrue(rrset(alias, zone.name, "SOA", ("authority",)))

                ent = query("127.0.0.1", "b." + zone.name, "A", port=port)
                self.assertEqual(ent.rcode(), dns.rcode.NOERROR)
                absent = query("127.0.0.1", "missing." + zone.name, "A", port=port)
                self.assertEqual(absent.rcode(), dns.rcode.NXDOMAIN)
            for name, kind in [("unrelated.test.", "A"), (zones[0].name, "AXFR")]:
                response = query("127.0.0.1", name, kind, port=port)
                self.assertEqual(response.rcode(), dns.rcode.REFUSED)

    def test_verification_owner_has_sanitized_label(self):
        zone = fixture()
        name = "_abcdefghijklmnopqrstuvwxyz." + zone.name
        self.assertIn(name, row_labels(zone))
        self.assertNotIn("abcdefghijklmnopqrstuvwxyz", row_labels(zone)[name])


class CloudflareTest(unittest.TestCase):
    def setUp(self):
        self.zone = fixture()
        self.plan = desired_records(self.zone, self.zone.records, paid=True)

    def test_mapping_preserves_wire_values_and_uses_dns_only(self):
        payloads = [item.payload for item in self.plan]
        self.assertEqual(len(payloads), 8)
        self.assertEqual({row.get("priority") for row in payloads if row["type"] == "MX"}, {10, 20})
        alias = next(row for row in payloads if row["name"] == "example.test" and row["type"] == "CNAME")
        self.assertEqual(alias["ttl"], 60)
        self.assertFalse(alias["proxied"])
        self.assertNotIn("settings", alias)
        media = next(row for row in payloads if row["name"] == "media.example.test")
        self.assertEqual(media["settings"], {"flatten_cname": True})
        free = desired_records(self.zone, self.zone.records, paid=False)
        self.assertTrue(all("settings" not in item.payload for item in free))
        missing, extra, invalid = compare(self.plan, payloads, 60)
        self.assertFalse(missing or extra or invalid)

    def test_diff_detects_missing_and_changed_proxied_ttl_and_txt_chunks(self):
        payloads = [item.payload.copy() for item in self.plan]
        payloads.pop()
        cname = next(row for row in payloads if row["type"] == "CNAME")
        cname["proxied"] = True
        txt = next(row for row in payloads if row.get("content") == '"abc" "def"')
        txt["ttl"] = 120
        txt["content"] = '"abcdef"'
        missing, extra, ttl = compare(self.plan, payloads, 60)
        self.assertEqual((len(missing), extra.total(), ttl), (3, 2, 0))
        self.assertEqual(compare(self.plan, [], 61)[2], 4)

    def test_guard_rejects_unsuitable_zone_before_dns_queries(self):
        with patch("cloudflare_stage.delegation") as check:
            for zone, settings in [
                (metadata(self.zone, status="active"), SAFE_SETTINGS),
                (metadata(self.zone, type="partial"), SAFE_SETTINGS),
                (metadata(self.zone, name_servers=["ns1.example.net"]), SAFE_SETTINGS),
                (metadata(self.zone), {"multi_provider": True, "flatten_all_cnames": False}),
                (metadata(self.zone), {"multi_provider": False, "flatten_all_cnames": True}),
                (metadata(self.zone), {}),
            ]:
                with self.subTest(zone=zone, settings=settings), self.assertRaises(CheckError):
                    guard(self.zone, zone, settings)
            check.assert_not_called()
            self.assertEqual(len(guard(self.zone, metadata(self.zone), SAFE_SETTINGS)), 2)
            check.assert_called_once_with(self.zone)

    def test_pagination_reads_all_rows_and_rejects_repeated_cursor(self):
        api = object.__new__(Cloudflare)
        batches = [
            {"result": [{"type": "MX"}], "result_info": {"cursor": "second-page"}},
            {"result": [{"type": "TXT"}], "result_info": {}},
        ]
        with patch.object(api, "request", side_effect=batches) as request:
            self.assertEqual(list(api.records("/zones/test")), [{"type": "MX"}, {"type": "TXT"}])
            self.assertEqual(request.call_args.kwargs["params"]["cursor"], "second-page")
        with patch.object(api, "request", return_value=batches[0]), self.assertRaises(CheckError):
            list(api.records("/zones/test"))

    def test_import_preflights_both_zones_and_is_retryable(self):
        zones = [self.zone, fixture("other.test.")]
        metadata_by_name = {zone.name: metadata(zone) for zone in zones}
        rows = {"/zones/" + zone.name.rstrip("."): [] for zone in zones}
        replicas = {zone.name: zone.records for zone in zones}

        def request(path, *, payload=None):
            if path.endswith("/dns_settings"):
                return {"result": SAFE_SETTINGS}
            if path.endswith("/dns_records"):
                rows[path.removesuffix("/dns_records")].append(payload)
                return {"result": payload}
            return {"result": metadata_by_name[path.removeprefix("/zones/") + "."]}

        with (
            patch("cloudflare_stage.Cloudflare") as cloud,
            patch("cloudflare_stage.delegation"),
            patch("cloudflare_stage.wire_check", return_value=(0, 0)),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            api = cloud.return_value
            api.zone.side_effect = metadata_by_name.__getitem__
            api.request.side_effect = request
            api.records.side_effect = lambda path: iter(rows[path])
            metadata_by_name[zones[1].name]["status"] = "active"
            for apply in (False, True):
                with self.assertRaisesRegex(CheckError, "pending full zone"):
                    run(zones, replicas, apply=apply)
            self.assertFalse(any(rows.values()))
            metadata_by_name[zones[1].name]["status"] = "pending"
            self.assertEqual(run(zones, replicas, apply=False), 1)
            self.assertFalse(any(rows.values()))
            self.assertEqual(run(zones, replicas, apply=True), 0)
            self.assertEqual(run(zones, replicas, apply=True), 0)
            # Even a perfect record match must fail if the zone is now active.
            self.assertEqual(run(zones, replicas, apply=False), 0)
            metadata_by_name[zones[1].name]["status"] = "active"
            with self.assertRaisesRegex(CheckError, "pending full zone"):
                run(zones, replicas, apply=False)
            self.assertEqual([len(r) for r in rows.values()], [8, 8])
            self.assertNotIn("validation.example.net", output.getvalue())

    def test_wire_check_rejects_an_added_ipv6_family_on_an_ipv4_only_alias(self):
        zone = self.zone
        records = zone.records.copy()
        apex_v6 = (zone.name, "AAAA")
        records[apex_v6] = replace(records[apex_v6], ttl=60)
        media_v6 = ("media." + zone.name, "AAAA")

        def verify(records):
            with local_authority({zone.name: records}, 0) as port:
                def staged_query(address, owner, kind):
                    return query(address, owner, kind, port=port)

                with (
                    patch("cloudflare_stage.ipv4", return_value="127.0.0.1"),
                    patch("cloudflare_stage.query", side_effect=staged_query),
                    patch("cloudflare_stage.target_family", return_value=True),
                ):
                    return wire_check(zone, self.plan, set(zone.servers))

        self.assertEqual(verify(records), (0, 0))
        records[media_v6] = Record(
            media_v6[0], media_v6[1], 60, (parse("AAAA", "2001:db8::2"),),
        )
        self.assertEqual(verify(records), (1, 0))


if __name__ == "__main__":
    unittest.main()
