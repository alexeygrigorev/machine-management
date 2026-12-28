#!/usr/bin/env python3
"""Read pg-website backup metadata using contabo-c's existing AWS credentials."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess


BUCKET = "dtc-coolify-backups-387546586013"
ROOT = "coolify/postgres/pg-website/"
DATE = r"\d{4}/\d{2}/\d{2}"
STAMP = r"\d{8}T\d{6}[+-]\d{4}"
DUMP = re.compile(rf"{DATE}/website-pg-website-{STAMP}\.dump\.gz")
BASE = re.compile(rf"({DATE}/pg-website-{STAMP})-(base\.tar\.gz|backup_manifest\.gz|pg_wal\.tar\.gz)")
BASE_PARTS = {"base.tar.gz", "backup_manifest.gz", "pg_wal.tar.gz"}
WAL_MARKER = Path("/var/lib/coolify-wal-shipper/last-success-pg-website")


def objects(kind):
    prefix = ROOT + kind + "/"
    result = subprocess.run(
        ["bash", "-ec",
         'set -a; source /etc/coolify-pg-dump.env; set +a; '
         'export PATH="/usr/local/bin:$PATH" AWS_PAGER="" AWS_MAX_ATTEMPTS=2; '
         'exec aws s3api list-objects-v2 --bucket "$1" --prefix "$2" --output json',
         "website-backup-s3", BUCKET, prefix],
        capture_output=True, text=True, timeout=20, check=True,
    )
    return json.loads(result.stdout).get("Contents", [])


def artifact(obj):
    return {
        "state": "confirmed",
        "key": obj["Key"],
        "timestamp": datetime.fromisoformat(obj["LastModified"]).timestamp(),
        "bytes": obj["Size"],
    }


def dump_status(entries):
    dumps = [
        artifact(obj) for obj in entries
        if obj["Size"] > 0 and DUMP.fullmatch(obj["Key"].removeprefix(ROOT + "website/"))
    ]
    return max(dumps, key=lambda obj: obj["timestamp"], default={"state": "missing"})


def base_status(entries):
    backups = {}
    for obj in entries:
        match = BASE.fullmatch(obj["Key"].removeprefix(ROOT + "base/"))
        if match and obj["Size"] > 0:
            stamp, part = match.groups()
            backups.setdefault(stamp, {})[part] = artifact(obj)
    complete = [
        parts["base.tar.gz"] for parts in backups.values() if parts.keys() == BASE_PARTS
    ]
    return max(complete, key=lambda obj: obj["timestamp"], default={"state": "missing"})


def probe(kind, summarize):
    try:
        return summarize(objects(kind))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError) as exc:
        # Report the AWS error code without logging credential-file or AWS CLI output.
        reason = type(exc).__name__
        if isinstance(exc, subprocess.CalledProcessError):
            match = re.search(r"An error occurred \(([\w.-]+)\)", exc.stderr)
            if match:
                reason = match.group(1)
        return {"state": "unknown", "reason": reason}


def wal_status():
    try:
        return {
            "state": "confirmed",
            "timestamp": datetime.fromisoformat(WAL_MARKER.read_text().strip()).timestamp(),
        }
    except (OSError, ValueError):
        return {"state": "unknown"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dump-only", action="store_true")
    args = parser.parse_args()
    result = {"dump": probe("website", dump_status)}
    if not args.dump_only:
        result.update(base=probe("base", base_status), wal=wal_status())
    print(json.dumps(result))


if __name__ == "__main__":
    main()
