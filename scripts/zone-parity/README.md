# Main public DNS staging runbook

## Rehearsal result

The [record-by-record evidence](EVIDENCE.md) covers 50 Route 53 RRsets for `datatalks.club` and 24 for `aishippinglabs.com`, in AWS main account `387546586013`. Each source RRset was queried on all four of its live Route 53 authorities using non-recursive DNS over IPv4. Both isolated replicas answered all of their records over UDP and TCP. The parent delegation matched Route 53 on all 6 observed `.club` and 13 observed `.com` authorities. Each parent returned authoritative DS NODATA with its SOA and DNSSEC denial records. Route 53 reported `NOT_SIGNING` and the child authorities returned DNSKEY NODATA. The rehearsal checked those published signals without independently validating the parent denial signatures.

An authorized Cloudflare DNS token was unavailable. The staging run used ephemeral loopback authorities and the Cloudflare plan was generated and tested locally. Cloudflare zone status, API writes and provider answers are unverified. The private `website.internal` zone is outside this rehearsal.

## Run locally

Run from the repository root with Python 3.11+, `uv`, AWS CLI, the authorized `main` profile, and outbound DNS access. The commands pin dnspython and verify the AWS account. Only the two public hosted zone IDs are loaded.

```sh
uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/run.py check
uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/run.py cloudflare-plan
uv run --no-project --with dnspython==2.8.0 python -B -m unittest discover -s scripts/zone-parity -v
```

`check` and `cloudflare-plan` build and query the complete replicas, then close the sockets. For a live local copy, keep this foreground process open. Ctrl+C ends it.

```sh
uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/run.py serve --port 15353
dig @127.0.0.1 -p 15353 datatalks.club MX +norecurse +noall +comments
dig @127.0.0.1 -p 15353 aishippinglabs.com SOA +tcp +norecurse +noall +comments
```

The listener binds to `127.0.0.1` for both protocols. It serves only these authorities, with recursion and zone transfers refused. It uses the configured system resolver for upstream address lookup while building the snapshots. Keep the loopback authority on a trusted host and avoid printing query payloads in shared terminals. Zone data and validation values stay in Python process memory. The report contains owner names, types, TTLs and counts, replacing token-like owner labels with placeholders. It never writes out a raw zone file. Evidence for the aliases records the TTL range seen across authorities and whether the live answer addresses overlap a separate CloudFront target query. The replica freezes one complete answer and its TTL per family until it restarts. CloudFront address rotation and resolver vantage can change the observed addresses and TTLs.

## Stage Cloudflare DNS-only copies

1. Use a short-lived API token injected into the process environment as `CLOUDFLARE_API_TOKEN` or `CF_API_TOKEN`. Scope it to the two target zones with Zone Read and DNS Read for the diff, and DNS Write for the import. The existing destination zones must be full and pending, with multi-provider DNS and flatten-all disabled. Leave Route 53 delegated at the parent. Serialize Cloudflare editing and registrar work while importing.
2. Run the offline plan, then run the read-only diff with the token present. The read-only diff checks both zones for pending full status, separate assigned nameservers, isolated DNS settings and unchanged parent delegation even when every record matches. Exit code 1 means missing records, extras, mismatches, unsupported TTLs or a failed prerequisite. The diff reports which known owner and type need attention, without printing values. Treat any unexpected destination row as a review item before import.
3. Run import while both zones are still pending. It repeats delegation and status checks, adds missing DNS-only entries, and reads all records back through the API. It then queries both assigned Cloudflare authorities directly for record answers and alias coverage. Read-back differences or wire gaps return a nonzero exit. If a request fails mid-import, run the diff again. Successfully added matching records are skipped on retry. The tool has no zone creation, replacement, deletion, proxy enablement, DNS settings update, or delegation operation.

```sh
uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/run.py cloudflare-diff
uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/run.py cloudflare-import
```

The plan maps to 51 Cloudflare records for `datatalks.club` and 21 for `aishippinglabs.com`. It expands each multi-value RRset into individual records and collapses same-target Route 53 alias families into one DNS-only CNAME pointing to the existing distribution. Cloudflare owns the destination apex NS and SOA. Static records retain TTL and TXT string boundaries. Each alias CNAME uses the greater of 60 seconds or the largest observed TTL at its owner. Apex CNAMEs use Cloudflare's built-in flattening. Paid plans with recognized metadata request selective flattening for non-apex aliases. On Free, the non-apex mappings return CNAMEs on the wire. Leave global flattening disabled so DKIM and certificate-validation CNAMEs remain visible. [Cloudflare flattening behavior](https://developers.cloudflare.com/dns/cname-flattening/set-up-cname-flattening/) · [Cloudflare TTL limits](https://developers.cloudflare.com/dns/manage-dns-records/reference/ttl/) · [Pending zone status](https://developers.cloudflare.com/dns/zone-setups/reference/domain-status/)

## Open gates for a future cutover

- Three Route 53 aliases are IPv4-only even though their CloudFront targets publish IPv6. These are `certificate.datatalks.club`, `cdn.aishippinglabs.com` and `certificates.aishippinglabs.com`. A DNS-only CNAME can expose the target's AAAA. Selective flattening can return AAAA too. Require a deliberate IPv6 and TLS review of those paths, or qualify a DNS-only origin that publishes only IPv4. Sampled CDN IPs are unsuitable as static destination records.
- Recheck both pending Cloudflare authorities after import and follow up on any differences in aliases, proxy state, TTL, TXT chunking, DNSKEY, certificate-validation CNAMEs or mail answers. The public check used direct authoritative IPv4 queries from this workspace. Check the staged destination from additional resolver vantage points before moving delegation.
- The DNS mail rehearsal covers MX, SPF, DMARC, SES and other published DKIM records, custom MAIL FROM and relevant verification entries. Validate controlled sends for both identities, aligned headers, delivery and bounce/complaint events, Google inbound mail for `datatalks.club`, and the Ireland SES inbound receipt route for `aishippinglabs.com` as part of the future cutover window. The staged DNS checks did not send mail or exercise delivery events.
- Acquire separate approval for registrar changes. Recheck parent NS and DS and Route 53 signing immediately before any change, and record the current delegation and observed TTLs for rollback. Hold Route 53 DNS and existing CloudFront origins throughout the overlap. Change delegation with the verified DNSSEC sequence for the then-current state, and check authoritative and validating recursive answers immediately after. On DNS, mail or HTTP regressions, restore the prior delegation and compatible DS state at the registrar. Continue checking both providers through parent and resolver cache expiry. Enable destination DNSSEC only under its own verified change procedure.
