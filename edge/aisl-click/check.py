#!/usr/bin/env python3
"""Check AISL's public contract without following redirects or printing response data."""
import argparse
import concurrent.futures
import http.client
import sys

EDGE = "aisl-click-edge.dtcdev.click"
ORIGIN = "aisl-click-canary.dtcdev.click"
AWS = "d2da54idgcr11s.cloudfront.net"
APEX = "aisl.click"
ROOT = "https://aishippinglabs.com/"
WORKSHOP = ROOT + "workshops/full-stack-vibe-coding"
CASES = (
    ("GET", "/", ROOT),
    ("GET", "/munich", WORKSHOP),
    ("GET", "/berlin", WORKSHOP),
    ("GET", "/MuNiCh", WORKSHOP),
    ("GET", "/munich/", None),
    ("GET", "//munich", WORKSHOP),
    ("GET", "/%6Dunich", WORKSHOP),
    ("GET", "/mun%69ch", WORKSHOP),
    ("GET", "/%2Fmunich", WORKSHOP),
    ("GET", "/munich%2F", None),
    ("GET", "/munich/extra", None),
    ("GET", "/unknown", None),
    ("GET", "/berlin?utm_source=x&a=1&a=2", WORKSHOP),
    ("GET", "/?next=https%3A%2F%2Fexample.org", ROOT),
    ("GET", "/munich?x=%2F%26+%23", WORKSHOP),
    ("GET", "/%E2%9C%93", None),
    ("HEAD", "/berlin", WORKSHOP),
    ("HEAD", "/unknown", None),
    ("OPTIONS", "/munich", None),
)


def expected(host, tls, method, path, destination):
    # A provider-specific denial page is allowed. Never cache or redirect it.
    if method == "OPTIONS":
        return 403, None, None, None
    if not tls:
        return 301, "https://" + host + path, None, None
    if destination:
        return 302, destination, "no-store", b""
    return 404, None, None, b"" if method == "HEAD" else b"not found\n"


def probe(case):
    host, tls, method, path, destination = case
    want = expected(*case)
    connection = (http.client.HTTPSConnection if tls else http.client.HTTPConnection)(
        host, timeout=10
    )
    try:
        connection.request(method, path, headers={"User-Agent": "AISL-parity/1"})
        response = connection.getresponse()
        body = response.read(1024)
        actual = (response.status, response.getheader("Location"),
                  response.getheader("Cache-Control"), body if want[3] is not None else None)
        return [label for label, a, b in zip(("status", "location", "cache", "body"),
                                            actual, want) if a != b]
    except (OSError, http.client.HTTPException) as exc:
        return [type(exc).__name__]
    finally:
        connection.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", nargs="?", choices=[EDGE, ORIGIN, AWS, APEX], default=EDGE)
    host = parser.parse_args().host
    # The Coolify endpoint is a TLS-only upstream. Only the edge handles plain HTTP.
    protocols = [True] if host in (ORIGIN, AWS) else [False, True]
    cases = [(host, tls, *case) for tls in protocols for case in CASES]
    failures = 0
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        for (_, tls, method, path, _), errors in zip(cases, pool.map(probe, cases)):
            if errors:
                print("https" if tls else "http", method, path, *errors)
                failures += 1
    print(host, len(cases) - failures, "of", len(cases), "passed")
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
