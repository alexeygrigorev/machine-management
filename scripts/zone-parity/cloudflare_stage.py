"""Cloudflare DNS-only inventory, additive import, and pending-zone wire checks."""
from collections import Counter
from dataclasses import dataclass, field
import json
import os
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener

from zone_parity import (
    CheckError, authoritative, delegation, fqdn, ipv4, parse, query,
    row_labels, rrset, target_family, targets, wires,
)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Cloudflare:
    def __init__(self):
        self.token = os.environ.get("CLOUDFLARE_API_TOKEN") or os.environ.get("CF_API_TOKEN")
        if not self.token:
            raise CheckError("Cloudflare DNS API token unavailable; local replicas were checked")
        self.opener = build_opener(NoRedirect())

    def request(self, path, *, payload=None, params=None):
        url = "https://api.cloudflare.com/client/v4" + path
        if params:
            url += "?" + urlencode(params)
        body = json.dumps(payload).encode() if payload is not None else None
        request = Request(url, data=body, headers={
            "Authorization": f"Bearer {self.token}", "Content-Type": "application/json",
        })
        try:
            with self.opener.open(request, timeout=20) as response:
                result = json.load(response)
        except HTTPError as error:
            raise CheckError(f"Cloudflare API returned HTTP {error.code}; response omitted") from None
        except (URLError, TimeoutError, ValueError):
            raise CheckError("Cloudflare API request failed; response omitted") from None
        if result.get("success") is not True:
            raise CheckError("Cloudflare API rejected the request; response omitted")
        return result

    def zone(self, name):
        listing = self.request("/zones", params={"name": name.rstrip("."), "per_page": 50})
        matches = [z for z in listing["result"] if fqdn(z["name"]) == name]
        if len(matches) != 1 or listing.get("result_info", {}).get("total_pages", 1) > 1:
            raise CheckError(f"{name} requires exactly one accessible Cloudflare zone")
        return matches[0]

    def records(self, path):
        cursor = ""
        seen = set()
        while cursor not in seen:
            seen.add(cursor)
            result = self.request(path + "/dns_records", params={"per_page": 100, "cursor": cursor})
            yield from result["result"]
            cursor = result.get("result_info", {}).get("cursor")
            if not cursor:
                # Prevent a partial inventory if the API unexpectedly used numbered pagination.
                if result.get("result_info", {}).get("total_pages", 1) > 1:
                    raise CheckError("Cloudflare DNS record cursor missing from a multi-page inventory")
                return
        raise CheckError("Cloudflare DNS record cursor repeated; inventory incomplete")


@dataclass(frozen=True)
class Desired:
    payload: dict = field(repr=False)
    sources: tuple = field(repr=False)


def desired_records(zone, replica, paid):
    desired = []
    aliases = {}
    for key, record in zone.records.items():
        if record.owner == zone.name and record.kind in {"NS", "SOA"}:
            continue
        if record.target:
            aliases.setdefault(record.owner, []).append(replica[key])
            continue
        for data in record.data:
            content = data.to_text()
            payload = {"name": record.owner[:-1], "type": record.kind, "ttl": record.ttl}
            if record.kind in {"A", "AAAA", "CNAME"}:
                payload["proxied"] = False
            if record.kind == "MX":
                payload["priority"] = data.preference
                content = data.exchange.to_text()
            if record.kind == "SRV":
                payload["data"] = {
                    "priority": data.priority, "weight": data.weight,
                    "port": data.port, "target": data.target.to_text(),
                }
                content = None
            if record.kind == "CAA":
                payload["data"] = {"flags": data.flags, "tag": data.tag.decode(), "value": data.value.decode()}
                content = None
            if record.kind == "DS":
                payload["data"] = {
                    "key_tag": data.key_tag, "algorithm": data.algorithm,
                    "digest_type": data.digest_type, "digest": data.digest.hex(),
                }
                content = None
            if content is not None:
                payload["content"] = content
            desired.append(Desired(payload, (record,)))

    for owner, sources in aliases.items():
        if len({r.target for r in sources}) != 1:
            raise CheckError(f"{zone.name} has an alias owner with different family targets")
        if any(fqdn(item.payload["name"]) == owner and item.payload["type"] in
               ({"A", "AAAA", "CNAME"} if owner == zone.name else
                {"A", "AAAA", "CAA", "CNAME", "MX", "NS", "SOA", "TXT", "SRV", "DS"}) for item in desired):
            raise CheckError(f"{zone.name} has an alias owner with incompatible Cloudflare records")
        desired.append(Desired({
            "name": owner[:-1], "type": "CNAME", "content": sources[0].target,
            "ttl": max(60, *(r.ttl for r in sources)), "proxied": False,
            **({"settings": {"flatten_cname": True}} if paid and owner != zone.name else {}),
        }, tuple(sources)))
    return desired


def record_key(row):
    """Compare exact values and TXT chunk boundaries without rendering them."""
    kind = row["type"]
    content = row.get("content", "")
    if kind == "MX":
        content = f"{row['priority']} {content}"
    if kind in {"SRV", "CAA", "DS"}:
        data = row.get("data") or {}
        if kind == "SRV":
            content = "{priority} {weight} {port} {target}".format(**data)
        elif kind == "CAA":
            content = f"{data['flags']} {data['tag']} {json.dumps(data['value'])}"
        else:
            content = "{key_tag} {algorithm} {digest_type} {digest}".format(**data)
    if kind not in {"A", "AAAA", "CAA", "CNAME", "DS", "MX", "NS", "SOA", "SRV", "TXT"}:
        # Keep unsupported destination rows visible as extras.
        content_key = json.dumps(row, sort_keys=True).encode()
    else:
        content_key = parse(kind, content).to_digestable()
    return (
        fqdn(row["name"]), kind, content_key, row["ttl"], bool(row.get("proxied")),
        bool((row.get("settings") or {}).get("flatten_cname")),
    )


def compare(desired, current, minimum):
    wanted = Counter(record_key(item.payload) for item in desired)
    actual = Counter(record_key(row) for row in current)
    extra = actual - wanted
    missing_keys = wanted - actual
    missing = []
    for item in desired:
        key = record_key(item.payload)
        if missing_keys[key]:
            missing_keys[key] -= 1
            missing.append(item)
    invalid_ttl = sum(
        not isinstance(item.payload["ttl"], int) or not minimum <= item.payload["ttl"] <= 86400
        for item in desired
    )
    return missing, extra, invalid_ttl


def describe_differences(zone, missing, extra):
    labels = row_labels(zone)
    known = {owner for owner, _ in zone.records}
    for label, differences in (
        ("Missing", Counter((fqdn(item.payload["name"]), item.payload["type"]) for item in missing)),
        ("Extra or differing", Counter((key[0], key[1]) for key in extra.elements())),
    ):
        for (owner, kind), count in sorted(differences.items()):
            shown_owner = labels.get(owner, owner) if owner in known else "[unmapped owner]"
            shown_kind = kind if kind in {"A", "AAAA", "CAA", "CNAME", "DS", "MX", "NS", "SOA", "SRV", "TXT"} else "other"
            print(f"  - {label} `{shown_owner}` {shown_kind}, {count} value(s).")


def guard(zone, metadata, settings):
    assigned = {fqdn(ns) for ns in metadata.get("name_servers", [])}
    if (
        metadata.get("status") != "pending" or metadata.get("type") != "full"
        or not assigned or assigned & set(zone.servers)
        or settings.get("multi_provider") is not False
        or settings.get("flatten_all_cnames") is not False
    ):
        raise CheckError(f"{zone.name} Cloudflare zone is not a pending full zone with isolated DNS settings")
    delegation(zone)
    return assigned


def wire_check(zone, desired, nameservers):
    groups = {}
    for item in desired:
        key = (fqdn(item.payload["name"]), item.payload["type"])
        groups.setdefault(key, []).append(item)
    failures = 0
    shape_changes = 0
    for server in sorted(nameservers):
        address = ipv4(server)
        ns = query(address, zone.name, "NS")
        soa = query(address, zone.name, "SOA")
        if (
            not authoritative(ns) or targets(rrset(ns, zone.name, "NS")) != nameservers
            or not authoritative(soa) or not rrset(soa, zone.name, "SOA")
        ):
            failures += 1
        for (owner, kind), items in groups.items():
            first = items[0]
            is_alias = bool(first.sources[0].target)
            flattened = is_alias and (owner == zone.name or bool(first.payload.get("settings")))
            if flattened:
                families = {record.kind for record in first.sources}
                for family in ("A", "AAAA"):
                    reply = query(address, owner, family)
                    result = rrset(reply, owner, family)
                    if not authoritative(reply) or bool(result) != (family in families):
                        failures += 1
                    elif result:
                        # CloudFront selects addresses by DNS vantage; compare family/shape here.
                        failures += not bool(target_family(first.sources[0].target, family))
                        failures += result.ttl != first.payload["ttl"]
                    elif reply.answer:
                        failures += 1
                reply = query(address, owner, "CNAME")
                failures += not authoritative(reply) or bool(reply.answer)
                continue
            reply = query(address, owner, kind)
            result = rrset(reply, owner, kind)
            expected = (
                {parse("CNAME", first.payload["content"]).to_digestable()} if is_alias
                else {record_key(item.payload)[2] for item in items}
            )
            failures += (
                not authoritative(reply) or not result or wires(result) != expected
                or result.ttl != first.payload["ttl"]
            )
            if is_alias:
                shape_changes += 1
                expected_cname = {parse("CNAME", first.payload["content"]).to_digestable()}
                for family in ("A", "AAAA"):
                    alias_answer = query(address, owner, family)
                    cname = rrset(alias_answer, owner, "CNAME")
                    failures += not authoritative(alias_answer) or wires(cname or ()) != expected_cname
                if {record.kind for record in first.sources} == {"A"}:
                    shape_changes += bool(target_family(first.sources[0].target, "AAAA"))
        for kind in ("CAA", "DNSKEY"):
            if (zone.name, kind) not in groups:
                negative = query(address, zone.name, kind)
                failures += not authoritative(negative) or bool(negative.answer)
    return failures, shape_changes


def offline_plan(zones, replicas):
    print("## Cloudflare DNS-only mapping (offline)\n")
    for zone in zones:
        desired = desired_records(zone, replicas[zone.name], paid=False)
        aliases = [item for item in desired if item.sources[0].target]
        labels = row_labels(zone)
        print(f"- {zone.name} maps to **{len(desired)} DNS records** including "
              f"**{len(aliases)} alias-to-CNAME mappings**. Apex NS and SOA are provider-owned.")
        for item in aliases:
            owner = item.sources[0].owner
            families = {record.kind for record in item.sources}
            target_ipv6 = bool(target_family(item.sources[0].target, "AAAA"))
            shape = "apex flattening" if owner == zone.name else "non-apex CNAME"
            print(f"  - `{labels.get(owner, owner)}` uses {shape}, TTL {item.payload['ttl']}s. "
                  f"Source families {', '.join(sorted(families))}. "
                  f"Target AAAA {'present' if target_ipv6 else 'absent'}.")


def run(zones, replicas, apply):
    api = Cloudflare()
    plans = []
    ready = True
    print("## Cloudflare DNS-only comparison\n")
    for zone in zones:
        metadata = api.zone(zone.name)
        path = "/zones/" + metadata["id"]
        settings = api.request(path + "/dns_settings")["result"]
        plan = ((metadata.get("plan") or {}).get("legacy_id") or "").lower()
        paid = plan in {"pro", "business", "enterprise"}
        desired = desired_records(zone, replicas[zone.name], paid)
        minimum = 30 if plan == "enterprise" else 60
        missing, extra, invalid_ttl = compare(desired, api.records(path), minimum)
        status = "pending" if metadata.get("status") == "pending" else "not pending"
        print(f"- {zone.name} is {status}. Desired **{len(desired)}**, missing **{len(missing)}**, "
              f"extra or differing **{extra.total()}**, unsupported TTL **{invalid_ttl}**. "
              f"Non-apex alias mapping uses {'per-record flattening' if paid else 'DNS-only CNAME'}.")
        describe_differences(zone, missing, extra)
        ready &= not (extra or invalid_ttl)
        plans.append((zone, path, desired, minimum, missing, metadata, settings))

    for zone, _, _, _, _, metadata, settings in plans:
        guard(zone, metadata, settings)
    if not apply:
        return int(not ready or any(plan[4] for plan in plans))
    if not ready:
        raise CheckError("Cloudflare import requires resolving record or TTL differences before adding data")

    for zone, path, desired, minimum, _, _, _ in plans:
        # Repeat the safety gates and diff before creating any records in this zone.
        settings = api.request(path + "/dns_settings")["result"]
        assigned = guard(zone, api.request(path)["result"], settings)
        missing, extra, invalid_ttl = compare(desired, api.records(path), minimum)
        if extra or invalid_ttl:
            raise CheckError(f"{zone.name} Cloudflare records changed during preflight")
        for item in missing:
            api.request(path + "/dns_records", payload=item.payload)
        remaining, extra, _ = compare(desired, api.records(path), minimum)
        if remaining or extra:
            raise CheckError(f"{zone.name} Cloudflare read-back differs after import")
        failures, shape = wire_check(zone, desired, assigned)
        print(f"- {zone.name} added **{len(missing)}**. API read-back matched. "
              f"Direct Cloudflare wire discrepancies **{failures}**, alias shape observations **{shape}**.")
        ready &= not (failures or shape)
    return int(not ready)
