"""Small staging-only forwarding and admission checks from a non-NAT IPv4 host."""

import http.client
import time

HOST = "website-edge-canary.dtcdev.click"
PATH = "/api/v1/admin/project-enrichment/facets/import"


def probe(connection, path, status, headers=None, body=None):
    connection.request(
        "GET" if body is None else "POST", path, body=body,
        headers={"User-Agent": "Canary-Trust-Check/1", **(headers or {})},
    )
    response = connection.getresponse()
    response.read()
    if response.status != status:
        raise RuntimeError(f"{path} expected {status}, got {response.status}")
    return response.headers


def main():
    conn = http.client.HTTPSConnection(HOST, timeout=8)
    conn.connect()
    source = conn.sock.getsockname()[0]
    spoof = {
        "X-Forwarded-For": "192.0.2.90, 192.0.2.91",
        "X-Forwarded-Host": "invalid.example",
        "X-Forwarded-Proto": "http",
        "X-Forwarded-Port": "81",
        "X-Real-IP": "192.0.2.92",
        "X-Canary-Client": "192.0.2.93",
        "True-Client-IP": "192.0.2.94",
        "CF-Connecting-IP": "192.0.2.95",
        "Forwarded": "for=192.0.2.96",
    }
    try:
        for extra in ({}, spoof):
            h = probe(conn, "/_canary/forwarding", 204,
                      {**extra, "X-Canary-Expected": source})
            assert h["X-Website-Canary-Cache"] == "BYPASS"
            assert "no-store" in h["Cache-Control"]
        probe(conn, "/_canary/forwarding", 409,
              {**spoof, "X-Canary-Expected": "192.0.2.93"})
        print("PASS real client, HTTPS, port, host, untrusted headers, wrong-IP control")
        headers = {"Content-Type": "application/json"}
        probe(conn, PATH, 415, {"Content-Type": "text/plain"}, b"{}")
        time.sleep(1.3)
        first = probe(conn, PATH, 204, headers, b"{}")
        second = probe(conn, PATH, 429, {**headers, **spoof}, b"{}")
        assert first["X-Canary-Import"] == "accepted"
        assert "X-Canary-Import" not in second and "X-Website-Canary-Cache" not in second
        time.sleep(1.3)
        probe(conn, PATH, 204, headers, b"{}")
        print("PASS wrong type rejected, import throttled before cache, recovery")
    finally:
        conn.close()


if __name__ == "__main__":
    main()
