#!/usr/bin/env bash
# Fixed, sanitized notification: never send API bodies or runtime environment.
# Each OnFailure unit names its own component so an alert points at the unit
# that actually failed (the CMP poller used to reuse the follower's message).
set -euo pipefail
event="${1:-coolify-rolling-web}"
case "$event" in
  coolify-rolling-web)
    subject='[infra] production release follower failed'
    body='The production release follower failed. Current serving containers are retained. Inspect journalctl --user -u coolify-rolling-web.service on the operator host.'
    ;;
  cmp-release-poller)
    subject='[infra] CMP release poller failed'
    body='The CMP release poller failed. Running CMP containers are unchanged. Inspect journalctl --user -u cmp-release-poller.service on the operator host.'
    ;;
  source-unavailable|source-recovered)
    app="${2:-}"
    if [[ ! "$app" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
      echo 'Invalid follower application name.' >&2
      exit 2
    fi
    source="$app"
    if [[ "$app" == cmp ]]; then
      source='CMP release source (cmp-staging)'
    fi
    if [[ "$event" == source-recovered ]]; then
      subject="[infra] $source recovered"
      body="The follower can reconcile $app again. Inspect journalctl --user -u coolify-rolling-web.service on the operator host."
    else
      case "${3:-}" in
        no-running-container) detail='The source web container is stopped or missing.' ;;
        no-healthy-container) detail='No healthy source release is available.' ;;
        '') detail='The source release is unavailable.' ;;
        *) echo 'Invalid follower source reason.' >&2; exit 2 ;;
      esac
      subject="[infra] $source unavailable"
      body="$detail The current public container is retained. Inspect journalctl --user -u coolify-rolling-web.service on the operator host."
    fi
    ;;
  *)
    echo 'Usage: rolling-follower-failure.sh [coolify-rolling-web|cmp-release-poller|source-unavailable APP [REASON]|source-recovered APP]' >&2
    exit 2
    ;;
esac
printf 'To: dev@dtcdev.click\nFrom: DTC Alerts <alerts@dtcdev.click>\nSubject: %s\n\n%s\n' "$subject" "$body" \
  | ssh -o BatchMode=yes -o ConnectTimeout=10 contabo-a sudo msmtp -a alerts dev@dtcdev.click
