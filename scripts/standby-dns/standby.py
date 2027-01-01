"""Independent, authoritative-only datatalks.club replicas. No provider writes."""

import argparse
import concurrent.futures
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

import dns.flags
import dns.message
import dns.name
import dns.query
import dns.rdata
import dns.rdatatype
from urllib.request import build_opener, HTTPRedirectHandler, Request

ZONE = "datatalks.club."
NS = {"ns1." + ZONE: "169.58.124.141", "ns2." + ZONE: "161.97.85.10"}
ORIGIN = "161.97.85.10"
WEB = {ZONE, "www." + ZONE}
BASE = Path("/etc/dtc-dns")
FILE = Path("/etc/nsd/datatalks.club.zone")
KINDS = {"A", "AAAA", "CNAME", "TXT", "MX", "CAA", "SRV"}
AWS = [
    "ns-315.awsdns-39.com.",
    "ns-571.awsdns-07.net.",
    "ns-1149.awsdns-15.org.",
    "ns-1990.awsdns-56.co.uk.",
]


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def owner(name):
    n = dns.name.from_text(name).canonicalize()
    require(n.is_subdomain(dns.name.from_text(ZONE)), "foreign owner")
    return n.to_text()


def parse(kind, value):
    require(kind in KINDS | {"NS", "SOA"}, "unsupported record type")
    require("\n" not in value and "\r" not in value, "invalid presentation")
    return dns.rdata.from_text(
        1, dns.rdatatype.from_text(kind), value, origin=dns.name.root, relativize=False
    ).to_text()


def put(records, name, kind, ttl, value):
    key = (owner(name), kind)
    require(
        isinstance(ttl, int) and 1 <= ttl <= 86400 and kind in KINDS,
        "unsupported record",
    )
    group = records.setdefault(key, (ttl, set()))
    require(group[0] == ttl, "mixed TTL")
    group[1].add(parse(kind, value))


def validate(records):
    for name, address in {**NS, **{n: ORIGIN for n in WEB}}.items():
        require(
            records.get((name, "A"), (0, None))[1] == {address}
            and (name, "AAAA") not in records,
            "unexpected website or glue address",
        )
    for key in [
        (ZONE, "MX"),
        (ZONE, "TXT"),
        ("_dmarc." + ZONE, "TXT"),
        ("mail." + ZONE, "MX"),
    ]:
        require(key in records, "missing mail RRset")
    require(len(records) >= 45, "partial zone")
    for n, k in records:
        if k == "CNAME":
            require(
                n != ZONE and sum(name == n for name, _ in records) == 1,
                "CNAME conflict",
            )
    return records


def answer(ip, n, k, tcp=False):
    q = dns.message.make_query(n, k, payload=1232)
    q.flags &= ~dns.flags.RD
    r = dns.query.tcp(q, ip, timeout=4) if tcp else dns.query.udp(q, ip, timeout=4)
    require(
        r.rcode() == 0
        and r.flags & dns.flags.AA
        and not r.flags & (dns.flags.TC | dns.flags.RA),
        "missing authoritative answer",
    )
    rr = next(
        x
        for x in r.answer
        if x.name == dns.name.from_text(n) and x.rdtype == dns.rdatatype.from_text(k)
    )
    return rr.ttl, {x.to_text() for x in rr}


def edge_set(values):
    # CloudFront varies the fourth hextet even on consecutive authoritative
    # queries. Compare the rest of each address, never synthesize an address.
    def key(v):
        raw = ipaddress.ip_address(v).packed
        return raw[:6] + raw[8:] if len(raw) == 16 else raw

    return sorted(map(key, values))


def aws_records(rows):
    import socket

    records = {}
    aliases = []
    for row in rows:
        n, k = owner(row["Name"]), row["Type"]
        require(
            not set(row) - {"Name", "Type", "TTL", "AliasTarget", "ResourceRecords"},
            "routing policy",
        )
        if n == ZONE and k in {"NS", "SOA"}:
            continue
        if "AliasTarget" in row:
            a = row["AliasTarget"]
            require(
                a["HostedZoneId"] == "Z2FDTNDATAQYW2"
                and not a["EvaluateTargetHealth"]
                and k in ("A", "AAAA")
                and a["DNSName"].endswith(".cloudfront.net."),
                "unsupported alias",
            )
            aliases.append((n, k))
        else:
            for v in row["ResourceRecords"]:
                put(records, n, k, row["TTL"], v["Value"])
    require(len(aliases) == 7, "review changed alias inventory")
    servers = [socket.gethostbyname(ns) for ns in AWS]

    def collect(key):
        n, k = key
        samples = []
        for ip in servers:
            try:
                values = answer(ip, n, k, True)[1]
            except Exception:
                continue
            require(
                all(ipaddress.ip_address(x).is_global for x in values),
                "nonpublic alias",
            )
            if edge_set(values) in samples:
                return n, k, values
            samples.append(edge_set(values))
        raise ValueError("no agreement between Route 53 alias answers")

    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for n, k, values in pool.map(collect, aliases):
            for value in values:
                put(records, n, k, 60, value)
    return validate(records)


def cf_records(rows):
    records = {}
    for row in rows:
        n, k = owner(row["name"]), row["type"]
        proxied = row.get("proxied", False)
        require(not proxied or (n in WEB and k == "A"), "unapproved proxy")
        ttl = 60 if proxied else row["ttl"]
        v = row.get("content", "")
        if k == "MX":
            v = str(int(row["priority"])) + " " + v
        if k == "CAA":
            d = row["data"]
            v = f"{int(d['flags'])} {d['tag']} " + json.dumps(d["value"])
        if k == "SRV":
            d = row["data"]
            v = " ".join(
                str(d[field]) for field in ("priority", "weight", "port", "target")
            )
        if k == "TXT":
            require(
                v.startswith('"') and v.endswith('"'), "ambiguous TXT representation"
            )
        put(records, n, k, ttl, v)
    return validate(records)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def fetch(url, token):
    request = Request(url, headers={"Authorization": "Bearer " + token})
    with build_opener(NoRedirect()).open(request, timeout=15) as result:
        require(result.status == 200, "Cloudflare unavailable")
        return json.load(result)


def cloudflare():
    zid = (BASE / "zone-id").read_text().strip()
    require(re.fullmatch("[0-9a-f]{32}", zid), "bad zone ID")
    token = (BASE / "token").read_text().strip()

    def get(path):
        j = fetch("https://api.cloudflare.com/client/v4/zones/" + zid + path, token)
        require(
            j["success"] and j.get("result_info", {}).get("total_pages", 1) <= 1,
            "incomplete API response",
        )
        return j

    z = get("")["result"]
    require(
        z["name"] == ZONE[:-1]
        and z["type"] == "full"
        and z["status"] in ("pending", "active")
        and z["plan"]["price"] == 0
        and z["plan"]["legacy_id"] == "free",
        "wrong zone or plan",
    )
    j = get("/dns_records?per_page=500")
    require(
        len(j["result"]) == j["result_info"]["total_count"], "incomplete record list"
    )
    return cf_records(j["result"])


def render(records):
    lines = [f"{ZONE} 300 IN NS {n}" for n in NS]
    for (n, k), (ttl, values) in sorted(records.items()):
        lines.extend(f"{n} {ttl} IN {k} {v}" for v in sorted(values))
    return "\n".join(lines) + "\n"


def verify(ip, records, serial, rotating=()):
    expected = dict(records)
    expected[ZONE, "NS"] = (300, set(NS))
    expected[ZONE, "SOA"] = (
        300,
        {f"ns1.{ZONE} hostmaster.{ZONE} {serial} 300 120 1209600 60"},
    )

    def compare(key):
        for tcp in (False, True):
            observed = answer(ip, *key, tcp)
            if key in rotating:
                require(
                    observed[0] == expected[key][0]
                    and edge_set(observed[1]) == edge_set(expected[key][1]),
                    "alias mismatch",
                )
            else:
                require(observed == expected[key], "wire mismatch " + key[1])

    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        list(pool.map(compare, expected))
    print(ip, len(expected), "RRsets verified UDP + TCP, serial", serial, flush=True)


def atomic(data):
    with tempfile.NamedTemporaryFile(dir=FILE.parent, delete=False) as out:
        path = Path(out.name)
        out.write(data)
        out.flush()
        os.fsync(out.fileno())
    try:
        os.chmod(path, 0o644)
        subprocess.run(
            ["/usr/sbin/nsd-checkzone", ZONE, path], check=True, capture_output=True
        )
        os.replace(path, FILE)
    finally:
        path.unlink(missing_ok=True)


def publish(records, ip, initial=False):
    old = FILE.read_bytes() if FILE.exists() else None
    require(bool(old) != initial, "wrong installation state")
    serial = int(old.split()[6]) if old else 0
    body = render(records)
    if old and old.decode().partition("\n")[2] == body:
        verify(ip, records, serial)
        return
    serial = max(serial + 1, int(time.time()))
    soa = (
        f"{ZONE} 300 IN SOA ns1.{ZONE} hostmaster.{ZONE} {serial} 300 120 1209600 60\n"
    )
    atomic((soa + body).encode())
    if initial:
        return
    try:
        subprocess.run(["systemctl", "reload", "nsd"], check=True)
        for _ in range(30):
            time.sleep(0.25)
            if str(serial) in next(iter(answer(ip, ZONE, "SOA")[1])).split():
                break
        verify(ip, records, serial)
    except BaseException:
        atomic(old)
        subprocess.run(["systemctl", "reload", "nsd"], check=True)
        raise


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--initial", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--require-cloudflare", action="store_true")
    args = parser.parse_args()
    with (BASE / "sync.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ip = (BASE / "address").read_text().strip()
        require(ip in NS.values(), "invalid local IP")
        rotating = set()
        if (BASE / "zone-id").exists():
            records = cloudflare()
            print("source Cloudflare")
        else:
            require(not args.require_cloudflare, "Cloudflare sync not configured")
            rows = json.loads((BASE / "route53.json").read_text())
            rotating = {
                (owner(r["Name"]), r["Type"]) for r in rows if "AliasTarget" in r
            }
            records = aws_records(rows)
            print("source Route 53 inventory with live alias refresh")
        if args.check:
            verify(ip, records, int(FILE.read_bytes().split()[6]), rotating)
        else:
            publish(records, ip, args.initial)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        sys.exit(
            "DNS sync failed: "
            + type(e).__name__
            + (" " + str(e) if type(e) is ValueError else "")
        )
