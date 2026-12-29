#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
python3 snapshot.py

deployment_created=false
cleanup_failed_deploy() {
    if ! "$deployment_created"; then
        return
    fi
    ssh -o BatchMode=yes contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose down' || true
    ssh -o BatchMode=yes contabo-c 'sudo -n find /opt/website-edge-canary -depth -delete'
}
trap cleanup_failed_deploy EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# An existing directory may be a live handoff. Refuse to replace it.
ssh -o BatchMode=yes contabo-c 'sudo -n mkdir -m 0755 /opt/website-edge-canary'
deployment_created=true

tar -cf - --transform="s|^purge-test/namespace.conf$|cache-version/namespace.conf|" ingress.conf purge-test/namespace.conf purge-test/purge.py compose.yml cache.conf origin.conf waf.conf snapshot live-origin.conf.example compose.live-origin.yml.example |
    ssh -o BatchMode=yes contabo-c 'sudo -n tar -xf - -C /opt/website-edge-canary'
ssh -o BatchMode=yes contabo-c 'cd /opt/website-edge-canary && echo "canary purge baseline" | sudo -n tee snapshot/static/canary-purge.txt >/dev/null && sudo -n docker compose config --quiet'
ssh -o BatchMode=yes contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose up -d --wait --wait-timeout 45'
curl -fsSI --noproxy '*' --max-time 8 --retry 16 --retry-delay 3 --retry-all-errors \
    https://website-edge-canary.161.97.85.10.sslip.io/ >/dev/null
ssh -o BatchMode=yes contabo-c 'cd /opt/website-edge-canary && sudo -n docker compose ps'

trap - EXIT INT TERM
