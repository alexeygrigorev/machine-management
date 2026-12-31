# pg-shared — Postgres 16 on contabo-vps16-2 (.141)

Shared Postgres for `cmp`, `aisl`, `website`. Created 2026-10-22 via primary
Coolify API (`http://169.58.119.163:8000`). **No secrets in this file** — values
live under `~/.secrets/` (chmod 600; `~/tmp/secrets` is a compat symlink) on the operator host.

## Coolify resource

| Field | Value |
|-------|-------|
| Name | `pg-shared` |
| Coolify uuid | `ekm57uezdngrrscn0aqzidr8` |
| Engine | `postgres:16` → 16.15 (Debian pgdg) |
| Project | `dtc-prod` (`jiayjv9m9koroe8wt4b4ykhx`), env `production` (`jywzt4x7qbikzummn04lq603`) |
| Server | `contabo-vps16-2` (`5dn3ejiqwkmvcwvf08drxarq` / 169.58.124.141) |
| Destination | `5daaeeunpkuxtyv6l8tw3yqs` (standalone, network `coolify`) |
| Public | no (internal-only, no public port) |
| Status at creation | `running:healthy` |
| Applied 2026-10-22 (t1143u) | `shm_size: 2g` via Coolify `custom_docker_run_options=--shm-size=2g` + API restart; `HostConfig.ShmSize=2147483648`, `shared_buffers=1GB`, `wal_keep_size=1GB`, still `running:healthy`. Full conf + evidence: `~/tmp/agent-reports/dr-p1-pg-shm-apply-t1143u-2026-10-22.md` |
| Superuser | `pgadmin` (pw: `~/.secrets/postgres-pg-shared-169.58.124.141.pw`) |

## Logical databases + owners (all unprivileged: NOSUPERUSER, NOCREATEDB, NOCREATEROLE)

| Database | Owner role | Owner pw file (`~/.secrets/`) |
|----------|------------|----------------------------------|
| `cmp` | `cmp_app` | `pg-shared-cmp-owner.pw` |
| `aisl` | `aisl_app` | `pg-shared-aisl-owner.pw` |
| `website` | `website_app` | `pg-shared-website-owner.pw` |

Each role owns its database (`CREATE DATABASE … OWNER …`); TCP password auth
verified for all three (`psql -h 127.0.0.1`).

## Backup

| Field | Value |
|-------|-------|
| Backup config uuid | `rtrym7uzkkbfxkpz84wst0ht` |
| Schedule | daily `0 2 * * *` (UTC), enabled |
| S3 | `save_s3=true` → storage `cwgvijajfjlcj6f5fh4ni0xb` (`dtc-coolify-backups-eu-west-1`, bucket `dtc-coolify-backups-387546586013`) |
| Scope | `dump_all=false`, `databases_to_backup=cmp,aisl,website` |
| Retention | native S3 delete **disabled** (`*_s3 = 0/0/0`, lifecycle `data/coolify/backups/` 30d owns expiry, intake `2a0450ad` 2026-12-12); 2 × local (host `rm`) |

## Explicitly NOT done (per brief)

- PG17 `dtc-postgres` (`glbxtdxkfhdwetll38lfb87r`) untouched — new DBs NOT placed there.
- `pg-relay` / Relay stack (owned by `coolify-relay-prep` session) — note: on 2026-10-22
  (t1143u) pg-relay got the same `shm_size=2g` + `shared_buffers=1GB` treatment as pg-shared
  (its staged 8 GB conf never ran and was scaled down to fit 2g shm); see
  `~/tmp/agent-reports/dr-p1-pg-shm-apply-t1143u-2026-10-22.md`. No other Relay changes.
- No DNS / CloudFront changes, no AWS RDS changes, no Coolify reinstall/session work.

Read-only Fable follow-up (2026-11-11): PG17 `dtc-postgres` still has only
`postgres` and `dtc` as non-template databases, each about 7.7 MB. Its activity
snapshot had no application client connection. This establishes current contents
and observed activity, but does not establish ownership or authorize retirement.
The PostgreSQL 16 shared/Relay primaries remain the active application stores.

## dataqna (created 2026-12-29, AWS exit Track 0)

Database `dataqna` with roles `dataqna_owner` (no login), `dataqna_migrate` and `dataqna_app`,
created by `scripts/provision-app-db.sh`. Password files: `~/.secrets/pg-shared-dataqna-{migrate,app}.pw`.
It is in `PG_SHARED_DBS` for the nightly dump and in `EXPECT_DBS` of the contabo-b healthcheck.
Restore proof 2026-12-29: 5,000 probe rows dumped, copied to the Storagebox, restored in a throwaway
PG 16.15 container with an identical content digest.

- `app.backup_canary` keeps the dump above the job's 1,024-byte minimum while the database is empty
  (an empty one is 796 bytes and would fail the nightly run). Drop it once real data is loaded.
- In the weekly restore drill since 2026-12-29 (`dataqna.items`, `dataqna.writer`).
- `dataqna_app` is limited to 20 connections: the instance allows 100 and serves live AISL.
- Not in the native Coolify schedule, same as `biz_metrics`. That schedule still lists the dropped
  `cmp` database.

## boulder_plan and solo_ai_berlin (created 2026-12-29, AWS exit Track 0)

Same layout as `dataqna`: roles `<db>_owner` (no login), `<db>_migrate`, `<db>_app`, password files
`~/.secrets/pg-shared-<db>-{migrate,app}.pw`. Both are in `PG_SHARED_DBS` and `EXPECT_DBS`, first
dumps taken 13:21 UTC.

- App roles are limited to 10 connections each. `provision-app-db.sh` sets 60, which is too high here:
  lower it by hand after provisioning another app on this instance.
- `app.backup_canary` keeps the dumps above the 1,024-byte minimum. The source tables were empty, so
  keep it until real data exists.
- In the weekly restore drill since 2026-12-29. First restores from the Storagebox copy matched the source.

## opsworkbox (added 2026-12-31 by the small-apps track, live since 01:16 UTC)

Provisioned by the small-apps head, who also added it to `PG_SHARED_DBS`. Track 0 added it to
`EXPECT_DBS` and to the weekly restore drill (`app.items`, `app.journal`).

- Row policies depend on its login roles. The nightly pg-shared dumps do not carry roles, so a
  restore from a dump alone must create them first (the WAL and base backups include them).
- `opsworkbox_app` may open 60 connections and `pocketshell_sync_app` also 60. The instance allows 100
  in total and serves live AISL. Lowering them is with the small-apps head.
