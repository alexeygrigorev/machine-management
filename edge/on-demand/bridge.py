"""Start late, after Docker, never from sockets.target. Fail closed on network drift."""
import ipaddress
import json
import subprocess
import sys
from pathlib import Path


def run(*cmd):
    return subprocess.check_output(cmd, text=True, timeout=25).strip()


def source(bridge="br-d4066aebb4b0", gateway="10.0.1.1"):
    network, = json.loads(run("docker", "network", "inspect", "coolify"))
    proxy, = json.loads(run("docker", "inspect", "coolify-proxy"))
    addr = proxy["NetworkSettings"]["Networks"]["coolify"]
    ip = ipaddress.IPv4Address(addr["IPAddress"])
    if not (
        proxy["State"]["Running"]
        and network["Driver"] == "bridge"
        and addr["NetworkID"] == network["Id"]
        and bridge == "br-" + network["Id"][:12]
        and addr["Gateway"] == gateway
        and str(ip) != gateway
        and ip in ipaddress.ip_network("10.0.1.0/24")
        and any(
            a["local"] == gateway
            for a in json.loads(run("ip", "-j", "-4", "addr", "show", "dev", bridge))[0]["addr_info"]
        )
    ):
        raise RuntimeError("unexpected bridge")
    return str(ip) + "/32"


def drop(unit, content):
    d = Path("/run/systemd/system") / (unit + ".d")
    d.mkdir(exist_ok=True)
    f = d / "55-coolify-source.conf"
    f.with_suffix(".tmp").write_text(content)
    f.with_suffix(".tmp").replace(f)


def main(name):
    sock, port = {"faq": ("faq-http", 19741), "ops46": ("ops46", 19743)}[name]
    ingress = name + "-ingress.service"
    socket = sock + ".socket"
    bridge = "br-d4066aebb4b0"
    gateway = "10.0.1.1"
    ip = source(bridge=bridge, gateway=gateway)
    rule = (
        f"-s {ip} -d {gateway}/32 -i {bridge} -p tcp --dport {port} "
        f"-m comment --comment {name}-ingress -j ACCEPT"
    )
    if run("systemctl", "show", socket, "-p", "IPAddressAllow", "--value") != ip:
        run("systemctl", "stop", socket, sock + ".service", ingress)
    drop(socket, "[Socket]\nIPAddressAllow=\nIPAddressAllow=" + ip + "\n")
    drop(
        ingress,
        "[Service]\nExecStart=\nExecStop=\n"
        f"ExecStart=/usr/sbin/iptables -w 5 -I INPUT 1 {rule}\n"
        f"ExecStop=/usr/sbin/iptables -w 5 -D INPUT {rule}\n",
    )
    run("systemctl", "daemon-reload")
    if source(bridge=bridge, gateway=gateway) != ip or run(
        "systemctl", "show", socket, "-p", "IPAddressAllow", "--value"
    ) != ip:
        raise RuntimeError("proxy address drift")
    run("systemctl", "start", ingress)
    run("iptables", "-w", "5", "-C", "INPUT", *rule.split())
    run("systemctl", "start", socket)
    run("systemctl", "is-active", socket)
    print(name, "verified", ip, port)


if __name__ == "__main__":
    main(sys.argv[1])
