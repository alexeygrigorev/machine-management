"""Fixed-rate, read-only snapshot qualification. No redirects or configurable target."""

import argparse
import collections
import concurrent.futures
import http.client
import ipaddress
import json
import math
import subprocess
import threading
import time

HOST = "website-edge-canary.161.97.85.10.sslip.io"
ROUTES = [
    "/",
    "/about",
    "/favicon.ico",
    "/?utm_source=rehearsal",
    "/sitemap.xml",
    "/static/core/css/design-system.37c57cb2f8b8.css",
    "/_canary/dynamic",
    "/?preview=fixture",
    "/about",
    "/",
]
LOCAL = threading.local()


def private_target():
    name = "website-edge-canary-waf-1"
    template = '{{with index .NetworkSettings.Networks "website-edge-canary_inspection"}}{{.IPAddress}}{{end}}'
    address = subprocess.check_output(
        ["docker", "inspect", "--format", template, name], text=True
    ).strip()
    if not ipaddress.ip_address(address).is_private:
        raise RuntimeError("expected private WAF network")
    return address


def get(path, target):
    if not hasattr(LOCAL, "conn"):
        LOCAL.conn = (
            http.client.HTTPConnection(target, 8080, timeout=4)
            if target
            else http.client.HTTPSConnection(HOST, timeout=5)
        )
    conn = LOCAL.conn
    start = time.monotonic()
    conn.request(
        "GET", path, headers={"Host": HOST, "User-Agent": "DTC-Stage-Qualification/1"}
    )
    response = conn.getresponse()
    cache = response.getheader("X-Website-Canary-Cache")
    body = response.read(2097153)
    if response.status != 200 or not body or len(body) > 2097152:
        raise RuntimeError(f"stage response invalid, status {response.status}")
    if path == "/" and b"Read-only DataTalks.Club edge canary" not in body:
        raise RuntimeError("unexpected content, aborting")
    if path in ("/_canary/dynamic", "/?preview=fixture"):
        if cache != "BYPASS" or "no-store" not in response.getheader(
            "Cache-Control", ""
        ):
            raise RuntimeError("private response cached")
    elif cache not in ("HIT", "MISS", "EXPIRED", "REVALIDATED"):
        raise RuntimeError("missing cache marker")
    return cache, (time.monotonic() - start) * 1000


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--private-waf", action="store_true")
    args = parser.parse_args()
    target = private_target() if args.private_waf else None
    rate = 20 if target else 5
    duration = 60
    get("/", target)
    for path in dict.fromkeys(ROUTES):
        get(path, target)
        time.sleep(1 / rate)
    count = rate * duration
    start = time.monotonic()
    results = []
    pending = set()
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        for i in range(count):
            time.sleep(max(0, start + i / rate - time.monotonic()))
            done = {f for f in pending if f.done()}
            results.extend(f.result() for f in done)
            pending -= done
            if len(pending) >= 8 or time.monotonic() - start - i / rate > 1:
                raise RuntimeError("stage overloaded or scheduler lag, aborting")
            pending.add(pool.submit(get, ROUTES[i % len(ROUTES)], target))
        results.extend(f.result() for f in pending)
    elapsed = time.monotonic() - start
    times = sorted(t for _, t in results)
    print(
        json.dumps(
            dict(
                path="private WAF" if target else "public HTTPS",
                requests=len(times),
                seconds=round(elapsed, 2),
                rate=rate,
                latency_ms={
                    str(p): round(times[math.ceil(p * count / 100) - 1], 2)
                    for p in (50, 95, 99, 100)
                },
                cache=collections.Counter(c for c, _ in results),
            ),
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    main()
