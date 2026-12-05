from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import install_apex_cert as cert_mod
from origin_transport import Refused


def generate_self_signed(tmpdir: Path, sans: str = "DNS:datatalks.club,DNS:www.datatalks.club", days: int = 30):
    cert_path = tmpdir / "fullchain.pem"
    key_path = tmpdir / "privkey.pem"
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-days", str(days),
            "-subj", "/CN=datatalks.club",
            "-addext", f"subjectAltName={sans}",
            "-keyout", str(key_path),
            "-out", str(cert_path),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return cert_path, key_path


class ApexCertTests(unittest.TestCase):
    def test_validate_cert_pair_rejects_self_signed_when_public_ca_required(self):
        with tempfile.TemporaryDirectory() as td:
            cert_path, key_path = generate_self_signed(Path(td))
            with self.assertRaisesRegex(Refused, "public CA trust"):
                cert_mod.validate_cert_pair(cert_path.read_text(), key_path.read_text(), require_public_ca=True)

    def test_validate_cert_pair_accepts_matching_key_and_sans_in_canary_mode(self):
        with tempfile.TemporaryDirectory() as td:
            cert_path, key_path = generate_self_signed(Path(td))
            meta = cert_mod.validate_cert_pair(cert_path.read_text(), key_path.read_text(), require_public_ca=False)
            self.assertIn("datatalks.club", meta.sans)
            self.assertIn("www.datatalks.club", meta.sans)
            self.assertTrue(len(meta.fingerprint_sha256) > 30)

    def test_validate_cert_pair_rejects_mismatched_key_missing_san_and_short_expiry(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            cert_a, key_a = generate_self_signed(td_path / "a" if False else td_path)
            sub_b = td_path / "b"
            sub_b.mkdir()
            _, key_b = generate_self_signed(sub_b)
            with self.assertRaisesRegex(Refused, "private key does not match"):
                cert_mod.validate_cert_pair(cert_a.read_text(), key_b.read_text(), require_public_ca=False)

            sub_c = td_path / "c"
            sub_c.mkdir()
            cert_c, key_c = generate_self_signed(sub_c, sans="DNS:datatalks.club")
            with self.assertRaisesRegex(Refused, "missing required SANs: www.datatalks.club"):
                cert_mod.validate_cert_pair(cert_c.read_text(), key_c.read_text(), require_public_ca=False)

            sub_d = td_path / "d"
            sub_d.mkdir()
            cert_d, key_d = generate_self_signed(sub_d, days=5)
            with self.assertRaisesRegex(Refused, "expires too soon"):
                cert_mod.validate_cert_pair(cert_d.read_text(), key_d.read_text(), require_public_ca=False)

    def test_install_canary_sets_strict_permissions_and_renders_traefik_tls_yaml(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            cert_path, key_path = generate_self_signed(td_path)
            canary_root = td_path / "canary"
            with patch.object(
                sys,
                "argv",
                [
                    "install_apex_cert.py",
                    "--canary-dir", str(canary_root),
                    "--cert", str(cert_path),
                    "--key", str(key_path),
                    "--allow-self-signed-canary",
                ],
            ):
                self.assertEqual(cert_mod.main(), 0)

            certs_dir = canary_root / "website-apex-origin"
            fullchain = certs_dir / "fullchain.pem"
            privkey = certs_dir / "privkey.pem"
            dynamic_yml = canary_root / "dynamic" / "website-apex-origin-tls.yml"

            self.assertEqual(certs_dir.stat().st_mode & 0o777, 0o700)
            self.assertEqual(fullchain.stat().st_mode & 0o777, 0o600)
            self.assertEqual(privkey.stat().st_mode & 0o777, 0o600)
            self.assertEqual(dynamic_yml.stat().st_mode & 0o777, 0o600)

            raw_yml = dynamic_yml.read_text()
            self.assertNotIn("PRIVATE KEY", raw_yml)
            parsed = yaml.safe_load(raw_yml)
            self.assertEqual(
                parsed,
                {
                    "tls": {
                        "certificates": [
                            {
                                "certFile": "/traefik/website-apex-origin/fullchain.pem",
                                "keyFile": "/traefik/website-apex-origin/privkey.pem",
                            }
                        ]
                    }
                },
            )

    def test_apply_live_rolls_back_automatically_when_reload_verification_fails(self):
        fake_meta = cert_mod.CertMetadata(
            subject="CN=datatalks.club",
            issuer="O=Let's Encrypt",
            not_after=datetime.now(timezone.utc) + timedelta(days=60),
            fingerprint_sha256="AA:BB:CC:DD",
            sans=("datatalks.club", "www.datatalks.club"),
        )
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            cert_path = td_path / "fullchain.pem"
            key_path = td_path / "privkey.pem"
            cert_path.write_text("cert")
            key_path.write_text("key")

            with patch.object(cert_mod, "validate_cert_pair", return_value=fake_meta), \
                    patch.object(cert_mod, "install_remote_cert", return_value="none") as install_mock, \
                    patch.object(cert_mod, "verify_remote_permissions"), \
                    patch.object(cert_mod, "wait_for_sni_reload", side_effect=Refused("stale fingerprint")), \
                    patch.object(cert_mod, "rollback_remote_cert") as rollback_mock:
                with self.assertRaisesRegex(Refused, "stale fingerprint"):
                    cert_mod.apply_live(cert_path, key_path)
            install_mock.assert_called_once()
            rollback_mock.assert_called_once_with(cert_mod.CONTABO_HOST, "none")

    def test_rollback_remote_cert_rejects_unsafe_paths(self):
        with self.assertRaisesRegex(Refused, "outside allowed"):
            cert_mod.rollback_remote_cert("contabo-a", "/etc/passwd")


if __name__ == "__main__":
    unittest.main()
