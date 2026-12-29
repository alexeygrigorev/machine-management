# Sandbox public DNS rehearsal

The rehearsal reads the delegated Route 53 zones for `aisl.click`, `pocketshell.io` and shared `dtcdev.click` using the default AWS caller. It checks account `817685572750` before inventory, pins all three hosted-zone IDs and rejects a private or unexpectedly changed source. It stages the full public data privately on ephemeral IPv4 loopback UDP and TCP listeners. A private parent emits NS referrals to the baseline, candidate and restored authority sets. The rollback test restores the original NS and SOA, rechecks every record, and exercises the candidate view again to account for clients holding its referral. Live provider and parent records are read again at the end. [Run evidence](EVIDENCE.md)

## Shared zone protection

The AWS wrapper permits only STS caller identity and hosted zone, record list and DNSSEC reads for the three pinned IDs. Its tests reject change batches and zone deletes before launching the CLI. This is a tool-level safeguard. Other AWS clients still need their own controls. Never restore a complete rehearsal snapshot over a live zone. On drift discard the sample and repeat inventory.

Track 3 owns the Hub switch. Preserve the Hub origin, current aliases and test names. Require an immediate live read before the switch, an owner-scoped change batch that checks expected prior records, and authoritative readback after propagation. Hold delegation through the agreed observation period of at least seven days and coordinate with Track 3 before moving it.

## Replay

Run from the repository root with Linux, Python 3.11+, `uv`, AWS CLI, BIND `delv` and access to authoritative DNS. The default BIND DNS transport is `1.1.1.1`; `--validating-resolver` accepts an alternative that returns DNSSEC material. BIND validates the DS denial using its root trust anchor. The script separately checks the actual TLD authorities for the live referral and signed denial and verifies DNSKEY NODATA on the child. If a parent DS or child signing appears, the unsigned rehearsal fails. A signed migration requires its own planned sequence.

```sh
systemd-run --user --scope --quiet -p MemorySwapMax=0 \
  uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/sandbox/rehearse.py

uv run --no-project --with dnspython==2.8.0 python -B -m unittest discover \
  -s scripts/zone-parity/sandbox -v
```

With OS swap disabled, the replay can run directly without the scope. The script checks the process swap limit before fetching records and disables core dumps. Zone payloads remain in process memory. Output includes types, TTLs and counts and uses per-zone owner ordinals for non-apex records. The only configured full copies are ephemeral and refuse queries outside the test authorities and zone transfers.

### Optional two-node SSH replay

Coordinate both exact hosts with the operator before running this variation. The local test still runs first. Append the two explicitly authorized SSH aliases, for example:

```sh
systemd-run --user --scope --quiet -p MemorySwapMax=0 \
  uv run --no-project --with dnspython==2.8.0 python -B scripts/zone-parity/sandbox/rehearse.py \
  --authorized-ssh-host first-approved-host --authorized-ssh-host second-approved-host
```

The rehearsal uses Linux hosts with Python 3.11+, trusted SSH host keys, user systemd managers and writable tmpfs at `/dev/shm`. Preflight checks both nodes before transmitting records. A transient scope sets MemorySwapMax=0 for each remote Python process and rechecks the limit before reading input on swap-enabled machines. This protects the rehearsal process. It leaves the host SSH daemon and system swap configuration unchanged. Use only these public zones. Never send credentials or private-zone contents through this tool.

SSH carries public DNS data on stdin. The helper bundle alone goes to a unique temporary directory on tmpfs. The replicas bind high ports on loopback and exit after the checks. The clients test both UDP and TCP locally on each node. A 90-second alarm bounds the remote run.

## Delegation plan for future operator review

1. Confirm ownership and dependency approval for each zone, especially shared `dtcdev.click`. Inventory each zone again right before the window. Qualify a continuously maintained authoritative implementation with independent failure domains, TCP and UDP port 53 reachability, recursion disabled, transfer restrictions and monitoring. The rehearsal server is for parity checks only. Verify operational alias support while retaining the current CloudFront and API Gateway origins.
2. Reserve `ns1.datatalks.club.` and `ns2.datatalks.club.` in their naming zone after explicit approval and a fresh collision check. Both names were NXDOMAIN for A, AAAA and CNAME on all four current naming-zone authorities and were tested only with synthetic loopback A records. They are out of bailiwick for all three sandbox zones, so routing depends on normal, independently available resolution of `datatalks.club`. Publish approved, externally reachable node addresses there first and verify direct and recursive resolution before using the names at any registrar. Avoid concurrent changes to that naming zone and the sandbox delegations.
3. Before any registrar action, verify every RRset on both prospective authorities, including MX, DKIM/SPF TXT/CNAME, verification records, apex data, negatives and TTLs. Check endpoint behavior for redirects, PocketShell and the shared services. Confirm the parent NS and DS and Route 53 signing status immediately before the change. The observed child NS TTL was **172800s** for all three, parent NS TTLs were **900s** for `.click` and **3600s** for `.io`, and parent DS negative TTLs were **300s** and **3600s**, respectively. Use fresh measurements to plan overlap and avoid combining the initial NS move with DNSSEC enablement.
4. Save the original parent NS and DS state and roll one zone at a time in an approved window. Verify each parent view and several validating recursive vantage points, then run service canaries. Keep both authorities and the existing targets available through the maximum observed NS and response TTLs, measured from the last possible refills. If parity, DNSSEC, reachability or application checks fail, restore the original registrar delegation and its compatible DS state. Recheck both views while caches converge. The private rollback exercises the authority responses and referral restoration, without measuring registrar publication or recursive-cache timing.

## Open blockers

- The isolated copies freeze one complete live answer for each positive alias at its sampled TTL. They also preserve NODATA when it matched the source alias and target. A permanent replacement needs an alias mechanism that tracks target rotation, DNS TTLs and family behavior. Do not deploy the sampled addresses as A or AAAA records.
- One `aisl.click` CloudFront alias consistently returned NODATA at the owner and target. Confirm intended service behavior before migrating it. The `aisl.click` apex and one shared-zone A-only alias had targets that also published IPv6. Verify A-only behavior at the destination or approve and test an explicit IPv6 change.
- Publicly reachable candidate authorities, naming-zone publication, mail and application canaries, and registrar and cache propagation remain separate delivery gates. No production service, DNS record, registrar delegation or IaC was modified by this rehearsal.
