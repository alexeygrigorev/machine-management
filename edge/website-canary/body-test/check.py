#!/usr/bin/env python3
"""Check the staged project facets import body limit over verified HTTPS."""

import argparse
from dataclasses import dataclass
import json
import os
import subprocess
import time

KIB = 1024
MIB = 1024 * KIB
IMPORT_LIMIT = 8 * MIB
MAX_REQUEST = IMPORT_LIMIT + 1
IMPORT = "/api/v1/admin/project-enrichment/facets/import"
DYNAMIC = "/_canary/dynamic"
CANARIES = ("website-edge-canary.dtcdev.click", "website-edge-canary.161.97.85.10.sslip.io")
MARKER = "X-Canary-Import"
JSON = "application/json"
# Whitespace preserves valid JSON while making the HTTP entity an exact byte size.
JSON_FIXTURE = (
    b'{"dry_run":true,"items":[{"repo":"sample/rehearsal","schema":"project-facets-v1",'
    b'"course":"de","readme_state":"full","brief":"Synthetic course resource."}]}'
)


DENSE = json.dumps({
    "dry_run": True,
    "items": [dict(json.loads(JSON_FIXTURE)["items"][0], repo=f"sample/project-{i}",
                   brief="Synthetic course resource. " * 85) for i in range(72)],
}, separators=(",", ":")).encode()
assert 128 * KIB < len(DENSE) < MIB


@dataclass(frozen=True)
class Case:
    name: str
    path: str
    expected_status: int
    size: int = 0
    content_type: str = JSON
    waf_block: bool = False
    dense: bool = False

    @property
    def expect_import_marker(self):
        return self.path == IMPORT and self.expected_status == 204

    def body(self):
        if not 0 <= self.size <= MAX_REQUEST:
            raise ValueError("Body size is outside the authorized test range")
        if self.size == 0:
            return b""
        if self.content_type != JSON:
            return b"Synthetic fixture.".ljust(self.size, b" ")
        if self.size < len(JSON_FIXTURE):
            raise ValueError("JSON size is smaller than the fixture document")
        if self.dense:
            return DENSE
        return JSON_FIXTURE.ljust(self.size, b" ")


CASES = (
    Case("ordinary homepage", "/", 200),
    Case("ordinary small POST", DYNAMIC, 200, 256),
    Case("ordinary non-file cap", DYNAMIC, 400, 128 * KIB + 1),
    Case("ordinary total cap", DYNAMIC, 413, MIB + 1),
    Case("import with trailing slash", IMPORT + "/", 400, 128 * KIB + 1),
    Case("non-POST on import URI", IMPORT, 415),
    Case("non-JSON on import URI", IMPORT, 415, 256, "text/plain"),
    Case("import fixture preflight", IMPORT, 204, 256),
    Case("import remains behind WAF", IMPORT, 403, 256, waf_block=True),
    Case("multi-item import", IMPORT, 204, len(DENSE), dense=True),
    Case("import above ordinary total cap", IMPORT, 204, MIB + 1),
    Case("import at exactly 8 MiB", IMPORT, 204, IMPORT_LIMIT),
    Case("import one byte above 8 MiB", IMPORT, 413, MAX_REQUEST),
)


def curl_command(host, case):
    if host not in CANARIES:
        raise ValueError("Only the named staging canaries are allowed")
    command = [
        "curl", "--disable", "--noproxy", "*", "--proto", "=https", "--http1.1",
        "--silent", "--connect-timeout", "6", "--max-time", "25",
        "--user-agent", "website-canary-body-check/1",
        "--output", os.devnull,
        "--write-out", f"%{{response_code}}\n%{{size_upload}}\n%header{{{MARKER}}}\n",
    ]
    if case.size:
        command.extend((
            "--request", "POST", "--upload-file", "-",
            "--header", f"Content-Type: {case.content_type}",
            "--header", f"Content-Length: {case.size}",
            "--header", "Transfer-Encoding:",
            "--header", "Expect: 100-continue",
        ))
    if case.waf_block:
        command.extend(("--header", "X-Canary-WAF-Probe: block"))
    return [*command, f"https://{host}{case.path}"]


def check(host, case):
    # Ignore any ambient TLS key logging configuration.
    env = dict(os.environ)
    env.pop("SSLKEYLOGFILE", None)
    result = subprocess.run(
        curl_command(host, case), input=case.body(), stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, env=env, timeout=30, check=False,
    )
    if result.returncode:
        raise RuntimeError(f"{case.name}: HTTPS transfer failed (curl {result.returncode})")
    status, uploaded, marker = result.stdout.split(b"\n")[:3]
    tagged = marker == b"accepted"
    print(f"{case.name:<35} declared={case.size:>7} uploaded={int(uploaded):>7} "
          f"HTTP {int(status)} import_marker={'yes' if tagged else 'no'}", flush=True)
    if int(status) != case.expected_status:
        raise RuntimeError(f"{case.name}: expected HTTP {case.expected_status}, got {int(status)}")
    if marker != (b"accepted" if case.expect_import_marker else b""):
        raise RuntimeError(f"{case.name}: unexpected import fixture marker")
    if int(uploaded) > case.size or (case.expect_import_marker and int(uploaded) != case.size):
        raise RuntimeError(f"{case.name}: uploaded byte count did not match expectations")


def offline_check():
    for case in CASES:
        body = case.body()
        if len(body) != case.size:
            raise RuntimeError(f"{case.name}: incorrect generated byte count")
        if case.size and case.content_type == JSON and json.loads(body) != json.loads(DENSE if case.dense else JSON_FIXTURE):
            raise RuntimeError(f"{case.name}: fixture is not the expected dry-run JSON")
        print(f"{case.name:<35} {case.size:>7} bytes -> expected HTTP {case.expected_status}")
    print("Offline fixture checks passed. No requests sent.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", choices=CANARIES, metavar="CANARY",
                        help="send the checks to one approved staging hostname")
    args = parser.parse_args()
    if args.run is None:
        offline_check()
        return
    try:
        for index, case in enumerate(CASES):
            if index:
                # The exact import router has a separate one-request-per-second limit.
                time.sleep(1.2)
            check(args.run, case)
    except (RuntimeError, ValueError, OSError, subprocess.TimeoutExpired) as error:
        # Keep server data and curl invocation details out of diagnostics.
        message = str(error) if isinstance(error, RuntimeError) else "HTTPS check failed"
        raise SystemExit(message) from None


if __name__ == "__main__":
    main()
