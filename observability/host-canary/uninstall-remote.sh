# Runs on the host as root (piped by uninstall.sh). Literal paths only.
systemctl disable --now host-canary.service || true
systemctl disable --now host-canary.timer 2>/dev/null || true
rm -f /etc/systemd/system/host-canary.service /etc/systemd/system/host-canary.timer /etc/host-canary.env
rm -rf /opt/host-canary /var/lib/host-canary
systemctl daemon-reload
systemctl list-units --all --no-pager | grep -c host-canary || true
