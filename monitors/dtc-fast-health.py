"""Off-Contabo HTTPS readiness checks. Without --deliver, only print status."""

import argparse
import concurrent.futures
import json
import os
import subprocess
import time
from email.message import EmailMessage
from pathlib import Path

# Live Contabo layout since 2026-12-16 (contabo-a became contabo-ci):
# - contabo-c hosts prod website, pg-website primary, prod-worker, and qna-relay.
# - contabo-b hosts dev-web and dev-worker.
DB_ROUTES_HOST = "contabo-c"
WORKER_HOSTS = ("contabo-b", "contabo-c")

POOL_SCRIPT = (
    "set -eu\n"
    "primary=$(docker exec pg-website psql -U pgadmin -d postgres -XtAc 'SELECT pg_is_in_recovery()' 2>/dev/null | tr -d '[:space:]' || true)\n"
    "echo \"primary|${primary:-unknown}\"\n"
    "ids=$(docker ps -q)\n"
    "if [ -n \"$ids\" ]; then\n"
    "  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $ids | awk '\n"
    "    /^(READ_)?DATABASE_URL=postgres(ql)?:\\/\\// {\n"
    "      v = $0\n"
    "      sub(/^[A-Z_]+=[a-z]+:\\/\\//, \"\", v)\n"
    "      sub(/^.*@/, \"\", v)\n"
    "      sub(/[?#].*$/, \"\", v)\n"
    "      n = index(v, \"/\")\n"
    "      hp = n ? substr(v, 1, n - 1) : v\n"
    "      db = n ? substr(v, n + 1) : \"\"\n"
    "      if (db == \"website\" || db == \"website_session\" || db == \"website_replica\") {\n"
    "        if (hp !~ /:[0-9]+$/) hp = hp \":5432\"\n"
    "        print \"consumer|\" db \"|\" hp\n"
    "      }\n"
    "    }'\n"
    "fi\n"
    "for pid in $(pgrep -x pgbouncer || true); do\n"
    "  d=/proc/$pid/root/tmp\n"
    "  test -S \"$d/.s.PGSQL.6432\" || continue\n"
    "  PGCONNECT_TIMEOUT=2 psql -X -w -h \"$d\" -U pgb_stats -p 6432 -d pgbouncer -Atc 'SHOW DATABASES' \\\n"
    "    | awk -F'|' '$1 == \"website\" || $1 == \"website_session\" || $1 == \"website_replica\" {print \"pool|\" $1 \"|\" $2 \":\" $3}' || true\n"
    "done\n"
)
WORKERS = 'set -eu\nnow=$(date +%s)\nfor pid in $(pgrep -f \'^(/[^ ]*/)?python(3(\\.[0-9]+)?)? .*manage.py jobs_worker\' || true);do\n stamp=$(stat -c %Y "/proc/$pid/root/tmp/jobs-worker.heartbeat" 2>/dev/null) || continue\n [ "$((now-stamp))" -le 90 ] || continue\n if grep -zqxF \'COOLIFY_RESOURCE_UUID=wodajblzizrjunwme3ossav3\' "/proc/$pid/environ";then echo dev-worker;fi\n if grep -zqxF \'COOLIFY_RESOURCE_UUID=k7iwuoavkuajhiyhrvpgovr2\' "/proc/$pid/environ";then echo prod-worker;fi\ndone\nfor pid in $(pgrep -x uvicorn || true);do\n if grep -zqxF \'event_qna.relay:application\' "/proc/$pid/cmdline" && nsenter -t "$pid" -n curl --noproxy \'*\' -fsS --max-time 3 http://127.0.0.1:8002/health/ready -o /dev/null;then echo qna-relay;fi\ndone\n'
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
# Dev deploy restarts are expected. Probe and log these targets every tick.
LOG_ONLY_TARGETS = ("dev-web", "dev-worker")
RECIPIENT = "dev@dtcdev.click"
SENDER = "alerts@dtcdev.click"

# Timeouts tuned to tolerate brief Hetzner CPU/scheduling spikes without
# tripping curl 28 or subprocess TimeoutExpired on healthy Contabo backends.
CURL_CONNECT_TIMEOUT = 5
CURL_MAX_TIME = 8
CURL_SUBPROCESS_TIMEOUT = 11
SSH_CONNECT_TIMEOUT = 5
SSH_SUBPROCESS_TIMEOUT = 10
RETRY_DELAY_SECS = 2
RECOVERY_HOLD_SECS = 300
DOWN_CONFIRM_TICKS = max(1, int(os.environ.get("DTC_FAST_HEALTH_DOWN_TICKS", "3")))

PRIMARY_TARGET = "pg-website:5432"
POOLER_TARGET = "website-pgbouncer-prod:6432"


def _evaluate_database_routes(stdout):
    primary_state = None
    consumers = []
    pools = []
    for line in stdout.splitlines():
        parts = line.split("|")
        if len(parts) == 2 and parts[0] == "primary":
            primary_state = parts[1]
        elif len(parts) == 3 and parts[0] == "consumer":
            consumers.append((parts[1], parts[2]))
        elif len(parts) == 3 and parts[0] == "pool":
            pools.append((parts[1], parts[2]))
    if primary_state != "f" or not consumers:
        return "unhealthy"
    if any(target != PRIMARY_TARGET for _, target in pools):
        return "unhealthy"
    uses_pooler = False
    for _, target in consumers:
        if target == POOLER_TARGET:
            uses_pooler = True
        elif target != PRIMARY_TARGET:
            return "unhealthy"
    if uses_pooler and not pools:
        return "unhealthy"
    return "ok"


def _run_ssh_script(host, script):
    return subprocess.run(
        ["ssh", "-oBatchMode=yes", f"-oConnectTimeout={SSH_CONNECT_TIMEOUT}", host, "sudo -n bash -s"],
        input=script, capture_output=True, timeout=SSH_SUBPROCESS_TIMEOUT, text=True, check=False,
    )


def check(target):
    url, key, expected = target
    try:
        if url == "pool-routing":
            result = _run_ssh_script(DB_ROUTES_HOST, POOL_SCRIPT)
            if result.returncode:
                return "unhealthy"
            return _evaluate_database_routes(result.stdout)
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
    for name in LOG_ONLY_TARGETS:
        # Drop state from before these targets stopped paging.
        incidents.pop(name, None)
        pending.pop(name, None)

    changes = []
    for name, result in results.items():
        if name in LOG_ONLY_TARGETS:
            continue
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


def _probe_workers_on_host(host):
    try:
        result = _run_ssh_script(host, WORKERS)
        return set(result.stdout.splitlines()) if not result.returncode else set()
    except (OSError, subprocess.TimeoutExpired):
        return set()


def worker_probes():
    names = ("prod-worker", "dev-worker", "qna-relay")
    for attempt in range(2):
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(WORKER_HOSTS)) as pool:
            ready = set().union(*pool.map(_probe_workers_on_host, WORKER_HOSTS))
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
