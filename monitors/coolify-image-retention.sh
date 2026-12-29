#!/usr/bin/env bash
# Keep only the newest digest-pinned images of one registry repository.
#
# Why: website deploys pull ghcr.io/datatalksclub/website by digest, about 15
# images a day. Digest-pinned images are not "dangling", so `docker image
# prune` never removes them; 209 of them held most of the image space on contabo-b
# by 2026-12-29.
#
# Safe by design: dry-run unless --apply; only the listed repositories; only
# images with a registry digest and no tag (they can be pulled again); never
# forced, so Docker itself refuses any image a container uses; the KEEP newest
# always stay. Skips the run while a Coolify deployment helper is active.
#
# Usage: coolify-image-retention.sh [--apply]
#   IMAGE_REPOS="ghcr.io/datatalksclub/website"  KEEP_IMAGES=15
set -euo pipefail

APPLY=0
case "${1:-}" in
  --apply) APPLY=1 ;;
  "") ;;
  *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac
IMAGE_REPOS="${IMAGE_REPOS:-ghcr.io/datatalksclub/website}"
KEEP_IMAGES="${KEEP_IMAGES:-15}"
[[ "$KEEP_IMAGES" =~ ^[0-9]+$ && "$KEEP_IMAGES" -ge 5 ]] || { echo "KEEP_IMAGES must be >= 5" >&2; exit 2; }

exec 9>"${LOCK_FILE:-/run/coolify-image-retention.lock}"
flock -n 9 || { echo "another run is active"; exit 0; }

containers="$(docker ps --format '{{.Image}}')"
if grep -q '^coollabsio/coolify-helper' <<<"$containers"; then
  echo "Coolify deployment active, skipping"
  exit 0
fi
in_use="$(docker ps -aq --no-trunc | xargs -r docker inspect --format '{{.Image}}' | sort -u)"

removed=0; refused=0; kept=0
for repo in $IMAGE_REPOS; do
  listing="$(docker images "$repo" --digests --no-trunc --format '{{.CreatedAt}}|{{.Tag}}|{{.Digest}}|{{.ID}}' | sort -r)"
  n=0
  while IFS='|' read -r created tag digest id; do
    [[ -n "$created" ]] || continue
    n=$((n + 1))
    if (( n <= KEEP_IMAGES )) || [[ "$tag" != '<none>' || "$digest" != sha256:* ]] \
        || grep -Fxq "$id" <<<"$in_use"; then
      kept=$((kept + 1)); continue
    fi
    if [[ "$APPLY" == 0 ]]; then
      echo "WOULD-REMOVE $repo@$digest ($created)"; removed=$((removed + 1)); continue
    fi
    if docker image remove "$repo@$digest" >/dev/null 2>&1; then
      removed=$((removed + 1))
    else
      echo "REFUSED $repo@$digest"; refused=$((refused + 1))
    fi
  done <<<"$listing"
done
echo "apply=$APPLY removed=$removed kept=$kept refused=$refused disk=$(df --output=pcent / | tail -1 | tr -d ' ')"
