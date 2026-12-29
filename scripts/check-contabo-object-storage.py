#!/usr/bin/env python3
"""Check the order tables against the manifest and the AWS inventory."""

from collections import Counter
from decimal import Decimal
import json
from pathlib import Path
import sys

DOCS = Path(__file__).resolve().parents[1] / "docs"
GROUPS = ("contabo", "archive", "stays_on_aws")
AWS_OWNERS = {
    "AISL Click", "PocketShell Web", "PocketShell Sync", "Personal Scheduler",
    "Phone AWS Gate", "Solo AI Berlin", "AI System Design Studio",
    "AI Engineering Gym", "SnapTask", "Boulder Plan", "OpsWorkbox", "OpenScan",
    "Screenshots", "FAQ Assistant", "PodWiki",
}
PLAN_FIELDS = ("versioning", "lifecycle", "visibility", "target_encryption",
               "access_identity", "consumers", "track")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inventory():
    section = (DOCS / "aws-sandbox-inventory.md").read_text().split("\n## S3\n", 1)[1]
    result = {}
    for line in section.split("\n## ", 1)[0].splitlines():
        if not line.startswith("| ") or line.startswith(("| Region ", "| --- ")):
            continue
        _, name, owner, objects, gib, versioning, sse, _, _, destination, _ = (
            cell.strip() for cell in line.strip("|").split("|")
        )
        require(name not in result, f"Duplicate inventory entry: {name}")
        result[name] = dict(
            name=name, owner=owner, objects=None if objects == "—" else int(objects.replace(",", "")),
            gib=None if gib == "—" else Decimal(gib), versioning=versioning, sse=sse,
            destination=destination,
        )
    require(bool(result), "S3 inventory is empty")
    return result


def totals(rows):
    return {
        "source_rows": len(rows),
        "known_objects": sum(row["objects"] or 0 for row in rows),
        "known_gib": sum((row["gib"] or Decimal(0) for row in rows), Decimal(0)),
        "unmeasured_rows": sum(row["objects"] is None or row["gib"] is None for row in rows),
    }


def table_row(fields):
    return "| " + " | ".join(str(field) for field in fields) + " |"


def table_rows(group, rows):
    for row in rows:
        sources = "<br>".join(f"`{source['name']}`" for source in row["sources"])
        objects = "—" if row["objects"] is None else f"{row['objects']:,}"
        gib = "—" if row["gib"] is None else f"{row['gib']:.4f}"
        sse = ", ".join(sorted({source["sse"] for source in row["sources"]}))
        if group == "contabo":
            fields = [
                f"`{row['destination']}`", row["owner"], sources, objects, gib,
                row["versioning"], row["lifecycle"], row["visibility"],
                f"{sse} → {row['target_encryption']}", f"`{row['access_identity']}`",
                row["consumers"], row["track"],
            ]
        else:
            fields = [row["owner"], sources, objects, gib, row["destination"], row["track"]]
        yield table_row(fields)


def summary_rows(summary):
    labels = ("Contabo candidates", "GHCR / Storagebox", "Stays on AWS", "Inventory")
    for label, key in zip(labels, (*GROUPS, "inventory")):
        counts = summary[key]
        yield table_row((
            label, counts["source_rows"], f"{counts['known_objects']:,}",
            f"{counts['known_gib']:.4f}", counts["unmeasured_rows"],
        ))


def check_table(order, key, expected):
    rendered = order.split(f"<!-- {key}:start -->\n")[1].split(f"<!-- {key}:end -->")[0]
    require(rendered.splitlines()[2:] == list(expected), f"Markdown {key} rows differ from JSON")


def main():
    source_inventory = inventory()
    plan = json.loads((DOCS / "contabo-object-storage-buckets.json").read_text(),
                      parse_float=Decimal)
    seen = Counter()
    order = (DOCS / "contabo-object-storage-order.md").read_text()
    for group in GROUPS:
        rows = plan[group]
        destinations = set()
        group_sources = []
        for row in rows:
            require(bool(row["sources"]), f"Empty mapping: {row['destination']}")
            require(row["destination"] not in destinations, f"Duplicate {group} destination: {row['destination']}")
            destinations.add(row["destination"])
            sources = row["sources"]
            for source in sources:
                name = source["name"]
                seen[name] += 1
                require(source == source_inventory.get(name), f"Inventory mismatch: {name}")
                require(source["owner"] == row["owner"] and source["destination"] == row["destination"],
                        f"Owner or mapping mismatch: {name}")
                expected = "stays_on_aws" if source["owner"] in AWS_OWNERS else (
                    "archive" if not source["destination"].startswith("sandbox-") else "contabo"
                )
                require(group == expected, f"Wrong disposition: {name} belongs in {expected}")
            if group == "contabo":
                require(all(row.get(field) for field in PLAN_FIELDS), f"Incomplete plan: {row['destination']}")
            for field in ("objects", "gib"):
                values = [source[field] for source in sources]
                expected = None if any(value is None for value in values) else sum(values)
                require(row[field] == expected, f"Wrong {field} subtotal: {row['destination']}")
            group_sources.extend(sources)
        require(plan["totals"][group] == totals(group_sources), f"Wrong {group} total")
        check_table(order, group, table_rows(group, rows))
    require(seen == Counter(source_inventory.keys()), "Each inventory source must be mapped exactly once")
    require(plan["totals"]["inventory"] == totals(list(source_inventory.values())), "Wrong inventory total")
    summary = plan["totals"]
    check_table(order, "summary", summary_rows(summary))
    capacity = plan["capacity"]
    planned = (summary["contabo"]["known_gib"] + capacity["additional_version_gib"]
               + capacity["growth_reserve_gib"])
    gib = Decimal(capacity["increment_gb"] * 10**9 * capacity["initial_increments"]) / 2**30
    require(capacity["planned_gib"] == planned, "Wrong planned capacity")
    require(capacity["unallocated_gib"] == round(gib - planned, 4), "Wrong unallocated capacity")
    print(f"PASS: {len(seen)} source rows, each mapped once; "
          + ", ".join(f"{key} {summary[key]['known_gib']:.4f} GiB" for key in (*GROUPS, "inventory")))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, IndexError) as error:
        sys.exit(f"FAIL: {error}")
