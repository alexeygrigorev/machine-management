"""One verified October 2026 pass per UTC day. Retry incomplete passes."""

import collections
import concurrent.futures
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import tempfile
import time

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / "track67"
DAILY = WORK / "daily"
STATUS = ROOT / "TRACK-STATUS.md"
ACCOUNT = "387546586013"
REGION = "eu-west-1"
VAULT = "course-management-rds-vault"
PREFIX = f"arn:aws:rds:{REGION}:{ACCOUNT}:"
DIGEST = "f579abea793089bbda8433fe0e15795c32fb30959ac844ba8878a2cddef344bc"
SOURCES = {
    "website-production",
    "ai-shipping-labs",
    "relay-production",
    "course-management-manual",
}
UTC = dt.timezone.utc
MARK = "<!-- daily-rds-counts -->"


def atomic(path, content):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        out.write(content)
        out.flush()
        os.fsync(out.fileno())
    if path.exists():
        os.chmod(out.name, path.stat().st_mode & 0o777)
    os.replace(out.name, path)


def allowlist():
    raw = (WORK / "october-verification.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != DIGEST:
        raise ValueError("inventory changed")
    return {row["arn"]: row["source"] for row in json.loads(raw)["rows"]}


def manual_target(item, key, arn):
    if item.get("SnapshotType") != "manual":
        return False
    source = item[
        "DBClusterIdentifier" if key == "DBClusterSnapshot" else "DBInstanceIdentifier"
    ]
    cluster = key == "DBClusterSnapshot"
    prefix = PREFIX + ("cluster-snapshot:" if cluster else "snapshot:")
    return (
        source in SOURCES
        and cluster == (source == "course-management-manual")
        and arn == prefix + item[key + "Identifier"]
        and item["SnapshotCreateTime"].astimezone(UTC).strftime("%Y-%m") == "2026-10"
    )


def listing(backup, rds, allowed):
    found = {}
    for page in backup.get_paginator("list_recovery_points_by_backup_vault").paginate(
        BackupVaultName=VAULT
    ):
        for point in page["RecoveryPoints"]:
            arn = point["RecoveryPointArn"]
            if arn in allowed:
                source = allowed[arn]
                expected = (
                    PREFIX
                    + ("cluster:" if source == "course-management-manual" else "db:")
                    + source
                )
                if point["ResourceArn"] != expected:
                    raise ValueError("source mismatch")
                found[arn] = {"backup": point["Status"]}
    for kind, key in [
        ("describe_db_snapshots", "DBSnapshot"),
        ("describe_db_cluster_snapshots", "DBClusterSnapshot"),
    ]:
        for page in rds.get_paginator(kind).paginate(
            IncludePublic=False, IncludeShared=False
        ):
            for item in page[key + "s"]:
                arn = item[key + "Arn"]
                if arn in allowed or manual_target(item, key, arn):
                    found.setdefault(arn, {}).update(
                        rds=item["Status"],
                        kind=item["SnapshotType"],
                        key=key,
                        identifier=item[key + "Identifier"],
                    )
    return found


def delete(backup, rds, arn, item):
    try:
        if "backup" in item:
            response = backup.delete_recovery_point(
                BackupVaultName=VAULT, RecoveryPointArn=arn
            )
        elif item.get("kind") == "manual" and item["rds"] == "available":
            if item["key"] == "DBClusterSnapshot":
                response = rds.delete_db_cluster_snapshot(
                    DBClusterSnapshotIdentifier=item["identifier"]
                )
            else:
                response = rds.delete_db_snapshot(
                    DBSnapshotIdentifier=item["identifier"]
                )
        else:
            return {"result": "pending"}
        code = "accepted"
    except ClientError as exc:
        response = exc.response
        code = response["Error"]["Code"]
        if (
            code == "InvalidRequestException"
            and "vault configured with lock" in response["Error"]["Message"].lower()
        ):
            code = "locked"
        elif code in (
            "ResourceNotFoundException",
            "DBSnapshotNotFound",
            "DBClusterSnapshotNotFoundFault",
        ):
            code = "absent"
    except Exception as exc:
        return {"result": type(exc).__name__}
    return {"result": code, "request": response["ResponseMetadata"]["RequestId"]}


def execute(report):
    allowed = allowlist()
    session = boto3.Session(profile_name="main", region_name=REGION)
    if session.client("sts").get_caller_identity()["Account"] != ACCOUNT:
        raise ValueError("wrong account")
    config = Config(
        retries={"mode": "standard", "max_attempts": 6},
        connect_timeout=8,
        read_timeout=30,
    )
    backup = session.client("backup", config=config)
    rds = session.client("rds", config=config)
    before = listing(backup, rds, allowed)
    report["before"] = before
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        results = dict(
            zip(before, pool.map(lambda a: delete(backup, rds, a, before[a]), before))
        )
    report["requests"] = results
    accepted = {a for a, v in results.items() if v["result"] == "accepted"}
    accepted.update(report.get("earlier_accepted", []))
    for pause in (0, 5, 15, 30):
        time.sleep(pause)
        after = listing(backup, rds, allowed)
        if not accepted.intersection(after):
            break
    report["after"] = after
    report["gone"] = sorted(accepted.difference(after))
    report["other_disappearances"] = sorted(before.keys() - after.keys() - accepted)
    counts = collections.Counter(x["result"] for x in results.values())
    report["counts"] = dict(counts)
    report["complete"] = not (
        set(counts) - {"locked", "accepted", "absent"}
        or accepted.intersection(after)
        or after.keys() - before.keys()
        or any(results[a]["result"] == "absent" for a in after)
    )


def publish(day, report):
    previous = None
    for path in sorted(DAILY.glob("*.json"), reverse=True):
        if path.stem < day:
            old = json.loads(path.read_text())
            if "after" in old:
                previous = set(old["after"])
                break
    attempts = [
        v for v in report.get("requests", {}).values() if v["result"] != "pending"
    ]
    verified = "after" in report
    count = len(report["after"]) if verified else "unknown"
    deleted = len(report["gone"]) if verified else "unknown"
    drop = (
        len(previous - set(report["after"]))
        if previous is not None and verified
        else "—"
    )
    result = report.get("error") or (
        "verified" if report["complete"] else "retry pending"
    )
    if result == "verified" and report["counts"].get("locked"):
        result += f" ({report['counts']['locked']} locked)"
    row = f"| [{day}](track67/daily/{day}.json) | {report['checked']} | {len(attempts) if 'requests' in report else '—'} | {deleted} | {count} | {drop} | {result} |"
    text = STATUS.read_text()
    if text.count(MARK) != 1:
        raise ValueError("missing daily table")
    lines = [
        line
        for line in text.splitlines()
        if not line.startswith(f"| [{day}](track67/daily/")
    ]
    lines.insert(lines.index(MARK), row)
    atomic(STATUS, "\n".join(lines) + "\n")
    print(row)


def main():
    os.umask(0o077)
    DAILY.mkdir(exist_ok=True)
    with (DAILY / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        day = dt.datetime.now(UTC).date().isoformat()
        file = DAILY / (day + ".json")
        if file.exists():
            last = json.loads(file.read_text())
            if last["complete"]:
                if f"| [{day}](track67/daily/" not in STATUS.read_text():
                    publish(day, last)
                return 0
            atomic(
                DAILY / (day + "-" + last["checked"].replace(":", "") + ".attempt"),
                file.read_text(),
            )
        report = {"complete": False, "day": day}
        if file.exists():
            previous = set(last.get("earlier_accepted", []))
            previous.update(
                a
                for a, v in last.get("requests", {}).items()
                if v["result"] == "accepted"
            )
            report["earlier_accepted"] = sorted(previous)
        try:
            execute(report)
        except Exception as exc:
            report["error"] = type(exc).__name__ + " (retry pending)"
        report["checked"] = dt.datetime.now(UTC).strftime("%H:%M:%S")
        atomic(file, json.dumps(report, indent=2) + "\n")
        publish(day, report)
        return int(not report["complete"])


if __name__ == "__main__":
    raise SystemExit(main())
