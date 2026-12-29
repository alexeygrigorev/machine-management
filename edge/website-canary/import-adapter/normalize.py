"""Private rehearsal only. Decode one bounded gzip member before CRS inspection."""

import hashlib
import http.client
from http import HTTPStatus
import zlib

PATH = "/api/v1/admin/project-enrichment/facets/import"
WIRE_LIMIT = 2_097_152
LIMIT = 8_388_608


def decode(data, encoding):
    if len(data) > WIRE_LIMIT:
        return 413, b""
    if encoding in ("", "identity"):
        return 200, data
    if encoding != "gzip":
        return 415, b""
    stream = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        body = stream.decompress(data, LIMIT + 1)
    except zlib.error:
        return 400, b""
    if len(body) > LIMIT or stream.unconsumed_tail:
        return 413, b""
    if not stream.eof or stream.unused_data:
        return 400, b""
    return 200, body


def application(env, start_response):
    def reply(code, body=b"", headers=()):
        start_response(
            f"{code} {HTTPStatus(code).phrase}",
            [
                *headers,
                ("Cache-Control", "no-store"),
                ("Content-Length", str(len(body))),
            ],
        )
        return [body]

    if env["REQUEST_METHOD"] != "POST" or env.get("RAW_URI") != PATH:
        return reply(404)
    if env.get("CONTENT_TYPE") not in (
        "application/json",
        "application/json; charset=utf-8",
        "application/json;charset=utf-8",
    ):
        return reply(415)
    size = env.get("CONTENT_LENGTH", "")
    if not size.isdecimal() or len(size) > 10 or env.get("HTTP_TRANSFER_ENCODING"):
        return reply(400)
    if int(size) > LIMIT:
        return reply(413)
    wire = env["wsgi.input"].read(int(size))
    if len(wire) != int(size):
        return reply(400)
    code, body = decode(wire, env.get("HTTP_CONTENT_ENCODING", "").strip().lower())
    if code != 200:
        return reply(code)
    headers = {"Host": "datatalks.club", "Content-Type": env["CONTENT_TYPE"]}
    for name in (
        "Authorization",
        "Idempotency-Key",
        "If-Match",
        "User-Agent",
        "Origin",
        "X-Forwarded-For",
        "X-Forwarded-Proto",
        "X-Canary-WAF-Probe",
        "Accept",
    ):
        key = "HTTP_" + name.upper().replace("-", "_")
        if key in env:
            headers[name] = env[key]
    # The inspection listener terminates at a receipt-only backend, never Django.
    inspector = http.client.HTTPConnection("127.0.0.1", 8082, timeout=12)
    try:
        inspector.request("POST", PATH, body, headers.copy())
        result = inspector.getresponse()
        if result.status != 200:
            return reply(
                result.status if result.status in (400, 403, 413, 429) else 502
            )
        if result.read(65) != hashlib.sha256(body).hexdigest().encode():
            return reply(502)
    except (OSError, http.client.HTTPException):
        return reply(502)
    finally:
        inspector.close()

    # http.client computes Content-Length from the unchanged, original bytes.
    if env.get("HTTP_CONTENT_ENCODING"):
        headers["Content-Encoding"] = env["HTTP_CONTENT_ENCODING"]
    conn = http.client.HTTPConnection("127.0.0.1", 8081, timeout=12)
    try:
        conn.request("POST", PATH, wire, headers)
        res = conn.getresponse()
        data = res.read(LIMIT + 1)
        if len(data) > LIMIT:
            return reply(502)
        allowed = {
            "content-type",
            "retry-after",
            "www-authenticate",
            "x-website-canary-cache",
            "x-website-canary-cache-version",
            "x-request-id",
            "x-rehearsal-wire-sha256",
        }
        return reply(
            res.status,
            data,
            [(k, v) for k, v in res.getheaders() if k.lower() in allowed],
        )
    except (OSError, http.client.HTTPException):
        return reply(502)
    finally:
        conn.close()
