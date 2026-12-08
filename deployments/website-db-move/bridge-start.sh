#!/usr/bin/env bash
# contabo-a, as root. WireGuard-only listener for the reverse subscription from contabo-b:
# 10.100.0.1:<BRIDGE_PORT> -> <TARGET>:5432 on the coolify network. Mirrors pg-shared-wg-bridge on contabo-b.
#   TARGET=pg-website BRIDGE_PORT=5546 ./bridge-start.sh
set -euo pipefail
TARGET="${TARGET:-pg-website}"; BRIDGE_PORT="${BRIDGE_PORT:-5546}"; NAME="${TARGET}-wg-bridge"
docker ps -a --format '{{.Names}}' | grep -qx "$NAME" && { echo "$NAME exists"; docker ps --filter "name=$NAME"; exit 0; }
docker run -d --name "$NAME" --restart unless-stopped --network coolify \
  --label machine-management.intake=78768c42 -p "10.100.0.1:${BRIDGE_PORT}:5432" \
  alpine/socat:1.8.0.1 "TCP-LISTEN:5432,fork,reuseaddr" "TCP:${TARGET}:5432"
echo "test from contabo-b: sudo docker exec ekm57uezdngrrscn0aqzidr8 pg_isready -h 10.100.0.1 -p ${BRIDGE_PORT}"
