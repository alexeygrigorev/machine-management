"""Read-only public snapshot checks with dummy context and no response dumps."""

import gzip
import http.client
import time

HOST = "website-edge-canary.dtcdev.click"
IMPORT = "/api/v1/admin/project-enrichment/facets/import"
DUMMY = "synthetic-canary-context"


def check(label, path, status, *, context=None, body=None, cache=None, delay=0):
    time.sleep(delay)
    conn = http.client.HTTPSConnection(HOST, timeout=12)
    try:
        headers = {"User-Agent": "Canary-Response-Review/1", **(context or {})}
        if body is not None:
            headers["Content-Type"] = "application/json"
        conn.request(
            "GET" if body is None else "POST", path, body=body, headers=headers
        )
        res = conn.getresponse()
        data = res.read(2_000_001)
        assert len(data) <= 2_000_000 and res.status == status, (label, res.status)
        assert DUMMY.encode() not in data and DUMMY not in str(res.headers)
        for key in (
            "X-Rehearsal-Wire-SHA256",
            "X-Origin-Verify",
            "Authorization",
            "X-Canary-Client",
        ):
            assert key not in res.headers, (label, key)
        assert ("Set-Cookie" in res.headers) == (label == "cookie fixture")
        observed = res.getheader("X-Website-Canary-Cache")
        if cache:
            assert observed == cache, (label, observed)
        no_store = "no-store" in res.getheader("Cache-Control", "").lower()
        if cache == "BYPASS" or label in ("cookie fixture", "origin unavailable"):
            assert no_store, label
        if status >= 400:
            assert "X-Canary-Import" not in res.headers and observed != "HIT"
        if status == 204:
            assert res.getheader("X-Canary-Import") == "accepted" and not data
        print(
            label,
            status,
            observed or "-",
            "no-store" if no_store else "no explicit no-store",
            flush=True,
        )
        return data
    finally:
        conn.close()


def main():
    home = check("anonymous", "/", 200)
    for name, value in (
        ("Authorization", "Bearer " + DUMMY),
        ("Cookie", "fixture=" + DUMMY),
        ("X-Management-Token", DUMMY),
    ):
        assert check(name, "/", 200, context={name: value}, cache="BYPASS") == home
    assert check("anonymous again", "/", 200, cache="HIT") == home
    check("cookie fixture", "/static/canary-cookie.txt", 200)
    check("origin unavailable", "/_canary/origin-unavailable", 503)
    check("synthetic import", IMPORT, 204, body=b"{}", cache="BYPASS", delay=1.3)
    check(
        "WAF marker",
        IMPORT,
        403,
        body=b"{}",
        context={"X-Canary-WAF-Probe": "block"},
        delay=1.3,
    )
    check(
        "gzip",
        IMPORT,
        400,
        body=gzip.compress(b"{}", mtime=0),
        context={"Content-Encoding": "gzip"},
        delay=1.3,
    )


if __name__ == "__main__":
    main()
