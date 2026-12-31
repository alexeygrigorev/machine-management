# Daily Coolify `pg_dump` → S3 (keeps the "every day like now" cadence)

Cheaper DR path per the contingency SOP: **one cron run per day** dumps every
Coolify Postgres database to S3-compatible storage. This replaces the
SnapshotExport / Hetzner ~90GB daily dumps after cutover — **not** Contabo
panel Auto-Backup (out of scope for DR).

## Schedule (Europe/Berlin)

| What | Value |
|------|-------|
| Cron | `30 2 * * *` with `TZ=Europe/Berlin` (see `coolify-pg-dump.cron`) |
| Where | data node **contabo-b** (`169.58.124.141`) via `/etc/cron.d/coolify-pg-dump` for pg-shared + pg-relay; **contabo-a** (`169.58.119.163`) via its own `/etc/cron.d/coolify-pg-dump` for pg-umami (one copy of the script per node, each node dumps only its local stacks) |
| Alternative | Coolify Scheduled Task on the data node, same `30 2 * * *` |
| RPO | ≤ 24 h |

## What gets dumped (separately, per SOP)

| Stack | Databases | Container / port |
|-------|-----------|------------------|
| **pg-shared** | `aisl`, `biz_metrics` (one instance, separate DB names; `cmp` dropped 2026-12-14, see Final CMP dump; `website` removed from the dump set 2026-12-24, see Live website DB) | `PG_SHARED_CONTAINER` (or TCP `PGHOST_SHARED:PGPORT_SHARED`) |
| **pg-website** (contabo-c) | `website` (the LIVE DTC website DB, incl. the `courses_*` tables) | container `pg-website`; dumped by `/usr/local/sbin/dtc-website-backup`, not by `coolify-pg-dump.sh` |
| **pg-relay** | `relay`, `relay_dev` (own instance, never shared) | `PG_RELAY_CONTAINER` (or TCP `PGHOST_RELAY:PGPORT_RELAY`) |
| **pg-umami** (contabo-a) | `umami` (Umami analytics, ~18 MB live; Coolify service `postgresql` in resource `umami-analytics`) | `PG_UMAMI_CONTAINER` (or TCP `PGHOST_UMAMI:PGPORT_UMAMI`) |

Exact DB/container names are set in `/etc/coolify-pg-dump.env` on the node —
this repo keeps **placeholders only**. Coverage 2026-10-23: all nonempty
in-scope DBs are scheduled. Deliberately NOT scheduled: `cmp_dev`,
`aisl_dev`, `website_dev` (0 public tables each — empty), `*_seed_empty_*`
(one-off 22 Oct seeds), `postgres` system DBs. Native Coolify schedules
(`databases_to_backup`) still cover prod `cmp,aisl,website` + `relay`;
the dupe empty-DB `dtc-postgres` schedule `id=1` was disabled 2026-10-23
(row kept, reversible; `id=2` keeps covering empty `dtc`).

## S3 layout (canonical pattern)

```
s3://<BACKUP_BUCKET>/coolify/postgres/<pg-shared|pg-relay>/<dbname>/YYYY/MM/DD/<dbname>-<stack>-<STAMP>.dump.gz
```

Example: `s3://<BACKUP_BUCKET>/coolify/postgres/pg-shared/cmp/2026/10/23/cmp-pg-shared-20261023T0230+0200.dump.gz`

## Retention

Local app database dumps are created with `umask 077` (mode `0600`). After a
successful dump and size check, the script sets the group to `DUMP_GROUP`
(default `alexey`) and mode to `0640`, allowing operator `scp` pulls such as
Hetzner's `website-contabo` job. The group must exist on the data node and the
pulling user must belong to it. A permission change failure fails the dump run.
Parent directories must also permit traversal by that user. Existing dumps
are not changed by this step.

| Location | Policy |
|----------|--------|
| S3 `coolify/postgres/` | **30 days** via bucket lifecycle (`s3-lifecycle.example.json`, t1143u) |
| S3 `data/coolify/backups/` (native Coolify schedules) | **30 days** via bucket lifecycle (`coolify-native-backups-30d`); Coolify native S3 delete is **disabled** (`database_backup_retention_*_s3 = 0/0/0`, intake `2a0450ad`) so the writer never calls `s3:DeleteObject` |
| S3 `coolify/obs/` | **14 days** (VM/VL day archives — see coolify-observability `docs/retention-s3.md`) |
| S3 `coolify/control-plane/` | **30 days** via bucket lifecycle |
| Local node (pg dumps) | newest **1–2 days** (`LOCAL_KEEP_DAYS=2` + `LOCAL_KEEP_COUNT`), pruned by the script |
| Storagebox S3 mirror (`s3/…`) | newest **30 days**, age-pruned by `prune-storagebox.sh --apply` inside the daily sync (no `--delete` on sync) |
| Storagebox legacy per-area + `edge-tls/` | newest **30 days** via `prune-storagebox.sh` (dry-run default; `--apply` deletes) |
| In-script S3 prune | backstop only, default **OFF** (`S3_PRUNE_ENABLED=0`) |
| S3 `coolify/postgres-archive/` + Storagebox mirror `s3/coolify/postgres-archive/` | **kept indefinitely**: no lifecycle rule and no prune area cover this prefix |

### Coolify native S3 cleanup disabled — lifecycle owns expiry (intake `2a0450ad`, fixed 2026-12-12)

The `coolify-s3-backup-writer` IAM user has no `s3:DeleteObject` **by design**
(aws-infra `main/coolify-backups` README 2026-11-10: `Put`/`Get`/multipart only,
native prefix under 30-day lifecycle). Coolify's half-hourly
`CleanupInstanceStuffsJob -> enforceBackupRetention -> removeOldBackups ->
deleteOldBackupsFromS3 -> deleteBackupsS3` (`bootstrap/helpers/databases.php:291`)
kept trying to delete old native backups anyway (live: `amount_s3` 30 on
`dtc-postgres`/`dtc`, 14 on `pg-relay`/`relay` and `pg-shared`/`cmp,aisl,website`),
so every run logged `RuntimeException: One or more S3 backup files could not be
deleted.` (4,069 hits in `laravel.log`, still firing 2026-12-12 19:24 UTC).
Backup **creation** was never affected: latest jobs for all four databases
succeeded with `s3_uploaded=true`, and the independent host dumps
(`coolify-pg-dump.sh` 02:30 Berlin) stayed `ALL_DONE`.

Repair (config only — no object/IAM/history mutation): set
`database_backup_retention_amount_s3 = 0` (days/max already `0`) on the three
enabled native schedules (`scheduled_database_backups` ids 2, 3, 4; id 1 stays
disabled). At `0/0/0` `deleteOldBackupsFromS3()` early-returns, so Coolify never
calls S3 delete; expiry is owned solely by the `coolify-native-backups-30d`
lifecycle rule. Local retention is untouched (host `rm` path: 7 × `dtc`, 2 ×
`pg-shared`/`pg-relay`) and schedules stay enabled with `save_s3=true`.

Guard: `backups/check-coolify-native-s3-retention.sh` (read-only, operator box)
fails with `GUARD_MISMATCH` if any enabled `save_s3` schedule re-arms a native
S3 threshold; covered by `backups/tests/test-coolify-native-s3-retention.sh`.


## Final CMP dump (old platform shutdown 2026-12-12)

The Course Management Platform was stopped 2026-12-12 (Coolify application
`cmp-production-rolling-web`, services `cmp-staging` and `cmp-dev`, its three
scheduled tasks disabled, host watchdog cron commented out). The `cmp`
database is **kept** inside the shared `pg-shared` server (which also serves
`website`/`aisl`, so the server stays up); `CONNECT` was revoked from
`PUBLIC` and `cmp_app`, so the daily dump row above stays scheduled and keeps
working through the superuser.

Final full dump, taken after the last 09:00 UTC reminder run and before the stop:

* Daily leg (usual prefix, 30-day lifecycle):
  `s3://dtc-coolify-backups-387546586013/coolify/postgres/pg-shared/cmp/2026/12/12/cmp-pg-shared-20261212T1208+0100.dump.gz`
  (96,174,884 bytes)
* Archive leg (indefinite):
  `s3://dtc-coolify-backups-387546586013/coolify/postgres-archive/pg-shared/cmp/2026/12/cmp-final-20261212.dump.gz`
  (same bytes) + Storagebox mirror
  `~/storagebox/backups/s3/coolify/postgres-archive/pg-shared/cmp/2026/12/cmp-final-20261212.dump.gz`

Verified with `gzip -t` on both legs and `pg_restore --list` (106 tables).
Local copy: `/var/backups/coolify-postgres/` on contabo-b (pruned by `LOCAL_KEEP_DAYS` as usual).

**Superseded 2026-12-14: the `cmp` database was dropped.** After a second
archive leg,
`s3://dtc-coolify-backups-387546586013/coolify/postgres-archive/pg-shared/cmp/2026/12/cmp-final-20261214T070408Z.dump.gz`
(96,202,419 bytes, 07:04Z), `cmp` was dropped from `pg-shared` and removed from
`PG_SHARED_DBS` in `/etc/coolify-pg-dump.env` on contabo-b (file mtime
2026-12-14 08:08 CET). The last daily-leg dump is
`coolify/postgres/pg-shared/cmp/2026/12/14/cmp-pg-shared-20261214T0230+0100.dump.gz`
(96,201,238 bytes). Since then no nightly `cmp` dump is produced by design;
the healthcheck lists `cmp` in `RETIRED_DUMP_DBS` so `dump-cmp` is no longer
expected (the stale `dump-cmp` page of 2026-12-15..18 was this monitor gap,
intake e0a31656). Restore from the archive leg if the data is ever needed.


## IAM / bucket (MAIN, 2026-10-22)

| Item | Value |
|------|-------|
| Bucket | `dtc-coolify-backups-387546586013` (`eu-west-1`) |
| IAM user | `coolify-s3-backup-writer` (prefix `coolify/*` only) |
| Keys | `~/.secrets/coolify-s3-backup-writer-2026-10-22.env` on Tabo + Hetzner; Coolify storage `dtc-coolify-backups` |
| Terraform | `DataTalksClub/aws-infra` → `main/coolify-backups/` (no access keys in TF) |
| Coolify UI storage | name `dtc-coolify-backups`, uuid `f8qhiqm4oe0p70yrnld5up17` (validated) |

## Secrets (never in git)

Real values live **only** in:

1. Private Drive doc *Contabo Coolify VPS — credentials 2026-10-22*, and
2. `/etc/coolify-pg-dump.env` on contabo-b (root-only `600`), plus operator
   hosts under `~/.secrets/` (`~/tmp/secrets` is a compat symlink).

## Enable

> Status 2026-10-22 (t1037u): Postgres **is** on Contabo (cutover done-ish):
> `pg-shared` (`ekm57…`, PG16, DBs `cmp`/`aisl`/`website`) and `pg-relay`
> (`mqime…`, PG16, DB `relay`) on contabo-b. Coolify scheduled dumps run
> ~06:00 Berlin. Enable the cron-script path below so the canonical S3
> layout is covered even if Coolify schedules change; enable basebackup + WAL
> per the CDC section.

1. From an operator box (Hetzner RMTHZ):
   `./backups/install-coolify-pg-dump.sh contabo-b` (and
   `./backups/install-coolify-pg-dump.sh contabo-a` for the pg-umami stack)
2. On contabo-b, fill `/etc/coolify-pg-dump.env` (real container names, DB
   names, bucket, endpoint, keys) from the Drive doc; `chmod 600`. On
   contabo-a the env is umami-only (`PG_SHARED_DBS`/`PG_RELAY_DB` empty;
   S3 keys reused from the node's existing backup env).
3. Apply the lifecycle rule from `s3-lifecycle.example.json` to the bucket.
4. Manual first run: `sudo /usr/local/sbin/coolify-pg-dump.sh` → log ends
   `ALL_DONE`, one S3 object per database.
5. Confirm cron installed: `cat /etc/cron.d/coolify-pg-dump`; next-day check
   that fresh `YYYY/MM/DD` objects exist for **every** database.
6. Run a restore drill (disposable DB) before DNS cutover — see below.

## Off-Contabo Storagebox mirror (Hetzner, live since 2026-10-23)

S3 alone is single-region. `storagebox-sync.sh` runs on the Hetzner operator
box daily at `30 4 * * *` Europe/Berlin (`/etc/cron.d/storagebox-backup-sync`,
after the 02:30 pg dumps and 03:30 CP bundles) and:

1. **contabo-direct (since 2026-10-28, t1852u — S3 egress cut):** rsync over
   SSH from the Contabo origin, no AWS credentials, no S3 download:
   contabo-b `/var/backups/coolify-postgres/*.dump.gz` (pg-shared +
   pg-relay) and contabo-a `/var/backups/coolify-postgres/*.dump.gz`
   (pg-umami, since 2026-12-11) plus
   `/var/backups/coolify-postgres-base/*.tar.gz` (re-nested into the S3 key
   layout `coolify/postgres/<stack>/<db|base>/Y/M/D/`), the WAL outbox
   `/var/backups/coolify-wal-outbox/coolify/postgres/` (fed per minute by
   `coolify-wal-shipper.sh`, already nested), and
   `/var/backups/coolify-cp/` from `contabo-ci-2` (live control plane, read
   with `sudo -n rsync`; fails if no `coolify-db` dump is younger than 36 h),
   `contabo-a` and `contabo-b` → `coolify/control-plane/<host-id>/Y/M/D/`,
   and the live website DB tree from contabo-c
   `/var/backups/website-primary/coolify/postgres/pg-website/` (dumps,
   base backups, WAL; already nested) → `coolify/postgres/pg-website/`
   (fails if no `website` dump is younger than 36 h; see Live website DB).
   WARN if the newest mirrored WAL is >36 h old; then prunes the contabo-b
   outbox to 3 days (`sudo -n find … -delete`). Previously this step was
   `aws s3 sync` with `storagebox-mirror-reader`, which re-downloaded every
   day's backups from S3 (~0.5–1.8 GB/day of paid egress);
2. `edge/acme-backup.sh` — fetches Traefik `acme.json` from both Contabo
   hosts, stores GPG-symmetric-encrypted (`~/.secrets/acme-backup-gpg.pass`,
   600, escrowed in DataOps team store `dr-escrow.acme-backup-gpg-passphrase`) decrypt-verified copies under
   `~/storagebox/backups/edge-tls/YYYY/MM/DD/`;
3. `prune-storagebox.sh --apply` (30d) over the mirror + `edge-tls/` +
   legacy per-area copies;
4. tightens the whole tree to 600 files / 700 dirs (PII), writes
   `s3/.last-sync`.

Install: `sudo ./backups/install-storagebox-sync.sh` (copies 3 scripts to
`/usr/local/sbin`, creates `~/.local/state/storagebox-sync/` log dir owned
by alexey — the old `/var/log` redirect failed because `/var/log` is
root-owned; see t1553u). Proof is the log tail
(`ALL_DONE s3-mirror + edge-tls + prune`) + `s3/.last-sync`, not just the
installed cron — see the t1143u backup-copies report for a verified run.
Staleness dead-man: `monitors/storagebox-staleness-check.sh` (36h, pages
`dev@dtcdev.click` via the `alerts` msmtp account);
install with `./monitors/install-storagebox-staleness-check.sh`.

## Live website DB (pg-website on contabo-c)

The DTC website database `website` is served by primary `pg-website` on
**contabo-c** (`161.97.85.10`) since 2026-12-16 (it left `pg-shared` on
contabo-b on 2026-12-14, see `deployments/website-db-move/RUNBOOK.md`).
`/usr/local/sbin/dtc-website-backup` on contabo-c (`/etc/cron.d/dtc-website-backup`,
Europe/Berlin; repo files `dtc-website-backup.sh` + `dtc-website-backup.cron`,
install and sha256-verify with `./backups/install-dtc-website-backup.sh contabo-c`)
writes, uploads to S3 and keeps 3 days locally under
`/var/backups/website-primary/coolify/postgres/pg-website/`:

```
website/YYYY/MM/DD/website-pg-website-<STAMP>.dump.gz   daily 02:30 (pg_dump -Fc | gzip)
base/YYYY/MM/DD/pg-website-<STAMP>-{base.tar.gz,pg_wal.tar.gz,backup_manifest.gz}   Sunday 03:00
wal/YYYY/MM/DD/<segment>.gz                             every minute
```

Consumers (all repointed 2026-12-24; before that they read the copy left on
contabo-b or the retired contabo-a, and stayed green on old data):

| Consumer | Where | Reads |
|----------|-------|-------|
| Storagebox mirror | Hetzner `storagebox-sync.sh` step 1d | the whole tree → `~/storagebox/backups/s3/coolify/postgres/pg-website/`; the run fails (alert, stale `.last-sync`) without a `website` dump younger than 36 h |
| Freshness alert | contabo-c `coolify-healthcheck.sh`, check `dump-website` | `DUMP_DIR=…/pg-website/website`, `DUMP_NESTED=1`, `EXPECT_DBS=website`; pages at 36 h |
| WAL freshness alert | contabo-c `coolify-healthcheck.sh`, check `wal-pg-website` | `/var/lib/coolify-wal-shipper/last-success-pg-website`, written by `dtc-website-backup wal` after each verified upload; pages when older than 20 min unless the archiver is verifiably idle (nothing unarchived, spool empty) |
| Weekly restore drill | Hetzner `weekly-fast-pg-raise.sh`, Sunday 05:30 | newest mirrored `pg-website/website` dump; live counts from container `pg-website` on contabo-c |
| SQLite export | Hetzner crontab `rds-export-website-contabo` 20:00 | `contabo-c:…/pg-website/website/*/*/*/website-pg-website-*.dump.gz` (newest) → `~/prod/rds-export/website` |

The separate cron `/etc/cron.d/dtc-website-mirror` (unversioned, pulled the
same tree from **contabo-a**) is retired: contabo-a stopped producing files
on 2026-12-16 when the primary moved to contabo-c, and the job kept exiting
0 on the unchanged source, so the Storagebox had no website dump newer than
2026-12-16 until 2026-12-24.

contabo-b still holds a copy of `website` in `pg-shared` (no clients). It is
not dumped any more (`PG_SHARED_DBS="aisl biz_metrics"`). Dropping that
database is a separate decision; nothing here drops it.

The weekly stored-backup drill (`contingency/weekly-fast-pg-raise.sh`)
restores `website` from this mirrored dump and compares key-table counts with
`pg-website` on contabo-c.

Not covered yet: the base backup + WAL of `pg-website` have never been
replayed in a PITR drill.

## Umami analytics backup (contabo-a, live since 2026-12-11)

Umami (`umami.169.58.119.163.sslip.io`) was the only stateful app database with
no backup at all. It is a Coolify Postgres service (`postgresql` in resource
`umami-analytics`: container `postgresql-umvzskkvgpzqawmcphzginkq`, DB
`umami`, ~18 MB live) on **contabo-a**, so the contabo-b dump job cannot see
it. Coverage is a second copy of the same `coolify-pg-dump.sh` on contabo-a
with only the `PG_UMAMI_*` stack set (`/etc/coolify-pg-dump.env`, root 600,
S3 keys reused from the node's existing backup env):

```
s3://<BACKUP_BUCKET>/coolify/postgres/pg-umami/umami/YYYY/MM/DD/umami-pg-umami-<STAMP>.dump.gz
```

The Storagebox mirror picks it up from contabo-a (`DUMP_A_HOST`, same flat
dir layout) into the same S3-key tree, and the S3 `coolify/postgres/`
lifecycle rule plus `prune-storagebox.sh` both cover the `pg-umami` stack at
30 days like the other DBs. The weekly stored-backup drill restores it and
counts `website_event` + `session` rows. Install: `./backups/install-coolify-pg-dump.sh contabo-a`, then write the umami-only env on the node
(see `coolify-pg-dump.env.example`) and run once manually.

## Monthly indefinite Umami archive (live since 2026-12-11)

The daily Umami dump is a 30-day rolling window. On top of it,
`backups/umami-monthly-archive.sh` keeps **one snapshot per month, forever**:
on the 1st at 05:00 Europe/Berlin (`umami-monthly-archive.cron`,
installed by `install-storagebox-sync.sh`) it copies the latest mirrored
daily dump to a separate prefix that **no retention rule touches**:

```
Storagebox: ~/storagebox/backups/s3/coolify/postgres-archive/pg-umami/umami/YYYY/MM/<file>
S3:         s3://<BACKUP_BUCKET>/coolify/postgres-archive/pg-umami/umami/YYYY/MM/<file>
```

Indefinite-retention safety (all three hold by design, re-check after any
retention change):

1. S3 lifecycle (`s3-lifecycle.example.json`) has **no rule** for
   `coolify/postgres-archive/` — the 30-day rule covers only the
   `coolify/postgres/` prefix (note the trailing slash: it does not match
   `coolify/postgres-archive/`).
2. `prune-storagebox.sh` excludes `*/postgres-archive/*` everywhere
   (including the empty-dir sweep).
3. `coolify-pg-dump.sh` in-script S3 prune (default OFF) only iterates the
   daily stacks, never the archive prefix.

First snapshot: `2026/12/umami-pg-umami-20261211T2313+0100.dump.gz`
(621,579 B), verified in both the Storagebox mirror and S3. The script is
idempotent (re-running in the same month is an `EXISTS` no-op) and pages
`dev@dtcdev.click` via Relay only on failure.

## Restore pointers

The weekly drill (`contingency/weekly-fast-pg-raise.sh`, Sundays 05:30) restores
the **stored daily dumps from the Storagebox mirror** — latest artifact per
DB, freshness gate 26 h, per-DB sequential timings, schema + key-table
row-count census vs the previous drill and vs live read-only counts, Relay
alert on failure/stale/drop. Full procedure: DataTalksClub/dataops-knowledge →
`coolify-prod-contingency-and-db-backups.md`. Quick pattern from any host
that can reach the object and the target Postgres:

```bash
aws s3 cp s3://<BACKUP_BUCKET>/coolify/postgres/pg-shared/cmp/<date>/cmp-pg-shared-<STAMP>.dump.gz /tmp/restore.dump.gz \
  --endpoint-url <endpoint>   # omit --endpoint-url for real AWS S3
gunzip -c /tmp/restore.dump.gz > /tmp/restore.dump
pg_restore --no-owner --no-acl -d "$DATABASE_URL" -v /tmp/restore.dump
```

Prefer restoring into a **new** DB name, switching the app `DATABASE_URL`,
then dropping the old DB after verification. Always `Back up now` after a
production restore so the next dump matches the restored state.

## Files

| File | Purpose |
|------|---------|
| `coolify-pg-dump.sh` | the daily job (dump → gzip → S3 → prune); pg-shared + pg-relay stacks (contabo-b) and pg-umami stack (contabo-a) — each node enables only its local stacks |
| `umami-monthly-archive.sh` | monthly indefinite archive of the latest umami dump → `coolify/postgres-archive/` (Storagebox + S3, no retention) |
| `umami-monthly-archive.cron` | `0 5 1 * *` Europe/Berlin entry (1st of month, after the daily mirror) |
| `prune-storagebox.sh` | 30d retention for Storagebox off-host copies (dry-run default, `--apply` deletes); NEVER touches `*/postgres-archive/*` |
| `coolify-pg-dump.cron` | `30 2 * * *` Europe/Berlin entry (installed per node: contabo-b and contabo-a) |
| `coolify-pg-dump.env.example` | placeholders for `/etc/coolify-pg-dump.env` |
| `install-coolify-pg-dump.sh` | operator-box installer (scp + cron, never overwrites env) |
| `coolify-cp-backup.sh` | **control-plane** job: `coolify-db` dump + encrypted `.env`/SSH-keys bundle → S3 |
| `coolify-cp-backup.cron` | `30 3 * * *` Europe/Berlin entry (one hour after app-DB dumps) |
| `coolify-cp-backup.env.example` | placeholders for `/etc/coolify-cp-backup.env` (+ `/etc/coolify-cp-backup.pass`) |
| `install-coolify-cp-backup.sh` | operator-box installer for the CP job (per CP host, never overwrites env) |
| `s3-lifecycle.example.json` | 30-day S3 retention rules for `coolify/postgres/`, `data/coolify/backups/` (native), `coolify/control-plane/`; 14d for `coolify/obs/` |
| `coolify-pg-basebackup.sh` | weekly `pg_basebackup -Ft -z -X stream` → S3 `…/<stack>/base/…` (no restart needed) |
| `coolify-pg-basebackup.cron` | `0 3 * * 0` Europe/Berlin entry (same env file as dumps) |
| `coolify-wal-shipper.sh` | per-minute host cron: spool → gzip → S3 `…/<stack>/wal/…` with read-back |
| `coolify-wal-shipper.cron` | `* * * * *` Europe/Berlin entry for the shipper |
| `coolify-wal-archive.sh` | SUPERSEDED by the shipper (kept for reference): direct-upload helper that cannot run inside the Coolify PG container (no aws binary, no mounts) |
| `coolify-wal-enable.sh` | stages `archive_mode=on` etc. via ALTER SYSTEM; NEVER restarts (operator window) |
| `coolify-pg-replay.sh` | throwaway-DB replay drill: dump→restore or base+WAL PITR, census + timing |
| `dtc-website-backup.sh` | **contabo-c** backup job of the live website DB (`pg-website`): daily dump, weekly base backup, per-minute WAL → S3 + 3-day local tree; writes the `wal-pg-website` marker |
| `dtc-website-backup.cron` | its cron entries (02:30 dump, Sunday 03:00 base, every-minute WAL; Europe/Berlin) |
| `install-dtc-website-backup.sh` | operator-box installer for the two files above; fails unless the installed files are sha256-identical to the repo |
| `storagebox-sync.sh` | **Hetzner** daily job: contabo-direct rsync (dumps from contabo-b + pg-umami from contabo-obs, basebackups, WAL outbox, live website DB tree from contabo-c, control-plane) → `~/storagebox/backups/s3/…` (S3 key layout, no S3 reads), then `edge/acme-backup.sh`, then `prune-storagebox.sh --apply`; tightens perms; writes `s3/.last-sync` |
| `storagebox-sync.cron` | `30 4 * * *` Europe/Berlin entry (one hour after CP bundles) |
| `install-storagebox-sync.sh` | Hetzner installer (copies 4 scripts to `/usr/local/sbin`, installs daily sync + monthly umami-archive crons) |

## Control-plane backups (Coolify CP itself — live since 2026-10-22)

The live control plane (`coolify-db`) runs on `contabo-ci-2`
(`77.216.178.4`, host id `contabo-ci-2`). `contabo-a` and `contabo-b` run the
same job with `CP_ROLE=remote-node` (host bundle, no database). Each host runs
`/usr/local/sbin/coolify-cp-backup.sh` nightly at `30 3 * * *`
Europe/Berlin (`/etc/cron.d/coolify-cp-backup`):

```
s3://<BACKUP_BUCKET>/coolify/control-plane/<contabo-ci-2|contabo-a-163|contabo-b-141>/YYYY/MM/DD/coolify-db-<host>-<STAMP>.dump.gz
s3://<BACKUP_BUCKET>/coolify/control-plane/<host>/YYYY/MM/DD/coolify-deploy-inputs-<host>-<STAMP>.json   (sanitized, plaintext)
s3://<BACKUP_BUCKET>/coolify/control-plane/<host>/YYYY/MM/DD/coolify-cp-bundle-<host>-<STAMP>.tar.gz.gpg  (gpg-AES256)
```

The **manifest** (`coolify-deploy-inputs.sh`, sanitized — fingerprints, never
secret values) records Coolify resource metadata (apps/services/postgres/
servers + counts), git pins, running-image tag→digest pairs (e.g. website =
exact `dtc-website` commit SHA + `sha256:` digest, not floating `main`),
compose fingerprints, and a per-host config checklist. It is plaintext so
rebuild planning never needs the passphrase.

The **encrypted bundle** holds `coolify.env` + `.env.production`,
`ssh-keys/`, `deploy-inputs.json` copy, and the host-reconstruction inputs:
`host/wg/` (wg0.conf + keys), `host/bridge-compose.yml` (or `.ABSENT`
marker — data node only), `host/firewall-{ufw,iptables-v4,iptables-v6}.txt`
(live rulesets), `host/docker-10-wg.conf`, `host/sysctl-99-wg-bind.conf`,
`host/docker-daemon.json`, `host/systemd-units.txt`,
`host/proxy-compose.yml` + `host/proxy-dynamic/` + `host/acme.json`
(reconstruction copy; recurring plaintext TLS copies stay with the
backup-copies sibling schedule — no duplicate schedule here).

The passphrase lives in `/etc/coolify-cp-backup.pass` (600) on the nodes and
in the operator's private backup configuration. The sandbox escrow now lives
in the DataOps team secrets store as `dr-escrow.coolify-cp-backup-gpg-passphrase`
and `dr-escrow.acme-backup-gpg-passphrase`. Both records preserve the original
SecretString in field `value`; reads bind KMS decryption to the exact name.
The drill uses the sandbox AWS Gate default profile and checks account
817685572750 before reading. It has no Secrets Manager or SSM fallback.
Existing SSM escrow parameters are left untouched. MAIN remains a separate
Developer-managed migration and is never accessed by this drill.

Escrow-copy restore drill (passphrases from the sandbox team store):

```bash
./contingency/dr-escrow-restore-drill.sh \
  --cp-bundle <coolify-cp-bundle-...tar.gz.gpg> --acme-bundle <acme-...json.gpg>
# → reads both dr-escrow.* values from the team store, decrypts,
#   verifies cp filenames (coolify.env + ssh-keys/) and the acme letsencrypt
#   block (counts only), prints DRILL_OK. Region/secret names overridable via
#   --region/--cp-secret/--acme-secret (env: DR_ESCROW_REGION/_CP_SECRET/_ACME_SECRET).
#   The drill reads only from the team store — there are no passphrase-file or
#   legacy SSM/Secrets Manager flags. To prove the local Hetzner copies still
#   decrypt, decrypt a real bundle with gpg and the operator pass files directly
#   (same verification: tar lists coolify.env + ssh-keys/, acme JSON has the
#   letsencrypt block — counts only, never contents).
```

Isolated restore drill (operator box only, never on a CP host —
`contingency/coolify-cp-restore.sh` refuses live `coolify-db` / `/data/coolify`,
loopback-only throwaway Postgres, destroys container+volume+workdir after):

```bash
./contingency/coolify-cp-restore.sh --host-id contabo-ci-2 [--date 2026/12/24] [--port 55439]
# → downloads 3 objects, verifies TOC + bundle checklist, restores into
#   throwaway postgres:15-alpine (pinned digest), cross-checks metadata
#   counts vs manifest, prints measured phases + RECOVERY_OK
```

Proven 2026-10-23: `contabo-a-163` RECOVERY_OK in 14 s (1 app, 4 services,
3 PG, 2 servers, auto_update=f, manifest MATCH); `contabo-b-141`
RECOVERY_OK in 13 s (empty CP + bridge=present, MATCH).

Coolify auto-update was set **OFF** on the original CP hosts
(`instance_settings.is_auto_update_enabled=false`); upgrades are manual.

## CDC: backup base + replay (t1037u, post-cutover)
Alexey's ask: if the database dies, take a backup and **replay everything**
onto a fresh DB. Mechanism chosen (2026-10-22):

| Option | Verdict | Reason |
|--------|---------|--------|
| Physical WAL shipping + weekly base + daily dump | **ADOPTED** | RPO minutes with zero app changes; DBs < 1 GB total; no new fleet |
| Debezium / Kafka / logical-decoding pipeline | Rejected | No stream consumers exist; new stateful fleet on 250 GB NVMe boxes for <500 MB DBs |
| RDS → Contabo logical replication | Rejected as forward path | Wrong direction post-cutover (Contabo is primary); was a pre-cutover dual-run tool only |
| Dump-only (daily `pg_dump`) | Kept as tier-1 (RPO ≤ 24 h) | Already running via Coolify ~06:00 Berlin; table-level restore; replay script proves it |

Resulting tiers:

| Tier | RPO | Path |
|------|-----|------|
| Dump restore | ≤ 24 h | daily dump (`coolify-pg-dump.sh` or Coolify schedule) → `coolify-pg-replay.sh --mode dump` |
| PITR to tip | minutes | weekly base (`coolify-pg-basebackup.sh`) + WAL spool/shipper (`coolify-wal-shipper.sh`) → `coolify-pg-replay.sh --mode pitr` |

WAL rollout order (each step is a Hub task; restart = operator window):

1. Install shipper + env on contabo-b (`coolify-wal-shipper.sh` →
   `/usr/local/sbin/`, `/etc/coolify-wal-archive.env` root 600, `coolify-wal-shipper.cron` →
   `/etc/cron.d/`). Rationale: the `postgres:16` container has no `aws` binary
   and Coolify mounts no helpers into it, so `archive_command` spools to
   `PGDATA/wal_spool` and the host shipper uploads to S3.
2. Run `coolify-wal-enable.sh --stack pg-shared --container <name>` (stages
   config, prints restart command). Same for `pg-relay`.
3. Maintenance window: `docker restart` per instance, verify `SHOW
   archive_mode;` = `on`, `SELECT pg_switch_wal();`, confirm WAL objects land
   in S3, then weekly basebackup cron.
4. PITR drill on Hetzner throwaway via `coolify-pg-replay.sh --mode pitr`
   before relying on it.

Status 2026-10-22 (t1143u): BOTH stacks live — `pg-shared` (`ekm57…`) and
`pg-relay` (`mqime…`) spool via the same `archive_command`
(`PGDATA/wal_spool`), and the per-minute shipper
(`WAL_STACKS="pg-shared pg-relay"` in `/etc/coolify-wal-archive.env`)
uploads to `s3://<bucket>/coolify/postgres/<stack>/wal/…` with S3
read-back (`/var/lib/coolify-wal-shipper/last-success-<stack>`; healthcheck
`WAL_STACKS` covers both). `pg-relay` was restarted once to activate
`archive_mode=on` (+ `wal_keep_size='1GB'` backstop, same as pg-shared);
`pg-shared` untouched. `coolify-wal-shipper.sh` now defaults to both
stacks (skips stacks with no spool dir yet).

CloudWatch dual-run: keep AWS CloudWatch while RDS still lives (default
there, no action); LGTM on Contabo is authoritative for Contabo Postgres.
Revisit at RDS decommission (human decision, separate Hub task).

## Backup freshness metrics (t1146u–t1153u)

Nightly Contabo path is **`pg_dump` `.dump.gz` → S3** (not parquet/SQLite).

| Piece | Role |
|-------|------|
| `monitors/coolify-backup-metrics.sh` | Every 5m on contabo-b: per-DB dump **export size bytes** + age, WAL last-success age, disk % → VictoriaMetrics `/api/v1/import/prometheus` |
| `monitors/coolify-healthcheck.sh` | Alerts `dev@dtcdev.click` on missing/stale dump, stale WAL, or `/` disk ≥ `DISK_WARN_PERCENT` |

Metric names: `coolify_backup_dump_size_bytes{db=…}`, `coolify_backup_dump_age_seconds`, `coolify_backup_wal_age_seconds`, `coolify_backup_disk_used_percent`.

After retiring the empty secondary Coolify on contabo-b (MM PR23), set its
`CP_ROLE=remote-node`. The nightly job continues encrypted host, SSH, WireGuard,
firewall, proxy and TLS reconstruction bundles and running-image manifests.
It omits only the retired control-plane database and declares the role in its
manifest. It refuses remote-node mode if a control-plane DB container exists.
The primary on contabo-ci-2 stays `control-plane` and retains its mandatory DB dump
(it moved off contabo-a, which is now `remote-node` too).
The final encrypted secondary metadata/SQL backup remains under
`/var/backups/fable-secondary-coolify-20261110T171856Z.tar.gz.gpg`; Docker volumes
are retained. Do not restore a second authoritative controller on contabo-b.

## pg-backbone on contabo-b

`pg-backbone` backs up `dataops` and `dapier` directly to a private contabo-b
outbox at `/var/backups/pg-backbone`. The authoritative archive is
`/home/alexey/storagebox/backups/pg-backbone` on Hetzner Storagebox. The two
trees use the same format, with directories 0700 and files 0600.

| Artifact | Schedule (Europe/Berlin) | Relative path |
|---|---|---|
| Custom-format PostgreSQL dump per DB | Daily 02:25 | `dump/<database>-<UTC stamp>/database.dump` |
| Physical cluster and streamed WAL | Sunday 03:00 | `base/<UTC stamp>/cluster.tar.gz` |
| WAL segments and history | Continuous archiving, per-minute ship and pull | `wal/<PostgreSQL filename>/segment.gz` |

Each artifact has an adjacent `metadata.json` with its SHA-256 digest and
creation time. Base metadata also records the start segment from
`backup_label` and the PostgreSQL settings required by recovery. The
custom dump TOC is checked with `pg_restore --list`.
The physical backup uses `pg_basebackup -X stream` and verifies the SHA-256
manifest with PG16 `pg_verifybackup`. If the host has the PG16 client package
without `pg_waldump`, verification checks the manifest and files with
`--no-parse-wal`. The restore drill verifies replay.

PostgreSQL archives atomically into `PGDATA/wal_spool` with
`archive_timeout=60s`. The host shipper compresses each segment, checks
the outbox package checksum and compares the decompressed bytes with the
spool copy before unlinking it. RMTHZ pulls the pending packages over its
existing SSH access every minute, with separate locks for WAL, dumps, and
base backups. It writes to the mounted Storagebox, fsyncs and hashes the
written file, then publishes the directory atomically before acknowledging
the same checksum to contabo-b. A retry verifies an already-published path
again before acknowledging it. Dump and base pulls run every five minutes.
The archive sits outside the nightly legacy mirror's file matcher and
expiry subtrees.

The separate pull uses the existing RMTHZ SSH identity and SSHFS mount.
An SSH, checksum, or Storagebox error leaves the source package queued.
A complete WAL poll updates both hosts' heartbeat even if there were no
new segments. This preserves idle monitoring without generating synthetic WAL.
The source checks PostgreSQL's pending archive status, spool, and pending
outbox. The source also detects a missed RMTHZ heartbeat if RMTHZ is down.
A source outage is detected by the archive-side heartbeat aging out.
Both monitors use the shared Relay transport for deduplicated
`dev@dtcdev.click` alerts. Thresholds are 240 seconds for an incomplete WAL
poll or old pending WAL, 36 hours per daily dump, and eight days for the
weekly base. The WAL freshness target is under five minutes under normal
load and connectivity.

The source alerts at a 1 GiB unacknowledged spool/outbox or below 14 GiB
free. The backup jobs protect a 12 GiB free-space reserve during staging,
and retention removes eligible acknowledged copies. During a sustained
outage the retained WAL can still consume the underlying disk. Restore the
receiver, add space, or pause incoming writes before the disk fills. Retain
unacknowledged WAL throughout incident recovery.

Local retention is two days for acknowledged artifacts and Storagebox
retention is 30 days. WAL at or after the oldest surviving base's start
position is retained across timelines, along with timeline history. The
archive keeps the last base and its WAL if a prolonged outage ages all bases
past 30 days. The source retains pending artifacts until acknowledgment.

From RMTHZ, prepare the jobs, seed the archive, and enable the schedules.
The installer uses the existing local PostgreSQL socket and root SSH
commands on contabo-b via `sudo -n`.

```bash
./backups/pg-backbone/install.sh prepare <container>
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup dump
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup base
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup ship
/usr/local/sbin/pg-backbone-backup pull dump
/usr/local/sbin/pg-backbone-backup pull base
/usr/local/sbin/pg-backbone-backup pull wal
./backups/pg-backbone/install.sh enable <container>
```

Look for `VERIFIED`, `OFFHOST` and health results in the
`pg-backbone-*` journal tags on RMTHZ and contabo-b. Run
`DRY_RUN=1 /usr/local/sbin/pg-backbone-healthcheck archive-health` to check
the archive without sending mail. The tests are
`backups/tests/test-pg-backbone.sh`.

A logical dump alone does not hold database roles. Each dump therefore keeps
the role definitions, without passwords, as `roles_sql` in its
`metadata.json`. Load them before the dump, or the row policies that name them
are lost and the services cannot read their rows:

```bash
jq -r .roles_sql metadata.json | psql -U <admin> -d postgres   # "already exists" is harmless
createdb -U <admin> dapier
pg_restore -U <admin> -d dapier --exit-on-error database.dump
```

Then set the service passwords again from `~/.secrets`. A restore from base and
WAL already contains roles and passwords and needs none of this.

For logical restore, verify the recorded digest and run PG16 `pg_restore`
against a new database from `database.dump`. Provision the application
roles first if restoring using the original ownership. For PITR, verify and
unpack `cluster.tar.gz` into private PGDATA, stage the verified archived WAL,
and configure `restore_command` to decompress the matching segment into
`%p`. Use the selected base's `metadata.json` for the six PostgreSQL
settings below. The Coolify configuration lives outside PGDATA.

```text
max_connections = 150
max_worker_processes = 8
max_wal_senders = 10
max_prepared_transactions = 0
max_locks_per_transaction = 64
track_commit_timestamp = off
```

These are the initial pg-backbone values. Read the actual settings for the
selected snapshot with `jq -er '.recovery_settings | to_entries[] | "\(.key)=\(.value)"' metadata.json`
and apply them as `postgres -c key=value` arguments or in the isolated
target's `postgresql.conf`. The initial seed taken before this metadata
field was added uses the values shown above.

Start the isolated PG16 target with `recovery.signal` and a target time.
Keep the source archive read-only during recovery and check the target
reached the requested time before switching clients. The end-to-end command
below exercises both paths with a disposable `restore_drill` database and
isolated PG16 containers on RMTHZ. It removes the database and its role
afterward.

```bash
./backups/pg-backbone/drill.py --label <Hub-session-id> --live <container>
```

Add `--base <archived-base-name>` to prove recovery from an existing
scheduled-format base. The drill reads recovery settings from the archived
metadata and creates its drill database after the chosen base.
