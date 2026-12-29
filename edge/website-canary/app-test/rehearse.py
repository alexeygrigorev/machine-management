#!/usr/bin/env python3
"""Run the real website behind the canary edge in a disposable loopback namespace."""

import argparse
import hashlib
import json
import os
import re
import secrets
import signal
import subprocess
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CANARY = HERE.parent
UPSTREAM = "https://github.com/DataTalksClub/website.git"
DOCKER = ["docker", "--host", "unix:///var/run/docker.sock"]
POSTGRES = (
    "postgres@sha256:aa6cb33cf4c19c765cefcf48d96176258800870a9a1e930ad126200f9d825139"
)
CACHE = "nginxinc/nginx-unprivileged@sha256:7377697a821c131a924a7105fafbe7414db4e9fcc77a6f08f776f33f141ec3f8"


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)


def output(*args):
    return run(*args, capture_output=True, text=True).stdout.strip()


def succeeds(*args):
    return (
        subprocess.run(
            list(map(str, args)),
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode
        == 0
    )


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def isolated_cache(path, config):
    config = config.replace(
        "include /etc/nginx/cache-version/namespace.conf;", "default v1;"
    )
    upstream = "http://origin:8080;"
    if config.count(upstream) != 1:
        raise RuntimeError("Review private upstream substitution against cache.conf")
    config = config.replace(upstream, "http://127.0.0.1:8000;")
    config, listeners = re.subn(r"(listen\s+)8080\b", r"\g<1>127.0.0.1:8081", config)
    if listeners != 2:
        raise RuntimeError("Review private listener substitutions against cache.conf")
    config, stripped = re.subn(
        r'^\s*proxy_set_header (?:Cookie|Authorization|X-CSRFToken|X-Preview-Token|X-Management-Token) "";\n',
        "",
        config,
        flags=re.MULTILINE,
    )
    if stripped != 5:
        raise RuntimeError(
            "Review private viewer-context substitutions against cache.conf"
        )
    path.write_text("pid /tmp/website-canary.pid;\n" + config)


def isolated_ingress(path, import_port):
    source = (CANARY / "ingress.conf").read_bytes()
    config = source.decode()
    substitutions = {
        "listen 8080": "listen 127.0.0.1:8083",
        "set_real_ip_from coolify-proxy;": "set_real_ip_from 127.0.0.1;",
        "server_name website-edge-canary.dtcdev.click": "server_name datatalks.club website-edge-canary.dtcdev.click",
        "default waf;": "default 127.0.0.1:8080;",
        "1 import-waf;": f"1 127.0.0.1:{import_port};",
        "http://$inspection:8080$request_uri": "http://$inspection$request_uri",
    }
    for old, new in substitutions.items():
        if old not in config:
            raise RuntimeError(
                "Review private bridge substitutions against ingress.conf"
            )
        config = config.replace(old, new)
    path.write_text("pid /tmp/website-canary-ingress.pid;\n" + config)
    print(f"ingress.conf SHA-256 {hashlib.sha256(source).hexdigest()}", flush=True)


def checked_source(destination, reference):
    sha, branch = output(
        "git", "ls-remote", "--exit-code", UPSTREAM, "refs/heads/main"
    ).split()
    if branch != "refs/heads/main" or not re.fullmatch(r"[a-f0-9]{40}", sha):
        raise RuntimeError("Could not identify upstream main")
    if not succeeds("git", "-C", reference, "cat-file", "-e", f"{sha}^{{commit}}"):
        run("git", "init", "-q", "--bare", destination.parent / "upstream")
        reference = destination.parent / "upstream"
        run("git", "-C", reference, "fetch", "--depth=1", UPSTREAM, sha)
    destination.mkdir()
    archive = destination.parent / "source.tar"
    run("git", "-C", reference, "archive", "-o", archive, sha)
    run("tar", "-xf", archive, "-C", destination)
    archive.unlink()
    print(f"Website GitHub main {sha}", flush=True)
    return sha


def until(action, description):
    for _ in range(90):
        if action():
            return
        time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {description}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--session", required=True, help="Unique Hub or Hub-registered session ID"
    )
    parser.add_argument(
        "--source-cache",
        type=Path,
        default=CANARY.parents[2] / "cf-invalidation/website",
        help="Optional local Git object cache, accessed read-only",
    )
    parser.add_argument(
        "--fetch-dependencies",
        action="store_true",
        help="Populate the local uv cache before starting the isolated app",
    )
    parser.add_argument(
        "--normalize", action="store_true", help="Enable the private gzip adapter"
    )
    args = parser.parse_args()
    adapter = CANARY / "import-adapter"
    if args.normalize and not (adapter / "normalize.py").is_file():
        parser.error("--normalize requires the sibling private import adapter")

    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,80}", args.session):
        parser.error("Provide a valid Hub session ID")
    if os.getuid() == 0:
        parser.error("Run as a regular user with local Docker access and sudo nsenter")
    run("sudo", "-n", "true")
    compose = json.loads(
        output(
            *DOCKER,
            "compose",
            "-f",
            CANARY / "compose.yml",
            "config",
            "--format",
            "json",
        )
    )["services"]
    waf_specs = (compose["waf"], compose["import-waf"])
    waf = waf_specs[0]["image"]
    for image in {POSTGRES, CACHE, *(service["image"] for service in waf_specs)}:
        run(
            *DOCKER,
            "image",
            "inspect",
            "--format",
            "{{.Id}}",
            image,
            stdout=subprocess.DEVNULL,
        )
    with tempfile.TemporaryDirectory(prefix="dtc-app-test-", dir="/dev/shm") as temp:
        scratch = Path(temp)
        source = scratch / "website"
        sha = checked_source(source, args.source_cache.resolve())
        run(
            "uv",
            "sync",
            *(() if args.fetch_dependencies else ("--offline",)),
            "--frozen",
            "--no-dev",
            "--no-install-project",
            "--link-mode=copy",
            cwd=source,
        )
        python = source / ".venv/bin/python"
        target = python.resolve()
        python.unlink()
        python.symlink_to(target)
        cache_source = (CANARY / "cache.conf").read_bytes()
        cache_conf = scratch / "cache.conf"
        isolated_cache(cache_conf, cache_source.decode())
        ingress_conf = scratch / "ingress.conf"
        isolated_ingress(ingress_conf, 8084 if args.normalize else 8082)
        waf_conf = scratch / "waf.conf"
        waf_conf.write_bytes((CANARY / "waf.conf").read_bytes())
        inspection_conf = scratch / "inspection.conf"
        if args.normalize:
            inspection_conf.write_bytes(
                waf_conf.read_bytes()
                + b'\nSecRule ARGS "@contains DTC_PRIVATE_DENY_IN_BODY" "id:1000106,phase:2,deny,status:403,nolog,t:none"\n'
            )
        print(
            f"cache.conf SHA-256 {hashlib.sha256(cache_source).hexdigest()}", flush=True
        )
        print(f"waf.conf SHA-256 {sha256(waf_conf)}", flush=True)
        print(f"CRS image {waf}", flush=True)
        print(f"Cache image {CACHE}", flush=True)
        print(f"PostgreSQL image {POSTGRES}", flush=True)

        suffix = secrets.token_hex(6)
        names = []
        processes = []

        def container(role, image, *options):
            name = f"dtc-app-test-{suffix}-{role}"
            names.append(name)
            run(
                *DOCKER,
                "run",
                "--rm",
                "-d",
                "--pull=never",
                "--name",
                name,
                "--label",
                f"agent.session={args.session}",
                "--label",
                "traefik.enable=false",
                "--log-driver",
                "none",
                "--no-healthcheck",
                "--security-opt",
                "no-new-privileges",
                "--pids-limit",
                "120",
                *options,
                image,
                stdout=subprocess.DEVNULL,
            )
            return name

        def stop(_signal, _frame):
            raise KeyboardInterrupt

        signal.signal(signal.SIGTERM, stop)
        try:
            db = container(
                "db",
                POSTGRES,
                "--network",
                "none",
                "--memory",
                "512m",
                "--tmpfs",
                "/var/lib/postgresql/data:size=384m",
                "-e",
                "POSTGRES_HOST_AUTH_METHOD=trust",
                "-e",
                "POSTGRES_USER=rehearsal",
                "-e",
                "POSTGRES_DB=rehearsal",
            )
            pid = output(*DOCKER, "inspect", "--format", "{{.State.Pid}}", db)
            timeout_prefix = [
                "sudo",
                "-n",
                "nsenter",
                f"--net=/proc/{pid}/ns/net",
                f"--setuid={os.getuid()}",
                f"--setgid={os.getgid()}",
                "--",
            ]
            interpreter = python.resolve().parent.parent
            private = [
                *timeout_prefix,
                "bwrap",
                "--die-with-parent",
                "--unshare-pid",
                "--unshare-ipc",
                "--ro-bind",
                "/usr",
                "/usr",
                "--symlink",
                "usr/bin",
                "/bin",
                "--symlink",
                "usr/lib",
                "/lib",
                "--symlink",
                "usr/lib64",
                "/lib64",
                "--dev",
                "/dev",
                "--proc",
                "/proc",
                "--tmpfs",
                "/tmp",
                "--ro-bind",
                interpreter,
                interpreter,
                "--ro-bind",
                HERE,
                HERE,
                *(("--ro-bind", adapter, adapter) if args.normalize else ()),
                "--bind",
                scratch,
                scratch,
                "--chdir",
                source,
                "--",
                "env",
                "-i",
                f"HOME={scratch}",
                f"TMPDIR={scratch}",
                "PATH=/usr/bin:/bin",
                "PYTHONDONTWRITEBYTECODE=1",
                f"PYTHONPATH={HERE}:{source}"
                + (f":{adapter}" if args.normalize else ""),
                f"REHEARSAL_NORMALIZE={int(args.normalize)}",
                "DJANGO_SETTINGS_MODULE=rehearsal_settings",
                f"REHEARSAL_ROOT={scratch}",
                "DTC_ENVIRONMENT=production",
                "AWS_EC2_METADATA_DISABLED=true",
                f"SOURCE_SHA={sha}",
                f"VERSION=20261229-000000-{sha[:7]}",
                f"IMAGE_DIGEST=sha256:{'0' * 64}",
                "DJANGO_ALLOWED_HOSTS=datatalks.club",
                "DJANGO_CSRF_TRUSTED_ORIGINS=https://datatalks.club",
                "DTC_APEX_CUTOVER=true",
                "INDEXNOW_PING_ON_BOOT=false",
                "DATABASE_URL=postgresql://rehearsal@127.0.0.1:5432/rehearsal?sslmode=disable",
                "SOCIAL_PROVIDER_KEEPWARM=false",
                "RELAY_TRANSACTIONAL_DRY_RUN=true",
                python,
                "-c",
                (
                    "import json, os, sys; os.environ.update(json.load(sys.stdin)); "
                    "os.execv(sys.executable, [sys.executable, *sys.argv[1:]])"
                ),
            ]
            credentials = json.dumps(
                {
                    "DJANGO_SECRET_KEY": secrets.token_urlsafe(48),
                    "REHEARSAL_PASSWORD": secrets.token_hex(20),
                    "COURSE_REPOSITORY_WEBHOOK_SECRET": secrets.token_urlsafe(32),
                }
            )

            # Verify the application namespace has only loopback and no default route.
            links = output(*timeout_prefix, "ip", "-o", "link", "show").splitlines()
            if (
                len(links) != 1
                or ": lo:" not in links[0]
                or output(*timeout_prefix, "ip", "route")
            ):
                raise RuntimeError(
                    "Rehearsal namespace unexpectedly has a network path"
                )
            until(
                lambda: succeeds(
                    *DOCKER,
                    "exec",
                    db,
                    "pg_isready",
                    "-h",
                    "127.0.0.1",
                    "-U",
                    "rehearsal",
                ),
                "private PostgreSQL",
            )
            print("Isolated namespace verified (loopback only, no route)", flush=True)
            namespace = ("--network", f"container:{db}")
            container(
                "cache",
                CACHE,
                *namespace,
                "--memory",
                "192m",
                "--mount",
                f"type=bind,src={cache_conf},dst=/etc/nginx/nginx.conf,readonly",
                "--tmpfs",
                "/var/cache/nginx:size=80m,mode=1777",
            )
            for role, port, spec in zip(
                ("waf", "import-waf"), (8080, 8082), waf_specs, strict=True
            ):
                inspect_only = args.normalize and role == "import-waf"
                rules = inspection_conf if inspect_only else waf_conf
                environment = {
                    **spec["environment"],
                    "BACKEND": "http://127.0.0.1:8085"
                    if inspect_only
                    else "http://127.0.0.1:8081",
                    "PORT": str(port),
                    "SSL_PORT": str(8443 + port - 8080),
                    "RESOLVERS": "127.0.0.1",
                }
                options = [
                    opt
                    for key, value in environment.items()
                    for opt in ("-e", f"{key}={value}")
                ]
                container(
                    role,
                    spec["image"],
                    *namespace,
                    "--memory",
                    str(spec["mem_limit"]),
                    "--mount",
                    f"type=bind,src={rules},dst=/etc/modsecurity.d/owasp-crs/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf,readonly",
                    *options,
                )
            container(
                "ingress",
                CACHE,
                *namespace,
                "--memory",
                "192m",
                "--mount",
                f"type=bind,src={ingress_conf},dst=/etc/nginx/nginx.conf,readonly",
            )

            def proxy_listening():
                sockets = output(*timeout_prefix, "ss", "-Htln")
                return all(f":{port} " in sockets for port in (8080, 8081, 8082, 8083))

            until(proxy_listening, "private ingress, CRS and cache listeners")
            print(
                "Applying upstream migrations and collecting static assets", flush=True
            )
            run(
                *private,
                "manage.py",
                "migrate",
                "--skip-checks",
                "--noinput",
                "--verbosity",
                "0",
                cwd=source,
                input=credentials,
                text=True,
            )
            run(
                *private,
                "manage.py",
                "collectstatic",
                "--skip-checks",
                "--noinput",
                "--verbosity",
                "0",
                cwd=source,
                input=credentials,
                text=True,
            )
            print("Creating synthetic application fixtures", flush=True)
            run(
                *private,
                HERE / "fixtures.py",
                "seed",
                cwd=source,
                input=credentials,
                text=True,
            )

            def gunicorn(module, port, stdin):
                process = subprocess.Popen(
                    [
                        *map(str, private),
                        "-m",
                        "gunicorn",
                        module,
                        "--bind",
                        f"127.0.0.1:{port}",
                        "--workers",
                        "1",
                        "--threads",
                        "2",
                        "--timeout",
                        "15",
                        "--config",
                        "python:rehearsal_gunicorn",
                    ],
                    cwd=source,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                    text=True,
                )
                processes.append(process)
                process.stdin.write(stdin)
                process.stdin.close()

            gunicorn(
                "witness:origin" if args.normalize else "website.wsgi:application",
                8000,
                credentials,
            )
            if args.normalize:
                gunicorn("witness:receipt", 8085, "{}")
                gunicorn("normalize:application", 8084, "{}")
                until(
                    lambda: all(
                        f":{port} " in output(*timeout_prefix, "ss", "-Htln")
                        for port in (8084, 8085)
                    ),
                    "private gzip adapter",
                )
            run(*private, HERE / "verify.py", cwd=source, input=credentials, text=True)
            run(
                *private,
                HERE / "fixtures.py",
                "verify",
                cwd=source,
                input=credentials,
                text=True,
            )
        finally:
            for process in reversed(processes):
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=12)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
            for name in reversed(names):
                succeeds(*DOCKER, "container", "kill", name)
            for name in reversed(names):
                until(
                    lambda name=name: (
                        not output(*DOCKER, "ps", "-aq", "--filter", f"name=^/{name}$")
                    ),
                    f"cleanup of {name}",
                )


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        # The command line can hold process-local fixture credentials.
        raise SystemExit(
            f"Rehearsal subprocess failed (exit {error.returncode})."
        ) from None
