"""Offline behavior report for the private adapter. No sockets or real credentials."""

import hashlib
from http.client import HTTPResponse
from io import BytesIO
from unittest.mock import Mock, patch

import normalize


def response(status, content, headers):
    stream = BytesIO(
        f"HTTP/1.1 {status} Fixture\r\n{headers}\r\n\r\n".encode() + content
    )
    result = HTTPResponse(Mock(makefile=Mock(return_value=stream)))
    result.begin()
    return result


def observe(status, content, headers, *, verdict=200):
    body = b"{}"
    env = dict(
        REQUEST_METHOD="POST",
        RAW_URI=normalize.PATH,
        CONTENT_TYPE="application/json",
        CONTENT_LENGTH="2",
        HTTP_AUTHORIZATION="synthetic",
        HTTP_COOKIE="discard",
        HTTP_X_CANARY_CLIENT="192.0.2.1",
        HTTP_X_FORWARDED_FOR="192.0.2.1",
    )
    env["wsgi.input"] = BytesIO(body)
    inspector, cache = Mock(), Mock()
    inspector.getresponse.return_value = response(
        verdict, hashlib.sha256(body).hexdigest().encode(), "Content-Length: 64"
    )
    cache.getresponse.return_value = response(status, content, headers)
    seen = []
    with patch("normalize.http.client.HTTPConnection", side_effect=[inspector, cache]):
        try:
            result = normalize.application(
                env,
                lambda code, fields: seen.append((int(code.split()[0]), dict(fields))),
            )
        except ValueError:
            if status != 599:
                raise
            return "unhandled status", {}, b""
    outgoing = inspector.request.call_args.args[3]
    assert "Cookie" not in outgoing
    if verdict == 200:
        cache.request.assert_called_once()
        upstream = cache.request.call_args.args[3]
        assert upstream.get("Authorization") == "synthetic" and "Cookie" not in upstream
        if status == 401:
            print("inspection receives authorization:", "Authorization" in outgoing)
            print("cache receives X-Canary-Client:", "X-Canary-Client" in upstream)
    else:
        cache.request.assert_not_called()
    code, fields = seen[0]
    assert fields["Cache-Control"] == "no-store"
    assert "Set-Cookie" not in fields and "Location" not in fields
    return code, fields, b"".join(result)


def main():
    code, fields, _ = observe(
        401,
        b"{}",
        "Content-Type: application/json\r\nWWW-Authenticate: Bearer\r\nSet-Cookie: dummy",
    )
    assert code == 401 and fields["WWW-Authenticate"] == "Bearer"
    code, fields, _ = observe(
        429, b"{}", "Content-Type: application/json\r\nRetry-After: 30"
    )
    assert code == 429 and fields["Retry-After"] == "30"
    assert observe(200, b"{}", "Content-Type: application/json", verdict=403)[0] == 403
    print(
        "PASS challenge, retry, no-store, cookie removal and denied inspection without dispatch"
    )
    for title, status, data, headers in [
        ("redirect", 302, b"", "Location: /login"),
        (
            "truncated",
            200,
            b"{",
            "Content-Length: 10\r\nContent-Type: application/json",
        ),
        ("HTML", 200, b"<p>fixture</p>", "Content-Type: text/html"),
        (
            "witness",
            200,
            b"{}",
            "Content-Type: application/json\r\nX-Rehearsal-Wire-SHA256: dummy",
        ),
        (
            "encoded",
            200,
            b"fixture",
            "Content-Type: application/json\r\nContent-Encoding: gzip",
        ),
        ("unrecognized", 599, b"", "Content-Length: 0"),
    ]:
        code, fields, data = observe(status, data, headers)
        print(title, code, len(data), "bytes", sorted(fields))


if __name__ == "__main__":
    main()
