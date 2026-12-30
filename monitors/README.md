> Routing policy (t2890u, 2026-11-10): all operational alerts go only to
> `dev@dtcdev.click` (auto-forwards to oncall). This supersedes older personal
> paging descriptions below. Preserve explicitly requested exceptions such as
> the 0.1% complaint-rate alert. Update live env as well as defaults.

# Permanent continuous healthcheck (Postgres + services)

Frequent cron job that keeps watch over Coolify Contabo Postgres and apps
and alerts **dev@dtcdev.click** only on failure — with dedupe so one outage
does not spam. This is the **continuous** monitor (every 5 min), unlike
[`backups/`](../backups/) which dumps daily.

## Schedule (Europe/Berlin)

| What | Value |
|------|-------|
| Cron | `*/5 * * * *` with `TZ=Europe/Berlin` (see `coolify-healthcheck.cron`) |
| Where | **contabo-b** runs both primary PG checks, public content, AISHL jobs, and dump/WAL freshness for `aisl` + `relay`; **contabo-c** checks the freshness of the live `website` dump (`dump-website`, nested layout, since 2026-12-24); **contabo-a** runs local CP/obs, disk and Created-container checks. Set `SKIP_BACKUP_CHECKS=1`, `SKIP_PG_*=1` and `SKIP_PUBLIC_HTTP_CHECKS=1` on a: primary PG/backups live on b, and b owns public-content paging to avoid duplicate mail. |
| Alternative | Coolify Scheduled Task on the node, same `*/5 * * * *` |
| Alert to | `dev@dtcdev.click` (comma-separated) (service FAILs: one FAIL per incident plus at most hourly ESCALATIONs on a new reason or after 30 min; other alerts repeat at most every `ALERT_REPEAT_MIN`, default 60 min; one RECOVERED per service incident after `INCIDENT_GREEN_SEC`, default 300 s of continuous green; see *One incident = one alert*) |

## What gets checked

| Check | How |
|-------|-----|
| **pg-shared** | `pg_isready` + `psql SELECT 1` via `PG_SHARED_CONTAINER` (`docker exec`), or TCP `PGHOST_SHARED:PGPORT_SHARED` when the container var is empty |
| **pg-relay** | same via `PG_RELAY_CONTAINER` / `PGHOST_RELAY:PGPORT_RELAY` (own instance, never shared) |
| **HTTP apps** | `curl` expects 2xx/3xx for each `name=url` pair in `APP_URLS`: Coolify UI, Relay, CMP, AISHL, website |
| **Content markers** | each `name=url::marker` triple in `CONTENT_CHECKS` must return 2xx/3xx **and** the body (lowercased, whitespace-stripped) must contain the marker verbatim — catches proxy-default-page / error-page-with-200 incidents that status-only checks miss |
| **AISHL jobs** | `CHECK_AISL_Q=1` on b checks recent failure count and age of the latest successful task with read-only, bounded SQL; real app failures remain red until repaired |
| **Physical standby / slot** | `STANDBY_CHECKS="name=container[:max_gap_bytes[:max_silence_s]]"` on the standby host (a: `website=pg-website`): in recovery, WAL receiver `streaming`, received-not-replayed WAL under 256 MiB, last message from the primary under 180 s. `SLOT_CHECKS="slot[:max_bytes]"` on the primary host (b: `website_a_target`): slot exists, active, not `lost`/`unreserved`, retained WAL under 1 GiB (cap `max_slot_wal_keep_size=2GB`). Remove the standby entry at a planned promotion ([website DB move runbook](../deployments/website-db-move/RUNBOOK.md)) |
| **Website database target** | `WEBSITE_DB_PRIMARY=pg-website` on the website host (c): every container's saved `DATABASE_URL`/PgBouncer upstream for `website`, and a running pooler's live config, is the live primary; the primary is not in recovery. See [Website database target](#website-database-target-2026-12-24) |
| **Host / containers** | root-disk usage and Created containers older than `CREATED_GRACE_SEC` on both nodes; node-exporter and cAdvisor scrape both hosts into VictoriaMetrics |
| **Backup freshness** | four DB dumps plus both stacks' WAL shipper success markers on b; these checks remain enabled there. WAL staleness is **idle-tolerant** (a3348a3e/t1862u): before paging a timestamp older than `WAL_STALE_SECONDS`, the healthcheck verifies `pg_stat_archiver` (current WAL within one segment of last archived, `failed_count` flat vs the previous verified run) and an empty PGDATA spool — an idle DB does not page, while backlog, rising failures, unshipped spool segments, or an unverifiable state still page (fail-closed) within ~20 min. A state file read empty mid-publish (shipper publishes by truncate+write; atomic since 91e25fd) is re-read once before failing |

> Coolify `standalone-postgresql` uses `POSTGRES_USER=pgadmin` — there is no
> `postgres` role. Always use `PGUSER_*=pgadmin` (script default); `psql -U
> postgres` fails with `FATAL: role "postgres" does not exist` (incident
> 2026-10-22, pg-relay). When `PG_*_CONTAINER` is empty the script
> auto-resolves the container via the stable Coolify label
> (`coolify.resourceName=pg-shared|pg-relay`), so random uuid renames on
> redeploy do not break the check. Explicit names still win when set.

State (last status + last alert time per check) lives in `/var/lib/coolify-healthcheck/`
so alerts dedupe across runs. Exit `0` = all green, `1` = something failed
(cron output also lands in `/var/log/coolify-healthcheck.log`).

`coolify-ops.logrotate` rotates the healthcheck, proxy-network, and Relay PG
watchdog logs daily with `copytruncate`; this preserves the healthcheck tail
reader while logs rotate. The operator installer keeps a copy of any existing
`/etc/logrotate.d/coolify-ops` before installing the rule.

## Secrets (never in git)

Real values live **only** in:

1. Private Drive doc *Contabo Coolify VPS — credentials 2026-10-22*, and
2. `/etc/coolify-healthcheck.env` on the node (root-only `600`), plus operator
   hosts under `~/.secrets/` (`~/tmp/secrets` is a compat symlink).

This repo keeps **placeholders only** (`coolify-healthcheck.env.example`).

## Mail delivery

Healthcheck alerts for services other than Relay, proxy-network alerts, and
the Ops Digest use the Relay sender `alerts` (`DTC Alerts
<alerts@dtcdev.click>`). Relay self-checks (`pg-relay`, Relay HTTP/content and
latency checks) use direct sandbox SES SMTP so they can page during a Relay
outage. Contabo's Relay client config is `/etc/relay-monitors.toml`, root-owned
mode `0600`; create and manage the sender and client through Relay's own
admin/API/CLI. The Hetzner Maintenance client uses
`~/.config/datamailer/config.toml` mode `0600`.

For non-Relay checks, a Relay send failure immediately falls back to the
independent SES SMTP account. If both transports fail, the monitor retains the
FAIL in its private state directory and retries it; if the check recovers first,
the late failure is still sent through SES with `[LATE]` in the subject.

Relay self-checks and the independent F5/B2 fallback paths require the
`alerts` msmtp account with From `DTC Alerts <alerts@dtcdev.click>` through
sandbox SES SMTP `email-smtp.us-east-1.amazonaws.com`: Contabo uses root-only
`/etc/msmtprc` mode `0600`, and Hetzner uses the operator's `~/.msmtprc` mode
`0600`. The Hetzner 503 digest sends directly to `dev@dtcdev.click`. Test mail
delivery with an ops-only recipient and isolated state, then restore the
normal target and state.

## Enable (once targets exist on Contabo)

> Status today (2026-10-22): Postgres/apps may **not yet** be on Contabo —
> the migration cutover is owned by parallel agents. Ship this job now;
> enable it the day the nodes hold real targets. Do **not** invent green
> checks before then.

1. From an operator box (Hetzner RMTHZ):
   `./monitors/install-coolify-healthcheck.sh contabo-b`
   (repeat for `contabo-a` if you want the UI/app angle from the primary too).
2. On the node, fill `/etc/coolify-healthcheck.env` (real container names,
   DB names, public app URLs from the Drive doc); `chmod 600`.
3. Configure the Relay client as above; verify its sender `alerts` and test
   delivery with an ops-only forced failure + recovery. SES SMTP remains the
   independent Relay self-check path and the fallback when Relay delivery fails.
4. Manual first run: `sudo /usr/local/sbin/coolify-healthcheck.sh` → log ends
   `ALL_OK`, state files appear under `/var/lib/coolify-healthcheck/`.
5. Confirm cron installed: `cat /etc/cron.d/coolify-healthcheck`; next hour
   check that `/var/log/coolify-healthcheck.log` shows regular `ALL_OK` lines
   (12 runs/hour at the default cadence).

Tuning: change `*/5` to `*/1`/`*/2` in the cron file for 1–2 min cadence
once Relay delivery + log volume look healthy.

## Files

| File | Purpose |
|------|---------|
| `coolify-healthcheck.sh` | the check (pg_isready + SELECT 1 + curl, deduped email alerts) |
| `coolify-healthcheck.cron` | `*/5 * * * *` Europe/Berlin entry |
| `coolify-healthcheck.env.example` | placeholders for `/etc/coolify-healthcheck.env` |
| `install-coolify-healthcheck.sh` | operator-box installer (backups + cron, migrates old shipped env defaults) |
| `coolify-proxy-networks.sh` | **proxy-attachment pager (2026-10-25)**: FAILs when `coolify-proxy` misses a service network a `traefik.enable=true` container routes; dev@ ONLY, same dedupe/recover |
| `coolify-proxy-networks.cron` | `*/5 * * * *` Europe/Berlin entry (pager; self-heal is the 2-min edge keeper) |
| `coolify-proxy-networks.env.example` | placeholders for `/etc/coolify-proxy-networks.env` (dev@ only) |
| `install-coolify-proxy-networks.sh` | operator-box installer (backups + cron, migrates old shipped env defaults) |
| `gha-runner-monitor.sh` | **self-hosted GHA runner monitor + auto-recovery (2026-11-23)**: checks `contabo-ci` + Hetzner systemd units (auto-restarts stopped/failed units), GitHub API repo-level runner status, queue wait >15m, and disk >85%; deduped alerts + RECOVERED to `dev@dtcdev.click` via Relay/msmtp |
| `install-gha-runner-monitor.sh` | installs `/usr/local/sbin/gha-runner-monitor.sh` and `*/5 * * * *` user cron on Hetzner |
| `gha-runner-cleanup.sh` | disk/memory/resilience guard for runner hosts: enforces `20-resilience.conf` (`Restart=always`, `RestartSec=10`, `MemoryHigh`/`MemoryMax`, `enabled`) and cleans idle `_work`/`_diag` + Docker prune when disk is high; every hourly run also prunes the **rootless** Docker store of `gha-runner` (`~/.local/share/docker`: BuildKit cache, stopped containers, own `ghcr.io/...` release images (by tag or digest-only ref) and unreferenced anonymous volumes older than 2h; all unused images >24h when disk >=70%). The root `docker` CLI never sees that store (contabo-ci filled to 11G free on 2026-12-07, b5b1d794). Symlinked as `gha-runner-prejob-guard.sh`, it is the runner job-started guard (called from `ci-slot-acquire.sh`): prunes the same store when / has < 15 GiB free, never fails the job |
| `install-gha-runner-hardening.sh` | installs `gha-runner-cleanup.sh` (+ `gha-runner-prejob-guard.sh` symlink) + hourly systemd timer and applies runner drop-ins locally (Hetzner) or remotely (`contabo-ci`); also installs the after-job hook below and rolls it out to idle runners |
| `gha-runner-job-cleanup.py` / `gha-runner-job-completed.sh` | **automatic after-job cleanup (7136b5a1)**: `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` hook (contabo-ci's tested `ci-slot.sh` cleanup without the one-job slot gate). Derives the runner dir from the owning `Runner.Worker` `/proc/<pid>/exe`, removes only that runner's `_work` checkouts and `_temp` contents (keeps `_tool`, `_actions`, `_PipelineMapping`, `_temp/_runner_file_commands`), never follows symlinks, never touches other runners, `/opt/hostedtoolcache` or Docker, never fails the job; logs to `<runner>/_diag/gha-job-cleanup.log`. The hourly timer remains the root-run periodic fallback |
| `gha-runner-hook-rollout.py` | adds the hook to each runner `.env`, restarts **idle** listeners once to load it, defers busy runners (re-run hourly by `gha-runner-cleanup.service`), leaves runners with a different hook (contabo-ci `ci-slot-release.sh`) unchanged; `--check` reports `loaded`/`busy`/`stale` |
| `hetzner-disk-check.sh` | **Hetzner host-local disk pager (t1493u)**: every real mount (`/ /boot /data`; tmpfs/overlay/squashfs excluded; sshfs storagebox report-only, never paged) with free% (WARN <15 / CRIT <8), inode free% (WARN <10 / CRIT <5) and fills-within-24h linear trend (6h samples); prod `ALERT_TO`, drills `ALERT_OPS_TO` (dev@) only, 4h dedupe, one RECOVERED |
| `hetzner-disk-check.cron` | user-crontab `*/5 * * * *` entry pointing at the stable `/usr/local/sbin` copy |
| `hetzner-disk-check.env.example` | placeholders for `~/.hetzner-disk-check.env` (defaults are the prod values) |
| `install-hetzner-disk-check.sh` | Hetzner installer (stable path + user cron + live run; run on RMTHZ as your user) |
| `rmthz-disk-gc.sh` | Conservative RMTHZ cleanup planner; defaults to dry-run, with explicit `--apply` and a per-action state log |
| `rmthz-disk-gc*.service` / `rmthz-disk-gc-daily.timer` | User units for root-disk WARN and daily GC triggers |
| `install-rmthz-disk-gc.sh` | Installs the units and script without running cleanup; first runs remain dry-run |

### RMTHZ disk GC and alert ownership

Install with `./monitors/install-rmthz-disk-gc.sh`. It enables a daily user timer;
the existing `hetzner-disk-check.sh` starts the one-shot GC service for a
WARN on `/`, throttled to once per six hours. The GC defaults to dry-run and writes candidate/removal records
(UTC time, action, byte size, reason, path) to
`~/.local/state/rmthz-disk-gc/removals.tsv`; dated inventories go to
`~/tmp/agent-reports/`. Review the inventory and obtain Alexey's approval before
setting `RMTHZ_GC_MODE=apply` in `~/.config/rmthz-disk-gc.env`.

The disk checker retains up to 2,500 samples per mount, over eight days at its
five-minute cron cadence, so a full seven-day root-free-space window remains
available for disk-GC acceptance proof.

Worktree removal requires a clean status, HEAD ancestry to `origin/main`, age
over 48 hours, no Git lock, no process cwd, and readable Hub session/open-intake
snapshots proving no live session or open intake references it. Any uncertainty
skips removal. Unregistered `*-wt-*` directories are report-only even when
Hub's complete session/intake snapshot is unavailable; a main checkout whose
path happens to match `*-wt-*` is report-only too. The temp,
cache, RDS export and Docker rules are restricted to the paths and operations
in the script: Docker volumes/containers are untouched and Coolify-labelled
images are retained. Engine histories, databases, backups, placement-recovery,
production data and other non-regenerable paths are not cleanup candidates.
When Hub snapshots are unavailable, clean/merged/idle worktrees that pass the
local Git and process checks are recorded as `HUB_HOLD`; this explicitly
records missing Hub proof and never enables removal. Process cwd and Git lock
state are snapshotted once per run to bound the worktree scan. Destructive
operations write `REMOVE_PENDING` before invocation and `REMOVED` or
`REMOVE_FAILED` afterward so an interrupted run remains auditable.

The root filesystem has one alert owner: `hetzner-disk-check` (`disk-root`).
Any external `A2_disk_pressure` / `A2_disk_warn` rule that pages on the same
RMTHZ `/` free-space condition should be disabled or routed into this check's
single alert stream; those A2 rules are not defined in this repository.

The RDS export retention target is the newest three regular files in each
`/tmp/rds-export/<app>/` directory. The GC reports older exports as
`NEEDS_OK`; AC3 protects existing RDS dumps from automatic deletion. Apply a
producer-side cap after explicit approval, so the daily GC is a backstop rather
than the only cap. The cleanup job never enters other `/tmp` trees. Database
files under `/tmp` and `~/tmp` are listed individually in the protected
inventory; engine state roots are reported as protected aggregates.

Codex and Claude histories and JSONL conversation records are intentionally
outside automatic cleanup. For ordinary rotating text logs only, use a
logrotate policy with `size 100M`, `rotate 7`, `compress`, and `missingok`; do
not apply that rule to session databases, SQLite files, JSONL histories, or
engine state directories. Proposed JSONL cap for review is 200 MiB per file or
90 days, whichever comes first; it is not active until Alexey approves the
specific inventory and retention behavior. Those files need a separate
size/age inventory and Alexey's approval before any retention policy removes
them.
| `install-node-exporter.sh` | Hetzner node_exporter (apt, pinned to `127.0.0.1:9100` only, never public) |

## Proxy attachment pager (2026-10-25 relay-dev/cmp-dev incident)

`coolify-proxy` loses ephemeral `docker network connect` attachments on every
recreate (the proxy compose declares only `coolify`; Coolify service networks
like relay-dev `t9uu…` / cmp-dev `qjnp…` are attached out-of-band). The edge
keeper (`edge/ensure-coolify-proxy-networks.sh --apply`, `*/2` cron) heals and
declares them; this pager verifies independently and mails **dev@dtcdev.click
ONLY** (same 60-min repeat / RECOVERED rules as the main check) when the proxy
is still detached. It changes nothing and needs only docker + python3.

State lives in `/var/lib/coolify-proxy-networks/`, outside the main check's
pruned namespace. Old envs pointing at `/var/lib/coolify-healthcheck` are
safely redirected into its `proxy-networks/` subdirectory until reinstalled.
The installer migrates the old default state path and sender with backups,
preserves recipients, and keeps `/etc/cron.d/coolify-proxy-networks` separate
from the keeper's `/etc/cron.d/coolify-proxy-network-keep`.

Mail uses Relay sender `alerts`, configured as `DTC Alerts
<alerts@dtcdev.click>`. Failed sends retain state for retry, including
recovery. As in the main check,
FAIL is immediate and RECOVERED is mailed for outages lasting at least 600 s
(`RECOVER_NOTIFY_MIN_SEC`); shorter recoveries update state silently.
Recipients are restricted to `dev@dtcdev.click`. An isolated drill can supply
`COOLIFY_PROXY_NETWORKS_ENV_FILE` with its own state/lock, a nonexistent
`PROXY_CONTAINER`, and `ALERT_SUBJECT_PREFIX='[DRILL coolify-proxy-networks]'`;
then set the drill container back to `coolify-proxy` to verify recovery.
This checks Relay without detaching an app or changing production state.

Install: `./monitors/install-coolify-proxy-networks.sh [contabo-a] [contabo-b]`
Test: `bash monitors/tests/test-coolify-proxy-networks.sh`


## Host roles (do not regress)

| Host | Role | Required env skips |
|------|------|--------------------|
| **contabo-b** `.141` | data node: Postgres, nightly `.dump.gz`, WAL shipper; sole on-node public HTTP/content pager | public checks **ON** (`SKIP_PUBLIC_HTTP_CHECKS=0`); backup checks **ON** (`SKIP_BACKUP_CHECKS` unset/0) for `EXPECT_DBS="aisl relay"`; `WAL_STACKS="pg-shared pg-relay"`. `website` must NOT be in `EXPECT_DBS` here: the copy left in `pg-shared` is not the live DB and is no longer dumped (2026-12-24) |
| **contabo-c** `161.97.85.10` (WG `10.100.0.4`) | website app + singleton worker, `pg-website` primary (slot `website_b_standby`), qna-relay. Healthcheck installed 2026-12-18 (intake 96fdca46) | `SKIP_PG_SHARED=1`, `SKIP_PG_RELAY=1`, `SKIP_PUBLIC_HTTP_CHECKS=1`, backup check **ON** for the live website dump only: `SKIP_BACKUP_CHECKS=0`, `WEBSITE_BACKUP_S3=1`, `EXPECT_DBS="website"`, and WAL freshness of the live primary: `WAL_STACKS="pg-website"`, `PG_WEBSITE_CONTAINER=pg-website`, `PGUSER_WEBSITE=pgadmin` (marker `/var/lib/coolify-wal-shipper/last-success-pg-website`, written by `backups/dtc-website-backup.sh` after each verified upload; since 2026-12-24). `dump-website` reads S3 every 5 minutes and pages dev@dtcdev.click from alerts@dtcdev.click when the newest dump is older than 26 h, no dump exists, or two consecutive reads return unknown. The incident gate sends one FAIL and one RECOVERED after 5 minutes of confirmed green. The installed `website-backup-s3` probe lists daily dumps and weekly base bundles from the live `coolify/postgres/pg-website/` prefix using the node’s existing backup AWS credentials. Hetzner uses the same probe for the weekly digest. `wal-pg-website` pages when the marker is older than 20 min and the archiver is not verifiably idle. `LATENCY_PROBES=` (empty). `CHECK_WEBSITE_WORKER=1` + `CONTENT_CHECKS` `website-worker=http://10.100.0.4:18981/::ok`; `SLOT_CHECK_CONTAINER=pg-website SLOT_CHECKS=website_b_standby`; `WEBSITE_DB_PRIMARY=pg-website` (database target guard, below). Mail: `/etc/relay-monitors.toml` + `/opt/relay-cli-tools` datamailer and `/etc/msmtprc` (alerts SES) copied from contabo-b. |
| ~~contabo-a~~ `.163` — **retired 2026-12-16, now contabo-ci** (CI runners, no Coolify, no healthcheck cron). Not a dead-man host; its 34 `ci-runner@` slots are watched by `gha-runner-monitor.sh`. Historical role: | Coolify CP + obs (VictoriaMetrics/Logs) + website worker host | **`SKIP_PUBLIC_HTTP_CHECKS=1`** prevents duplicate public pages. **`SKIP_BACKUP_CHECKS=1`** mandatory — dumps/WAL markers are not local (t1146u checks + t1209u false-FAIL storm). Prefer `SKIP_PG_SHARED=1` / `SKIP_PG_RELAY=1` when PG is docker-only on `.141`. **`CHECK_WEBSITE_WORKER=1`** mandatory — the singleton `website-production-worker` lives here; contabo-b leaves it `0` (SKIPs, never pages). |

`install-coolify-healthcheck.sh` never overwrites an existing `/etc/coolify-healthcheck.env`. After install on **contabo-a**, confirm `SKIP_BACKUP_CHECKS=1` is set before enabling mail alerts.

## Website production worker watch (2026-12-14, intake a58be1a5)

Out-of-process Docker watch for the singleton `website-production-worker`
(Coolify `resourceName=website-production-worker`, stable container
`worker-k7iwuoavkuajhiyhrvpgovr2`) on contabo-a. On 2026-12-14 the worker ran
unhealthy 12:36–13:17 CET with a stale `jobs_worker` heartbeat: Docker health
(interval 30 s, retries 3 → 90 s to unhealthy) went unhealthy, `unless-stopped`
never restarts an unhealthy container, and the in-app logical schedule check
cannot observe a fully stuck worker. Recovery was a supported Coolify redeploy
at 13:17:53 CET (container recreated 12:17:51Z, started 12:17:53Z).

`check_website_worker` (in `coolify-healthcheck.sh`, every 5 min on contabo-a)
is read-only (`docker ps -a` + `docker inspect`, never start/restart/rm/exec)
and pages `dev@dtcdev.click` once per incident via the existing
`incident-gate.sh` grouping (`website` service, one FAIL + one RECOVERED after
5 min green, hourly ESCALATION on new reason/age). It detects absent (no
container with the label), stopped/exited/created/dead/paused/restarting,
unhealthy, missing healthcheck (fail-closed), and stuck `starting` beyond
`WEBSITE_WORKER_START_GRACE_SEC` (default 180 s; fresh recreates stay green).
At least one running healthy worker is OK (deploy overlap). Recovery stays a
supported Coolify redeploy / fenced rollout — never a blind `docker start`.

Enable only on contabo-a (`CHECK_WEBSITE_WORKER=1` in
`/etc/coolify-healthcheck.env`); contabo-b SKIPs. Verify with
`bash monitors/tests/test-website-worker-check.sh` (mocked Docker health
transitions, dedupe, recovery, no secrets, no restart attempts).

## Dapier (`CHECK_DAPIER=1`)

Dapier delivers the mail for `dev@dtcdev.click`. While it is stopped, every alert to that
address waits in its SQS queue, for up to 4 days. So its checks have two ways out.

On the Dapier host, `coolify-healthcheck.sh` reads the Compose project `dapier`:

| Check | Fails when | Mail |
|---|---|---|
| `dapier-services` | a service in `DAPIER_SERVICES` is absent, stopped or unhealthy | incident `dapier` |
| `dapier-alarms` | `alarms --once` in `dapier-alarms` reports an old or long queue, a silent job runner, missed schedules or no mail for 12 hours, or cannot run | incident `dapier` |
| `dapier-events` | the same command reports dead letters, worker errors, failed jobs, refused mail or Telegram | incident `dapier-events`, one mail, no repeats. Dapier mails each new event itself |
| `dapier-certificates` | a service's certificate for AWS ends within 30 days. A daily job on Hetzner (`dapier-renew-certificates.sh`, from the Dapier repository) renews them 45 days ahead | incident `dapier-certificates`, one mail, no repeats |
| `http-dapier`, `content-dapier_health` | the public `/health` fails | incident `dapier` |

The first four page if the failure is still there in the next run. A deploy recreates containers.
Nothing is restarted. The run ends with the log line `DAPIER_STATUS OK` or the names of failing checks.

The dead-man on Hetzner has the on-call inbox on its own disk. With `DEADMAN_DIRECT_CMD` set
it gives these texts to `oncall-send`, in addition to the mail:

- alerts of the incidents `dapier` and `contabo` (a host is unreachable),
- every other alert while the public Dapier check fails,
- a failing `DAPIER_STATUS` on `DEADMAN_DAPIER_HOST`. The host has mailed that already, so there is no second mail.

Not covered: alerts of Alertmanager and of other hosts wait until Dapier is back. If Hetzner is
down too, nothing reaches the on-call session.

`dataops-v1-*` CloudWatch alarms use Dapier's SNS topic `dapier-AlarmTopic-*` and its function
`dapier-AlarmNotifyFunction-*`. Both must stay until DataOps has another topic.

Test: `bash monitors/tests/test-dapier-checks.sh`.

## Website database target (2026-12-24)

On 2026-12-15 18:58 UTC the production PgBouncer on contabo-a was recreated by a host-side
`docker compose up` in its Coolify service directory. Compose read the on-disk `.env` Coolify had
written at the 8 Dec deploy (`PGB_UPSTREAM_HOST=10.100.0.2`, the old primary on contabo-b). The
Coolify database already held `pg-website` since the cutover on 14 Dec, but Coolify only rewrites
that file on its own deploy. Production wrote to the retired database for 7 minutes (329 commits),
and the worker's deadline sweep there scored a homework early and mailed 142 learners.

`check_website_db_target` (in `coolify-healthcheck.sh`, every 5 min on contabo-c, check name
`website-db-target`, incident service `website`) pages `dev@dtcdev.click` when, on that host:

- any container, running or stopped, has a `DATABASE_URL` / `READ_DATABASE_URL` for the `website`
  database whose host is neither the primary (`pg-website:5432`) nor the pooler
  (`website-pgbouncer-prod:6432`);
- a pooler for `website` has `PGB_UPSTREAM_HOST`/`PGB_READ_HOST` other than the primary in its
  container env (what a `docker restart` re-renders), or a running pooler's live `SHOW DATABASES`
  names another host (what a hand edit or `RELOAD` left);
- `pg-website` is in recovery or does not answer;
- no running container has a `DATABASE_URL` for `website` at all.

It reads `docker inspect` (credentials are dropped inside the awk filter; only `host:port/db`
is logged) and runs two read-only queries by `docker exec` (the pooler console and
`pg_is_in_recovery()`). It never starts, stops or restarts anything.

Enable only on contabo-c: `WEBSITE_DB_PRIMARY=pg-website` in `/etc/coolify-healthcheck.env`
(optional knobs in `coolify-healthcheck.env.example`). After a planned primary move, change that
value in the same step that repoints production. Verify with
`bash monitors/tests/test-website-db-target.sh`.

When it pages: stop the named container from serving first, then correct every saved copy of the
target before recreating it. The copies are the Coolify env (production and preview rows), the
on-disk `/data/coolify/{applications,services}/<uuid>/.env` on the node, and on contabo-c
`/etc/dtc-vds/{compose.yaml,pool.env,web.env,worker.env}`. Never run `docker compose up` in a
Coolify service directory without first comparing its `.env` with the Coolify env.

The retired `website` database in `pg-shared` on contabo-b refuses writes since 2026-12-24
(`ALTER DATABASE website SET default_transaction_read_only = on`), so a wrong target now fails
loudly instead of accepting production data. Reads and `pg_dump` still work. Undo:
`ALTER DATABASE website RESET default_transaction_read_only`.

## Alert noise controls (t1273u/t1274u)

Real FAILs still email `ALERT_TO=dev@dtcdev.click`
immediately. `RECOVER_NOTIFY_MIN_SEC=600` suppresses only RECOVERED mail
for outages shorter than ten minutes; the check returns to OK normally.
An outage lasting at least 600 seconds sends RECOVERED on the next green
run. Repeated FAILs retain the original outage start time.

Set `SKIP_PUBLIC_HTTP_CHECKS=1` on contabo-a and leave it `0` on contabo-b.
This covers both `APP_URLS` and `CONTENT_CHECKS`; loopback and WireGuard
probes continue on contabo-a. Database, disk and backup checks have their
own independent controls.

The off-Contabo deadman uses `ALERT_OPS_TO=dev@dtcdev.click` for both
FAIL and RECOVERED of `drill-forced` (`DEADMAN_FORCE_FAIL=1`). Real node
and external failures continue to use `ALERT_TO`. Keep `ALERT_OPS_TO` in
Hetzner's `/home/alexey/.contabo-deadman.env`; never put the force flag in
cron or the env file.

**Non-goal:** do not mute AISHL `http-aishl` or `content-aishl_home` FAILs,
or delay them with a FAIL streak. Deployment 503s belong to the
[aisl-zero-downtime intake](https://hub.dtcdev.click/#/intake/d9c11a67-c416-4c5c-84cc-92f0c3e2b543).

Offline verification (stubbed mail and network):
`bash monitors/tests/test-contabo-deadman.sh` (D7 verifies drill recipients)
and `bash monitors/tests/test-alert-noise.sh` (public dedupe, immediate
AISHL FAILs, recovery window).

Latency alert state is checked with
`python3 monitors/tests/test-latency-alert-state.py`. It exercises both monitors
at the 600-second sustain boundary, the one-hour repeat boundary, and the
2.5-second recovery boundary, including failed FAIL/RECOVERED deliveries.
Only accepted mail advances delivery state; failed sends retry on the next run.
A latency alert held by hysteresis keeps the monitor failing until recovery.
HTTP errors from VictoriaMetrics are logged as failed ingestion, and temporary
metric files are cleaned up even when pushing is disabled.


## relay-pg-dns-watchdog (t1207u / t1218u)

Catches Coolify PG IP/DNS churn and stuck long-lived worker pools that leave
Relay workers with a stale resolve or broken DB session while PG itself is
healthy (t1205u → SQS age/DLQ). Runs **every 1 minute** on contabo-b;
auto-restarts dependents (cooldown-gated); alerts `dev@dtcdev.click`.

### Three-layer verification (stronger than fresh TCP-only, t1218u)

Because a `docker exec` sibling TCP probe (`probe_from_container`) spawns a
new process that queries Docker DNS (`127.0.0.11`) afresh, `ALL_OK` on TCP
alone could previously coexist with a stuck long-lived PID 1 worker holding a
stale socket/pool or a crashed `db_worker` thread under `StatReloader`. The
watchdog now verifies all three layers before logging `ALL_OK`:

1. **Fresh DNS + TCP probe (`probe_from_container`)**: resolves `DATABASE_URL` /
   `POSTGRES_HOST` inside each dependent and opens a TCP connection to `:5432`.
2. **In-container running-worker progress probe (`probe_worker_progress`)**:
   - **Active socket peer match**: inspects `/proc/1/net/tcp{,6}` inside the
     container and verifies every `ESTABLISHED` / `SYN_SENT` `:5432` socket
     points to the live Postgres container's current IPv4/IPv6 addresses.
   - **Post-PG-recreate worker freshness**: ensures background workers
     (non-`web-*`) do not pre-date a Postgres container recreation
     (`dep.StartedAt < pg.StartedAt`).
   - **SES ingress batch progress**: checks `ses-ingress` current-lifecycle
     logs and fails if the latest `received=R deleted=D failed=F` batch had
     `deleted=0 failed>0`.
   - **DB exception classification** (hub intake 4140f58a): checks background
     workers (`db_worker`, `scheduler`, callbacks, imports) for DB exceptions
     after their latest `Starting ...` banner (catches `StatReloader` keeping
     PID 1 alive after the worker loop dies), ordered against the last
     successful unit of work (`state=SUCCESSFUL`, or an ingress batch with
     `deleted>=1`):
     - connection-class (`InterfaceError`, connection refused/closed, could
       not translate host name, server closed the connection, ...) **after**
       the last success -> restart;
     - handled per-task errors (`DeadlockDetected` / `SerializationFailure`)
       or an unrecognised `OperationalError` after the last success -> no
       immediate restart; deferred to `progress-task-queues` when that SQL
       check covers the worker's queue and database (and its query runs),
       else restart once `HANDLED_DB_ERROR_GRACE_SEC` (default `300`s) pass
       since the first such error without progress;
     - any DB error followed by a later success -> no restart.
     Each non-restart case logs `WARN check=dep-...` and sends one
     low-priority mail (`WARN handled DB error`, `X-Priority: 5`,
     `Importance: low`) per distinct error. Routing (t1672u / t1673u):
     only a benign notice (connection-class / DNS error that later
     recovered, `db_error_recovered=conn:...`) goes ops-only to
     `ALERT_OPS_TO` (default `dev@dtcdev.click`); deadlock, serialization
     failure and unrecognised `OperationalError` notices (or any notice that
     folds one in) keep going to `ALERT_TO`, like every FAIL / AUTOHEALED /
     RECOVERED. App retry lines
     (`... hit a transient DB error ...; retrying ...`) are ignored.
3. **SQL task & heartbeat freshness (`check_pg_worker_progress`)**:
   - **`progress-scheduler-heartbeat`**: queries `relay_scheduler_heartbeat.ticked_at`
     (expected every 15s; fails and auto-restarts `scheduler-*` if age >
     `SCHEDULER_MAX_AGE_SEC`, default `180`s).
   - **`progress-task-queues`**: queries `django_tasks_database_dbtaskresult`
     for due `READY` tasks (`run_after <= NOW()`) and fails/auto-restarts the
     matching queue worker (`provider-events-worker-*` or `worker-*`) if
     `oldest_ready` exceeds `TASK_QUEUE_MAX_READY_AGE_SEC` (default `180`s).
     The restarted worker is the one whose `DATABASE_URL` uses the checked
     database (relay and relay_dev share one Postgres).

AUTOHEALED / FAIL mails carry `Pre-restart reason:` and `Post-restart result:`
as separate lines, so a heal shows why the restart happened.

### Multi-label coverage (t1143u)

`PG_LABELS` accepts several Coolify `resourceName` labels (e.g.
`PG_LABELS="pg-relay pg-shared"`). Each label resolves its own container and
dependent set. Because pg-shared has no `relay` database, the psql database
is resolved per label via `PG_DB_<label>` (`PG_DB_pg_shared=postgres`),
falling back to global `PG_DB`. Relay-only progress tables
(`relay_scheduler_heartbeat`, `django_tasks_database_dbtaskresult`) are
probed only where present (`to_regclass` guard), so the pg-shared branch
gets TCP + socket-peer + worker-freshness protection without false SQL
pages.

### Residual risk, owner & mitigation (no PG IP pin)

- **Policy**: Static `ipv4_address` pinning on the `coolify` Docker bridge is
  **rejected** (t1210u cancelled / t1211u synthesis): Coolify overwrites
  standalone PG compose on config changes, and unreserved bridge IPAM risks
  hard Postgres startup failure (`Address already in use`) if another container
  claims the IP during PG recreate.
- **Residual risks & mitigations**:
  1. *Idle workers with no active traffic or open socket* (e.g. `ses-ingress`
     between webhook bursts when no socket is open yet): mitigated by
     `RESTART_WORKERS_OLDER_THAN_PG=1` (proactively restarts background workers
     whenever `pg.StartedAt` is newer than `worker.StartedAt`) plus AWS
     CloudWatch alarms (`relay-production-ses-webhooks-oldest-message` and DLQ).
     **Owner**: DataOps / Relay ops (`machine-management`).
  2. *Coolify changes the PG container UUID hostname on full resource recreate*:
     restarts cannot rewrite `DATABASE_URL`; watchdog detects `STALE-NAME`,
     skips pointless restarts, and pages `alexey@` + `dev@` with the exact
     redeploy instruction. **Owner**: Relay / Coolify operator.
  3. *In-app Django DB connection management (`conn_max_age=600` without
     `close_old_connections()` in management command loops, and `db_worker`
     running without `--noreload`)*: ops watchdog auto-heals via container
     restart within ~1–2 min; app-level `close_old_connections()` / `--noreload`
     is tracked for the Relay repository as defense-in-depth. **Owner**: Relay
     app maintainer.

| File | Purpose |
|------|---------|
| `relay-pg-dns-watchdog.sh` | TCP + running-worker progress + SQL freshness probe; autoheal |
| `relay-pg-dns-watchdog.cron` | `* * * * *` Europe/Berlin |
| `relay-pg-dns-watchdog.env.example` | `/etc/relay-pg-dns-watchdog.env` |
| `install-relay-pg-dns-watchdog.sh` | scp + cron installer |
| `tests/test-relay-pg-dns-watchdog.sh` | regression test suite (TCP + stale pool + SQL progress) |
| `contabo-deadman.sh` | off-Contabo dead-man (Hetzner user cron): node reachability + check freshness + sustained public HTTP 200 probes |
| `contabo-deadman.cron` | every-minute dead-man plus 08:05 daily 503 digest (Hetzner, never Contabo) |
| `contabo-deadman.env.example` | `~/.contabo-deadman.env` (optional overrides) |
| `install-contabo-deadman.sh` | Hetzner-side installer (ssh/msmtp/cron checks, no secrets) |
| `tests/test-contabo-deadman.sh` | dead-man suite (unreachable/stale/marker/drill/recovery) |
| `contabo-503-digest.sh` / `.py` | daily direct-mail digest of short Traefik 5xx windows plus a monitoring-gap alert |
| `tests/test-short-503-digest.sh` / `test_short_503_digest.py` | isolated metrics/mail stubs and parser tests |

SOP: `../contingency/relay-pg-dns-after-coolify-pg-redeploy.md`

Install: `./monitors/install-relay-pg-dns-watchdog.sh contabo-b`

## Independent off-Contabo dead-man

Hetzner user cron runs the stable `/usr/local/sbin/contabo-deadman.sh` copy
every minute. It checks the Coolify prod nodes over SSH (`DEADMAN_HOSTS`,
default `contabo-b contabo-c`; each must write `/var/log/coolify-healthcheck.log`)
plus public content from outside Contabo. contabo-a was dropped on 2026-12-18
(intake 96fdca46): it became contabo-ci and its stale log kept the `contabo`
incident open with hourly false `[OUTAGE]` escalations. Public endpoints must return HTTP 200 and any configured marker must
match. A continuous failure is kept pending for 120 seconds before this
non-LLM path sends a direct mail to `dev@dtcdev.click`; node reachability and
check freshness failures still page immediately. SSH has an overall deadline,
including the remote command.
Freshness is the timestamp of the latest completed `ALL_OK` or `CHECKS_FAILED`
run, not the log's modification time: repeated lock-skip or partial output
must not hide a stuck monitor. A completed failing run is fresh; its actual
findings remain the on-node pager's responsibility. Unaccepted mail delivery
retains the previous state and retries on the next run, including recovery.

The daily 08:05 Europe/Berlin `contabo-503-digest.sh` queries the two Traefik
scrape targets (`TRAEFIK_HOSTS`, default `contabo-b contabo-ci-2` after
`contabo-a`'s 2026-12-16 retirement into `contabo-ci`) and the previous 24
hours of 502/503/504 counters over SSH to VictoriaMetrics (`VM_SSH_HOST`,
default `contabo-obs`). It sends one direct SES mail through `msmtp` to
`dev@dtcdev.click`, listing windows shorter than 120 seconds. Missing or down
Traefik scrape targets, a failed query, or malformed metrics raise a separate
direct-mail monitoring-gap alert; recovery is mailed only after the full
metrics path succeeds.

Install updates with `./monitors/install-contabo-deadman.sh` as the operator
user on Hetzner. SMTP configuration stays private. `DEADMAN_FORCE_FAIL=1`
proves the mail path with ops-only recipients; run normally afterward to
restore the drill state. To exercise freshness itself without stopping any
service or cron, use a temporary remote log containing an old terminal run,
an isolated local state/lock and env file, and **ops-only `ALERT_TO`**. Run
once, replace the fixture with a fresh terminal run, run again for recovery,
then remove the fixture and rerun the normal installed check. Never change
the production healthcheck log or leave a drill override in cron/env.

The weekly PG raise monitor uses an eight-day `max_over_time` query so recent
sparse push samples remain visible outside the instant lookback. It runs on
**Hetzner** (`/etc/cron.d/dr-raise-stale-check`, daily 09:00 Berlin, user
`alexey`, state `/var/lib/dr-raise-stale-check`) against the Hetzner loopback
VM (400d) that receives the weekly push. Install with
`sudo ./monitors/install-dr-raise-stale-check.sh` from a fresh origin/main
worktree; verify with `DRY_RUN=1 /usr/local/sbin/dr-raise-stale-check.sh`
(no mail, no state change). Its query can only see retained samples: until
68147e6c it ran on contabo-a, whose ~2d hot VM dropped every weekly sample,
and paged "missing" while DR was healthy. The legacy contabo-a copy stays
installed (no Contabo-side change); the hourly
`contingency/mirror-dr-raise-metrics.sh` keeps its VM — and the obs vmui —
fed with the real values, so it reads OK too.

## Test/drill mail hygiene (intake 9806fc14)

On 2026-10-27 two test/drill paths mailed real recipients (alexey@):

1. **contabo-deadman test suite at the c0e34bb (8138f287) state** — the suite
   configured the **real** `ALERT_TO` and stubbed only ssh/curl, so its
   FAIL-path tests (D17 `http://[::1]/good`, D4 `https://example.test/good`)
   sent two real `FAIL (ext-svc)` mails (~14:47 Berlin). Closed the same day
   by `6049ee8` (AC0b): stub sendmail/msmtp, non-routable
   `stub-*@invalid.test` recipients, fail-closed capture dir, and the D20
   sentinel-MTA regression. `D21` now sweeps every captured mail and fails if
   any real `datatalks.club` recipient appears anywhere in the suite.
2. **Hub DB backup staleness check** (`/usr/local/sbin/hub-db-backup-staleness.sh`,
   source: agent-hub `scripts/hub-db-backup-staleness.sh`) — a manual
   "real-alert" verification ran it against empty `/tmp/stale-empty-*` dirs
   with the real env and no `--dry-run`, mailing `[STALE]` to alexey@
   (12:14 Berlin). Fixed in agent-hub (same intake): a test-path guard
   routes EVERY send to `ALERT_OPS_TO` (dev@ only) whenever
   `BACKUP_DIR`/`STORAGEBOX_DIR`/`STATE_DIR` is under `/tmp` or `/var/tmp`;
   `HUB_DB_STALE_DRILL=1` proves the mail path with one ops-only FAIL and an
   ops-only drill-cleared RECOVERED (with `LAST_ALERT=0`, so a real stale
   episode in between is never deduped away);
   `agent-hub/scripts/test-hub-db-backup-staleness.sh` keeps that suite
   offline (stub MTAs, non-routable recipients, fail-closed capture).

Rules of record for every monitor test or drill in this repo:

- Tests never configure a real recipient: stub MTAs first on PATH plus
  non-routable `*.invalid.test` recipients; capture stubs refuse to run
  without a writable capture dir (AC0b pattern).
- Drills page `ALERT_OPS_TO` (`dev@dtcdev.click`) only — deadman:
  `DEADMAN_FORCE_FAIL=1` on the command line, never in cron or the env file;
  Hub DB staleness: `HUB_DB_STALE_DRILL=1`.
- Real FAILs keep paging `ALERT_TO` unchanged; nothing above mutes a prod
  alert.

### DR stale-check alert transport

`dr-raise-stale-check.sh` sends through a Relay client (on Hetzner: the
Hetzner Maintenance client, `~/.config/datamailer/config.toml`), using sender `alerts` (`DTC Alerts <alerts@dtcdev.click>`). This check
does not monitor Relay itself, so it has no direct SMTP bypass. A failed
Relay request exits non-zero, logs an explicit error, and leaves dedupe
state unchanged so the next run retries.

Relay sits behind a CloudFront WAF whose managed body rules answer bare HTTP 403 to
request bodies containing `http(s)://` with an IP-literal host (reproduced
2026-10-27 with the exact cron bodies of 2026-10-25/26 — benign bodies are
accepted, `http://127.0.0.1:8428` and `http://93.184.216.34` are blocked).
Every real alert contains the local vmui URL. Before every Relay request,
the script defangs IP-literal URL schemes (`http://127.0.0.1:8428` becomes
`127.0.0.1:8428`); hostnames are untouched. This preserves the body fix from
the 27 October incident while satisfying the Relay routing requirement.
Keep `/etc/relay-monitors.toml`
provisioned through Relay's admin/client API with `url` and `api_key`,
root-owned mode 0600. Never put the key in shell arguments, source control
or cron entries. `RELAY_MONITOR_CONFIG` and `DATAMAILER_BIN` can override
the paths for testing. Existing `ALERT_TO` recipients are preserved;
comma/space-separated recipients receive separate Relay messages.

`dr-raise-stale-check.sh --test-alert` sends a real source-specific proof only to
`dev@dtcdev.click` through the same sanitized Relay path, including a local
vmui URL in the proof body, without querying VictoriaMetrics or changing
monitor state.
Relay self-monitoring checks retain their independent direct SES SMTP transport.

## Hetzner host-local disk + node_exporter (t1493u)

Hetzner (RMTHZ) pages for its own disks from user cron (`*/5`, stable
`/usr/local/sbin/hetzner-disk-check.sh`, state under
`~/.local/state/hetzner-disk-check/`). Thresholds: free WARN <15% (recover >=17%)
/ CRIT <8% (recover >=10%), inode free WARN <10% (recover >=12%) / CRIT <5%
(recover >=7%), plus CRIT when the 6h linear trend fills the disk within 24h.
WARN and RECOVERED route to `dev@dtcdev.click` + daily digest only (never
`alexey@`); CRIT pages `dev@dtcdev.click` after 2
consecutive breached runs (`DISK_BREACH_RUNS=2`). Repeat at most every 4h, one
RECOVERED (flap-guarded). Prove the mail path with
`DISK_DRILL=1 /usr/local/sbin/hetzner-disk-check.sh` (dev@ only), then run
normally to clear. `install-node-exporter.sh` pins node_exporter to
`127.0.0.1:9100` for the follow-up vmalert intake; verify with
`curl -s 127.0.0.1:9100/metrics | grep node_filesystem_avail_bytes` and confirm
no non-loopback `:9100` listener (`ss -tln | grep :9100`).

## Alert audit: PAGE / DIGEST / DELETE & hysteresis (intake 3bf25bda / t1885u)

Every alert rule across `monitors/` and `observability/` is classified as:

- **PAGE** (`dev@dtcdev.click`): real user-facing outage or
  data-loss risk requiring immediate human action. Requires sustained breach
  (e.g. `DISK_BREACH_RUNS=2` on Hetzner, `DISK_FAIL_CONSECUTIVE=2` on Contabo,
  `DEADMAN_HTTP_RETRIES=2` on Contabo dead-man, `for: 10m`/`30m` in Prometheus)
  and hysteresis (`DISK_CRIT_RECOVER_PCT=10`, `DISK_RECOVER_PERCENT=90`).
- **DIGEST** (`dev@dtcdev.click` + `monitors/ops-daily-digest.sh`, never
  `alexey@`): informational `WARN` notices (Hetzner `<15%` disk free, Contabo
  `>=85%` disk used, `relay-pg-dns-watchdog` handled DB errors), `AUTOHEALED`
  notices, `RECOVERED` transitions, and dev/staging endpoints (`*_dev`).
  `monitors/ops-daily-digest.sh` (`monitors/ops-daily-digest.cron`, 08:00
  Europe/Berlin) sends at most one daily summary to `dev@dtcdev.click` (silent on
  quiet days).
- **DELETE / Auto-scoped**: backup freshness checks (`dump-*`, `wal-*`) in
  `coolify-healthcheck.sh` auto-skip when `SKIP_BACKUP_CHECKS` is unset and
  neither `$DUMP_DIR` nor `$WAL_STATE_DIR` exists on the host (fixing Contabo-a
  app-node false pages, intake `f4361152`).


## One incident = one alert (t2813u/t2814u)

`incident-gate.sh` is sourced by `coolify-healthcheck.sh` and `contabo-deadman.sh`.

- **Grouping.** Checks fold into a service (`http-relay`, `content-relay_health`, `ext-relay_health` -> `relay`; both Contabo nodes -> `contabo`). The first FAIL of any check opens the incident and pages at once (fail-loud). Sibling FAILs are logged as `HOLD` (with their reason signature), not mailed. For gated prod checks the gate alone rate-limits; the per-check `ALERT_REPEAT_MIN` timer no longer pre-empts it.
- **Hysteresis.** RECOVERED is mailed once, only after every check of the service has been green for `INCIDENT_GREEN_SEC` (300). A re-FAIL inside that window is the same incident. A new FAIL within `INCIDENT_FLAP_WINDOW_SEC` (900) after RECOVERED is held until it lasts `INCIDENT_FLAP_CONFIRM_SEC` (300), then pages once.
- **Escalation, never a silent hold (dd66c01a).** Every FAIL carries a reason signature (`dns`, `connect`, `timeout`, `tls`, `conn-reset`, `http-503`, `marker`, ...). While an incident is open, one `ESCALATION still failing` mail goes out when a signature not yet seen in this incident appears ("still failing, new reason: http-503 ... earlier reasons: connect"), or once the incident is `INCIDENT_ESCALATE_AFTER_SEC` (1800) old; escalations are rate-limited to one per `INCIDENT_ESCALATE_EVERY_SEC` (3600). A new reason held by the rate limit escalates as soon as the limit allows. Otherwise: one FAIL + one RECOVERED per outage. Prod HTTP/content FAILs are never muted.
- **`monitor-misconfig` class (dd66c01a).** A probe whose target name does not resolve (curl rc 6, or rc 7 when `getent ahosts` has no address for the host) watches nothing. It is taken out of the service incident (it can neither open nor hold it) and mails ONE `MONITOR-MISCONFIG (misconfig-<check>)` after `MONITOR_MISCONFIG_CONFIRM_SEC` (120 s), then stays silent until the name resolves again (`MISCONFIG-CLEARED` log line). Background: from 2026-12-06 23:00Z the retired website alias stopped resolving, both monitors kept probing it, the permanent DNS FAIL held the `website` incident open and the real 2026-12-07 09:30Z outage sent no mail, while contabo-deadman repeated the stale FAIL hourly. `tests/test-retired-probe-hosts.sh` fails the build if that alias reappears anywhere in monitors/.
- **Dev/staging** (`*_dev`, `*-dev`, `*_staging`) never mail: a `DEV-ALERT` log line plus one DataOps task per incident (`dataops tasks create --tags dev-alert`; `INCIDENT_TASK_CMD` overrides).
- **Who pages what.** coolify-healthcheck (contabo-b) pages service outages. The Hetzner dead-man pages sustained public HTTP non-200 failures after 120 seconds even while both nodes pass SSH checks. Its daily direct-mail digest lists short 5xx windows from F4 metrics and pages on a missing/down Traefik metrics path. OBS `A1_https_down` stays visible but has no mail receiver (coolify-observability `obs-log` route).
- `RECOVER_NOTIFY_MIN_SEC` is gone (replaced by the 5-min green rule).
