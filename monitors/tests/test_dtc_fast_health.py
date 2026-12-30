import importlib.util
import json
import subprocess
from pathlib import Path
from unittest import mock

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "monitors" / "dtc-fast-health.py"
SERVICE_PATH = REPO_ROOT / "monitors" / "dtc-fast-health.service"


def _load_module():
    spec = importlib.util.spec_from_file_location("dtc_fast_health", SCRIPT_PATH)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


mod = _load_module()


def test_transient_curl28_below_threshold_does_not_alert(tmp_path):
    state = tmp_path / "incidents.json"
    alerts = []

    # Tick 1: transient curl 28 on three targets
    mod.update(
        {"dev-web": "curl 28", "slop": "curl 28", "umami": "curl 28"},
        now=1000,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert alerts == []
    assert json.loads(state.read_text()) == {}
    assert json.loads((tmp_path / "pending.json").read_text()) == {
        "dev-web": 1,
        "slop": 1,
        "umami": 1,
    }

    # Tick 2: still failing, still below 3
    mod.update(
        {"dev-web": "curl 28", "slop": "curl 28", "umami": "ok"},
        now=1015,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert alerts == []
    assert json.loads((tmp_path / "pending.json").read_text()) == {
        "dev-web": 2,
        "slop": 2,
    }

    # Tick 3: all recover before reaching threshold -> pending cleared, zero alerts
    mod.update(
        {"dev-web": "ok", "slop": "ok", "umami": "ok"},
        now=1030,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert alerts == []
    assert json.loads(state.read_text()) == {}
    assert json.loads((tmp_path / "pending.json").read_text()) == {}


def test_sustained_failure_alerts_on_third_tick_and_recovers_after_300s(tmp_path):
    state = tmp_path / "incidents.json"
    alerts = []

    for i, ts in enumerate((1000, 1015, 1030), start=1):
        mod.update(
            {"dev-web": "curl 28", "slop": "ok"},
            now=ts,
            path=state,
            notify=alerts.append,
            down_confirm_ticks=3,
        )
        if i < 3:
            assert alerts == []
        else:
            assert alerts == [["DOWN dev-web (curl 28)"]]

    assert json.loads(state.read_text()) == {"dev-web": None}
    assert json.loads((tmp_path / "pending.json").read_text()) == {}

    # 4th failing tick does not duplicate DOWN alert
    mod.update(
        {"dev-web": "curl 28", "slop": "ok"},
        now=1045,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert len(alerts) == 1

    # First ok tick starts recovery timer
    mod.update(
        {"dev-web": "ok", "slop": "ok"},
        now=1100,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert len(alerts) == 1
    assert json.loads(state.read_text()) == {"dev-web": 1100}

    # Failure during recovery resets recovery timer without re-sending DOWN
    mod.update(
        {"dev-web": "HTTP 502", "slop": "ok"},
        now=1200,
        path=state,
        notify=alerts.append,
        down_confirm_ticks=3,
    )
    assert len(alerts) == 1
    assert json.loads(state.read_text()) == {"dev-web": None}

    # Healthy for 300s -> RECOVERED
    mod.update({"dev-web": "ok", "slop": "ok"}, now=1300, path=state, notify=alerts.append, down_confirm_ticks=3)
    mod.update({"dev-web": "ok", "slop": "ok"}, now=1599, path=state, notify=alerts.append, down_confirm_ticks=3)
    assert len(alerts) == 1
    mod.update({"dev-web": "ok", "slop": "ok"}, now=1600, path=state, notify=alerts.append, down_confirm_ticks=3)
    assert alerts == [["DOWN dev-web (curl 28)"], ["RECOVERED dev-web"]]
    assert json.loads(state.read_text()) == {}


def test_notify_failure_preserves_state_for_retry(tmp_path):
    state = tmp_path / "incidents.json"
    mod.update({"umami": "curl 28"}, now=1000, path=state, notify=lambda c: None, down_confirm_ticks=2)

    def boom(_changes):
        raise RuntimeError("msmtp failed")

    with pytest.raises(RuntimeError, match="msmtp failed"):
        mod.update({"umami": "curl 28"}, now=1015, path=state, notify=boom, down_confirm_ticks=2)

    # State untouched -> next tick retries delivery
    assert json.loads(state.read_text()) == {}
    assert json.loads((tmp_path / "pending.json").read_text()) == {"umami": 1}

    delivered = []
    mod.update({"umami": "curl 28"}, now=1030, path=state, notify=delivered.append, down_confirm_ticks=2)
    assert delivered == [["DOWN umami (curl 28)"]]
    assert json.loads(state.read_text()) == {"umami": None}


def test_check_curl_timeouts_and_parsing():
    ok_proc = subprocess.CompletedProcess(
        args=[], returncode=0, stdout=b'{"ok": true}\n200', stderr=b""
    )
    with mock.patch.object(mod.subprocess, "run", return_value=ok_proc) as run_mock:
        assert mod.check(mod.TARGETS["umami"]) == "ok"
        cmd = run_mock.call_args.args[0]
        assert "--connect-timeout" in cmd
        assert cmd[cmd.index("--connect-timeout") + 1] == str(mod.CURL_CONNECT_TIMEOUT)
        assert "--max-time" in cmd
        assert cmd[cmd.index("--max-time") + 1] == str(mod.CURL_MAX_TIME)
        assert run_mock.call_args.kwargs["timeout"] == mod.CURL_SUBPROCESS_TIMEOUT
        assert mod.CURL_SUBPROCESS_TIMEOUT >= mod.CURL_MAX_TIME + 2

    curl28_proc = subprocess.CompletedProcess(args=[], returncode=28, stdout=b"", stderr=b"")
    with mock.patch.object(mod.subprocess, "run", return_value=curl28_proc):
        assert mod.check(mod.TARGETS["slop"]) == "curl 28"

    http502_proc = subprocess.CompletedProcess(args=[], returncode=0, stdout=b"Bad Gateway\n502", stderr=b"")
    with mock.patch.object(mod.subprocess, "run", return_value=http502_proc):
        assert mod.check(mod.TARGETS["dev-web"]) == "HTTP 502"

    with mock.patch.object(
        mod.subprocess, "run", side_effect=subprocess.TimeoutExpired(cmd=["curl"], timeout=11)
    ):
        assert mod.check(mod.TARGETS["dev-web"]) == "unavailable"


def test_probe_retries_once_and_recovers():
    with mock.patch.object(mod, "check", side_effect=["curl 28", "ok"]) as check_mock, \
         mock.patch.object(mod.time, "sleep") as sleep_mock:
        assert mod.probe(mod.TARGETS["dev-web"]) == "ok"
        assert check_mock.call_count == 2
        sleep_mock.assert_called_once_with(mod.RETRY_DELAY_SECS)


def test_service_unit_runs_python3_directly_with_sufficient_timeout():
    text = SERVICE_PATH.read_text()
    assert "ExecStart=/usr/bin/python3 %h/.local/lib/dtc-fast-health/fast_health.py --deliver" in text
    assert "uv run" not in text
    assert "TimeoutStartSec=45s" in text
