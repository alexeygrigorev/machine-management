#!/usr/bin/env bash
# Offline unit tests for playbooks/ci-vps scripts and templates.
# Never connects to any remote host or touches real system paths.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PLAYBOOK_DIR="${ROOT_DIR}/playbooks/ci-vps"

pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1. Syntax checks
bash -n "${PLAYBOOK_DIR}/bootstrap-ci-vps.sh" || fail "bash -n bootstrap-ci-vps.sh"
bash -n "${PLAYBOOK_DIR}/register-runners.sh" || fail "bash -n register-runners.sh"
pass "bash -n syntax checks"

# 2. Required templates exist and contain expected directives
grep -q '^Restart=always$' "${PLAYBOOK_DIR}/templates/20-resilience.conf" || fail "20-resilience.conf missing Restart=always"
grep -q '^MemoryHigh=__MEMORY_HIGH__$' "${PLAYBOOK_DIR}/templates/20-resilience.conf" || fail "20-resilience.conf missing MemoryHigh placeholder"
grep -q '^MemoryMax=__MEMORY_MAX__$' "${PLAYBOOK_DIR}/templates/20-resilience.conf" || fail "20-resilience.conf missing MemoryMax placeholder"
grep -q '^ExecStart=/usr/local/sbin/gha-runner-cleanup.sh$' "${PLAYBOOK_DIR}/templates/gha-runner-cleanup.service" || fail "cleanup service missing ExecStart"
grep -q '^OnUnitActiveSec=1h$' "${PLAYBOOK_DIR}/templates/gha-runner-cleanup.timer" || fail "cleanup timer missing OnUnitActiveSec=1h"
pass "template checks"

# 3. --help exits 0 and prints usage
help_bootstrap="$(bash "${PLAYBOOK_DIR}/bootstrap-ci-vps.sh" --help)"
grep -q -- '--dry-run' <<<"$help_bootstrap" || fail "bootstrap --help missing --dry-run"
help_register="$(bash "${PLAYBOOK_DIR}/register-runners.sh" --help)"
grep -q -- '--mem-high' <<<"$help_register" || fail "register --help missing --mem-high"
pass "--help checks"

# 4. --dry-run works offline without touching real hosts
dry_bootstrap="$(bash "${PLAYBOOK_DIR}/bootstrap-ci-vps.sh" --host 192.0.2.10 --pubkey /dev/null --dry-run)"
grep -q 'DRY-RUN: target host=192.0.2.10' <<<"$dry_bootstrap" || fail "bootstrap --dry-run unexpected output"
grep -q 'PermitRootLogin no' <<<"$dry_bootstrap" || fail "bootstrap --dry-run missing sshd hardening summary"

dry_register="$(bash "${PLAYBOOK_DIR}/register-runners.sh" \
  --host contabo-ci-test \
  --repo DataTalksClub/example \
  --prefix contabo-test \
  --count 2 \
  --labels self-hosted,linux,x64,test \
  --mem-high 6G \
  --mem-max 8G \
  --dry-run)"
grep -q 'actions.runner.DataTalksClub-example.contabo-test-1.service' <<<"$dry_register" || fail "register --dry-run missing runner 1"
grep -q 'actions.runner.DataTalksClub-example.contabo-test-2.service' <<<"$dry_register" || fail "register --dry-run missing runner 2"
grep -q 'UV_CACHE_DIR=/home/gha-runner/.cache/uv-runners/contabo-test-1' <<<"$dry_register" || fail "register --dry-run missing per-runner UV_CACHE_DIR"
grep -q '"UV_CACHE_DIR=${UV_CACHE}"' "${PLAYBOOK_DIR}/register-runners.sh" || fail "register-runners.sh does not write UV_CACHE_DIR to .env"
pass "--dry-run checks"

# 5. Missing required flags fail cleanly
if bash "${PLAYBOOK_DIR}/bootstrap-ci-vps.sh" >/dev/null 2>&1; then
  fail "bootstrap-ci-vps.sh should fail without --host"
fi
if bash "${PLAYBOOK_DIR}/register-runners.sh" --host test >/dev/null 2>&1; then
  fail "register-runners.sh should fail without --repo and --prefix"
fi
pass "argument validation checks"
