"""Verify the sealed AISL apex identity on contabo-obs without moving DNS."""
import hashlib
import http.client
import json
import socket
import ssl
import subprocess
import time
import uuid

HOST = "aisl.click"
ORIGIN = "aisl-wake.dtcdev.click"
IMAGE = "sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"


def check(cases, session):
    bundle = subprocess.check_output([
        "systemd-creds", "decrypt", "--name=aisl-apex",
        "/etc/credstore.encrypted/aisl-apex.cred", "-"
    ], stderr=subprocess.DEVNULL)
    route = {"match": [{"host": [HOST]}], "handle": [{
        "handler": "reverse_proxy", "upstreams": [{"dial": ORIGIN + ":443"}],
        "transport": {"protocol": "http", "tls": {"server_name": ORIGIN}},
        "headers": {"request": {"set": {"Host": [ORIGIN]}}},
    }]}
    config = {
        "admin": {"disabled": True, "config": {"persist": False}},
        "apps": {
            "tls": {"certificates": {"load_pem": [json.loads(bundle)]}},
            "http": {"servers": {"proof": {
                "listen": ["127.0.0.1:18443"], "automatic_https": {"disable": True},
                "protocols": ["h1"], "tls_connection_policies": [{"match": {"sni": [HOST]}}],
                "routes": [route],
            }}},
        },
    }
    name = "aisl-tls-" + uuid.uuid4().hex[:12]
    context = ssl.create_default_context()
    context.keylog_filename = None
    process = None
    try:
        process = subprocess.Popen([
            "docker", "run", "--rm", "-i", "--name", name,
            "--label", "agent.session=" + session, "--network=host",
            "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
            "--tmpfs", "/tmp:rw,noexec,nosuid,nodev,size=8m",
            "--memory=96m", "--cpus=0.25", "--log-driver=none",
            IMAGE, "caddy", "run", "--config", "-",
        ], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        # Supply config on stdin without exposing credentials in argv or Docker metadata.
        process.stdin.write(json.dumps(config).encode())
        process.stdin.close()
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", 18443), timeout=1):
                    break
            except OSError:
                time.sleep(.2)
        else:
            raise RuntimeError("isolated Caddy listener failed")
        for i, (method, path, destination) in enumerate(cases):
            with socket.create_connection(("127.0.0.1", 18443), timeout=15) as raw:
                with context.wrap_socket(raw, server_hostname=HOST) as tls:
                    if i == 0:
                        cert = tls.getpeercert()
                        print(HOST, cert["issuer"][-1], cert["notBefore"], cert["notAfter"],
                              hashlib.sha256(tls.getpeercert(True)).hexdigest(), flush=True)
                    tls.sendall(f"{method} {path} HTTP/1.1\r\nHost: {HOST}\r\nConnection: close\r\n\r\n".encode())
                    response = http.client.HTTPResponse(tls, method=method)
                    response.begin()
                    body = response.read()
                    assert response.status == (403 if method == "OPTIONS" else 302 if destination else 404), (i, response.status)
                    assert response.getheader("Location") == destination, i
                    assert response.getheader("Cache-Control") == ("no-store" if destination else None), i
                    if method != "OPTIONS":
                        assert body == (b"" if destination or method == "HEAD" else b"not found\n"), i
        print("verified trust, SNI and redirect cases", len(cases))
    finally:
        subprocess.run(["docker", "stop", "--timeout", "3", name], capture_output=True)
        if process is not None:
            process.wait(timeout=10)
