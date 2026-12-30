"""Unit tests for edge/on-demand/boot.py and edge/on-demand/bridge.py."""
import importlib.util
import json
from pathlib import Path
import subprocess
from unittest.mock import patch

import pytest

ON_DEMAND_DIR = Path(__file__).resolve().parents[1] / "on-demand"


def _load(name):
    spec = importlib.util.spec_from_file_location(name, ON_DEMAND_DIR / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_boot_skips_absent_search_and_native_aisl(tmp_path):
    boot = _load("boot")
    cfg = tmp_path / "etc"
    state = tmp_path / "state"
    unit = tmp_path / "unit"
    cfg.mkdir()
    (cfg / "aisl.env").write_text("IMAGE=ghcr.io/example/aisl@sha256:111\nPORT=19192\n")
    (cfg / "search.env").write_text("IMAGE=sha256:missing\nPORT=19194\n")

    net_id = "d4066aebb4b0" + "0" * 52
    network_json = json.dumps([{"Id": net_id, "Driver": "bridge", "Options": {}}])
    proxy_json = json.dumps(
        [
            {
                "State": {"Running": True},
                "NetworkSettings": {
                    "Networks": {
                        "coolify": {
                            "NetworkID": net_id,
                            "Gateway": "10.0.1.1",
                            "IPAddress": "10.0.1.68",
                        }
                    }
                },
            }
        ]
    )
    addr_json = json.dumps([{"addr_info": [{"local": "10.0.1.1"}]}])

    calls = []

    def fake_run(*args, check=True):
        calls.append(args)
        if args[:3] == ("docker", "network", "inspect"):
            return subprocess.CompletedProcess(args, 0, stdout=network_json, stderr="")
        if args[:2] == ("docker", "inspect"):
            return subprocess.CompletedProcess(args, 0, stdout=proxy_json, stderr="")
        if args[:2] == ("ip", "-j"):
            return subprocess.CompletedProcess(args, 0, stdout=addr_json, stderr="")
        if args[:3] == ("docker", "image", "inspect"):
            # Simulate absent search image; aisl should not even be inspected.
            assert args[5] == "sha256:missing"
            return subprocess.CompletedProcess(args, 1, stdout="", stderr="No such image")
        if args[:2] == ("iptables", "-w") and "-C" in args:
            return subprocess.CompletedProcess(args, 1, stdout="", stderr="")
        return subprocess.CompletedProcess(args, 0, stdout="", stderr="")

    with patch.object(boot, "CONFIG", cfg), patch.object(boot, "STATE", state), patch.object(
        boot, "UNIT", unit
    ), patch.object(boot, "run", side_effect=fake_run):
        unit.mkdir()
        boot.configure()

    assert (unit / "exit-wake@aisl.socket.d" / "20-bridge.conf").exists()
    assert not (unit / "exit-wake@search.socket.d" / "20-bridge.conf").exists()
    assert ("systemctl", "start", "exit-wake@aisl.socket") in calls
    assert ("systemctl", "start", "exit-wake@search.socket") not in calls


def test_bridge_source_rejects_drift(tmp_path):
    bridge = _load("bridge")
    net_id = "d4066aebb4b0" + "0" * 52
    network_json = json.dumps([{"Id": net_id, "Driver": "bridge"}])
    proxy_json = json.dumps(
        [
            {
                "State": {"Running": True},
                "NetworkSettings": {
                    "Networks": {
                        "coolify": {
                            "NetworkID": net_id,
                            "Gateway": "10.0.1.1",
                            "IPAddress": "10.0.1.68",
                        }
                    }
                },
            }
        ]
    )
    addr_json = json.dumps([{"addr_info": [{"local": "10.0.1.1"}]}])

    def fake_run(*cmd):
        if cmd[:3] == ("docker", "network", "inspect"):
            return network_json
        if cmd[:2] == ("docker", "inspect"):
            return proxy_json
        if cmd[:2] == ("ip", "-j"):
            return addr_json
        raise AssertionError(f"unexpected cmd: {cmd}")

    with patch.object(bridge, "run", side_effect=fake_run):
        assert bridge.source() == "10.0.1.68/32"

    # Drifted gateway fails closed
    bad_proxy = json.dumps(
        [
            {
                "State": {"Running": True},
                "NetworkSettings": {
                    "Networks": {
                        "coolify": {
                            "NetworkID": net_id,
                            "Gateway": "10.0.2.1",
                            "IPAddress": "10.0.2.5",
                        }
                    }
                },
            }
        ]
    )
    with patch.object(bridge, "run", side_effect=lambda *c: bad_proxy if c[:2] == ("docker", "inspect") else fake_run(*c)):
        with pytest.raises(RuntimeError, match="unexpected bridge"):
            bridge.source()
