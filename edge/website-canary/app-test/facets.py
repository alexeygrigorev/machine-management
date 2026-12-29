"""Authenticated facets import probes and disposable database assertions."""

import gzip
import hashlib
import json
import os
import time
from datetime import timedelta

from django.contrib.auth import get_user_model
from django.contrib.auth.models import Permission
from django.utils import timezone
from management_auth.constants import DIGEST_ALGORITHM, DIGEST_VERSION
from management_auth.models import APICredential, APIPrincipal
from management_auth.services import create_principal
from management_auth.tokens import encode_secret, generate_token

IMPORT = "/api/v1/admin/project-enrichment/facets/import"
APP_WIRE_LIMIT = 2 * 1024 * 1024
IMPORT_LIMIT = 8 * 1024 * 1024
EVIDENCE = "The synthetic workshop stores weather observations in BigQuery."
SECTION = "A weather station measures air temperature and wind. Archive the readings for the next lesson. "
BODY_DENY_MARKER = "DTC_PRIVATE_DENY_IN_BODY"


def _credential():
    staff = get_user_model().objects.create_user(
        username="fixture-importer", email="importer@example.invalid", is_staff=True
    )
    permission = Permission.objects.get(
        content_type__app_label="courses", codename="change_project"
    )
    staff.user_permissions.add(permission)
    principal = create_principal(
        kind=APIPrincipal.Kind.HUMAN,
        name="Synthetic importer",
        identity_snapshot="fixture-importer",
        user=staff,
        created_by=staff,
    )
    principal.permissions.add(permission)
    generated = generate_token()
    APICredential.objects.create(
        principal=principal,
        name="Private rehearsal credential",
        prefix=generated.prefix,
        digest_algorithm=DIGEST_ALGORITHM,
        digest_version=DIGEST_VERSION,
        secret_digest=encode_secret(generated.secret),
        scopes=["courses.project_facets.import"],
        expires_at=timezone.now() + timedelta(hours=1),
        created_by=staff,
    )
    return {
        "Authorization": f"Bearer {generated.raw}",
        "Content-Type": "application/json",
    }


def _item(repo):
    return {
        "repo": repo,
        "schema": "project-facets-v1",
        "course": "de",
        "readme_state": "full",
        "repo_kind": "project",
        "facets": {"warehouse": ["bq"]},
        "confidence": {"warehouse": "high"},
        "evidence": {"warehouse": EVIDENCE},
        "brief": EVIDENCE + " ",
    }


def _body(repos, size=None, *, brief_suffix=""):
    items = [_item(repo) for repo in repos]

    def encode():
        return json.dumps(
            {"items": items}, separators=(",", ":"), ensure_ascii=True
        ).encode()

    if size is not None:
        per_item, remainder = divmod(
            size - len(encode()) - len(brief_suffix), len(items)
        )
        assert per_item > 0
        for index, item in enumerate(items):
            length = per_item + (index < remainder)
            item["brief"] += (SECTION * (length // len(SECTION) + 1))[:length]
    items[-1]["brief"] += brief_suffix
    body = encode()
    assert size is None or len(body) == size
    return body


def _stored(repos):
    from courses.models import ProjectRepoFacet

    return set(
        ProjectRepoFacet.objects.filter(
            enrichment__repo__in=repos, key="warehouse", value="bigquery"
        ).values_list("enrichment__repo", flat=True)
    )


def _absent(repos):
    from courses.models import ProjectRepoFacet

    assert not ProjectRepoFacet.objects.filter(enrichment__repo__in=repos).exists()


def check_facets(browser, expect):
    from courses.models import ProjectRepoEnrichment

    normalize = os.environ.get("REHEARSAL_NORMALIZE") == "1"
    dense = [f"fixture-weather/course-project-{index:03d}" for index in range(100)]
    gzip_dense = (
        [f"fixture-weather/gzip-project-{index:03d}" for index in range(100)]
        if normalize
        else []
    )
    controls = {
        kind: [f"fixture-weather/{kind}-control"]
        for kind in ("gzip", "wire", "inflate", "expanded-wire")
    }
    ProjectRepoEnrichment.objects.bulk_create(
        ProjectRepoEnrichment(repo=repo, repo_lower=repo)
        for repo in dense
        + gzip_dense
        + [repo for repos in controls.values() for repo in repos]
    )
    auth = _credential()
    gzip_headers = {**auth, "Content-Encoding": "gzip"}

    def post(label, data, status, cache, *, headers=auth, direct=False, expanded=None):
        size = f"{len(data)} B wire"
        if expanded is not None:
            size += f", {expanded} B expanded"
        response = browser.request(
            "POST", IMPORT, data=data, headers=headers, direct=direct
        )
        expect(response, status, cache, f"facets {label} ({size})")
        if (
            normalize
            and not direct
            and status == 200
            and headers.get("Content-Encoding") == "gzip"
        ):
            assert (
                response.headers.get("X-Rehearsal-Wire-SHA256")
                == hashlib.sha256(data).hexdigest()
            ), label
        if not direct:
            time.sleep(1.05)  # Match the ingress limit of one import per second.
        return response

    def created(response, count):
        payload = response.json()
        assert (payload["created"], payload["rejected"], payload["total"]) == (
            count,
            0,
            count,
        )
        assert not payload["dry_run"]

    def unchanged(response, count):
        payload = response.json()
        assert (payload["unchanged"], payload["rejected"], payload["total"]) == (
            count,
            0,
            count,
        )
        assert not payload["dry_run"]

    gzip_json = _body(controls["gzip"])
    compressed = gzip.compress(gzip_json, mtime=0)
    post(
        "missing credentials",
        gzip_json,
        401,
        "BYPASS",
        headers={"Content-Type": "application/json"},
    )
    _absent(controls["gzip"])
    if normalize:
        response = post(
            "normalized gzip write",
            compressed,
            200,
            "BYPASS",
            headers=gzip_headers,
            expanded=len(gzip_json),
        )
    else:
        post(
            "raw gzip rejected by CRS",
            compressed,
            400,
            "-",
            headers=gzip_headers,
            expanded=len(gzip_json),
        )
        _absent(controls["gzip"])
        response = post(
            "gzip direct to Django",
            compressed,
            200,
            "-",
            headers=gzip_headers,
            direct=True,
            expanded=len(gzip_json),
        )
    created(response, 1)
    assert _stored(controls["gzip"]) == set(controls["gzip"])

    wire = controls["wire"]
    oversize_cache = "-" if normalize else "BYPASS"
    post(
        "dense identity Django wire limit + 1",
        _body(wire, APP_WIRE_LIMIT + 1),
        413,
        oversize_cache,
    )
    _absent(wire)
    post("identity at ingress ceiling", _body(wire, IMPORT_LIMIT), 413, oversize_cache)
    _absent(wire)
    post("identity ingress ceiling + 1", _body(wire, IMPORT_LIMIT + 1), 413, "-")
    _absent(wire)

    large = _body(controls["inflate"], IMPORT_LIMIT + 1)
    packed = gzip.compress(large, mtime=0)
    post(
        "gzip expansion ceiling + 1 through edge",
        packed,
        413 if normalize else 400,
        "-",
        headers=gzip_headers,
        expanded=len(large),
    )
    _absent(controls["inflate"])
    post(
        "gzip expansion ceiling + 1 direct to Django",
        packed,
        413,
        "-",
        headers=gzip_headers,
        direct=True,
        expanded=len(large),
    )
    _absent(controls["inflate"])

    body = _body(dense, APP_WIRE_LIMIT)
    response = post("dense 100-item write at Django wire limit", body, 200, "BYPASS")
    created(response, 100)
    assert _stored(dense) == set(dense)

    packed_batch = gzip.compress(body, mtime=0)
    if normalize:
        response = post(
            "normalized gzip 100-item replay",
            packed_batch,
            200,
            "BYPASS",
            headers=gzip_headers,
            expanded=len(body),
        )
        unchanged(response, 100)
    else:
        post(
            "raw gzip 100-item replay",
            packed_batch,
            400,
            "-",
            headers=gzip_headers,
            expanded=len(body),
        )
    post(
        "gzip 100-item WAF probe",
        packed_batch,
        403,
        "-",
        headers={**gzip_headers, "X-Canary-WAF-Probe": "block"},
        expanded=len(body),
    )

    expanded = controls["expanded-wire"]
    above_wire_limit = _body(expanded, APP_WIRE_LIMIT + 1)
    packed_above_wire = gzip.compress(above_wire_limit, mtime=0)
    if normalize:
        response = post(
            "normalized gzip beyond Django wire limit",
            packed_above_wire,
            200,
            "BYPASS",
            headers=gzip_headers,
            expanded=len(above_wire_limit),
        )
        created(response, 1)
        assert _stored(expanded) == set(expanded)
    response = post(
        "gzip beyond Django wire limit direct to Django",
        packed_above_wire,
        200,
        "-",
        headers=gzip_headers,
        direct=True,
        expanded=len(above_wire_limit),
    )
    if normalize:
        unchanged(response, 1)
    else:
        created(response, 1)
    assert _stored(expanded) == set(expanded)
    assert _stored(dense) == set(dense)

    if normalize:
        marked = _body(gzip_dense, IMPORT_LIMIT, brief_suffix=" " + BODY_DENY_MARKER)
        assert marked.endswith((BODY_DENY_MARKER + '"}]}').encode())
        post(
            "normalized gzip body-only WAF rejection at expansion limit",
            gzip.compress(marked, mtime=0),
            403,
            "-",
            headers=gzip_headers,
            expanded=len(marked),
        )
        _absent(gzip_dense)

        payload = _body(gzip_dense, IMPORT_LIMIT)
        packed_dense = gzip.compress(payload, mtime=0)
        response = post(
            "normalized gzip 100-item write at expansion limit",
            packed_dense,
            200,
            "BYPASS",
            headers=gzip_headers,
            expanded=len(payload),
        )
        created(response, 100)
        assert _stored(gzip_dense) == set(gzip_dense)
        response = post(
            "gzip 100-item replay at expansion limit direct to Django",
            packed_dense,
            200,
            "-",
            headers=gzip_headers,
            direct=True,
            expanded=len(payload),
        )
        unchanged(response, 100)
        assert _stored(gzip_dense) == set(gzip_dense)

    print(
        f"PASS facets database state: {len(dense) + len(gzip_dense)} dense repositories "
        "and two gzip control repositories "
        "have the expected fact; rejected cases wrote no facets",
        flush=True,
    )
