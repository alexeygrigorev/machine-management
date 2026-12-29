#!/usr/bin/env python3
"""Read sandbox S3 metadata only. Usage: aws-sandbox-s3-refresh.py OUT.json

Requires boto3 and the default AWS credential. Version listings are limited
to 30 pages per bucket and processed one page at a time. Object keys and
version IDs are never written to the output.
"""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

ACCOUNT = "817685572750"
HOME_REGION = "us-east-1"
VERSION_PAGE_LIMIT = 30


def read(operation, absent=(), **kwargs):
    try:
        return operation(**kwargs), None
    except ClientError as error:
        code = error.response["Error"]["Code"]
        return ({}, None) if code in absent else (None, code)


def lifecycle(data):
    actions = (
        "Expiration", "Transitions", "NoncurrentVersionExpiration",
        "NoncurrentVersionTransitions", "AbortIncompleteMultipartUpload",
    )
    return [
        {
            "status": rule["Status"],
            "filtered": bool(rule.get("Filter") or rule.get("Prefix")),
            **{action: rule[action] for action in actions if action in rule},
        }
        for rule in data.get("Rules", [])
    ]


def cors(data):
    return [
        {
            "methods": rule.get("AllowedMethods", []),
            "origin_count": len(rule.get("AllowedOrigins", [])),
            "wildcard_origin": any("*" in origin for origin in rule.get("AllowedOrigins", [])),
            "allowed_header_count": len(rule.get("AllowedHeaders", [])),
            "exposed_header_count": len(rule.get("ExposeHeaders", [])),
            "max_age_seconds": rule.get("MaxAgeSeconds"),
        }
        for rule in data.get("CORSRules", [])
    ]


def notifications(data):
    return {
        **{
            kind: [
                {"events": rule["Events"], "filtered": bool(rule.get("Filter"))}
                for rule in data[key]
            ]
            for kind, key in (
                ("lambda", "LambdaFunctionConfigurations"),
                ("topic", "TopicConfigurations"),
                ("queue", "QueueConfigurations"),
            )
            if key in data
        },
        "eventbridge": "EventBridgeConfiguration" in data,
    }


def noncurrent_versions(client, name, versioning):
    if isinstance(versioning, dict) and "error" in versioning:
        return {"error": versioning["error"]}
    if versioning not in ("Enabled", "Suspended"):
        return {"bytes": 0, "versions": 0, "pages": 0, "complete": True}

    pages = byte_count = count = 0
    complete = False
    result = {}
    try:
        paginator = client.get_paginator("list_object_versions")
        for page in paginator.paginate(Bucket=name, PaginationConfig={"PageSize": 1000}):
            pages += 1
            for version in page.get("Versions", []):
                if not version["IsLatest"]:
                    count += 1
                    byte_count += version["Size"]
            if not page["IsTruncated"]:
                complete = True
                break
            if pages == VERSION_PAGE_LIMIT:
                break
    except ClientError as error:
        result["error"] = error.response["Error"]["Code"]
    return dict(result, bytes=byte_count, versions=count, pages=pages, complete=complete)


def bucket_metadata(client, name):
    def config(operation, summarize, *absent):
        data, error = read(operation, absent, Bucket=name)
        return {"error": error} if error else summarize(data)

    versioning = config(client.get_bucket_versioning, lambda data: data.get("Status", "Unversioned"))
    return {
        "versioning": versioning,
        "lifecycle": config(client.get_bucket_lifecycle_configuration, lifecycle,
                            "NoSuchLifecycleConfiguration"),
        "encryption": config(
            client.get_bucket_encryption,
            lambda data: [
                {
                    "sse": rule["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"],
                    "bucket_key_enabled": rule.get("BucketKeyEnabled"),
                }
                for rule in data.get("ServerSideEncryptionConfiguration", {}).get("Rules", [])
            ],
            "ServerSideEncryptionConfigurationNotFoundError",
        ),
        "public_access_block": config(
            client.get_public_access_block, lambda data: data.get("PublicAccessBlockConfiguration"),
            "NoSuchPublicAccessBlockConfiguration",
        ),
        "cors": config(client.get_bucket_cors, cors, "NoSuchCORSConfiguration"),
        "notifications": config(client.get_bucket_notification_configuration, notifications),
        "noncurrent": noncurrent_versions(client, name, versioning),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    session = boto3.Session()
    if session.client("sts", region_name=HOME_REGION).get_caller_identity()["Account"] != ACCOUNT:
        raise SystemExit(f"Default AWS caller must be in account {ACCOUNT}.")
    started = datetime.now(timezone.utc)
    s3 = session.client("s3", region_name=HOME_REGION)
    clients = {HOME_REGION: s3}
    buckets = []
    paginator = s3.get_paginator("list_buckets")
    for page in paginator.paginate(PaginationConfig={"PageSize": 100}):
        for entry in page.get("Buckets", []):
            name = entry["Name"]
            region = entry.get("BucketRegion")
            if not region:
                location, error = read(s3.get_bucket_location, Bucket=name)
                if error:
                    buckets.append({"name": name, "location_error": error})
                    continue
                region = location.get("LocationConstraint") or HOME_REGION
                if region == "EU":
                    region = "eu-west-1"
            if region not in clients:
                clients[region] = session.client("s3", region_name=region)
            buckets.append(dict(bucket_metadata(clients[region], name), name=name, region=region))

    document = {
        "account": ACCOUNT,
        "started_utc": started.isoformat(timespec="seconds"),
        "finished_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "version_page_limit": VERSION_PAGE_LIMIT,
        "buckets": sorted(buckets, key=lambda bucket: bucket["name"]),
    }
    args.output.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
    print(f"Account {ACCOUNT}. Wrote {len(buckets)} bucket metadata summaries to {args.output}.")


if __name__ == "__main__":
    main()
