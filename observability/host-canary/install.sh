#!/bin/bash
# Install or update the host canary on one Contabo host from this checkout.
# usage: observability/host-canary/install.sh contabo-a|contabo-b
set -euo pipefail
h=${1:?host}
R=$(cd "$(dirname "$0")" && pwd)
test -f "$R/hosts/$h.env"
ssh "$h" 'sudo -n mkdir -p /opt/host-canary'
for f in "$R/canary.py" "$R/../hidden-steal/analyze.py" "$R/../hidden-steal/gap_probe.py"; do
  ssh "$h" "sudo -n tee /opt/host-canary/$(basename "$f") >/dev/null" < "$f"
done
ssh "$h" 'sudo -n tee /etc/host-canary.env >/dev/null' < "$R/hosts/$h.env"
ssh "$h" 'sudo -n tee /etc/systemd/system/host-canary.service >/dev/null' < "$R/host-canary.service"
# Before 2026-12-09 the canary was a oneshot service started by host-canary.timer.
ssh "$h" 'if [ -e /etc/systemd/system/host-canary.timer ]; then
    sudo -n systemctl disable --now host-canary.timer
    sudo -n rm -f /etc/systemd/system/host-canary.timer
  fi
  sudo -n chmod 644 /opt/host-canary/*.py /etc/host-canary.env
  sudo -n python3 -m compileall -q /opt/host-canary
  sudo -n systemctl daemon-reload
  sudo -n systemctl enable host-canary.service
  sudo -n systemctl restart host-canary.service
  sudo -n systemctl --no-pager --lines=0 status host-canary.service | head -3'
