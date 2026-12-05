#!/usr/bin/env bash
# Install the Contabo apex/www origin TLS expiry monitor on HETZNER (RMTHZ).
#
# Run from the machine-management checkout ON HETZNER as alexey:
#   ./monitors/install-apex-origin-tls-check.sh
#
# What it does (idempotent):
#   1. Installs apex-origin-tls-check.sh, relay-alert-lib.sh, and
#      ops-daily-digest.sh to /usr/local/sbin/ (stable paths outside worktrees).
#   2. Creates state dir /home/alexey/.local/state/apex-origin-tls-check.
#   3. Installs the twice-daily user-cron entry (06:15, 18:15 Europe/Berlin).
#   4. Runs once live to prove the check against 169.58.119.163:443.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_SRC="$HERE/apex-origin-tls-check.sh"
SCRIPT="/usr/local/sbin/apex-origin-tls-check.sh"
CRON_SRC="$HERE/apex-origin-tls-check.cron"
STATE_HOME="${HOME}"
if [[ -d /home/alexey && -w /home/alexey ]]; then
  STATE_HOME="/home/alexey"
fi
STATE_DIR="$STATE_HOME/.local/state/apex-origin-tls-check"
FAIL=0

echo "== install script to stable path =="
for path in "$SCRIPT" /usr/local/sbin/ops-daily-digest.sh; do
  if sudo test -e "$path" && ! sudo test -e "${path}.pre-alerts-from"; then
    sudo cp -a "$path" "${path}.pre-alerts-from"
  fi
done
sudo install -m 0755 "$SCRIPT_SRC" "$SCRIPT"
sudo install -m 0755 "$HERE/ops-daily-digest.sh" /usr/local/sbin/ops-daily-digest.sh
sudo install -m 0644 "$HERE/relay-alert-lib.sh" /usr/local/sbin/relay-alert-lib.sh
bash -n "$SCRIPT" && echo SYNTAX_OK

echo "== state dir =="
mkdir -p "$STATE_DIR"
touch "$STATE_DIR/cron.log"
echo "state: $STATE_DIR"

echo "== Relay path =="
if [[ -x "${DATAMAILER_BIN:-/home/alexey/.local/bin/datamailer}" || -x /home/alexey/.local/bin/relay ]]; then
  echo "datamailer/relay present"
else
  echo "WARN: datamailer/relay missing — configure the Relay Maintenance client before relying on alerts"
  FAIL=1
fi

echo "== user cron (twice daily 06:15,18:15 Europe/Berlin) =="
CRON_LINE="15 6,18 * * * /usr/local/sbin/apex-origin-tls-check.sh >> ${STATE_DIR}/cron.log 2>&1"
if crontab -l 2>/dev/null | grep -qF "apex-origin-tls-check.sh"; then
  if crontab -l 2>/dev/null | grep -qF "/usr/local/sbin/apex-origin-tls-check.sh"; then
    echo "cron already installed"
  else
    echo "WARN: an older apex-origin-tls-check.sh cron points elsewhere:"
    crontab -l 2>/dev/null | grep -F "apex-origin-tls-check.sh"
    echo "remove the stale line with 'crontab -e', then re-run this installer"
    FAIL=1
  fi
else
  TMP_CRON="$(mktemp /tmp/apex-origin-tls-cron.XXXXXX)"
  trap 'rm -f "$TMP_CRON"' EXIT
  crontab -l 2>/dev/null > "$TMP_CRON" || true
  printf 'CRON_TZ=Europe/Berlin\n%s\n' "$CRON_LINE" >> "$TMP_CRON"
  crontab - < "$TMP_CRON"
  rm -f "$TMP_CRON"
  trap - EXIT
  echo "cron installed: CRON_TZ=Europe/Berlin + $CRON_LINE"
fi

echo "== reference cron file =="
cat "$CRON_SRC"

echo "== first run (live, no drill) =="
STATE_DIR="$STATE_DIR" bash "$SCRIPT"

if [[ "$FAIL" -ne 0 ]]; then
  echo "NEXT: fix WARNs above, then re-run this installer."
  exit 1
fi
