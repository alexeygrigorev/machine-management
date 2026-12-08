# Retired `prod` alias monitor target: verification (2026-12-08)

Intake 1ce1d708 (investigation 162dfe54). Alexey retired the alias in aws-infra
a9c3e73/1a6d0da and removed its Route53 health check d87606a; NXDOMAIN is expected.
No AWS changes were made here.

## Finding
The monitor target was already replaced by dd66c01a (PR #42, `3df985b`, see
`monitor-escalation-drill-2026-12-07.md`). No further code or config change was needed.

| Check | Result (2026-12-08 ~04:06Z) |
|---|---|
| contabo-b `/etc/coolify-healthcheck.env` (public pager, `SKIP_PUBLIC_HTTP_CHECKS=0`) | `website=https://datatalks.club/health/ready`, `website_ready` and `website_home` on apex; 0 alias occurrences |
| contabo-a `/etc/coolify-healthcheck.env` (`SKIP_PUBLIC_HTTP_CHECKS=1`) | apex only; 0 alias occurrences |
| Hetzner `contabo-deadman.sh` (sha256 `5da967e2…`, same as #42) | default `website_ready` = apex |
| contabo-b `coolify-healthcheck.log` | last alias FAIL 2026-12-07T09:55Z; none since. Scheduled runs at 04:05Z: `OK check=http-website: https://datatalks.club/health/ready -> 200`, `OK content-website_ready ... -> 200`, latency probes 200 |
| Repo guard `monitors/tests/test-retired-probe-hosts.sh` | 5 passed, 0 failed |

Public checks are preserved (relay, courses, website, aishl). Apex DNS failure detection
is retained: an unresolvable probe host is reported by `coolify-healthcheck.sh` as
class `monitor-misconfig` (alert text says it can be a real DNS outage), and
`contabo-deadman.sh` still FAILs on curl errors for the apex URL.

The alias remains only in `deployments/coolify-rolling-web.json` (Coolify router domain
snapshot, not a probe) and dated inventory records, both allowlisted by the guard.
