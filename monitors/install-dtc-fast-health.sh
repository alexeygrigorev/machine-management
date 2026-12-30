#!/usr/bin/env bash
set -euo pipefail

# Install the Hetzner user-level dtc-fast-health readiness monitor.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${HOME}/.local/lib/dtc-fast-health"
UNIT_DIR="${HOME}/.config/systemd/user"

install -d -m 0755 "$LIB_DIR" "$UNIT_DIR"
install -m 0644 "$SCRIPT_DIR/dtc-fast-health.py" "$LIB_DIR/fast_health.py"
install -m 0644 "$SCRIPT_DIR/dtc-fast-health.service" "$UNIT_DIR/dtc-fast-health.service"
install -m 0644 "$SCRIPT_DIR/dtc-fast-health.timer" "$UNIT_DIR/dtc-fast-health.timer"

/usr/bin/python3 -m py_compile "$LIB_DIR/fast_health.py"
systemctl --user daemon-reload
systemctl --user enable --now dtc-fast-health.timer
systemctl --user status --no-pager dtc-fast-health.timer
