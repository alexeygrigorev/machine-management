# S3 backup deletion protection — 30 December 2026

S3 Versioning and a seven-day Object Lock default in COMPLIANCE mode are active on the backup destinations below. The setting protects new object versions from permanent deletion for seven days. A normal delete creates a marker. Recover the prior version by downloading it by version ID or by removing the marker if the bucket policy permits. Versions uploaded before the change retain their original protection. All changes were made in place.

## Inventory and changes

Listed buckets in main (387546586013, profile `main`) and sandbox (817685572750, default identity), sampled object listings, and cross-checked the repository's [main](../docs/aws-main-ses-only.md) and [sandbox](../docs/aws-sandbox-inventory.md) inventories. The S3 destination under `backups/` is `dtc-coolify-backups-387546586013` for website dumps, base backups and WAL, shared PostgreSQL dumps and WAL, Coolify control-plane and native backups, the pre-migration website snapshot, and the Umami archive script by default. The separate Umami archive and other destinations below were found in AWS. The pg-backbone and ACME backup paths use Storagebox.

MFA Delete was unset before and after on every changed bucket except Personal Finance, where AWS explicitly returned `Disabled`. All listed lifecycle rules are enabled. Current expiry is measured from object creation. Noncurrent expiry is measured from when the version becomes noncurrent.

| Account | Bucket | Versioning before → after | Object Lock before → after | Lifecycle before → after |
| --- | --- | --- | --- | --- |
| Main | `dtc-coolify-backups-387546586013` | On → on | Absent → COMPLIANCE 7d | `coolify/postgres/`, `coolify/control-plane/`, `data/coolify/backups/`: current 23d, noncurrent 7d, abort multipart 7d. `coolify/obs/`: current 14d, noncurrent 7d, abort multipart 7d. Same after. |
| Main | `course-management-rds-backups-387546586013` | On → on | Absent → COMPLIANCE 7d | `delete-old-snapshots`: current 90d, noncurrent 30d, all keys. Same after. |
| Main | `datatalks-mailchimp-backup` | Off → on | Absent → COMPLIANCE 7d | `move to IA`: current to Standard-IA at 30d, all keys. Same after. |
| Main | `dtc-umami-archive-387546586013-eu-west-1` | On → on | Absent → COMPLIANCE 7d | `umami-daily-archives` on `obs/`: current 365d, noncurrent 7d, abort multipart 3d. Same after. |
| Sandbox | `dtc-prod-data-backup-817685572750-eu-west-1` | Off → on | Absent → COMPLIANCE 7d | No lifecycle in either state. |
| Sandbox | `dapier-backups-817685572750` | Off → on | Absent → COMPLIANCE 7d | `expire-backups`: current 30d, all keys → same rule plus noncurrent 7d. |
| Sandbox | `dataops-knowledge-backups-817685572750-eu-west-1` | On → on | Absent → COMPLIANCE 7d | `dataops-knowledge/daily/`: Standard-IA at 90d, Deep Archive at 365d, abort multipart 7d. `dataops-knowledge/latest/`: noncurrent 365d. Same after. |
| Sandbox | `datamailer-sandbox-817685572750-inbound-mail` | Off → on | Absent → COMPLIANCE 7d | `raw/`: current 60d. `processed/`: current 14d. Same after. The sole existing object was a retirement SQL backup. The SES write policy points to a us-east-1 rule and the active receipt-rule-set query returned `null` there and in eu-west-1 and us-west-2. SES delivery would require a compatible destination if reactivated. |
| Sandbox | `personal-finance-documents-817685572750` | On → on | Enabled with no default → COMPLIANCE 7d | Abort multipart at 7d for all keys, with no version expiry. Same after. The default also covers new document uploads. The project's document and backup writers already send SHA-256 checksums, and its bucket policy denies version deletion. |

### Candidates in application buckets

- `dataops-v1-dataopsexportarchivebucket-iqwwwmalyjbl` holds `dynamo-backups/` alongside application execution exports. Versioning enabled, Object Lock absent, MFA Delete unset. Dynamo backups expire after 90d current and 90d noncurrent, with multipart abort at 7d. Execution exports expire after 365d noncurrent. Inventory only.
- `dataops-knowledge-protected-817685572750-eu-west-1` serves the live knowledge backend and contains recovery snapshots. Versioning enabled, MFA Delete disabled, Object Lock COMPLIANCE 30d. The `snapshots/` rule transitions current versions to Standard-IA at 365d. Inventory only.
- Dapier inbox/mail, render artifacts and Zoom transcripts, and the other DataOps document and ingestion buckets had application prefixes and no backup evidence in the inventory checks. Relay production and certificate buckets were excluded. The changes to shared backup buckets applied to bucket defaults and synthetic keys. Existing Relay objects were not edited.
- The legacy DTC site is a CloudFront origin, and the Terraform state buckets are active state backends. `tweeter-dump` contains timestamped social-data JSON under numeric IDs with no operational backup producer found. Those buckets were classified as site, infrastructure, or research data.

## Restore proof

The outputs below are from synthetic `backup-lock-test-*` keys. S3 rejected each permanent version delete. A key-only delete created a marker and `head-object` returned 404. The drill downloaded the original version and verified its bytes. It restored the current key by removing the marker, or by uploading the recovered bytes where the Personal Finance policy denied removal of the marker. The locked test versions remain in S3 until their listed retain-until times, at the earliest. The Personal Finance version-deletion policy also applies after retention expires.

See the AWS documentation for [Object Lock on existing buckets](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-configure.html), [delete markers and recovery](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html), and [SES receipt rule compatibility](https://docs.aws.amazon.com/ses/latest/dg/receiving-email-action-s3.html).

### Production WAL readback

A regular website WAL upload landed after activation. Output from `aws --profile main s3api head-object` for `coolify/postgres/pg-website/wal/2026/12/30/00000003000000530000008A.gz` in the Coolify bucket.

```json
{
    "LastModified": "Wed, 30 Dec 2026 03:49:03 GMT",
    "Mode": "COMPLIANCE",
    "RetainUntil": "2027-01-06T03:49:02.514Z"
}
```

### Per-bucket command outputs

All nine current-key checks after the marker was created returned `An error occurred (404) when calling the HeadObject operation: Not Found`. All permanent deletes returned exit 255. Eight returned the error below. Personal Finance returned `AccessDenied` with `an explicit deny in a resource-based policy` for deletion of both the original version and the marker. In that bucket a second `put-object` published the recovered bytes.

```text
An error occurred (AccessDenied) when calling the DeleteObject operation: Access Denied because object protected by object lock.
```

Per-bucket output excerpts follow. `get-object --version-id` downloaded the original version in each case. The final `get-object` read the current key. Both downloads were compared byte for byte with the upload.

#### `dtc-coolify-backups-387546586013`

```text
key backup-lock-test-20261230T034524Z-37d7f26b.txt
put-object → {"VersionId": "vT_qbotvcoWc3soI2qjMF850J7dmr3J3", "ChecksumSHA256": "+O44X2who87X2q9UACH2MoEbMThJE24HeuzWzSxsutI="}
get-object-retention --version-id vT_qbotvcoWc3soI2qjMF850J7dmr3J3 → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:30.977Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "VC7kJciOlVPi05BpyOi04b_h1ZmVirfn"}
get-object --version-id vT_qbotvcoWc3soI2qjMF850J7dmr3J3 → {"VersionId": "vT_qbotvcoWc3soI2qjMF850J7dmr3J3", "ContentLength": 61, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id VC7kJciOlVPi05BpyOi04b_h1ZmVirfn → {"DeleteMarker": true, "VersionId": "VC7kJciOlVPi05BpyOi04b_h1ZmVirfn"}
get-object → {"VersionId": "vT_qbotvcoWc3soI2qjMF850J7dmr3J3", "ContentLength": 61, "ObjectLockMode": "COMPLIANCE"}
```

#### `course-management-rds-backups-387546586013`

```text
key backup-lock-test-20261230T034550Z-330aeddb.txt
put-object → {"VersionId": "h7Pt_gK5ElK5DNk3OEN8VZfAPnDR_Hr.", "ChecksumSHA256": "qZ28UsNLhklLAhoTn7/DiUwLBMspguVrsbYwqNMXIwc="}
get-object-retention --version-id h7Pt_gK5ElK5DNk3OEN8VZfAPnDR_Hr. → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:57.086Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "t4OVwMg5JmLLkEY4AHCidj6gD3LrLDTx"}
get-object --version-id h7Pt_gK5ElK5DNk3OEN8VZfAPnDR_Hr. → {"VersionId": "h7Pt_gK5ElK5DNk3OEN8VZfAPnDR_Hr.", "ContentLength": 71, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id t4OVwMg5JmLLkEY4AHCidj6gD3LrLDTx → {"DeleteMarker": true, "VersionId": "t4OVwMg5JmLLkEY4AHCidj6gD3LrLDTx"}
get-object → {"VersionId": "h7Pt_gK5ElK5DNk3OEN8VZfAPnDR_Hr.", "ContentLength": 71, "ObjectLockMode": "COMPLIANCE"}
```

#### `datatalks-mailchimp-backup`

```text
key backup-lock-test-20261230T034524Z-0553bb65.txt
put-object → {"VersionId": "0q3O2LfYC2unPlvwbf47BzLpNJijvWsl", "ChecksumSHA256": "um1y22aAeBNMv+CLGGR1p+6B3duhyyB3DbaMkE1lzGo="}
get-object-retention --version-id 0q3O2LfYC2unPlvwbf47BzLpNJijvWsl → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:30.415Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "leUuDEMR3xna2uwGg4A8prQQhvLnx6lB"}
get-object --version-id 0q3O2LfYC2unPlvwbf47BzLpNJijvWsl → {"VersionId": "0q3O2LfYC2unPlvwbf47BzLpNJijvWsl", "ContentLength": 55, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id leUuDEMR3xna2uwGg4A8prQQhvLnx6lB → {"DeleteMarker": true, "VersionId": "leUuDEMR3xna2uwGg4A8prQQhvLnx6lB"}
get-object → {"VersionId": "0q3O2LfYC2unPlvwbf47BzLpNJijvWsl", "ContentLength": 55, "ObjectLockMode": "COMPLIANCE"}
```

#### `dtc-umami-archive-387546586013-eu-west-1`

```text
key backup-lock-test-20261230T034524Z-cc2739e4.txt
put-object → {"VersionId": "MWKsVi_C8CwGauuxk1wMdqXmzYSZ.cGt", "ChecksumSHA256": "HpTkDL+KFlxZ+o0U4B1dEDDC2n3IWCapZ+1YPlE4Y5Y="}
get-object-retention --version-id MWKsVi_C8CwGauuxk1wMdqXmzYSZ.cGt → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:30.988Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "uQXglnIBonrpraHCFL8QwSTpttlzDh3_"}
get-object --version-id MWKsVi_C8CwGauuxk1wMdqXmzYSZ.cGt → {"VersionId": "MWKsVi_C8CwGauuxk1wMdqXmzYSZ.cGt", "ContentLength": 69, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id uQXglnIBonrpraHCFL8QwSTpttlzDh3_ → {"DeleteMarker": true, "VersionId": "uQXglnIBonrpraHCFL8QwSTpttlzDh3_"}
get-object → {"VersionId": "MWKsVi_C8CwGauuxk1wMdqXmzYSZ.cGt", "ContentLength": 69, "ObjectLockMode": "COMPLIANCE"}
```

#### `dtc-prod-data-backup-817685572750-eu-west-1`

```text
key backup-lock-test-20261230T034524Z-e1c7c6f7.txt
put-object → {"VersionId": "VcdsAZ9egZEjAWdHJA1kIttwWHagqa8s", "ChecksumSHA256": "uoUAfbESkMOMWdzi1Q8msN52erC6YmTAfapZltke4bU="}
get-object-retention --version-id VcdsAZ9egZEjAWdHJA1kIttwWHagqa8s → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:29.771Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "F0h5AV4xwVTKRPl0O1lLLc723YYm3nO."}
get-object --version-id VcdsAZ9egZEjAWdHJA1kIttwWHagqa8s → {"VersionId": "VcdsAZ9egZEjAWdHJA1kIttwWHagqa8s", "ContentLength": 72, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id F0h5AV4xwVTKRPl0O1lLLc723YYm3nO. → {"DeleteMarker": true, "VersionId": "F0h5AV4xwVTKRPl0O1lLLc723YYm3nO."}
get-object → {"VersionId": "VcdsAZ9egZEjAWdHJA1kIttwWHagqa8s", "ContentLength": 72, "ObjectLockMode": "COMPLIANCE"}
```

#### `dapier-backups-817685572750`

```text
key backup-lock-test-20261230T034553Z-0b94db59.txt
put-object → {"VersionId": "0.cxOBQW45MY6xetQ.5ZimOfx7w790pc", "ChecksumSHA256": "Qv61NFYnHGYEf1dYy9fI/jJ4jaQLWSafz4oxAkITRR0="}
get-object-retention --version-id 0.cxOBQW45MY6xetQ.5ZimOfx7w790pc → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:58.129Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "j_dtuguTdOBcxoWA8dtkSRhcaKYRAlJ3"}
get-object --version-id 0.cxOBQW45MY6xetQ.5ZimOfx7w790pc → {"VersionId": "0.cxOBQW45MY6xetQ.5ZimOfx7w790pc", "ContentLength": 56, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id j_dtuguTdOBcxoWA8dtkSRhcaKYRAlJ3 → {"DeleteMarker": true, "VersionId": "j_dtuguTdOBcxoWA8dtkSRhcaKYRAlJ3"}
get-object → {"VersionId": "0.cxOBQW45MY6xetQ.5ZimOfx7w790pc", "ContentLength": 56, "ObjectLockMode": "COMPLIANCE"}
```

#### `dataops-knowledge-backups-817685572750-eu-west-1`

```text
key backup-lock-test-20261230T034550Z-1005eb11.txt
put-object → {"VersionId": "tvksXZJhzIq_MT1TucQw6xaJ3TXIhrO9", "ChecksumSHA256": "tXfQfoLgYWN2jIQ2S6f/Sil9hk5NpA5JUaoZ05wcMUU="}
get-object-retention --version-id tvksXZJhzIq_MT1TucQw6xaJ3TXIhrO9 → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:45:55.786Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "dzmS6zYtiFYyyyhXgTZr9HQhziz1vEgj"}
get-object --version-id tvksXZJhzIq_MT1TucQw6xaJ3TXIhrO9 → {"VersionId": "tvksXZJhzIq_MT1TucQw6xaJ3TXIhrO9", "ContentLength": 77, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id dzmS6zYtiFYyyyhXgTZr9HQhziz1vEgj → {"DeleteMarker": true, "VersionId": "dzmS6zYtiFYyyyhXgTZr9HQhziz1vEgj"}
get-object → {"VersionId": "tvksXZJhzIq_MT1TucQw6xaJ3TXIhrO9", "ContentLength": 77, "ObjectLockMode": "COMPLIANCE"}
```

#### `datamailer-sandbox-817685572750-inbound-mail`

```text
key backup-lock-test-20261230T034902Z-4e1f256f.txt
put-object → {"VersionId": "gQGFnb7BqoVoXhqamxaNlhYLmOnNpGNa", "ChecksumSHA256": "PCL8jei7KL5f+6qFMDgucmoUqnNKAQ3/TywgErqm82M="}
get-object-retention --version-id gQGFnb7BqoVoXhqamxaNlhYLmOnNpGNa → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:49:10.104Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "R4ZJ86o5b6lH6rDnktwFANR6T6fpKkah"}
get-object --version-id gQGFnb7BqoVoXhqamxaNlhYLmOnNpGNa → {"VersionId": "gQGFnb7BqoVoXhqamxaNlhYLmOnNpGNa", "ContentLength": 73, "ObjectLockMode": "COMPLIANCE"}
delete-object --version-id R4ZJ86o5b6lH6rDnktwFANR6T6fpKkah → {"DeleteMarker": true, "VersionId": "R4ZJ86o5b6lH6rDnktwFANR6T6fpKkah"}
get-object → {"VersionId": "gQGFnb7BqoVoXhqamxaNlhYLmOnNpGNa", "ContentLength": 73, "ObjectLockMode": "COMPLIANCE"}
```

#### `personal-finance-documents-817685572750`

```text
key backup-lock-test-20261230T034924Z-10288287.txt
put-object → {"VersionId": "WN716xZw.bcnaKT1knchj4MRyQ7sNCvU", "ChecksumSHA256": "ykoLNNBRp+UL7QbgzSAi/Ykp35osLcMJzfw+FntwyQA="}
get-object-retention --version-id WN716xZw.bcnaKT1knchj4MRyQ7sNCvU → {"Retention": {"Mode": "COMPLIANCE", "RetainUntilDate": "2027-01-06T03:49:29.379Z"}}
delete-object → {"DeleteMarker": true, "VersionId": "FLF50oioQ_kDQrOaUk10dILMNNB67z9R"}
get-object --version-id WN716xZw.bcnaKT1knchj4MRyQ7sNCvU → {"VersionId": "WN716xZw.bcnaKT1knchj4MRyQ7sNCvU", "ContentLength": 68, "ObjectLockMode": "COMPLIANCE"}
put-object → {"VersionId": "l8yaTcqBryWYEhkx5.PxnxVdZ5KYSc.3", "ChecksumSHA256": "ykoLNNBRp+UL7QbgzSAi/Ykp35osLcMJzfw+FntwyQA="}
get-object → {"VersionId": "l8yaTcqBryWYEhkx5.PxnxVdZ5KYSc.3", "ContentLength": 68, "ObjectLockMode": "COMPLIANCE"}
```
