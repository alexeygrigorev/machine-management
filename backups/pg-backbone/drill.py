#!/usr/bin/env python3
"""Exercise both Storagebox restore paths from RMTHZ, with isolated targets."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess as sp
import tempfile
import time
import uuid

import backup

HERE = Path(__file__).resolve().parent
IMAGE = "postgres:16.15"
DATABASE = "restore_drill"
ROLE = "restore_drill_owner"
SQL = """
SET ROLE restore_drill_owner;
CREATE TABLE accounts (id integer PRIMARY KEY, label text NOT NULL);
CREATE TABLE events (
    id integer PRIMARY KEY,
    account_id integer NOT NULL REFERENCES accounts(id),
    payload bytea NOT NULL,
    amount numeric(14,3) NOT NULL,
    details jsonb NOT NULL,
    seen_at timestamptz NOT NULL
);
CREATE INDEX events_account_idx ON events(account_id, seen_at);
CREATE TABLE markers (id integer PRIMARY KEY, note text NOT NULL);
INSERT INTO accounts SELECT i, 'account-' || i FROM generate_series(1,500) i;
INSERT INTO events
SELECT i, 1 + i % 500,
       public.gen_random_bytes(1024) || public.gen_random_bytes(1024) ||
       public.gen_random_bytes(1024) || public.gen_random_bytes(1024) ||
       public.gen_random_bytes(1024) || public.gen_random_bytes(1024) ||
       public.gen_random_bytes(1024) || public.gen_random_bytes(1024),
       i * 0.123, jsonb_build_object('event', i, 'valid', i % 2 = 0),
       '2026-12-01 00:00:00+00'::timestamptz + i * interval '1 second'
FROM generate_series(1,23000) i;
"""
QUERIES = {
    "accounts": "SELECT id, label FROM accounts ORDER BY id",
    "events": ("SELECT id, account_id, encode(sha256(payload),'hex'), amount, details, seen_at "
               "FROM events ORDER BY id"),
    "markers": "SELECT id, note FROM markers ORDER BY id",
}
ARCHIVE_COMMAND = (
    "umask 077; mkdir -p wal_spool && "
    "if test -f wal_spool/%f; then cmp %p wal_spool/%f; else "
    "cp %p wal_spool/.%f.tmp && sync -d wal_spool/.%f.tmp && "
    "mv wal_spool/.%f.tmp wal_spool/%f && sync wal_spool; fi"
)


def run(*cmd, **kwargs):
    return sp.run(cmd, check=True, **kwargs)


def output(*cmd):
    return sp.check_output(cmd, text=True).strip()


def db(container, user, name, statement, source_prefix=()):
    command = ["docker", "exec", container, "psql", "-XAtw",
               "-v", "ON_ERROR_STOP=1", "-U", user, "-d", name, "-c", statement]
    return output(*source_prefix, shlex.join(command)) if source_prefix else output(*command)


def wait_ready(container, user, require_promoted=False):
    for _ in range(90):
        if sp.run(["docker", "exec", container, "pg_isready", "-U", user, "-d", "postgres"],
                  stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode == 0:
            try:
                query = "SELECT NOT pg_is_in_recovery()" if require_promoted else "SELECT true"
                if db(container, user, "postgres", query) == "t":
                    return
            except sp.CalledProcessError:
                pass
        if sp.run(["docker", "inspect", "-f", "{{.State.Running}}", container],
                  stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode:
            raise RuntimeError(f"{container} exited during startup")
        time.sleep(1)
    raise RuntimeError(f"{container} failed to become ready")


@contextlib.contextmanager
def postgres(label, name, *options, mounts=(), log_path=None):
    command = ["docker", "run", "--rm", "--network", "none", "--label",
               f"agent.session={label}", "--name", name,
               "-e", "POSTGRES_HOST_AUTH_METHOD=trust"]
    for source, target in mounts:
        command.extend(["-v", f"{source}:{target}"])
    process = None
    try:
        if log_path is None:
            run(*command, "-d", IMAGE, *options, stdout=sp.DEVNULL)
        else:
            with log_path.open("wb") as stream:
                process = sp.Popen([*command, IMAGE, *options], stdout=stream, stderr=sp.STDOUT)
            for _ in range(50):
                if process.poll() is not None:
                    raise RuntimeError(f"{name} exited with status {process.returncode}")
                if sp.run(["docker", "inspect", name], stdout=sp.DEVNULL,
                          stderr=sp.DEVNULL).returncode == 0:
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError(f"{name} did not start")
        yield name
    except Exception:
        if log_path is not None and log_path.exists():
            print("\n".join(log_path.read_text().splitlines()[-30:]), flush=True)
        raise
    finally:
        if sp.run(["docker", "inspect", name], stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode == 0:
            sp.run(["docker", "stop", "-t", "5", name], stdout=sp.DEVNULL)
        if process is not None:
            try:
                process.wait(timeout=10)
            except sp.TimeoutExpired:
                process.kill()
                process.wait()
        for _ in range(10):
            remaining = output("docker", "ps", "-aq", "--filter", f"name=^/{name}$")
            if not remaining:
                break
            time.sleep(0.5)
        if remaining:
            raise RuntimeError(f"container remains: {name}")
        print(f"CLEANUP container={name} absent", flush=True)


def census(query):
    results = {}
    for table, rows in QUERIES.items():
        count = query(f"SELECT count(*) FROM {table}")
        content = query(f"SET TIME ZONE 'UTC'; COPY ({rows}) TO STDOUT WITH (FORMAT csv)")
        results[table] = (count, backup.hashlib.sha256(content.encode()).hexdigest())
    return results


def compare(name, expected, actual, start):
    if actual != expected:
        raise RuntimeError(f"{name} census mismatch: expected={expected!r}, actual={actual!r}")
    for table, (count, digest) in actual.items():
        print(f"{name} {table} rows={count} ordered_sha256={digest}", flush=True)
    print(f"{name} PASS wall_seconds={time.monotonic() - start:.2f}", flush=True)


def artifact(root, kind, before, prefix=""):
    for _ in range(45):
        matches = [
            (path, info) for path, info in backup.entries(root, kind)
            if path.name not in before and path.name.startswith(prefix)
        ]
        if matches:
            break
        time.sleep(2)
    if len(matches) != 1:
        raise RuntimeError(f"expected exactly one new {kind} artifact, found {len(matches)}")
    path, info = matches[0]
    print(f"STORAGEBOX {path / backup.FILENAMES[kind]} sha256={info['sha256']}", flush=True)
    return path, info


def restore_dump(label, name, dump, expected):
    start = time.monotonic()
    with postgres(label, name) as container:
        wait_ready(container, "postgres")
        db(container, "postgres", "postgres", "CREATE DATABASE restore_drill")
        with dump.open("rb") as stream:
            run("docker", "exec", "-i", container, "pg_restore", "-U", "postgres", "-d", DATABASE,
                "--exit-on-error", "--no-owner", "--no-acl", stdin=stream)
        compare("DUMP", expected, census(lambda sql: db(container, "postgres", DATABASE, sql)), start)


def restore_pitr(label, name, work, base, wal, restore_time, expected, user, settings):
    started = time.monotonic()
    cluster, archive = work / "cluster", work / "replay-wal"
    cluster.mkdir()
    archive.mkdir()
    run("tar", "--extract", "--gzip", "--no-same-owner", "--file", base, "--directory", cluster)
    for path, info in wal:
        saved = path / backup.FILENAMES["wal"]
        copy = archive / (path.name + ".gz")
        shutil.copyfile(saved, copy)
        if backup.digest(copy) != info["sha256"]:
            raise RuntimeError(f"bad archive checksum: {saved}")
        copy.chmod(0o600)
    config = cluster / "postgresql.auto.conf"
    config.write_text(
        "restore_command = 'test -f /replay-wal/%f.gz && gzip -dc /replay-wal/%f.gz > %p'\n"
        f"recovery_target_time = '{restore_time}'\n"
        "recovery_target_action = 'promote'\nrecovery_target_timeline = 'current'\n"
    )
    (cluster / "drill-hba.conf").write_text("local all all trust\n")
    (cluster / "recovery.signal").touch()
    run("sudo", "-n", "chown", "-R", "999:999", cluster, archive)
    server_params = [part for setting in settings for part in ("-c", setting)]
    with postgres(label, name, "postgres", "-c", "config_file=/dev/null", *server_params,
                  "-c", "hba_file=/var/lib/postgresql/data/drill-hba.conf",
                  "-c", "listen_addresses=", "-c", "archive_mode=off",
                  mounts=[(cluster, "/var/lib/postgresql/data"), (archive, "/replay-wal:ro")],
                  log_path=work / "pitr.log") as container:
        wait_ready(container, user, require_promoted=True)
        logs = (work / "pitr.log").read_text()
        used = set(re.findall(r'restored log file "([0-9A-F]{24})"', logs))
        if not used:
            raise RuntimeError("PITR consumed no Storagebox WAL")
        for path, info in wal:
            if path.name in used:
                print(f"STORAGEBOX {path / backup.FILENAMES['wal']} sha256={info['sha256']}", flush=True)
        for line in logs.splitlines():
            if "recovery stopping before commit" in line or "archive recovery complete" in line:
                print(line, flush=True)
        query = lambda sql: db(container, user, DATABASE, sql)
        print("PITR markers=" + query("SELECT string_agg(note, ',' ORDER BY id) FROM markers"), flush=True)
        compare("PITR", expected, census(query), started)


def drill(args, work, source, user, config, archive, tag):
    live = args.live
    prefix = ("ssh", "-oBatchMode=yes", "contabo-b", "sudo", "-n") if live else ()
    src = lambda name, sql: db(source, user, name, sql, prefix)
    if live:
        source_cli = [*prefix, backup.REMOTE_PROGRAM]
    else:
        source_cli = ["sudo", "-n", HERE / "backup.py", "--config", config]
    receive = [HERE / "backup.py", "--archive", archive]
    if not live:
        # The rehearsal outbox is root-owned. Keep the mounted Storagebox
        # operations as alexey, and elevate only the source-side protocol.
        receive += ["--state", work / "state", "--host", "local", "--config", config]
    before = {kind: {path.name for path, _ in backup.entries(archive, kind)}
              for kind in ("base", "dump")}
    if args.base:
        backup.validate("base", args.base)
        base = archive / "base" / args.base
        base_info = backup.metadata(base, "base")
        backup.recovery_settings(base_info.get("recovery_settings"))
        saved = base / backup.FILENAMES["base"]
        if backup.digest(saved) != base_info["sha256"]:
            raise RuntimeError(f"base archive checksum mismatch: {saved}")
        print(f"STORAGEBOX {saved} sha256={base_info['sha256']}", flush=True)
    have_role = have_db = False
    try:
        src("postgres", f"CREATE ROLE {ROLE} NOLOGIN")
        have_role = True
        src("postgres", f"CREATE DATABASE {DATABASE} OWNER {ROLE}")
        have_db = True
        src(DATABASE, "CREATE EXTENSION pgcrypto")
        src(DATABASE, SQL)
        print("SOURCE bytes=" + src(DATABASE, "SELECT pg_database_size(current_database())"), flush=True)
        if not args.base:
            run(*source_cli, "base", "--fast-checkpoint", "--drill")
            run(*receive, "pull", "base")
            base, base_info = artifact(archive, "base", before["base"], "drill-")
        settings = [f"{name}={value}" for name, value in
                    backup.recovery_settings(base_info.get("recovery_settings")).items()]
        print("STORAGEBOX recovery_settings=" + " ".join(settings), flush=True)

        src(DATABASE, "INSERT INTO markers VALUES (1,'before-target')")
        recovery_time = src(DATABASE, "SELECT clock_timestamp()")
        expected = census(lambda sql: src(DATABASE, sql))
        time.sleep(1)
        committed = time.monotonic()
        src(DATABASE, "INSERT INTO markers VALUES (2,'after-target')")
        expected_dump = census(lambda sql: src(DATABASE, sql))
        marker_wal = src(DATABASE, "SELECT pg_walfile_name(pg_current_wal_insert_lsn())")
        print(f"SOURCE target={recovery_time} later_marker_wal={marker_wal}", flush=True)

        # The live drill observes the jobs and archive_timeout. The rehearsal
        # drives the same ship/pull commands explicitly.
        deadline = committed + 300
        while not (archive / "wal" / marker_wal / "metadata.json").is_file():
            if time.monotonic() > deadline:
                raise RuntimeError(f"WAL {marker_wal} failed to arrive within 300 seconds")
            if not live:
                run(*source_cli, "ship")
                run(*receive, "pull", "wal")
            time.sleep(2)
        print(f"WAL later_commit_to_verified_offhost_seconds={time.monotonic() - committed:.2f}", flush=True)
        run(*source_cli, "dump", DATABASE)
        run(*receive, "pull", "dump")
        dump, _ = artifact(archive, "dump", before["dump"], DATABASE + "-")
        restore_dump(args.label, tag + "-dump", dump / backup.FILENAMES["dump"], expected_dump)
        wal = [(path, info) for path, info in backup.entries(archive, "wal")
               if re.fullmatch(backup.SEG, path.name) and base_info["start"] <= path.name <= marker_wal]
        restore_pitr(args.label, tag + "-pitr", work, base / backup.FILENAMES["base"],
                     wal, recovery_time, expected, user, settings)
    finally:
        if have_db:
            src("postgres", f"DROP DATABASE {DATABASE}")
        if have_role:
            src("postgres", f"DROP ROLE {ROLE}")
        if have_db:
            remaining = src("postgres", "SELECT count(*) FROM pg_database WHERE datname='restore_drill'")
            roles = src("postgres", "SELECT count(*) FROM pg_roles WHERE rolname='restore_drill_owner'")
            print(f"CLEANUP source_databases={remaining} source_roles={roles}", flush=True)
            if remaining != "0" or roles != "0":
                raise RuntimeError("source cleanup failed")
        if live:
            for kind, prefix in [("base", "drill-"), ("dump", "restore_drill-")]:
                for path, _ in backup.entries(archive, kind):
                    if path.name.startswith(prefix) and path.name not in before[kind]:
                        run(*source_cli, "discard-drill", kind, path.name)
                        shutil.rmtree(path)
                        print(f"CLEANUP archive={path} absent={not path.exists()}", flush=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--label", required=True)
    parser.add_argument("--live", metavar="CONTAINER")
    parser.add_argument("--base", metavar="ARCHIVED_BASE_NAME")
    args = parser.parse_args()
    if args.base and not args.live:
        parser.error("--base requires --live")
    if shutil.disk_usage("/data").free < 3 * 1024**3:
        raise RuntimeError("RMTHZ /data needs at least 3 GiB free")
    tag = "pg-backbone-drill-" + uuid.uuid4().hex[:8]
    mount = Path.home() / "storagebox"
    archive = mount / "backups" / ("pg-backbone" if args.live else tag)
    backup.check_mount(mount, archive)
    with tempfile.TemporaryDirectory(dir="/data", prefix=tag + "-") as folder:
        work = Path(folder)
        try:
            if args.live:
                drill(args, work, args.live, "pgadmin", None, archive, tag)
            else:
                config = work / "source.json"
                root = work / "source"
                root.mkdir()
                config.write_text(json.dumps(dict(container=tag, user="postgres", root=str(root),
                                                  reserve_gib=3)))
                with postgres(args.label, tag, "postgres", "-c", "archive_mode=on",
                              "-c", "archive_timeout=10s", "-c", "archive_command=" + ARCHIVE_COMMAND):
                    wait_ready(tag, "postgres")
                    drill(args, work, tag, "postgres", config, archive, tag)
        finally:
            # chown only this drill's private scratch tree so TemporaryDirectory
            # can remove paths written by postgres or the root-side shipper.
            run("sudo", "-n", "chown", "-R", f"{os.getuid()}:{os.getgid()}", work)
            if not args.live and archive.exists():
                shutil.rmtree(archive)
                print(f"CLEANUP rehearsal archive={archive} absent={not archive.exists()}", flush=True)
    print(f"CLEANUP scratch={folder} absent={not Path(folder).exists()}", flush=True)


if __name__ == "__main__":
    main()
