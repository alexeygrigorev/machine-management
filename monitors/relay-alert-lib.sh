#!/usr/bin/env bash
# Shared Relay transport for monitor alerts that do not monitor Relay itself.
# The configured `alerts` sender owns the From header; callers never construct
# a From header or use AWS directly.

relay_sanitize_body() {
  # The Relay CloudFront WAF rejects bodies containing IP-literal URLs. Keep
  # the address readable while removing only the scheme, as DR alerts do.
  sed -E 's#https?://(\[?[0-9A-Fa-f:.]+\]?)([/:?#]|$)#\1\2#g'
}

relay_send_alert() {
  local recipients="${1// /,}" subject="$2" body="$3"
  local recipient config bin sent=0 err=""
  local -a addresses=()
  RELAY_LAST_ERROR=""
  IFS=',' read -r -a addresses <<< "$recipients"

  config="${RELAY_MONITOR_CONFIG:-}"
  if [[ -z "$config" ]]; then
    if [[ -r /etc/relay-monitors.toml ]]; then
      config=/etc/relay-monitors.toml
    elif [[ -r /home/alexey/.config/datamailer/config.toml ]]; then
      # The Hetzner host's daily digest runs as root but uses Alexey's
      # separately managed Relay Maintenance client.
      config=/home/alexey/.config/datamailer/config.toml
    else
      config="${HOME}/.config/datamailer/config.toml"
    fi
  fi
  bin="${DATAMAILER_BIN:-}"
  if [[ -z "$bin" ]]; then
    if [[ -x /usr/local/bin/datamailer ]]; then
      bin=/usr/local/bin/datamailer
    elif [[ -x /home/alexey/.local/bin/datamailer ]]; then
      bin=/home/alexey/.local/bin/datamailer
    elif [[ -x "${HOME}/.local/bin/datamailer" ]]; then
      bin="${HOME}/.local/bin/datamailer"
    elif [[ -x /usr/local/bin/relay ]]; then
      # The Relay client CLI was renamed from `datamailer` to `relay` (same
      # `send --from/--to/--subject` flags and DATAMAILER_CONFIG). Without this
      # fallback RMTHZ monitors logged via=no and sent nothing (intake 19fefe6f).
      bin=/usr/local/bin/relay
    elif [[ -x /home/alexey/.local/bin/relay ]]; then
      bin=/home/alexey/.local/bin/relay
    elif [[ -x "${HOME}/.local/bin/relay" ]]; then
      bin="${HOME}/.local/bin/relay"
    else
      bin="$(command -v datamailer 2>/dev/null || true)"
    fi
  fi

  if [[ ! -x "$bin" ]]; then
    RELAY_LAST_ERROR="datamailer/relay CLI binary not found or not executable"
    return 1
  fi
  for recipient in "${addresses[@]}"; do
    [[ -n "$recipient" ]] || continue
    if ! err="$(printf '%s\n' "$body" | relay_sanitize_body \
      | env -u DATAMAILER_API_KEY -u DATAMAILER_URL \
        DATAMAILER_CONFIG="$config" "$bin" send --from alerts \
        --to "$recipient" --subject "$subject" 2>&1)"; then
      err="${err//$'\r'/}"
      err="${err//$'\n'/ | }"
      RELAY_LAST_ERROR="${err:-relay CLI exited non-zero}"
      return 1
    fi
    sent=$((sent + 1))
  done
  if [[ "$sent" -le 0 ]]; then
    RELAY_LAST_ERROR="no recipients provided"
    return 1
  fi
  return 0
}
