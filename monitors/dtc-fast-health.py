"""Off-Contabo HTTPS readiness checks. Without --deliver, only print status."""

import argparse
import concurrent.futures
import json
import os
import subprocess
import time
from email.message import EmailMessage
from pathlib import Path

POOL_SCRIPT = 'set -eu\nfor pid in $(pgrep -x pgbouncer);do\nd=/proc/$pid/root/tmp\ntest -S "$d/.s.PGSQL.6432" || continue\nPGCONNECT_TIMEOUT=2 psql -X -w -h "$d" -U pgb_stats -p 6432 -d pgbouncer -Atc \'SHOW DATABASES\'|cut -d\'|\' -f1-3|grep \'^website\' || true\ndone\n'
WORKERS = 'set -eu\nnow=$(date +%s)\nfor pid in $(pgrep -f \'^(/[^ ]*/)?python(3(\\.[0-9]+)?)? .*manage.py jobs_worker\');do\n stamp=$(stat -c %Y "/proc/$pid/root/tmp/jobs-worker.heartbeat" 2>/dev/null) || continue\n [ "$((now-stamp))" -le 90 ] || continue\n if grep -zqxF \'COOLIFY_RESOURCE_UUID=wodajblzizrjunwme3ossav3\' "/proc/$pid/environ";then echo dev-worker;fi\n if grep -zqxF \'COOLIFY_RESOURCE_UUID=k7iwuoavkuajhiyhrvpgovr2\' "/proc/$pid/environ";then echo prod-worker;fi\ndone\nfor pid in $(pgrep -x uvicorn);do\n if grep -zqxF \'event_qna.relay:application\' "/proc/$pid/cmdline" && nsenter -t "$pid" -n curl --noproxy \'*\' -fsS --max-time 3 http://127.0.0.1:8002/health/ready -o /dev/null;then echo qna-relay;fi\ndone\n'
TARGETS = {
    "dev-web": ("https://dev.datatalks.club/health/ready", "status", "ready"),
    "database-routes": ("pool-routing", None, None),
    "coolify": ("https://coolify.169.58.119.163.sslip.io/api/health", None, "ok"),
    "coolify-realtime": ("http://127.0.0.1:16001/up", "health", "OK"),
    "website": ("https://datatalks.club/health/ready", "status", "ready"),
    "slack-mod": ("https://mod.dtcdev.click/healthz", "status", "ok"),
    "slop": ("https://slop-scorer.dtcdev.click/healthz", "ok", True),
    "umami": ("https://umami.169.58.119.163.sslip.io/api/heartbeat", "ok", True),
}
STATE = Path.home() / ".local/state/dtc-fast-health/incidents.json"
RECIPIENT = "dev@dtcdev.click"
SENDER = "alerts@dtcdev.click"

# Timeouts tuned to tolerate brief Hetzner CPU/scheduling spikes without
# tripping curl 28 or subprocess TimeoutExpired on healthy Contabo backends.
CURL_CONNECT_TIMEOUT = 5
CURL_MAX_TIME = 8
CURL_SUBPROCESS_TIMEOUT = 11
RETRY_DELAY_SECS = 2
RECOVERY_HOLD_SECS = 300
DOWN_CONFIRM_TICKS = max(1, int(os.environ.get("DTC_FAST_HEALTH_DOWN_TICKS", "3")))


def check(target):
    url, key, expected = target
    try:
        if url == "pool-routing":
            result = subprocess.run(
                ["ssh", "-oBatchMode=yes", "-oConnectTimeout=3", "contabo-a", "sudo -n bash -s"],
                input=POOL_SCRIPT, capture_output=True, timeout=7, text=True, check=False,
            )
            expected_routes = {f"{name}|pg-website|5432" for name in
                               ("website", "website_session", "website_replica")}
            actual = [line for line in result.stdout.splitlines()
                      if line.split("|")[0] in ("website", "website_session", "website_replica")]
            return "ok" if not result.returncode and len(actual) == 3 and set(actual) == expected_routes else "unhealthy"
        # No redirects or cookies. A login page cannot satisfy readiness.
        result = subprocess.run(
            ["/usr/bin/curl", "-q", "--silent",
             "--max-time", str(CURL_MAX_TIME),
             "--connect-timeout", str(CURL_CONNECT_TIMEOUT),
             "--max-filesize", "65536", "--write-out", "\n%{http_code}", url],
            capture_output=True, timeout=CURL_SUBPROCESS_TIMEOUT, check=False,
        )
        if result.returncode:
            return f"curl {result.returncode}"
        body, _, code = result.stdout.rpartition(b"\n")
        if code != b"200":
            return f"HTTP {int(code)}"
        value = body.strip().decode("ascii").lower() if key is None else json.loads(body).get(key)
        if type(value) is not type(expected) or value != expected:
            return "unhealthy"
        return "ok"
    except (ValueError, AttributeError, OSError, subprocess.TimeoutExpired):
        return "unavailable"


def probe(target):
    first = check(target)
    if first == "ok":
        return first
    time.sleep(RETRY_DELAY_SECS)
    return check(target)


def deliver(changes):
    message = EmailMessage()
    message["From"] = f"DTC Alerts <{SENDER}>"
    message["To"] = RECIPIENT
    message["Subject"] = "[DTC readiness] " + ", ".join(changes)
    message.set_content("Hetzner HTTPS readiness checks\n\n" + "\n".join(changes))
    subprocess.run(
        ["/usr/bin/msmtp", "-a", "alerts", "-f", SENDER, "--", RECIPIENT],
        input=message.as_bytes(), timeout=10, check=True,
    )


def _write_json_if_changed(path, payload):
    serialized = json.dumps(payload, sort_keys=True)
    if not path.exists() or path.read_text() != serialized:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(serialized)
        tmp.replace(path)


def update(results, now, path, notify, down_confirm_ticks=None):
    threshold = DOWN_CONFIRM_TICKS if down_confirm_ticks is None else max(1, int(down_confirm_ticks))
    pending_path = path.with_name("pending.json")
    incidents = json.loads(path.read_text()) if path.exists() else {}
    pending = json.loads(pending_path.read_text()) if pending_path.exists() else {}
    changes = []
    for name, result in results.items():
        if result != "ok":
            if name in incidents:
                incidents[name] = None
                pending.pop(name, None)
            else:
                streak = int(pending.get(name, 0)) + 1
                if streak >= threshold:
                    changes.append(f"DOWN {name} ({result})")
                    incidents[name] = None
                    pending.pop(name, None)
                else:
                    pending[name] = streak
        else:
            pending.pop(name, None)
            if name in incidents:
                if incidents[name] is None:
                    incidents[name] = now
                elif now - incidents[name] >= RECOVERY_HOLD_SECS:
                    changes.append(f"RECOVERED {name}")
                    del incidents[name]
    if changes:
        notify(changes)  # On delivery failure the next evaluation retries.
    _write_json_if_changed(path, incidents)
    _write_json_if_changed(pending_path, pending)


def worker_probes():
    names = ("prod-worker", "dev-worker", "qna-relay")
    for attempt in range(2):
        try:
            result = subprocess.run(
                ["ssh", "-oBatchMode=yes", "-oConnectTimeout=3", "contabo-a", "sudo -n bash -s"],
                input=WORKERS, capture_output=True, timeout=7, text=True, check=False,
            )
            ready = result.stdout.splitlines() if not result.returncode else []
        except (OSError, subprocess.TimeoutExpired):
            ready = []
        if all(name in ready for name in names) or attempt:
            return {name: "ok" if name in ready else "unavailable" for name in names}
        time.sleep(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deliver", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(TARGETS) + 1) as pool:
        workers = pool.submit(worker_probes)
        results = dict(zip(TARGETS, pool.map(probe, TARGETS.values()), strict=True))
        results.update(workers.result())
    print(json.dumps(results), flush=True)
    if args.deliver:
        update(results, int(time.time()), STATE, deliver)
    elif any(value != "ok" for value in results.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
