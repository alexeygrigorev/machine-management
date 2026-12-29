"""Replay live anonymous origin response headers through the canary nginx cache.

Requires nginx, Python 3 and the main AWS gate. Only fixed public GETs leave
this process. No viewer headers, response bodies or credentials are recorded.
"""

import http.client
from contextlib import contextmanager
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

CANARY = Path(__file__).resolve().parents[1] / "edge/website-canary"
sys.path.insert(0, str(CANARY))
import probe_origin as origin  # noqa: E402


def sample(path, trust):
    conn = http.client.HTTPSConnection(origin.ORIGIN, timeout=12)
    try:
        conn.request(
            "GET",
            path,
            headers={
                **trust,
                "Host": origin.PUBLIC,
                "User-Agent": "DTC-cache-rehearsal/1.0",
                "Accept-Encoding": "identity",
            },
        )
        reply = conn.getresponse()
        if reply.status != (301 if path == "/slack.html" else 200):
            raise RuntimeError(f"Unexpected origin status {reply.status} for {path}")
        headers = [
            (key, value)
            for key, value in reply.getheaders()
            if key.lower() in {"cache-control", "expires", "vary", "x-accel-expires"}
        ]
        if reply.getheader("Set-Cookie") is not None:
            headers.append(("Set-Cookie", "fixture=1"))
        return reply.status, headers
    finally:
        conn.close()


class Replay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path not in self.server.samples:
            self.send_error(404)
            return
        status, headers = self.server.samples[self.path]
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")


def check(port, path, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(
            "GET",
            path,
            headers={"User-Agent": "DTC-cache-rehearsal/1.0", **(headers or {})},
        )
        response = conn.getresponse()
        if response.read() != b"ok" or response.status != (
            301 if path == "/slack.html" else 200
        ):
            raise RuntimeError(
                f"Unexpected replay response {response.status} for {path}"
            )
        return response.getheader("X-Website-Canary-Cache")
    finally:
        conn.close()


@contextmanager
def adapter(root, server):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    config = (CANARY / "live-origin.conf.example").read_text()
    config = config.replace("listen 8080;", f"listen 127.0.0.1:{port};")
    config = config.replace(
        "http://django-preview:8000", f"http://127.0.0.1:{server.server_port}"
    )
    if [
        line.strip()
        for line in config.splitlines()
        if line.strip().startswith("listen ")
    ] != [f"listen 127.0.0.1:{port};"]:
        raise RuntimeError("Review updated adapter listeners")
    with nginx(root, config):
        yield port


def run(root, server, upstream, adapted):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    config = (CANARY / "cache.conf").read_text()
    for before, after in (
        ("include /etc/nginx/cache-version/namespace.conf;", "default v1;"),
        ("listen 8080 default_server;", f"listen 127.0.0.1:{port} default_server;"),
        ("listen 8080;", f"listen 127.0.0.1:{port};"),
        ("http://origin:8080", f"http://127.0.0.1:{upstream}"),
        ("/var/cache/nginx/objects", f"{root}/objects"),
    ):
        if config.count(before) != 1:
            raise RuntimeError("Review updated cache configuration before replay")
        config = config.replace(before, after)
    if config.count("/var/cache/nginx/origin.sock") != 2:
        raise RuntimeError("Review updated origin socket before replay")
    config = config.replace("/var/cache/nginx/origin.sock", f"{root}/origin.sock")
    expected = {
        f"listen 127.0.0.1:{port} default_server;",
        f"listen 127.0.0.1:{port};",
        f"listen unix:{root}/origin.sock;",
    }
    if {
        line.strip()
        for line in config.splitlines()
        if line.strip().startswith("listen ")
    } != expected:
        raise RuntimeError("Unexpected listener in rehearsal configuration")
    with nginx(root, config):
        errors = 0
        for path in server.samples:
            observed = [
                check(port, path),
                check(port, path),
                check(port, path, {"Cookie": "fixture=1"}),
                check(port, path),
            ]
            # Raw Django sitemap headers lack CloudFront's policy default.
            # The optional origin adapter supplies that separately.
            warm = "MISS" if not adapted and path in origin.SITEMAPS else "HIT"
            ok = observed == ["MISS", warm, "BYPASS", warm]
            print(path, *observed, "PASS" if ok else "DIFF")
            errors += not ok
        return int(bool(errors))


@contextmanager
def nginx(root, config):
    root.mkdir()
    conf = root / "nginx.conf"
    conf.write_text(f"daemon off; pid {root}/nginx.pid;\n" + config)
    proc = subprocess.Popen(["nginx", "-p", str(root), "-c", str(conf), "-e", "stderr"])
    try:
        for _ in range(100):
            if proc.poll() is not None:
                raise RuntimeError("nginx failed to start")
            if (root / "nginx.pid").exists():
                break
            time.sleep(0.02)
        yield
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def main():
    trust = origin.read_origin_headers()
    samples = {path: sample(path, trust) for path in origin.ROUTES}
    del trust
    with (
        HTTPServer(("127.0.0.1", 0), Replay) as server,
        tempfile.TemporaryDirectory() as root,
    ):
        server.samples = samples
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            print("Raw origin headers")
            failed = run(Path(root) / "raw", server, server.server_port, False)
            server.samples = {path: samples[path] for path in origin.SITEMAPS}
            print("Sitemap policy through the isolated live-origin adapter")
            with adapter(Path(root) / "adapter", server) as port:
                failed |= run(Path(root) / "adapted", server, port, True)
            return failed
        finally:
            server.shutdown()


if __name__ == "__main__":
    raise SystemExit(main())
