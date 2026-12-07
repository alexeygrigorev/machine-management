#!/usr/bin/env bash
# Idempotent bootstrap for a dedicated Ubuntu 24.04 Contabo CI/CD VPS
# (mirroring contabo-ci and contabo-ci-2).
#
# What it does (in order):
#   1. Creates the operator user (default: alexey) with passwordless sudo and
#      installs supplied SSH public keys.
#   2. Verifies key-based login + sudo for the operator user BEFORE disabling
#      PermitRootLogin and PasswordAuthentication in sshd.
#   3. Installs Docker Engine + buildx + compose, git, curl, jq, make, python3,
#      uv, Node.js, gh, Playwright Chromium system libraries, and
#      /opt/hostedtoolcache.
#   4. Creates gha-runner (in the docker group by default on dedicated CI VPS),
#      installs /usr/local/sbin/gha-runner-cleanup.sh, and enables
#      gha-runner-cleanup.service + gha-runner-cleanup.timer.
#
# Usage:
#   ./playbooks/ci-vps/bootstrap-ci-vps.sh \
#     --host 203.0.113.10 \
#     --pubkey ~/.ssh/id_ed25519.pub \
#     --pubkey ~/.ssh/id_contabo.pub \
#     --root-password-file /tmp/contabo-root.pw
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CLEANUP_SCRIPT_SRC="${REPO_ROOT}/monitors/gha-runner-cleanup.sh"
CLEANUP_SERVICE_SRC="${SCRIPT_DIR}/templates/gha-runner-cleanup.service"
CLEANUP_TIMER_SRC="${SCRIPT_DIR}/templates/gha-runner-cleanup.timer"

HOST=""
ADMIN_USER="alexey"
RUNNER_USER="gha-runner"
SSH_PORT="22"
IDENTITY_FILE=""
ROOT_PASSWORD_FILE=""
NODE_MAJOR="22"
ADD_RUNNER_TO_DOCKER="1"
DRY_RUN="0"
PUBKEY_FILES=()

usage() {
  cat <<'EOF'
Usage: bootstrap-ci-vps.sh --host <ip-or-alias> [options]

Idempotently prepares an Ubuntu 24.04 VPS as a self-hosted GitHub Actions CI host.

Options:
  --host <ip-or-alias>          Target host IP or SSH alias (required)
  --user <name>                 Admin user to create (default: alexey)
  --pubkey <path>               Authorized SSH public key file (repeatable;
                                defaults to ~/.ssh/id_ed25519.pub if present)
  --identity <path>             SSH private key for key-based auth & verification
  --root-password-file <path>   File with one-time root password for first login
                                (uses sshpass; never printed or logged)
  --ssh-port <port>             SSH port (default: 22)
  --runner-user <name>          Runner service user (default: gha-runner)
  --node-major <major>          Node.js major version via NodeSource (default: 22)
  --no-docker-group             Do not add runner user to the docker group
  --dry-run                     Print planned actions without connecting or changing host
  -h, --help                    Show this help message
EOF
}

log() {
  printf '[bootstrap-ci-vps] %s\n' "$*"
}

die() {
  printf '[bootstrap-ci-vps] ERROR: %s\n' "$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)
      [[ $# -ge 2 ]] || die "--host requires a value"
      HOST="$2"
      shift 2
      ;;
    --user)
      [[ $# -ge 2 ]] || die "--user requires a value"
      ADMIN_USER="$2"
      shift 2
      ;;
    --pubkey)
      [[ $# -ge 2 ]] || die "--pubkey requires a path"
      PUBKEY_FILES+=("$2")
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 ]] || die "--identity requires a path"
      IDENTITY_FILE="$2"
      shift 2
      ;;
    --root-password-file)
      [[ $# -ge 2 ]] || die "--root-password-file requires a path"
      ROOT_PASSWORD_FILE="$2"
      shift 2
      ;;
    --ssh-port)
      [[ $# -ge 2 ]] || die "--ssh-port requires a value"
      SSH_PORT="$2"
      shift 2
      ;;
    --runner-user)
      [[ $# -ge 2 ]] || die "--runner-user requires a value"
      RUNNER_USER="$2"
      shift 2
      ;;
    --node-major)
      [[ $# -ge 2 ]] || die "--node-major requires a value"
      NODE_MAJOR="$2"
      shift 2
      ;;
    --no-docker-group)
      ADD_RUNNER_TO_DOCKER="0"
      shift
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (use --help)"
      ;;
  esac
done

[[ -n "$HOST" ]] || die "--host is required (use --help)"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "--ssh-port must be numeric: ${SSH_PORT}"
[[ "$NODE_MAJOR" =~ ^[0-9]+$ ]] || die "--node-major must be numeric: ${NODE_MAJOR}"

if [[ ${#PUBKEY_FILES[@]} -eq 0 ]]; then
  if [[ -f "${HOME}/.ssh/id_ed25519.pub" ]]; then
    PUBKEY_FILES+=("${HOME}/.ssh/id_ed25519.pub")
  elif [[ "$DRY_RUN" == "1" ]]; then
    PUBKEY_FILES+=("${HOME}/.ssh/id_ed25519.pub")
  else
    die "No --pubkey supplied and ${HOME}/.ssh/id_ed25519.pub not found"
  fi
fi

if [[ "$DRY_RUN" == "0" ]]; then
  for pub in "${PUBKEY_FILES[@]}"; do
    [[ -f "$pub" ]] || die "Missing public key file: ${pub}"
  done
  if [[ -n "$IDENTITY_FILE" && ! -f "$IDENTITY_FILE" ]]; then
    die "Missing identity file: ${IDENTITY_FILE}"
  fi
  if [[ -n "$ROOT_PASSWORD_FILE" && ! -f "$ROOT_PASSWORD_FILE" ]]; then
    die "Missing root password file: ${ROOT_PASSWORD_FILE}"
  fi
fi

[[ -f "$CLEANUP_SCRIPT_SRC" ]] || die "Missing cleanup script: ${CLEANUP_SCRIPT_SRC}"
[[ -f "$CLEANUP_SERVICE_SRC" ]] || die "Missing service template: ${CLEANUP_SERVICE_SRC}"
[[ -f "$CLEANUP_TIMER_SRC" ]] || die "Missing timer template: ${CLEANUP_TIMER_SRC}"

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN: target host=${HOST} port=${SSH_PORT}"
  log "DRY-RUN: stage 1 - create user '${ADMIN_USER}' with passwordless sudo and install pubkeys: ${PUBKEY_FILES[*]}"
  log "DRY-RUN: stage 2 - verify BatchMode key login + 'sudo -n true' as ${ADMIN_USER}@${HOST} before writing /etc/ssh/sshd_config.d/10-hardening.conf (PermitRootLogin no, PasswordAuthentication no)"
  log "DRY-RUN: stage 3 - install Docker Engine (+buildx +compose), git, curl, jq, make, python3, uv, Node.js ${NODE_MAJOR}.x, gh, Playwright Chromium system libs, /opt/hostedtoolcache"
  log "DRY-RUN: stage 4 - create '${RUNNER_USER}' (docker group=${ADD_RUNNER_TO_DOCKER}), install /usr/local/sbin/gha-runner-cleanup.sh, enable gha-runner-cleanup.service + gha-runner-cleanup.timer"
  exit 0
fi

SSH_OPTS=(
  -p "$SSH_PORT"
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=15
)
if [[ -n "$IDENTITY_FILE" ]]; then
  SSH_OPTS+=(-i "$IDENTITY_FILE" -o IdentitiesOnly=yes)
fi

PUBKEYS_B64="$(cat "${PUBKEY_FILES[@]}" | base64 -w0 2>/dev/null || cat "${PUBKEY_FILES[@]}" | base64 | tr -d '\n')"
CLEANUP_SCRIPT_B64="$(base64 -w0 < "$CLEANUP_SCRIPT_SRC" 2>/dev/null || base64 < "$CLEANUP_SCRIPT_SRC" | tr -d '\n')"
CLEANUP_SERVICE_B64="$(base64 -w0 < "$CLEANUP_SERVICE_SRC" 2>/dev/null || base64 < "$CLEANUP_SERVICE_SRC" | tr -d '\n')"
CLEANUP_TIMER_B64="$(base64 -w0 < "$CLEANUP_TIMER_SRC" 2>/dev/null || base64 < "$CLEANUP_TIMER_SRC" | tr -d '\n')"

# Determine initial connection mode:
#   admin-key : already bootstrapped (preferred for idempotent re-runs)
#   root-key  : fresh host with root SSH key
#   root-pass : fresh host with one-time root password via sshpass
CONN_MODE=""
if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${ADMIN_USER}@${HOST}" 'sudo -n true' 2>/dev/null; then
  CONN_MODE="admin-key"
elif ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@${HOST}" 'true' 2>/dev/null; then
  CONN_MODE="root-key"
elif [[ -n "$ROOT_PASSWORD_FILE" ]]; then
  command -v sshpass >/dev/null 2>&1 || die "sshpass is required when using --root-password-file"
  CONN_MODE="root-pass"
else
  die "Cannot reach ${ADMIN_USER}@${HOST} or root@${HOST} by SSH key, and no --root-password-file provided"
fi
log "Connected mode: ${CONN_MODE}"

run_bootstrap_transport() {
  case "$CONN_MODE" in
    admin-key)
      ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${ADMIN_USER}@${HOST}" 'sudo -n bash -s'
      ;;
    root-key)
      ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@${HOST}" 'bash -s'
      ;;
    root-pass)
      sshpass -f "$ROOT_PASSWORD_FILE" ssh "${SSH_OPTS[@]}" -o PubkeyAuthentication=no "root@${HOST}" 'bash -s'
      ;;
  esac
}

run_as_admin() {
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${ADMIN_USER}@${HOST}" 'sudo -n bash -s'
}

log "Stage 1/4: ensuring user '${ADMIN_USER}', sudoers, and authorized SSH keys..."
run_bootstrap_transport <<EOF
set -euo pipefail
ADMIN_USER="${ADMIN_USER}"
PUBKEYS_B64="${PUBKEYS_B64}"

if ! id "\$ADMIN_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo "\$ADMIN_USER"
else
  usermod -aG sudo "\$ADMIN_USER" || true
fi

SUDOERS_FILE="/etc/sudoers.d/90-\${ADMIN_USER}"
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "\$ADMIN_USER" > "\${SUDOERS_FILE}.tmp"
chmod 0440 "\${SUDOERS_FILE}.tmp"
visudo -cf "\${SUDOERS_FILE}.tmp" >/dev/null
mv "\${SUDOERS_FILE}.tmp" "\$SUDOERS_FILE"

SSH_DIR="/home/\${ADMIN_USER}/.ssh"
AUTH_KEYS="\${SSH_DIR}/authorized_keys"
install -d -m 0700 -o "\$ADMIN_USER" -g "\$ADMIN_USER" "\$SSH_DIR"
touch "\$AUTH_KEYS"
TMP_KEYS="\$(mktemp)"
trap 'rm -f "\$TMP_KEYS" "\${TMP_KEYS}.merged"' EXIT
printf '%s' "\$PUBKEYS_B64" | base64 -d > "\$TMP_KEYS"
cat "\$AUTH_KEYS" "\$TMP_KEYS" | awk 'NF && !seen[\$0]++' > "\${TMP_KEYS}.merged"
install -m 0600 -o "\$ADMIN_USER" -g "\$ADMIN_USER" "\${TMP_KEYS}.merged" "\$AUTH_KEYS"
echo "STAGE1_OK user=\${ADMIN_USER}"
EOF

log "Stage 2/4: verifying key login + passwordless sudo as ${ADMIN_USER}@${HOST} before hardening sshd..."
if ! ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${ADMIN_USER}@${HOST}" 'sudo -n true' 2>/dev/null; then
  die "Key-based login or passwordless sudo failed for ${ADMIN_USER}@${HOST}. Refusing to disable root/password SSH!"
fi
log "Verified ${ADMIN_USER}@${HOST} key login + sudo; applying sshd hardening..."

run_as_admin <<'EOF'
set -euo pipefail
mkdir -p /etc/ssh/sshd_config.d
cat <<'SSHD' > /etc/ssh/sshd_config.d/10-hardening.conf
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
SSHD
chmod 0644 /etc/ssh/sshd_config.d/10-hardening.conf
sshd -t
systemctl reload ssh 2>/dev/null || systemctl reload sshd
echo "STAGE2_OK sshd_hardened"
EOF

log "Stage 3/4: installing Docker, base CLI tools, uv, Node.js ${NODE_MAJOR}.x, gh, and Playwright Chromium libs..."
run_as_admin <<EOF
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
ADMIN_USER="${ADMIN_USER}"
NODE_MAJOR="${NODE_MAJOR}"

apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates \
  curl \
  gnupg \
  git \
  jq \
  make \
  python3 \
  python3-venv \
  python3-pip \
  gh \
  unzip \
  tar \
  gzip \
  fonts-liberation \
  libasound2t64 \
  libatk-bridge2.0-0t64 \
  libatk1.0-0t64 \
  libatspi2.0-0t64 \
  libcairo2 \
  libcups2t64 \
  libdrm2 \
  libgbm1 \
  libnspr4 \
  libnss3 \
  libpango-1.0-0 \
  libxcomposite1 \
  libxdamage1 \
  libxfixes3 \
  libxkbcommon0 \
  libxrandr2 \
  libxshmfence1

# Docker Engine + buildx + compose
if ! command -v docker >/dev/null 2>&1; then
  install -m 0755 -d /etc/apt/keyrings
  if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi
  ARCH="\$(dpkg --print-architecture)"
  CODENAME="\$(. /etc/os-release && echo "\$VERSION_CODENAME")"
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
    "\$ARCH" "\$CODENAME" > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker
usermod -aG docker "\$ADMIN_USER" || true

# Node.js via NodeSource
NEED_NODE=1
if command -v node >/dev/null 2>&1; then
  CURRENT_NODE_MAJOR="\$(node -v | sed 's/^v//' | cut -d. -f1)"
  if [[ "\$CURRENT_NODE_MAJOR" == "\$NODE_MAJOR" ]]; then
    NEED_NODE=0
  fi
fi
if [[ "\$NEED_NODE" == "1" ]]; then
  curl -fsSL "https://deb.nodesource.com/setup_\${NODE_MAJOR}.x" | bash -
  apt-get install -y -qq nodejs
fi

# uv in /usr/local/bin
if ! command -v uv >/dev/null 2>&1; then
  UV_INSTALL_DIR="/usr/local/bin" curl -LsSf https://astral.sh/uv/install.sh | env UV_UNMANAGED_INSTALL="/usr/local/bin" sh
fi

echo "STAGE3_OK docker=\$(docker --version | awk '{print \$3}') node=\$(node -v) uv=\$(uv --version | awk '{print \$2}') gh=\$(gh --version | head -n1 | awk '{print \$3}')"
EOF

log "Stage 4/4: creating '${RUNNER_USER}', /opt/hostedtoolcache, and installing gha-runner-cleanup timer..."
run_as_admin <<EOF
set -euo pipefail
RUNNER_USER="${RUNNER_USER}"
ADD_RUNNER_TO_DOCKER="${ADD_RUNNER_TO_DOCKER}"
CLEANUP_SCRIPT_B64="${CLEANUP_SCRIPT_B64}"
CLEANUP_SERVICE_B64="${CLEANUP_SERVICE_B64}"
CLEANUP_TIMER_B64="${CLEANUP_TIMER_B64}"

if ! id "\$RUNNER_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "\$RUNNER_USER"
fi
chmod 0750 "/home/\${RUNNER_USER}"
install -d -m 0755 -o "\$RUNNER_USER" -g "\$RUNNER_USER" "/home/\${RUNNER_USER}/runners"
install -d -m 0755 -o "\$RUNNER_USER" -g "\$RUNNER_USER" /opt/hostedtoolcache

if [[ "\$ADD_RUNNER_TO_DOCKER" == "1" ]]; then
  usermod -aG docker "\$RUNNER_USER"
fi

printf '%s' "\$CLEANUP_SCRIPT_B64" | base64 -d > /usr/local/sbin/gha-runner-cleanup.sh
chmod 0755 /usr/local/sbin/gha-runner-cleanup.sh
bash -n /usr/local/sbin/gha-runner-cleanup.sh
ln -sfn /usr/local/sbin/gha-runner-cleanup.sh /usr/local/sbin/gha-runner-prejob-guard.sh

printf '%s' "\$CLEANUP_SERVICE_B64" | base64 -d > /etc/systemd/system/gha-runner-cleanup.service
printf '%s' "\$CLEANUP_TIMER_B64" | base64 -d > /etc/systemd/system/gha-runner-cleanup.timer
chmod 0644 /etc/systemd/system/gha-runner-cleanup.service /etc/systemd/system/gha-runner-cleanup.timer

systemctl daemon-reload
systemctl enable --now gha-runner-cleanup.timer
echo "STAGE4_OK runner_user=\${RUNNER_USER} docker_group=\${ADD_RUNNER_TO_DOCKER}"
EOF

log "Bootstrap complete for ${HOST}. Next: run playbooks/ci-vps/register-runners.sh to register GitHub Actions runners."
