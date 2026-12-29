"""Loopback-only verification endpoints for the disposable rehearsal."""

from hashlib import sha256
from io import BytesIO

from normalize import LIMIT, PATH, WIRE_LIMIT


def receipt(env, start_response):
    """The WAF's only backend. It cannot dispatch an import."""
    length = env.get("CONTENT_LENGTH", "")
    if (
        env["REQUEST_METHOD"] != "POST"
        or env.get("RAW_URI") != PATH
        or env.get("HTTP_CONTENT_ENCODING")
        or not length.isdecimal()
        or not 0 < int(length) <= LIMIT
    ):
        start_response("400 Bad Request", [])
        return []
    body = env["wsgi.input"].read(int(length))
    if len(body) != int(length):
        start_response("400 Bad Request", [])
        return []
    start_response(
        "200 OK",
        [
            ("Content-Type", "text/plain"),
            ("Content-Length", "64"),
            ("Cache-Control", "no-store"),
        ],
    )
    return [sha256(body).hexdigest().encode()]


def origin(env, start_response):
    """Observe the bytes at Django's WSGI boundary without logging the body."""
    from website.wsgi import application

    if env.get("RAW_URI") != PATH or env["REQUEST_METHOD"] != "POST":
        return application(env, start_response)
    length = int(env.get("CONTENT_LENGTH") or "0")
    if not 0 < length <= WIRE_LIMIT:
        return application(env, start_response)
    body = env["wsgi.input"].read(length)
    env["wsgi.input"] = BytesIO(body)

    def report(status, headers, exc_info=None):
        headers.append(("X-Rehearsal-Wire-SHA256", sha256(body).hexdigest()))
        return start_response(status, headers, exc_info)

    return application(env, report)
