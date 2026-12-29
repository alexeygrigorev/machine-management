#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

origin_up() {
    ssh -o BatchMode=yes -o ConnectTimeout=8 contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose unpause origin' >/dev/null 2>&1 || true
    ssh -o BatchMode=yes -o ConnectTimeout=8 contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose start origin'
}
trap origin_up EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Warm an explicitly short-lived stale-if-error fixture immediately before
# pausing only the canary origin. The public website uses a separate stack.
PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
from verify import expect
expect("/static/canary-stale.txt", 200)
expect("/static/canary-stale.txt", 200, "HIT")
PY

ssh -o BatchMode=yes -o ConnectTimeout=8 contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose pause origin'
sleep 3
PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
from verify import expect
expect("/static/canary-stale.txt", 200, "STALE")
_, headers, body = expect("/not-in-cache", 503)
assert headers["retry-after"] == "60"
assert headers["cache-control"] == "no-store"
assert b"We will be right back" in body
print("PASS stale hit and uncached 503 during paused canary origin")
PY

origin_up
trap - EXIT INT TERM
PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
from time import sleep
from verify import request

for attempt in range(12):
    if request("/_canary/dynamic")[0] == 200:
        print("PASS canary origin recovered")
        break
    sleep(1)
else:
    raise SystemExit("Canary origin did not recover")
PY
