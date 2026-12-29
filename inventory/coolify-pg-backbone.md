# PostgreSQL backbone for DataOps and Dapier

Both resources run on **contabo-b** (Coolify server **contabo-vps16-2**, 169.58.124.141), project **dtc-prod**, environment **production**, on the standalone `coolify` Docker network. Applications and migration jobs connect from that network.

| Coolify object | UUID | Docker name or endpoint |
| --- | --- | --- |
| Project | `jiayjv9m9koroe8wt4b4ykhx` | `dtc-prod` |
| Environment | `jywzt4x7qbikzummn04lq603` | `production` |
| Server | `5dn3ejiqwkmvcwvf08drxarq` | `contabo-vps16-2` |
| Destination | `5daaeeunpkuxtyv6l8tw3yqs` | `coolify` |
| Standalone database `pg-backbone` | `q79qtqylw3m34fvmyjjt7lpr` | `q79qtqylw3m34fvmyjjt7lpr:5432` |
| Compose service `pgbouncer-backbone` | `j0xnuotbatfzdugkprzp2cxj` | `pgbouncer-backbone:6432` |
| PgBouncer service application | `huk459v9h89ydhee0cxp9u0y` | Container `pgbouncer-backbone-j0xnuotbatfzdugkprzp2cxj` |

Both resources are internal and publish no host ports. PostgreSQL uses image `postgres:16.15`, a persistent volume named `postgres-data-q79qtqylw3m34fvmyjjt7lpr`, 8 GiB memory, 4 CPUs and 2 GiB shared memory. PgBouncer 1.26.1 uses the existing website-dev host image pinned as `move02918638@sha256:488422e38cff912895d0d65d8963fcd306e6ac589a724398b6eb8e294e94d624`. This image is cached on contabo-b and Compose uses `pull_policy: never`. Preserve the image for redeploys and provision the same digest on any replacement host before starting the service. Off-host copy: `~/storagebox/backups/images/pgbouncer-1.26.1-488422e38cff.tar.gz` on RMTHZ (load with `gunzip -c FILE | docker load`; it carries the same digest).

## Connections and roles

| Database | App path | Migration path | Owner |
| --- | --- | --- | --- |
| `dataops` | `dataops_app@pgbouncer-backbone:6432/dataops` | `dataops_migrate@q79qtqylw3m34fvmyjjt7lpr:5432/dataops` | `dataops_owner` |
| `dapier` | `dapier_app@pgbouncer-backbone:6432/dapier` | `dapier_migrate@q79qtqylw3m34fvmyjjt7lpr:5432/dapier` | `dapier_owner` |

Each owner owns its database and the `app` schema and has no login. Migration sessions authenticate as the migration role and start with their owner role active so new tables and sequences inherit the owner’s default ACLs. `session_user` identifies the migrator. Migration sessions have `statement_timeout=15min` and `lock_timeout=5s`. App sessions use `search_path=app,public`, have `statement_timeout=30s`, `lock_timeout=5s`, and a PostgreSQL connection limit of 60. The app roles have schema usage, default table SELECT/INSERT/UPDATE/DELETE and sequence usage. PUBLIC lacks CONNECT and TEMP on both databases and CREATE on each `public` schema.

PgBouncer maps each database to its corresponding app role using SCRAM HBA rules. Each transaction pool has a default size of 20, with up to 500 clients across the service and a 30-second query wait limit. Use transaction-compatible application settings and connect directly for migrations and session-scoped operations.

The password files on RMTHZ are mode 0600 under `~/.secrets/`.

| Account | File |
| --- | --- |
| `pgadmin` | `pg-backbone-pgadmin.pw` |
| `dataops_migrate` | `pg-backbone-dataops-migrate.pw` |
| `dataops_app` | `pg-backbone-dataops-app.pw` |
| `dapier_migrate` | `pg-backbone-dapier-migrate.pw` |
| `dapier_app` | `pg-backbone-dapier-app.pw` |

Coolify has the PostgreSQL initialization credential and the two PgBouncer environment variables `PGB_DATAOPS_PASSWORD` and `PGB_DAPIER_PASSWORD`. PgBouncer renders its user list into private files on a container tmpfs at startup. When rotating an app password, coordinate the PostgreSQL role password, operator secret file, PgBouncer environment and redeploy, and the consuming app secret.

## Changing settings and verifying

- PostgreSQL settings are versioned as `PG_CONFIG` in [provision-pg-backbone.py](../scripts/provision-pg-backbone.py). Update the PostgreSQL resource’s custom PostgreSQL configuration in Coolify, or PATCH `/api/v1/databases/q79qtqylw3m34fvmyjjt7lpr` with the full base64-encoded `postgres_conf`. Preserve the resource’s 8 GiB and 4 CPU limits and `custom_docker_run_options=--shm-size=2g`. Restart only this resource in its maintenance window for settings that require it. Coolify renders the file at `/etc/postgresql/postgresql.conf` in the container.
- PgBouncer’s source Compose is versioned as `pool_compose()` in the same script. Edit the service's **Docker Compose** in Coolify, or PATCH `/api/v1/services/j0xnuotbatfzdugkprzp2cxj` with the full base64-encoded `docker_compose_raw`. Redeploy the PgBouncer service and recheck both database paths.
- Run `scripts/check-pg-backbone.py` from RMTHZ with the Coolify API tunnel and the password files above. Run inside a registered Codex session or set `AGENT_SESSION_ID` to the current registered Hub session ID for its disposable Docker client. The check takes about 30 seconds for the paired statement-timeout probes, plus setup.
- PostgreSQL archives WAL with an atomic temporary copy, file and directory sync, and a byte comparison if the final segment already exists. The spool is `$PGDATA/wal_spool` within the data volume, owned by postgres with mode 0700. Check `pg_stat_archiver`, the spool size and the backup worker’s shipper. Report spool growth above 1 GiB to the track lead.

## Adding a small app to pg-shared

Use `scripts/provision-app-db.sh <app>` to preview, then `--apply` to create the app database and roles on the existing pg-shared. The helper uses the same ownership, default privileges and role timeouts. Its per-app secrets follow `pg-shared-<app>-migrate.pw` and `pg-shared-<app>-app.pw`. An app can migrate through its owner role and use a separate DML login for traffic. The helper was exercised on a disposable PostgreSQL 16.15 instance.

Enroll the app database in both logical backup schedules.

1. Append its name to the space-separated `PG_SHARED_DBS` in contabo-b's `/etc/coolify-pg-dump.env` and update the versioned example to reflect the rollout. This drives the daily host dump and downstream Storagebox dump mirror.
2. Append its name to the comma-separated `databases_to_backup` of the enabled pg-shared Coolify schedule `rtrym7uzkkbfxkpz84wst0ht`. The current schedule has `dump_all=false`.
3. Check that the first successful files appear in the independent copy and include the new database in the logical restore drill coverage. Cluster-level base backups and WAL archiving already cover the whole instance and use no per-database enrollment list.
