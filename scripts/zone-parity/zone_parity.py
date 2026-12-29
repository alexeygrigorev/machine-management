#!/usr/bin/env python3
"""Stage and compare the two main-account public zones using in-memory records."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from functools import lru_cache
import json
import os
import re
import socketserver
import struct
import subprocess
from threading import Event, Thread

import dns.flags
import dns.message
import dns.name
import dns.query
import dns.rdata
import dns.rcode
import dns.rdatatype
import dns.resolver
import dns.rrset

ACCOUNT = "387546586013"
ZONES = {
    "datatalks.club.": "Z0281242PI0PE0H5MGDA",
    "aishippinglabs.com.": "Z06090153F5AR9EC5RQI0",
}
CLOUDFRONT_ZONE = "Z2FDTNDATAQYW2"
STATIC_TYPES = {"A", "AAAA", "CAA", "CNAME", "MX", "NS", "SOA", "TXT", "SRV", "DS"}
ALIASES = {"A", "AAAA"}
TIMEOUT = 4


class CheckError(Exception):
    """Only raise with a safe message suitable for an evidence file."""


@dataclass(frozen=True)
class Record:
    owner: str
    kind: str
    ttl: int | None
    data: tuple = field(repr=False)
    target: str | None = field(default=None, repr=False)


@dataclass
class Zone:
    name: str
    records: dict = field(repr=False)
    servers: tuple
    parent: tuple = ()
    parent_ds_count: int = 0


def fqdn(text):
    return dns.name.from_text(text).canonicalize().to_text()


def parse(kind, text):
    return dns.rdata.from_text("IN", kind, text, origin=dns.name.root, relativize=False)


def wires(data):
    return {item.to_digestable() for item in data}


def aws(*args):
    env = {key: value for key, value in os.environ.items()
           if key not in {"CF_API_TOKEN", "CLOUDFLARE_API_TOKEN"}}
    result = subprocess.run(
        ["aws", "--profile", "main", "--output", "json", *args],
        capture_output=True, timeout=90, check=False, env={**env, "AWS_PAGER": ""},
    )
    if result.returncode:
        raise CheckError(f"AWS {args[0]} {args[1]} failed (exit {result.returncode})")
    return json.loads(result.stdout)


def source_zone(name):
    zone_id = ZONES[name]
    description = aws("route53", "get-hosted-zone", "--id", zone_id)
    hosted = description["HostedZone"]
    if fqdn(hosted["Name"]) != name or hosted["Config"]["PrivateZone"]:
        raise CheckError(f"{name} source did not match the expected public zone")
    rows = aws("route53", "list-resource-record-sets", "--hosted-zone-id", zone_id)
    rows = rows["ResourceRecordSets"]
    if len(rows) != hosted["ResourceRecordSetCount"]:
        raise CheckError(f"{name} record count changed during source inventory; retry")
    records = {}
    for row in rows:
        owner, kind = fqdn(row["Name"]), row["Type"]
        allowed = {"Name", "Type", "AliasTarget", "TTL", "ResourceRecords"}
        if (
            row.keys() - allowed or kind not in STATIC_TYPES or (owner, kind) in records
            or not dns.name.from_text(owner).is_subdomain(dns.name.from_text(name))
            or owner.startswith("*.")
            or (kind == "NS" and owner != name)
        ):
            raise CheckError(f"{name} contains a record policy or type outside this staging implementation")
        target = row.get("AliasTarget")
        if target:
            name_target = fqdn(target["DNSName"])
            if (
                kind not in ALIASES or target["EvaluateTargetHealth"]
                or target["HostedZoneId"] != CLOUDFRONT_ZONE
                or not name_target.endswith(".cloudfront.net.")
            ):
                raise CheckError(f"{name} contains an unsupported Route 53 alias")
            record = Record(owner, kind, None, (), name_target)
        else:
            data = tuple(parse(kind, item["Value"]) for item in row["ResourceRecords"])
            record = Record(owner, kind, row["TTL"], data)
        records[owner, kind] = record
    servers = tuple(sorted(fqdn(item) for item in description["DelegationSet"]["NameServers"]))
    if set(servers) != targets(records[name, "NS"].data):
        raise CheckError(f"{name} AWS delegation set does not match the apex NS RRset")
    return Zone(name, records, servers)


@lru_cache(maxsize=256)
def ipv4(server):
    return str(next(iter(dns.resolver.resolve(server, "A", lifetime=TIMEOUT))).address)


def query(address, owner, kind, port=53, dnssec=False, tcp=False):
    request = dns.message.make_query(owner, kind, want_dnssec=dnssec, payload=1232)
    request.flags &= ~dns.flags.RD
    if tcp:
        return dns.query.tcp(request, address, port=port, timeout=TIMEOUT)
    response, _ = dns.query.udp_with_fallback(request, address, port=port, timeout=TIMEOUT)
    return response


def rrset(response, owner, kind, sections=("answer",)):
    owner = dns.name.from_text(owner)
    kind = dns.rdatatype.from_text(kind)
    return next(
        (rr for section in sections for rr in getattr(response, section)
         if rr.name == owner and rr.rdtype == kind), None,
    )


def authoritative(response):
    return bool(response.flags & dns.flags.AA) and response.rcode() == dns.rcode.NOERROR


def targets(rr):
    return {fqdn(item.target.to_text()) for item in rr} if rr else set()


def delegation(zone):
    parent = dns.name.from_text(zone.name).parent().to_text()
    servers = sorted(
        fqdn(item.target.to_text()) for item in dns.resolver.resolve(parent, "NS", lifetime=TIMEOUT)
    )

    def probe(server):
        address = ipv4(server)
        ns = query(address, zone.name, "NS")
        ds = query(address, zone.name, "DS", dnssec=True)
        if ns.rcode() != dns.rcode.NOERROR or not authoritative(ds):
            raise CheckError(f"{zone.name} parent NS or DS returned an unexpected response")
        ns_data = targets(rrset(ns, zone.name, "NS", ("authority", "answer")))
        ds_data = rrset(ds, zone.name, "DS")
        denial = {"NSEC", "NSEC3"} & {dns.rdatatype.to_text(rr.rdtype) for rr in ds.authority}
        if not ds_data and (not rrset(ds, parent, "SOA", ("authority",)) or not denial):
            raise CheckError(f"{zone.name} parent DS absence was not established")
        return ns_data, wires(ds_data or ())

    with ThreadPoolExecutor(max_workers=16) as pool:
        results = list(pool.map(probe, servers))
    counts = {len(ds) for _, ds in results}
    if (
        not results or any(ns != set(zone.servers) for ns, _ in results)
        or any(ds != results[0][1] for _, ds in results)
    ):
        raise CheckError(f"{zone.name} parent delegation differs from Route 53 or parents disagree on DS")
    zone.parent = tuple(servers)
    zone.parent_ds_count = counts.pop()


def row_labels(zone):
    # Omit labels used as verification values as well as all corresponding RDATA.
    aliases = {}
    for owner, _ in sorted(zone.records):
        first, _, tail = owner.partition(".")
        if re.fullmatch(r"_?[a-z0-9]{20,}", first) and owner != zone.name:
            aliases.setdefault(owner, f"[owner-{len(aliases) + 1:02d}].{tail}")
    return aliases


def target_family(target, kind):
    result = dns.resolver.resolve(target, kind, raise_on_no_answer=False, lifetime=TIMEOUT)
    return result.rrset


def live_check(zone):
    """Return sanitized evidence and the full runtime records for the replica."""
    addresses = {server: ipv4(server) for server in zone.servers}
    labels = row_labels(zone)

    def positive(source):
        views = []
        problems = set()
        for address in addresses.values():
            reply = query(address, source.owner, source.kind)
            data = rrset(reply, source.owner, source.kind)
            if not authoritative(reply) or not data:
                problems.add("missing or non-authoritative answer")
                continue
            views.append(data)
            if not source.target:
                if wires(data) != wires(source.data):
                    problems.add("RDATA mismatch")
                if data.ttl != source.ttl:
                    problems.add("TTL mismatch")
        if not views:
            return source, 0, "; ".join(sorted(problems)), False
        if not source.target:
            return source, len(views), "; ".join(sorted(problems)), not problems
        compare = target_family(source.target, source.kind)
        if not compare:
            problems.add("CloudFront target address family missing")
        overlap = any(wires(view) & wires(compare or ()) for view in views)
        # CloudFront aliases can serve different sampled address sets and residual
        # TTLs. Keep each complete sampled set and the TTL from that same answer.
        selected = max(views, key=lambda view: view.ttl)
        sampled = Record(source.owner, source.kind, selected.ttl, tuple(selected), source.target)
        detail = f"target {'overlaps sample' if overlap else 'has disjoint or no sample'}"
        detail += f", observed TTL {min(view.ttl for view in views)}–{selected.ttl}s"
        if problems:
            detail += "; " + "; ".join(sorted(problems))
        return sampled, len(views), detail, not problems

    negative = {
        (zone.name, kind) for kind in ("CAA", "DNSKEY") if (zone.name, kind) not in zone.records
    }
    for record in zone.records.values():
        if record.target:
            negative.update(
                (record.owner, kind) for kind in ("A", "AAAA", "CNAME")
                if (record.owner, kind) not in zone.records
            )

    def absent(key):
        owner, kind = key
        for address in addresses.values():
            reply = query(address, owner, kind)
            if not authoritative(reply) or reply.answer or not rrset(reply, zone.name, "SOA", ("authority",)):
                return False
        return True

    rows = []
    replica = {}
    failures = 0
    with ThreadPoolExecutor(max_workers=24) as pool:
        positives = pool.map(positive, zone.records.values())
        negatives = pool.map(absent, sorted(negative))
        for (key, source), (record, seen, detail, matched) in zip(zone.records.items(), positives, strict=True):
            owner, kind = key
            failures += not matched
            if record.ttl is not None:
                replica[key] = record
            observed = len(record.data) if seen else 0
            status = detail or "match"
            rows.append((labels.get(owner, owner), kind, str(source.ttl or record.ttl), observed, seen, status))
        for (owner, kind), matched in zip(sorted(negative), negatives, strict=True):
            failures += not matched
            rows.append((labels.get(owner, owner), kind, "—", 0, len(addresses) if matched else 0,
                         "authoritative NODATA" if matched else "unexpected negative answer"))
    return replica, rows, failures


class Authority:
    def __init__(self, records):
        self.zones = {apex: (rrsets, self.node_names(apex, rrsets)) for apex, rrsets in records.items()}

    @staticmethod
    def node_names(apex, records):
        nodes = {apex}
        for owner, _ in records:
            name = dns.name.from_text(owner)
            while name.to_text() not in nodes:
                nodes.add(name.to_text())
                name = name.parent()
        return nodes

    def reply(self, packet, tcp=False):
        request = dns.message.from_wire(packet)
        response = dns.message.make_response(request)
        if len(request.question) != 1 or request.opcode() != dns.opcode.QUERY:
            response.set_rcode(dns.rcode.NOTIMP)
            return response.to_wire()
        question = request.question[0]
        if question.rdclass != dns.rdataclass.IN:
            response.set_rcode(dns.rcode.REFUSED)
            return response.to_wire()
        owner = question.name.canonicalize().to_text()
        kind = dns.rdatatype.to_text(question.rdtype)
        zone = next((name for name in self.zones if owner == name or owner.endswith("." + name)), None)
        if zone is None or kind in {"AXFR", "IXFR", "ANY"}:
            response.set_rcode(dns.rcode.REFUSED)
            return response.to_wire()
        response.flags |= dns.flags.AA
        records, nodes = self.zones[zone]
        record = records.get((owner, kind)) or records.get((owner, "CNAME"))
        if record:
            response.answer.append(dns.rrset.from_rdata_list(record.owner, record.ttl, record.data))
        else:
            soa = records[zone, "SOA"]
            negative_ttl = min(soa.ttl, soa.data[0].minimum)
            response.authority.append(dns.rrset.from_rdata_list(zone, negative_ttl, soa.data))
            if owner not in nodes:
                response.set_rcode(dns.rcode.NXDOMAIN)
        limit = 65535 if tcp else min(request.payload or 512, 1232)
        return response.to_wire(max_size=limit, prefer_truncation=not tcp)


class UDPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        packet, sock = self.request
        try:
            response = self.server.authority.reply(packet)
        except (dns.exception.DNSException, ValueError):
            return
        sock.sendto(response, self.client_address)


class TCPHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(TIMEOUT)
        try:
            header = self.rfile.read(2)
            if len(header) != 2:
                return
            size = struct.unpack("!H", header)[0]
            packet = self.rfile.read(size)
            if len(packet) != size:
                return
            response = self.server.authority.reply(packet, tcp=True)
            self.wfile.write(struct.pack("!H", len(response)) + response)
        except (dns.exception.DNSException, OSError, ValueError):
            return


@contextmanager
def local_authority(records, port):
    authority = Authority(records)
    with socketserver.TCPServer(("127.0.0.1", port), TCPHandler) as tcp:
        bound = tcp.server_address[1]
        with socketserver.UDPServer(("127.0.0.1", bound), UDPHandler) as udp:
            threads = [Thread(target=server.serve_forever, daemon=True) for server in (tcp, udp)]
            for server, thread in zip((tcp, udp), threads, strict=True):
                server.authority = authority
                thread.start()
            try:
                yield bound
            finally:
                for server, thread in zip((tcp, udp), threads, strict=True):
                    server.shutdown()
                    thread.join()


def check_replica(zone, records, port):
    for record in records.values():
        for tcp in (False, True):
            response = query("127.0.0.1", record.owner, record.kind, port=port, tcp=tcp)
            data = rrset(response, record.owner, record.kind)
            if not authoritative(response) or not data or data.ttl != record.ttl or wires(data) != wires(record.data):
                raise CheckError(f"{zone} loopback replica record mismatch")
    for owner, kind in {(r.owner, k) for r in records.values() if r.target
                         for k in ("A", "AAAA", "CNAME") if (r.owner, k) not in records}:
        result = query("127.0.0.1", owner, kind, port=port)
        if not authoritative(result) or result.answer or not rrset(result, zone, "SOA", ("authority",)):
            raise CheckError(f"{zone} loopback alias negative answer mismatch")


def mail_evidence(zone):
    identity = aws("sesv2", "get-email-identity", "--region", "eu-west-1", "--email-identity", zone.name[:-1])
    attributes = identity.get("MailFromAttributes", {})
    mail = fqdn(attributes["MailFromDomain"]) if attributes.get("MailFromDomain") else None
    allowed = {"SUCCESS", "PENDING", "FAILED", "TEMPORARY_FAILURE", "NOT_STARTED"}
    def status(value):
        return value if value in allowed else "unknown"
    apex_mx = zone.records[zone.name, "MX"]
    mail_mx = zone.records.get((mail, "MX"))
    spf = zone.records.get((mail, "TXT"))
    spf_count = sum(b"".join(item.strings).lower().startswith(b"v=spf1 ") for item in spf.data) if spf else 0
    apex_txt = zone.records[zone.name, "TXT"]
    apex_spf = sum(b"".join(item.strings).lower().startswith(b"v=spf1 ") for item in apex_txt.data)
    dmarc = zone.records.get(("_dmarc." + zone.name, "TXT"))
    dkim_count = sum("._domainkey." in owner for owner, _ in zone.records)
    ses_cnames = []
    for token in identity.get("DkimAttributes", {}).get("Tokens", ()):
        record = zone.records.get((fqdn(token + "._domainkey." + zone.name), "CNAME"))
        if record:
            ses_cnames.extend(targets(record.data))
    dkim_resolved = sum(bool(target_family(target, "TXT")) for target in ses_cnames)
    mx_targets = {fqdn(item.exchange.to_text()) for item in apex_mx.data}
    if mail_mx:
        mx_targets.update(fqdn(item.exchange.to_text()) for item in mail_mx.data)
    resolved = sum(bool(target_family(target, "A")) for target in mx_targets)
    signing = aws("route53", "get-dnssec", "--hosted-zone-id", ZONES[zone.name])["Status"]["ServeSignature"]
    print(f"- Route 53 DNSSEC signing status is {'NOT_SIGNING' if signing == 'NOT_SIGNING' else 'other'}.")
    print(f"- SES eu-west-1 verified sending **{bool(identity.get('VerifiedForSendingStatus'))}**, "
          f"DKIM **{status(identity.get('DkimAttributes', {}).get('Status'))}**, "
          f"custom MAIL FROM **{status(attributes.get('MailFromDomainStatus'))}**.")
    print(f"- Apex MX values **{len(apex_mx.data)}**, custom MAIL FROM MX values "
          f"**{len(mail_mx.data) if mail_mx else 0}**, SPF strings at apex / MAIL FROM "
          f"**{apex_spf}/{spf_count}**, "
          f"DMARC values **{len(dmarc.data) if dmarc else 0}**, DKIM RRsets **{dkim_count}**. "
          f"MX target IPv4 resolution **{resolved}/{len(mx_targets)}**. "
          f"SES DKIM target TXT resolution **{dkim_resolved}/{len(ses_cnames)}**.")


def report(zone):
    delegation(zone)
    replica, rows, failures = live_check(zone)
    print(f"## {zone.name[:-1]}\n")
    print(f"- Parent delegation matches the {len(zone.servers)} Route 53 authorities on "
          f"all {len(zone.parent)} discovered TLD servers.")
    print(f"- Parent DS values **{zone.parent_ds_count}** on all tested TLD servers. "
          "Empty DS answers included parent SOA and DNSSEC denial records.")
    print(f"- Route 53 contains **{len(zone.records)} RRsets**. Live checks reported **{failures} errors**.")
    mail_evidence(zone)
    print("\n| Owner | Type | TTL | Values | Live NS | Result |")
    print("|---|---|---:|---:|---:|---|")
    for owner, kind, ttl, count, seen, result in rows:
        print(f"| `{owner}` | {kind} | {ttl} | {count} | {seen}/{len(zone.servers)} | {result} |")
    print()
    if failures or len(replica) != len(zone.records):
        raise CheckError(f"{zone.name} live DNS parity failed; replica not started")
    return replica


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("check", "serve", "cloudflare-plan", "cloudflare-diff", "cloudflare-import"))
    parser.add_argument("--port", type=int, default=0, help="loopback port, or 0 for an ephemeral port")
    args = parser.parse_args()
    if aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
        raise CheckError("AWS main account identity mismatch")
    with ThreadPoolExecutor(max_workers=2) as pool:
        zones = list(pool.map(source_zone, ZONES))
    print("# Main public DNS parity evidence\n")
    print(f"UTC run **{datetime.now(timezone.utc).isoformat(timespec='seconds')}**. "
          f"Route 53 account **{ACCOUNT}**. Record payloads omitted.\n")
    records = {zone.name: report(zone) for zone in zones}
    with local_authority(records, args.port) as port:
        for zone, replica in records.items():
            check_replica(zone, replica, port)
            print(f"- {zone} loopback authority matched all **{len(replica)} RRsets** over UDP and TCP.")
        if args.command == "serve":
            print(f"Serving on 127.0.0.1:{port} over UDP and TCP. Stop with Ctrl+C.", flush=True)
            Event().wait()
    if args.command == "cloudflare-plan":
        from cloudflare_stage import offline_plan
        offline_plan(zones, records)
    elif args.command.startswith("cloudflare-"):
        from cloudflare_stage import run
        return run(zones, records, apply=args.command == "cloudflare-import")
    return 0
