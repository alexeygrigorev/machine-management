#!/usr/bin/env python3
"""Replay synthetic requests against the exact CRS image in the canary Compose file."""

import argparse
import base64
from dataclasses import dataclass, field
import json
from pathlib import Path
import re
import signal
import subprocess
import time
from urllib.parse import urlencode
from uuid import uuid4

HERE = Path(__file__).resolve().parent
CANARY = HERE.parent
RULES = "/etc/modsecurity.d/owasp-crs/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf"
ORIGIN = "http://127.0.0.1:8081"
FIXTURE_HOST = "website-waf-replay.example.test"
DRAFT = "/api/homework-drafts/123/questions/example-code"
FACETS = "/api/v1/admin/project-enrichment/facets"
HTML_EXAMPLE = '<iframe title="Lesson illustration" src="about:blank"></iframe>'
SQL_EXAMPLE = "SELECT course, count(*) FROM enrollment GROUP BY course ORDER BY course;"
HTML_RULES = (941100, 941160)
DRAFT_FIELDS = {"revision": 0, "draft_token": "6f000000-0000-4000-8000-000000000001"}
SESSION = {"Cookie": "sessionid=synthetic-session; csrftoken=synthetic-csrf"}
TOKEN = {"Authorization": "Bearer synthetic-fixture-token"}
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQyboEAAIuAWla8snkAAAAAElFTkSuQmCC"
)
RULE_ID = re.compile(rb'\[id "(\d+)"\]')


@dataclass(frozen=True)
class Request:
    name: str
    path: str
    method: str = "GET"
    body: bytes | None = None
    headers: dict[str, str] = field(default_factory=dict)
    expected: int = 204
    baseline_rules: tuple[int, ...] = ()
    required_rules: tuple[int, ...] = ()


def form(name, path, values, *, headers=SESSION, method="POST",
         expected=204, baseline_rules=(), required_rules=()):
    return Request(
        name, path, method, urlencode(values).encode(),
        {**headers, "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"},
        expected, baseline_rules, required_rules,
    )


def json_request(name, path, values, *, headers=TOKEN, method="PUT",
                 expected=204, baseline_rules=(), required_rules=()):
    return Request(
        name, path, method, json.dumps(values).encode(),
        {**headers, "Content-Type": "application/json"},
        expected, baseline_rules, required_rules,
    )


def multipart(name, path, fields, *, picture=None, expected=204, required_rules=()):
    boundary = "canary-fixture-boundary"
    parts = [
        f'--{boundary}\r\nContent-Disposition: form-data; name="{key}"\r\n\r\n{value}\r\n'.encode()
        for key, value in fields.items()
    ]
    if picture is not None:
        parts.extend((
            (
                f'--{boundary}\r\nContent-Disposition: form-data; name="picture"; filename="lesson.png"'
                '\r\nContent-Type: image/png\r\n\r\n'
            ).encode(),
            picture,
            b"\r\n",
        ))
    parts.append(f"--{boundary}--\r\n".encode())
    return Request(
        name, path, "POST", b"".join(parts),
        {**SESSION, "Content-Type": f"multipart/form-data; boundary={boundary}"},
        expected=expected, required_rules=required_rules,
    )


def facet_record(repo="sample/course-project", **fields):
    return {
        "repo": repo, "schema": "project-facets-v1", "course": "de",
        "readme_state": "full", **fields,
    }


def facet_import(records, words):
    return {
        "dry_run": True,
        "items": [
            facet_record(f"sample/project-{index}", brief="Synthetic course resource. " * words)
            for index in range(records)
        ],
    }


def fixtures():
    draft_html = {**DRAFT_FIELDS, "answer": HTML_EXAMPLE}
    form_query = urlencode({"answer": HTML_EXAMPLE})
    json_query = urlencode({"json.brief": HTML_EXAMPLE, "json.evidence.domain": HTML_EXAMPLE})
    legitimate = [
        Request("anonymous home", "/"),
        Request("signed-in home", "/", headers=SESSION),
        Request("GitHub callback", "/accounts/github/login/callback/?code=fixture&state=fixture"),
        form("account login", "/accounts/login/", {
            "login": "learner@example.test", "password": "Synthetic-Password-123!",
            "csrfmiddlewaretoken": "synthetic-csrf", "next": "/",
        }),
        form("event registration form", "/events/series/data-evening/register", {
            "csrfmiddlewaretoken": "synthetic-csrf",
        }),
        form("plain homework draft", DRAFT, {**DRAFT_FIELDS, "answer": "The dataset has twelve rows."}),
        form("SQL homework draft", DRAFT, {**DRAFT_FIELDS, "answer": SQL_EXAMPLE},
             baseline_rules=(942100,)),
        form("HTML homework draft", DRAFT, draft_html, baseline_rules=HTML_RULES),
        multipart("studio event image upload", "/studio/events/create", {
            "title": "Synthetic course evening", "starts_at": "2027-01-20T18:00",
            "csrfmiddlewaretoken": "synthetic-csrf",
        }, picture=PNG),
        json_request(
            "timezone JSON", "/accounts/settings/timezone/", {"timezone": "Europe/Berlin"},
            method="POST", headers={**SESSION, "X-CSRFToken": "synthetic-csrf"},
        ),
        json_request("plain project facet JSON", FACETS, facet_record(
            evidence={"domain": "An evening course resource."},
        )),
        json_request("HTML project evidence JSON", FACETS, facet_record(
            evidence={"domain": HTML_EXAMPLE},
        ), baseline_rules=HTML_RULES),
        json_request("HTML project brief JSON", FACETS, facet_record(
            brief=HTML_EXAMPLE,
        ), baseline_rules=HTML_RULES),
        json_request("project facet import over 8 KiB", FACETS + "/import",
                     facet_import(24, 18), method="POST"),
    ]
    controls = [
        Request("explicit canary marker", "/", headers={"X-Canary-WAF-Probe": "block"},
                expected=403, required_rules=(1000101,)),
        Request("missing User-Agent", "/", headers={"User-Agent": ""},
                expected=403, required_rules=(1000102,)),
        Request("unsupported method", "/", "PROPFIND", expected=403, required_rules=(911100,)),
        Request(
            "unsupported body media type", DRAFT, "POST", b"synthetic lesson",
            {"Content-Type": "application/x-website-canary-fixture"}, expected=403,
            required_rules=(920420,),
        ),
        json_request("facet import above 128 KiB", FACETS + "/import",
                     facet_import(10, 560), method="POST", expected=400, required_rules=(200002,)),
        form("HTML in other homework field", DRAFT, {**DRAFT_FIELDS, "description": HTML_EXAMPLE},
             expected=403, required_rules=HTML_RULES),
        form("HTML on other homework path", DRAFT + "/preview", draft_html,
             expected=403, required_rules=HTML_RULES),
        form("HTML with other homework method", DRAFT, draft_html, method="PUT",
             expected=403, required_rules=HTML_RULES),
        form("HTML in homework query", f"{DRAFT}?{form_query}",
             {**DRAFT_FIELDS, "answer": "Plain answer."}, expected=403, required_rules=HTML_RULES),
        multipart("HTML in multipart homework field", DRAFT, draft_html,
                  expected=403, required_rules=HTML_RULES),
        json_request("HTML in other JSON field", FACETS, facet_record(
            evidence={"deployment": HTML_EXAMPLE},
        ), expected=403, required_rules=HTML_RULES),
        json_request("HTML on other JSON path", FACETS + "/preview", facet_record(brief=HTML_EXAMPLE),
                     expected=403, required_rules=HTML_RULES),
        json_request("HTML with other JSON method", FACETS, facet_record(brief=HTML_EXAMPLE),
                     method="POST", expected=403, required_rules=HTML_RULES),
        json_request("HTML in project facets query", f"{FACETS}?{json_query}", facet_record(),
                     expected=403, required_rules=HTML_RULES),
        form("HTML with JSON field name in form", FACETS, {"json.brief": HTML_EXAMPLE}, method="PUT",
             expected=403, required_rules=HTML_RULES),
        json_request("SQL rule still on JSON brief", FACETS, facet_record(brief=SQL_EXAMPLE),
                     expected=403, required_rules=(942100,)),
    ]
    return legitimate, controls


def docker(*args, **kwargs):
    return subprocess.run(
        ("docker", *args), stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30, **kwargs,
    )


def request(container, fixture):
    flags = ["--silent", "--show-error", "--max-time", "5", "--output", "/dev/null",
             "--write-out", "%{http_code}", "--request", fixture.method]
    for name, value in {"Host": FIXTURE_HOST, **fixture.headers}.items():
        flags.extend(("--header", f"{name}: {value}"))
    if fixture.body is not None:
        flags.extend(("--header", "Expect:", "--data-binary", "@-"))
    response = docker(
        "exec", "-i", container, "curl", *flags, f"http://127.0.0.1:8080{fixture.path}",
        input=fixture.body or b"",
    )
    return int(response.stdout) if response.returncode == 0 else None


def logs(container):
    result = docker("logs", container)
    if result.returncode:
        raise RuntimeError("Could not read the isolated container logs")
    return result.stdout, result.stderr


def replay(service, config, label, fixtures_to_run):
    container = f"website-waf-replay-{uuid4().hex}"
    environment = {
        **service["environment"],
        "BACKEND": ORIGIN,
        "ERRORLOG": "/dev/stderr",
        "MODSEC_AUDIT_ENGINE": "On",
        "MODSEC_AUDIT_LOG_PARTS": "AHZ",
        "RESOLVERS": "127.0.0.1",
    }
    options = [
        "--rm", "--detach", "--pull", "never", "--network", "none", "--no-healthcheck",
        "--log-driver", "local", "--label", f"agent.session={label}", "--name", container,
        "--mount", f"type=bind,src={config},dst={RULES},readonly",
        "--mount", f"type=bind,src={HERE / 'origin.conf'},dst=/etc/nginx/conf.d/replay-origin.conf,readonly",
    ]
    for name, value in environment.items():
        options.extend(("--env", f"{name}={value}"))
    try:
        started = docker("run", *options, service["image"])
        if started.returncode:
            raise RuntimeError("Could not launch the pinned image. Check Docker access and the local image.")
        for _ in range(40):
            if request(container, Request("ready", "/")) == 204:
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("Pinned CRS container did not reach the fixture backend")
        previous_audit, previous_error = logs(container)
        for fixture in fixtures_to_run:
            status = request(container, fixture)
            if status is None:
                raise RuntimeError(f"No HTTP response for {fixture.name}")
            audit, error = logs(container)
            ids = {int(item) for item in RULE_ID.findall(error[len(previous_error):])}
            for line in audit[len(previous_audit):].splitlines():
                if not line.startswith(b"{"):
                    continue
                for message in json.loads(line)["transaction"].get("messages", []):
                    details = message["details"]
                    ids.add(int(details["ruleId"]))
            previous_audit, previous_error = audit, error
            yield status, sorted(ids)
    finally:
        docker("rm", "--force", container)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", required=True, help="Unique Hub or registered native session ID")
    parser.add_argument("--mode", choices=("baseline", "tuned", "both"), default="both")
    args = parser.parse_args()
    rendered = docker("compose", "-f", str(CANARY / "compose.yml"), "config", "--format", "json")
    if rendered.returncode:
        raise RuntimeError("Could not parse the canary Docker Compose config")
    service = json.loads(rendered.stdout)["services"]["waf"]
    legitimate, controls = fixtures()
    configurations = {
        "baseline": HERE / "baseline.conf",
        "tuned": CANARY / "waf.conf",
    }
    failed = []
    for mode, config in configurations.items():
        if args.mode not in (mode, "both"):
            continue
        requests = legitimate + controls
        outcomes = list(replay(service, config, args.session, requests))
        false_positives = 0
        print(f"\n{mode}")
        for fixture, (status, ids) in zip(requests, outcomes, strict=True):
            rules = ",".join(map(str, ids)) or "-"
            print(f"{status}  {fixture.name:<37} {rules}")
            baseline_rejection = mode == "baseline" and fixture.baseline_rules
            expected = 403 if baseline_rejection else fixture.expected
            required_rules = fixture.baseline_rules if baseline_rejection else fixture.required_rules
            if fixture in legitimate and status != fixture.expected:
                false_positives += 1
            if status != expected:
                failed.append(f"{mode}: {fixture.name} expected {expected}, got {status}")
            missing = set(required_rules).difference(ids)
            if missing:
                failed.append(f"{mode}: {fixture.name} missing CRS rule IDs {sorted(missing)}")
        print(f"Legitimate requests rejected: {false_positives}/{len(legitimate)}")
    if failed:
        raise SystemExit("\n".join(failed))


def terminate(_signal, _frame):
    raise SystemExit(143)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    main()
