"""Compare anonymous CloudFront and staging GETs without following redirects.

Exit nonzero on any difference. HTML is sanitized on staging, so compare
asset bytes only. Run edge/website-canary/verify.py separately for fixtures.
"""

import hashlib
import time
import sys
from pathlib import Path
from http.client import HTTPSConnection
from urllib.parse import urljoin

LIVE = "datatalks.club"
STAGE = "website-edge-canary.161.97.85.10.sslip.io"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "edge/website-canary"))
from snapshot import ASSETS, SITEMAPS  # noqa: E402


def inspect(host, path, www):
    address = ("www." if www else "") + host
    conn = HTTPSConnection(address, timeout=12)
    try:
        conn.request(
            "GET",
            path,
            headers={
                "Accept-Encoding": "identity",
                "User-Agent": "DTC-edge-parity-check/1.0",
            },
        )
        res = conn.getresponse()
        location = res.getheader("Location")
        if location:
            location = urljoin("https://" + address + path, location)
            location = location.replace("https://" + host + "/", "https://<apex>/")
        result = {
            "status": res.status,
            "redirect": location,
            "cookie-present": bool(res.getheader("Set-Cookie")),
            "type": res.headers.get_content_type(),
        }
        for field, separator in (
            ("Cache-Control", ","),
            ("Strict-Transport-Security", ";"),
        ):
            result[field] = sorted(
                part.strip().lower()
                for part in res.getheader(field, "").split(separator)
            )
        if path in ASSETS:
            data = res.read(2_097_153)
            if len(data) > 2_097_152:
                raise ValueError("unexpected asset size")
            result["asset-bytes"] = hashlib.sha256(data).digest()
        return result
    finally:
        conn.close()


def main():
    differences = 0
    cases = [(p, False) for p in ("/", "/about", *SITEMAPS, "/slack.html", *ASSETS)]
    cases.append(("/about?section=test", True))
    for path, www in cases:
        live, stage = (inspect(h, path, www) for h in (LIVE, STAGE))
        changed = [key for key in live if live[key] != stage[key]]
        expected = (301, 302, 307, 308) if www or path == "/slack.html" else (200,)
        if live["status"] not in expected:
            changed.append("unexpected baseline")
        differences += bool(changed)
        print(
            "www" if www else "apex",
            path,
            live["status"],
            stage["status"],
            ", ".join(changed) or "match",
        )
        time.sleep(0.25)
    print(f"{len(cases) - differences}/{len(cases)} public comparisons matched")
    return int(bool(differences))


if __name__ == "__main__":
    raise SystemExit(main())
