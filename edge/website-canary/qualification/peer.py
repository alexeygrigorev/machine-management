"""Read-only checks on contabo-c. Never print labels, environment or headers."""

import http.client
import json
import subprocess


def network(service):
    name = f"website-edge-canary-{service}-1"
    result = subprocess.check_output([
        "docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", name,
    ])
    ports = subprocess.check_output([
        "docker", "inspect", "-f", "{{json .HostConfig.PortBindings}}", name,
    ])
    assert not json.loads(ports)
    return json.loads(result)


for service in ("waf", "import-waf", "origin", "cache"):
    networks = network(service)
    assert networks and all(n in {"website-edge-canary_inspection", "website-edge-canary_backend"}
                            for n in networks)
address = network("ingress")["coolify"]["IPAddress"]
for host, expected in [("website-edge-canary.dtcdev.click", 403), ("unknown.invalid", 421)]:
    conn = http.client.HTTPConnection(address, 8080, timeout=4)
    try:
        conn.request("GET", "/", headers={"Host": host, "X-Forwarded-For": "192.0.2.1"})
        response = conn.getresponse()
        assert response.status == expected, response.status
    finally:
        conn.close()
print("PASS private services, no published ports, direct peer 403, unknown host 421")
