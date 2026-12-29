# Main public DNS parity evidence

UTC run **2026-12-29T11:36:26+00:00**. Route 53 account **387546586013**. Record payloads omitted.

## datatalks.club

- Parent delegation matches the 4 Route 53 authorities on all 6 discovered TLD servers.
- Parent DS values **0** on all tested TLD servers. Empty DS answers included parent SOA and DNSSEC denial records.
- Route 53 contains **50 RRsets**. Live checks reported **0 errors**.
- Route 53 DNSSEC signing status is NOT_SIGNING.
- SES eu-west-1 verified sending **True**, DKIM **SUCCESS**, custom MAIL FROM **SUCCESS**.
- Apex MX values **5**, custom MAIL FROM MX values **1**, SPF strings at apex / MAIL FROM **1/1**, DMARC values **1**, DKIM RRsets **6**. MX target IPv4 resolution **6/6**. SES DKIM target TXT resolution **3/3**.

| Owner | Type | TTL | Values | Live NS | Result |
|---|---|---:|---:|---:|---|
| `datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `datatalks.club.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `datatalks.club.` | MX | 3600 | 5 | 4/4 | match |
| `datatalks.club.` | NS | 172800 | 4 | 4/4 | match |
| `datatalks.club.` | SOA | 900 | 1 | 4/4 | match |
| `datatalks.club.` | TXT | 3600 | 4 | 4/4 | match |
| `_.datatalks.club.` | TXT | 60 | 1 | 4/4 | match |
| `[owner-09].datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `_dmarc.datatalks.club.` | TXT | 3600 | 1 | 4/4 | match |
| `_domainconnect.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `k2._domainkey.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `k3._domainkey.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `[owner-12]._domainkey.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `mail._domainkey.datatalks.club.` | TXT | 3600 | 1 | 4/4 | match |
| `[owner-13]._domainkey.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `[owner-14]._domainkey.datatalks.club.` | CNAME | 3600 | 1 | 4/4 | match |
| `dc-aa8e722993._spfm.datatalks.club.` | TXT | 3600 | 1 | 4/4 | match |
| `_www.datatalks.club.` | TXT | 60 | 1 | 4/4 | match |
| `cdn.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `[owner-05].cdn.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `certificate.datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-04].certificate.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `courses.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `[owner-08].courses.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `dev.courses.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `dev.datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `dev.datatalks.club.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-01].dev.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `join.datatalks.club.` | A | 3600 | 2 | 4/4 | match |
| `mail.datatalks.club.` | MX | 3600 | 1 | 4/4 | match |
| `mail.datatalks.club.` | TXT | 3600 | 1 | 4/4 | match |
| `mcp.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `openai-business-profile.datatalks.club.` | TXT | 300 | 1 | 4/4 | match |
| `[owner-10].prod.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `[owner-11].origin.prod.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `relay.datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `relay.datatalks.club.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-06].relay.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `dev.relay.datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `dev.relay.datatalks.club.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-02].dev.relay.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `origin.dev.relay.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `origin.relay.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `[owner-03].origin.relay.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `umami.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `origin.dev.website.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `origin.website.datatalks.club.` | A | 300 | 1 | 4/4 | match |
| `www.datatalks.club.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `www.datatalks.club.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-07].www.datatalks.club.` | CNAME | 300 | 1 | 4/4 | match |
| `certificate.datatalks.club.` | AAAA | — | 0 | 4/4 | authoritative NODATA |
| `certificate.datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `datatalks.club.` | CAA | — | 0 | 4/4 | authoritative NODATA |
| `datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `datatalks.club.` | DNSKEY | — | 0 | 4/4 | authoritative NODATA |
| `dev.datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `dev.relay.datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `relay.datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `www.datatalks.club.` | CNAME | — | 0 | 4/4 | authoritative NODATA |

## aishippinglabs.com

- Parent delegation matches the 4 Route 53 authorities on all 13 discovered TLD servers.
- Parent DS values **0** on all tested TLD servers. Empty DS answers included parent SOA and DNSSEC denial records.
- Route 53 contains **24 RRsets**. Live checks reported **0 errors**.
- Route 53 DNSSEC signing status is NOT_SIGNING.
- SES eu-west-1 verified sending **True**, DKIM **SUCCESS**, custom MAIL FROM **SUCCESS**.
- Apex MX values **1**, custom MAIL FROM MX values **1**, SPF strings at apex / MAIL FROM **1/1**, DMARC values **1**, DKIM RRsets **3**. MX target IPv4 resolution **2/2**. SES DKIM target TXT resolution **3/3**.

| Owner | Type | TTL | Values | Live NS | Result |
|---|---|---:|---:|---:|---|
| `aishippinglabs.com.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 3–60s |
| `aishippinglabs.com.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `aishippinglabs.com.` | MX | 300 | 1 | 4/4 | match |
| `aishippinglabs.com.` | NS | 172800 | 4 | 4/4 | match |
| `aishippinglabs.com.` | SOA | 900 | 1 | 4/4 | match |
| `aishippinglabs.com.` | TXT | 600 | 2 | 4/4 | match |
| `_amazonses.aishippinglabs.com.` | TXT | 600 | 1 | 4/4 | match |
| `[owner-04].aishippinglabs.com.` | CNAME | 60 | 1 | 4/4 | match |
| `_dmarc.aishippinglabs.com.` | TXT | 600 | 1 | 4/4 | match |
| `[owner-01]._domainkey.aishippinglabs.com.` | CNAME | 600 | 1 | 4/4 | match |
| `[owner-06]._domainkey.aishippinglabs.com.` | CNAME | 600 | 1 | 4/4 | match |
| `[owner-07]._domainkey.aishippinglabs.com.` | CNAME | 600 | 1 | 4/4 | match |
| `cdn.aishippinglabs.com.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `certificates.aishippinglabs.com.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `dev.aishippinglabs.com.` | A | 60 | 1 | 4/4 | match |
| `[owner-03].dev.aishippinglabs.com.` | CNAME | 60 | 1 | 4/4 | match |
| `mail.aishippinglabs.com.` | MX | 600 | 1 | 4/4 | match |
| `mail.aishippinglabs.com.` | TXT | 600 | 1 | 4/4 | match |
| `openai-business-profile.aishippinglabs.com.` | TXT | 300 | 1 | 4/4 | match |
| `origin.aishippinglabs.com.` | A | 300 | 1 | 4/4 | match |
| `[owner-05].prod.aishippinglabs.com.` | CNAME | 60 | 1 | 4/4 | match |
| `www.aishippinglabs.com.` | A | 60 | 4 | 4/4 | target overlaps sample, observed TTL 59–60s |
| `www.aishippinglabs.com.` | AAAA | 60 | 8 | 4/4 | target overlaps sample, observed TTL 60–60s |
| `[owner-02].www.aishippinglabs.com.` | CNAME | 60 | 1 | 4/4 | match |
| `aishippinglabs.com.` | CAA | — | 0 | 4/4 | authoritative NODATA |
| `aishippinglabs.com.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `aishippinglabs.com.` | DNSKEY | — | 0 | 4/4 | authoritative NODATA |
| `cdn.aishippinglabs.com.` | AAAA | — | 0 | 4/4 | authoritative NODATA |
| `cdn.aishippinglabs.com.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `certificates.aishippinglabs.com.` | AAAA | — | 0 | 4/4 | authoritative NODATA |
| `certificates.aishippinglabs.com.` | CNAME | — | 0 | 4/4 | authoritative NODATA |
| `www.aishippinglabs.com.` | CNAME | — | 0 | 4/4 | authoritative NODATA |

- datatalks.club. loopback authority matched all **50 RRsets** over UDP and TCP.
- aishippinglabs.com. loopback authority matched all **24 RRsets** over UDP and TCP.
## Cloudflare DNS-only mapping (offline)

- datatalks.club. maps to **51 DNS records** including **6 alias-to-CNAME mappings**. Apex NS and SOA are provider-owned.
  - `datatalks.club.` uses apex flattening, TTL 60s. Source families A, AAAA. Target AAAA present.
  - `certificate.datatalks.club.` uses non-apex CNAME, TTL 60s. Source families A. Target AAAA present.
  - `dev.datatalks.club.` uses non-apex CNAME, TTL 60s. Source families A, AAAA. Target AAAA present.
  - `relay.datatalks.club.` uses non-apex CNAME, TTL 60s. Source families A, AAAA. Target AAAA present.
  - `dev.relay.datatalks.club.` uses non-apex CNAME, TTL 60s. Source families A, AAAA. Target AAAA present.
  - `www.datatalks.club.` uses non-apex CNAME, TTL 60s. Source families A, AAAA. Target AAAA present.
- aishippinglabs.com. maps to **21 DNS records** including **4 alias-to-CNAME mappings**. Apex NS and SOA are provider-owned.
  - `aishippinglabs.com.` uses apex flattening, TTL 60s. Source families A, AAAA. Target AAAA present.
  - `cdn.aishippinglabs.com.` uses non-apex CNAME, TTL 60s. Source families A. Target AAAA present.
  - `certificates.aishippinglabs.com.` uses non-apex CNAME, TTL 60s. Source families A. Target AAAA present.
  - `www.aishippinglabs.com.` uses non-apex CNAME, TTL 60s. Source families A, AAAA. Target AAAA present.

## Verification and staging status

- Eight automated tests passed. They exercised authoritative UDP/TCP, TXT string boundaries, negative answers, DNS-only mapping, destination diff and pagination, import safety gates and retries, and detection of a newly exposed IPv6 alias answer.
- A separate foreground `serve` run on `127.0.0.1:15353` answered an independent UDP MX query and TCP SOA query with the AA flag. It refused an unrelated zone. The listener was stopped after verification.
- Cloudflare authorization was unavailable. The mapping above is a dry run. The three IPv4-only aliases with an IPv6 target require explicit disposition and live provider verification before delegation.
