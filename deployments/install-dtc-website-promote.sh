#!/usr/bin/env bash
# Install the DTC website 30-minute release timer (DataTalksClub/website intake 0f5c8c4d).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
operator_home="${POLLER_HOME:-$HOME}"
mkdir -p "$operator_home/.config/systemd/user"
for unit in dtc-website-promote.service dtc-website-promote.timer dtc-website-promote-failure.service; do
  install -m 0644 "$here/$unit" "$operator_home/.config/systemd/user/$unit"
done
install -D -m 0755 "$here/dtc-website-dispatch.py" "$operator_home/.local/lib/dtc-website-dispatch/dtc-website-dispatch.py"
systemctl --user daemon-reload
systemctl --user enable --now dtc-website-promote.timer
systemctl --user list-timers dtc-website-promote.timer --no-pager
