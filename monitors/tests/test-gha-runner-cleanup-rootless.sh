#!/usr/bin/env bash
# Offline test: the rootless Docker prune in gha-runner-cleanup.sh removes our
# own images even when they are digest-only (<none>:<none> in `docker images`)
# and removes old unreferenced anonymous volumes, while keeping fresh images,
# third-party images and young volumes (contabo-obs 86% disk, t2059u).
# Uses a fake docker CLI; no daemon, systemd or runner paths are touched.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${ROOT_DIR}/monitors/gha-runner-cleanup.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }

OLD="$(date -u -d '-5 hours' '+%Y-%m-%d %H:%M:%S +0000 UTC')"
NEW="$(date -u -d '-10 minutes' '+%Y-%m-%d %H:%M:%S +0000 UTC')"
VOLD="$(date -d '-3 days' '+%Y-%m-%dT%H:%M:%S%:z')"
VNEW="$(date -d '-5 minutes' '+%Y-%m-%dT%H:%M:%S%:z')"
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$TMP/calls"
case "\$1 \$2" in
  "images --format")
    printf '%s\n' \
      "aaa111|<none>:<none>|$OLD" \
      "bbb222|<none>:<none>|$NEW" \
      "ccc333|ghcr.io/datatalksclub/website:20261221-old|$OLD" \
      "ddd444|ghcr.io/datatalksclub/website:20261221-new|$NEW" \
      "eee555|postgres:16|$OLD" \
      "fff666|<none>:<none>|$OLD" ;;
  "image inspect")
    case "\${@: -1}" in
      aaa111) printf 'ghcr.io/datatalksclub/relay@sha256:aaa111\nghcr.io/datatalksclub/relay@sha256:aaa111\n' ;;
      bbb222) printf 'ghcr.io/datatalksclub/relay@sha256:bbb222\n' ;;
      fff666) printf 'docker.io/library/redis@sha256:fff666\n' ;;
    esac ;;
  "volume ls")
    [[ "\$*" == *"dangling=true"* && "\$*" == *"label=com.docker.volume.anonymous"* ]] || exit 0
    printf 'volold1\nvolold2\nvolnew\n' ;;
  "volume inspect")
    case "\${@: -1}" in
      volnew) echo "$VNEW" ;;
      *) echo "$VOLD" ;;
    esac ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker"

env RUNNER_BASE_DIR="$TMP/no-runners" SKIP_SYSTEMD_HARDEN=1 PATH="$TMP/bin:$PATH" \
  ROOTLESS_DOCKER_USERS="$(id -un)" ROOTLESS_SOCKET_OVERRIDE=1 DOCKER_BIN="$TMP/bin/docker" \
  DISK_USED_PCT_OVERRIDE=50 DOCKER_PRUNE_PCT=101 DISK_AVAIL_KB_OVERRIDE=1048576 \
  RUNUSER_BIN=/nonexistent bash "$SCRIPT" >"$TMP/log" 2>&1 || { cat "$TMP/log"; fail "cleanup exited non-zero"; }

grep -qx 'rmi ghcr.io/datatalksclub/relay@sha256:aaa111' "$TMP/calls" || { cat "$TMP/calls"; fail "old digest-only own image not removed"; }
grep -qx 'rmi ghcr.io/datatalksclub/website:20261221-old' "$TMP/calls" || fail "old own tag not removed"
! grep -q 'rmi .*bbb222' "$TMP/calls" || fail "fresh digest-only own image removed"
! grep -q 'rmi .*20261221-new' "$TMP/calls" || fail "fresh own tag removed"
! grep -q 'rmi .*postgres' "$TMP/calls" || fail "third-party tag removed"
! grep -q 'rmi .*redis' "$TMP/calls" || fail "third-party digest-only image removed"
pass "own images removed by tag and by digest-only ref after the age floor"

grep -qx 'volume rm volold1' "$TMP/calls" && grep -qx 'volume rm volold2' "$TMP/calls" || fail "old anonymous volumes not removed"
! grep -q 'volume rm volnew' "$TMP/calls" || fail "young anonymous volume removed"
! grep -q 'volume prune' "$TMP/calls" || fail "unfiltered volume prune used"
pass "old unreferenced anonymous volumes removed, young kept"

grep -q 'removed 2 own images, 2 anonymous volumes' "$TMP/log" || { cat "$TMP/log"; fail "summary log line"; }
pass "summary log"
