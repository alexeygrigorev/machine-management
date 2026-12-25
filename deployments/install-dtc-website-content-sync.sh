#!/usr/bin/env bash
# Install the DTC website 10-minute content sync timer on the operator host.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
operator_home="${POLLER_HOME:-$HOME}"
mkdir -p "$operator_home/.config/systemd/user"
for unit in dtc-website-content-sync.service dtc-website-content-sync.timer dtc-website-content-sync-failure.service; do
  install -m 0644 "$here/$unit" "$operator_home/.config/systemd/user/$unit"
done
install -D -m 0755 "$here/dtc-website-dispatch.py" "$operator_home/.local/lib/dtc-website-dispatch/dtc-website-dispatch.py"
systemctl --user daemon-reload
systemctl --user enable --now dtc-website-content-sync.timer
systemctl --user list-timers dtc-website-content-sync.timer --no-pager
