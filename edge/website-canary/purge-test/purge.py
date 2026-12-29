#!/usr/bin/env python3
"""Rotate the cache namespace of the staged website on this host."""

import argparse
from dataclasses import dataclass
import fcntl
import http.client
from io import BytesIO
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import tempfile
import time
import uuid


STAGE = Path("/opt/website-edge-canary")
HOST = "website-edge-canary.161.97.85.10.sslip.io"
ROUTE = "/static/canary-purge.txt"
BASELINE = b"canary purge baseline\n"
VERSION = r"(?:v1|p-[0-9a-f]{32})"
VERSION_HEADER = "X-Website-Canary-Cache-Version"
CACHE_HEADER = "X-Website-Canary-Cache"
COMPOSE = (
    "docker", "--host=unix:///var/run/docker.sock", "compose",
    "--project-name", "website-edge-canary", "--project-directory", str(STAGE),
    "-f", str(STAGE / "compose.yml"),
)
ENV = {key: value for key, value in os.environ.items()
       if key not in {"DOCKER_CONTEXT", "DOCKER_HOST"}}


@dataclass(frozen=True)
class Probe:
    version: str
    cache: str
    body: bytes


def staged_file(path):
    if path.resolve(strict=True) != path or not path.is_file():
        raise RuntimeError(f"Expected a regular staged file at {path}")
    return path


def installed_version(path):
    with path.open("rb") as stream:
        match = re.fullmatch(rb"default (" + VERSION.encode() + rb");\n", stream.read(80))
    if not match:
        raise RuntimeError("Unexpected staged namespace file format")
    return match[1].decode()


def replace_file(path, data):
    metadata = staged_file(path).stat()
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            if (metadata.st_uid, metadata.st_gid) != (os.geteuid(), os.getegid()):
                os.fchown(stream.fileno(), metadata.st_uid, metadata.st_gid)
            os.fchmod(stream.fileno(), stat.S_IMODE(metadata.st_mode))
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temporary, path)
            directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            temporary.unlink(missing_ok=True)


def cache_exec(description, *args):
    try:
        return subprocess.run(
            (*COMPOSE, "exec", "-T", "cache", *args), cwd=STAGE, env=ENV,
            stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=12,
        ).stdout
    except (subprocess.SubprocessError, OSError) as exc:
        raise RuntimeError(f"Staged cache {description} failed") from exc


def probe():
    response = cache_exec(
        "fixture probe", "curl", "--silent", "--show-error", "--include",
        "--max-time", "3", "--max-filesize", "1024", "--noproxy", "*",
        "--header", f"Host: {HOST}", "--header", "Connection: close",
        f"http://127.0.0.1:8080{ROUTE}",
    )
    header, separator, body = response.partition(b"\r\n\r\n")
    status, _, fields = header.partition(b"\r\n")
    if not separator or not re.fullmatch(rb"HTTP/1\.[01] 200(?: .*)?", status):
        raise RuntimeError("Staged purge fixture did not return HTTP 200")
    headers = http.client.parse_headers(BytesIO(fields + b"\r\n\r\n"))
    versions = headers.get_all(VERSION_HEADER, [])
    if len(versions) != 1 or not re.fullmatch(VERSION, versions[0]):
        raise RuntimeError("Staged cache namespace response header is missing or invalid")
    return Probe(versions[0], headers.get(CACHE_HEADER, ""), body)


def rotate(path):
    installed_version(path)
    cache_exec("configuration check", "nginx", "-t")
    version = f"p-{uuid.uuid4().hex}"
    try:
        replace_file(path, f"default {version};\n".encode())
        cache_exec("candidate configuration check", "nginx", "-t")
        cache_exec("reload", "nginx", "-s", "reload")
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            response = probe()
            if response.version == version:
                print(f"Active cache namespace {version}", flush=True)
                return response
            time.sleep(0.25)
        raise RuntimeError("Timed out waiting for the new namespace")
    except (RuntimeError, OSError) as exc:
        raise RuntimeError(
            f"{exc}. Inspect the staged cache and rerun purge to allocate a fresh namespace."
        ) from exc


def verify(response, version, body, cache):
    if response != Probe(version, cache, body):
        raise RuntimeError(f"Expected {cache} with the intended fixture body in {version}")


def rehearse(namespace):
    fixture = staged_file(STAGE / "snapshot" / ROUTE.lstrip("/"))
    with fixture.open("rb") as stream:
        original = stream.read(len(BASELINE) + 1)
    if original != BASELINE:
        raise RuntimeError("Staged purge fixture does not contain its synthetic baseline")
    initial = installed_version(namespace)
    probe()
    verify(probe(), initial, original, "HIT")
    updated = f"canary purge rehearsal {uuid.uuid4().hex}\n".encode()
    changed = None
    try:
        replace_file(fixture, updated)
        verify(probe(), initial, original, "HIT")
        changed = rotate(namespace)
        if changed.version == initial:
            raise RuntimeError("Content update reused the initial namespace")
        verify(changed, changed.version, updated, "MISS")
        verify(probe(), changed.version, updated, "HIT")
        print("Changed fixture cached in a fresh namespace", flush=True)
    finally:
        replace_file(fixture, original)
        rolled_back = rotate(namespace)
        if rolled_back.version == initial or (changed and rolled_back.version == changed.version):
            raise RuntimeError("Content rollback reused a prior namespace")
        verify(rolled_back, rolled_back.version, original, "MISS")
        verify(probe(), rolled_back.version, original, "HIT")
        print("Original fixture restored and cached in a fresh namespace", flush=True)


def interrupted(_signum, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("purge", "rehearse"))
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, interrupted)
    try:
        if Path.cwd().resolve() != STAGE:
            raise RuntimeError(f"Run from {STAGE} on the staged host")
        staged_file(STAGE / "compose.yml")
        namespace = staged_file(STAGE / "cache-version" / "namespace.conf")
        lock_path = namespace.parent / ".purge.lock"
        fd = os.open(lock_path, os.O_NOFOLLOW | os.O_CREAT | os.O_RDWR, 0o600)
        with os.fdopen(fd, "rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("Another staged cache purge or rehearsal is in progress") from exc
            if args.action == "rehearse":
                rehearse(namespace)
            else:
                probe()
                rotate(namespace)
    except (RuntimeError, OSError) as exc:
        parser.exit(1, f"{exc}\n")
    except KeyboardInterrupt:
        parser.exit(130, "Interrupted. Check the stage and use a fresh purge if needed.\n")


if __name__ == "__main__":
    main()
