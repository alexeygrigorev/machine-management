#!/usr/bin/env python3
"""Create or resume the two Coolify resources for the PostgreSQL backbone."""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import stat
import subprocess
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

SECRETS = Path.home() / ".secrets"
ADMIN_PASSWORD = SECRETS / "pg-backbone-pgadmin.pw"
SCOPE = {
    "project_uuid": "jiayjv9m9koroe8wt4b4ykhx",
    "environment_name": "production",
    "server_uuid": "5dn3ejiqwkmvcwvf08drxarq",
    "destination_uuid": "5daaeeunpkuxtyv6l8tw3yqs",
}
PG_IMAGE = "postgres:16.15"
POOL_IMAGE = "move02918638@sha256:488422e38cff912895d0d65d8963fcd306e6ac589a724398b6eb8e294e94d624"
READY = Path(__file__).resolve().parents[1] / "PG-BACKBONE-READY.txt"
SPOOL = "/var/lib/postgresql/data/wal_spool"
ARCHIVE = (
    f"umask 077; mkdir -p {SPOOL} && "
    f"if test -f {SPOOL}/%f; then cmp -s %p {SPOOL}/%f; "
    f"else cp %p {SPOOL}/.%f.tmp && sync -d {SPOOL}/.%f.tmp && "
    f"mv {SPOOL}/.%f.tmp {SPOOL}/%f; fi && sync {SPOOL}"
)
PG_CONFIG = {
    "listen_addresses": "*",
    "shared_buffers": "2GB",
    "effective_cache_size": "6GB",
    "max_connections": "150",
    "max_wal_size": "4GB",
    "temp_file_limit": "5GB",
    "idle_in_transaction_session_timeout": "60s",
    "log_min_duration_statement": "1s",
    "password_encryption": "scram-sha-256",
    "wal_level": "replica",
    "archive_timeout": "60s",
    "archive_mode": "on",
    "archive_command": ARCHIVE,
}
DATABASES = ("dataops", "dapier")


def api(path, method="GET", body=None):
    token = (SECRETS / "coolify-api-169.58.119.163.token").read_text().strip()
    url = os.environ.get("COOLIFY_URL", "http://127.0.0.1:18000")
    request = Request(
        f"{url}/api/v1/{path}",
        data=json.dumps(body).encode() if body is not None else None,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    try:
        with urlopen(request, timeout=30) as response:
            return json.load(response)
    except HTTPError as error:
        # Coolify responses can echo the request payload.
        raise SystemExit(f"Coolify {method} {path}: HTTP {error.code}") from None


def host(*args, input_text=None, check=True):
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "contabo-b", shlex.join(args)],
        input=input_text, text=True, capture_output=True, check=check, timeout=55,
    )


def password(path, create=False):
    if create:
        try:
            fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            pass
        else:
            with os.fdopen(fd, "w") as file:
                file.write(secrets.token_hex(32) + "\n")
    if stat.S_IMODE(path.stat().st_mode) != 0o600:
        raise SystemExit(f"Expected mode 0600 for {path.name}")
    value = path.read_text().strip()
    if not re.fullmatch(r"[a-f0-9]{64}", value):
        raise SystemExit(f"Invalid managed password file {path.name}")
    return value


def find(kind, name):
    matches = [item for item in api(kind) if item["name"] == name]
    if len(matches) > 1:
        raise SystemExit(f"Ambiguous Coolify resource name: {name}")
    if matches:
        uuid = matches[0]["uuid"]
        if not re.fullmatch(r"[a-z0-9]{24}", uuid):
            raise SystemExit("Unexpected Coolify resource identifier")
        return uuid
    return None


def inspect(container, format_string):
    return host("sudo", "-n", "docker", "inspect", "-f", format_string,
                container, check=False)


def wait_healthy(container):
    for _ in range(60):
        result = inspect(container, "{{if .State.Health}}{{.State.Health.Status}}{{end}}")
        if result.returncode == 0 and result.stdout.strip() == "healthy":
            return
        time.sleep(2)
    raise SystemExit(f"Container did not become healthy: {container}")


def configure_shm(uuid):
    # Coolify 4.4.7 accepts this field in the UI but omits it from the API.
    command = (
        f'$db = App\\Models\\StandalonePostgresql::where("uuid", "{uuid}")'
        '->where("name", "pg-backbone")->sole(); '
        '$db->custom_docker_run_options = "--shm-size=2g"; $db->save(); '
        'echo $db->fresh()->custom_docker_run_options;'
    )
    result = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "contabo-ci-2", shlex.join(
            ["sudo", "-n", "docker", "exec", "coolify", "php", "artisan",
             "tinker", "--execute", command]
        )], text=True, capture_output=True, timeout=30,
    )
    if result.returncode or "--shm-size=2g" not in result.stdout:
        raise SystemExit("Could not save pg-backbone shared-memory option")


def encoded(text):
    return base64.b64encode(text.encode()).decode()


def database():
    config = "".join(f"{key} = '{value}'\n" for key, value in PG_CONFIG.items())
    uuid = find("databases", "pg-backbone")
    if uuid is None:
        response = api("databases/postgresql", "POST", {
            **SCOPE, "name": "pg-backbone", "image": PG_IMAGE,
            "postgres_user": "pgadmin", "postgres_password": password(ADMIN_PASSWORD, create=True),
            "postgres_db": "postgres", "postgres_initdb_args": "--auth-host=scram-sha-256 --auth-local=trust",
            "postgres_conf": encoded(config), "limits_memory": "8g", "limits_cpus": "4",
            "is_public": False, "instant_deploy": False,
        })
        uuid = response["uuid"]
    if not re.fullmatch(r"[a-z0-9]{24}", uuid):
        raise SystemExit("Unexpected PostgreSQL resource identifier")
    if inspect(uuid, "{{.State.Running}}").stdout.strip() != "true":
        api(f"databases/{uuid}", "PATCH", {"postgres_conf": encoded(config)})
        configure_shm(uuid)
        api(f"databases/{uuid}/start", "POST")
    wait_healthy(uuid)
    host("sudo", "-n", "docker", "exec", "-u", "postgres", uuid,
         "mkdir", "-p", "-m", "0700", SPOOL)
    READY.write_text(f"container={uuid}\nuuid={uuid}\n")
    print(f"PostgreSQL container and Coolify UUID: {uuid}", flush=True)
    return uuid


def restrict_maintenance_databases(uuid):
    # App roles should only connect to their own database on this instance.
    # Leave existing installations (including pg-shared) out of this change.
    sql = """
SELECT format('REVOKE CONNECT, TEMPORARY ON DATABASE %I FROM PUBLIC', datname)
FROM pg_database
WHERE datname IN ('postgres', 'template1')
  AND EXISTS (
    SELECT FROM aclexplode(coalesce(datacl, acldefault('d', datdba)))
    WHERE grantee = 0 AND privilege_type IN ('CONNECT', 'TEMPORARY')
  )
\\gexec
"""
    host("sudo", "-n", "docker", "exec", "-i", uuid, "psql", "-Xq",
         "-v", "ON_ERROR_STOP=1", "-U", "pgadmin", "-d", "postgres",
         input_text=sql)


def pool_compose(postgres_uuid):
    # Match the website pooler's startup pattern: render the auth file at
    # startup with umask 077, then exec PgBouncer as the image's postgres user.
    # Compose's double dollars defer expansion until the container starts.
    start = f"""umask 077
mkdir -p /tmp/pgb
printf '"dataops_app" "%s"\\n"dapier_app" "%s"\\n' \
    "$$PGB_DATAOPS_PASSWORD" "$$PGB_DAPIER_PASSWORD" > /tmp/pgb/users.txt
cat > /tmp/pgb/pgbouncer.ini <<'INI'
[databases]
dataops = host={postgres_uuid} port=5432 dbname=dataops
dapier = host={postgres_uuid} port=5432 dbname=dapier
[pgbouncer]
listen_addr = *
listen_port = 6432
unix_socket_dir =
auth_type = hba
auth_hba_file = /tmp/pgb/pg_hba.conf
auth_file = /tmp/pgb/users.txt
pool_mode = transaction
default_pool_size = 20
max_client_conn = 500
query_wait_timeout = 30
server_connect_timeout = 5
INI
cat > /tmp/pgb/pg_hba.conf <<'HBA'
host dataops dataops_app 0.0.0.0/0 scram-sha-256
host dataops dataops_app ::/0 scram-sha-256
host dapier dapier_app 0.0.0.0/0 scram-sha-256
host dapier dapier_app ::/0 scram-sha-256
HBA
exec pgbouncer /tmp/pgb/pgbouncer.ini
"""
    health = " && ".join(
        f'PGPASSWORD="$$PGB_{db.upper()}_PASSWORD" PGCONNECT_TIMEOUT=3 '
        f'psql -Xw -h 127.0.0.1 -p 6432 -U {db}_app -d {db} -Atc "SELECT 1" >/dev/null'
        for db in DATABASES
    )
    return {
        "services": {
            "pgbouncer-backbone": {
                "image": POOL_IMAGE,
                "pull_policy": "never",
                "entrypoint": ["/bin/sh", "-eu", "-c", start],
                "environment": {
                    f"PGB_{db.upper()}_PASSWORD": "${PGB_" + db.upper() + "_PASSWORD}"
                    for db in DATABASES
                },
                "healthcheck": {
                    "test": ["CMD-SHELL", health], "interval": "30s",
                    "timeout": "8s", "retries": 3, "start_period": "10s",
                },
                "tmpfs": ["/tmp"],
                "ulimits": {"nofile": {"soft": 4096, "hard": 4096}},
                "networks": {"coolify": {"aliases": ["pgbouncer-backbone"]}},
            },
        },
        "networks": {"coolify": {"external": True}},
    }


def pooler(postgres_uuid):
    name = "pgbouncer-backbone"
    uuid = find("services", name)
    if uuid is None:
        uuid = api("services", "POST", {
            **SCOPE, "name": name, "instant_deploy": False,
            "docker_compose_raw": encoded(json.dumps(pool_compose(postgres_uuid))),
        })["uuid"]
    if not re.fullmatch(r"[a-z0-9]{24}", uuid):
        raise SystemExit("Unexpected PgBouncer resource identifier")
    container = f"{name}-{uuid}"
    if inspect(container, "{{.State.Running}}").stdout.strip() != "true":
        api(f"services/{uuid}/envs/bulk", "PATCH", {"data": [
            {
                "key": f"PGB_{db.upper()}_PASSWORD", "is_literal": True,
                "value": password(SECRETS / f"pg-backbone-{db}-app.pw"),
            }
            for db in DATABASES
        ]})
        api(f"services/{uuid}/start", "POST")
    wait_healthy(container)
    print(f"PgBouncer container: {container}; Coolify UUID: {uuid}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database-only", action="store_true")
    args = parser.parse_args()
    uuid = database()
    if args.database_only:
        return
    restrict_maintenance_databases(uuid)
    for db in DATABASES:
        subprocess.run(
            [Path(__file__).with_name("provision-app-db.sh"), db, "--apply"],
            env={**os.environ, "PG_PROVISION_CONTAINER": uuid,
                 "PG_PROVISION_SECRET_STEM": "pg-backbone", "PG_PROVISION_ADMIN": "pgadmin",
                 "PG_PROVISION_SSH_HOST": "contabo-b", "PG_PROVISION_SECRET_DIR": str(SECRETS)},
            check=True,
        )
    pooler(uuid)


if __name__ == "__main__":
    main()
