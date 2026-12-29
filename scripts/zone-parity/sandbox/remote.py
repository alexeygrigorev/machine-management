"""Optional transport for staging on two explicitly authorized SSH targets."""
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
import json
from pathlib import Path
import re
import shlex
import socket
import struct
import subprocess
import sys
import zipfile

import dns

from rehearse import CheckError, Record, parse, rehearse

SWAP_CHECK = """
from pathlib import Path
if len(Path("/proc/swaps").read_text().splitlines()) != 1:
    group = Path("/proc/self/cgroup").read_text().strip().split("0::")[-1]
    limit = Path("/sys/fs/cgroup") / group.lstrip("/") / "memory.swap.max"
    if limit.read_text().strip() != "0":
        raise SystemExit(1)
"""

BOOTSTRAP = SWAP_CHECK + """
import os, resource, signal, struct, sys, tempfile
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

def interrupted(signum, frame):
    raise SystemExit(1)

for signum in (signal.SIGHUP, signal.SIGTERM, signal.SIGALRM):
    signal.signal(signum, interrupted)
signal.alarm(90)
try:
    with tempfile.TemporaryDirectory(prefix="sandbox-dns-", dir="/dev/shm") as directory:
        size = struct.unpack("!I", sys.stdin.buffer.read(4))[0]
        if not 0 < size < 8000000:
            raise ValueError()
        path = os.path.join(directory, "replay.zip")
        package = sys.stdin.buffer.read(size)
        if len(package) != size:
            raise ValueError()
        with open(path, "xb") as file:
            file.write(package)
        sys.path.insert(0, path)
        import remote
        remote.worker()
except Exception:
    print("Remote DNS rehearsal failed; details omitted", file=sys.stderr)
    raise SystemExit(1) from None
"""


def archive():
    folder = Path(__file__).resolve().parent
    dns_folder = Path(dns.__file__).resolve().parent
    output = BytesIO()
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for path in (folder / "rehearse.py", folder / "remote.py", folder.parent / "zone_parity.py"):
            bundle.write(path, path.name)
        for path in sorted(dns_folder.rglob("*.py")):
            bundle.write(path, path.relative_to(dns_folder.parent).as_posix())
    return output.getvalue()


def encode(copies, negatives):
    return json.dumps({
        "records": {
            apex: [
                [r.owner, r.kind, r.ttl, [data.to_text() for data in r.data]]
                for r in records.values()
            ] for apex, records in copies.items()
        },
        "negative": negatives,
    }).encode()


def decode(payload):
    copies = {}
    for apex, rows in payload["records"].items():
        copies[apex] = {
            (owner, kind): Record(owner, kind, ttl, tuple(parse(kind, data) for data in values))
            for owner, kind, ttl, values in rows
        }
    return copies, payload["negative"]


def worker():
    copies, negatives = decode(json.load(sys.stdin))
    counts = rehearse(copies, negatives, listeners=1)
    print(json.dumps({"node": socket.gethostname(), "counts": counts}), flush=True)


def run_remote(copies, negatives, hosts):
    if len(set(hosts)) != 2 or len(hosts) != 2 or any(
        not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]{0,127}", host) for host in hosts
    ):
        raise CheckError("Remote replay requires two distinct configured SSH host aliases")
    bundle = archive()
    message = struct.pack("!I", len(bundle)) + bundle + encode(copies, negatives)
    scope = ("systemd-run", "--user", "--scope", "-q", "-p", "MemorySwapMax=0")
    command = shlex.join((*scope, "python3", "-B", "-u", "-c", BOOTSTRAP))
    swap_check = shlex.join((*scope, "python3", "-B", "-c", SWAP_CHECK))

    def ssh_args(host):
        return ["ssh", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=8",
                "-oClearAllForwardings=yes", "-oControlMaster=no", "-oControlPath=none",
                "-oUpdateHostKeys=no", "-oForwardAgent=no", "-oForwardX11=no", host]

    def preflight(host):
        ssh = ssh_args(host)
        preflight = subprocess.run([*ssh, swap_check], capture_output=True, timeout=15)
        if preflight.returncode:
            raise CheckError("An authorized SSH node failed the no-swap preflight; no zone data sent")

    def verify(host):
        ssh = ssh_args(host)
        result = subprocess.run([*ssh, command], input=message, capture_output=True, timeout=105)
        if result.returncode:
            raise CheckError("Authorized SSH replay failed; remote response omitted")
        response = json.loads(result.stdout)
        counts = response["counts"]
        if len(counts) != 4 or any(type(count) is not int or count < 1 for count in counts):
            raise CheckError("An authorized SSH node returned an invalid rehearsal result")
        return response["node"], counts

    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(preflight, hosts))
        results = list(pool.map(verify, hosts))
    if results[0][0] == results[1][0]:
        raise CheckError("Both SSH aliases reached the same reported node")
    for number, (_, counts) in enumerate(results, 1):
        print(f"- Authorized SSH node {number} passed UDP/TCP checks. Baseline **{counts[0]}**, "
              f"cutover **{counts[1]}**, rollback **{counts[2]}**, overlap **{counts[3]}**.")
