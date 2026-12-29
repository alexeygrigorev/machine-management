"""Run from the allowed probe host. Refuse reboot credit on the same boot ID."""
import argparse
from pathlib import Path
import subprocess
import sys
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--previous-boot-id", type=uuid.UUID)
args = parser.parse_args()


def remote(command):
    return subprocess.check_output(["ssh", "contabo-b", command], text=True).strip()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


current = uuid.UUID(remote("cat /proc/sys/kernel/random/boot_id"))
print("boot ID", current, flush=True)
if args.previous_boot_id is not None:
    require(current != args.previous_boot_id, "same host boot, no reboot evidence")
else:
    print("live service check only", flush=True)
require(remote("systemctl is-enabled exit-wake-boot.service") == "enabled", "boot service disabled")
units = "exit-wake-boot.service exit-wake@aisl.socket exit-wake@search.socket"
require(remote("systemctl is-active " + units).splitlines() == ["active"] * 3, "missing listeners")
require(remote("systemctl show exit-wake-boot.service -p Result --value") == "success", "start failed")
rules = remote("sudo iptables -S INPUT | grep exit-wake").splitlines()
for name, port in [("aisl", 19191), ("search", 19193)]:
    require(sum(f"exit-wake-{name}-staging" in r and f"--dport {port} " in r
                for r in rules) == 1, "missing or duplicate bridge rule")
    fragment = remote(f"systemctl show exit-wake@{name}.socket -p FragmentPath --value")
    require(fragment == "/etc/systemd/system/exit-wake@.socket", "transient socket template")
print("boot service, persistent units, bridge rules and sockets verified", flush=True)


def idle():
    for _ in range(45):
        if remote("systemctl is-active exit-wake@aisl.service exit-origin@aisl.service || true"
                  ).splitlines() == ["inactive", "inactive"]:
            require(not remote("sudo docker ps -aq --filter name=exit-wake-aisl"), "container remains")
            return
        time.sleep(1)
    raise SystemExit("idle state not observed")


idle()
check = Path(__file__).resolve().parents[1] / "aisl-click" / "check.py"
for host in ["aisl-wake.dtcdev.click", "aisl-click-edge.dtcdev.click"]:
    subprocess.run([sys.executable, "-B", str(check), host], check=True)
idle()
require(str(current) == remote("cat /proc/sys/kernel/random/boot_id"), "boot changed mid-test")
print("idle before and after probes verified")
