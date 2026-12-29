"""Drive the private HTTP chain and assert observable cache, WAF and app behavior."""

import hashlib
import hmac
import math
import os
import re
import time
import uuid
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

import django
import requests
from fixtures import EVENT_SLUG, MEMBER, OPERATOR, SPEAKER

EDGE = "http://127.0.0.1:8083"
DJANGO = "http://127.0.0.1:8000"
ORIGIN = "https://datatalks.club"
SETTINGS = "/accounts/settings/"
LOGIN = "/accounts/login/"
TIMEZONE = "/accounts/settings/timezone/"
CREATE_EVENT = "/studio/events/create"
WEBHOOK = "/api/webhooks/github"


class Browser:
    def __init__(self):
        self.session = requests.Session()
        self.session.trust_env = False

    def request(self, method, path, *, headers=None, direct=False, **kwargs):
        # TLS is represented by the fixed proxy scheme inside the no-egress
        # namespace. Replay only this browser's first-party cookies, including
        # Secure cookies that requests would withhold from a loopback HTTP URL.
        merged = {"Host": "datatalks.club", "User-Agent": "DTC app rehearsal"}
        if direct:
            merged["X-Forwarded-Proto"] = "https"
        else:
            merged["X-Forwarded-For"] = "192.0.2.10"
        if self.session.cookies:
            merged["Cookie"] = "; ".join(
                f"{cookie.name}={cookie.value}" for cookie in self.session.cookies
            )
        if method == "POST":
            merged["Origin"] = ORIGIN
        merged.update(headers or {})
        return self.session.request(
            method,
            (DJANGO if direct else EDGE) + path,
            headers=merged,
            allow_redirects=False,
            timeout=8,
            **kwargs,
        )

    def csrf(self):
        return self.session.cookies.get("csrftoken")


def expect(response, status, cache, label):
    observed = response.headers.get("X-Website-Canary-Cache", "-")
    print(f"{label}: HTTP {response.status_code}, cache {observed}", flush=True)
    assert response.status_code == status, label
    assert observed == cache, label
    if cache == "BYPASS":
        assert "no-store" in response.headers.get("Cache-Control", ""), label
    return response


def csrf_field(response):
    match = re.search(r'name="csrfmiddlewaretoken" value="([^"]+)"', response.text)
    assert match, "Could not read the app's CSRF form field"
    return match.group(1)


def ready():
    observed = "connection failed"
    for _ in range(50):
        try:
            response = Browser().request("GET", "/health/ready")
            observed = f"HTTP {response.status_code}"
            if response.status_code == 200 and response.headers.get(
                "X-Website-Canary-Cache"
            ):
                return
        except requests.RequestException:
            pass
        time.sleep(0.5)
    raise RuntimeError(
        f"Private Django/CRS/cache chain did not become ready ({observed})"
    )


def public_checks(anonymous):
    warm = expect(anonymous.request("GET", "/"), 200, "MISS", "anonymous home cold")
    assert "s-maxage" in warm.headers["Cache-Control"]
    assert "Set-Cookie" not in warm.headers
    hit = expect(
        anonymous.request("GET", "/?utm_source=rehearsal"),
        200,
        "HIT",
        "tracked home warm",
    )
    assert hit.content == warm.content
    expect(anonymous.request("HEAD", "/"), 200, "HIT", "home HEAD shares GET")
    expect(
        anonymous.request("GET", "/?example=rehearsal"), 200, "BYPASS", "unknown query"
    )
    expect(
        anonymous.request("GET", "/", headers={"X-Canary-WAF-Probe": "block"}),
        403,
        "-",
        "CRS phase-1 probe on warm object",
    )
    for path in ("/about", "/static/core/css/design-system.css"):
        expect(anonymous.request("GET", path), 200, "MISS", f"{path} cold")
        expect(anonymous.request("GET", path), 200, "HIT", f"{path} warm")
    redirect = expect(
        anonymous.request("GET", "/slack.html"), 301, "MISS", "legacy Slack redirect"
    )
    assert redirect.headers["Location"] == "/slack"
    expect(
        anonymous.request("GET", "/slack.html"),
        301,
        "HIT",
        "legacy Slack redirect warm",
    )
    for path in ("/events", "/courses", "/courses/projects", "/slack"):
        expect(
            Browser().request("GET", path),
            200,
            "BYPASS" if path != "/slack" else "MISS",
            path,
        )
    for path in ("/sitemap.xml", "/sitemaps/main.xml"):
        response = expect(anonymous.request("GET", path), 200, "MISS", path)
        assert "xml" in response.headers["Content-Type"]
        # The direct app path does not install the optional sitemap TTL adapter.
        repeat = expect(anonymous.request("GET", path), 200, "MISS", f"{path} repeat")
        assert repeat.content == response.content
    return warm.content


def member_checks(anonymous, public_home):
    expect(
        anonymous.request("GET", SETTINGS), 302, "BYPASS", "anonymous account denied"
    )
    member = Browser()
    login = expect(member.request("GET", LOGIN), 200, "BYPASS", "login form")
    assert member.csrf()
    form = {
        "login": MEMBER,
        "password": os.environ["REHEARSAL_PASSWORD"],
        "next": SETTINGS,
    }
    expect(
        member.request("POST", LOGIN, data=form),
        403,
        "BYPASS",
        "missing login CSRF denied",
    )
    assert "sessionid" not in member.session.cookies
    form["csrfmiddlewaretoken"] = csrf_field(login)
    result = expect(
        member.request("POST", LOGIN, data=form), 302, "BYPASS", "real password login"
    )
    assert result.headers["Location"] == SETTINGS
    session = next(
        cookie for cookie in member.session.cookies if cookie.name == "sessionid"
    )
    assert session.secure and "HttpOnly" in session._rest
    expect(member.request("GET", SETTINGS), 200, "BYPASS", "authenticated settings")
    private = expect(member.request("GET", "/"), 200, "BYPASS", "authenticated home")
    assert private.content != public_home
    after = expect(
        anonymous.request("GET", "/"),
        200,
        "HIT",
        "anonymous home after session request",
    )
    assert after.content == public_home and "Set-Cookie" not in after.headers

    headers = {"X-CSRFToken": member.csrf()}
    data = {"timezone": "Europe/Berlin"}
    expect(
        member.request("POST", TIMEZONE, json=data),
        403,
        "BYPASS",
        "missing JSON CSRF denied",
    )
    expect(
        member.request(
            "POST",
            TIMEZONE,
            json=data,
            headers={**headers, "Origin": "https://foreign.invalid"},
        ),
        403,
        "BYPASS",
        "wrong Origin denied with valid token",
    )
    saved = expect(
        member.request("POST", TIMEZONE, json=data, headers=headers),
        200,
        "BYPASS",
        "authenticated JSON timezone write",
    )
    assert saved.json().get("timezone") == data["timezone"]
    return member


def upload_checks(member):
    from django.contrib.auth import get_user_model
    from django.test import Client
    from test_support.event_pictures import TEST_PICTURE_PNG

    fields = {
        "title": "Synthetic Edge Workshop",
        "slug": EVENT_SLUG,
        "speakers": SPEAKER,
        "type": "webinar",
        "description": "A workshop for the isolated edge rehearsal.",
        "start_datetime": "2027-01-20T14:00:00+00:00",
        "publish": "",
    }
    files = {"picture": ("workshop.png", TEST_PICTURE_PNG, "image/png")}
    expect(
        member.request(
            "POST",
            CREATE_EVENT,
            data=fields,
            files=files,
            headers={"X-CSRFToken": member.csrf()},
        ),
        403,
        "BYPASS",
        "member denied for scoped multipart upload",
    )

    # Production staff authentication delegates to external identity providers.
    # Seed only a Django login session using the real login signal and app
    # staff-session record, then exercise the upload via ordinary HTTP.
    fixture_client = Client()
    fixture_client.force_login(get_user_model().objects.get(email=OPERATOR))
    staff = Browser()
    expect(staff.request("GET", LOGIN), 200, "BYPASS", "operator CSRF cookie")
    staff.session.cookies.set("sessionid", fixture_client.cookies["sessionid"].value)
    expect(
        staff.request("POST", CREATE_EVENT, data=fields, files=files),
        403,
        "BYPASS",
        "staff upload without CSRF denied",
    )
    expect(
        staff.request(
            "POST",
            CREATE_EVENT,
            data=fields,
            files=files,
            headers={"X-CSRFToken": staff.csrf()},
        ),
        201,
        "BYPASS",
        "permitted staff event PNG upload",
    )


def webhook_checks():
    body = (
        b'{"repository":{"full_name":"edge-fixtures/rehearsal-course"},'
        b'"ref":"refs/heads/main","after":"0123456789abcdef0123456789abcdef01234567"}'
    )
    signature = hmac.new(
        os.environ["COURSE_REPOSITORY_WEBHOOK_SECRET"].encode(), body, hashlib.sha256
    ).hexdigest()
    headers = {
        "Content-Type": "application/json",
        "X-GitHub-Delivery": str(uuid.uuid4()),
        "X-GitHub-Event": "push",
        "X-Hub-Signature-256": f"sha256={signature}",
    }
    browser = Browser()
    incorrect = expect(
        browser.request(
            "POST",
            WEBHOOK,
            data=body,
            headers={
                **headers,
                "X-Hub-Signature-256": "sha256=" + "0" * 64,
            },
        ),
        401,
        "BYPASS",
        "invalid webhook signature rejected",
    )
    assert incorrect.json().get("error") == "github_signature_invalid"
    accepted = expect(
        browser.request("POST", WEBHOOK, data=body, headers=headers),
        202,
        "BYPASS",
        "signed webhook accepted",
    ).json()
    replayed = expect(
        browser.request("POST", WEBHOOK, data=body, headers=headers),
        202,
        "BYPASS",
        "signed webhook replay",
    ).json()
    assert accepted["outcome"] == "accepted" and replayed["outcome"] == "replayed"
    assert accepted["delivery_record_id"] == replayed["delivery_record_id"]


def mixed_load(member):
    cases = (
        ("/", "HIT"),
        ("/about", "HIT"),
        ("/static/core/css/design-system.css", "HIT"),
        ("/courses", "BYPASS"),
        (SETTINGS, "BYPASS"),
    )

    def request(case):
        path, expected_cache = case
        begin = time.monotonic()
        browser = Browser()
        if path == SETTINGS:
            browser.session.cookies.update(member.session.cookies)
        try:
            response = browser.request("GET", path)
            observed_cache = response.headers.get("X-Website-Canary-Cache", "-")
            correct = response.status_code == 200 and observed_cache == expected_cache
        except requests.RequestException:
            observed_cache = "-"
            correct = False
        finally:
            browser.session.close()
        return correct, observed_cache, (time.monotonic() - begin) * 1000

    with ThreadPoolExecutor(max_workers=8) as pool:
        started = time.monotonic()
        pending = []
        for offset in range(100):
            time.sleep(max(0, started + offset / 5 - time.monotonic()))
            pending.append(pool.submit(request, cases[offset % len(cases)]))
        results = [future.result() for future in pending]
    latencies = sorted(duration for _, _, duration in results)
    p95 = latencies[math.ceil(0.95 * len(latencies)) - 1]
    errors = sum(not correct for correct, _, _ in results)
    counts = Counter(cache for _, cache, _ in results)
    print(
        f"Mixed smoke 5 rps for 20s: {len(results)} requests, {errors} errors, "
        f"{counts['HIT']} HIT, {counts['BYPASS']} BYPASS, p95 {p95:.1f} ms",
        flush=True,
    )
    assert not errors, "mixed smoke had unexpected HTTP/cache outcomes"


if __name__ == "__main__":
    django.setup()
    ready()
    anonymous = Browser()
    public_home = public_checks(anonymous)
    member = member_checks(anonymous, public_home)
    upload_checks(member)
    webhook_checks()
    from facets import check_facets

    check_facets(Browser(), expect)
    mixed_load(member)
