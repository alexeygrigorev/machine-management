# AWS sandbox inventory and December cost allocation

Snapshot on 2026-12-29 UTC, using the default role after STS confirmed sandbox account 817685572750. The sweep covers all 17 enabled commercial Regions, plus global S3, CloudFront and Route 53 lists. December metrics cover December 1–28 inclusive. The last activity column uses daily buckets starting October 1, UTC. A dash means no positive datapoint or no available sample. Item counts and queue depths are approximate. Fallbacks, DLQs and archives can be essential even with zero events. Traffic counts can include polling, synthetic checks and bots.

A is the production backbone. B is an active app, dependency or retained dataset. C is verified unused. C? is a dormant experiment candidate pending owner and reference checks. See the [migration plan](aws-sandbox-migration.md) for shutdown gates and execution order.

## Cost by owning system

Cost Explorer estimated unblended USD, linked account 817685572750, December 1–28. Gross includes tax allocated in proportion to estimated pretax cost. Cent rounding can affect subtotals. Resource dollar amounts allocate the billed lines and may differ from avoidable cash savings.

| System | Class | DynamoDB | Lambda | CloudFront | S3 | KMS | Other | Tax | Gross |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DataOps | A | $24.84 | $3.94 | $0.94 | $0.66 | $2.62 | $1.13 | $6.49 | $40.63 |
| Dapier | A | $15.41 | $5.47 | $0.00 | $0.14 | $0.00 | $3.82 | $4.72 | $29.57 |
| Shared / unresolved | Shared | $0.00 | $0.09 | $0.00 | $3.14 | $5.40 | $3.44 | $2.29 | $14.35 |
| Hub edge | B | $0.00 | $0.00 | $11.17 | $0.00 | $0.00 | $0.00 | $2.12 | $13.29 |
| DataQnA | B | $0.11 | $0.04 | $0.00 | $0.00 | $0.00 | $1.22 | $0.26 | $1.63 |
| Shared SAM deploy | B | $0.00 | $0.00 | $0.00 | $1.27 | $0.00 | $0.00 | $0.24 | $1.51 |
| Shared OAuth | B | $0.02 | $0.03 | $0.00 | $0.00 | $0.88 | $0.03 | $0.18 | $1.15 |
| Shared team secrets | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.87 | $0.00 | $0.17 | $1.04 |
| Shared DNS | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.84 | $0.16 | $1.00 |
| AISL Click | B | $0.00 | $0.00 | $0.01 | $0.00 | $0.00 | $0.52 | $0.10 | $0.64 |
| PocketShell Web | B | $0.00 | $0.00 | $0.01 | $0.01 | $0.00 | $0.51 | $0.10 | $0.63 |
| Personal Scheduler | B | $0.01 | $0.08 | $0.00 | $0.00 | $0.00 | $0.42 | $0.10 | $0.60 |
| Arkadij DNS | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.50 | $0.10 | $0.60 |
| Duplicate DNS zone | C | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.50 | $0.09 | $0.59 |
| Relay sandbox | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.33 | $0.06 | $0.40 |
| Phone AWS Gate | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.14 | $0.03 | $0.17 |
| Shared backup | B | $0.00 | $0.00 | $0.00 | $0.14 | $0.00 | $0.00 | $0.03 | $0.17 |
| Banner Generator | C? | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.09 | $0.02 | $0.11 |
| Legacy FAQ Agent | C? | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.06 | $0.01 | $0.08 |
| PocketShell Sync | B | $0.01 | $0.01 | $0.00 | $0.00 | $0.00 | $0.02 | $0.01 | $0.04 |
| Solo AI Berlin | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.01 |
| AI System Design Studio | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.01 |
| AI Engineering Gym | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.01 |
| Personal Finance | B | $0.00 | $0.00 | $0.00 | $0.01 | $0.00 | $0.00 | $0.00 | $0.01 |
| SnapTask | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Boulder Plan | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| OpsWorkbox | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| OpenScan | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Datamailer | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Screenshots | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| FAQ Assistant | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Scanlet | C? | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| PodWiki | B | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Fitness Tracker | C? | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| Legacy Ops Docs | C? | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 | $0.00 |
| **Total** |  | $40.41 | $9.66 | $12.15 | $5.37 | $9.78 | $13.60 | $17.28 | $108.24 |

Allocation weights use December table + GSI metered capacity and current PITR-table size; Lambda invocations and duration × memory by Region/architecture (billed duration and storage can differ); CloudFront requests/downloaded bytes (geography, proxy traffic, and free tiers can change marginal savings); API request counts; S3 byte-days by storage class; Route 53 flat zone fees and query counts; SQS send/receive/empty-receive/delete proxy; CloudWatch current alarm counts; X-Ray invocations on active-tracing Lambda functions; and ECR reported image bytes (layers can be shared). KMS key-months use current customer-managed keys and recorded rotations. Shared team-secrets KMS decrypt activity was mostly DataOps in the latest capped sample, with Personal Scheduler also present. KMS symmetric requests, S3 requests/egress, SES sending, EBS snapshots, CloudWatch metric charges and unmeasured Lambda egress remain in Shared / unresolved. A resource-level Cost Explorer probe for KMS returned AccessDeniedException because the payer has not opted into resource-level data. No billing settings were changed. Alarm and billing name prefixes supply ownership where available.

### Cost Explorer service and usage type

Positive unblended lines appear below. This includes fractions of a cent for reconciliation.

| Service | Usage type | USD |
| --- | --- | --- |
| AWS Cost Explorer | USE1-APIRequest | 0.050000 |
| AWS Key Management Service | eu-north-1-KMS-Requests | 0.000006 |
| AWS Key Management Service | eu-west-1-KMS-Keys | 3.499997 |
| AWS Key Management Service | eu-west-1-KMS-Requests | 5.387460 |
| AWS Key Management Service | us-east-1-KMS-Keys | 0.876344 |
| AWS Key Management Service | us-east-1-KMS-Requests | 0.008295 |
| AWS Key Management Service | us-east-1-KMS-Requests-Asymmetric-RSA_2048 | 0.007095 |
| AWS Lambda | EU-DataTransfer-Out-Bytes | 0.073838 |
| AWS Lambda | EU-Lambda-GB-Second | 3.914857 |
| AWS Lambda | EU-Lambda-GB-Second-ARM | 5.411941 |
| AWS Lambda | EU-Lambda-Storage-GB-Second | 0.024984 |
| AWS Lambda | EU-Lambda-Storage-GB-Second-ARM | 0.001462 |
| AWS Lambda | EU-Request | 0.123224 |
| AWS Lambda | EU-Request-ARM | 0.069176 |
| AWS Lambda | EU-USE1-AWS-Out-Bytes | 0.012827 |
| AWS Lambda | Lambda-GB-Second-ARM | 0.023826 |
| AWS Lambda | Request-ARM | 0.004893 |
| AWS Lambda | USE1-EU-AWS-Out-Bytes | 0.000553 |
| AWS Payment Cryptography | EU-Requests | 0.000800 |
| AWS Secrets Manager | EU-AWSSecretsManager-APIRequests | 0.000010 |
| AWS X-Ray | EUW1-XRay-TracesStored | 2.862400 |
| Amazon API Gateway | DataTransfer-Out-Bytes | 0.000988 |
| Amazon API Gateway | EU-ApiGatewayHttpRequest | 0.615390 |
| Amazon API Gateway | EU-DataTransfer-Out-Bytes | 0.173083 |
| Amazon API Gateway | USE1-ApiGatewayHttpRequest | 0.032571 |
| Amazon CloudFront | AP-DataTransfer-Out-OBytes | 0.000000 |
| Amazon CloudFront | AP-Requests-HTTPS-Proxy | 0.000005 |
| Amazon CloudFront | AP-Requests-Tier1 | 0.000215 |
| Amazon CloudFront | AP-Requests-Tier2-HTTPS | 0.002221 |
| Amazon CloudFront | CA-DataTransfer-Out-Bytes | 0.011477 |
| Amazon CloudFront | CA-DataTransfer-Out-OBytes | 0.000002 |
| Amazon CloudFront | CA-Requests-HTTPS-Proxy | 0.000029 |
| Amazon CloudFront | CA-Requests-Tier1 | 0.000023 |
| Amazon CloudFront | CA-Requests-Tier2-HTTPS | 0.016256 |
| Amazon CloudFront | EU-DataTransfer-Out-Bytes | 0.130240 |
| Amazon CloudFront | EU-DataTransfer-Out-OBytes | 0.376721 |
| Amazon CloudFront | EU-Requests-HTTP-Proxy | 0.001091 |
| Amazon CloudFront | EU-Requests-HTTPS-Proxy | 1.139766 |
| Amazon CloudFront | EU-Requests-Tier1 | 0.004892 |
| Amazon CloudFront | EU-Requests-Tier2-HTTPS | 9.956177 |
| Amazon CloudFront | Executions-CloudFrontFunctions | 0.000559 |
| Amazon CloudFront | IN-Requests-Tier2-HTTPS | 0.000032 |
| Amazon CloudFront | JP-Requests-Tier1 | 0.000006 |
| Amazon CloudFront | JP-Requests-Tier2-HTTPS | 0.000395 |
| Amazon CloudFront | US-DataTransfer-Out-Bytes | 0.130659 |
| Amazon CloudFront | US-DataTransfer-Out-OBytes | 0.001299 |
| Amazon CloudFront | US-Requests-HTTP-Proxy | 0.000024 |
| Amazon CloudFront | US-Requests-HTTPS-Proxy | 0.015266 |
| Amazon CloudFront | US-Requests-Tier1 | 0.001486 |
| Amazon CloudFront | US-Requests-Tier2-HTTPS | 0.358425 |
| Amazon CloudFront | ZA-Requests-Tier1 | 0.000005 |
| Amazon CloudFront | ZA-Requests-Tier2-HTTPS | 0.000012 |
| Amazon DynamoDB | EU-ReadRequestUnits | 27.940225 |
| Amazon DynamoDB | EU-TimedPITRStorage-ByteHrs | 0.395272 |
| Amazon DynamoDB | EU-WriteRequestUnits | 12.052454 |
| Amazon DynamoDB | ReadRequestUnits | 0.003035 |
| Amazon DynamoDB | USE1-TimedPITRStorage-ByteHrs | 0.000004 |
| Amazon DynamoDB | WriteRequestUnits | 0.014371 |
| Amazon EC2 Container Registry (ECR) | EU-TimedStorage-ByteHrs | 0.616439 |
| Amazon Route 53 | DNS-Queries | 0.353420 |
| Amazon Route 53 | HostedZone | 2.500000 |
| Amazon Simple Email Service | DataTransfer-Out-Bytes | 0.002185 |
| Amazon Simple Email Service | Recipients | 1.128900 |
| Amazon Simple Email Service | Recipients-EC2 | 0.044400 |
| Amazon Simple Email Service | Recipients-MailboxSim | 0.064000 |
| Amazon Simple Notification Service | DataTransfer-Out-Bytes | 0.000650 |
| Amazon Simple Notification Service | EU-DataTransfer-Out-Bytes | 0.000014 |
| Amazon Simple Notification Service | EU-Requests-Tier1 | 0.000101 |
| Amazon Simple Queue Service | EU-DataTransfer-Out-Bytes | 0.000808 |
| Amazon Simple Queue Service | EU-Requests-Tier1 | 0.616523 |
| Amazon Simple Storage Service | DataTransfer-Out-Bytes | 0.000019 |
| Amazon Simple Storage Service | EU-DataTransfer-Out-Bytes | 0.150810 |
| Amazon Simple Storage Service | EU-Requests-Tier1 | 0.076590 |
| Amazon Simple Storage Service | EU-Requests-Tier2 | 2.894987 |
| Amazon Simple Storage Service | EU-Requests-Tier4 | 0.000020 |
| Amazon Simple Storage Service | EU-TimedStorage-ByteHrs | 2.220301 |
| Amazon Simple Storage Service | EU-TimedStorage-SIA-ByteHrs | 0.009953 |
| Amazon Simple Storage Service | EU-USE1-AWS-Out-Bytes | 0.005902 |
| Amazon Simple Storage Service | EU-USW2-AWS-Out-Bytes | 0.008725 |
| Amazon Simple Storage Service | EUN1-Requests-Tier1 | 0.000035 |
| Amazon Simple Storage Service | Requests-Tier1 | 0.000305 |
| Amazon Simple Storage Service | Requests-Tier2 | 0.000026 |
| Amazon Simple Storage Service | TimedStorage-ByteHrs | 0.001172 |
| AmazonCloudWatch | EU-CW:AlarmMonitorUsage | 2.383871 |
| AmazonCloudWatch | EU-CW:GMD-Metrics | 0.003320 |
| AmazonCloudWatch | EU-CW:MetricMonitorUsage | 1.194355 |
| EC2 - Other | EBS:SnapshotUsage | 0.648208 |
| EC2 - Other | EU-EBS:SnapshotUsage | 0.304584 |
| Tax | NoUsageType | 17.280000 |

## DynamoDB
All 50 tables use on-demand capacity. The current eu-west-1 enumeration returned 19 Dapier tables, 19 DataOps tables and 10 others. R/W are December consumed units including GSIs. P/S/T denote PITR, stream and TTL.
| Region | Table | Owner | Items | Bytes | P/S/T | R | W | Last R/W | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | ai-engineering-gym-reviews | AI Engineering Gym | 0 | 0 | —/—/— | 0 | 0 | — | $0.00 |
| eu-west-1 | boulder-plan-progress | Boulder Plan | 0 | 0 | Y/—/— | 0 | 0 | — | $0.00 |
| eu-west-1 | dapier-ApiTokensTable-1AU392XHJTHV8 | Dapier | 8 | 2,545 | Y/—/— | 53,642 | 106,956 | 2026-12-28 | $0.08 |
| eu-west-1 | dapier-AuditTable-GN4UU9ZWSU36 | Dapier | 172,894 | 35,742,018 | Y/—/Y | 85,776 | 92,629 | 2026-12-28 | $0.08 |
| eu-west-1 | dapier-ConnectionsTable-1T12U5SGC7VQU | Dapier | 24 | 18,251 | Y/—/— | 179,124 | 46 | 2026-12-28 | $0.02 |
| eu-west-1 | dapier-CredentialsTable-1WINTP4LOM0ZV | Dapier | 31 | 14,392 | Y/—/— | 138,956 | 5,109 | 2026-12-28 | $0.02 |
| eu-west-1 | dapier-CursorsTable-1MMC93ODE9XIS | Dapier | 17 | 6,762 | Y/—/Y | 123,504 | 338,503 | 2026-12-28 | $0.25 |
| eu-west-1 | dapier-DeviceSessionsTable-XJP1YPTGVR6Q | Dapier | 3 | 565 | Y/—/Y | 10,134 | 26,068 | 2026-12-28 | $0.02 |
| eu-west-1 | dapier-DigestsTable-161Z87TEACIY7 | Dapier | 0 | 0 | Y/—/— | 56 | 0 | 2026-12-28 | $0.00 |
| eu-west-1 | dapier-EmailFromTable-HYWW1AT5QJYX | Dapier | 6 | 771 | Y/—/— | 38,890 | 0 | 2026-12-28 | $0.01 |
| eu-west-1 | dapier-ExecutionsTable-1979GG3M1G3ON | Dapier | 663,865 | 1,818,376,593 | Y/—/Y | 4,339,004 | 7,161,890 | 2026-12-28 | $5.78 |
| eu-west-1 | dapier-GrantsTable-19CC13USMZX1U | Dapier | 25 | 7,203 | Y/—/Y | 89,158 | 11 | 2026-12-28 | $0.01 |
| eu-west-1 | dapier-HookTriggersTable-16ROH7HPVGC0M | Dapier | 17 | 6,936 | Y/—/— | 37,182 | 2 | 2026-12-28 | $0.01 |
| eu-west-1 | dapier-HostTasksTable-1U2NTQ64Q54PF | Dapier | 33 | 460,835 | Y/—/Y | 0 | 0 | 2026-11-02 | $0.00 |
| eu-west-1 | dapier-PaidApiUsageTable-16JCD4WLDCZ4H | Dapier | 449 | 193,552 | Y/—/— | 610 | 147 | 2026-12-28 | $0.00 |
| eu-west-1 | dapier-PollTriggersTable-WKT0NBGSAJRG | Dapier | 6 | 3,006 | Y/—/— | 61,592 | 3 | 2026-12-28 | $0.01 |
| eu-west-1 | dapier-PublishedWorkflowsTable-CGNT6RVYDT3O | Dapier | 272 | 1,406,742 | Y/—/— | 28,983,510 | 1,944 | 2026-12-28 | $4.03 |
| eu-west-1 | dapier-ScheduleTriggersTable-F6MFBUR87DMF | Dapier | 3 | 8,562 | Y/—/— | 6,936 | 54,520 | 2026-12-28 | $0.04 |
| eu-west-1 | dapier-StorageTable-L04XI6JHI016 | Dapier | 67 | 99,389 | Y/—/Y | 202,845 | 5,679 | 2026-12-28 | $0.03 |
| eu-west-1 | dapier-TaskUsageTable-XH5J6HOC2CJP | Dapier | 75 | 3,749 | Y/—/— | 484,466 | 939,946 | 2026-12-28 | $0.72 |
| eu-west-1 | dapier-TriggerInboxTable-1OAL64BRNM486 | Dapier | 37,282 | 1,244,863,162 | Y/—/Y | 5,695,284 | 4,847,176 | 2026-12-28 | $4.30 |
| eu-west-1 | dataops-v1-artifacts | DataOps | 2,616 | 26,391,874 | Y/—/— | 1,546,511 | 974,396 | 2026-12-28 | $0.89 |
| eu-west-1 | dataops-v1-audit-events | DataOps | 113,435 | 34,166,053 | Y/—/Y | 30,769 | 110,372 | 2026-12-28 | $0.08 |
| eu-west-1 | dataops-v1-bookkeeping | DataOps | 4,180 | 2,739,773 | Y/—/— | 6,345,196 | 3,290 | 2026-12-28 | $0.88 |
| eu-west-1 | dataops-v1-books | DataOps | 0 | 0 | Y/—/— | 72 | 0 | 2026-12-28 | $0.00 |
| eu-west-1 | dataops-v1-calendar | DataOps | 398 | 462,101 | Y/—/— | 2,152,390 | 35,942 | 2026-12-28 | $0.32 |
| eu-west-1 | dataops-v1-cards | DataOps | 240 | 1,650,447 | Y/Y/— | 6,149,140 | 389,495 | 2026-12-28 | $1.12 |
| eu-west-1 | dataops-v1-files | DataOps | 1,200 | 878,683 | Y/—/— | 18,490 | 1,402 | 2026-12-28 | $0.00 |
| eu-west-1 | dataops-v1-intake | DataOps | 159 | 286,540 | Y/—/— | 114,928 | 1,171 | 2026-12-28 | $0.02 |
| eu-west-1 | dataops-v1-marketing | DataOps | 793 | 1,377,415 | Y/—/— | 1,344,653 | 17,454 | 2026-12-28 | $0.20 |
| eu-west-1 | dataops-v1-newsletter-slots | DataOps | 689 | 835,752 | Y/—/— | 139,642 | 1,640 | 2026-12-28 | $0.02 |
| eu-west-1 | dataops-v1-notifications | DataOps | 1,328 | 800,921 | Y/—/— | 3,718 | 91 | 2026-12-02 | $0.00 |
| eu-west-1 | dataops-v1-people | DataOps | 14 | 12,038 | Y/—/— | 857 | 16 | 2026-12-28 | $0.00 |
| eu-west-1 | dataops-v1-podcast-episodes | DataOps | 221 | 237,743 | Y/—/— | 523,998 | 249 | 2026-12-28 | $0.07 |
| eu-west-1 | dataops-v1-secrets | DataOps | 154 | 122,778 | Y/—/— | 446,900 | 122 | 2026-12-28 | $0.06 |
| eu-west-1 | dataops-v1-sessions | DataOps | 56 | 20,216 | —/—/Y | 13,147 | 33,274 | 2026-12-28 | $0.02 |
| eu-west-1 | dataops-v1-sponsor-crm | DataOps | 15,796 | 12,430,441 | Y/—/Y | 2,251,579 | 23,544 | 2026-12-28 | $0.33 |
| eu-west-1 | dataops-v1-tasks | DataOps | 8,494 | 59,173,319 | Y/—/— | 122,346,486 | 964,743 | 2026-12-28 | $17.68 |
| eu-west-1 | dataops-v1-templates | DataOps | 67 | 1,752,814 | Y/—/— | 9,374,424 | 1,245,791 | 2026-12-28 | $2.17 |
| eu-west-1 | dataops-v1-users | DataOps | 26 | 49,192 | Y/—/— | 6,814,490 | 8,187 | 2026-12-28 | $0.95 |
| eu-west-1 | dataqna | DataQnA | 1,906 | 441,594 | Y/—/Y | 819,342 | 1,089 | 2026-12-28 | $0.11 |
| eu-west-1 | fitness-tracker-Table-1GVLAWN8EFEJ9 | Fitness Tracker | 5 | 518 | Y/—/— | 0 | 0 | 2026-10-04 | $0.00 |
| eu-west-1 | opsworkbox-funnel | OpsWorkbox | 123 | 22,530 | Y/—/Y | 42 | 834 | 2026-12-28 | $0.00 |
| eu-west-1 | personal-scheduler | Personal Scheduler | 148 | 61,213 | Y/—/Y | 39,174 | 10,985 | 2026-12-28 | $0.01 |
| eu-west-1 | phone-aws-gate | Phone AWS Gate | 0 | 0 | —/—/Y | 7,725 | 90 | 2026-12-28 | $0.00 |
| eu-west-1 | pocketshell-sync-settings | PocketShell Sync | 18 | 14,308 | Y/—/Y | 12,330 | 6,027 | 2026-12-18 | $0.01 |
| eu-west-1 | snaptask-Tasks-1A88F7H5W286 | SnapTask | 6 | 3,958 | Y/Y/Y | 0 | 0 | 2026-10-10 | $0.00 |
| eu-west-1 | solo-ai-berlin-ApplicationsTable-LO3V4SR2KKXE | Solo AI Berlin | 0 | 0 | —/—/Y | 0 | 0 | — | $0.00 |
| us-east-1 | datamailer-sandbox-inbound-email-idempotency | Datamailer | 106 | 21,859 | Y/—/— | 0 | 0 | 2026-10-24 | $0.00 |
| us-east-1 | dtcdev-shared-auth-oauth | Shared OAuth | 1,776 | 599,085 | —/—/Y | 24,340 | 23,033 | 2026-12-28 | $0.02 |

## Lambda and Function URLs
Function URL auth mode NONE leaves application auth and edge protections as migration checks. Keep the existing URL contract until callers use the replacement. A dash in the URL column means no Function URL returned.
| Region | Function | Owner | Runtime | Function URL | Dec invocations | Last invoked | Dec URL requests | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | ai-engineering-gym | AI Engineering Gym | python3.12 | — | 9,912 | 2026-12-28 | — | $0.00 |
| eu-west-1 | ai-systmem-design-studio | AI System Design Studio | nodejs22.x | — | 11,055 | 2026-12-28 | — | $0.00 |
| eu-west-1 | aisl-click-redirector | AISL Click | provided.al2023 | — | 13,044 | 2026-12-28 | — | $0.00 |
| eu-west-1 | banner-generator-sandbox | Banner Generator | Image | NONE/BUFFERED | 0 | 2026-11-05 | 0 | $0.00 |
| eu-west-1 | boulder-plan | Boulder Plan | nodejs24.x | — | 8,981 | 2026-12-28 | — | $0.00 |
| eu-west-1 | dapier-AlarmNotifyFunction-qknz5UP9S6xO | Dapier | python3.12 | — | 180 | 2026-12-28 | — | $0.00 |
| eu-west-1 | dapier-BackupFunction-2fIBLxdqAD2B | Dapier | python3.12 | — | 28 | 2026-12-28 | — | $0.16 |
| eu-west-1 | dapier-ConnectionDigestFunction-0myMrMBI4MUs | Dapier | python3.12 | — | 28 | 2026-12-28 | — | $0.00 |
| eu-west-1 | dapier-DropboxResolverFunction-Ft6GL0NGpDZ9 | Dapier | python3.12 | — | 0 | — | — | $0.00 |
| eu-west-1 | dapier-EmailIngressFunction-k0mJKyx4OUQU | Dapier | python3.12 | — | 0 | 2026-11-02 | — | $0.00 |
| eu-west-1 | dapier-EmailRefusalHeartbeatFunction-XF0RRRECW1FK | Dapier | python3.12 | — | 40,320 | 2026-12-28 | — | $0.03 |
| eu-west-1 | dapier-ErrorDigestFunction-O91hSyMYiT1I | Dapier | python3.12 | — | 28 | 2026-12-28 | — | $0.00 |
| eu-west-1 | dapier-HtmlRendererFunction-s5wWD6uc7J6v | Dapier | Image | — | 6 | 2026-12-24 | — | $0.00 |
| eu-west-1 | dapier-IngressFunction-6H2i2iRMAWN9 | Dapier | python3.12 | — | 308,634 | 2026-12-28 | — | $0.53 |
| eu-west-1 | dapier-TelegramHealthFunction-tDrIFzY4YVMj | Dapier | python3.12 | — | 8,064 | 2026-12-28 | — | $0.08 |
| eu-west-1 | dapier-WorkerFunction-MQiKo69YkFKA | Dapier | python3.12 | — | 218,160 | 2026-12-28 | — | $4.67 |
| eu-west-1 | dapier-YouTubeSubscriptionFunction-AXtkTESFW8Cv | Dapier | python3.12 | — | 7 | 2026-12-26 | — | $0.00 |
| eu-west-1 | dataops-card-banner-renderer | DataOps | Image | — | 11 | 2026-12-05 | — | $0.00 |
| eu-west-1 | dataops-v1-BackendFunction-tl4mKPLYblY3 | DataOps | nodejs24.x | NONE/BUFFERED | 1,043,861 | 2026-12-28 | 1,010,680 | $3.86 |
| eu-west-1 | dataops-v1-KnowledgeWorkerFunction-MJx87cD4hMbx | DataOps | nodejs24.x | — | 97 | 2026-12-28 | — | $0.08 |
| eu-west-1 | dataops-v1-McpFunction-CJL9XgEXkOWy | DataOps | nodejs24.x | NONE/BUFFERED | 723 | 2026-12-25 | 723 | $0.00 |
| eu-west-1 | dataops-v1-SponsorPrivateArchiveFunction-XtdZeVp63YGY | DataOps | nodejs24.x | — | 0 | — | — | $0.00 |
| eu-west-1 | dataqna-AdminFunction-4tKYrfWKnrjt | DataQnA | python3.12 | — | 40 | 2026-12-24 | — | $0.00 |
| eu-west-1 | dataqna-PublicFunction-YYDlmYlJ34Un | DataQnA | python3.12 | — | 217,380 | 2026-12-28 | — | $0.04 |
| eu-west-1 | dtc-operations-full-sandbox-DocsFullAppFunction-0jXFEv34XzeZ | Legacy Ops Docs | python3.14 | NONE/BUFFERED | 0 | — | 0 | $0.00 |
| eu-west-1 | faq-agent-lambda-FaqAgentFunction-c9be3CFiSzEj | Legacy FAQ Agent | Image | NONE/RESPONSE_STREAM | 0 | — | 0 | $0.00 |
| eu-west-1 | faq-assistant | FAQ Assistant | python3.14 | NONE/BUFFERED | 92 | 2026-12-28 | 92 | $0.00 |
| eu-west-1 | fitness-tracker-Api-WK7IeHODB9u9 | Fitness Tracker | nodejs24.x | NONE/BUFFERED | 0 | 2026-10-15 | 0 | $0.00 |
| eu-west-1 | opsworkbox-funnel-report | OpsWorkbox | python3.13 | — | 36 | 2026-12-28 | — | $0.00 |
| eu-west-1 | opsworkbox-lead-collector | OpsWorkbox | python3.13 | — | 355 | 2026-12-28 | — | $0.00 |
| eu-west-1 | personal-scheduler-AdminFunction-EdhPx9jQgpMw | Personal Scheduler | python3.12 | — | 167 | 2026-12-27 | — | $0.00 |
| eu-west-1 | personal-scheduler-PublicFunction-C0mWEiIHdhPV | Personal Scheduler | python3.12 | — | 2,783 | 2026-12-28 | — | $0.00 |
| eu-west-1 | personal-scheduler-WorkerFunction-pXRmXGJEVWnI | Personal Scheduler | python3.12 | — | 8,079 | 2026-12-28 | — | $0.08 |
| eu-west-1 | phone-aws-vendor | Phone AWS Gate | python3.13 | NONE/BUFFERED | 10,153 | 2026-12-28 | 10,153 | $0.00 |
| eu-west-1 | pocketshell-sync | PocketShell Sync | nodejs22.x | — | 13,548 | 2026-12-27 | — | $0.01 |
| eu-west-1 | pocketshell-web-bridge | PocketShell Web | nodejs22.x | — | 0 | — | — | $0.00 |
| eu-west-1 | podwiki-search | PodWiki | python3.14 | NONE/BUFFERED | 18 | 2026-12-16 | 18 | $0.00 |
| eu-west-1 | sandbox-screenshots-upload | Screenshots | python3.12 | NONE/BUFFERED | 0 | 2026-10-06 | 0 | $0.00 |
| eu-west-1 | snaptask-api | SnapTask | python3.13 | NONE/BUFFERED | 3,744 | 2026-12-28 | 3,744 | $0.00 |
| eu-west-1 | snaptask-webhooks | SnapTask | python3.13 | — | 0 | 2026-10-24 | — | $0.00 |
| eu-west-1 | solo-ai-berlin | Solo AI Berlin | python3.12 | — | 11,591 | 2026-12-28 | — | $0.00 |
| us-east-1 | dtcdev-shared-auth-DomainGuardFunction-xRNrSOKfhFc4 | Shared OAuth | python3.13 | — | 150 | 2026-12-27 | — | $0.00 |
| us-east-1 | dtcdev-shared-auth-McpOAuthFunction-sAdjKNAkMU27 | Shared OAuth | python3.13 | — | 32,737 | 2026-12-28 | — | $0.03 |

### Event source mappings
| Region | Source | Function | State |
| --- | --- | --- | --- |
| eu-west-1 | table/dataops-v1-cards/stream/2026-12-05T19:58:44.260 | dataops-v1-BackendFunction-tl4mKPLYblY3 | Enabled |
| eu-west-1 | table/snaptask-Tasks-1A88F7H5W286/stream/2026-10-02T12:43:20.933 | snaptask-webhooks | Enabled |
| eu-west-1 | personal-scheduler-WorkQueue-v2SgQ0lazbUK | personal-scheduler-WorkerFunction-pXRmXGJEVWnI | Enabled |
| eu-west-1 | dapier-DropboxQueue-wq3UsLTqZr8h | dapier-DropboxResolverFunction-Ft6GL0NGpDZ9 | Enabled |
| eu-west-1 | dapier-EventQueue-Br982PzzvzZG | dapier-WorkerFunction-MQiKo69YkFKA | Enabled |
| eu-west-1 | dataops-v1-CardBannerQueue-8j8gOeiTRUgQ | dataops-v1-BackendFunction-tl4mKPLYblY3 | Enabled |
| eu-west-1 | dapier-RenderQueue-u9QKtWvdv9Em | dapier-HtmlRendererFunction-s5wWD6uc7J6v | Enabled |

## S3
GiB sums the last available sample for each observed storage class. Last metric change reflects object count or byte changes. No bucket-wide S3 request metric was configured. Cost here allocates storage only. Destinations are proposed names. The latest current object date is included for small experimental and sensitive-archive buckets where sampled.
| Region | Bucket | Owner | Objects | GiB | Versioning | SSE | Last size/count change | Notification target | Destination bucket or archive | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | ai-eng-gym-deploy-817685572750-eu-west-1 | AI Engineering Gym | 15 | 0.0726 | — | AES256 | 2026-10-17 | — | sandbox-ai-engineering-gym | $0.00 |
| eu-west-1 | ai-sds-deploy-817685572750-eu-west-1 | AI System Design Studio | 19 | 0.0076 | — | AES256 | 2026-12-02 | — | sandbox-ai-system-design-studio | $0.00 |
| eu-west-1 | aisl-click-artifacts-817685572750 | AISL Click | 8 | 0.0061 | Enabled | AES256 | 2026-12-03 | — | sandbox-aisl-click | $0.00 |
| eu-west-1 | aws-sam-cli-managed-default-samclisourcebucket-dgwncwijmnpd | Shared SAM deploy | 6,445 | 71.5944 | Enabled | aws:kms | 2026-12-28 | — | GHCR + Storagebox sandbox/deploy | $1.27 |
| eu-west-1 | banner-generator-sandbox-outputs-032076cb | Banner Generator | 1 | 0.0000 | — | AES256 | — / PUT 2026-05-24 | — | Storagebox sandbox/experiments/banner | $0.00 |
| eu-west-1 | banner-generator-sandbox-templates-032076cb | Banner Generator | 19 | 0.0017 | — | AES256 | — / PUT 2026-05-24 | — | Storagebox sandbox/experiments/banner | $0.00 |
| eu-west-1 | boulder-plan-deploy-817685572750-eu-west-1 | Boulder Plan | 9 | 0.0227 | — | AES256 | — | — | sandbox-boulder-plan | $0.00 |
| eu-west-1 | dapier-backups-817685572750 | Dapier | 570 | 8.3296 | — | AES256 | 2026-12-28 | — | sandbox-dapier-backups | $0.14 |
| eu-west-1 | dapier-mail-817685572750 | Dapier | 6 | 0.0002 | — | AES256 | 2026-11-20 | dapier-EmailIngressFunction-k0mJKyx4OUQU | sandbox-dapier-mail | $0.00 |
| eu-west-1 | dapier-renderartifactsbucket-opdrxkkufwjt | Dapier | 23 | 0.1431 | — | AES256 | 2026-12-26 | — | sandbox-dapier-render | $0.00 |
| eu-west-1 | dapier-zoom-transcripts-817685572750 | Dapier | 4 | 0.0004 | Enabled | AES256 | — | — | sandbox-dapier-transcripts | $0.00 |
| us-east-1 | datamailer-sandbox-817685572750-inbound-mail | Datamailer | 1 | 0.0420 | — | AES256 | 2026-12-16 | — | sandbox-datamailer | $0.00 |
| us-east-1 | datamailer-sandbox-817685572750-us-east-1-tfstate | Datamailer | 903 | 0.0140 | Enabled | AES256 | 2026-12-18 | — | Storagebox sandbox/iac-state | $0.00 |
| eu-west-1 | dataops-knowledge-backups-817685572750-eu-west-1 | DataOps | 246 | 11.1604 | Enabled | AES256 | 2026-12-28 | — | sandbox-dataops-knowledge-backups | $0.16 |
| eu-west-1 | dataops-knowledge-protected-817685572750-eu-west-1 | DataOps | 5,828 | 31.7786 | Enabled | AES256 | 2026-12-28 | — | sandbox-dataops-knowledge-protected | $0.42 |
| eu-west-1 | dataops-knowledge-source-817685572750-eu-west-1 | DataOps | 13,927 | 2.5739 | Enabled | AES256 | 2026-12-28 | — | sandbox-dataops-knowledge-source | $0.04 |
| eu-west-1 | dataops-v1-bookkeepingdocumentsbucket-k5bud5suzf8k | DataOps | 743 | 0.0672 | Enabled | aws:kms | 2026-12-18 | — | sandbox-dataops-bookkeeping | $0.00 |
| eu-west-1 | dataops-v1-dataopsexportarchivebucket-iqwwwmalyjbl | DataOps | 1,690 | 0.7171 | Enabled | AES256 | 2026-12-28 | — | sandbox-dataops-export | $0.01 |
| eu-west-1 | dataops-v1-emaildocumentsbucket-1dbv70hrd4al | DataOps | 172 | 0.0320 | Enabled | aws:kms | 2026-12-25 | — | sandbox-dataops-email | $0.00 |
| eu-west-1 | dataops-v1-sponsorcommunicationprivatearchivebucke-mf45dn0no2ho | DataOps | — | — | Enabled | aws:kms | — | — | sandbox-dataops-sponsor-private | $0.00 |
| eu-west-1 | dataops-v1-taskfilesbucket-r1aa5zd9bdgg | DataOps | 1,512 | 1.2637 | Enabled | AES256 | 2026-12-28 | — | sandbox-dataops-task-files | $0.02 |
| eu-west-1 | dtc-prod-data-backup-817685572750-eu-west-1 | Shared backup | 2,308 | 7.4070 | — | AES256 | 2026-12-08 | — | Storagebox sandbox/legacy-backups | $0.14 |
| eu-west-1 | openscan-uploads-817685572750-eu-west-1 | OpenScan | 99 | 0.0607 | — | AES256 | 2026-12-23 / PUT 2026-12-22 | — | sandbox-openscan | $0.00 |
| eu-west-1 | personal-finance-documents-817685572750 | Personal Finance | 369 | 0.2992 | Enabled | AES256 | 2026-12-28 | — | sandbox-personal-finance | $0.01 |
| eu-west-1 | pocketshell-sync-deploy-817685572750-eu-west-1 | PocketShell Sync | 38 | 0.0015 | — | AES256 | 2026-12-19 | — | sandbox-pocketshell-sync | $0.00 |
| eu-west-1 | pocketshell-web-deploy-817685572750-eu-west-1 | PocketShell Web | 1 | 0.0029 | — | AES256 | — | — | sandbox-pocketshell-static | $0.00 |
| eu-west-1 | pocketshell-web-site-817685572750-eu-west-1 | PocketShell Web | 3,088 | 0.1118 | Enabled | AES256 | 2026-12-28 | — | sandbox-pocketshell-static | $0.01 |
| eu-west-1 | relay-sandbox-817685572750-eu-west-1-inbound-mail | Relay sandbox | 1 | 0.0000 | — | AES256 | 2026-10-07 | relay-sandbox-inbound-email | sandbox-relay-sandbox | $0.00 |
| eu-west-1 | sandbox-screenshots-817685572750-eu-west-1 | Screenshots | 69 | 0.0120 | — | AES256 | 2026-12-05 | — | sandbox-screenshots | $0.00 |
| eu-west-1 | scanlet-test-data-817685572750 | Scanlet | 72 | 0.0092 | — | AES256 | — / PUT 2026-10-04 | — | Storagebox sandbox/experiments/scanlet | $0.00 |
| eu-west-1 | snaptask-files-mm5dpg5a3lhz | SnapTask | 1 | 0.0075 | — | AES256 | 2026-10-24 | — | sandbox-snaptask | $0.00 |
| eu-west-1 | solo-ai-berlin-deploy-817685572750-eu-west-1 | Solo AI Berlin | 7 | 0.0080 | — | AES256 | — | — | sandbox-solo-ai-berlin | $0.00 |

## CloudFront
| Distribution | Owner | Aliases | Origin | Enabled | Dec requests | Downloaded GiB | Last request | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| E3GZ6DDVR4EAQ6 | Screenshots | default hostname | sandbox-screenshots-817685572750-eu-west-1 (S3) | True | 1,268 | 0.00 | 2026-12-28 | $0.00 |
| EV3RXCTDQICII | AISL Click | aisl.click | HTTP API j68gfnqfbe | True | 18,452 | 0.01 | 2026-12-28 | $0.01 |
| E1NE6N3BRWP549 | DataOps | ops.dtcdev.click | dataops-v1-BackendFunction-tl4mKPLYblY3 Function URL | True | 1,014,594 | 137.50 | 2026-12-28 | $0.94 |
| E2OY1IN2FXNSFE | PocketShell Web | default hostname | pocketshell-web-site-817685572750-eu-west-1 (S3) | True | 5,214 | 0.10 | 2026-12-28 | $0.00 |
| E2H01B6MN5ZDSI | PocketShell Web | app.pocketshell.io | upstream CloudFront | True | 8,063 | 0.15 | 2026-12-28 | $0.01 |
| E30KGCO80YB1Q6 | SnapTask | snaptask.dtcdev.click | snaptask-api Function URL | True | 4,162 | 0.00 | 2026-12-28 | $0.00 |
| E2MWLSHXUK8R46 | OpenScan | default hostname | openscan-uploads-817685572750-eu-west-1 (S3) | True | 278 | 0.00 | 2026-12-22 | $0.00 |
| EYWL8OW5EM1UL | Hub edge | hub.dtcdev.click | agent-hub-vm.dtcdev.click | True | 13,404,028 | 511.05 | 2026-12-28 | $11.17 |
| E2CWZ8DS4QLEO7 | Relay sandbox | materials.dtcdev.click | relay.datatalks.club | True | 811 | 0.00 | 2026-12-28 | $0.00 |

## API Gateway
13 HTTP APIs. No REST or WebSocket APIs returned. Count is API-level. Public hostnames are listed where mapped.
| Region | Name | API ID | Owner | Domain | Routes | Targets | Dec requests | Last request | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | ai-engineering-gym | ayvtius0gc | AI Engineering Gym | gym.dtcdev.click | 1 | ai-engineering-gym | 1,848 | 2026-12-28 | $0.00 |
| eu-west-1 | ai-systmem-design-studio | nn1jl40bj6 | AI System Design Studio | sds.dtcdev.click | 1 | ai-systmem-design-studio | 2,991 | 2026-12-28 | $0.00 |
| eu-west-1 | aisl-click | j68gfnqfbe | AISL Click | — | 1 | aisl-click-redirector | 13,044 | 2026-12-28 | $0.02 |
| eu-west-1 | boulder-plan | 86ba1tk2yb | Boulder Plan | boulder.dtcdev.click | 1 | boulder-plan | 917 | 2026-12-28 | $0.00 |
| eu-west-1 | dapier | xnt70qrkr7 | Dapier | dapier.dtcdev.click | 40 | dapier-IngressFunction-6H2i2iRMAWN9 | 308,638 | 2026-12-28 | $0.43 |
| eu-west-1 | dataqna | dgvu179hs9 | DataQnA | qna.dtcdev.click | 9 | dataqna-AdminFunction-4tKYrfWKnrjt, dataqna-PublicFunction-YYDlmYlJ34Un | 217,420 | 2026-12-28 | $0.30 |
| eu-west-1 | fitness-tracker | vm1nx60rrb | Fitness Tracker | — | 2 | live | 0 | 2026-10-15 | $0.00 |
| eu-west-1 | opsworkbox-lead-collector | hhzdc1qttk | OpsWorkbox | — | 1 | opsworkbox-lead-collector | 355 | 2026-12-28 | $0.00 |
| eu-west-1 | personal-scheduler | 3lii7nijpd | Personal Scheduler | scheduler.dtcdev.click | 8 | personal-scheduler-AdminFunction-EdhPx9jQgpMw, personal-scheduler-PublicFunction-C0mWEiIHdhPV | 2,950 | 2026-12-28 | $0.00 |
| eu-west-1 | pocketshell-sync | a7sota2qic | PocketShell Sync | — | 41 | pocketshell-sync | 13,568 | 2026-12-27 | $0.02 |
| eu-west-1 | pocketshell-web-bridge | feqwtdkaw4 | PocketShell Web | — | 3 | pocketshell-web-bridge | 0 | — | $0.00 |
| eu-west-1 | solo-ai-berlin | frwbpm1nb8 | Solo AI Berlin | aiberlin.dtcdev.click | 1 | solo-ai-berlin | 3,527 | 2026-12-28 | $0.00 |
| us-east-1 | dtcdev-shared-auth-oauth | 2l0zw2j228 | Shared OAuth | oauth.dtcdev.click | 1 | dtcdev-shared-auth-McpOAuthFunction-sAdjKNAkMU27 | 32,737 | 2026-12-28 | $0.03 |

## SQS
Depth is visible/in-flight/delayed at inventory time. Counts can include redelivery. The Dapier event queue policy allows intake from the external us-east-1 SNS topic dapier-main-inbound-email-events. The sandbox queue policy was the source for that finding.
| Region | Queue | Owner | Depth | Dec sends | Dec receives | Dec empty receives | Last send/receive | Last empty poll | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | dapier-DeadLetterQueue-liOI5gLdM80X | Dapier | 0/0/0 | 0 | 0 | 0 | 2026-11-20 | 2026-11-20 | $0.00 |
| eu-west-1 | dapier-DropboxDeadLetterQueue-aSW74XYSeqmc | Dapier | 0/0/0 | 0 | 0 | 0 | — | — | $0.00 |
| eu-west-1 | dapier-DropboxQueue-wq3UsLTqZr8h | Dapier | 0/0/0 | 0 | 0 | 241,830 | — | 2026-12-28 | $0.09 |
| eu-west-1 | dapier-EventQueue-Br982PzzvzZG | Dapier | 0/1/0 | 81,592 | 81,973 | 245,177 | 2026-12-28 | 2026-12-28 | $0.19 |
| eu-west-1 | dapier-RenderDeadLetterQueue-nz99CjnUMSxU | Dapier | 0/0/0 | 0 | 0 | 0 | 2026-11-02 | — | $0.00 |
| eu-west-1 | dapier-RenderQueue-u9QKtWvdv9Em | Dapier | 0/0/0 | 6 | 6 | 241,817 | 2026-12-24 | 2026-12-28 | $0.09 |
| eu-west-1 | dataops-v1-CardBannerDeadLetterQueue-4jXfMa9PxJi4 | DataOps | 0/0/0 | 0 | 0 | 0 | — | — | $0.00 |
| eu-west-1 | dataops-v1-CardBannerQueue-8j8gOeiTRUgQ | DataOps | 0/0/0 | 14 | 14 | 241,811 | 2026-12-05 | 2026-12-28 | $0.09 |
| eu-west-1 | personal-scheduler-WorkDeadLetterQueue-6TI10qV9iZcI | Personal Scheduler | 0/0/0 | 0 | 0 | 0 | — | — | $0.00 |
| eu-west-1 | personal-scheduler-WorkQueue-v2SgQ0lazbUK | Personal Scheduler | 0/0/0 | 14 | 14 | 241,808 | 2026-12-22 | 2026-12-28 | $0.09 |
| eu-west-1 | relay-sandbox-inbound-email | Relay sandbox | 0/0/0 | 0 | 0 | 0 | 2026-10-06 | 2026-10-22 | $0.00 |
| eu-west-1 | relay-sandbox-inbound-email-dlq | Relay sandbox | 0/0/0 | 0 | 0 | 0 | — | — | $0.00 |
| eu-west-1 | relay-sandbox-ses-webhooks | Relay sandbox | 0/0/0 | 4,952 | 4,974 | 118,456 | 2026-12-28 | 2026-12-28 | $0.05 |
| eu-west-1 | relay-sandbox-ses-webhooks-dlq | Relay sandbox | 0/0/0 | 0 | 0 | 0 | 2026-10-24 | 2026-10-24 | $0.00 |
| eu-west-1 | snaptask-FailedWebhooks-M3nJtSMDBBB2 | SnapTask | 0/0/0 | 0 | 0 | 0 | — | — | $0.00 |

## KMS
CloudTrail sampled the customer keys by resource name for December, capped at 250 events per key. A missing event cannot establish that historical objects or encrypted settings are independent of a key. AWS-managed aliases denote the owning service. Read the cost allocation notes for symmetric KMS requests.
| Region | Key ID | Alias | Owner | Manager | Spec | State | Last sampled use / dependency | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| ap-northeast-1 | f49ab612-c0ab-4c42-adc0-60c239713018 | alias/aws/lightsail | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-central-1 | 72b0379c-51f6-49b7-86fc-db93d83bcea2 | alias/aws/lightsail | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | 16d54e9f-9d99-4e31-985a-db06fd81381e | — | DataOps | CUSTOMER | SYMMETRIC_DEFAULT | Enabled | Configured S3 encryption | $0.87 |
| eu-west-1 | 19d1afd4-b930-4737-ab3c-506d72e546aa | alias/aws/ssm | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | 420b802e-1d2c-4a51-95e7-f798381303bb | — | Shared team secrets | CUSTOMER | SYMMETRIC_DEFAULT | Enabled | 2026-12-29 | $0.87 |
| eu-west-1 | 5b93c8be-d231-41cf-8cea-c83e7d1af6af | alias/aws/dynamodb | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | 9cd7c7a9-9ec8-4108-8c32-d42bb95ed950 | alias/aws/s3 | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | b6b58110-6792-4d58-99d5-789b1057746d | alias/aws/lightsail | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | cc8d93b8-279b-4bab-9dd8-07d44060a199 | alias/aws/acm | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | d05a48e2-6d3c-427e-ba59-469f03f7fb28 | — | DataOps | CUSTOMER | SYMMETRIC_DEFAULT | Enabled | 2026-12-24 | $0.87 |
| eu-west-1 | debbfed4-b69d-4499-b508-175b22396f11 | — | DataOps | CUSTOMER | SYMMETRIC_DEFAULT | Enabled | Configured S3 encryption | $0.87 |
| eu-west-1 | e6c6a8a6-4e3e-4b98-8244-52ead606ca5a | alias/aws/secretsmanager | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | f0c699f0-9a66-4c5a-a847-6aeee64811ee | alias/aws/lambda | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| eu-west-1 | f36e944b-fd57-4152-a02c-0c174a95abcc | alias/aws/ebs | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | 0030dfdc-3ce4-456d-9430-f51c057c5f2e | alias/aws/rds | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | 103f50d3-ca67-4bee-af50-9248f9654f89 | alias/aws/dynamodb | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | 2b43fa03-bfdc-44b7-80e2-2dbb425835ab | alias/aws/secretsmanager | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | 3814ce33-82b5-4549-98cb-406f3aa995d5 | alias/aws/lambda | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | 5a05a143-7dc4-41d3-8119-a1230dca09a3 | alias/aws/acm | AWS service-managed | AWS | SYMMETRIC_DEFAULT | Enabled | — | $0.00 |
| us-east-1 | e78f7242-da71-4d04-a0a6-62b77c549b0c | alias/dtcdev-shared-auth-mcp-jwt | Shared OAuth | CUSTOMER | RSA_2048 | Enabled | 2026-12-29 | $0.88 |

## EventBridge rules and Scheduler
All 35 rules were on the eu-west-1 default event bus. Other enabled Regions returned only their default bus and no rules. Rules use UTC. Scheduler uses the specified time zone. Metrics can include failed attempts.
| Region | Rule or schedule | Owner | State | Trigger | Targets | Dec attempts | Last attempt |
| --- | --- | --- | --- | --- | --- | --- | --- |
| eu-west-1 | ai-engineering-gym-WarmRule-9opHalAGsfla | AI Engineering Gym | ENABLED | rate(5 minutes) | ai-engineering-gym | 8,064 | 2026-12-28 |
| eu-west-1 | ai-systmem-design-studio-WarmRule-636USK4pJUze | AI System Design Studio | ENABLED | rate(5 minutes) | ai-systmem-design-studio | 8,064 | 2026-12-28 |
| eu-west-1 | boulder-plan-WarmRule-78P6ymcEsD8U | Boulder Plan | ENABLED | rate(5 minutes) | boulder-plan | 8,064 | 2026-12-28 |
| eu-west-1 | dapier-BackupFunctionDaily-xrL4FYULMMwb | Dapier | ENABLED | cron(0 3 * * ? *) | dapier-BackupFunction-2fIBLxdqAD2B | 28 | 2026-12-28 |
| eu-west-1 | dapier-ConnectionDigestFunctionDaily-9wzdUFYnLsC6 | Dapier | ENABLED | cron(30 7 * * ? *) | dapier-ConnectionDigestFunction-0myMrMBI4MUs | 28 | 2026-12-28 |
| eu-west-1 | dapier-EmailRefusalHeartbeatFunctionHeartbeat-V3OzeuWSeVzS | Dapier | ENABLED | rate(1 minute) | dapier-EmailRefusalHeartbeatFunction-XF0RRRECW1FK | 40,320 | 2026-12-28 |
| eu-west-1 | dapier-ErrorDigestFunctionDaily-6C6HuzeAizEA | Dapier | ENABLED | cron(0 7 * * ? *) | dapier-ErrorDigestFunction-O91hSyMYiT1I | 28 | 2026-12-28 |
| eu-west-1 | dapier-TelegramHealthFunctionEvery5Minutes-FzqUT2Szc5aP | Dapier | ENABLED | rate(5 minutes) | dapier-TelegramHealthFunction-tDrIFzY4YVMj | 8,064 | 2026-12-28 |
| eu-west-1 | dapier-YouTubeSubscriptionFunctionRenewal-DEMHUl5Ma8vT | Dapier | ENABLED | rate(4 days) | dapier-YouTubeSubscriptionFunction-AXtkTESFW8Cv | 7 | 2026-12-26 |
| eu-west-1 | dapier-poll-aisl-zoom-ready-mail | Dapier | ENABLED | rate(1 minute) | dapier-WorkerFunction-MQiKo69YkFKA | 23,031 | 2026-12-28 |
| eu-west-1 | dapier-poll-freelancer-gmail | Dapier | ENABLED | rate(1 minute) | dapier-WorkerFunction-MQiKo69YkFKA | 40,320 | 2026-12-28 |
| eu-west-1 | dapier-poll-hub-session-completions | Dapier | ENABLED | rate(1 minute) | dapier-WorkerFunction-MQiKo69YkFKA | 40,321 | 2026-12-28 |
| eu-west-1 | dapier-poll-invoice-landing | Dapier | ENABLED | rate(5 minutes) | dapier-WorkerFunction-MQiKo69YkFKA | 8,064 | 2026-12-28 |
| eu-west-1 | dapier-poll-mailchimp-drive-backup | Dapier | ENABLED | rate(5 minutes) | dapier-WorkerFunction-MQiKo69YkFKA | 8,064 | 2026-12-28 |
| eu-west-1 | dapier-poll-youtube-uploads | Dapier | ENABLED | rate(15 minutes) | dapier-WorkerFunction-MQiKo69YkFKA | 2,688 | 2026-12-28 |
| eu-west-1 | dapier-schedule-hub-oncall-watchdog | Dapier | ENABLED | rate(5 minutes) | dapier-WorkerFunction-MQiKo69YkFKA | 7,936 | 2026-12-28 |
| eu-west-1 | dapier-schedule-ods-berlin-breakfast | Dapier | ENABLED | cron(0 16 ? * SUN *) | dapier-WorkerFunction-MQiKo69YkFKA | 4 | 2026-12-27 |
| eu-west-1 | dapier-schedule-telegram-relay-deadman | Dapier | DISABLED | rate(5 minutes) | dapier-WorkerFunction-MQiKo69YkFKA | 5,696 | 2026-12-20 |
| eu-west-1 | dataops-v1-BackendFunctionDailyBackendCron-8yotXaiUQrpj | DataOps | ENABLED | cron(0 6 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 28 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionDailyBackendExport-wg4IE8Z2eTsU | DataOps | ENABLED | cron(30 8 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 28 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionDailyDynamoBackup-WNpMBAgYuivJ | DataOps | ENABLED | cron(0 9 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 28 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionDailyDynamoPitrCheck-AbBQC7y5OQT3 | DataOps | ENABLED | cron(0 7 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 28 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionDailySigningTrashPurge-txl3cAQQVOCo | DataOps | ENABLED | cron(15 7 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 10 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionEcbRatesRefresh-uuzYkTzI3P4d | DataOps | ENABLED | cron(30 15,19 * * ? *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 20 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionEmailOutboxDrain-uq7IiF4H3JqL | DataOps | ENABLED | rate(15 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 2,329 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionGuestEventAcceptancePoll-ZVIhcOGkuPTT | DataOps | ENABLED | rate(10 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 4,032 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionGuestEventIntakeResume-tMF8k41bSl8P | DataOps | ENABLED | rate(10 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 4,032 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionGuestReminders-UdI8VrMiaN8o | DataOps | ENABLED | rate(15 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 1,859 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionNewsletterSendGates-swLMeaKpgADf | DataOps | ENABLED | cron(0 15-19 ? * SUN *) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 15 | 2026-12-27 |
| eu-west-1 | dataops-v1-BackendFunctionPromotionReconcile-xczUyRFZDHg6 | DataOps | ENABLED | rate(10 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 2,527 | 2026-12-28 |
| eu-west-1 | dataops-v1-BackendFunctionSitePublishResume-Zm2YtUNuFdI2 | DataOps | ENABLED | rate(5 minutes) | dataops-v1-BackendFunction-tl4mKPLYblY3 | 6,672 | 2026-12-28 |
| eu-west-1 | dataops-v1-KnowledgeWorkerFunctionDailyKnowledgeBac-aCxOUP89zSpl | DataOps | ENABLED | cron(0 3 * * ? *) | dataops-v1-KnowledgeWorkerFunction-MJx87cD4hMbx | 28 | 2026-12-28 |
| eu-west-1 | dataops-v1-KnowledgeWorkerFunctionDailyKnowledgeRep-9YLSP5hmeTWQ | DataOps | ENABLED | cron(30 5 * * ? *) | dataops-v1-KnowledgeWorkerFunction-MJx87cD4hMbx | 28 | 2026-12-28 |
| eu-west-1 | personal-scheduler-WorkerFunctionTick-KHi3txGArIXR | Personal Scheduler | ENABLED | rate(5 minutes) | personal-scheduler-WorkerFunction-pXRmXGJEVWnI | 8,064 | 2026-12-28 |
| eu-west-1 | solo-ai-berlin-WarmRule-Jo0KDhHeXN7f | Solo AI Berlin | ENABLED | rate(5 minutes) | solo-ai-berlin | 8,064 | 2026-12-28 |
| eu-west-1 | default/opsworkbox-funnel-report-daily | OpsWorkbox | ENABLED | cron(0 9 ? * * *) Europe/Berlin | opsworkbox-funnel-report | 25 | 2026-12-28 |

## Route 53 and other billed dependencies
| Zone ID | DNS zone | Owner | Records | Public delegation matches | Dec queries | Last query | Est. USD |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Z05963572WVWFHDQZH5NE | dtcdev.click. | Shared DNS | 55 | True | 2,178,968 | 2026-12-28 | $0.84 |
| Z041067223717ASYGLOOD | pocketshell.io. | PocketShell Web | 20 | True | 55,958 | 2026-12-28 | $0.51 |
| Z04966063K9K29ZGHVRYN | dtcdev.click. | Duplicate DNS zone | 2 | False | 0 | — | $0.50 |
| Z06992922NBRPVM46V95U | aisl.click. | AISL Click | 7 | True | 14,490 | 2026-12-28 | $0.50 |
| Z01598052PTUS5CDL927D | arkadij.click. | Arkadij DNS | 5 | True | 19,803 | 2026-12-28 | $0.50 |

| Type | Region | Name | Owner | Last evidence | Details |
| --- | --- | --- | --- | --- | --- |
| EBS snapshot | eu-west-1 | snap-0e13055a2c04d9ee7 | Unresolved retained recovery data | 2026-10-24 | 10 GiB provisioned |
| EBS snapshot | eu-west-1 | snap-0a74a4906a6b88e05 | Unresolved retained recovery data | 2026-10-24 | 8 GiB provisioned |
| ECR | eu-west-1 | banner-generator-sandbox | Banner Generator | 2026-11-19 | 6 images / $0.09 |
| ECR | eu-west-1 | dapierea1a7a7c/htmlrendererfunction8c44edb7repo | Shared / unresolved | — | 0 images / $0.00 |
| ECR | eu-west-1 | dataops-card-banner-renderer | DataOps | 2026-12-28 | 21 images / $0.41 |
| ECR | eu-west-1 | dapier-html-renderer | Dapier | 2026-12-28 | 4 images / $0.05 |
| ECR | eu-west-1 | faq-agent | Legacy FAQ Agent | 2026-05-19 | 5 images / $0.06 |
| SNS | eu-west-1 | dapier-AlarmTopic-6LjEWSJwA6Ya | Dapier | — | Notifications |
| SNS | eu-west-1 | dataops-v1-conversational-rollout-alarms | DataOps | — | Notifications |
| SNS | eu-west-1 | phone-aws-gate-alarms | Phone AWS Gate | — | Notifications |
| SNS | eu-west-1 | relay-sandbox-operator-alarms | Relay sandbox | — | Notifications |
| EBS snapshot | us-east-1 | snap-0b4b7e55c5c6e34a4 | Unresolved retained recovery data | 2026-10-24 | 16 GiB provisioned |
| SNS | us-east-1 | datamailer-sandbox-ses-events | Datamailer | — | Notifications |

No EC2 instances, EBS volumes or Lightsail instances/disks returned in the enabled Regions. Three EBS snapshots explain $0.95 across us-east-1 and eu-west-1. Confirm backup retention and recovery ownership before proposing retirement. SES has 6 identities in us-east-1, billed sending, and no active classic inbound receipt rule set in the sandbox Regions queried. The Dapier sandbox queue policy identifies an external SNS publisher for production inbound mail. There were 46 CloudWatch log groups, 34 metric alarms and 57 current CloudFormation stacks.

The eu-north-1 KMS and S3 usage lines have no currently listed local keys or buckets. Bucket enumeration is global. Enabled Regions in this sweep include ap-northeast-1, ap-northeast-2, ap-northeast-3, ap-south-1, ap-southeast-1, ap-southeast-2, ca-central-1, eu-central-1, eu-north-1, eu-west-1, eu-west-2, eu-west-3, sa-east-1, us-east-1, us-east-2, us-west-1, us-west-2.

[S3 CloudWatch metrics](https://docs.aws.amazon.com/AmazonS3/latest/userguide/metrics-dimensions.html) · [KMS CloudTrail coverage](https://docs.aws.amazon.com/kms/latest/developerguide/logging-using-cloudtrail.html)
