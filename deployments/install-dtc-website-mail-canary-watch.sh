#!/usr/bin/env bash
# Install the DTC website mail canary watcher timer on the operator host.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
operator_home="${POLLER_HOME:-$HOME}"
mkdir -p "$operator_home/.config/systemd/user"
for unit in dtc-website-mail-canary-watch.service dtc-website-mail-canary-watch.timer dtc-website-mail-canary-watch-failure.service; do
  install -m 0644 "$here/$unit" "$operator_home/.config/systemd/user/$unit"
done
install -D -m 0755 "$here/dtc-website-dispatch.py" "$operator_home/.local/lib/dtc-website-dispatch/dtc-website-dispatch.py"
systemctl --user daemon-reload
systemctl --user enable --now dtc-website-mail-canary-watch.timer
systemctl --user list-timers dtc-website-mail-canary-watch.timer --no-pager
