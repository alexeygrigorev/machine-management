import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ensure_apex_routes as apex
from origin_transport import Refused
import verify_origin


def synthetic_enforce_config():
    return {
        "http": {
            "middlewares": {
                "origin-website-deny": {"ipAllowList": {"sourceRange": ["127.0.0.1/32"]}},
                "origin-websiteprod-deny": {"ipAllowList": {"sourceRange": ["127.0.0.1/32"]}},
                "origin-websitedev-deny": {"ipAllowList": {"sourceRange": ["127.0.0.1/32"]}},
                "website-compose-retry": {"retry": {"attempts": 3, "initialInterval": "100ms"}},
            },
            "routers": {
                "origin-websiteprod-allow-http": {
                    "rule": "Host(`prod.datatalks.club`) && (Header(`X-Origin-Verify`, `synthetic-prod-token-1`) || Header(`X-Origin-Verify`, `synthetic-prod-token-2`) || PathPrefix(`/.well-known/acme-challenge/`))",
                    "service": "prod-svc@docker",
                    "middlewares": ["website-compose-retry@file", "rolling-retry@docker"],
                    "entryPoints": ["http"],
                    "priority": 200,
                },
                "origin-websiteprod-allow-tls": {
                    "rule": "Host(`prod.datatalks.club`) && (Header(`X-Origin-Verify`, `synthetic-prod-token-1`) || Header(`X-Origin-Verify`, `synthetic-prod-token-2`))",
                    "service": "prod-svc@docker",
                    "middlewares": ["website-compose-retry@file", "rolling-retry@docker"],
                    "entryPoints": ["https"],
                    "priority": 200,
                    "tls": {"certResolver": "letsencrypt"},
                },
                "origin-websiteprod-deny-http": {
                    "rule": "Host(`prod.datatalks.club`)",
                    "service": "prod-svc@docker",
                    "middlewares": ["origin-websiteprod-deny"],
                    "entryPoints": ["http"],
                    "priority": 150,
                },
                "origin-websiteprod-deny-tls": {
                    "rule": "Host(`prod.datatalks.club`)",
                    "service": "prod-svc@docker",
                    "middlewares": ["origin-websiteprod-deny"],
                    "entryPoints": ["https"],
                    "priority": 150,
                    "tls": {"certResolver": "letsencrypt"},
                },
                "origin-websitedev-allow-tls": {
                    "rule": "Host(`dev.datatalks.club`) && (Header(`X-Origin-Verify`, `synthetic-dev-token-1234`))",
                    "service": "dev-svc@docker",
                    "entryPoints": ["https"],
                    "priority": 200,
                    "tls": {"certResolver": "letsencrypt"},
                },
            },
        }
    }


class ApexRoutesTests(unittest.TestCase):
    def test_build_apex_routes_preserves_existing_and_adds_guarded_routes(self):
        base = synthetic_enforce_config()
        updated, changed = apex.build_apex_routes(base)
        self.assertTrue(changed)
        # Existing routers untouched
        self.assertEqual(
            updated["http"]["routers"]["origin-websiteprod-allow-tls"],
            base["http"]["routers"]["origin-websiteprod-allow-tls"],
        )
        for slug, host in (("websiteapex", "datatalks.club"), ("websitewww", "www.datatalks.club")):
            self.assertEqual(
                updated["http"]["middlewares"][f"origin-{slug}-deny"],
                {"ipAllowList": {"sourceRange": ["127.0.0.1/32"]}},
            )
            allow_http = updated["http"]["routers"][f"origin-{slug}-allow-http"]
            allow_tls = updated["http"]["routers"][f"origin-{slug}-allow-tls"]
            deny_http = updated["http"]["routers"][f"origin-{slug}-deny-http"]
            deny_tls = updated["http"]["routers"][f"origin-{slug}-deny-tls"]
            self.assertEqual(allow_http["priority"], 200)
            self.assertEqual(allow_tls["priority"], 200)
            self.assertEqual(deny_http["priority"], 150)
            self.assertEqual(deny_tls["priority"], 150)
            self.assertEqual(allow_tls["service"], "prod-svc@docker")
            self.assertEqual(allow_tls["middlewares"], ["website-compose-retry@file", "rolling-retry@docker"])
            self.assertEqual(allow_tls["tls"], {"certResolver": "letsencrypt"})
            self.assertEqual(deny_tls["middlewares"], [f"origin-{slug}-deny"])
            self.assertIn(f"Host(`{host}`)", allow_tls["rule"])
            self.assertIn("synthetic-prod-token-1", allow_tls["rule"])
            self.assertIn("synthetic-prod-token-2", allow_tls["rule"])
            self.assertIn("PathPrefix(`/.well-known/acme-challenge/`)", allow_http["rule"])

        # Idempotent on second run
        again, changed_again = apex.build_apex_routes(updated)
        self.assertFalse(changed_again)
        self.assertEqual(again, updated)

    def test_build_apex_routes_file_tls_mode_preserves_https_and_guard_without_acme(self):
        base = synthetic_enforce_config()
        updated, changed = apex.build_apex_routes(base, tls_mode="file")
        self.assertTrue(changed)
        self.assertEqual(
            updated["http"]["routers"]["origin-websiteprod-allow-tls"]["tls"],
            {"certResolver": "letsencrypt"},
        )
        for slug in ("websiteapex", "websitewww"):
            self.assertEqual(updated["http"]["routers"][f"origin-{slug}-allow-tls"]["tls"], {})
            self.assertEqual(updated["http"]["routers"][f"origin-{slug}-deny-tls"]["tls"], {})
            self.assertIn("synthetic-prod-token-1", updated["http"]["routers"][f"origin-{slug}-allow-tls"]["rule"])

    def test_fails_closed_on_missing_router_missing_token_or_dev_overlap(self):
        for case in ("missing_router", "missing_token", "dev_overlap"):
            with self.subTest(case=case):
                cfg = synthetic_enforce_config()
                if case == "missing_router":
                    del cfg["http"]["routers"]["origin-websiteprod-deny-tls"]
                elif case == "missing_token":
                    cfg["http"]["routers"]["origin-websiteprod-allow-tls"]["rule"] = "Host(`prod.datatalks.club`)"
                elif case == "dev_overlap":
                    cfg["http"]["routers"]["origin-websitedev-allow-tls"]["service"] = "prod-svc@docker"
                with self.assertRaises(Refused):
                    apex.build_apex_routes(cfg)

    def test_redact_yaml_never_leaks_tokens(self):
        updated, _ = apex.build_apex_routes(synthetic_enforce_config())
        redacted = apex.redact_yaml(updated)
        self.assertNotIn("synthetic-prod-token-1", redacted)
        self.assertNotIn("synthetic-prod-token-2", redacted)
        self.assertNotIn("synthetic-dev-token-1234", redacted)
        self.assertIn("<REDACTED>", redacted)

    def test_canary_file_cli_renders_without_remote_ssh(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            src = Path(tmpdir) / "canary.yml"
            dst = Path(tmpdir) / "out.yml"
            src.write_text(yaml.safe_dump(synthetic_enforce_config(), sort_keys=False))
            with patch.object(sys, "argv", ["ensure_apex_routes.py", "--canary-file", str(src), "--output", str(dst)]):
                self.assertEqual(apex.main(), 0)
            rendered = yaml.safe_load(dst.read_text())
            self.assertIn("origin-websiteapex-allow-tls", rendered["http"]["routers"])
            self.assertIn("origin-websitewww-allow-tls", rendered["http"]["routers"])

    def test_verify_website_apex_origin_routes_checks_auth_denial_and_viewer_sni(self):
        def fake_probe(scope, hostname, scheme="https", header=None, public=False, path=None, host_header=None):
            effective_host = host_header or hostname
            if header == "synthetic-prod-token-1":
                return "200" if effective_host == "datatalks.club" else "301"
            return "403"

        with patch.object(verify_origin, "ssh", return_value="synthetic-prod-token-1"), \
                patch.object(verify_origin, "probe", side_effect=fake_probe) as mocked_probe:
            verify_origin.verify_website_apex_origin_routes()
        self.assertEqual(mocked_probe.call_count, 18)
        viewer_sni_hosts = {c.args[1] for c in mocked_probe.call_args_list if c.kwargs.get("host_header") is None}
        self.assertEqual(viewer_sni_hosts, {"datatalks.club", "www.datatalks.club"})

        def broken_probe(scope, hostname, scheme="https", header=None, public=False, path=None, host_header=None):
            return "200"  # Fails to deny unauthenticated requests

        with patch.object(verify_origin, "ssh", return_value="synthetic-prod-token-1"), \
                patch.object(verify_origin, "probe", side_effect=broken_probe):
            with self.assertRaisesRegex(Refused, "not denied"):
                verify_origin.verify_website_apex_origin_routes()

        def bad_viewer_sni(scope, hostname, scheme="https", header=None, public=False, path=None, host_header=None):
            if host_header is None and hostname in ("datatalks.club", "www.datatalks.club"):
                raise Refused(f"{hostname} https connection/certificate validation failed (curl 60)")
            return fake_probe(scope, hostname, scheme, header, public, path, host_header)

        with patch.object(verify_origin, "ssh", return_value="synthetic-prod-token-1"), \
                patch.object(verify_origin, "probe", side_effect=bad_viewer_sni):
            with self.assertRaisesRegex(Refused, "certificate validation failed"):
                verify_origin.verify_website_apex_origin_routes()

    def test_apply_live_rolls_back_automatically_when_verification_fails(self):
        cfg_yaml = yaml.safe_dump(synthetic_enforce_config(), sort_keys=False)

        def fake_ssh(host, cmd):
            if "test ! -f /data/coolify/proxy/dynamic/dev-route-guard.yml" in cmd:
                return ""
            if "sudo cat" in cmd:
                return cfg_yaml
            return ""

        with patch.object(verify_origin, "ssh", side_effect=fake_ssh), \
                patch.object(verify_origin, "verify_dev_isolation"), \
                patch.object(apex, "atomic_write_remote") as write_mock, \
                patch.object(apex, "check_traefik_logs"), \
                patch.object(apex, "restore_backup_remote") as restore_mock, \
                patch.object(apex.time, "sleep"), \
                patch.object(verify_origin, "verify", side_effect=Refused("post-apply failed")):
            with self.assertRaisesRegex(Refused, "post-apply failed"):
                apex.apply_live()
        write_mock.assert_called_once()
        restore_mock.assert_called_once()
        self.assertTrue(restore_mock.call_args.args[1].startswith("/data/coolify/proxy/dynamic/origin-enforce.yml.bak-apex-"))

    def test_installer_includes_apex_and_www_entries(self):
        installer = (Path(__file__).resolve().parents[1] / "install-origin-enforce.sh").read_text()
        self.assertIn("websiteapex|datatalks.club|", installer)
        self.assertIn("websitewww|www.datatalks.club|", installer)


if __name__ == "__main__":
    unittest.main()
