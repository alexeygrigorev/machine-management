#!/usr/bin/env bash
# Offline test: gha-runner-cleanup.sh gives each runner its own uv cache and
# prunes only idle runners' caches under disk pressure. No systemd, docker or
# real runner paths are touched.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${ROOT_DIR}/monitors/gha-runner-cleanup.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }

BASE="$TMP/runners"
mkdir -p "$BASE/a" "$BASE/b" "$BASE/c" "$TMP/bin"
touch "$BASE/a/.runner" "$BASE/b/.runner" "$BASE/c/.runner"
printf 'LANG=C.UTF-8' > "$BASE/a/.env"                      # no trailing newline
printf 'LANG=C.UTF-8\nUV_CACHE_DIR=%s/custom\n' "$TMP" > "$BASE/b/.env"
mkdir -p "$TMP/custom"

cat > "$TMP/bin/uv" <<STUB
#!/usr/bin/env bash
echo "\${UV_CACHE_DIR} \$*" >> "$TMP/uv_calls"
STUB
chmod +x "$TMP/bin/uv"

run() {
  env RUNNER_BASE_DIR="$BASE" UV_CACHE_BASE="$TMP/uv-runners" UV_BIN="$TMP/bin/uv" \
    SKIP_SYSTEMD_HARDEN=1 ROOTLESS_DOCKER_USERS="" DOCKER_BIN=/nonexistent DOCKER_PRUNE_PCT=101 \
    RUNUSER_BIN="$TMP/bin/runuser-unused" "$@" bash "$SCRIPT" >"$TMP/log" 2>&1 || { cat "$TMP/log"; fail "cleanup exited non-zero"; }
}

# 1. Below the aggressive threshold: env lines are added, no prune.
run DISK_USED_PCT_OVERRIDE=10 AGGRESSIVE_DISK_PCT=75 BUSY_RUNNERS_OVERRIDE=none
[[ "$(cat "$BASE/a/.env")" == $'LANG=C.UTF-8\nUV_CACHE_DIR='"$TMP"'/uv-runners/a' ]] || fail "runner a .env: $(cat "$BASE/a/.env")"
grep -qx "UV_CACHE_DIR=$TMP/uv-runners/c" "$BASE/c/.env" || fail "runner c without .env did not get UV_CACHE_DIR"
[[ "$(grep -c '^UV_CACHE_DIR=' "$BASE/b/.env")" == 1 ]] && grep -qx "UV_CACHE_DIR=$TMP/custom" "$BASE/b/.env" || fail "existing UV_CACHE_DIR was rewritten"
[[ -d "$TMP/uv-runners/a" && -d "$TMP/uv-runners/c" ]] || fail "cache dirs not created"
[[ ! -e "$TMP/uv_calls" ]] || fail "uv prune ran below the aggressive threshold"
pass "per-runner UV_CACHE_DIR written once"

# 2. Idempotent second run.
run DISK_USED_PCT_OVERRIDE=10 AGGRESSIVE_DISK_PCT=75 BUSY_RUNNERS_OVERRIDE=none
[[ "$(grep -c '^UV_CACHE_DIR=' "$BASE/a/.env")" == 1 ]] || fail "UV_CACHE_DIR duplicated"
pass "idempotent"

# 3. Aggressive: idle runners pruned with their own cache, busy runner skipped.
run DISK_USED_PCT_OVERRIDE=90 AGGRESSIVE_DISK_PCT=75 BUSY_RUNNERS_OVERRIDE=b
grep -qx "$TMP/uv-runners/a cache prune" "$TMP/uv_calls" || fail "idle runner a not pruned: $(cat "$TMP/uv_calls")"
grep -qx "$TMP/uv-runners/c cache prune" "$TMP/uv_calls" || fail "idle runner c not pruned"
! grep -q "$TMP/custom" "$TMP/uv_calls" || fail "busy runner b was pruned"
pass "aggressive prune of idle runner caches only"
