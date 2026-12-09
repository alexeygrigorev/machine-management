#!/bin/bash
# Remove the host canary from one host (metrics already in VictoriaMetrics stay).
# usage: observability/host-canary/uninstall.sh contabo-a|contabo-b
set -euo pipefail
h=${1:?host}
R=$(cd "$(dirname "$0")" && pwd)
ssh "$h" 'sudo -n bash -s' < "$R/uninstall-remote.sh"
