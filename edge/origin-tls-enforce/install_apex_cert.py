#!/usr/bin/env python3
"""Root-safe installation, reload verification, and rollback of apex/www origin TLS certs.

Installs a publicly trusted fullchain/privkey pair for datatalks.club and
www.datatalks.club onto contabo-a under /data/coolify/proxy/website-apex-origin/
(dir 0700 root:root, files 0600 root:root) and writes a Traefik file-provider
TLS config (/data/coolify/proxy/dynamic/website-apex-origin-tls.yml, 0600 root:root)
so coolify-proxy reloads without restarting.

Security invariants:
- Private keys are passed over stdin only (never argv, never world-readable tmp).
- Never prints private keys, X-Origin-Verify tokens, or Traefik logs.
- Refuses self-signed, expired, mismatched, or SAN-incomplete certificates before
  touching contabo-a.
- Verifies viewer-SNI OpenSSL chain + fingerprint match + X-Origin-Verify routes
  after install, and rolls back automatically on any failure.
"""
import argparse
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time

from origin_transport import Refused
import verify_origin

CONTABO_HOST = "contabo-a"
CONTABO_IP = "169.58.119.163"
REMOTE_CERTS_PARENT = "/data/coolify/proxy"
REMOTE_CERTS_DIR = f"{REMOTE_CERTS_PARENT}/website-apex-origin"
REMOTE_CERT_PATH = f"{REMOTE_CERTS_DIR}/fullchain.pem"
REMOTE_KEY_PATH = f"{REMOTE_CERTS_DIR}/privkey.pem"
REMOTE_TLS_DYNAMIC_PATH = "/data/coolify/proxy/dynamic/website-apex-origin-tls.yml"
CONTAINER_CERT_PATH = "/traefik/website-apex-origin/fullchain.pem"
CONTAINER_KEY_PATH = "/traefik/website-apex-origin/privkey.pem"
REQUIRED_SANS = ("datatalks.club", "www.datatalks.club")
BASELINE_SNI_HOSTS = (
    "origin.website.datatalks.club",
    "prod.datatalks.club",
    "datatalks.club",
    "www.datatalks.club",
)
MIN_VALID_DAYS = 14
CERT_BLOCK_RE = re.compile(
    r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", re.DOTALL
)
KEY_BLOCK_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    re.DOTALL,
)
BACKUP_PREFIX = f"{REMOTE_CERTS_DIR}.bak-"


@dataclass(frozen=True)
class CertMetadata:
    subject: str
    issuer: str
    not_after: datetime
    fingerprint_sha256: str
    sans: tuple[str, ...]


def split_pem_certs(fullchain_pem: str) -> list[str]:
    blocks = CERT_BLOCK_RE.findall(fullchain_pem)
    if not blocks:
        raise Refused("certificate file contains no PEM certificate blocks")
    return blocks


def _run_openssl(args: list[str], stdin_text: str | None = None) -> str:
    result = subprocess.run(
        ["openssl", *args],
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=20,
    )
    if result.returncode != 0:
        raise Refused(f"openssl {args[0]} failed")
    return result.stdout


def parse_openssl_not_after(raw: str) -> datetime:
    cleaned = raw.strip()
    if cleaned.startswith("notAfter="):
        cleaned = cleaned.split("=", 1)[1].strip()
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b  %d %H:%M:%S %Y %Z"):
        try:
            return datetime.strptime(cleaned, fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            continue
    raise Refused(f"unparseable certificate notAfter timestamp: {cleaned}")


def parse_sans(x509_text: str) -> tuple[str, ...]:
    sans: list[str] = []
    for match in re.finditer(r"DNS:([A-Za-z0-9*.-]+)", x509_text):
        host = match.group(1).lower()
        if host not in sans:
            sans.append(host)
    return tuple(sans)


def validate_cert_pair(
    fullchain_pem: str,
    privkey_pem: str,
    *,
    require_public_ca: bool = True,
    min_valid_days: int = MIN_VALID_DAYS,
    now: datetime | None = None,
) -> CertMetadata:
    """Validate PEM cert chain, key match, SAN coverage, expiry, and public CA trust."""
    certs = split_pem_certs(fullchain_pem)
    if not KEY_BLOCK_RE.search(privkey_pem):
        raise Refused("key file contains no PEM private key block")

    leaf_pem = certs[0] + "\n"
    chain_pem = "\n".join(certs[1:]) + "\n" if len(certs) > 1 else ""

    leaf_pub = _run_openssl(["x509", "-noout", "-pubkey"], stdin_text=leaf_pem).strip()
    key_pub = _run_openssl(["pkey", "-pubout"], stdin_text=privkey_pem).strip()
    if not leaf_pub or leaf_pub != key_pub:
        raise Refused("private key does not match leaf certificate public key")

    meta_out = _run_openssl(
        ["x509", "-noout", "-subject", "-issuer", "-enddate", "-fingerprint", "-sha256"],
        stdin_text=leaf_pem,
    )
    subject = ""
    issuer = ""
    not_after_raw = ""
    fingerprint = ""
    for line in meta_out.splitlines():
        if line.startswith("subject="):
            subject = line.split("=", 1)[1].strip()
        elif line.startswith("issuer="):
            issuer = line.split("=", 1)[1].strip()
        elif line.startswith("notAfter="):
            not_after_raw = line
        elif "Fingerprint=" in line:
            fingerprint = line.split("=", 1)[1].strip().upper()

    if not not_after_raw or not fingerprint:
        raise Refused("failed to extract certificate expiry or fingerprint")

    not_after = parse_openssl_not_after(not_after_raw)
    ref_now = now or datetime.now(timezone.utc)
    if not_after <= ref_now + timedelta(days=min_valid_days):
        raise Refused(
            f"certificate expires too soon ({not_after.isoformat()}; minimum {min_valid_days}d required)"
        )

    ext_out = _run_openssl(["x509", "-noout", "-ext", "subjectAltName"], stdin_text=leaf_pem)
    sans = parse_sans(ext_out)
    missing = [h for h in REQUIRED_SANS if h not in sans]
    if missing:
        raise Refused(f"certificate missing required SANs: {', '.join(missing)}")

    if require_public_ca:
        with tempfile.TemporaryDirectory(prefix="apex-cert-verify-") as tmpdir:
            os.chmod(tmpdir, 0o700)
            leaf_file = Path(tmpdir) / "leaf.pem"
            leaf_file.write_text(leaf_pem)
            cmd = ["verify"]
            if chain_pem:
                chain_file = Path(tmpdir) / "chain.pem"
                chain_file.write_text(chain_pem)
                cmd += ["-untrusted", str(chain_file)]
            cmd.append(str(leaf_file))
            result = subprocess.run(
                ["openssl", *cmd], capture_output=True, text=True, timeout=20
            )
            if result.returncode != 0:
                raise Refused(
                    "certificate failed public CA trust verification (self-signed or incomplete chain)"
                )

    return CertMetadata(
        subject=subject,
        issuer=issuer,
        not_after=not_after,
        fingerprint_sha256=fingerprint,
        sans=sans,
    )


def render_tls_dynamic_yaml(fingerprint_sha256: str, installed_at: str) -> str:
    """Render Traefik file-provider TLS certificate config."""
    return (
        "# Managed by edge/origin-tls-enforce/install_apex_cert.py\n"
        f"# Installed: {installed_at} sha256:{fingerprint_sha256}\n"
        "tls:\n"
        "  certificates:\n"
        f"    - certFile: {CONTAINER_CERT_PATH}\n"
        f"      keyFile: {CONTAINER_KEY_PATH}\n"
    )


def probe_sni_openssl(host: str, ip: str = CONTABO_IP, port: int = 443) -> tuple[str, str, str]:
    """Connect with raw OpenSSL SNI, verify public CA trust, and return (subject, issuer, sha256)."""
    if not re.fullmatch(r"[A-Za-z0-9.-]+", host):
        raise Refused(f"invalid SNI host: {host}")
    conn = subprocess.run(
        [
            "openssl",
            "s_client",
            "-servername",
            host,
            "-connect",
            f"{ip}:{port}",
            "-verify_return_error",
            "-verify_hostname",
            host,
        ],
        input="",
        capture_output=True,
        text=True,
        timeout=15,
    )
    if conn.returncode != 0:
        raise Refused(f"OpenSSL SNI verification failed for {host} at {ip}:{port}")
    certs = CERT_BLOCK_RE.findall(conn.stdout)
    if not certs:
        raise Refused(f"no certificate returned by {ip}:{port} for SNI {host}")
    leaf_pem = certs[0] + "\n"
    meta = _run_openssl(
        ["x509", "-noout", "-subject", "-issuer", "-fingerprint", "-sha256"],
        stdin_text=leaf_pem,
    )
    subject = ""
    issuer = ""
    fingerprint = ""
    for line in meta.splitlines():
        if line.startswith("subject="):
            subject = line.split("=", 1)[1].strip()
        elif line.startswith("issuer="):
            issuer = line.split("=", 1)[1].strip()
        elif "Fingerprint=" in line:
            fingerprint = line.split("=", 1)[1].strip().upper()
    if not fingerprint:
        raise Refused(f"failed to read served certificate fingerprint for {host}")
    return subject, issuer, fingerprint


def install_canary(
    canary_dir: Path,
    fullchain_pem: str,
    privkey_pem: str,
    meta: CertMetadata,
) -> Path:
    """Install cert/key and dynamic YAML into a local canary directory with 0700/0600 modes."""
    os.umask(0o077)
    certs_dir = canary_dir / "website-apex-origin"
    dynamic_dir = canary_dir / "dynamic"
    certs_dir.mkdir(parents=True, exist_ok=True)
    dynamic_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(certs_dir, 0o700)
    os.chmod(dynamic_dir, 0o700)

    def _atomic_write(target: Path, content: str) -> None:
        with tempfile.NamedTemporaryFile(
            dir=target.parent, prefix=f".{target.name}.", suffix=".tmp", mode="w", delete=False
        ) as handle:
            handle.write(content)
            tmp = Path(handle.name)
        os.chmod(tmp, 0o600)
        os.replace(tmp, target)

    installed_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    dynamic_yaml = render_tls_dynamic_yaml(meta.fingerprint_sha256, installed_at)
    _atomic_write(certs_dir / "fullchain.pem", fullchain_pem)
    _atomic_write(certs_dir / "privkey.pem", privkey_pem)
    _atomic_write(dynamic_dir / "website-apex-origin-tls.yml", dynamic_yaml)
    return dynamic_dir / "website-apex-origin-tls.yml"


def install_remote_cert(
    host: str,
    fullchain_pem: str,
    privkey_pem: str,
    dynamic_yaml: str,
    stamp: str,
) -> str:
    """Atomically install root-owned 0600 cert/key/dynamic config via stdin; return backup dir or 'none'."""
    program = """import json, os, pathlib, shutil, sys, tempfile
os.umask(0o077)
payload = json.loads(sys.stdin.read())
certs_parent = pathlib.Path(payload["certs_parent"])
certs_dir = pathlib.Path(payload["certs_dir"])
cert_path = pathlib.Path(payload["cert_path"])
key_path = pathlib.Path(payload["key_path"])
dynamic_path = pathlib.Path(payload["dynamic_path"])
backup_dir = pathlib.Path(payload["backup_dir"])

certs_dir.mkdir(parents=True, exist_ok=True)
os.chown(certs_dir, 0, 0)
os.chmod(certs_dir, 0o700)

had_existing = any(p.is_file() for p in (cert_path, key_path, dynamic_path))
if had_existing:
    backup_dir.mkdir(parents=True, exist_ok=False)
    os.chown(backup_dir, 0, 0)
    os.chmod(backup_dir, 0o700)
    for src, name in (
        (cert_path, "fullchain.pem"),
        (key_path, "privkey.pem"),
        (dynamic_path, "website-apex-origin-tls.yml"),
    ):
        if src.is_file():
            dst = backup_dir / name
            shutil.copyfile(src, dst)
            os.chown(dst, 0, 0)
            os.chmod(dst, 0o600)

def atomic_write(target: pathlib.Path, content: str) -> None:
    with tempfile.NamedTemporaryFile(
        dir=target.parent, prefix=f".{target.name}.", suffix=".tmp", mode="w", delete=False
    ) as f:
        f.write(content)
        tmp = pathlib.Path(f.name)
    os.chmod(tmp, 0o600)
    os.chown(tmp, 0, 0)
    os.replace(tmp, target)

atomic_write(cert_path, payload["fullchain"])
atomic_write(key_path, payload["privkey"])
atomic_write(dynamic_path, payload["dynamic_yaml"])
print(str(backup_dir) if had_existing else "none")
"""
    backup_dir = f"{BACKUP_PREFIX}{stamp}"
    payload = json.dumps(
        {
            "certs_parent": REMOTE_CERTS_PARENT,
            "certs_dir": REMOTE_CERTS_DIR,
            "cert_path": REMOTE_CERT_PATH,
            "key_path": REMOTE_KEY_PATH,
            "dynamic_path": REMOTE_TLS_DYNAMIC_PATH,
            "backup_dir": backup_dir,
            "fullchain": fullchain_pem,
            "privkey": privkey_pem,
            "dynamic_yaml": dynamic_yaml,
        }
    )
    cmd = "sudo python3 -c " + shlex.quote(program)
    result = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, cmd],
        input=payload,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if result.returncode != 0:
        raise Refused("remote root-safe certificate installation failed")
    return result.stdout.strip()


def rollback_remote_cert(host: str, backup_ref: str) -> None:
    """Restore a previous root-owned backup directory, or remove newly installed files if 'remove'/'none'."""
    if backup_ref not in ("none", "remove") and not backup_ref.startswith(BACKUP_PREFIX):
        raise Refused("rollback path outside allowed website-apex-origin.bak-* prefix")
    program = """import os, pathlib, shutil, sys, tempfile
os.umask(0o077)
backup_ref = sys.argv[1]
cert_path = pathlib.Path(sys.argv[2])
key_path = pathlib.Path(sys.argv[3])
dynamic_path = pathlib.Path(sys.argv[4])

def atomic_copy(src: pathlib.Path, dst: pathlib.Path) -> None:
    with tempfile.NamedTemporaryFile(
        dir=dst.parent, prefix=f".{dst.name}.", suffix=".tmp", mode="w", delete=False
    ) as f:
        tmp = pathlib.Path(f.name)
    shutil.copyfile(src, tmp)
    os.chmod(tmp, 0o600)
    os.chown(tmp, 0, 0)
    os.replace(tmp, dst)

if backup_ref in ("none", "remove"):
    for p in (dynamic_path, cert_path, key_path):
        if p.exists():
            p.unlink()
else:
    bdir = pathlib.Path(backup_ref)
    if not bdir.is_dir():
        sys.exit(1)
    for name, dst in (
        ("fullchain.pem", cert_path),
        ("privkey.pem", key_path),
        ("website-apex-origin-tls.yml", dynamic_path),
    ):
        src = bdir / name
        if src.is_file():
            atomic_copy(src, dst)
        elif dst.exists():
            dst.unlink()
"""
    cmd = " ".join(
        [
            "sudo python3 -c",
            shlex.quote(program),
            shlex.quote(backup_ref),
            shlex.quote(REMOTE_CERT_PATH),
            shlex.quote(REMOTE_KEY_PATH),
            shlex.quote(REMOTE_TLS_DYNAMIC_PATH),
        ]
    )
    verify_origin.ssh(host, cmd)


def verify_remote_permissions(host: str) -> None:
    """Confirm root:root ownership and 0700/0600 modes on contabo-a."""
    cmd = f"""sudo python3 - <<'PY'
import pathlib, sys
d = pathlib.Path({REMOTE_CERTS_DIR!r})
files = [
    pathlib.Path({REMOTE_CERT_PATH!r}),
    pathlib.Path({REMOTE_KEY_PATH!r}),
    pathlib.Path({REMOTE_TLS_DYNAMIC_PATH!r}),
]
if not d.is_dir() or d.stat().st_uid != 0 or (d.stat().st_mode & 0o777) != 0o700:
    sys.exit(1)
for f in files:
    if not f.is_file() or f.stat().st_uid != 0 or (f.stat().st_mode & 0o777) != 0o600:
        sys.exit(1)
PY"""
    verify_origin.ssh(host, cmd)


def wait_for_sni_reload(expected_fingerprint: str, attempts: int = 6, delay: float = 3.0) -> None:
    """Wait until Traefik serves the installed certificate on both apex and www viewer SNI."""
    last_error: Exception | None = None
    for idx in range(attempts):
        try:
            for host in REQUIRED_SANS:
                _, _, served_fp = probe_sni_openssl(host, CONTABO_IP)
                if served_fp != expected_fingerprint:
                    raise Refused(
                        f"{host} served fingerprint {served_fp}, expected {expected_fingerprint}"
                    )
            for host in ("origin.website.datatalks.club", "prod.datatalks.club"):
                probe_sni_openssl(host, CONTABO_IP)
            return
        except Refused as exc:
            last_error = exc
            if idx + 1 < attempts:
                time.sleep(delay)
    raise Refused(f"Traefik did not reload expected apex/www certificate: {last_error}")


def apply_live(cert_path: Path, key_path: Path) -> None:
    """Validate locally, install atomically on contabo-a, verify reload + routes, or roll back."""
    fullchain_pem = cert_path.read_text()
    privkey_pem = key_path.read_text()
    meta = validate_cert_pair(fullchain_pem, privkey_pem, require_public_ca=True)
    print(
        f"Validated certificate: subject={meta.subject} issuer={meta.issuer} "
        f"notAfter={meta.not_after.isoformat()} sha256={meta.fingerprint_sha256}"
    )

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    installed_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    dynamic_yaml = render_tls_dynamic_yaml(meta.fingerprint_sha256, installed_at)

    backup_ref = install_remote_cert(
        CONTABO_HOST, fullchain_pem, privkey_pem, dynamic_yaml, stamp
    )
    print(f"Installed root-safe apex/www certificate on {CONTABO_HOST} (backup={backup_ref})")
    print(
        f"Rollback command: python3 edge/origin-tls-enforce/install_apex_cert.py --rollback {backup_ref}"
    )

    try:
        verify_remote_permissions(CONTABO_HOST)
        wait_for_sni_reload(meta.fingerprint_sha256)
        verify_origin.verify()
    except Exception:
        print("Post-install verification failed; rolling back automatically", file=sys.stderr)
        rollback_remote_cert(CONTABO_HOST, backup_ref)
        raise

    print("PASS: apex/www public CA certificate installed, reloaded, and verified on contabo-a")


def verify_sni_all() -> None:
    """Read-only raw OpenSSL SNI check for all four website origin/viewer hostnames."""
    failures: list[str] = []
    for host in BASELINE_SNI_HOSTS:
        try:
            subject, issuer, fp = probe_sni_openssl(host, CONTABO_IP)
            print(f"PASS: SNI {host} -> subject={subject} issuer={issuer} sha256={fp}")
        except Refused as exc:
            print(f"FAIL: SNI {host} -> {exc}", file=sys.stderr)
            failures.append(host)
    if failures:
        raise Refused(f"untrusted or invalid SNI certificate on: {', '.join(failures)}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--validate-only", action="store_true", help="Validate local cert/key pair without SSH")
    mode.add_argument("--canary-dir", type=Path, help="Install into a local canary directory without SSH")
    mode.add_argument("--apply", action="store_true", help="Install onto contabo-a with reload verification and auto-rollback")
    mode.add_argument("--rollback", metavar="BACKUP_REF", help="Restore backup dir (or 'remove' for first-install rollback)")
    mode.add_argument("--verify-sni", action="store_true", help="Read-only OpenSSL SNI verification against contabo-a")
    parser.add_argument("--cert", type=Path, help="Path to PEM fullchain certificate")
    parser.add_argument("--key", type=Path, help="Path to PEM private key")
    parser.add_argument(
        "--allow-self-signed-canary",
        action="store_true",
        help="Only for --canary-dir local tests: skip public CA chain verification",
    )
    args = parser.parse_args()

    if args.verify_sni:
        verify_sni_all()
        return 0

    if args.rollback is not None:
        rollback_remote_cert(CONTABO_HOST, args.rollback)
        print(f"PASS: rolled back apex/www TLS certificate ({args.rollback}) on {CONTABO_HOST}")
        return 0

    if args.cert is None or args.key is None:
        raise Refused("--cert and --key are required for this mode")

    if args.validate_only:
        meta = validate_cert_pair(args.cert.read_text(), args.key.read_text(), require_public_ca=True)
        print(
            f"PASS: valid public CA cert subject={meta.subject} issuer={meta.issuer} "
            f"notAfter={meta.not_after.isoformat()} sha256={meta.fingerprint_sha256}"
        )
        return 0

    if args.canary_dir is not None:
        fullchain = args.cert.read_text()
        privkey = args.key.read_text()
        meta = validate_cert_pair(
            fullchain, privkey, require_public_ca=not args.allow_self_signed_canary
        )
        out = install_canary(args.canary_dir, fullchain, privkey, meta)
        print(f"PASS: canary installed to {out} (sha256={meta.fingerprint_sha256})")
        return 0

    apply_live(args.cert, args.key)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Refused as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: operation unavailable ({type(exc).__name__})", file=sys.stderr)
        sys.exit(1)
