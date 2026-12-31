#!/usr/bin/env python3
"""The pg-backbone source outbox and verified off-host archive."""
import argparse
import contextlib
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

KINDS = ("wal", "dump", "base")
SEG = r"[0-9A-F]{24}"
WAL = re.compile(rf"(?:{SEG}|[0-9A-F]{{8}}\.history|{SEG}\.[0-9A-F]{{8}}\.backup)")
STAMP = r"[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}"
PATTERNS = {
    "wal": WAL,
    "dump": re.compile(rf"(dataops|dapier|restore_drill)-{STAMP}"),
    "base": re.compile(rf"(?:drill-)?{STAMP}"),
}
FILENAMES = {"wal": "segment.gz", "dump": "database.dump", "base": "cluster.tar.gz"}
SHA = re.compile(r"[0-9a-f]{64}")
RECOVERY_LIMITS = {
    "max_connections": 1,
    "max_locks_per_transaction": 10,
    "max_prepared_transactions": 0,
    "max_wal_senders": 0,
    "max_worker_processes": 0,
}
DAY = 86400
SOURCE = Path("/var/backups/pg-backbone")
CONFIG = Path("/etc/pg-backbone-backup.json")
REMOTE_PROGRAM = "/usr/local/sbin/pg-backbone-backup"


def log(message):
    print(time.strftime("%FT%TZ", time.gmtime()), message, flush=True)


def sync(path):
    with path.open("rb") as stream:
        os.fsync(stream.fileno())


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_json(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".json-", delete=False) as tmp:
        stage = Path(tmp.name)
        try:
            tmp.write(json.dumps(value).encode() + b"\n")
            tmp.flush()
            os.fsync(tmp.fileno())
            stage.replace(path)
            sync_dir(path.parent)
        finally:
            stage.unlink(missing_ok=True)


@contextlib.contextmanager
def track_wal_errors(marker):
    try:
        yield
    except AlreadyRunning:
        raise
    except Exception as error:
        atomic_json(marker, str(error))
        raise
    else:
        marker.unlink(missing_ok=True)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def validate(kind, name):
    if not PATTERNS[kind].fullmatch(name):
        raise ValueError(f"invalid {kind} name {name!r}")


def recovery_settings(settings):
    if not isinstance(settings, dict) or settings.keys() != RECOVERY_LIMITS.keys() | {"track_commit_timestamp"}:
        raise ValueError("base recovery settings are missing or contain unexpected keys")
    for name, minimum in RECOVERY_LIMITS.items():
        value = settings[name]
        if type(value) is not int or not minimum <= value <= 2147483647:
            raise ValueError(f"invalid base recovery setting {name}")
    if settings["track_commit_timestamp"] not in ("on", "off"):
        raise ValueError("invalid base recovery setting track_commit_timestamp")
    return settings


def roles_sql(text):
    if "CREATE ROLE" not in text or re.search(r"\bPASSWORD\s+(?!NULL\b)", text, re.IGNORECASE):
        raise ValueError("role definitions are empty or contain a password")
    return text


def metadata(path, kind):
    validate(kind, path.name)
    info = json.loads((path / "metadata.json").read_text())
    if (info["name"] != path.name or not SHA.fullmatch(info["sha256"])
            or type(info["created"]) is not int or info["created"] <= 0):
        raise ValueError(f"invalid metadata for {path}")
    if kind == "base" and not re.fullmatch(SEG, info["start"]):
        raise ValueError(f"invalid backup start for {path}")
    if kind == "base" and "recovery_settings" in info:
        recovery_settings(info["recovery_settings"])
    return info


def entries(root, kind, pending_only=False):
    directory = root / kind
    if not directory.exists():
        return []
    return [(path, metadata(path, kind)) for path in sorted(directory.iterdir())
            if not path.name.startswith(".") and
            (not pending_only or not (path / ".acked").exists())]


@contextlib.contextmanager
def lock(state, name):
    state.mkdir(parents=True, exist_ok=True)
    with (state / (name + ".lock")).open("a") as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise AlreadyRunning from error
        yield


class AlreadyRunning(Exception):
    pass


@contextlib.contextmanager
def staging(root, kind):
    directory = root / kind
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory, prefix=".stage-") as path:
        yield Path(path)


def publish(root, kind, stage, info):
    target = root / kind / info["name"]
    data = stage / FILENAMES[kind]
    sync(data)
    if digest(data) != info["sha256"]:
        raise ValueError(f"read-back checksum mismatch for {target}")
    atomic_json(stage / "metadata.json", info)
    stage.rename(target)
    sync_dir(target.parent)
    log(f"VERIFIED {target / FILENAMES[kind]} sha256={info['sha256']}")
    return target


def source_outbox(src, kind, stage, name, created, **extra):
    info = dict(name=name, created=created, sha256=digest(stage / FILENAMES[kind]), **extra)
    return publish(src.root, kind, stage, info)


def capture(*cmd):
    return sp.check_output(cmd, text=True, timeout=15).strip()


class Source:
    def __init__(self, path):
        settings = json.loads(path.read_text())
        self.root = Path(settings["root"])
        self.container = settings["container"]
        self.user = settings["user"]
        self.reserve = settings.get("reserve_gib", 12) * 1024**3
        self.bin = Path("/usr/lib/postgresql/16/bin")

    def connect(self):
        pid = int(capture("docker", "inspect", "-f",
                          "{{if .State.Running}}{{.State.Pid}}{{end}}", self.container))
        if pid < 2:
            raise ValueError("invalid postgres container PID")
        container_fs = Path(f"/proc/{pid}/root")
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("PG")}
        self.env.update(PGHOST=str(container_fs / "run/postgresql"), PGUSER=self.user,
                        PGPORT="5432", PGCONNECT_TIMEOUT="5", PGAPPNAME="pg-backbone-backup")
        if self.sql("SELECT pg_is_in_recovery()") != "f":
            raise ValueError("source is in recovery")
        return container_fs / self.sql("SHOW data_directory").lstrip("/")

    def sql(self, sql, db="postgres"):
        return sp.check_output([self.bin / "psql", "-XAtw", "-v", "ON_ERROR_STOP=1",
                                "-d", db, "-c", sql], env=self.env, text=True, timeout=15).strip()

    def space(self, extra=0):
        free = shutil.disk_usage(self.root).free
        if free < self.reserve + extra:
            raise ValueError(f"source disk reserve reached: free={free} reserve={self.reserve}")

    def recovery_settings(self):
        names = ", ".join(f"'{name}'" for name in (*RECOVERY_LIMITS, "track_commit_timestamp"))
        raw = self.sql(f"SELECT json_object_agg(name, setting) FROM pg_settings WHERE name IN ({names})")
        settings = json.loads(raw)
        for name in RECOVERY_LIMITS:
            settings[name] = int(settings[name])
        return recovery_settings(settings)

    def roles(self):
        """Role attributes and memberships as SQL, never password hashes.

        pg_dump leaves roles out, and row policies that name a missing role are
        lost on restore, so every logical dump carries them in its metadata.
        """
        text = sp.check_output([self.bin / "pg_dumpall", "-w", "--roles-only", "--no-role-passwords"],
                               env=self.env, text=True, timeout=30)
        return roles_sql(text)

    def client(self, command, *args, stdout=None):
        self.space()
        with sp.Popen(["nice", "-n", "10", "ionice", "-c", "2", "-n", "7",
                       command, *args], env=self.env, stdout=stdout) as process:
            try:
                while process.poll() is None:
                    self.space()
                    time.sleep(1)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=10)
                    except sp.TimeoutExpired:
                        process.kill()
            if process.returncode:
                raise ValueError(f"{Path(command).name} failed: exit {process.returncode}")


def spool_files(pgdata):
    return sorted(path for path in (pgdata / "wal_spool").iterdir()
                  if WAL.fullmatch(path.name))


def ship(src):
    pgdata = src.connect()
    with lock(src.root, "ship"):
        for spool in spool_files(pgdata):
            # Leave spare room for the second copy, and leave the spool untouched on failure.
            src.space(spool.stat().st_size)
            target = src.root / "wal" / spool.name
            if target.exists():
                info = metadata(target, "wal")
            else:
                with staging(src.root, "wal") as stage:
                    with spool.open("rb") as source, (stage / FILENAMES["wal"]).open("wb") as raw:
                        with gzip.GzipFile(filename="", mode="wb", fileobj=raw,
                                           compresslevel=1, mtime=0) as compressed:
                            shutil.copyfileobj(source, compressed)
                    source_outbox(src, "wal", stage, spool.name, int(spool.stat().st_mtime))
                info = metadata(target, "wal")
            saved = target / FILENAMES["wal"]
            with gzip.open(saved, "rb") as stream:
                raw_digest = hashlib.file_digest(stream, "sha256").hexdigest()
            if digest(saved) != info["sha256"] or raw_digest != digest(spool):
                raise ValueError(f"local WAL mismatch: {spool.name}")
            spool.unlink()
            sync_dir(spool.parent)


def backup(src, kind, databases, fast_checkpoint=False, drill=False):
    src.connect()
    with lock(src.root, "backup"):
        for db in databases if kind == "dump" else [None]:
            created = int(time.time())
            stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(created)) + "-" + os.urandom(3).hex()
            name = f"{db}-{stamp}" if db else f"drill-{stamp}" if drill else stamp
            validate(kind, name)
            with staging(src.root, kind) as stage:
                payload = stage / FILENAMES[kind]
                if db:
                    with payload.open("wb") as stream:
                        src.client(src.bin / "pg_dump", "-w", "-Fc", "-d", db, stdout=stream)
                    src.client(src.bin / "pg_restore", "--list", payload, stdout=sp.DEVNULL)
                    source_outbox(src, kind, stage, name, created, roles_sql=src.roles())
                else:
                    settings = src.recovery_settings()
                    cluster = stage / "cluster"
                    checkpoint = "fast" if fast_checkpoint else "spread"
                    src.client(src.bin / "pg_basebackup", "-w", "-D", cluster, "-X", "stream",
                               "--max-rate=40M", "--manifest-checksums=SHA256",
                               f"--checkpoint={checkpoint}")
                    verify = [] if (src.bin / "pg_waldump").is_file() else ["--no-parse-wal"]
                    src.client(src.bin / "pg_verifybackup", *verify, cluster)
                    start = re.search(rf"\(file ({SEG})\)",
                                      (cluster / "backup_label").read_text()).group(1)
                    src.client("tar", "-C", cluster, "-czf", payload, ".")
                    shutil.rmtree(cluster)
                    source_outbox(src, kind, stage, name, created, start=start,
                                  recovery_settings=settings)


def check_mount(mount, archive):
    if not archive.resolve().is_relative_to(mount.resolve()):
        raise ValueError("archive root must be inside the Storagebox mount")
    # Match the configured SSHFS mount, including stale-mount failures from stat().
    fs = capture("findmnt", "-n", "-M", str(mount), "-o", "FSTYPE")
    if fs != "fuse.sshfs":
        raise ValueError(f"unexpected Storagebox filesystem {fs!r}")
    mount.stat()


class Remote:
    def __init__(self, host, config):
        if host == "local":
            self.command = ["sudo", "-n", sys.executable, __file__, "--config", str(config)]
        elif re.fullmatch(r"[a-zA-Z0-9._-]+", host):
            self.command = ["ssh", "-oBatchMode=yes", "-oConnectTimeout=5",
                            "-oServerAliveInterval=10", "-oServerAliveCountMax=2",
                            host, "sudo", "-n", REMOTE_PROGRAM]
        else:
            raise ValueError("invalid SSH host")

    def call(self, *args, stdout=sp.PIPE, input=None, timeout=30):
        return sp.run([*self.command, *args], stdout=stdout, input=input,
                      check=True, timeout=timeout).stdout


def pull(root, remote, kind):
    items = json.loads(remote.call("inventory", kind))
    for info in items:
        name = info["name"]
        validate(kind, name)
        dest = root / kind / name
        payload = FILENAMES[kind]
        if dest.exists():
            if metadata(dest, kind) != info or digest(dest / payload) != info["sha256"]:
                raise ValueError(f"Storagebox copy differs: {dest}")
        else:
            with staging(root, kind) as stage:
                with (stage / payload).open("wb") as stream:
                    remote.call("read", kind, name, stdout=stream,
                                timeout=120 if kind == "wal" else 14400)
                publish(root, kind, stage, info)
        remote.call("ack", kind, name, info["sha256"])
        if kind == "wal" and re.fullmatch(SEG, name):
            log(f"OFFHOST wal={name} spool_to_ack={int(time.time()) - info['created']}s")
    if kind == "wal":
        # A heartbeat after a complete, verified poll distinguishes idle from
        # a dead receiver. Pending WAL age is checked independently at source.
        atomic_json(root / ".last-wal-poll", int(time.time()))
        remote.call("heartbeat")


def prune(root, days, local):
    cutoff = int(time.time()) - days * DAY
    base = entries(root, "base")
    keep = {path for path, info in base if info["created"] >= cutoff}
    if base and not local:
        keep.add(max(base, key=lambda entry: entry[1]["created"])[0])
    if local:
        keep.update(path for path, _ in base if not (path / ".acked").exists())
    # Compare WAL positions across timelines, retaining all timeline history
    # and all segments at or after the oldest retained base's starting segment.
    floor = min((info["start"][8:] for path, info in base if path in keep), default=None)
    for kind in ("base", "dump", "wal"):
        for path, info in entries(root, kind):
            if (info["created"] >= cutoff or path in keep
                    or (local and not (path / ".acked").exists())):
                continue
            if kind == "wal":
                if not re.fullmatch(SEG, path.name):
                    continue
                if (floor is None and not local) or (floor and path.name[8:] >= floor):
                    continue
            shutil.rmtree(path)
            log(f"PRUNED {path}")


def age_ok(epoch, threshold):
    return isinstance(epoch, int) and 0 <= time.time() - epoch < threshold


def freshness(root, state=None):
    failures = []
    dumps = entries(root, "dump")
    for db in ["dataops", "dapier"]:
        last = latest(dumps, "dump", lambda path: path.name.startswith(db + "-"))
        if not age_ok(last, 36 * 3600):
            failures.append(f"{db} dump missing or older than 36h")
    last_base = latest(entries(root, "base"), "base", lambda path: not path.name.startswith("drill-"))
    if not age_ok(last_base, 8 * DAY):
        failures.append("base backup missing or older than 8d")
    marker = root / ".last-wal-poll"
    if not marker.exists() or not age_ok(json.loads(marker.read_text()), 240):
        failures.append("no successful Storagebox WAL poll in 240s")
    if state is not None and (state / "wal-pull-error").exists():
        failures.append("the latest Storagebox WAL pull failed; see pg-backbone-wal-pull")
    return failures


def latest(catalog, kind, select):
    eligible = [(path, info["created"]) for path, info in catalog if select(path)]
    if not eligible:
        return 0
    path, created = max(eligible, key=lambda entry: entry[1])
    return created if (path / FILENAMES[kind]).is_file() else 0


def source_health(src):
    pgdata = src.connect()
    failures = []
    try:
        src.space(2 * 1024**3)
    except ValueError as error:
        failures.append(str(error))
    marker = src.root / ".last-wal-poll"
    if not marker.exists() or not age_ok(json.loads(marker.read_text()), 240):
        failures.append("RMTHZ has not finished a Storagebox WAL poll in 240s")
    if (src.root / ".ship-error").exists():
        failures.append("the latest WAL ship failed; see pg-backbone-ship")
    pending = []
    queued_bytes = 0
    for path in spool_files(pgdata):
        with contextlib.suppress(FileNotFoundError):
            stat = path.stat()
            pending.append(int(stat.st_mtime))
            queued_bytes += stat.st_size
    for path in (pgdata / "pg_wal/archive_status").glob("*.ready"):
        with contextlib.suppress(FileNotFoundError):
            pending.append(int(path.stat().st_mtime))
    for path, info in entries(src.root, "wal", pending_only=True):
        pending.append(info["created"])
        queued_bytes += (path / FILENAMES["wal"]).stat().st_size
    if queued_bytes > 1024**3:
        failures.append(f"WAL spool and unacknowledged outbox exceed 1 GiB: {queued_bytes} bytes")
    if pending and not age_ok(min(pending), 240):
        failures.append(f"oldest pending WAL age={int(time.time()) - min(pending)}s")
    if src.sql("SELECT current_setting('archive_mode') = 'on' AND "
               "current_setting('archive_timeout')::interval <= '60 seconds'::interval AND "
               "current_setting('archive_timeout')::interval > '0 seconds'::interval AND "
               "current_setting('archive_command') <> ''") != "t":
        failures.append("PostgreSQL WAL archiving disabled or archive_timeout invalid")
    return failures


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=CONFIG)
    parser.add_argument("--mount", type=Path, default=Path.home() / "storagebox")
    parser.add_argument("--archive", type=Path, default=Path.home() / "storagebox/backups/pg-backbone")
    parser.add_argument("--state", type=Path, default=Path.home() / ".local/state/pg-backbone-backup")
    parser.add_argument("--host", default="contabo-b")
    cli = parser.add_subparsers(dest="action", required=True)
    for action in ("ship", "source-prune", "heartbeat", "source-health", "archive-health",
                   "archive-prune"):
        cli.add_parser(action)
    base = cli.add_parser("base")
    base.add_argument("--fast-checkpoint", action="store_true")
    base.add_argument("--drill", action="store_true")
    cli.add_parser("dump").add_argument("databases", nargs="*", default=["dataops", "dapier"])
    discard = cli.add_parser("discard-drill")
    discard.add_argument("kind", choices=("base", "dump"))
    discard.add_argument("name")
    for action in ("inventory", "read", "ack", "pull"):
        sub = cli.add_parser(action)
        sub.add_argument("kind", choices=KINDS)
        if action in ("read", "ack"):
            sub.add_argument("name")
        if action == "ack":
            sub.add_argument("sha256")
    args = parser.parse_args()
    action = args.action
    if action == "pull":
        with lock(args.state, args.kind):
            tracking = (track_wal_errors(args.state / "wal-pull-error")
                        if args.kind == "wal" else contextlib.nullcontext())
            with tracking:
                check_mount(args.mount, args.archive)
                pull(args.archive, Remote(args.host, args.config), args.kind)
        return
    if action == "archive-prune":
        check_mount(args.mount, args.archive)
        with lock(args.state, "prune"):
            prune(args.archive, 30, local=False)
        return
    if action == "archive-health":
        check_mount(args.mount, args.archive)
        failures = freshness(args.archive, args.state)
    else:
        src = Source(args.config)
        if action == "ship":
            with track_wal_errors(src.root / ".ship-error"):
                return ship(src)
        if action == "base":
            return backup(src, action, [], fast_checkpoint=args.fast_checkpoint, drill=args.drill)
        if action == "dump":
            return backup(src, action, args.databases)
        if action == "heartbeat":
            return atomic_json(src.root / ".last-wal-poll", int(time.time()))
        if action == "source-prune":
            with lock(src.root, "ship"), lock(src.root, "backup"):
                return prune(src.root, 2, local=True)
        if action == "source-health":
            failures = source_health(src)
        elif action == "inventory":
            print(json.dumps([info for _, info in entries(src.root, args.kind, pending_only=True)]))
            return
        elif action == "discard-drill":
            validate(args.kind, args.name)
            prefix = "drill-" if args.kind == "base" else "restore_drill-"
            if not args.name.startswith(prefix):
                raise ValueError("refusing to discard a scheduled backup")
            with lock(src.root, "backup"):
                artifact = src.root / args.kind / args.name
                if artifact.exists():
                    shutil.rmtree(artifact)
                log(f"CLEANUP {artifact} absent={not artifact.exists()}")
            return
        else:
            validate(args.kind, args.name)
            path = src.root / args.kind / args.name
            if action == "read":
                with (path / FILENAMES[args.kind]).open("rb") as stream:
                    shutil.copyfileobj(stream, sys.stdout.buffer)
                return
            info = metadata(path, args.kind)
            if args.sha256 != info["sha256"]:
                raise ValueError(f"invalid acknowledgment for {path}")
            return atomic_json(path / ".acked", int(time.time()))
    if failures:
        for failure in failures:
            log(f"FAIL {failure}")
        sys.exit(1)
    log(f"OK {action}")


if __name__ == "__main__":
    try:
        main()
    except AlreadyRunning:
        log("SKIP previous run still active")
    except (OSError, ValueError, KeyError, sp.SubprocessError) as error:
        log(f"FAIL {error}")
        sys.exit(1)
