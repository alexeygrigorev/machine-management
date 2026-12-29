"""Run on contabo-c only. Withdraw only the snapshot origin from Docker DNS."""

import http.client
from pathlib import Path
import signal
import subprocess
import time

HOST = "website-edge-canary.161.97.85.10.sslip.io"
STALE = "/static/canary-stale.txt"
COMPOSE = ["docker", "compose", "-p", "website-edge-canary", "-f", "compose.yml"]


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def request(path, headers=None):
    conn = http.client.HTTPSConnection(HOST, timeout=8)
    try:
        conn.request(
            "GET", path, headers={"User-Agent": "DTC-canary-DNS/1", **(headers or {})}
        )
        response = conn.getresponse()
        return response.status, response.headers, response.read()
    finally:
        conn.close()


def resolves():
    result = subprocess.run(
        [
            *COMPOSE,
            "exec",
            "-T",
            "cache",
            "nslookup",
            "-type=A",
            "-timeout=2",
            "origin",
            "127.0.0.11",
        ],
        capture_output=True,
        timeout=10,
    )
    if result.returncode == 0 and b"Name:" in result.stdout:
        return True
    require(
        any(
            x in result.stdout + result.stderr
            for x in (
                b"SERVFAIL",
                b"NXDOMAIN",
                b"timed out",
                b"no servers could be reached",
            )
        ),
        "unexpected resolver failure",
    )
    return False


def interrupt(signum, frame):
    raise InterruptedError("Interrupted; restoring canary")


def main():
    require(Path.cwd() == Path("/opt/website-edge-canary"), "wrong working directory")
    require(
        "snapshot:/srv/snapshot:ro" in Path("compose.yml").read_text(),
        "snapshot required",
    )
    require(resolves(), "no baseline DNS")
    require(
        b"Read-only DataTalks.Club edge canary" in request("/")[2], "unexpected site"
    )
    time.sleep(3)
    require(request(STALE)[0] == 200, "warm failed")
    require(
        request(STALE)[1].get("X-Website-Canary-Cache") == "HIT", "fixture not warm"
    )
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, interrupt)
    try:
        subprocess.run([*COMPOSE, "stop", "-t", "2", "origin"], check=True, timeout=15)
        time.sleep(6)
        require(not resolves(), "origin still resolves")
        status, headers, body = request(STALE)
        require(
            status == 200
            and headers.get("X-Website-Canary-Cache") == "STALE"
            and body == b"canary stale fixture\n",
            "expected bounded stale",
        )
        for path, extra in [("/_canary/dynamic", {}), (STALE, {"Cookie": "fixture=1"})]:
            code, h, b = request(path, extra)
            require(
                code == 503
                and h.get("Retry-After") == "60"
                and h.get("Cache-Control") == "no-store"
                and b"We will be right back" in b,
                "unsafe fallback",
            )
        print("PASS Docker DNS withdrawn, STALE, dynamic and cookie 503 no-store")
    finally:
        subprocess.run([*COMPOSE, "start", "origin"], check=True, timeout=30)
    for _ in range(15):
        if (
            resolves()
            and request("/_canary/dynamic")[0] == 200
            and request(STALE)[0] == 200
        ):
            print("PASS DNS restored and dynamic + expired object recovered")
            return
        time.sleep(1)
    raise RuntimeError("recovery check failed")


if __name__ == "__main__":
    main()
