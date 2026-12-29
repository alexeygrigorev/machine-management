# Main account support decision and CloudFront changes

29 December 2026 · account 387546586013 · [December baseline](aws-main-ses-only.md)

## Decision requested once the migration stabilizes

Keep Business Support+ through migration. Move to Basic afterward if the operator accepts handling an SES outage without AWS technical case escalation. Enrollment is unchanged.

| Choice | Monthly cost before tax | Incident coverage |
| --- | --- | --- |
| Business Support+ | December estimate $29. The per-account minimum is $29 or 9% of eligible charges in the first $10,000, whichever is higher. | 24/7 technical cases, under 30 minutes to human engagement for business-critical system down, Support API, expanded Trusted Advisor checks |
| Basic | Included, $0 | Account and billing questions, quota requests, self-service health and limited checks. No technical case response target or paid Support API access. |

At the current minimum this saves $348 a year before tax, about $34.51 per month including 19% tax. The response target covers initial engagement, not resolution. The legacy Developer tier had the same minimum and is being retired.

Before approval, check the subscription scope and minimum term, any open technical cases, Support API consumers and the on-call owner for delivery, reputation and inbound SES alarms. Require a demonstrated mail canary, bounce/complaint handling and a tested queue replay path. If approved, review the effective date in Manage Support Plans and reconcile the next bill. Re-enrollment starts another minimum month. Do not rely on an immediate upgrade during an incident.

[AWS pricing](https://aws.amazon.com/premiumsupport/pricing/) · [Plan features](https://docs.aws.amazon.com/awssupport/latest/user/aws-support-plans.html) · [Change terms](https://docs.aws.amazon.com/awssupport/latest/user/changing-support-plans.html)

## Invalidation changes already deployed

Recounting the 29 December journal by unique invalidation ID gave 388 requests and 6,055 paths. Promotions accounted for 3,405 paths, manual refreshes 1,965, Content Sync 663, direct gate calls 13 and the legacy sync 9. The first two together account for 88.7%. The projected saving of about $25 per month depends on future dispatch volume and shared allowances. Measure billed paths again after a complete month.

- [Website dffe8a841](https://github.com/DataTalksClub/website/commit/dffe8a841) narrowed promotion and content paths and made broad manual refresh explicit. [Production promotion](https://github.com/DataTalksClub/website/actions/runs/52453890853) succeeded at that SHA. [Follow-up f94ac6207](https://github.com/DataTalksClub/website/commit/f94ac6207) shares render classification and preserves hashed asset exclusions. Its [promotion](https://github.com/DataTalksClub/website/actions/runs/52492703180) also succeeded.
- [Legacy 452e6fc](https://github.com/DataTalksClub/datatalksclub.github.io/commit/452e6fc) skips invalidation on empty sync output and retains a single wildcard for changed builds. [Deployment](https://github.com/DataTalksClub/datatalksclub.github.io/actions/runs/52451905723) succeeded at that SHA.

Both commits were already reachable from GitHub main. No replay or new production dispatch was needed. The $78.04 CloudFront and $54.92 WAF totals span the entire account. They cannot be attributed to the website alone or added to invalidation savings.
