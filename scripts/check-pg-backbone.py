#!/usr/bin/env python3
"""Verify the live PostgreSQL backbone from a disposable Coolify-network client."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import runpy
import subprocess
import time
from uuid import uuid4

provision = runpy.run_path(str(Path(__file__).with_name("provision-pg-backbone.py")))
api = provision["api"]
host = provision["host"]
inspect = provision["inspect"]
find = provision["find"]
password = provision["password"]
databases = provision["DATABASES"]
pool_alias = "pgbouncer-backbone"
db_uuid = find("databases", "pg-backbone")
pool_uuid = find("services", pool_alias)
pool_container = f"{pool_alias}-{pool_uuid}"
required_settings = {
    # SHOW uses PostgreSQL's canonical units for several values.
    **provision["PG_CONFIG"], "server_version_num": "160015",
    "idle_in_transaction_session_timeout": "1min", "archive_timeout": "1min",
}
del required_settings["listen_addresses"]


def require(condition, description):
    if not condition:
        raise SystemExit(f"FAIL {description}")
    print(f"PASS {description}", flush=True)


def docker(*args, **kwargs):
    return host("sudo", "-n", "docker", *args, **kwargs)


def admin(db, sql):
    return docker(
        "exec", db_uuid, "psql", "-XAtwq", "-v", "ON_ERROR_STOP=1",
        "-U", "pgadmin", "-d", db, "-c", sql,
    ).stdout.strip()


def client(container, hostname, port, db, role, credential, sql):
    # The password travels on stdin. The shell reads it before exec and sends
    # SQL from a separate argument, so the password stays out of argv and output.
    return docker(
        "exec", "-i", "-e", "LC_ALL=C", "-e", "PGCONNECT_TIMEOUT=5", container,
        "sh", "-ec", 'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql "$@"',
        "psql", "-XAtwq", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
        "-h", hostname, "-p", str(port), "-U", role, "-d", db, "-c", sql,
        input_text=f"{credential}\n", check=False,
    )


def resource_checks():
    for path in (f"databases/{db_uuid}", f"services/{pool_uuid}"):
        status = api(path)
        require(status["status"] == "running:healthy", f"Coolify {status['name']} {status['status']}")
        require(not status.get("is_public") and not status.get("public_port"),
                f"{status['name']} has no Coolify public port")

    for container in (db_uuid, pool_container):
        bindings = json.loads(inspect(container, "{{json .HostConfig.PortBindings}}").stdout)
        actual = json.loads(inspect(container, "{{json .NetworkSettings.Ports}}").stdout)
        network = inspect(container, "{{.HostConfig.NetworkMode}}").stdout.strip()
        require(not bindings and not any((actual or {}).values()) and network != "host",
                f"{container} has no Docker host-port binding")
    listeners = host("sudo", "-n", "ss", "-H", "-ltn",
                     "( sport = :5432 or sport = :6432 )").stdout.strip()
    if listeners:
        legacy = json.loads(inspect("pg-shared-wg-bridge", "{{json .HostConfig.PortBindings}}").stdout)
        known = {
            f"{item['HostIp']}:{item['HostPort']}"
            for entries in legacy.values() for item in entries
        }
        require(all(line.split()[3] in known for line in listeners.splitlines()),
                f"only existing pg-shared WireGuard listener: {', '.join(known)}")
    else:
        require(True, "no host listener on TCP 5432 or 6432")

    limits = inspect(db_uuid, "{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.HostConfig.ShmSize}}")
    require(limits.stdout.strip() == "8589934592 4000000000 2147483648",
            f"Docker memory/nanocpus/shm {limits.stdout.strip()}")
    pool_image = inspect(pool_container, "{{.Config.Image}}").stdout.strip()
    require(pool_image == provision["POOL_IMAGE"], f"PgBouncer image {pool_image}")
    configuration = docker("exec", pool_container, "cat", "/tmp/pgb/pgbouncer.ini").stdout
    for line in ("pool_mode = transaction", "default_pool_size = 20",
                 "max_client_conn = 500", "query_wait_timeout = 30", "auth_type = hba",
                 *(f"{db} = host={db_uuid} port=5432 dbname={db}" for db in databases)):
        require(line in configuration.splitlines(), line)
    hba = docker("exec", pool_container, "cat", "/tmp/pgb/pg_hba.conf").stdout
    require(set(hba.splitlines()) == {
        f"host {db} {db}_app {network} scram-sha-256"
        for db in databases for network in ("0.0.0.0/0", "::/0")
    }, "PgBouncer requires SCRAM and maps each app role to its own database")

    live_settings = admin("postgres", ";".join(f"SHOW {key}" for key in required_settings))
    for (key, expected), actual in zip(required_settings.items(), live_settings.splitlines(), strict=True):
        require(actual == expected, f"{key}={actual}")
    version = admin("postgres", "SHOW server_version")
    print(f"PostgreSQL {version}")
    spool = provision["SPOOL"]
    spool_mode = docker("exec", db_uuid, "stat", "-c", "%a:%U", spool).stdout.strip()
    require(spool_mode == "700:postgres", f"WAL spool mode/owner {spool_mode}")
    stats = admin("postgres", "SELECT archived_count, failed_count FROM pg_stat_archiver")
    archived, failed = map(int, stats.split("|"))
    require(archived > 0 and failed == 0, f"pg_stat_archiver archived={archived} failed={failed}")
    spool_bytes = int(docker("exec", db_uuid, "du", "-sb", spool).stdout.split()[0])
    require(spool_bytes <= 1024 ** 3, f"WAL spool {spool_bytes} bytes (1 GiB threshold)")


def application_checks(container, db, other):
    app_role, owner, migrate = (f"{db}_{suffix}" for suffix in ("app", "owner", "migrate"))
    app_password, migrate_password = (
        password(provision["SECRETS"] / f"pg-backbone-{db}-{role}.pw")
        for role in ("app", "migrate")
    )

    def pooled(sql, target=db):
        return client(container, pool_alias, 6432, target, app_role, app_password, sql)

    identity = (
        "SELECT current_database(), session_user, current_user, "
        "current_setting('statement_timeout'), current_setting('lock_timeout')"
    )
    result = pooled(identity)
    expected = f"{db}|{app_role}|{app_role}|30s|5s"
    require(result.returncode == 0 and result.stdout.strip() == expected, f"pooled {expected}")

    result = client(container, db_uuid, 5432, db, migrate, migrate_password, identity)
    expected = f"{db}|{migrate}|{owner}|15min|5s"
    require(result.returncode == 0 and result.stdout.strip() == expected, f"direct {expected}")

    probe = f"backbone_check_{uuid4().hex}"
    for ddl in (f"CREATE TABLE app.{probe}(id int)", f"CREATE TABLE public.{probe}(id int)",
                f"CREATE TEMP TABLE {probe}(id int)"):
        result = pooled(f"BEGIN; {ddl}; ROLLBACK")
        require(result.returncode != 0 and "42501" in result.stderr, f"{app_role} denied {ddl.split('(')[0]}")

    result = pooled("SELECT 1", target=other)
    require(result.returncode != 0 and "no authentication method is found" in result.stderr,
            f"PgBouncer denies {app_role} → {other}")
    for role, credential in ((app_role, app_password), (migrate, migrate_password)):
        result = client(container, db_uuid, 5432, other, role, credential, "SELECT 1")
        require(result.returncode != 0 and f'permission denied for database "{other}"' in result.stderr
                and "does not have CONNECT privilege" in result.stderr,
                f"PostgreSQL denies {role} → {other}")

    roles = admin(db, f"""
        SELECT count(*) = 3 AND bool_and(
            NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
            AND rolcanlogin = (rolname <> '{owner}')
            AND (rolname <> '{app_role}' OR rolconnlimit = 60)
            AND (rolname = '{owner}' OR rolpassword LIKE 'SCRAM-SHA-256%')
        ) AND pg_has_role('{migrate}', '{owner}', 'MEMBER')
        AND NOT pg_has_role('{app_role}', '{owner}', 'MEMBER')
        FROM pg_authid WHERE rolname IN ('{owner}', '{migrate}', '{app_role}')
    """)
    require(roles == "t", f"{db} least-privilege roles, SCRAM and app connection limit 60")
    ownership = admin(db, f"""
        SELECT pg_get_userbyid(datdba) = '{owner}'
            AND (SELECT pg_get_userbyid(nspowner) = '{owner}' FROM pg_namespace WHERE nspname = 'app')
            AND NOT has_schema_privilege('{app_role}', 'public', 'CREATE')
            AND NOT has_database_privilege('{app_role}', '{db}', 'TEMP')
            AND NOT has_database_privilege('{app_role}', 'postgres', 'CONNECT')
            AND NOT has_database_privilege('{app_role}', 'template1', 'CONNECT')
        FROM pg_database WHERE datname = current_database()
    """)
    require(ownership == "t", f"{db} database and app schema owned by {owner}; maintenance databases denied")
    # Keep the fixture and its writes in a single rolled-back transaction. The
    # app has already authenticated through the pooler above.
    rows = admin(db, f"""
        BEGIN;
        SET LOCAL ROLE {owner};
        CREATE TABLE app.{probe} (id bigint GENERATED ALWAYS AS IDENTITY, value int);
        SET LOCAL ROLE {app_role};
        INSERT INTO app.{probe} (value) VALUES (10);
        UPDATE app.{probe} SET value = 20;
        SELECT value FROM app.{probe};
        DELETE FROM app.{probe};
        SELECT count(*) FROM app.{probe};
        ROLLBACK;
    """)
    require(rows == "20\n0", f"{db} owner-created table and sequence permit app DML")

    started = time.monotonic()
    result = pooled("SELECT pg_sleep(35)")
    elapsed = time.monotonic() - started
    require(result.returncode != 0 and "57014" in result.stderr
            and "statement timeout" in result.stderr and 29 <= elapsed < 35,
            f"{app_role} server statement_timeout fired ({elapsed:.1f}s, SQLSTATE 57014)")


def main():
    if not db_uuid or not pool_uuid:
        raise SystemExit("Backbone resources are missing")
    resource_checks()
    session = os.environ.get("CODEX_THREAD_ID") or os.environ.get("AGENT_SESSION_ID")
    if not session:
        raise SystemExit("Set AGENT_SESSION_ID to the registered Hub session ID")
    container = f"pg-backbone-check-{uuid4().hex[:12]}"
    try:
        docker("run", "--rm", "-d", "--name", container, "--label", f"agent.session={session}",
               "--network", "coolify", "--entrypoint", "sleep", provision["PG_IMAGE"], "240")
        with ThreadPoolExecutor(max_workers=2) as executor:
            checks = [executor.submit(application_checks, container, db, other)
                      for db, other in (databases, tuple(reversed(databases)))]
            for check in checks:
                check.result()
    finally:
        docker("stop", container, check=False)
        require(inspect(container, "{{.Id}}").returncode != 0, "disposable client removed")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError:
        raise SystemExit("A remote verification command failed") from None
