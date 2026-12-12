#!/usr/bin/env bash
# Persist the GitHub IPv4-egress fix on a Contabo node (t-20261212).
#
# Run from the OPERATOR box: ./edge/install-ghcr-ipv4-egress.sh <contabo-a|contabo-b>
# Idempotent. Reversible (see ROLLBACK below): removes the two OUTPUT rules
# and disables the restore service. Installs:
#   /usr/local/sbin/ghcr-ipv4-egress.sh  (apply/restore/check, from edge/)
#   /etc/systemd/system/ghcr-ipv4-egress.service (boot restore after ufw)
# Touch nothing else: no app restarts, no DNS/traffic changes. Egress-only.
#
# ROLLBACK: ssh <host> 'sudo ip6tables -D OUTPUT -d 2606:50c0::/32 -j REJECT --reject-with icmp6-adm-prohibited; sudo ip6tables -D OUTPUT -d 2a0a:a440::/29 -j REJECT --reject-with icmp6-adm-prohibited; sudo systemctl disable --now ghcr-ipv4-egress.service'
set -euo pipefail

HOST="${1:-}"
[[ -n "$HOST" ]] || { echo "usage: $0 <contabo-a|contabo-b>" >&2; exit 2; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15)

echo "== [${HOST}] installing GitHub IPv4-egress (ghcr pull fix) =="
scp "${HERE}/ghcr-ipv4-egress.sh" "${HOST}:/tmp/ghcr-ipv4-egress.sh"
scp "${HERE}/ghcr-ipv4-egress.service" "${HOST}:/tmp/ghcr-ipv4-egress.service"

"${SSH[@]}" "$HOST" sudo -E bash -s <<'EOF'
set -euo pipefail
install -m 0755 /tmp/ghcr-ipv4-egress.sh /usr/local/sbin/ghcr-ipv4-egress.sh
install -m 0644 /tmp/ghcr-ipv4-egress.service /etc/systemd/system/ghcr-ipv4-egress.service
systemctl daemon-reload
systemctl enable ghcr-ipv4-egress.service
/usr/local/sbin/ghcr-ipv4-egress.sh apply
echo "--- OUTPUT head ---"
ip6tables -L OUTPUT -n --line-numbers | head -6
echo "--- service ---"
systemctl is-enabled ghcr-ipv4-egress.service
EOF

echo
echo "== [${HOST}] verify: v6 to GitHub must fail fast, v4 must work =="
"${SSH[@]}" "$HOST" bash -s <<'EOF'
set -u
V6="$(curl -s -o /dev/null -w "%{http_code} %{time_total}s" --max-time 10 -6 https://ghcr.io/v2/ 2>/dev/null || true)"
V4="$(curl -s -o /dev/null -w "%{http_code} %{time_total}s" --max-time 10 -4 https://ghcr.io/v2/ 2>/dev/null || true)"
echo "ghcr.io v6: ${V6} (want 000 fast)"
echo "ghcr.io v4: ${V4} (want 401)"
V6B="$(curl -s -o /dev/null -w "%{http_code} %{time_total}s" --max-time 10 -6 https://pkg-containers.githubusercontent.com/ 2>/dev/null || true)"
echo "pkg-containers v6: ${V6B} (want 000 fast)"
EOF

echo
echo "VERIFY (do not skip): ./edge/tests/test-ghcr-ipv4-egress.sh"
