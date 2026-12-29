#!/usr/bin/env python3
"""Verify the staged hostname with normal system TLS validation."""

from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection, HTTPSConnection
from time import sleep

from snapshot import ASSETS, SITEMAPS

HOST = "website-edge-canary.161.97.85.10.sslip.io"
WWW = f"www.{HOST}"
CACHE = "X-Website-Canary-Cache"


def request(path="/", method="GET", headers=None, body=None, host=HOST, https=True, user_agent=True):
    connection = (HTTPSConnection if https else HTTPConnection)(host, timeout=8)
    try:
        request_headers = {"User-Agent": "DTC-Website-Edge-Canary/1"} if user_agent else {}
        request_headers.update(headers or {})
        connection.request(method, path, body=body, headers=request_headers)
        response = connection.getresponse()
        return response.status, {key.lower(): val for key, val in response.getheaders()}, response.read()
    finally:
        connection.close()


def expect(path, status, cache=None, method="GET", headers=None, body=None, host=HOST, https=True):
    result = request(path, method, headers, body, host, https)
    code, returned, _ = result
    assert code == status, (method, path, code, status)
    if cache is not None:
        assert returned.get(CACHE.lower()) == cache, (path, returned.get(CACHE.lower()), cache)
    sleep(0.18)
    return result


def check_zone_host():
    host = "website-edge-canary.dtcdev.click"
    _, headers, _ = expect("/about?section=test", 301, host=host, https=False)
    assert headers["location"] == f"https://{host}/about?section=test"
    _, headers, body = expect("/", 200, host=host)
    assert b"Read-only DataTalks.Club edge canary" in body
    assert "noindex" in headers["x-robots-tag"]
    expect("/", 200, "HIT", host=host)
    expect("/", 403, headers={"X-Canary-WAF-Probe": "block"}, host=host)


def main():
    check_zone_host()
    _, headers, _ = expect("/about?section=test", 301, https=False)
    assert headers["location"] == f"https://{HOST}/about?section=test"
    _, headers, _ = expect("/about?section=test", 301, host=WWW)
    assert headers["location"] == f"https://{HOST}/about?section=test"
    assert headers["cache-control"] == "private, no-store, max-age=0"
    assert headers["content-type"].startswith("text/html")

    expect("/", 200)
    _, headers, body = expect("/", 200, "HIT")
    assert b"Read-only DataTalks.Club edge canary" in body
    assert headers["x-robots-tag"] == "noindex, nofollow"
    assert headers["x-frame-options"] == "DENY"
    assert headers["x-content-type-options"] == "nosniff"
    assert "max-age=31536000" in headers["strict-transport-security"]
    assert "form-action 'none'" in headers["content-security-policy"]
    assert "s-maxage=300, stale-while-revalidate=300" in headers["cache-control"]

    expect("/?utm_source=edge-canary", 200, "HIT")
    expect("/", 200, "HIT", method="HEAD")
    _, headers, _ = expect("/", 200, "HIT", headers={"Accept-Encoding": "gzip"})
    assert headers["content-encoding"] == "gzip"

    for request_headers in (
        {"Cookie": "sessionid=canary-fixture"},
        {"Cookie": "browser_timezone=UTC"},
        {"Authorization": "Bearer canary-fixture"},
        {"X-CSRFToken": "canary-fixture"},
        {"X-Preview-Token": "canary-fixture"},
        {"X-Management-Token": "canary-fixture"},
        {"Cache-Control": "no-cache"},
    ):
        _, headers, _ = expect("/", 200, "BYPASS", headers=request_headers)
        assert headers["cache-control"] == "private, no-store"
    expect("/", 206, "BYPASS", headers={"Range": "bytes=0-31"})
    expect("/?preview=canary-fixture", 200, "BYPASS")
    expect("/", 200, "HIT")
    expect("/_canary/dynamic", 200, "BYPASS")
    expect("/_canary/dynamic", 200, "BYPASS", method="POST",
           headers={"Content-Type": "application/x-www-form-urlencoded"}, body="test=canary")
    expect("/slack.html", 301)
    _, headers, _ = expect("/slack.html", 301, "HIT")
    assert headers["location"] == "/slack"
    _, headers, _ = expect("/slack.html?next=canary", 301, "BYPASS")
    assert headers["location"] == "/slack?next=canary"
    expect("/slack", 200)
    expect("/does-not-exist", 404, "BYPASS")

    for path in (*SITEMAPS, *ASSETS):
        expect(path, 200)
        _, headers, _ = expect(path, 200, "HIT")
        if path in SITEMAPS:
            assert headers["content-type"].startswith("application/xml")
            assert "cache-control" not in headers

    for path in ("/static/canary-private.txt", "/static/canary-cookie.txt"):
        expect(path, 200, "MISS")
        expect(path, 200, "MISS")

    ttl = "/static/canary-ttl.txt"
    sleep(6)
    _, headers, _ = expect(ttl, 200)
    assert headers[CACHE.lower()] in ("MISS", "EXPIRED")
    expect(ttl, 200, "HIT")
    sleep(6)
    expect(ttl, 200, "EXPIRED")
    expect(ttl, 200, "HIT")

    _, forbidden, _ = expect("/", 403, headers={"X-Canary-WAF-Probe": "block"})
    assert CACHE.lower() not in forbidden
    assert request("/", user_agent=False)[0] == 403
    expect("/", 405, method="TRACE")
    _, forbidden, _ = expect("/_canary/dynamic", 403, method="POST",
                             headers={"Content-Type": "application/x-canary-unsupported"}, body="canary")
    assert CACHE.lower() not in forbidden
    expect("/", 200, "HIT")

    _, headers, body = expect("/_canary/origin-unavailable", 503)
    assert headers["retry-after"] == "60"
    assert headers["cache-control"] == "no-store"
    assert b"We will be right back" in body
    expect("/_canary/origin-unavailable", 503)

    sleep(2)
    with ThreadPoolExecutor(max_workers=12) as pool:
        responses = list(pool.map(lambda _: request("/_canary/dynamic")[0], range(12)))
    assert set(responses) == {200, 429}, responses
    sleep(2)
    expect("/_canary/dynamic", 200)
    print(f"PASS TLS, redirects, headers, cache key/TTL, bypass, WAF, 503 fallback, "
          f"and per-client burst limit ({responses.count(429)}/12 HTTP 429)")


if __name__ == "__main__":
    main()
