#!/usr/bin/env bash
# Idempotent helper to register one or more GitHub Actions self-hosted runners
# on a bootstrapped CI VPS, apply the 20-resilience.conf systemd drop-in, and
# verify that every runner comes online in GitHub.
#
# Security:
#   - Registration tokens are fetched on demand via `gh api` and piped over
#     stdin to the remote host. Tokens are NEVER printed, logged, or passed
#     on command lines.
#
# Usage:
#   ./playbooks/ci-vps/register-runners.sh \
#     --host contabo-ci-2 \
#     --repo DataTalksClub/website \
#     --prefix contabo-ci2-web \
#     --count 2 \
#     --labels self-hosted,linux,x64,contabo-ci-2 \
#     --mem-high 6G \
#     --mem-max 8G
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESILIENCE_TEMPLATE="${SCRIPT_DIR}/templates/20-resilience.conf"

HOST=""
REPO=""
PREFIX=""
COUNT="1"
LABELS="self-hosted,linux,x64"
MEM_HIGH="6G"
MEM_MAX="8G"
RUNNER_USER="gha-runner"
RUNNER_BASE_DIR="/home/gha-runner/runners"
# One uv cache per runner: a shared ~/.cache/uv let one job's `uv cache prune`
# delete another job's `uv run --with` environment (9 Dec 2026).
UV_CACHE_BASE="/home/gha-runner/.cache/uv-runners"
RUNNER_VERSION=""
IDENTITY_FILE=""
VERIFY_TIMEOUT="30"
DRY_RUN="0"

usage() {
  cat <<'EOF'
Usage: register-runners.sh --host <ssh-host> --repo <owner/name> --prefix <name> [options]

Idempotently installs, configures, hardens, and verifies GitHub Actions runners.

Options:
  --host <ssh-host>           SSH alias or user@host (required)
  --repo <owner/name>         GitHub repository in owner/name format (required)
  --prefix <name>             Runner name prefix (required; named <prefix>-1..<prefix>-N
                              when --count > 1, or <prefix> when --count 1)
  --count <N>                 Number of runners to register (default: 1)
  --labels <csv>              Comma-separated runner labels (default: self-hosted,linux,x64)
  --mem-high <size>           systemd MemoryHigh limit (default: 6G)
  --mem-max <size>            systemd MemoryMax limit (default: 8G)
  --runner-user <user>        OS user running the runner service (default: gha-runner)
  --runner-base-dir <dir>     Base directory for runner checkouts (default: /home/gha-runner/runners)
  --runner-version <ver>      actions/runner version without leading v (default: latest release)
  --identity <path>           Optional SSH private key
  --verify-timeout <sec>      Seconds to wait for runners to appear online (default: 30)
  --dry-run                   Print planned actions without calling GitHub API or SSH
  -h, --help                  Show this help message
EOF
}

log() {
  printf '[register-runners] %s\n' "$*"
}

die() {
  printf '[register-runners] ERROR: %s\n' "$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)
      [[ $# -ge 2 ]] || die "--host requires a value"
      HOST="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || die "--repo requires a value"
      REPO="$2"
      shift 2
      ;;
    --prefix)
      [[ $# -ge 2 ]] || die "--prefix requires a value"
      PREFIX="$2"
      shift 2
      ;;
    --count)
      [[ $# -ge 2 ]] || die "--count requires a value"
      COUNT="$2"
      shift 2
      ;;
    --labels)
      [[ $# -ge 2 ]] || die "--labels requires a value"
      LABELS="$2"
      shift 2
      ;;
    --mem-high)
      [[ $# -ge 2 ]] || die "--mem-high requires a value"
      MEM_HIGH="$2"
      shift 2
      ;;
    --mem-max)
      [[ $# -ge 2 ]] || die "--mem-max requires a value"
      MEM_MAX="$2"
      shift 2
      ;;
    --runner-user)
      [[ $# -ge 2 ]] || die "--runner-user requires a value"
      RUNNER_USER="$2"
      shift 2
      ;;
    --runner-base-dir)
      [[ $# -ge 2 ]] || die "--runner-base-dir requires a value"
      RUNNER_BASE_DIR="$2"
      shift 2
      ;;
    --runner-version)
      [[ $# -ge 2 ]] || die "--runner-version requires a value"
      RUNNER_VERSION="${2#v}"
      shift 2
      ;;
    --identity)
      [[ $# -ge 2 ]] || die "--identity requires a path"
      IDENTITY_FILE="$2"
      shift 2
      ;;
    --verify-timeout)
      [[ $# -ge 2 ]] || die "--verify-timeout requires a value"
      VERIFY_TIMEOUT="$2"
      shift 2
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
[[ -n "$REPO" ]] || die "--repo is required (use --help)"
[[ "$REPO" == */* ]] || die "--repo must be in owner/name format: ${REPO}"
[[ -n "$PREFIX" ]] || die "--prefix is required (use --help)"
[[ "$COUNT" =~ ^[1-9][0-9]*$ ]] || die "--count must be a positive integer: ${COUNT}"
[[ "$VERIFY_TIMEOUT" =~ ^[0-9]+$ ]] || die "--verify-timeout must be numeric: ${VERIFY_TIMEOUT}"
[[ -f "$RESILIENCE_TEMPLATE" ]] || die "Missing resilience template: ${RESILIENCE_TEMPLATE}"

RUNNER_NAMES=()
if [[ "$COUNT" -eq 1 ]]; then
  RUNNER_NAMES+=("${PREFIX}")
else
  for ((i = 1; i <= COUNT; i++)); do
    RUNNER_NAMES+=("${PREFIX}-${i}")
  done
fi

REPO_SLUG="${REPO//\//-}"
RESILIENCE_CONF="$(sed -e "s/__MEMORY_HIGH__/${MEM_HIGH}/g" -e "s/__MEMORY_MAX__/${MEM_MAX}/g" "$RESILIENCE_TEMPLATE")"

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY-RUN: host=${HOST} repo=${REPO} labels=${LABELS} mem_high=${MEM_HIGH} mem_max=${MEM_MAX}"
  log "DRY-RUN: runner_user=${RUNNER_USER} base_dir=${RUNNER_BASE_DIR} version=${RUNNER_VERSION:-latest}"
  for name in "${RUNNER_NAMES[@]}"; do
    unit="actions.runner.${REPO_SLUG}.${name}.service"
    log "DRY-RUN: ensure ${RUNNER_BASE_DIR}/${name}, fetch token via gh api (not logged), install/start ${unit} with 20-resilience.conf, UV_CACHE_DIR=${UV_CACHE_BASE}/${name}"
  done
  log "DRY-RUN: verify all ${#RUNNER_NAMES[@]} runner(s) report status=online via gh api repos/${REPO}/actions/runners"
  exit 0
fi

command -v gh >/dev/null 2>&1 || die "gh CLI is required"
command -v jq >/dev/null 2>&1 || die "jq is required"

if [[ -n "$IDENTITY_FILE" && ! -f "$IDENTITY_FILE" ]]; then
  die "Missing identity file: ${IDENTITY_FILE}"
fi

SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=15
)
if [[ -n "$IDENTITY_FILE" ]]; then
  SSH_OPTS+=(-i "$IDENTITY_FILE" -o IdentitiesOnly=yes)
fi

if [[ -z "$RUNNER_VERSION" ]]; then
  RUNNER_VERSION="$(gh api repos/actions/runner/releases/latest --jq '.tag_name | ltrimstr("v")')"
  [[ -n "$RUNNER_VERSION" ]] || die "Failed to determine latest actions/runner version"
fi
log "Using actions/runner v${RUNNER_VERSION}"

# Ensure cached tarball exists on remote host
log "Ensuring /opt/actions-runner-${RUNNER_VERSION}.tar.gz is cached on ${HOST}..."
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$HOST" "sudo -n bash -s -- '${RUNNER_VERSION}'" <<'EOF'
set -euo pipefail
VER="$1"
TARBALL="/opt/actions-runner-${VER}.tar.gz"
if [[ ! -s "$TARBALL" ]]; then
  TMP_TAR="${TARBALL}.tmp"
  curl -fsSL "https://github.com/actions/runner/releases/download/v${VER}/actions-runner-linux-x64-${VER}.tar.gz" -o "$TMP_TAR"
  mv "$TMP_TAR" "$TARBALL"
fi
EOF

RESILIENCE_B64="$(printf '%s\n' "$RESILIENCE_CONF" | base64 -w0 2>/dev/null || printf '%s\n' "$RESILIENCE_CONF" | base64 | tr -d '\n')"

for name in "${RUNNER_NAMES[@]}"; do
  runner_dir="${RUNNER_BASE_DIR}/${name}"
  unit="actions.runner.${REPO_SLUG}.${name}.service"

  # shellcheck disable=SC2029
  already_configured="$(ssh "${SSH_OPTS[@]}" "$HOST" "sudo -n test -f '${runner_dir}/.runner' && echo yes || echo no")"

  if [[ "$already_configured" == "yes" ]]; then
    log "Runner '${name}' already configured at ${runner_dir}; ensuring service & resilience drop-in..."
  else
    log "Configuring runner '${name}' for ${REPO}..."
    # Fetch short-lived registration token; never print or pass in argv
    token="$(gh api -X POST "repos/${REPO}/actions/runners/registration-token" --jq '.token')"
    [[ -n "$token" ]] || die "Failed to obtain registration token for ${REPO}"

    # Pipe ONLY the token over stdin; the remote command reads it with `read -r`
    # so the token never appears in local or remote process argv or logs.
    # shellcheck disable=SC2029
    printf '%s\n' "$token" | ssh "${SSH_OPTS[@]}" "$HOST" \
      "sudo -n bash -c 'set -euo pipefail; set +x; RUNNER_USER=\$1; RUNNER_DIR=\$2; TARBALL=\$3; REPO_URL=\$4; RUNNER_NAME=\$5; RUNNER_LABELS=\$6; IFS= read -r REG_TOKEN; [[ -n \"\$REG_TOKEN\" ]] || { echo \"Empty registration token\" >&2; exit 1; }; install -d -m 0755 -o \"\$RUNNER_USER\" -g \"\$RUNNER_USER\" \"\$RUNNER_DIR\"; if [[ ! -x \"\${RUNNER_DIR}/config.sh\" ]]; then su -s /bin/bash \"\$RUNNER_USER\" -c \"tar -xzf \\\"\$TARBALL\\\" -C \\\"\$RUNNER_DIR\\\"\"; fi; sudo -u \"\$RUNNER_USER\" env REG_TOKEN=\"\$REG_TOKEN\" bash -c \"set -euo pipefail; set +x; cd \\\"\\\$1\\\" && ./config.sh --unattended --url \\\"\\\$2\\\" --token \\\"\\\$REG_TOKEN\\\" --name \\\"\\\$3\\\" --labels \\\"\\\$4\\\" --work _work --replace\" _ \"\$RUNNER_DIR\" \"\$REPO_URL\" \"\$RUNNER_NAME\" \"\$RUNNER_LABELS\"; unset REG_TOKEN' _ '${RUNNER_USER}' '${runner_dir}' '/opt/actions-runner-${RUNNER_VERSION}.tar.gz' 'https://github.com/${REPO}' '${name}' '${LABELS}'"
    unset token
  fi

  # Ensure .env, systemd service installation, 20-resilience.conf drop-in, and active state
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$HOST" \
    "sudo -n bash -s -- '${RUNNER_USER}' '${runner_dir}' '${unit}' '${RESILIENCE_B64}' '${UV_CACHE_BASE}/${name}'" <<'EOF'
set -euo pipefail
RUNNER_USER="$1"
RUNNER_DIR="$2"
UNIT="$3"
RESILIENCE_B64="$4"
UV_CACHE="$5"

ENV_FILE="${RUNNER_DIR}/.env"
touch "$ENV_FILE"
for kv in \
  "RUNNER_TOOL_CACHE=/opt/hostedtoolcache" \
  "AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache" \
  "LANG=C.UTF-8" \
  "UV_CACHE_DIR=${UV_CACHE}"; do
  key="${kv%%=*}"
  if ! grep -q "^${key}=" "$ENV_FILE"; then
    printf '%s\n' "$kv" >> "$ENV_FILE"
  fi
done
chown "${RUNNER_USER}:${RUNNER_USER}" "$ENV_FILE"
install -d -m 0755 -o "$RUNNER_USER" -g "$RUNNER_USER" "$(dirname "$UV_CACHE")" "$UV_CACHE"

if [[ ! -f "/etc/systemd/system/${UNIT}" ]]; then
  (cd "$RUNNER_DIR" && ./svc.sh install "$RUNNER_USER")
fi

install -d -m 0755 "/etc/systemd/system/${UNIT}.d"
printf '%s' "$RESILIENCE_B64" | base64 -d > "/etc/systemd/system/${UNIT}.d/20-resilience.conf"
chmod 0644 "/etc/systemd/system/${UNIT}.d/20-resilience.conf"

systemctl daemon-reload
systemctl enable --now "$UNIT"
systemctl is-active --quiet "$UNIT"
echo "UNIT_ACTIVE ${UNIT}"
EOF
done

log "Verifying runner online status in GitHub (${REPO})..."
deadline=$((SECONDS + VERIFY_TIMEOUT))
all_online=0
while true; do
  runners_json="$(gh api "repos/${REPO}/actions/runners" --paginate)"
  missing=0
  for name in "${RUNNER_NAMES[@]}"; do
    status="$(printf '%s' "$runners_json" | jq -r --arg n "$name" '.runners[] | select(.name == $n) | .status' | head -n1)"
    if [[ "$status" != "online" ]]; then
      missing=1
    fi
  done
  if [[ "$missing" -eq 0 ]]; then
    all_online=1
    break
  fi
  if [[ $SECONDS -ge $deadline ]]; then
    break
  fi
  sleep 3
done

printf '%-32s %-10s %-6s %s\n' "RUNNER" "STATUS" "BUSY" "LABELS"
for name in "${RUNNER_NAMES[@]}"; do
  row="$(printf '%s' "$runners_json" | jq -r --arg n "$name" '
    (.runners[] | select(.name == $n) | [
      .name,
      .status,
      (.busy | tostring),
      ([.labels[].name] | join(","))
    ]) // [$n, "missing", "-", "-"] | @tsv
  ' | head -n1)"
  IFS=$'\t' read -r r_name r_status r_busy r_labels <<< "$row"
  printf '%-32s %-10s %-6s %s\n' "$r_name" "$r_status" "$r_busy" "$r_labels"
done

if [[ "$all_online" -ne 1 ]]; then
  die "One or more runners did not reach 'online' within ${VERIFY_TIMEOUT}s"
fi

log "All ${#RUNNER_NAMES[@]} runner(s) are active and online."
