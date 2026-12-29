#!/usr/bin/env python3
"""Exercise Docker DNS withdrawal and recovery on an isolated local canary."""

import argparse
from contextlib import contextmanager
import http.client
import io
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time
import uuid


CANARY = Path(__file__).resolve().parents[1]
IMAGE = "nginx@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce"
STALE = "/static/canary-stale.txt"
TTL_ONLY = "/static/canary-ttl.txt"
COLD = "/static/dns-cold.txt"
PRIVATE = "/static/canary-private.txt"
COOKIE = "/static/canary-cookie.txt"
DOCKER = ["docker", "--context", "default"]
ENV = {key: value for key, value in os.environ.items()
       if key not in {"DOCKER_HOST", "DOCKER_CONTEXT"}}


def docker(*args, check=True):
    return subprocess.run(
        [*DOCKER, *args], env=ENV, check=check, stdin=subprocess.DEVNULL,
        capture_output=True, timeout=30,
    )


@contextmanager
def docker_resource(create, cleanup):
    try:
        yield docker(*create).stdout.decode().strip()
    finally:
        result = docker(*cleanup, check=False)
        if result.returncode and b"no such" not in result.stderr.lower() and (
            b"not found" not in result.stderr.lower()
        ):
            raise RuntimeError(f"Docker cleanup failed for {cleanup[-1]}")


def container(name, network, label, image, config, *options):
    return docker_resource(
        [
            "run", "--pull=never", "--rm", "-d", "--name", name,
            "--label", label, "--label", "traefik.enable=false",
            "--network", network, "--memory", "128m", "--pids-limit", "64",
            "--security-opt", "no-new-privileges:true",
            "--log-opt", "max-size=1m",
            "--mount", f"type=bind,src={config},dst=/etc/nginx/nginx.conf,readonly",
            *options, image, "nginx", "-g", "daemon off; pid /tmp/nginx.pid;",
        ],
        ["stop", "-t", "1", name],
    )


def eventually(description, condition, seconds=15):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        result = condition()
        if result:
            return result
        time.sleep(0.25)
    raise RuntimeError(f"Timed out waiting for {description}")


def require(condition, description):
    if not condition:
        raise RuntimeError(description)


def exchange(cache, path, headers=None, method="GET"):
    options = ["--head"] if method == "HEAD" else []
    for name, value in (headers or {}).items():
        options.extend(["--header", f"{name}: {value}"])
    reply = docker("exec", cache, "curl", "--silent", "--show-error", "--include",
                   "--raw", "--max-time", "8", "--noproxy", "*",
                   "--header", "Host: dns-drill.invalid", *options,
                   f"http://127.0.0.1:8080{path}")
    reader = http.client.HTTPResponse(
        type("Socket", (), {"makefile": lambda *_: io.BytesIO(reply.stdout)})(),
        method=method,
    )
    reader.begin()
    return reader.status, reader.headers, reader.read()


def branded(response):
    status, headers, body = response
    return (status == 503 and headers.get("Cache-Control") == "no-store"
            and headers.get("Retry-After") == "60"
            and b"DataTalks.Club is temporarily unavailable" in body
            and b"We will be right back" in body)


def dns_answer(cache):
    result = docker("exec", cache, "busybox", "nslookup", "-type=A", "origin",
                    "127.0.0.11", check=False)
    return result.returncode, result.stdout + result.stderr


def drill(args, tmp):
    network = f"website-dns-{uuid.uuid4().hex[:12]}"
    cache = f"{network}-cache"
    label = f"agent.session={args.session}"
    cache_conf = tmp / "cache.conf"
    cache_conf.write_text(args.cache_config.read_text().replace(
        "include /etc/nginx/cache-version/namespace.conf;", "default v1;").replace(
        "error_log /dev/null;", "error_log stderr;"))
    origin = (CANARY / "origin.conf").read_text().replace(
        '            return 200 "canary stale fixture',
        '            add_header Vary Accept-Language;\n            return 200 "canary stale fixture',
    )
    old_conf = tmp / "origin-v1.conf"
    old_conf.write_text(origin)
    new_conf = tmp / "origin-v2.conf"
    new_conf.write_text(origin.replace("canary stale fixture", "canary recovered fixture"))
    snapshot = tmp / "snapshot"
    (snapshot / "static").mkdir(parents=True)
    (snapshot / "sitemaps").mkdir()
    (snapshot / "static/dns-cold.txt").write_text("recovered cold object\n")
    (snapshot / "sitemap.xml").write_text("<sitemapindex/>\n")
    # The unprivileged image needs to traverse the host bind-mounted directory.
    tmp.chmod(0o755)
    snapshot_mount = ["--mount", f"type=bind,src={snapshot},dst=/srv/snapshot,readonly"]

    with docker_resource(
        ["network", "create", "--internal", "--label", label, network],
        ["network", "rm", network],
    ):
        with container(cache, network, label, args.image, cache_conf,
                       "--tmpfs", "/var/cache/nginx:size=80m,mode=1777"):
            version = docker("exec", cache, "nginx", "-v").stderr.decode().strip()
            print(version, flush=True)

            with container(f"{network}-v1", network, label, args.image, old_conf,
                           "--network-alias", "origin", *snapshot_mount) as first:
                network_info = json.loads(docker("network", "inspect", network).stdout)[0]
                old_ip = network_info["Containers"][first]["IPv4Address"].split("/")[0]
                subnet = ipaddress.ip_network(network_info["IPAM"]["Config"][0]["Subnet"])
                used = {peer["IPv4Address"].split("/")[0]
                        for peer in network_info["Containers"].values()}
                used.update(config.get("Gateway") for config in network_info["IPAM"]["Config"])
                new_ip = next(str(subnet.broadcast_address - offset)
                              for offset in range(1, subnet.num_addresses - 1)
                              if str(subnet.broadcast_address - offset) not in used)
                eventually("Docker DNS to return the first origin IP",
                           lambda: old_ip.encode() in dns_answer(cache)[1].split())
                eventually("canary upstream readiness",
                           lambda: exchange(cache, "/_canary/dynamic")[0] == 200)
                require(branded(exchange(cache, "/_canary/origin-unavailable")),
                        "Origin HTTP 502 did not reach the branded 503")
                expect_cache(cache, "/sitemap.xml", "MISS", b"<sitemapindex/>")
                sitemap = expect_cache(cache, "/sitemap.xml", "HIT", b"<sitemapindex/>")
                require("Cache-Control" not in sitemap and "X-Accel-Expires" not in sitemap,
                        "Internal sitemap TTL leaked into viewer headers")
                redirect = exchange(cache, "/slack.html")
                require(redirect[0] == 301 and redirect[1]["Location"] == "/slack"
                        and redirect[1]["X-Website-Canary-Cache"] == "MISS",
                        "Relative redirect was changed")
                redirect = exchange(cache, "/slack.html")
                require(redirect[0] == 301 and redirect[1]["Location"] == "/slack"
                        and redirect[1]["X-Website-Canary-Cache"] == "HIT",
                        "Public redirect did not cache")
                for path in (PRIVATE, COOKIE):
                    for _ in range(2):
                        response = exchange(cache, path)
                        require(response[0] == 200 and (
                            response[1]["X-Website-Canary-Cache"] == "MISS"
                        ) and "no-store" in response[1]["Cache-Control"],
                            f"{path} was stored or lost no-store")
                    require(("Set-Cookie" in response[1]) == (path == COOKIE),
                            f"{path} changed the origin's cookie presence")
                warmed_at = time.monotonic()
                expect_cache(cache, STALE, "MISS", b"canary stale fixture")
                expect_cache(cache, STALE, "HIT", b"canary stale fixture")
                expect_cache(cache, TTL_ONLY, "MISS")
                expect_cache(cache, TTL_ONLY, "HIT")
                stale_header = exchange(cache, STALE, method="HEAD")[1]
                require("s-maxage=2, stale-if-error=30" in stale_header["Cache-Control"],
                        "Fixture TTL/stale headers changed")
                vary = {field.strip().lower() for line in stale_header.get_all("Vary", [])
                        for field in line.split(",")}
                require("accept-language" in vary,
                        "Origin Vary did not reach the viewer")
                print(f"healthy Docker DNS A {old_ip}; public MISS → HIT, "
                      "sitemap and relative redirect HIT, private and Set-Cookie MISS "
                      "with no-store", flush=True)

            def missing_dns():
                code, answer = dns_answer(cache)
                for marker in (b"NXDOMAIN", b"SERVFAIL", b"REFUSED"):
                    if code and marker in answer and old_ip.encode() not in answer.split():
                        return marker.decode()
                return None

            missing = eventually("Docker DNS to withdraw the origin A record", missing_dns)
            print(f"withdrawn Docker DNS A: {missing}", flush=True)

            # Wait for the upstream's own DNS state to change. In particular,
            # a refused TCP connection to the last IP is insufficient evidence.
            def unavailable():
                response = exchange(cache, COLD)
                logs = docker("logs", cache).stderr
                return (branded(response) and b"could not be resolved" in logs
                        and (args.baseline or b"upstream prematurely closed connection" in logs))

            eventually("cold branded 503 after Nginx observes missing DNS", unavailable)
            time.sleep(max(0, warmed_at + 7 - time.monotonic()))
            require(branded(exchange(cache, TTL_ONLY)), "TTL-only response served stale")
            if args.baseline:
                require(branded(exchange(cache, STALE)), "Expected the original DNS regression")
                print("baseline expired stale-eligible object: branded 503", flush=True)
            else:
                stale = expect_cache(cache, STALE, "STALE", b"canary stale fixture")
                require("no-store" in stale["Cache-Control"],
                        "Stale response could be stored downstream")
                expect_cache(cache, STALE + "?utm_source=drill", "STALE", b"canary stale fixture")
                require(exchange(cache, STALE, method="HEAD")[1]["X-Website-Canary-Cache"]
                        == "STALE", "HEAD did not share the canonical stale object")
                for headers in ({"Cookie": "drill=1"}, {"Authorization": "Bearer synthetic"},
                                {"Range": "bytes=0-4"}, {"Cache-Control": "no-cache"}):
                    require(branded(exchange(cache, STALE, headers)),
                            "Bypassed request received a stale object")
                require(branded(exchange(cache, STALE + "?preview=1")),
                        "An unknown query received a stale object")
                print("outage: expired eligible 200 STALE (GET, HEAD, tracker); "
                      "cold, TTL-only and bypass requests branded 503 no-store", flush=True)
                # Cross the stale boundary while continuing to hit the object.
                # A stale hit must not extend the saved expiration timestamp.
                while time.monotonic() < warmed_at + 29:
                    time.sleep(min(2, max(0, warmed_at + 29 - time.monotonic())))
                    expect_cache(cache, STALE, "STALE", b"canary stale fixture")
                time.sleep(max(0, warmed_at + 35 - time.monotonic()))
                require(branded(exchange(cache, STALE)), "Stale window did not expire")
                print("outage after stale deadline: branded 503 no-store", flush=True)

            with container(f"{network}-v2", network, label, args.image, new_conf,
                           "--network-alias", "origin", "--ip", new_ip, *snapshot_mount):
                eventually("Docker DNS to return the replacement origin IP",
                           lambda: new_ip.encode() in dns_answer(cache)[1].split())

                def recovered():
                    response = exchange(cache, COLD)
                    return response if response[0] == 200 else None

                _, headers, body = eventually("canary recovery at the new IP", recovered)
                require(headers["X-Website-Canary-Cache"] == "MISS"
                        and body == b"recovered cold object\n",
                        "The cold branded 503 poisoned its cache key")
                expect_cache(cache, COLD, "HIT", b"recovered cold object")
                expect_cache(cache, STALE, "EXPIRED", b"canary recovered fixture")
                expect_cache(cache, STALE, "HIT", b"canary recovered fixture")
                print(f"recovered Docker DNS A {new_ip}; cold 503 → MISS → HIT, "
                      "old object EXPIRED → HIT with replacement body", flush=True)


def expect_cache(cache, path, expected, body_prefix=None):
    status, headers, body = exchange(cache, path)
    actual = headers.get("X-Website-Canary-Cache")
    require(status == 200 and actual == expected
            and (body_prefix is None or body.startswith(body_prefix)),
            f"{path}: expected 200 {expected}, got {status} {actual}")
    return headers


def exit_on_term(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", required=True, help="Registered Hub or native session ID")
    parser.add_argument("--image", default=IMAGE, help="Preloaded Nginx Alpine image with BusyBox")
    parser.add_argument("--cache-config", type=Path, default=CANARY / "cache.conf")
    parser.add_argument("--baseline", action="store_true", help="Expect the original regression")
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, exit_on_term)
    require(re.fullmatch(r"[a-zA-Z0-9._-]+", args.session), "Invalid session ID")
    endpoint = docker("context", "inspect", "default", "--format", "{{.Endpoints.docker.Host}}")
    require(endpoint.stdout.decode().strip() == "unix:///var/run/docker.sock",
            "This drill requires the default local Docker Unix socket")
    docker("image", "inspect", args.image)
    with tempfile.TemporaryDirectory(prefix="website-dns-", dir="/dev/shm") as directory:
        drill(args, Path(directory))
    print("PASS; isolated containers, network and temporary files removed")


if __name__ == "__main__":
    main()
