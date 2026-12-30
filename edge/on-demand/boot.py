"""Reconcile only these listeners after Docker restores its network."""
import ipaddress
import json
from pathlib import Path
import re
import subprocess
import sys

CONFIG = Path("/etc/exit-wake")
STATE = Path("/run/exit-wake-state")
UNIT = Path("/run/systemd/system")
PORTS = {"aisl": 19191, "search": 19193}


def run(*args, check=True):
    return subprocess.run(args, check=check, capture_output=True, text=True, timeout=30)


def firewall(action, rule, check=True):
    return run("iptables", "-w", "5", action, "INPUT", *rule, check=check)


def remove_rule(path):
    if path.exists():
        rule = json.loads(path.read_text())
        if firewall("-C", rule, check=False).returncode == 0:
            firewall("-D", rule)
        path.unlink()


def configure():
    network, = json.loads(run("docker", "network", "inspect", "coolify").stdout)
    proxy, = json.loads(run("docker", "inspect", "coolify-proxy").stdout)
    port = proxy["NetworkSettings"]["Networks"]["coolify"]
    if not proxy["State"]["Running"] or port["NetworkID"] != network["Id"]:
        raise RuntimeError("waiting for Coolify proxy")
    gateway = ipaddress.IPv4Address(port["Gateway"])
    source = ipaddress.IPv4Address(port["IPAddress"])
    bridge = network["Options"].get("com.docker.network.bridge.name") or "br-" + network["Id"][:12]
    if not (network["Driver"] == "bridge" and re.fullmatch(r"br-[a-f0-9]{12}", bridge)
            and gateway.is_private and source.is_private and source != gateway):
        raise RuntimeError("unexpected network")
    interfaces = json.loads(run("ip", "-j", "-4", "addr", "show", "dev", bridge).stdout)
    if not any(a["local"] == str(gateway) for a in interfaces[0]["addr_info"]):
        raise RuntimeError("bridge not ready")
    # The file provider addresses are static. Fail closed if its bridge changes.
    if gateway != ipaddress.IPv4Address("10.0.1.1"):
        raise RuntimeError("update the Traefik service address before enabling listeners")
    STATE.mkdir(mode=0o700, exist_ok=True)
    for name, listener in PORTS.items():
        settings = dict(x.split("=", 1) for x in (CONFIG / (name + ".env")).read_text().splitlines() if x)
        # AISL is a native systemd service; the optional search image is independent.
        if name == "search":
            if run("docker", "image", "inspect", "--format", "{{.Id}}", settings["IMAGE"], check=False).returncode:
                print("optional search image absent, skipping search")
                continue
        elif name != "aisl":
            run("docker", "image", "inspect", "--format", "{{.Id}}", settings["IMAGE"])
        if "INDEX_DIR" in settings and not (Path(settings["INDEX_DIR"]) / "search-index.zsx").is_file():
            raise RuntimeError("missing index")
        folder = UNIT / f"exit-wake@{name}.socket.d"
        folder.mkdir(exist_ok=True)
        desired = (f"[Socket]\nListenStream={gateway}:{listener}\nBindToDevice={bridge}\n"
                   f"IPAddressDeny=any\nIPAddressAllow={source}/32\n")
        target = folder / "20-bridge.conf"
        if target.exists() and target.read_text() != desired:
            run("systemctl", "stop", f"exit-wake@{name}.socket")
        target.write_text(desired)
        rule = ["-i", bridge, "-s", str(source) + "/32", "-d", str(gateway) + "/32",
                "-p", "tcp", "--dport", str(listener), "-m", "comment", "--comment",
                f"exit-wake-{name}-staging", "-j", "ACCEPT"]
        record = STATE / (name + ".json")
        if record.exists() and json.loads(record.read_text()) != rule:
            remove_rule(record)
        record.write_text(json.dumps(rule))
        if firewall("-C", rule, check=False).returncode:
            firewall("-I", rule)
    run("systemctl", "daemon-reload")
    for name in PORTS:
        if not (UNIT / f"exit-wake@{name}.socket.d/20-bridge.conf").exists():
            continue
        run("systemctl", "start", f"exit-wake@{name}.socket")
        run("systemctl", "is-active", f"exit-wake@{name}.socket")
    print("verified available listeners", bridge, gateway, source)


def stop():
    if run("systemctl", "is-system-running", check=False).stdout.strip() == "stopping":
        return
    for name in PORTS:
        run("systemctl", "stop", f"exit-wake@{name}.socket", f"exit-wake@{name}.service",
            f"exit-origin@{name}.service")
        remove_rule(STATE / (name + ".json"))
        (UNIT / f"exit-wake@{name}.socket.d/20-bridge.conf").unlink(missing_ok=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["start"]:
        configure()
    elif sys.argv[1:] == ["stop"]:
        stop()
    else:
        raise SystemExit("expected start or stop")
