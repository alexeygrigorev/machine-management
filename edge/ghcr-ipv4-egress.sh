#!/usr/bin/env bash
# Force IPv4 egress to GitHub networks (t-20261212 ghcr-ipv4).
#
# Why: contabo-a/contabo-b IPv6 egress to GitHub is broken (2026-12-12:
# `curl -6 https://ghcr.io/v2/` fails instantly, and `docker pull` from GHCR
# dies mid-layer with "read tcp ... connection reset by peer" over IPv6 to
# 2606:50c0:800x::154). Docker prefers IPv6, so Coolify image pulls stalled
# or failed, which failed staging deploys ('failed' status) and blew the
# 240 s dev health-convergence window. GitHub is fully dual-stack, so
# rejecting its IPv6 ranges makes every client (docker, curl, git, python)
# fall back to working IPv4 immediately (REJECT, not DROP, so no timeouts).
#
# Ranges are authoritative GitHub IPv6 from https://api.github.com/meta
# (hooks/web/git share these two): 2606:50c0::/32 and 2a0a:a440::/29.
#
# Installed by edge/install-ghcr-ipv4-egress.sh. `apply` and `restore` are
# idempotent (insert only if missing, at the head of OUTPUT above the ufw
# chains); the OUTPUT chain itself is never flushed. `restore` is the boot
# path (ghcr-ipv4-egress.service, after ufw.service): it re-ensures the
# rules after any reboot or `ufw reload`.
set -euo pipefail

# Authoritative GitHub IPv6 ranges (api.github.com/meta).
RANGES="2606:50c0::/32 2a0a:a440::/29"
SNAPSHOT="/etc/ghcr-ipv4-egress-rules.v6"

ensure_rule() { # ensure_rule <cidr>
  if ip6tables -C OUTPUT -d "$1" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; then
    echo "present: OUTPUT -d $1 REJECT adm-prohibited"
  else
    ip6tables -I OUTPUT -d "$1" -j REJECT --reject-with icmp6-adm-prohibited
    echo "added:   OUTPUT -d $1 REJECT adm-prohibited"
  fi
}

case "${1:-apply}" in
  apply|restore)
    for R in $RANGES; do ensure_rule "$R"; done
    ip6tables-save > "$SNAPSHOT"
    echo "OK: GitHub IPv6 egress rejected (IPv4 fallback); snapshot ${SNAPSHOT}"
    ;;
  check)
    RC=0
    for R in $RANGES; do
      if ip6tables -C OUTPUT -d "$R" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; then
        echo "OK:      $R"
      else
        echo "MISSING: $R"; RC=1
      fi
    done
    exit "$RC"
    ;;
  *) echo "usage: $0 [apply|restore|check]" >&2; exit 2 ;;
esac
