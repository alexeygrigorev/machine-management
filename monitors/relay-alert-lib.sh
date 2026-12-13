#!/usr/bin/env bash
# Shared Relay transport for monitor alerts that do not monitor Relay itself.
# The configured `alerts` sender owns the From header; callers never construct
# a From header or use AWS directly.

relay_sanitize_body() {
  # The Relay CloudFront WAF rejects bodies containing IP-literal URLs. Keep
  # the address readable while removing only the scheme, as DR alerts do.
  sed -E 's#https?://(\[?[0-9A-Fa-f:.]+\]?)([/:?#]|$)#\1\2#g'
}

relay_build_html_mime() {
  # $1=from_header $2=to_header $3=subject $4=body [$5=extra_headers]
  local py
  py="$(command -v python3 2>/dev/null || echo /usr/bin/python3)"
  "$py" - "$1" "$2" "$3" "$4" "${5:-}" <<'PY'
import html, re, sys
from email import policy
from email.message import EmailMessage

from_h, to_h, subj, body, extra = sys.argv[1:6]
url_re = re.compile(r'https?://[^\s<>"]+')

def linkify(line: str) -> str:
    out, pos = [], 0
    for m in url_re.finditer(line):
        if m.start() > pos:
            out.append(html.escape(line[pos:m.start()], quote=False))
        u, tr = m.group(0), ""
        while u and u[-1] in ".,;:!?)":
            if u[-1] == ")" and u.count("(") >= u.count(")"):
                break
            tr = u[-1] + tr
            u = u[:-1]
        if u:
            out.append(f'<a href="{html.escape(u, quote=True)}">{html.escape(u, quote=False)}</a>')
        if tr:
            out.append(html.escape(tr, quote=False))
        pos = m.end()
    if pos < len(line):
        out.append(html.escape(line[pos:], quote=False))
    return "".join(out)

norm = (body or "").replace("\r\n", "\n").replace("\r", "\n").strip("\n")
paras = re.split(r"\n[ \t]*\n+", norm) if norm.strip() else [""]
html_body = "\n".join("<p>" + "<br>".join(linkify(l) for l in p.split("\n")) + "</p>" for p in paras)

msg = EmailMessage(policy=policy.default.clone(max_line_length=0))
msg["From"] = from_h
msg["To"] = to_h
msg["Subject"] = subj
for line in (extra or "").splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        msg[k.strip()] = v.strip()
msg.set_content(body, cte="8bit")
msg.add_alternative(html_body, subtype="html", cte="8bit")
sys.stdout.write(msg.as_string())
PY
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
