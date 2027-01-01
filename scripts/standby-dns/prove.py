"""External read-only verification against the AWS inventory and both public servers."""

import datetime
import dns.rcode
import dns.zone
import subprocess
from standby import (
    NS,
    ZONE,
    answer,
    aws_records,
    ipaddress,
    json,
    owner,
    require,
    verify,
)


def audit():
    def aws(*args):
        return json.loads(
            subprocess.check_output(
                ["aws", "--profile", "main", "--output", "json", *args]
            )
        )

    require(
        aws("sts", "get-caller-identity")["Account"] == "387546586013",
        "wrong AWS account",
    )
    rows = aws(
        "route53",
        "list-resource-record-sets",
        "--hosted-zone-id",
        "Z0281242PI0PE0H5MGDA",
    )["ResourceRecordSets"]
    aliases = {(owner(r["Name"]), r["Type"]) for r in rows if "AliasTarget" in r}
    records = aws_records(rows)
    print(datetime.datetime.now(datetime.timezone.utc).isoformat())
    print(
        len(records) - len(aliases), "static sets,", len(aliases), "dynamic alias sets"
    )
    for ip in NS.values():
        soa = answer(ip, ZONE, "SOA")
        serial = int(next(iter(soa[1])).split()[2])
        local = dict(records)
        for key in sorted(aliases):
            a = answer(ip, *key, True)
            require(
                a[0] == 60
                and len(a[1]) == len(records[key][1])
                and all(ipaddress.ip_address(v).is_global for v in a[1]),
                "alias family or size",
            )
            local[key] = a
        verify(ip, local, serial)
        for kind, n in [("A", "example.org."), ("AXFR", ZONE)]:
            q = dns.message.make_query(n, kind)
            r = dns.query.tcp(q, ip, timeout=5)
            require(
                r.rcode() in (dns.rcode.REFUSED, dns.rcode.NOTAUTH)
                and not r.flags & dns.flags.RA
                and not r.answer,
                "unexpected service",
            )
        for tcp in (False, True):
            q = dns.message.make_query("standby-negative-check." + ZONE, "A")
            r = (dns.query.tcp if tcp else dns.query.udp)(q, ip, timeout=5)
            require(
                r.rcode() == dns.rcode.NXDOMAIN and r.flags & dns.flags.AA,
                "negative answer",
            )
        print(
            ip,
            "PASS exact static TTL and content, NS/SOA, dynamic family/count only, recursion and AXFR refused, authoritative NXDOMAIN",
        )


if __name__ == "__main__":
    audit()
