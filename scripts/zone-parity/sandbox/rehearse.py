#!/usr/bin/env python3
"""Read-only sandbox DNS inventory and private authoritative rehearsal."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from dataclasses import replace
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import resource
import socketserver
import subprocess
import sys
from threading import Thread

import dns.exception
import dns.flags
import dns.message
import dns.query
import dns.rcode
import dns.resolver
import dns.rrset

# Parent library remains usable both in the repository and a streamed code bundle.
sys.path.append(str(Path(__file__).resolve().parents[1]))
from zone_parity import (  # noqa: E402
    Authority, CheckError, Record, TCPHandler, UDPHandler, authoritative,
    fqdn, ipv4, parse, query, rrset, targets, wires,
)

ACCOUNT = "817685572750"
ZONES = {
    "aisl.click.": "Z06992922NBRPVM46V95U",
    "pocketshell.io.": "Z041067223717ASYGLOOD",
    "dtcdev.click.": "Z05963572WVWFHDQZH5NE",
}
NS_ZONE = "datatalks.club."
CANDIDATE_NS = ("ns1.datatalks.club.", "ns2.datatalks.club.")
ALIAS_SERVICES = {
    "Z2FDTNDATAQYW2": ("CloudFront", ".cloudfront.net."),
    "ZLY8HYME6SFDD": ("API Gateway", ".amazonaws.com."),
    "Z1UJRXOUMOOFQ8": ("API Gateway", ".amazonaws.com."),
}
SOURCE_TYPES = {"A", "AAAA", "CNAME", "MX", "NS", "SOA", "TXT", "CAA", "SRV"}


def no_swap():
    if len(Path("/proc/swaps").read_text().splitlines()) <= 1:
        return
    cgroup = next(line[3:] for line in Path("/proc/self/cgroup").read_text().splitlines() if line.startswith("0::"))
    root = Path("/sys/fs/cgroup")
    current = root / cgroup.lstrip("/")
    for path in (current, *current.parents):
        if path == root.parent:
            break
        limit = path / "memory.swap.max"
        if limit.is_file() and limit.read_text().strip() == "0":
            return
    raise CheckError("Swap is enabled; run in a scope with MemorySwapMax=0 before reading zones")


def aws(*args):
    # This rehearsal only reads the three pinned public zones. Never reconcile
    # a snapshot back to Route 53, even if a live record changes mid-run.
    if args != ("sts", "get-caller-identity") and not (
        len(args) == 4 and args[0] == "route53"
        and (args[1], args[2]) in {
            ("get-hosted-zone", "--id"),
            ("get-dnssec", "--hosted-zone-id"),
            ("list-resource-record-sets", "--hosted-zone-id"),
        }
        and args[3] in ZONES.values()
    ):
        raise CheckError("Outside read-only sandbox DNS inventory")
    result = subprocess.run(
        ["aws", "--output", "json", *args], capture_output=True, timeout=90,
        env={**os.environ, "AWS_PAGER": ""},
    )
    if result.returncode:
        raise CheckError(f"AWS {args[0]} {args[1]} failed (exit {result.returncode})")
    return json.loads(result.stdout)


def get_zone(apex):
    zone_id = ZONES[apex]
    description = aws("route53", "get-hosted-zone", "--id", zone_id)
    hosted = description["HostedZone"]
    if fqdn(hosted["Name"]) != apex or hosted["Config"]["PrivateZone"]:
        raise CheckError(f"{apex} source is not the expected public zone")
    rows = aws("route53", "list-resource-record-sets", "--hosted-zone-id", zone_id)["ResourceRecordSets"]
    if len(rows) != hosted["ResourceRecordSetCount"]:
        raise CheckError(f"{apex} source record count changed during inventory")
    records, aliases = {}, {}
    for row in rows:
        owner, kind = fqdn(row["Name"]), row["Type"]
        key = (owner, kind)
        if (
            row.keys() - {"Name", "Type", "AliasTarget", "TTL", "ResourceRecords"}
            or kind not in SOURCE_TYPES or key in records or owner.startswith("*.")
            or not dns.name.from_text(owner).is_subdomain(dns.name.from_text(apex))
            or (kind in {"NS", "SOA"} and owner != apex)
        ):
            raise CheckError(f"{apex} contains a record policy or type outside this rehearsal")
        alias = row.get("AliasTarget")
        if alias:
            service = ALIAS_SERVICES.get(alias["HostedZoneId"])
            target = fqdn(alias["DNSName"])
            if not service or not target.endswith(service[1]) or alias["EvaluateTargetHealth"] or kind not in {"A", "AAAA"}:
                raise CheckError(f"{apex} contains an unsupported alias")
            records[key] = Record(owner, kind, None, (), target)
            aliases[key] = service[0]
        else:
            data = tuple(parse(kind, item["Value"]) for item in row["ResourceRecords"])
            records[key] = Record(owner, kind, row["TTL"], data)
    servers = {fqdn(it) for it in description["DelegationSet"]["NameServers"]}
    if len(servers) != 4 or servers != targets(records[apex, "NS"].data):
        raise CheckError(f"{apex} hosted zone and apex NS disagree")
    return records, aliases, tuple(sorted(servers))


def canonical_inventory(records):
    return {key: (row.ttl, row.target, wires(row.data)) for key, row in records.items()}


def retry_query(address, owner, kind, **kwargs):
    for attempt in range(2):
        try:
            return query(address, owner, kind, **kwargs)
        except dns.exception.Timeout:
            if attempt:
                raise


def public_resolve(owner, kind, resolver_ip=None):
    resolver = dns.resolver.Resolver(configure=resolver_ip is None)
    if resolver_ip:
        resolver.nameservers = [resolver_ip]
    return resolver.resolve(owner, kind, raise_on_no_answer=False, lifetime=5).rrset


def validate_ds_absence(name, resolver_ip):
    result = subprocess.run(
        ["delv", "@" + resolver_ip, name, "DS", "+nosplit"],
        capture_output=True, timeout=15, text=True, env={**os.environ, "LC_ALL": "C"},
    )
    # delv returns zero for some DNS failures, so require its explicit validation result.
    return result.returncode == 0 and "; negative response, fully validated" in result.stdout and "$NXRRSET" in result.stdout


def delegation(apex, servers, validating_resolver):
    parent = dns.name.from_text(apex).parent().to_text()
    parent_names = targets(public_resolve(parent, "NS"))
    if not parent_names:
        raise CheckError(f"{apex} TLD nameserver discovery failed")

    def probe(server):
        address = ipv4(server)
        referral = retry_query(address, apex, "NS")
        ns = rrset(referral, apex, "NS", ("authority", "answer"))
        ds = retry_query(address, apex, "DS", dnssec=True)
        if referral.rcode() != dns.rcode.NOERROR or targets(ns) != set(servers) or not authoritative(ds):
            raise CheckError(f"{apex} parent referral or DS response disagrees")
        proof_types = {dns.rdatatype.to_text(rr.rdtype) for rr in ds.authority}
        soa = rrset(ds, parent, "SOA", ("authority",))
        if (rrset(ds, apex, "DS") is not None or not soa
                or not {"NSEC", "NSEC3"} & proof_types or "RRSIG" not in proof_types):
            raise CheckError(f"{apex} expected signed parent DS denial; review the live state")
        return ns.ttl, soa.ttl

    with ThreadPoolExecutor(max_workers=16) as pool:
        ttls = list(pool.map(probe, sorted(parent_names)))
    if not validate_ds_absence(apex, validating_resolver):
        raise CheckError(f"{apex} root-anchored DS denial validation failed")
    return tuple(sorted(parent_names)), max(t[0] for t in ttls), max(t[1] for t in ttls)


def rollover_names():
    live_ns = targets(public_resolve(NS_ZONE, "NS"))
    for name in CANDIDATE_NS:
        for authority in live_ns:
            address = ipv4(authority)
            for kind in ("A", "AAAA", "CNAME"):
                reply = retry_query(address, name, kind)
                if reply.rcode() != dns.rcode.NXDOMAIN or not reply.flags & dns.flags.AA or reply.answer:
                    raise CheckError("A proposed out-of-bailiwick authority name is in use")
    if len(live_ns) < 2:
        raise CheckError("Out-of-bailiwick name availability was not established")
    print(f"- Proposed `{CANDIDATE_NS[0]}` and `{CANDIDATE_NS[1]}` returned authoritative NXDOMAIN "
          f"for A, AAAA and CNAME on all {len(live_ns)} current naming-zone authorities.")


def is_nodata(reply, apex):
    return authoritative(reply) and not reply.answer and bool(rrset(reply, apex, "SOA", ("authority",)))


def alias_check(apex, record, replies):
    exact = [rrset(reply, record.owner, record.kind) for reply in replies]
    has_data = all(authoritative(reply) and item for reply, item in zip(replies, exact, strict=True))
    is_empty = all(is_nodata(reply, apex) for reply in replies)
    if not has_data and not is_empty:
        raise CheckError(f"{apex} alias answers disagree or are not authoritative")
    expected = public_resolve(record.target, record.kind)
    if bool(expected) != bool(has_data):
        raise CheckError(f"{apex} alias and its configured target disagree on address-family availability")
    if is_empty:
        ttls = [rrset(reply, apex, "SOA", ("authority",)).ttl for reply in replies]
        return replace(record, ttl=max(ttls)), f"NODATA at alias and target, negative TTL {min(ttls)}–{max(ttls)}s"
    selected = max(exact, key=lambda answer: answer.ttl)
    overlaps = any(wires(answer) & wires(expected) for answer in exact)
    ttls = [answer.ttl for answer in exact]
    return replace(record, ttl=selected.ttl, data=tuple(selected)), (
        f"target address overlap {'seen' if overlaps else 'unseen in this vantage'}, TTL {min(ttls)}–{max(ttls)}s"
    )


def baseline_check(apex, records, aliases, servers):
    addresses = {server: ipv4(server) for server in servers}
    probes = {(apex, kind) for kind in ("DNSKEY", "CAA") if (apex, kind) not in records}
    for owner, _ in aliases:
        probes.update((owner, kind) for kind in ("A", "AAAA", "CNAME") if (owner, kind) not in records)

    def verify(key, record):
        try:
            replies = [retry_query(address, *key, dnssec=key[1] == "DNSKEY") for address in addresses.values()]
            if record is None:
                if not all(is_nodata(reply, apex) for reply in replies):
                    raise CheckError(f"{apex} expected authoritative NODATA")
                return None, "authoritative NODATA"
            if record.target:
                sampled, detail = alias_check(apex, record, replies)
                if record.kind == "A" and (record.owner, "AAAA") not in records:
                    ipv6 = public_resolve(record.target, "AAAA")
                    detail += f"; A-only owner, target AAAA {'present' if ipv6 else 'absent'}"
                return sampled, f"{aliases[key]} alias, {detail}"
            for reply in replies:
                actual = rrset(reply, *key)
                if not authoritative(reply) or not actual or actual.ttl != record.ttl or wires(actual) != wires(record.data):
                    raise CheckError(f"{apex} static RRset RDATA or TTL mismatch")
            return record, "exact RDATA and TTL"
        except (CheckError, dns.exception.DNSException) as error:
            reason = str(error) if isinstance(error, CheckError) else type(error).__name__
            return None, f"ERROR {reason}"

    owners = {name: index for index, name in enumerate(sorted({owner for owner, _ in records}), 1)}
    checks = [(key, records.get(key)) for key in sorted(set(records) | probes)]
    replica, failures = {}, 0
    print("| Owner ID | Type | Values | TTL | Public result |\n|---|---|---:|---:|---|")
    with ThreadPoolExecutor(max_workers=24) as pool:
        results = pool.map(lambda row: verify(*row), checks)
        for ((owner, kind), source), (record, detail) in zip(checks, results, strict=True):
            owner_id = "apex" if owner == apex else f"owner-{owners[owner]:02d}"
            print(f"| {owner_id} | {kind} | {len(record.data) if record else 0} | "
                  f"{record.ttl if record else '—'} | {detail} |")
            failures += detail.startswith("ERROR")
            if source and record:
                replica[owner, kind] = record
    print()
    if failures or len(replica) != len(records):
        raise CheckError(f"{apex} public parity failed on {failures} checks")
    return replica, tuple(sorted(probes))


def new_view(copies):
    updated = {}
    for apex, records in copies.items():
        updated[apex] = records.copy()
        ns, soa = records[apex, "NS"], records[apex, "SOA"]
        updated[apex][apex, "NS"] = replace(ns, data=tuple(parse("NS", name) for name in CANDIDATE_NS))
        updated[apex][apex, "SOA"] = replace(
            soa, data=(soa.data[0].replace(mname=dns.name.from_text(CANDIDATE_NS[0])),),
        )
    naming = [
        Record(NS_ZONE, "NS", 60, tuple(parse("NS", name) for name in CANDIDATE_NS)),
        Record(NS_ZONE, "SOA", 60, (parse("SOA", f"{CANDIDATE_NS[0]} hostmaster.{NS_ZONE} 1 60 60 86400 60"),)),
        *(Record(name, "A", 60, (parse("A", "127.0.0.1"),)) for name in CANDIDATE_NS),
    ]
    updated[NS_ZONE] = {(r.owner, r.kind): r for r in naming}
    return updated


class SandboxAuthority(Authority):
    """Keep nodes for configured Route 53 aliases that currently return NODATA."""
    def __init__(self, copies):
        self.zones = {
            apex: ({key: row for key, row in records.items() if row.data}, self.node_names(apex, records))
            for apex, records in copies.items()
        }


@contextmanager
def listen(instance):
    with socketserver.TCPServer(("127.0.0.1", 0), TCPHandler) as tcp:
        port = tcp.server_address[1]
        if port < 1024:
            raise CheckError("Non-high port selected for rehearsal")
        with socketserver.UDPServer(("127.0.0.1", port), UDPHandler) as udp:
            with ExitStack() as cleanup:
                for server in (tcp, udp):
                    server.authority = instance
                    thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
                    thread.start()
                    cleanup.callback(thread.join)
                    cleanup.callback(server.shutdown)
                yield port


class PrivateParent:
    """Emits private NS referrals to the baseline or candidate names only."""
    def __init__(self, view):
        self.view = view

    def reply(self, packet, tcp=False):
        request = dns.message.from_wire(packet)
        response = dns.message.make_response(request)
        question = request.question[0] if len(request.question) == 1 else None
        if question is not None and question.rdtype == dns.rdatatype.NS and question.rdclass == dns.rdataclass.IN:
            apex = fqdn(question.name.to_text())
            if apex in self.view:
                record = self.view[apex][apex, "NS"]
                response.authority.append(dns.rrset.from_rdata_list(apex, record.ttl, record.data))
                return response.to_wire()
        response.set_rcode(dns.rcode.REFUSED)
        return response.to_wire()


def loopback_query(owner, kind, port, tcp):
    request = dns.message.make_query(owner, kind, payload=1232)
    request.flags &= ~dns.flags.RD
    transport = dns.query.tcp if tcp else dns.query.udp
    return transport(request, "127.0.0.1", port=port, timeout=4)


def private_referrals(copies, port):
    referrals = {}
    for apex in copies.keys() & ZONES.keys():
        expected = copies[apex][apex, "NS"]
        for tcp in (False, True):
            answer = loopback_query(apex, "NS", port, tcp)
            ns = rrset(answer, apex, "NS", ("authority",))
            if (
                answer.rcode() != dns.rcode.NOERROR or answer.flags & (dns.flags.AA | dns.flags.RA)
                or answer.answer or not ns or ns.ttl != expected.ttl or wires(ns) != wires(expected.data)
            ):
                raise CheckError(f"{apex} private referral does not match the selected view")
            referrals[apex] = targets(ns)
    return referrals


def check_view(copies, negatives, port):
    count = 0
    for apex, records in copies.items():
        for tcp in (False, True):
            for (owner, kind), record in records.items():
                answer = loopback_query(owner, kind, port, tcp)
                if record.data:
                    data = rrset(answer, owner, kind)
                    good = authoritative(answer) and data and data.ttl == record.ttl and wires(data) == wires(record.data)
                else:
                    soa = rrset(answer, apex, "SOA", ("authority",))
                    good = is_nodata(answer, apex) and soa.ttl == record.ttl
                if not good or answer.flags & dns.flags.RA:
                    raise CheckError(f"{apex} loopback answer mismatch")
                count += 1
            for owner, kind in negatives.get(apex, ()):
                answer = loopback_query(owner, kind, port, tcp)
                if not is_nodata(answer, apex):
                    raise CheckError(f"{apex} loopback negative answer mismatch")
                count += 1
    for kind in ("A", "AXFR"):
        owner = "outside.invalid." if kind == "A" else next(iter(copies))
        answer = loopback_query(owner, kind, port, tcp=False)
        if answer.rcode() != dns.rcode.REFUSED:
            raise CheckError("Loopback authority failed the recursion or zone-transfer fence")
    return count


def rehearse(copies, negatives, listeners):
    candidate = new_view(copies)
    parent = PrivateParent(copies)
    with ExitStack() as stack:
        parent_port = stack.enter_context(listen(parent))
        baseline_ports = [stack.enter_context(listen(SandboxAuthority(copies))) for _ in range(listeners)]
        candidate_ports = [stack.enter_context(listen(SandboxAuthority(candidate))) for _ in range(listeners)]
        original_referrals = private_referrals(copies, parent_port)
        baseline = sum(check_view(copies, negatives, port) for port in baseline_ports)
        parent.view = candidate
        cached_referrals = private_referrals(candidate, parent_port)
        cutover = sum(check_view(candidate, negatives, port) for port in candidate_ports)
        parent.view = copies
        rolled_back = private_referrals(copies, parent_port)
        if rolled_back != original_referrals or any(rolled_back[apex] & names for apex, names in cached_referrals.items()):
            raise CheckError("Private parent rollback did not restore the original referrals")
        rollback = sum(check_view(copies, negatives, port) for port in baseline_ports)
        overlap = sum(check_view(candidate, negatives, port) for port in candidate_ports)
        return baseline, cutover, rollback, overlap


def run(validating_resolver, remote_hosts):
    no_swap()
    if aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
        raise CheckError("Default AWS caller is not the sandbox account")
    print("# Sandbox authoritative DNS rehearsal\n")
    print(f"UTC **{datetime.now(timezone.utc).isoformat(timespec='seconds')}**. Default AWS account **{ACCOUNT}**. "
          "No-swap guard passed. Non-apex owners use per-zone ordinals. DNS payloads omitted.\n")
    copies, negatives, parents, inventories = {}, {}, {}, {}
    rollover_names()
    with ThreadPoolExecutor(max_workers=3) as pool:
        for apex, (records, aliases, servers) in zip(ZONES, pool.map(get_zone, ZONES), strict=True):
            authority_status = aws("route53", "get-dnssec", "--hosted-zone-id", ZONES[apex])["Status"]["ServeSignature"]
            if authority_status != "NOT_SIGNING":
                raise CheckError(f"{apex} Route 53 is signing; unsigned rehearsal cannot represent the signed state")
            inventories[apex] = (records, aliases, servers)
            parents[apex] = delegation(apex, servers, validating_resolver)
            parent_names, ns_ttl, ds_ttl = parents[apex]
            print(f"\n## {apex[:-1]}\n")
            print(f"- Source **{len(records)} RRsets**, including **{len(aliases)} aliases**, on all four Route 53 authorities.")
            print(f"- Parent referral matched Route 53 on **{len(parent_names)} authorities**. "
                  f"NS TTL maximum **{ns_ttl}s**. Signed DS NODATA, negative TTL maximum **{ds_ttl}s**. "
                  "BIND delv validated the parent denial to its root trust anchor. Route 53 is unsigned.")
            print("- Current authorities `" + "`, `".join(servers) + "`.\n")
            copies[apex], negatives[apex] = baseline_check(apex, records, aliases, servers)
    print("## Private authority selection and rollback\n")
    values = rehearse(copies, negatives, listeners=2)
    print(f"- The private parent returned the original, candidate and restored NS referrals over UDP and TCP. "
          f"Two loopback authorities per view passed baseline **{values[0]}**, "
          f"cutover **{values[1]}**, rollback **{values[2]}** and stale candidate selections **{values[3]}**.")
    if remote_hosts:
        from remote import run_remote
        run_remote(copies, negatives, remote_hosts)
    else:
        print("- Contabo rehearsal was not run. It requires operator coordination for temporary listeners.")
    with ThreadPoolExecutor(max_workers=3) as pool:
        for apex, (current, aliases, servers) in zip(ZONES, pool.map(get_zone, ZONES), strict=True):
            original, original_aliases, original_servers = inventories[apex]
            if (canonical_inventory(current) != canonical_inventory(original)
                    or aliases != original_aliases or servers != original_servers):
                raise CheckError(f"{apex} Route 53 inventory changed during rehearsal; rerun")
            if delegation(apex, servers, validating_resolver)[0] != parents[apex][0]:
                raise CheckError(f"{apex} parent nameserver set changed during rehearsal")
            for server in servers:
                reply = retry_query(ipv4(server), apex, "NS")
                if not authoritative(reply) or targets(rrset(reply, apex, "NS")) != set(servers):
                    raise CheckError(f"{apex} live child apex NS changed during rehearsal")
    print("- Postflight confirmed the same Route 53 inventory, live parent referral, signed DS denial and child apex NS.")
    print("- Temporary listeners closed. No AWS write or registrar action was used.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validating-resolver", default="1.1.1.1", help="DNS transport for local BIND delv validation")
    parser.add_argument("--authorized-ssh-host", action="append", default=[], metavar="HOST")
    options = parser.parse_args()
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    run(options.validating_resolver, options.authorized_ssh_host)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except CheckError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:
        raise SystemExit(f"Sandbox rehearsal failed ({type(error).__name__}); response omitted") from None
