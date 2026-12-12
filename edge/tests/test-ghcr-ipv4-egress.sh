#!/usr/bin/env bash
# Post-apply verification for the GitHub IPv4-egress fix (t-20261212).
# Read-only. No secrets. Exit non-zero on any failure.
set -euo pipefail

fail=0
check() { # check <desc> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "PASS: $1 (=$3)"; else echo "FAIL: $1 (want $2, got $3)"; fail=1; fi
}

for H in contabo-a contabo-b; do
  echo "== ${H}: rules present =="
  R1="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$H" 'sudo ip6tables -C OUTPUT -d 2606:50c0::/32 -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null && echo yes || echo no')"
  check "${H} 2606:50c0::/32 REJECT" yes "$R1"
  R2="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$H" 'sudo ip6tables -C OUTPUT -d 2a0a:a440::/29 -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null && echo yes || echo no')"
  check "${H} 2a0a:a440::/29 REJECT" yes "$R2"
  SVC="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$H" 'systemctl is-enabled ghcr-ipv4-egress.service 2>/dev/null || echo missing')"
  check "${H} restore service enabled" enabled "$SVC"
  SNAP="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$H" 'test -s /etc/ghcr-ipv4-egress-rules.v6 && echo yes || echo no')"
  check "${H} snapshot file" yes "$SNAP"

  echo "== ${H}: egress behavior =="
  # v6 to GitHub must fail FAST (REJECT, no timeout); v4 must answer.
  EGRESS="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$H" 'bash -s' <<'EOF'
set -u
v6="$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 -6 https://ghcr.io/v2/ 2>/dev/null || true)"
t6="$(curl -s -o /dev/null -w "%{time_total}" --max-time 10 -6 https://ghcr.io/v2/ 2>/dev/null || echo 99)"
v4="$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 -4 https://ghcr.io/v2/ 2>/dev/null || true)"
echo "${v6}|${t6}|${v4}"
EOF
)"
  V6C="${EGRESS%%|*}"; REST="${EGRESS#*|}"; T6="${REST%%|*}"; V4C="${REST##*|}"
  check "${H} ghcr v6 rejected" 000 "$V6C"
  check "${H} ghcr v4 answers 401" 401 "$V4C"
  FAST="$(python3 -c "print('yes' if float('${T6:-99}') < 3.0 else 'no')")"
  check "${H} ghcr v6 fails fast (<3s, got ${T6}s)" yes "$FAST"
done

echo "== prod edge still serves (no traffic impact) =="
P1="$(curl -sk -o /dev/null -w "%{http_code}" -m 10 https://datatalks.club/health/ready || echo 000)"
[[ "$P1" == "200" ]] && echo "PASS: prod /health/ready (=200)" || { echo "FAIL: prod /health/ready (got $P1)"; fail=1; }
P2="$(curl -sk -o /dev/null -w "%{http_code}" -m 10 https://dev.datatalks.club/health/ready || echo 000)"
[[ "$P2" =~ ^(200|503)$ ]] && echo "PASS: dev /health/ready (=$P2)" || { echo "FAIL: dev /health/ready (got $P2)"; fail=1; }

exit "$fail"
