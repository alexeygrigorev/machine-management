# Sandbox authoritative DNS rehearsal

UTC **2026-12-29T13:33:11+00:00**. Default AWS account **817685572750**. No-swap guard passed. Non-apex owners use per-zone ordinals. DNS payloads omitted.

- Proposed `ns1.datatalks.club.` and `ns2.datatalks.club.` returned authoritative NXDOMAIN for A, AAAA and CNAME on all 4 current naming-zone authorities.

## aisl.click

- Source **7 RRsets**, including **2 aliases**, on all four Route 53 authorities.
- Parent referral matched Route 53 on **4 authorities**. NS TTL maximum **900s**. Signed DS NODATA, negative TTL maximum **300s**. BIND delv validated the parent denial to its root trust anchor. Route 53 is unsigned.
- Current authorities `ns-1502.awsdns-59.org.`, `ns-197.awsdns-24.com.`, `ns-1976.awsdns-55.co.uk.`, `ns-830.awsdns-39.net.`.

| Owner ID | Type | Values | TTL | Public result |
|---|---|---:|---:|---|
| owner-01 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-02 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-03 | CNAME | 1 | 300 | exact RDATA and TTL |
| apex | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA present |
| apex | AAAA | 0 | — | authoritative NODATA |
| apex | CAA | 0 | — | authoritative NODATA |
| apex | CNAME | 0 | — | authoritative NODATA |
| apex | DNSKEY | 0 | — | authoritative NODATA |
| apex | NS | 4 | 172800 | exact RDATA and TTL |
| apex | SOA | 1 | 900 | exact RDATA and TTL |
| owner-05 | A | 0 | 900 | CloudFront alias, NODATA at alias and target, negative TTL 900–900s; A-only owner, target AAAA absent |
| owner-05 | AAAA | 0 | — | authoritative NODATA |
| owner-05 | CNAME | 0 | — | authoritative NODATA |


## pocketshell.io

- Source **20 RRsets**, including **2 aliases**, on all four Route 53 authorities.
- Parent referral matched Route 53 on **4 authorities**. NS TTL maximum **3600s**. Signed DS NODATA, negative TTL maximum **3600s**. BIND delv validated the parent denial to its root trust anchor. Route 53 is unsigned.
- Current authorities `ns-1213.awsdns-23.org.`, `ns-1977.awsdns-55.co.uk.`, `ns-49.awsdns-06.com.`, `ns-760.awsdns-31.net.`.

| Owner ID | Type | Values | TTL | Public result |
|---|---|---:|---:|---|
| owner-01 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-02 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-03 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-04 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-05 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-06 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-07 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-07 | AAAA | 8 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-07 | CNAME | 0 | — | authoritative NODATA |
| owner-08 | A | 1 | 300 | exact RDATA and TTL |
| owner-09 | MX | 1 | 300 | exact RDATA and TTL |
| owner-09 | TXT | 1 | 300 | exact RDATA and TTL |
| apex | A | 4 | 300 | exact RDATA and TTL |
| apex | AAAA | 4 | 300 | exact RDATA and TTL |
| apex | CAA | 0 | — | authoritative NODATA |
| apex | DNSKEY | 0 | — | authoritative NODATA |
| apex | NS | 4 | 172800 | exact RDATA and TTL |
| apex | SOA | 1 | 900 | exact RDATA and TTL |
| apex | TXT | 1 | 300 | exact RDATA and TTL |
| owner-11 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-12 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-13 | A | 4 | 300 | exact RDATA and TTL |
| owner-13 | AAAA | 4 | 300 | exact RDATA and TTL |


## dtcdev.click

- Source **60 RRsets**, including **17 aliases**, on all four Route 53 authorities.
- Parent referral matched Route 53 on **4 authorities**. NS TTL maximum **900s**. Signed DS NODATA, negative TTL maximum **300s**. BIND delv validated the parent denial to its root trust anchor. Route 53 is unsigned.
- Current authorities `ns-1480.awsdns-57.org.`, `ns-2000.awsdns-58.co.uk.`, `ns-343.awsdns-42.com.`, `ns-730.awsdns-27.net.`.

| Owner ID | Type | Values | TTL | Public result |
|---|---|---:|---:|---|
| owner-01 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-02 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-03 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-04 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-05 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-06 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-07 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-08 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-09 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-10 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-11 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-12 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-13 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-14 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-15 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-16 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-17 | A | 1 | 300 | exact RDATA and TTL |
| owner-18 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-18 | AAAA | 0 | — | authoritative NODATA |
| owner-18 | CNAME | 0 | — | authoritative NODATA |
| owner-19 | A | 1 | 60 | exact RDATA and TTL |
| owner-20 | A | 1 | 60 | exact RDATA and TTL |
| owner-21 | A | 1 | 60 | exact RDATA and TTL |
| owner-22 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA present |
| owner-22 | AAAA | 0 | — | authoritative NODATA |
| owner-22 | CNAME | 0 | — | authoritative NODATA |
| owner-23 | A | 2 | 60 | API Gateway alias, target address overlap unseen in this vantage, TTL 60–60s; A-only owner, target AAAA absent |
| owner-23 | AAAA | 0 | — | authoritative NODATA |
| owner-23 | CNAME | 0 | — | authoritative NODATA |
| owner-24 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-25 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-26 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-26 | AAAA | 0 | — | authoritative NODATA |
| owner-26 | CNAME | 0 | — | authoritative NODATA |
| apex | A | 1 | 300 | exact RDATA and TTL |
| apex | CAA | 0 | — | authoritative NODATA |
| apex | DNSKEY | 0 | — | authoritative NODATA |
| apex | MX | 1 | 300 | exact RDATA and TTL |
| apex | NS | 4 | 172800 | exact RDATA and TTL |
| apex | SOA | 1 | 900 | exact RDATA and TTL |
| apex | TXT | 1 | 300 | exact RDATA and TTL |
| owner-28 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-28 | AAAA | 0 | — | authoritative NODATA |
| owner-28 | CNAME | 0 | — | authoritative NODATA |
| owner-29 | A | 1 | 60 | exact RDATA and TTL |
| owner-30 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-30 | AAAA | 8 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-30 | CNAME | 0 | — | authoritative NODATA |
| owner-31 | MX | 1 | 300 | exact RDATA and TTL |
| owner-31 | TXT | 1 | 300 | exact RDATA and TTL |
| owner-32 | MX | 1 | 300 | exact RDATA and TTL |
| owner-33 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-33 | AAAA | 8 | 60 | CloudFront alias, target address overlap unseen in this vantage, TTL 60–60s |
| owner-33 | CNAME | 0 | — | authoritative NODATA |
| owner-34 | A | 1 | 300 | exact RDATA and TTL |
| owner-35 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-35 | AAAA | 0 | — | authoritative NODATA |
| owner-35 | CNAME | 0 | — | authoritative NODATA |
| owner-36 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-37 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-37 | AAAA | 8 | 60 | CloudFront alias, target address overlap unseen in this vantage, TTL 60–60s |
| owner-37 | CNAME | 0 | — | authoritative NODATA |
| owner-38 | A | 1 | 300 | exact RDATA and TTL |
| owner-38 | AAAA | 1 | 300 | exact RDATA and TTL |
| owner-39 | A | 1 | 300 | exact RDATA and TTL |
| owner-40 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-41 | A | 1 | 60 | exact RDATA and TTL |
| owner-42 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-42 | AAAA | 0 | — | authoritative NODATA |
| owner-42 | CNAME | 0 | — | authoritative NODATA |
| owner-43 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-44 | CNAME | 1 | 300 | exact RDATA and TTL |
| owner-45 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-45 | AAAA | 0 | — | authoritative NODATA |
| owner-45 | CNAME | 0 | — | authoritative NODATA |
| owner-46 | A | 2 | 60 | API Gateway alias, target address overlap seen, TTL 60–60s; A-only owner, target AAAA absent |
| owner-46 | AAAA | 0 | — | authoritative NODATA |
| owner-46 | CNAME | 0 | — | authoritative NODATA |
| owner-47 | A | 1 | 300 | exact RDATA and TTL |
| owner-48 | A | 4 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-48 | AAAA | 8 | 60 | CloudFront alias, target address overlap seen, TTL 60–60s |
| owner-48 | CNAME | 0 | — | authoritative NODATA |
| owner-49 | A | 1 | 300 | exact RDATA and TTL |
| owner-50 | A | 1 | 300 | exact RDATA and TTL |

## Private authority selection and rollback

- The private parent returned the original, candidate and restored NS referrals over UDP and TCP. Two loopback authorities per view passed baseline **480**, cutover **496**, rollback **480** and stale candidate selections **496**.
- Authorized SSH node 1 passed UDP/TCP checks. Baseline **240**, cutover **248**, rollback **240**, overlap **248**.
- Authorized SSH node 2 passed UDP/TCP checks. Baseline **240**, cutover **248**, rollback **240**, overlap **248**.
- Postflight confirmed the same Route 53 inventory, live parent referral, signed DS denial and child apex NS.
- Temporary listeners closed. No AWS write or registrar action was used.

Node 1 was contabo-a and node 2 was contabo-c. Postflight found no rehearsal directories left on either host. These are separate machines at one provider. No permanent authoritative service is exposed. The 21 alias rows describe point-in-time answers and require dynamic handling or approved replacement targets. See the [delegation gates](README.md#delegation-plan-for-future-operator-review).
