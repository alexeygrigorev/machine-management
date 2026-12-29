#!/usr/bin/env bash
# Provision an isolated small-app database from the operator host.
set -euo pipefail

exec python3 - "$0" "$@" <<'PY'
import argparse
import os
from pathlib import Path
import re
import secrets
import shlex
import stat
import subprocess
import sys

script = Path(sys.argv.pop(1))
parser = argparse.ArgumentParser(prog=script.name)
parser.add_argument("app")
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--dry-run", action="store_true", help="show the plan (default)")
mode.add_argument("--apply", action="store_true", help="create the database and roles")
args = parser.parse_args()
app = args.app
if not re.fullmatch(r"[a-z][a-z0-9_]{0,54}", app) or app.startswith("pg_") or app in {
    "postgres", "template0", "template1"
}:
    parser.error("app must be a non-system PostgreSQL identifier (1–55 lowercase letters, digits or underscores)")

container = os.environ.get("PG_PROVISION_CONTAINER", "ekm57uezdngrrscn0aqzidr8")
prefix = os.environ.get("PG_PROVISION_SECRET_STEM", "pg-shared")
admin = os.environ.get("PG_PROVISION_ADMIN", "pgadmin")
remote = os.environ.get("PG_PROVISION_SSH_HOST", "contabo-b")
if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", container) or not re.fullmatch(r"[a-z0-9-]+", prefix):
    parser.error("invalid container name or secret prefix")
if not args.apply:
    print(f"DRY RUN container={container} database={app} roles={app}_owner,{app}_migrate,{app}_app")
    print(f"Secrets: {prefix}-{app}-migrate.pw and {prefix}-{app}-app.pw in ~/.secrets")
    print(f"Backup enrollment: add {app} to PG_SHARED_DBS and the Coolify databases_to_backup list.")
    sys.exit(0)

# Keep role-creation inputs out of the database logs on this admin connection.
command = [
    "docker", "exec", "-i", "-e", "LC_ALL=C", "-e",
    "PGOPTIONS=-c log_statement=none -c log_duration=off -c log_min_error_statement=panic "
    "-c log_min_duration_statement=-1 -c log_min_duration_sample=-1 "
    "-c log_transaction_sample_rate=0 -c password_encryption=scram-sha-256",
    container, "psql", "-XqAt", "-U", admin, "-d", "postgres",
    "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=terse", "-v", f"db={app}",
]
if remote:
    command = ["ssh", "-o", "BatchMode=yes", "--", remote, shlex.join(["sudo", "-n", *command])]

secret_dir = Path(os.environ.get("PG_PROVISION_SECRET_DIR", Path.home() / ".secrets"))
secret_dir.mkdir(mode=0o700, exist_ok=True)
inputs = []
for role in ("migrate", "app"):
    path = secret_dir / f"{prefix}-{app}-{role}.pw"
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        pass
    else:
        with os.fdopen(fd, "w") as file:
            file.write(secrets.token_hex(32) + "\n")
    value = path.read_text().strip()
    if stat.S_IMODE(path.stat().st_mode) != 0o600 or not re.fullmatch(r"[a-f0-9]{64}", value):
        sys.exit(f"Invalid managed secret file {path.name}")
    inputs.append(f"\\set {role}_password {value}\n")

result = subprocess.run(
    command, input="".join(inputs) + script.with_name("provision-app-db.sql").read_text(),
    text=True, capture_output=True,
)
if result.returncode:
    # SQL/connection errors are kept out of stdout in case they quote input.
    sys.exit(f"Provisioning failed for {app} (psql status {result.returncode})")
print(result.stdout.strip())
PY
