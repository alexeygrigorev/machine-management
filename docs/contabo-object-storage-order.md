# Contabo Object Storage order specification

> **CLOSED, 29 December 2026. Do not order.** Alexey decided that S3 stays. This document is kept as a record only.

29 December 2026 · AWS sandbox account `817685572750` · Proposal for Developer approval

## Order decision

Approve **one 250 GB increment in EU** at **€2.49/month before VAT** (€2.96/month with 19% German VAT). The EU S3 endpoint is `https://eu2.contabostorage.com`. Keep autoscaling off initially. Budget a second increment only if the pre-copy census or forecast shows usage reaching 80% of 250 GB (186.26 GiB) before capacity can be added. Two increments give 500 GB for **€4.98/month before VAT** (€5.93 with 19% VAT, rounded on the total). Confirm the account checkout price and region at the time of any approved order. [Contabo product pricing](https://contabo.com/en-us/object-storage/) · [Contabo price per increment](https://contabo.com/blog/introducing-all-inclusive-object-storage/) · [Contabo EU endpoint and capacity](https://docs.contabo.com/docs/storage/object-storage/)

| Initial EU capacity calculation | GiB |
| --- | ---: |
| Contabo candidate footprint from the inventory | 56.4074 |
| Additional version-history allowance | 25.0000 |
| Net growth reserve | 50.0000 |
| Planned footprint | **131.4074** |
| 250 GB, using decimal GB | 232.8306 |
| Unallocated after reserves | **101.4232** |

The inventory uses aggregate S3 storage-class metrics, which can include noncurrent versions. The live census measured 4,161 noncurrent versions and 117,957,499 bytes (0.1099 GiB) across the Contabo candidates. The 25 GiB allowance covers additional history created during overlap and after cutover. It is a planning assumption pending observed change rates and owner-approved retention. The 50 GiB reserve covers net additions and migration overhead. Subtract neither estimate from the amount to be copied. Reconcile a key/version manifest before copying, including archive restores and encryption overhead. [AWS S3 metric definitions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/metrics-dimensions.html)

Personal Finance is an open owner decision, included in the ceiling at **369 objects and 0.2992 GiB**. Hold creation and copy pending approval of migration, retention and restore access. Without it, the known Contabo footprint is **56.1082 GiB across 14 candidates**. The DataOps sponsor-private bucket lacked inventory metrics. A separate live metadata listing found zero versions and zero delete markers in that bucket. Recheck at migration time. A dash in the inventory tables denotes a missing metric. `0.0000` is a reported value rounded to four places.

<!-- summary:start -->
| Disposition | AWS source rows | Known objects | Known GiB | Unmeasured rows |
| --- | --- | --- | --- | --- |
| Contabo candidates | 15 | 25,092 | 56.4074 | 1 |
| GHCR / Storagebox | 6 | 9,748 | 79.0263 | 0 |
| Stays on AWS | 11 | 3,354 | 0.3134 | 0 |
| Inventory | 32 | 38,194 | 135.7471 | 1 |
<!-- summary:end -->

Counts and sizes come from the [AWS sandbox inventory](aws-sandbox-inventory.md#s3). System dependencies and stage numbers follow the [migration plan](aws-sandbox-migration.md#execution-order-and-estimates), with the small-app amendment applied.

## EU Contabo buckets

Each access identity below names a proposed bucket-scoped service user. Where a producer, download service or restore job needs distinct rights, give it a separate identity for the same bucket. Consumers are the proposed access paths. Confirm their exact callers and allowed operations before granting access.

Keep expiration off through staging and reconciliation. The lifecycle column specifies intended retention after parity and owner approval. Preserve original source age and filtered scopes in the retention manifest. S3 copy can reset the timestamp used for expiration, and a source filter may contain a tag or other selector beyond Contabo's documented prefix support. For version expiry, tier transitions and multipart cleanup, use an owner-approved archive and verified maintenance process wherever native parity is unproven. Keep archived versions recoverable from encrypted Storagebox, with their original object IDs and retention in the manifest.

<!-- contabo:start -->
| EU bucket | Owner | AWS source | Objects | GiB | Versioning | Lifecycle | Access | Source SSE → destination | Access identity | Consumers | Migration track |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sandbox-dapier-backups` | Dapier | `dapier-backups-817685572750` | 570 | 8.3296 | Off | 30d current expiry after backup owner approval | Private | AES256 → Provider at-rest + HTTPS | `dapier-backups` | Backup writer and isolated restore job | Stage 4 · Dapier backbone |
| `sandbox-dapier-mail` | Dapier | `dapier-mail-817685572750` | 6 | 0.0002 | Off | 30d current expiry after mail rollback sign-off | Private | AES256 → Provider at-rest + HTTPS | `dapier-mail` | Mail ingress bridge and Dapier raw MIME/attachment reader | Stage 4 · Dapier backbone |
| `sandbox-dapier-render` | Dapier | `dapier-renderartifactsbucket-opdrxkkufwjt` | 23 | 0.1431 | Off | 30d current expiry after render parity | Private | AES256 → Provider at-rest + HTTPS | `dapier-render` | Renderer, workflow and download service | Stage 4 · Dapier backbone |
| `sandbox-dapier-transcripts` | Dapier | `dapier-zoom-transcripts-817685572750` | 4 | 0.0004 | Enabled | No expiry | Private | AES256 → Provider at-rest + HTTPS | `dapier-transcripts` | Zoom transcript ingestion and workflow reader | Stage 4 · Dapier backbone |
| `sandbox-datamailer` | Datamailer | `datamailer-sandbox-817685572750-inbound-mail` | 1 | 0.0420 | Off | 14d/60d current expiry after filter and retention parity | Private | AES256 → Provider at-rest + HTTPS | `datamailer-inbound` | Datamailer/Relay-compatible ingress, archive replay | Stage 5 · Mail migration |
| `sandbox-dataops-bookkeeping` | DataOps | `dataops-v1-bookkeepingdocumentsbucket-k5bud5suzf8k` | 743 | 0.0672 | Enabled | Retain versions; source archives noncurrent at 90d | Private | aws:kms → App envelope encryption + at-rest | `dataops-bookkeeping` | Bookkeeping document service | Stage 3 · DataOps backbone |
| `sandbox-dataops-email` | DataOps | `dataops-v1-emaildocumentsbucket-1dbv70hrd4al` | 172 | 0.0320 | Enabled | Retain versions; source archives noncurrent at 90d | Private | aws:kms → App envelope encryption + at-rest | `dataops-email` | Email document and mail workflow service | Stage 3 · DataOps backbone |
| `sandbox-dataops-export` | DataOps | `dataops-v1-dataopsexportarchivebucket-iqwwwmalyjbl` | 1,690 | 0.7171 | Enabled | 90d current expiry; preserve source 90d/365d version windows | Private | AES256 → Provider at-rest + HTTPS | `dataops-export` | Export writer and authorized archive retrieval | Stage 3 · DataOps backbone |
| `sandbox-dataops-knowledge-backups` | DataOps | `dataops-knowledge-backups-817685572750-eu-west-1` | 246 | 11.1604 | Enabled | Preserve 365d noncurrent window and archive recovery | Private | AES256 → Provider at-rest + HTTPS | `dataops-knowledge-backups` | Knowledge backup/restore jobs | Stage 3 · DataOps backbone |
| `sandbox-dataops-knowledge-protected` | DataOps | `dataops-knowledge-protected-817685572750-eu-west-1` | 5,828 | 31.7786 | Enabled | Retain; source transitions at 365d | Private | AES256 → Provider at-rest + HTTPS | `dataops-knowledge-protected` | Authorized knowledge backend and worker | Stage 3 · DataOps backbone |
| `sandbox-dataops-knowledge-source` | DataOps | `dataops-knowledge-source-817685572750-eu-west-1` | 13,927 | 2.5739 | Enabled | No expiry | Private | AES256 → Provider at-rest + HTTPS | `dataops-knowledge-source` | Knowledge ingestion and indexing worker | Stage 3 · DataOps backbone |
| `sandbox-dataops-sponsor-private` | DataOps | `dataops-v1-sponsorcommunicationprivatearchivebucke-mf45dn0no2ho` | — | — | Enabled | Preserve 365d noncurrent window | Private | aws:kms → App envelope encryption + at-rest | `dataops-sponsor-private` | Dedicated sponsor-archive reader/writer | Stage 3 · DataOps backbone |
| `sandbox-dataops-task-files` | DataOps | `dataops-v1-taskfilesbucket-r1aa5zd9bdgg` | 1,512 | 1.2637 | Enabled | Retain versions; source archives noncurrent at 90d | Private | AES256 → Provider at-rest + HTTPS | `dataops-task-files` | Tasks API/MCP backend and authorized file delivery | Stage 3 · DataOps backbone |
| `sandbox-personal-finance` | Personal Finance | `personal-finance-documents-817685572750` | 369 | 0.2992 | Enabled | Retain; clean up incomplete multipart uploads | Private | AES256 → App envelope encryption + at-rest | `personal-finance-documents` | Authenticated document app and restore job | Conditional · owner decision |
| `sandbox-relay-sandbox` | Relay sandbox | `relay-sandbox-817685572750-eu-west-1-inbound-mail` | 1 | 0.0000 | Off | 60d current expiry after mail rollback sign-off | Private | AES256 → Provider at-rest + HTTPS | `relay-sandbox-mail` | Relay mail bridge, archive importer and replay worker | Stage 5 · Mail migration |
<!-- contabo:end -->

## Archive and release destinations

The shared SAM bucket contributes 71.5944 GiB to this group. Publish newly built immutable images to GHCR and archive the needed historical SAM packages and version manifests to encrypted Storagebox. The inventory bytes describe the AWS source. GHCR's eventual image size depends on what is rebuilt. The Dapier and DataOps backup buckets above are active application backup paths. The shared legacy backup bucket below goes to Storagebox.

<!-- archive:start -->
| Owner | AWS source | Objects | GiB | Destination | Migration track |
| --- | --- | --- | --- | --- | --- |
| Shared SAM deploy | `aws-sam-cli-managed-default-samclisourcebucket-dgwncwijmnpd` | 6,445 | 71.5944 | GHCR + Storagebox sandbox/deploy | Stage 1 release images and encrypted package/version archive |
| Banner Generator | `banner-generator-sandbox-outputs-032076cb`<br>`banner-generator-sandbox-templates-032076cb` | 20 | 0.0017 | Storagebox sandbox/experiments/banner | Archive experiments after owner review |
| Scanlet | `scanlet-test-data-817685572750` | 72 | 0.0092 | Storagebox sandbox/experiments/scanlet | Archive experiments after owner review |
| Datamailer | `datamailer-sandbox-817685572750-us-east-1-tfstate` | 903 | 0.0140 | Storagebox sandbox/iac-state | Stage 5 encrypted versioned IaC-state backup |
| Shared backup | `dtc-prod-data-backup-817685572750-eu-west-1` | 2,308 | 7.4070 | Storagebox sandbox/legacy-backups | Stage 5 encrypted legacy backups and escrow restore |
<!-- archive:end -->

## Stays on AWS

The amended scope keeps the confirmed small apps on AWS. DataQnA is the only small app migrating and has no S3 row. Personal Scheduler, Phone AWS Gate, OpsWorkbox, FAQ Assistant and PodWiki also have no S3 row. Both PocketShell Web sources remain on AWS and share one deferred mapping to `sandbox-pocketshell-static`. Their combined inventory is 3,089 objects and 0.1147 GiB. If reopened, preserve deploy and site paths separately until duplicate keys and consumer routes have been reconciled.

<!-- stays_on_aws:start -->
| Owner | AWS source | Objects | GiB | Previous target (deferred) | Decision |
| --- | --- | --- | --- | --- | --- |
| AI Engineering Gym | `ai-eng-gym-deploy-817685572750-eu-west-1` | 15 | 0.0726 | sandbox-ai-engineering-gym | Small-app amendment. Keep AWS source(s). |
| AI System Design Studio | `ai-sds-deploy-817685572750-eu-west-1` | 19 | 0.0076 | sandbox-ai-system-design-studio | Small-app amendment. Keep AWS source(s). |
| AISL Click | `aisl-click-artifacts-817685572750` | 8 | 0.0061 | sandbox-aisl-click | Small-app amendment. Keep AWS source(s). |
| Boulder Plan | `boulder-plan-deploy-817685572750-eu-west-1` | 9 | 0.0227 | sandbox-boulder-plan | Small-app amendment. Keep AWS source(s). |
| OpenScan | `openscan-uploads-817685572750-eu-west-1` | 99 | 0.0607 | sandbox-openscan | Small-app amendment. Keep AWS source(s). |
| PocketShell Web | `pocketshell-web-deploy-817685572750-eu-west-1`<br>`pocketshell-web-site-817685572750-eu-west-1` | 3,089 | 0.1147 | sandbox-pocketshell-static | Small-app amendment. Keep AWS source(s). |
| PocketShell Sync | `pocketshell-sync-deploy-817685572750-eu-west-1` | 38 | 0.0015 | sandbox-pocketshell-sync | Small-app amendment. Keep AWS source(s). |
| Screenshots | `sandbox-screenshots-817685572750-eu-west-1` | 69 | 0.0120 | sandbox-screenshots | Small-app amendment. Keep AWS source(s). |
| SnapTask | `snaptask-files-mm5dpg5a3lhz` | 1 | 0.0075 | sandbox-snaptask | Small-app amendment. Keep AWS source(s). |
| Solo AI Berlin | `solo-ai-berlin-deploy-817685572750-eu-west-1` | 7 | 0.0080 | sandbox-solo-ai-berlin | Small-app amendment. Keep AWS source(s). |
<!-- stays_on_aws:end -->

## Contabo documentation verification

Public Contabo sources read on **29 December 2026 UTC**. Provider documentation establishes advertised behavior. The acceptance checks below establish behavior for the actual EU account.

| Item | Finding | Source |
| --- | --- | --- |
| Region, price and increment | EU is available. The list price starts at €2.49/month and capacity increases in 250 GB steps. Contabo publishes €2.49 per 250 GB for EU. Account-specific checkout pricing is **UNVERIFIED**. | [Product](https://contabo.com/en-us/object-storage/) · [EU rate](https://contabo.com/blog/block-storage-vs-object-storage-vs-file-storage-buyers-guide/) · [Capacity increments](https://help.contabo.com/en/support/solutions/articles/103000411100-object-storage-limits-and-how-to-expand-your-capacity) |
| Included traffic and throughput | Transfer is included and advertised as unlimited. The default throughput is 10 MB/s and the documented API rate is 250 requests/second. | [Transfer pricing](https://contabo.com/en-us/object-storage/) · [Quotas](https://docs.contabo.com/docs/storage/object-storage/#quotas) |
| Buckets and objects | Defaults are 100 buckets and 3 million objects per account, with up to 5 TB per object. Contabo accepts object-count increase requests. How retained versions and delete markers count toward the object quota is **UNVERIFIED**. | [Limits](https://help.contabo.com/en/support/solutions/articles/103000411100-object-storage-limits-and-how-to-expand-your-capacity) |
| Bucket-name scope | Public path-style examples qualify the bucket name with a tenant ID. The uniqueness boundary for creating a bucket across accounts/regions is **UNVERIFIED**. Test name availability in EU and agree on any renamed bucket before copy. | [Published bucket URL format](https://help.contabo.com/en/support/solutions/articles/103000282942-can-i-setup-a-custom-domain-for-my-object-storage-) |
| S3 baseline and versioning | Object and bucket operations, multipart uploads and bucket versioning are documented, including retrieval by version ID. Preserve source version-ID mappings during copy. | [S3 API features](https://docs.contabo.com/docs/storage/object-storage/#s3-feature-support) · [Versioning](https://help.contabo.com/en/support/solutions/articles/103000282907-does-object-storage-support-versioning-) |
| Lifecycle | Current-object expiry in days, optionally by prefix, is documented. Noncurrent expiry, storage-class transitions, tag filters and incomplete multipart abort rules are **UNVERIFIED**. | [Lifecycle and limitations](https://docs.contabo.com/docs/storage/object-storage/#limitations--notes) · [Expiry example](https://help.contabo.com/en/support/solutions/articles/103000282913-does-contabo-object-storage-support-lifecycle-policies-) |
| Object Lock | Governance and Compliance are documented. Request Object Lock at creation if required. Confirm lock requirements before creating any affected bucket. | [Object Lock](https://docs.contabo.com/docs/storage/object-storage/#s3-feature-support) |
| Server-side encryption | TLS and service encryption at rest are documented. S3 SSE-S3/SSE-KMS/SSE-C headers, configurable bucket encryption and customer-managed keys are **UNVERIFIED**. Preserve sensitive content with application-layer envelope encryption and independently recoverable keys. | [Encryption and API features](https://docs.contabo.com/docs/storage/object-storage/#key-features) |
| Bucket policy and key scope | Per-user S3 credentials and per-bucket policies with user principals are documented. Bucket policies restrict the user behind the key. A key that is itself bound to one bucket without a policy is **UNVERIFIED**. | [Contabo API, Users Object Storage Credentials](https://api.contabo.com/#tag/Users-Object-Storage-Credentials) · [Bucket restriction example](https://help.contabo.com/en/support/solutions/articles/103000282920-can-i-restrict-users-to-specific-buckets-in-contabos-object-storage-) |
| Public access and presigned URLs | ACLs and public links are documented, as are standard presigned URLs. AWS-style Block Public Access API parity is **UNVERIFIED**. Keep sharing disabled and verify anonymous denial. | [S3 API features](https://docs.contabo.com/docs/storage/object-storage/#s3-feature-support) · [Public sharing controls](https://help.contabo.com/en/support/solutions/articles/103000282817-how-do-i-share-object-storage-with-the-public-) |
| Event notifications | Contabo product documentation gives no notification API guarantees. Support and delivery semantics are **UNVERIFIED**. Route app-owned writes through a durable outbox and use authenticated mail bridge delivery with deduplication. | [S3 API feature list](https://docs.contabo.com/docs/storage/object-storage/#s3-feature-support) |
| CORS | Contabo documents bucket CORS configuration via S3. Rehearse DataOps task-file browser uploads with the exact app origin and headers. | [Contabo CORS FAQ](https://contabo.com/en-us/object-storage/) |

### Isolation and encryption

Use dedicated S3 users, restrict bucket and object actions with per-bucket policies, and explicitly deny access to unrelated workloads. Contabo's example assigns an S3 read/write role and then denies access on the other bucket, so installing an allow on the intended bucket alone is insufficient. Verify the policy and anonymous defaults before exposing credentials. Include existing account buckets in the effective-access review and require a check whenever a user or bucket is added. Keep account-admin, policy and retention credentials in operator custody. Separate key custody for each KMS-origin workload, especially sponsor-private, and test encrypted restore with the keys required to read historical versions. Use authenticated app downloads for encrypted records that must be decrypted for callers.

If effective per-bucket isolation fails on the EU account, keep the S3 credential in a private gateway. Authenticate callers, map each identity to fixed allowed bucket/actions, reject caller-supplied bucket overrides and test the same denial matrix at the gateway. Use short-lived mediated downloads, and retain separate application encryption keys for sensitive buckets. This keeps the storage bill at **€2.49/month before VAT** if the existing compute headroom is approved, with an estimated **2–4 engineer-days** to wire, test and document the gateway plus ongoing monitoring. Gateway compromise would expose the underlying S3 credential's wider scope. If the owner requires provider-enforced separation, defer the affected buckets pending proof and pricing for independent tenant boundaries.

## AWS metadata refresh

The default credential was confirmed with STS in account `817685572750`. The [32-bucket snapshot](aws-sandbox-s3-metadata.json) ran from **12:24:12 to 12:25:55 UTC**. It contains bucket-level versioning, lifecycle action settings, default SSE mode, all four public access block settings, CORS rule shape, notification type and events, and aggregate noncurrent bytes. Filter values, origins, destination ARNs, object keys and version IDs are omitted. Source owners must recover the exact filters, CORS headers and consumer identities before reproducing policies.

- All 32 buckets had the four public access block flags enabled. Default encryption was AES256 on 28 and `aws:kms` on four. Versioning was enabled on 14. The other 18 reported no versioning status.
- Seventeen buckets reported lifecycle rules. Two had CORS: DataOps task files (single origin, PUT) and SnapTask (single origin, GET/PUT/HEAD). SnapTask stays on AWS.
- Dapier mail had a Lambda notification for object creation. Relay sandbox inbound had a filtered SQS notification for object creation. Datamailer inbound had no bucket notification. Reconcile the mail routes with owners and exercise the durable delivery path before switching.
- All 14 version listings completed within the cap, using 43 metadata pages. Across all buckets, the listings measured **6,442 noncurrent versions and 254,314,093 bytes**. This counts stored noncurrent payload sizes and excludes delete-marker size and service storage overhead. The refresh is a live sweep, so a migration still needs a fenced manifest.

## Post-order acceptance checklist

Run in EU on disposable buckets and synthetic fixtures after approval. Keep evidence of expected timestamps, digests and response codes with credentials and presigned URLs redacted.

- [ ] **Create and isolate.** Confirm region, invoice and quota. Create two private test buckets and distinct service users. Verify name availability for the planned buckets. Confirm Object Lock at creation if needed. Install reviewed policies before sharing credentials.
- [ ] **Put, get and delete.** Upload a fixture, list and read it, verify checksum, delete it with the designated role and verify expected post-delete behavior. Test ordinary and multipart writes as required. Verify anonymous list and raw GET fail. Verify encrypted restore and denied decryption for an unauthorized identity.
- [ ] **Versioning.** Enable it on the versioned test bucket. Put two different contents at the same key, read both by version ID, delete current and verify the delete marker and recovery of the previous version. Verify runtime credentials cannot permanently delete versions unless that is an approved duty.
- [ ] **Lifecycle.** Put a short expiry rule on a disposable prefix, read the rule back and wait for an eligible fixture to expire. Confirm the adjacent control object survives and observe the version/delete-marker behavior for versioned buckets. Prove any additional rule or maintenance procedure relied on by the migration before using it on imported data.
- [ ] **Denied cross-bucket access.** With each workload credential, prove approved operations work on its bucket and receive access denial on unrelated buckets for list, get, put and delete. Test a known existing fixture for each read probe. Also deny policy/ACL edits, public sharing and version/retention administration for runtime users. Repeat after rotation and before any new bucket is exposed.
- [ ] **Presigned URL and CORS.** Test HTTPS GET with a short TTL, confirm it fails after expiration, and prove that unsigned access, a different object key and an unapproved bucket are refused. For browser PUT, check allowed/denied preflights and the exact headers and methods the app sends.
- [ ] **Consumer parity and restore.** Rehearse notification replacement with one duplicate delivery and one retry, verify byte/version manifest and decrypt fixtures, and demonstrate independent archive recovery. Keep AWS authoritative until the signed-off tests and rollback window are in place.

The [machine-readable bucket manifest](contabo-object-storage-buckets.json) carries the same mappings and inventory values. Run `python3 scripts/check-contabo-object-storage.py` from the repository root to verify coverage and sums.
