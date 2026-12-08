#!/usr/bin/env bash
# Install systemd resilience (Restart=always, RestartSec=10, MemoryHigh/Max,
# enabled on boot), scheduled job-workdir cleanup (periodic fallback) and the
# per-runner automatic after-job cleanup hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED)
# on a self-hosted GitHub Actions runner host. The hook is rolled out only to
# idle runners; busy runners are deferred and picked up by the hourly service.
# Runners that already have a different JOB_COMPLETED hook (contabo-ci's
# ci-slot-release.sh) are left unchanged.
#
# Usage:
#   ./monitors/install-gha-runner-hardening.sh                  # local host (e.g., Hetzner RMTHZ)
#   ./monitors/install-gha-runner-hardening.sh alexey@62.171.137.73  # remote host (e.g., contabo-ci)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLEANUP_SRC="${HERE}/gha-runner-cleanup.sh"
JOB_CLEANUP_SRC="${HERE}/gha-runner-job-cleanup.py"
JOB_HOOK_SRC="${HERE}/gha-runner-job-completed.sh"
ROLLOUT_SRC="${HERE}/gha-runner-hook-rollout.py"
TARGET="${1:-local}"

SERVICE_UNIT='[Unit]
Description=GitHub Actions self-hosted runner workdir cleanup and resilience check
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/gha-runner-cleanup.sh
# Loads the after-job hook into runners deferred earlier because they were busy.
ExecStart=-/usr/local/sbin/gha-runner-hook-rollout.py
Nice=10
IOSchedulingClass=idle
'

TIMER_UNIT='[Unit]
Description=Run GitHub Actions runner cleanup and rootless docker prune hourly

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
Persistent=true

[Install]
WantedBy=timers.target
'

install_local() {
  echo "== installing gha-runner-cleanup.sh locally =="
  sudo install -m 0755 "$CLEANUP_SRC" /usr/local/sbin/gha-runner-cleanup.sh
  bash -n /usr/local/sbin/gha-runner-cleanup.sh && echo "SYNTAX_OK"
  sudo ln -sfn /usr/local/sbin/gha-runner-cleanup.sh /usr/local/sbin/gha-runner-prejob-guard.sh
  sudo install -m 0755 "$JOB_CLEANUP_SRC" /usr/local/sbin/gha-runner-job-cleanup.py
  sudo install -m 0755 "$JOB_HOOK_SRC" /usr/local/sbin/gha-runner-job-completed.sh
  sudo install -m 0755 "$ROLLOUT_SRC" /usr/local/sbin/gha-runner-hook-rollout.py
  python3 -m py_compile /usr/local/sbin/gha-runner-job-cleanup.py /usr/local/sbin/gha-runner-hook-rollout.py && echo "HOOK_SYNTAX_OK"

  printf '%s' "$SERVICE_UNIT" | sudo tee /etc/systemd/system/gha-runner-cleanup.service >/dev/null
  printf '%s' "$TIMER_UNIT" | sudo tee /etc/systemd/system/gha-runner-cleanup.timer >/dev/null
  sudo chmod 0644 /etc/systemd/system/gha-runner-cleanup.service /etc/systemd/system/gha-runner-cleanup.timer

  sudo systemctl daemon-reload
  sudo systemctl enable --now gha-runner-cleanup.timer

  echo "== applying runner drop-ins and running initial cleanup =="
  sudo /usr/local/sbin/gha-runner-cleanup.sh
  echo "== rolling out after-job cleanup hook (idle runners only) =="
  sudo /usr/local/sbin/gha-runner-hook-rollout.py || echo "hook rollout: some runners deferred (rc=$?)"
  echo "== verifying runner systemd properties =="
  systemctl list-unit-files --no-legend 'actions.runner.*.service' | awk '{print $1}' | while read -r u; do
    [[ -n "$u" ]] || continue
    printf '%s: ' "$u"
    systemctl show -p UnitFileState,ActiveState,SubState,Restart,RestartSec,MemoryHigh,MemoryMax "$u" | tr '\n' ' '
    echo ""
  done
}

install_remote() {
  local host="$1"
  echo "== installing gha-runner-cleanup.sh on ${host} =="
  scp -q -o BatchMode=yes "$CLEANUP_SRC" "${host}:/tmp/gha-runner-cleanup.sh"
  scp -q -o BatchMode=yes "$JOB_CLEANUP_SRC" "$JOB_HOOK_SRC" "$ROLLOUT_SRC" "${host}:/tmp/"
  ssh -o BatchMode=yes "$host" bash -s <<EOF
set -euo pipefail
sudo install -m 0755 /tmp/gha-runner-cleanup.sh /usr/local/sbin/gha-runner-cleanup.sh
rm -f /tmp/gha-runner-cleanup.sh
bash -n /usr/local/sbin/gha-runner-cleanup.sh && echo "SYNTAX_OK"
sudo ln -sfn /usr/local/sbin/gha-runner-cleanup.sh /usr/local/sbin/gha-runner-prejob-guard.sh
for f in gha-runner-job-cleanup.py gha-runner-job-completed.sh gha-runner-hook-rollout.py; do
  sudo install -m 0755 "/tmp/\$f" "/usr/local/sbin/\$f"
  rm -f "/tmp/\$f"
done

cat <<'UNIT' | sudo tee /etc/systemd/system/gha-runner-cleanup.service >/dev/null
${SERVICE_UNIT}UNIT

cat <<'TIMER' | sudo tee /etc/systemd/system/gha-runner-cleanup.timer >/dev/null
${TIMER_UNIT}TIMER

sudo chmod 0644 /etc/systemd/system/gha-runner-cleanup.service /etc/systemd/system/gha-runner-cleanup.timer
sudo systemctl daemon-reload
sudo systemctl enable --now gha-runner-cleanup.timer

echo "== applying runner drop-ins and running initial cleanup on ${host} =="
sudo /usr/local/sbin/gha-runner-cleanup.sh
echo "== rolling out after-job cleanup hook on ${host} (idle runners only) =="
sudo /usr/local/sbin/gha-runner-hook-rollout.py || echo "hook rollout: some runners deferred (rc=\$?)"
echo "== verifying runner systemd properties on ${host} =="
systemctl list-unit-files --no-legend 'actions.runner.*.service' | awk '{print \$1}' | while read -r u; do
  [[ -n "\$u" ]] || continue
  printf '%s: ' "\$u"
  systemctl show -p UnitFileState,ActiveState,SubState,Restart,RestartSec,MemoryHigh,MemoryMax "\$u" | tr '\n' ' '
  echo ""
done
EOF
}

if [[ "$TARGET" == "local" ]]; then
  install_local
else
  install_remote "$TARGET"
fi
