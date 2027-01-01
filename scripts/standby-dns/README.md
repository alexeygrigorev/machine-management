# datatalks.club standby authorities

This is the bootstrap deployed to contabo-b and contabo-c. Route 53 remains authoritative. Never delegate based on these checks alone. The proposed [infrastructure home](https://github.com/DataTalksClub/aws-infra/blob/main/docs/architecture/website-infrastructure-home.md) owns the future record model and publication workflow.

Use NSD and python3-dnspython on the two Ubuntu hosts. Restrict the listener to the node's public IPv4 address by replacing ADDRESS in nsd.conf.in under /etc/nsd/nsd.conf.d/dtc.conf. Permit inbound UDP and TCP 53 to that address. Check for listener conflicts and keep the system resolver intact. Do not enable recursion or transfers.

Install standby.py and the single-line address file under /etc/dtc-dns, owned by root. The root-only route53.json input is the ResourceRecordSets array for Z0281242PI0PE0H5MGDA. It is a point-in-time bootstrap. The timer refreshes rotating aliases and checks the published zone every minute. It cannot discover new static records. Do not activate the experimental Cloudflare input or distribute provider credentials. Replace the snapshot with the reviewed Terraform projection when approved.

On first installation only, run python3 -IB /etc/dtc-dns/standby.py --initial before starting NSD. Validate nsd-checkconf and nsd-checkzone, then start NSD, run the script with --check and install the two systemd units. Enable dtc-dns.timer. Check the service result and journal on both machines. The script checks the candidate before atomic replacement and rolls back if reload or verification fails. Keep the last working input for recovery.

Run from the machine-management checkout with gated AWS main read access for the second command.

```sh
uv run --no-project --with dnspython==2.8.0 python -B -m unittest discover -s scripts/standby-dns
uv run --no-project --with dnspython==2.8.0 python -B scripts/standby-dns/prove.py
```

The external check compares static sets exactly. Dynamic CDN answers can differ by location. Family and count checks alone do not prove alias equivalence. Require a separate origin, certificate, registry glue and geographic independence check before any delegation.
