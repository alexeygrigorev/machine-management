#!/usr/bin/env python3
"""Safely add and verify guarded apex/www origin routes on contabo-a.

Preserves existing rolling backends, middlewares, credentials, dev isolation,
and deny routers in /data/coolify/proxy/dynamic/origin-enforce.yml.
Never prints X-Origin-Verify tokens or HTTP response bodies.
"""
import argparse
import copy
from datetime import datetime, timezone
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import yaml

from origin_transport import Refused
import verify_origin

ENFORCE_PATH = "/data/coolify/proxy/dynamic/origin-enforce.yml"
APEX_TARGETS = (
    ("websiteapex", "datatalks.club"),
    ("websitewww", "www.datatalks.club"),
)
HEADER_RE = re.compile(r"Header\(`X-Origin-Verify`,\s*`([A-Za-z0-9_=-]{16,128})`\)")


def extract_verify_headers(rule):
    """Return validated X-Origin-Verify header values from a Traefik rule."""
    if not isinstance(rule, str):
        raise Refused("router rule must be a string")
    headers = HEADER_RE.findall(rule)
    if not headers:
        raise Refused("no valid X-Origin-Verify header found in origin-websiteprod-allow-tls")
    return headers


def build_apex_routes(data, tls_mode="letsencrypt"):
    """Return (updated_config, changed) with guarded apex/www routes added."""
    if tls_mode not in ("letsencrypt", "file"):
        raise Refused(f"unsupported tls_mode: {tls_mode}")
    if not isinstance(data, dict):
        raise Refused("origin-enforce.yml root must be a mapping")
    updated = copy.deepcopy(data)
    http_cfg = updated.get("http")
    if not isinstance(http_cfg, dict):
        raise Refused("missing http section in origin-enforce.yml")
    middlewares = http_cfg.get("middlewares")
    routers = http_cfg.get("routers")
    if not isinstance(middlewares, dict) or not isinstance(routers, dict):
        raise Refused("missing http.middlewares or http.routers in origin-enforce.yml")

    required = (
        "origin-websiteprod-allow-http",
        "origin-websiteprod-allow-tls",
        "origin-websiteprod-deny-http",
        "origin-websiteprod-deny-tls",
        "origin-websitedev-allow-tls",
    )
    for name in required:
        if not isinstance(routers.get(name), dict):
            raise Refused(f"missing required baseline router {name}")

    prod_allow_http = routers["origin-websiteprod-allow-http"]
    prod_allow_tls = routers["origin-websiteprod-allow-tls"]
    prod_deny_http = routers["origin-websiteprod-deny-http"]
    prod_deny_tls = routers["origin-websiteprod-deny-tls"]
    dev_allow_tls = routers["origin-websitedev-allow-tls"]

    prod_svc = prod_allow_tls.get("service")
    dev_svc = dev_allow_tls.get("service")
    if not prod_svc or not dev_svc or prod_svc == dev_svc:
        raise Refused("website prod/dev service isolation check failed")
    for name in ("origin-websiteprod-allow-http", "origin-websiteprod-deny-http", "origin-websiteprod-deny-tls"):
        if routers[name].get("service") != prod_svc:
            raise Refused(f"unexpected service on {name}")
    if "tls" not in prod_allow_tls or "tls" not in prod_deny_tls:
        raise Refused("missing tls block on origin-websiteprod TLS routers")

    headers = extract_verify_headers(prod_allow_tls.get("rule", ""))
    header_expr = " || ".join(f"Header(`X-Origin-Verify`, `{h}`)" for h in headers)

    changed = False
    for slug, host in APEX_TARGETS:
        deny_mw_name = f"origin-{slug}-deny"
        deny_mw = {"ipAllowList": {"sourceRange": ["127.0.0.1/32"]}}
        if middlewares.get(deny_mw_name) != deny_mw:
            middlewares[deny_mw_name] = deny_mw
            changed = True

        allow_http = {
            "rule": f"Host(`{host}`) && ({header_expr} || PathPrefix(`/.well-known/acme-challenge/`))",
            "service": prod_svc,
            "entryPoints": ["http"],
            "priority": 200,
        }
        if "middlewares" in prod_allow_http:
            allow_http["middlewares"] = copy.deepcopy(prod_allow_http["middlewares"])

        allow_tls_block = {} if tls_mode == "file" else copy.deepcopy(prod_allow_tls["tls"])
        deny_tls_block = {} if tls_mode == "file" else copy.deepcopy(prod_deny_tls["tls"])

        allow_tls = {
            "rule": f"Host(`{host}`) && ({header_expr})",
            "service": prod_svc,
            "entryPoints": ["https"],
            "priority": 200,
            "tls": allow_tls_block,
        }
        if "middlewares" in prod_allow_tls:
            allow_tls["middlewares"] = copy.deepcopy(prod_allow_tls["middlewares"])

        deny_http = {
            "rule": f"Host(`{host}`)",
            "service": prod_svc,
            "middlewares": [deny_mw_name],
            "entryPoints": ["http"],
            "priority": 150,
        }
        deny_tls = {
            "rule": f"Host(`{host}`)",
            "service": prod_svc,
            "middlewares": [deny_mw_name],
            "entryPoints": ["https"],
            "priority": 150,
            "tls": deny_tls_block,
        }

        expected_routers = {
            f"origin-{slug}-allow-http": allow_http,
            f"origin-{slug}-allow-tls": allow_tls,
            f"origin-{slug}-deny-http": deny_http,
            f"origin-{slug}-deny-tls": deny_tls,
        }
        for rname, rcfg in expected_routers.items():
            if routers.get(rname) != rcfg:
                routers[rname] = rcfg
                changed = True

    return updated, changed


def redact_yaml(data):
    """Serialize YAML with X-Origin-Verify values redacted."""
    rendered = yaml.safe_dump(data, sort_keys=False)
    return HEADER_RE.sub("Header(`X-Origin-Verify`, `<REDACTED>`)", rendered)


def atomic_write_remote(host, target_path, content):
    """Atomically write root-owned 0600 content to target_path via stdin."""
    program = """import os, pathlib, sys, tempfile
target = pathlib.Path(sys.argv[1])
with tempfile.NamedTemporaryFile(dir=target.parent, prefix='.origin-enforce-', suffix='.tmp', mode='w', delete=False) as f:
    f.write(sys.stdin.read())
    tmp = pathlib.Path(f.name)
os.chmod(tmp, 0o600)
os.chown(tmp, 0, 0)
os.replace(tmp, target)
"""
    cmd = "sudo python3 -c " + shlex.quote(program) + " " + shlex.quote(target_path)
    result = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, cmd],
        input=content, capture_output=True, text=True, timeout=30,
    )
    if result.returncode:
        raise Refused("remote atomic write failed")


def restore_backup_remote(host, backup_path):
    """Atomically restore a 0600 root-owned backup on host."""
    if not backup_path.startswith(f"{ENFORCE_PATH}.bak-"):
        raise Refused("backup path outside allowed origin-enforce.yml.bak-* prefix")
    program = """import os, pathlib, shutil, sys, tempfile
src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
if not src.is_file():
    sys.exit(1)
with tempfile.NamedTemporaryFile(dir=dst.parent, prefix='.origin-restore-', suffix='.tmp', delete=False) as f:
    tmp = pathlib.Path(f.name)
shutil.copyfile(src, tmp)
os.chmod(tmp, 0o600)
os.chown(tmp, 0, 0)
os.replace(tmp, dst)
"""
    cmd = "sudo python3 -c " + shlex.quote(program) + " " + shlex.quote(backup_path) + " " + shlex.quote(ENFORCE_PATH)
    verify_origin.ssh(host, cmd)


def check_traefik_logs(host):
    """Fail if recent coolify-proxy logs show non-ACME origin-website* errors."""
    out = verify_origin.ssh(
        host,
        "sudo bash -c \"docker logs coolify-proxy --since 30s 2>&1 "
        "| grep -iE 'error=.*origin-website|routerName=origin-website' "
        "| grep -vi 'Unable to obtain ACME certificate' | head -3 || true\"",
    )
    if out:
        raise Refused("coolify-proxy reported origin-website* configuration errors")


def apply_live(tls_mode="letsencrypt"):
    """Back up origin-enforce.yml on contabo-a, apply apex/www routes, and verify or roll back."""
    host = "contabo-a"
    if verify_origin.ssh(host, "sudo test ! -f /data/coolify/proxy/dynamic/dev-route-guard.yml || printf present") == "present":
        raise Refused("dev-route-guard.yml is still present on contabo-a")
    verify_origin.verify_dev_isolation()

    raw = verify_origin.ssh(host, f"sudo cat {shlex.quote(ENFORCE_PATH)}")
    current = yaml.safe_load(raw)
    updated, changed = build_apex_routes(current, tls_mode=tls_mode)
    if not changed:
        print("Already configured; verifying live state")
        verify_origin.verify()
        return

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup_path = f"{ENFORCE_PATH}.bak-apex-{stamp}"
    verify_origin.ssh(
        host,
        f"sudo install -m 0600 -o root -g root {shlex.quote(ENFORCE_PATH)} {shlex.quote(backup_path)}",
    )
    print(f"Created 0600 backup on {host}: {backup_path}")
    print(f"Rollback command: python3 edge/origin-tls-enforce/ensure_apex_routes.py --rollback {backup_path}")

    try:
        atomic_write_remote(host, ENFORCE_PATH, yaml.safe_dump(updated, sort_keys=False))
        time.sleep(5)
        check_traefik_logs(host)
        verify_origin.verify()
    except Exception:
        print("Verification failed after apply; rolling back automatically", file=sys.stderr)
        restore_backup_remote(host, backup_path)
        time.sleep(5)
        raise
    print("PASS: apex/www guarded origin routes applied and verified on contabo-a")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--canary-file", type=Path, help="Render/validate against a local YAML file")
    group.add_argument("--apply", action="store_true", help="Apply guarded apex/www routes on contabo-a with auto-rollback")
    group.add_argument("--rollback", metavar="BACKUP_PATH", help="Restore a timestamped origin-enforce.yml backup on contabo-a")
    parser.add_argument("--output", type=Path, help="Optional output path for --canary-file")
    parser.add_argument(
        "--tls-mode",
        choices=("letsencrypt", "file"),
        default="letsencrypt",
        help="TLS mode for apex/www routers: 'file' (use website-apex-origin-tls.yml without HTTP-01) or 'letsencrypt'",
    )
    args = parser.parse_args()

    if args.canary_file is not None:
        data = yaml.safe_load(args.canary_file.read_text())
        updated, changed = build_apex_routes(data, tls_mode=args.tls_mode)
        if args.output is not None:
            args.output.write_text(yaml.safe_dump(updated, sort_keys=False))
            print(f"Canary rendered (changed={changed}) to {args.output}")
        else:
            print(f"# Canary preview (changed={changed}, tokens redacted)")
            print(redact_yaml(updated))
        return 0

    if args.rollback is not None:
        restore_backup_remote("contabo-a", args.rollback)
        time.sleep(5)
        check_traefik_logs("contabo-a")
        print(f"PASS: restored {args.rollback} on contabo-a")
        return 0

    apply_live(tls_mode=args.tls_mode)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Refused as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, yaml.YAMLError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: operation unavailable ({type(exc).__name__})", file=sys.stderr)
        sys.exit(1)
