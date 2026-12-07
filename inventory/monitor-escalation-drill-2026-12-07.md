# Monitor escalation + monitor-misconfig: install and live drill (2026-12-07)

Intake dd66c01a (t4278u/t4279u). Code: PR #42, merged to `main` as
`3df985ba440dfc1cac608a50b3275c48dd56d3d9` (PR head `2a9629d`, CI `unit-tests` green).

## Why
From 2026-12-06 23:00Z the retired website alias no longer resolved, but both
monitors still probed it. That permanent DNS FAIL kept the `website` incident open,
so the gate HELD the real 2026-12-07 09:30-09:39Z outage and no mail went out.
Meanwhile contabo-deadman repeated the stale FAIL every hour.

## Installed (sha256, identical to `main` 3df985b)

| Host | File | sha256 |
|---|---|---|
| contabo-a, contabo-b | /usr/local/sbin/coolify-healthcheck.sh | 069d18cd54ac76e8fe69c8b18dc634eb08480a0e6b7ecdf1e114766e92aaf3fc |
| contabo-a, contabo-b, Hetzner | /usr/local/sbin/incident-gate.sh | 5f42851a3dbcb7a0dbf8075b09a95405b6fdd298881c5d40ed1bd2812e8b7e9b |
| contabo-a, contabo-b | /usr/local/sbin/relay-alert-lib.sh | f80001dff562a19df4eb06b039a4f80c6c9145a8af202b18aaac327801f3920b |
| Hetzner (RMTHZ) | /usr/local/sbin/contabo-deadman.sh | 5da967e2acfec1bdaf1ff95f7a24ec2653ddd8f4fae9b8bc6bb24ed52538f2a1 |

Before the install, Hetzner ran deadman `520c8633…`, which still had the retired
alias as its `DEADMAN_URLS` default. Only `~/.contabo-deadman.env` was keeping it on the apex.

contabo-a `/etc/coolify-healthcheck.env` still had the retired alias in
`APP_URLS website=` and in `CONTENT_CHECKS website_ready=`. contabo-a skips public
probes, so it never probed it. It was rewritten to `https://datatalks.club/...`;
the backup is `/etc/coolify-healthcheck.env.pre-dd66c01a`. All three hosts now have 0
occurrences of the alias in the installed scripts and env files.

Live runs after the install: Hetzner and contabo-b report `ALL_OK`, and
`svc-website.incident` uses the new state format (`REASONS=`, `ESCALATED_AT=`).

Installer notes:
- `install-coolify-healthcheck.sh` copies the scripts, then exits 1 at its own
  `logrotate -d` self-check. The cause is the stock Ubuntu group-writable
  `/var/log`; this is an existing issue and is not touched here. The rest of the
  installer only keeps the existing env file and installs a cron file, and both
  were checked by hand: env unchanged, cron byte-identical.
- `install-contabo-deadman.sh` also added a daily `contabo-503-digest.sh` cron
  line that had never been live. Its own dry-run fails right now
  (`VictoriaMetrics query failed over SSH: API: unbound variable`), so the crontab was
  restored to its exact pre-install state. Follow-up: fix the digest, then install it.

## Live drill (throwaway 127.0.0.1 targets only; mail only to dev@dtcdev.click)

Harness: `monitors/drills/dd66c01a/`. `drill-server.py` returns 503 or 200 depending
on a mode file. The wrappers refuse any recipient except dev@ and record Message-IDs
and Relay ids. The DNS case uses `retired-probe-dd66c01a.invalid`. Production users,
production state and personal inboxes were not touched. Drill state lived in its own
directories. The deadman drill left `DEADMAN_HOSTS` empty, so it used the default
nodes; those checks were read-only (`tail` of the healthcheck log), both nodes were
OK, and they sent no mail.

### Hetzner contabo-deadman (msmtp to SES, the non-LLM pager)

fail-recover: target returns 503 from the start; the DNS probe target does not resolve.

| UTC | Mail | Message-ID | SES id |
|---|---|---|---|
| 11:19:41 | FAIL (ext-website_drill), after 142 s non-200 | `<dd66c01a-drill-20261207T111939Z-2152515065@dtcdev.click>` | 010001a2503b1dca-3f55179a-e087-45c4-80e2-3d9b56da31c6-000000 |
| 11:19:43 | MONITOR-MISCONFIG (misconfig-ext-website_dnsdrill), once | `<dd66c01a-drill-20261207T111941Z-2592429251@dtcdev.click>` | 010001a2503b2494-b7f20cf5-bd23-47e1-bbad-687884871c22-000000 |
| 11:28:44 | RECOVERED (svc-website) | `<dd66c01a-drill-20261207T112842Z-853623602@dtcdev.click>` | 010001a250436658-fb653a32-c992-4630-9992-e20681754902-000000 |

The DNS probe failed on every one of the 13 runs. It sent exactly one misconfig mail
and never opened or held the incident, so the real 503 paged on time.

masked: reason A is connection refused, which opens the incident. Reason B is HTTP 503.

| UTC | Mail | Message-ID | SES id |
|---|---|---|---|
| 11:19:41 | FAIL (ext-website_drill), reason connect | `<dd66c01a-drill-20261207T111939Z-28527811@dtcdev.click>` | 010001a2503b1e41-b2bd8fa6-33cf-4ec3-bb1c-b7365cdb4994-000000 |
| 11:21:58 | ESCALATION still failing: "new reason: http-503 … earlier reasons: connect" | `<dd66c01a-drill-20261207T112156Z-750612813@dtcdev.click>` | 010001a2503d339a-37f1d436-06e9-4336-b53d-65c64491f8ca-000000 |
| 11:31:00 | RECOVERED (svc-website) | `<dd66c01a-drill-20261207T113058Z-294157962@dtcdev.click>` | 010001a250457848-bb08a409-ee5f-405e-9eb9-e8636860d293-000000 |

The 503 phase that came after the escalation was HELD: one escalation, no duplicates.

### contabo-b coolify-healthcheck (Relay `alerts` sender)

| UTC | Mail | Relay id | SES id | Relay status |
|---|---|---|---|---|
| 11:17:20 | FAIL (http-website_drill), HTTP 503 | 63185 | 010001a2503904d1-e526631e-ee48-4596-bf04-caab339e5bac-000000 | delivered |
| 11:19:21 | MONITOR-MISCONFIG (misconfig-content-website_dnsdrill), once | 63196 | 010001a2503adc6a-9f56705b-09cc-4253-8511-f233807c9206-000000 | delivered |
| 11:25:25 | RECOVERED (svc-website) | 63216 | 010001a2504066f3-88e98039-34b6-4545-9e6a-6e177194934b-000000 | delivered |
| 11:17:19 | masked: FAIL (http-website_drill), reason connect | 63184 | 010001a250390377-1a0b71d7-f3dd-43f1-9cde-e82968ee63f3-000000 | delivered |
| 11:19:21 | masked: ESCALATION "still failing, new reason: http-503 … earlier reasons: connect" | 63195 | 010001a2503ada1f-68ec50ce-64ba-49c2-ba14-827dcbe8caa1-000000 | delivered |
| 11:26:25 | masked: RECOVERED (svc-website) | 63223 | 010001a2504151af-d18cc599-720b-4839-9440-4986837d12a2-000000 | delivered |

All 12 drill mails went `to=dev@dtcdev.click`, and no other recipient appears.

## fe5a0b4b AC4 (non-200 for 2 minutes pages dev@ through the non-LLM path)
The deadman drill above exercises this rule directly. A target that returned non-200
continuously paged one FAIL after 142 s. The page went through msmtp to SES on
Hetzner, no LLM involved, to dev@dtcdev.click only (SES id `010001a2503b1dca…`).
The live `ext-website_ready` probe now targets `https://datatalks.club/health/ready`
in both the installed default and `~/.contabo-deadman.env`. Unit coverage:
`monitors/tests/test-incident-escalation.sh` D2/D2c.
