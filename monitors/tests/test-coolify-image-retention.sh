#!/usr/bin/env bash
# Offline test with a fake docker: keep-N, in-use, tagged and dry-run rules.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -r -- "$work"' EXIT
cat > "$work/docker" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  ps) if [[ "$2" == --format ]]; then echo "${HELPER:-app:1}"; else echo c1; fi ;;
  inspect) echo sha256:id08 ;;
  images) for i in 01 02 03 04 05 06 07 08 09; do
            tag='<none>'; [[ $i == 09 ]] && tag=v9
            echo "2026-12-$((30 - 10#$i)) 10:00|$tag|sha256:d$i|sha256:id$i"; done ;;
  image) echo "$3" >> "$REMOVED" ;;
esac
FAKE
chmod +x "$work/docker"
export PATH="$work:$PATH" REMOVED="$work/removed" LOCK_FILE="$work/lock" KEEP_IMAGES=5
touch "$REMOVED"
run() { bash "$here/coolify-image-retention.sh" "$@"; }
run | grep -q 'removed=2 kept=7 refused=0' || { echo "FAIL dry-run count"; exit 1; }
[[ ! -s "$REMOVED" ]] || { echo "FAIL dry-run removed images"; exit 1; }
HELPER=coollabsio/coolify-helper:1 run --apply | grep -q skipping || { echo "FAIL deploy guard"; exit 1; }
[[ ! -s "$REMOVED" ]] || { echo "FAIL removed during deploy"; exit 1; }
run --apply >/dev/null
diff <(printf 'ghcr.io/datatalksclub/website@sha256:d0%s\n' 6 7) "$REMOVED" || { echo "FAIL wrong set"; exit 1; }
if KEEP_IMAGES=1 run >/dev/null 2>&1; then echo "FAIL low KEEP accepted"; exit 1; fi
echo "PASS coolify-image-retention"
