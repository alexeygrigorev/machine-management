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
"$(command -v python3 2>/dev/null || echo /usr/bin/python3)" - "$subject" "$body" <<'PY' \
  | ssh -o BatchMode=yes -o ConnectTimeout=10 contabo-a sudo msmtp -a alerts dev@dtcdev.click
import html, re, sys
from email import policy
from email.message import EmailMessage

subj, body = sys.argv[1], sys.argv[2]
url_re = re.compile(r'https?://[^\s<>"]+')
def linkify(line):
    out, pos = [], 0
    for m in url_re.finditer(line):
        if m.start() > pos: out.append(html.escape(line[pos:m.start()], quote=False))
        u = m.group(0)
        out.append(f'<a href="{html.escape(u, quote=True)}">{html.escape(u, quote=False)}</a>')
        pos = m.end()
    if pos < len(line): out.append(html.escape(line[pos:], quote=False))
    return "".join(out)
norm = (body or "").replace("\r\n", "\n").replace("\r", "\n").strip("\n")
paras = re.split(r"\n[ \t]*\n+", norm) if norm.strip() else [""]
html_body = "\n".join("<p>" + "<br>".join(linkify(l) for l in p.split("\n")) + "</p>" for p in paras)
msg = EmailMessage(policy=policy.default.clone(max_line_length=0))
msg["To"] = "dev@dtcdev.click"
msg["From"] = "DTC Alerts <alerts@dtcdev.click>"
msg["Subject"] = subj
msg.set_content(body, cte="8bit")
msg.add_alternative(html_body, subtype="html", cte="8bit")
sys.stdout.write(msg.as_string())
PY
