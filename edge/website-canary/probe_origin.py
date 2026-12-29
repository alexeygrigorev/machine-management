#!/usr/bin/env python3
"""Compare bounded anonymous GETs at CloudFront and its authenticated origin."""

import http.client
import json
import subprocess
from urllib.parse import urlsplit

from snapshot import ASSETS, SITEMAPS

PUBLIC = "datatalks.club"
ORIGIN = "origin.website.datatalks.club"
ROUTES = ("/", "/about", "/slack.html", *SITEMAPS, *ASSETS)


def read_origin_headers():
    response = subprocess.run(
        [
            "aws", "--profile", "main", "cloudfront", "get-distribution-config",
            "--id", "E1VNMGFFIXBOXX", "--query",
            f"DistributionConfig.Origins.Items[?DomainName=='{ORIGIN}'].CustomHeaders.Items | [0]",
            "--output", "json",
        ],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    headers = {item["HeaderName"]: item["HeaderValue"] for item in json.loads(response.stdout)}
    if set(headers) != {"X-Origin-Verify", "X-Forwarded-Proto"}:
        raise ValueError("Unexpected origin trust configuration")
    return headers


def probe(host, path, extra_headers):
    connection = http.client.HTTPSConnection(host, timeout=10)
    headers = {
        "Host": PUBLIC,
        "User-Agent": "Mozilla/5.0 (compatible; DTC edge migration verification)",
        "Accept-Encoding": "identity",
        **extra_headers,
    }
    try:
        connection.request("GET", path, headers=headers)
        response = connection.getresponse()
        location = urlsplit(response.getheader("Location", "")).path or "-"
        values = [host, path, str(response.status), location]
        values.extend(response.getheader(name, "-") for name in
                      ("Cache-Control", "Content-Type", "Vary", "X-Cache", "X-DTC-Origin"))
        print("\t".join(values))
        return response.status
    finally:
        connection.close()


def main():
    origin_headers = read_origin_headers()
    for path in ROUTES:
        baseline = probe(PUBLIC, path, {})
        origin = probe(ORIGIN, path, origin_headers)
        expected = 301 if path == "/slack.html" else 200
        if baseline != expected or origin != expected:
            raise SystemExit(f"Unexpected status for {path}")


if __name__ == "__main__":
    main()
