#!/usr/bin/env python3
"""Host canary: one cheap measurement per minute of how fast this VM really is.

Run by host-canary.service (canary.py --serve, pinned to one vCPU). Stdlib only. Each run records:
  * hidden steal over the last minute: jiffies missing from /proc/stat
    (observability/hidden-steal/analyze.py), and the guest's own busy share;
  * wall and thread CPU time of a fixed Python loop (up to 3 runs);
  * the largest gap in a short (<= 100 ms) busy loop, with the thread's
    run_delay (observability/hidden-steal/gap_probe.py);
  * PING round trips to a Redis container over the container's own loopback;
  * SELECT 1 round trips to a Postgres container over its own loopback
    (127.0.0.1 trust in pg_hba, so no password; read-only session);
  * ICMP echo to the other host and to a third host (raw socket, in-process).
The run stays within CPU_BUDGET_MS of CPU (interpreter start-up included): the
loop repeats and the busy-loop length shrink when an episode makes CPU dearer.
Results are pushed to VictoriaMetrics (/api/v1/import/prometheus) with a
host label and also printed as one JSON line to the journal.

usage: canary.py --serve     run every minute at hh:mm:30 (host-canary.service)
       canary.py             one run
       canary.py --dry-run   one run, print only, push nothing, write no state
(config from env, see hosts/*.env)
"""
import json
import os
import re
import resource
import select
import socket
import statistics
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
for _p in (HERE, os.path.join(HERE, "..", "hidden-steal")):
    if os.path.exists(os.path.join(_p, "analyze.py")):
        sys.path.insert(0, _p)
        break
import analyze  # noqa: E402
import gap_probe  # noqa: E402

LOOP_N = 200_000      # fixed work per loop run (~13 ms on an idle Contabo vCPU)
LOOP_RUNS = 3
GAP_SECONDS = 0.10
RTT_COUNT = 20        # Redis PINGs / SELECT 1s per run
# Hard cap on the canary's own CPU per run, interpreter start-up included.
# 1% of one core is 600 ms per minute; during a slow episode every CPU-bound
# step costs 2-5x more CPU time, so the loop repeats and the busy-loop length
# shrink to fit what is left of this budget instead of growing with the episode.
CPU_BUDGET_MS = 330.0
# Backstop: past this much CPU (process and reaped children) the run stops at
# the next check point (every tenth of a loop run, every round trip) and pushes
# what it has measured so far. A cooperative check, not an ITIMER_PROF signal:
# in these guests the kernel's process CPU timer lags getrusage by up to 4x
# during an episode, so the signal fired far too late.
CPU_HARD_CAP_MS = 400.0
GAP_MIN_SECONDS = 0.02
LOOP_CHUNKS = 10


class BudgetExceeded(BaseException):
    """Not an Exception, so the probes' error handling does not swallow it."""


_cap_ms = [None]


def check_cap():
    """Raise BudgetExceeded if the run is past its hard CPU cap (no-op when unset)."""
    if _cap_ms[0] is not None and self_cpu_ms() > _cap_ms[0]:
        raise BudgetExceeded()


# ---------------------------------------------------------------- helpers
def pct(values, p):
    v = sorted(values)
    if not v:
        return float("nan")
    return v[min(len(v) - 1, int(round(p / 100 * (len(v) - 1))))]


def read_proc_stat(path="/proc/stat"):
    """Return /proc/stat cpu lines in collect.sh format, prefixed with 'T <now>'."""
    lines = ["T %.3f" % time.time()]
    with open(path) as f:
        lines += [l.rstrip("\n") for l in f if l.startswith("cpu")]
    return lines


def steal_metrics(prev_lines, cur_lines, cpu):
    """Hidden steal and guest busy share between two read_proc_stat() samples."""
    blocks = analyze.parse(prev_lines + cur_lines)
    if len(blocks) != 2:
        return {}
    a, b = blocks
    if b["t"] - a["t"] < 5 or b["t"] - a["t"] > 600:
        return {}  # first run, or the previous sample is stale (reboot, outage)
    out = {}
    for key, name in (("cpu", "all"), ("cpu%d" % cpu, "pinned")):
        if key not in a["cpu"] or key not in b["cpu"]:
            continue
        frac, _ = analyze.missing_fraction(a, b, key)
        d = [y - x for x, y in zip(a["cpu"][key][:8], b["cpu"][key][:8])]
        tot = sum(d)
        out[name] = (frac, (tot - d[3] - d[4]) / tot if tot else float("nan"))
    return out


def fixed_loop(n, progress=None):
    """Fixed work; progress["chunks"] counts finished tenths (for an aborted run)."""
    s = 0
    step = n // LOOP_CHUNKS
    for c in range(LOOP_CHUNKS):
        for i in range(c * step, n if c == LOOP_CHUNKS - 1 else (c + 1) * step):
            s += i * i
        if progress is not None:
            progress["chunks"] = c + 1
        check_cap()
    return s


def measure_loop(runs=LOOP_RUNS, n=None, room_ms=None, res=None, progress=None):
    """[(wall_ms, thread_cpu_ms)] for up to `runs` runs of fixed_loop(n).

    The first run always happens; a further run only if `room_ms()` (CPU budget
    left) exceeds what the previous run cost. `res` and `progress` let a caller
    that aborts mid-run (BudgetExceeded) see the finished runs and the partial one."""
    n = LOOP_N if n is None else n
    res = [] if res is None else res
    progress = {} if progress is None else progress
    for _ in range(runs):
        if res and room_ms is not None and room_ms() < res[-1][1]:
            break
        progress.update(chunks=0, w0=time.perf_counter(), c0=time.thread_time())
        fixed_loop(n, progress)
        res.append(((time.perf_counter() - progress["w0"]) * 1000, (time.thread_time() - progress["c0"]) * 1000))
    return res


def partial_loop(progress):
    """(wall_ms, cpu_ms) of a whole run, extrapolated from an aborted one's finished tenths."""
    k = progress.get("chunks", 0)
    if not k:
        return None
    f = LOOP_CHUNKS / k
    return ((time.perf_counter() - progress["w0"]) * 1000 * f, (time.thread_time() - progress["c0"]) * 1000 * f)


def self_cpu_ms():
    """CPU time of this process and its reaped children, in ms."""
    ru_s, ru_c = resource.getrusage(resource.RUSAGE_SELF), resource.getrusage(resource.RUSAGE_CHILDREN)
    return 1000 * (ru_s.ru_utime + ru_s.ru_stime + ru_c.ru_utime + ru_c.ru_stime)


def gap_seconds(room_ms, want=GAP_SECONDS, minimum=GAP_MIN_SECONDS, reserve_ms=20.0):
    """Busy-loop length that fits the CPU budget left (a spin costs at most its wall time)."""
    dur = min(want, (room_ms - reserve_ms) / 1000)
    return dur if dur >= minimum else 0.0


# ------------------------------------------------- container loopback access
def docker_api_pid(name, sock="/var/run/docker.sock", timeout=5):
    """State.Pid of a container from the Docker Engine API over its unix socket.

    The docker CLI costs 100-300 ms of CPU per call on these hosts; one HTTP
    request over the socket costs a few ms."""
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$", name):
        raise RuntimeError("bad container name %r" % name)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(sock)
        s.sendall(("GET /containers/%s/json HTTP/1.0\r\nHost: docker\r\n\r\n" % name).encode())
        buf = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    head, _, body = buf.partition(b"\r\n\r\n")
    if b" 200 " not in head.split(b"\r\n", 1)[0]:
        return ""
    return str(json.loads(body)["State"]["Pid"])


def container_pid(name, state_dir, inspect=None):
    """PID of a running container's main process; cached, Docker API only when stale."""
    cache = os.path.join(state_dir, "pid-%s" % name)
    try:
        pid, start = open(cache).read().split()
        if proc_start(pid) == start:
            return int(pid)
    except (OSError, ValueError):
        pass
    pid = (inspect or docker_api_pid)(name)
    if not pid or pid == "0":
        raise RuntimeError("container %s not running" % name)
    with open(cache, "w") as f:
        f.write("%s %s" % (pid, proc_start(pid)))
    return int(pid)


def proc_start(pid):
    return open("/proc/%s/stat" % pid).read().rsplit(")", 1)[1].split()[19]


def connect_in_netns(pid, port, timeout=3.0):
    """TCP connect to 127.0.0.1:port inside the network namespace of `pid`."""
    own = os.open("/proc/self/ns/net", os.O_RDONLY)
    tgt = os.open("/proc/%d/ns/net" % pid, os.O_RDONLY)
    try:
        os.setns(tgt, os.CLONE_NEWNET)
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        finally:
            os.setns(own, os.CLONE_NEWNET)
    finally:
        os.close(own)
        os.close(tgt)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return s


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("connection closed")
        buf += chunk
    return buf


def redis_rtts(s, count=RTT_COUNT):
    out = []
    for _ in range(count):
        check_cap()
        t0 = time.perf_counter()
        s.sendall(b"PING\r\n")
        resp = b""
        while not resp.endswith(b"\r\n"):
            chunk = s.recv(64)
            if not chunk:
                raise ConnectionError("redis closed")
            resp += chunk
        out.append((time.perf_counter() - t0) * 1000)
        if not resp.startswith(b"+PONG"):
            raise RuntimeError("unexpected redis reply %r" % resp[:40])
    return out


def pg_read_until_ready(s):
    """Read backend messages until ReadyForQuery; return the set of message types."""
    seen = set()
    while True:
        typ, ln = struct.unpack("!cI", recv_exact(s, 5))
        body = recv_exact(s, ln - 4)
        seen.add(typ)
        if typ == b"R" and struct.unpack("!I", body[:4])[0] != 0:
            raise RuntimeError("postgres asked for a password (code %d); only trust is supported"
                               % struct.unpack("!I", body[:4])[0])
        if typ == b"E":
            raise RuntimeError("postgres error: %s" % body.replace(b"\0", b" ")[:200].decode(errors="replace"))
        if typ == b"Z":
            return seen


def pg_startup(s, user, db):
    params = {"user": user, "database": db, "application_name": "host-canary",
              "options": "-c default_transaction_read_only=on -c statement_timeout=2000"}
    body = struct.pack("!I", 196608) + b"".join(
        k.encode() + b"\0" + v.encode() + b"\0" for k, v in params.items()) + b"\0"
    s.sendall(struct.pack("!I", len(body) + 4) + body)
    pg_read_until_ready(s)


def pg_select1_rtts(s, count=RTT_COUNT):
    q = b"SELECT 1\0"
    msg = b"Q" + struct.pack("!I", len(q) + 4) + q
    out = []
    for _ in range(count):
        check_cap()
        t0 = time.perf_counter()
        s.sendall(msg)
        seen = pg_read_until_ready(s)
        out.append((time.perf_counter() - t0) * 1000)
        if b"D" not in seen:
            raise RuntimeError("SELECT 1 returned no row")
    s.sendall(b"X" + struct.pack("!I", 4))
    return out


# ------------------------------------------------------------------- ping
PING_COUNT, PING_INTERVAL, PING_TIMEOUT = 5, 0.2, 1.0


def icmp_checksum(data):
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    total = (total >> 16) + (total & 0xFFFF)
    total += total >> 16
    return ~total & 0xFFFF


def echo_request(ident, seq):
    payload = b"host-canary\0"
    head = struct.pack("!BBHHH", 8, 0, 0, ident, seq)
    return struct.pack("!BBHHH", 8, 0, icmp_checksum(head + payload), ident, seq) + payload


def parse_echo_reply(packet, ident):
    """seq of an ICMP echo reply with our identifier in a raw IPv4 packet, else None."""
    if len(packet) < 20:
        return None
    ihl = (packet[0] & 0x0F) * 4
    icmp = packet[ihl:ihl + 8]
    if len(icmp) < 8:
        return None
    typ, _code, _cs, rid, seq = struct.unpack("!BBHHH", icmp)
    return seq if typ == 0 and rid == ident else None


def ping_stats(rtts, sent):
    """(avg_ms, max_ms, loss_ratio)."""
    if not rtts:
        return float("nan"), float("nan"), 1.0
    return sum(rtts) / len(rtts), max(rtts), 1 - len(rtts) / sent


def icmp_ping(targets, count=PING_COUNT, interval=PING_INTERVAL, timeout=PING_TIMEOUT):
    """{name: (avg_ms, max_ms, loss)} for `count` echo requests to each target, in
    this process (raw socket, root), so no ping child processes whose CPU the cap
    cannot see. Calls check_cap() while waiting."""
    ident = os.getpid() & 0xFFFF
    sock = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
    try:
        sock.setblocking(False)
        by_ip = {ip: name for name, ip in targets.items()}
        sent = {name: {} for name in targets}
        rtts = {name: [] for name in targets}
        start = time.perf_counter()
        deadline = start + interval * (count - 1) + timeout
        i = 0
        while True:
            now = time.perf_counter()
            if i < count and now >= start + i * interval:
                for name, ip in targets.items():
                    sent[name][i] = time.perf_counter()
                    try:
                        sock.sendto(echo_request(ident, i), (ip, 0))
                    except OSError:
                        pass
                i += 1
            done = i == count and all(len(rtts[n]) == count for n in targets)
            if now >= deadline or done:
                break
            nxt = min(start + i * interval if i < count else deadline, deadline)
            r, _, _ = select.select([sock], [], [], max(0.0, nxt - time.perf_counter()))
            while r:
                try:
                    packet, addr = sock.recvfrom(2048)
                except BlockingIOError:
                    break
                t = time.perf_counter()
                name = by_ip.get(addr[0])
                seq = parse_echo_reply(packet, ident)
                if name is not None and seq in sent[name]:
                    rtts[name].append((t - sent[name].pop(seq)) * 1000)
            check_cap()
    finally:
        sock.close()
    return {name: ping_stats(rtts[name], count) for name in targets}


# ------------------------------------------------------------------ output
def to_prometheus(host, ts_ms, samples):
    lines = []
    for name, labels, value in samples:
        if value != value:  # NaN
            continue
        lab = dict(host=host, **labels)
        lab_s = ",".join('%s="%s"' % (k, v) for k, v in sorted(lab.items()))
        lines.append("%s{%s} %.6g %d" % (name, lab_s, value, ts_ms))
    return "\n".join(lines) + "\n"


def push(vm_url, body, timeout=5):
    """POST Prometheus text to VictoriaMetrics over a plain socket.

    urllib/http.client cost ~80 ms of CPU to import on these vCPUs, which is a
    large share of the canary's budget."""
    m = re.match(r"http://([^/:]+)(?::(\d+))?/?$", vm_url)
    if not m:
        raise RuntimeError("CANARY_VM_URL must look like http://host:port")
    data = body.encode()
    head = ("POST /api/v1/import/prometheus HTTP/1.0\r\nHost: %s\r\n"
            "Content-Type: text/plain\r\nContent-Length: %d\r\n\r\n" % (m.group(1), len(data)))
    with socket.create_connection((m.group(1), int(m.group(2) or 80)), timeout=timeout) as s:
        s.sendall(head.encode() + data)
        status = s.recv(64).split(b" ", 2)
    if len(status) < 2 or not status[1].startswith(b"2"):
        raise RuntimeError("VictoriaMetrics answered %r" % b" ".join(status)[:60])


def run(cfg, dry_run=False):
    ts = time.time()
    base_cpu = self_cpu_ms()  # budgets count this run only (serve() runs many in one process)
    samples = []
    errors = {}
    add = lambda n, v, **l: samples.append((n, l, v))  # noqa: E731
    state = cfg["state_dir"]
    cpu = int(cfg.get("cpu", "12"))
    if cfg.get("pin") == "1":
        os.sched_setaffinity(0, {cpu})
    cpu = sorted(os.sched_getaffinity(0))[0]

    # 1. hidden steal over the previous minute
    cur = read_proc_stat()
    prev_path = os.path.join(state, "proc_stat.prev")
    try:
        prev = open(prev_path).read().splitlines()
    except OSError:
        prev = []
    for name, (miss, busy) in steal_metrics(prev, cur, cpu).items():
        add("canary_missing_jiffies_ratio", miss, cpu=name)
        add("canary_guest_busy_ratio", busy, cpu=name)
    if not dry_run:
        with open(prev_path, "w") as f:
            f.write("\n".join(cur) + "\n")

    budget = base_cpu + float(cfg.get("cpu_budget_ms", CPU_BUDGET_MS))
    room = lambda: budget - self_cpu_ms()  # noqa: E731
    loop, progress, part, gap_dur, aborted = [], {}, None, 0.0, False
    _cap_ms[0] = base_cpu + float(cfg.get("cpu_hard_cap_ms", CPU_HARD_CAP_MS))
    try:
        check_cap()
        # 3. Redis PING over the container's loopback
        if cfg.get("redis_container"):
            try:
                s = connect_in_netns(container_pid(cfg["redis_container"], state), 6379)
                with s:
                    r = redis_rtts(s)
                add("canary_redis_ping_ms", statistics.median(r), stat="p50")
                add("canary_redis_ping_ms", max(r), stat="max")
            except Exception as e:  # noqa: BLE001 - a failed probe must not stop the others
                errors["redis"] = str(e)[:200]

        # 4. SELECT 1 over the Postgres container's loopback
        if cfg.get("pg_container"):
            try:
                s = connect_in_netns(container_pid(cfg["pg_container"], state), 5432)
                with s:
                    pg_startup(s, cfg.get("pg_user", "pgadmin"), cfg.get("pg_db", "postgres"))
                    r = pg_select1_rtts(s)
                add("canary_select1_ms", statistics.median(r), stat="p50")
                add("canary_select1_ms", max(r), stat="max")
            except Exception as e:  # noqa: BLE001
                errors["pg"] = str(e)[:200]

        # 4b. ICMP to the other host and a third host
        targets = {t: cfg[t] for t in ("peer", "third") if cfg.get(t)}
        if targets:
            try:
                res = icmp_ping(targets)
            except OSError as e:
                errors["ping"] = str(e)[:200]
                res = {}
            for target, (avg, mx, loss) in res.items():
                add("canary_ping_ms", avg, target=target, stat="avg")
                add("canary_ping_ms", mx, target=target, stat="max")
                add("canary_ping_loss_ratio", loss, target=target)

        # 5. fixed CPU loop (fewer repeats if the budget is short)
        measure_loop(room_ms=room, res=loop, progress=progress)

        # 6. busy-loop scheduling gaps, as long as both budgets allow (<= 100 ms;
        #    a spin costs at most its wall time)
        check_cap()
        gap_dur = gap_seconds(min(room(), _cap_ms[0] - self_cpu_ms()))
        if gap_dur > 0:
            gstats = {}
            gaps = gap_probe.busy_gaps(gap_dur, stats=gstats)
            add("canary_gap_max_ms", gstats["max_gap_ms"])
            for thr in (1, 5, 20):
                add("canary_gap_count", sum(1 for _, g, _, _ in gaps if g > thr), over="%dms" % thr)
            add("canary_gap_run_delay_ms", sum(rd for _, _, rd, _ in gaps))
    except BudgetExceeded:
        aborted = True
        if not loop and progress.get("chunks"):
            part = partial_loop(progress)  # exact if the cap tripped after the last tenth
    finally:
        _cap_ms[0] = None

    if part:  # the only loop run was cut short: report it scaled to the full work
        loop = [part]
        if progress["chunks"] < LOOP_CHUNKS:
            add("canary_loop_partial", 1.0)
    if loop:
        walls = [w for w, _ in loop]
        i_min, i_max = walls.index(min(walls)), walls.index(max(walls))
        add("canary_loop_wall_ms", loop[i_min][0], stat="min")
        add("canary_loop_wall_ms", loop[i_max][0], stat="max")
        add("canary_loop_cpu_ms", loop[i_min][1], stat="min")
        add("canary_loop_cpu_ms", loop[i_max][1], stat="max")
    add("canary_loop_runs", float(len(loop)))
    add("canary_gap_seconds", gap_dur)
    add("canary_budget_exceeded", 1.0 if aborted else 0.0)

    for probe in ("redis", "pg"):
        if cfg.get(probe + "_container"):
            add("canary_probe_error", 1.0 if probe in errors else 0.0, probe=probe)
    add("canary_budget_limited", 1.0 if aborted or len(loop) < LOOP_RUNS or gap_dur < GAP_SECONDS else 0.0)
    add("canary_self_cpu_ms", self_cpu_ms() - base_cpu)
    add("canary_run_seconds", time.time() - ts)
    add("canary_cpu", float(cpu))

    body = to_prometheus(cfg["host"], int(ts * 1000), samples)
    summary = {"ts": round(ts, 3), "host": cfg["host"], "errors": errors,
               **{"%s%s" % (n, "".join("_" + v for _, v in sorted(l.items()))): round(v, 3)
                  for n, l, v in samples if v == v}}
    print(json.dumps(summary, sort_keys=True), flush=True)
    if dry_run:
        sys.stdout.write(body)
        return 0
    try:
        push(cfg["vm_url"], body)
    except (OSError, RuntimeError) as e:
        print("push to VictoriaMetrics failed: %s" % e, file=sys.stderr)
        return 1
    return 0


def config_from_env(env=os.environ):
    keys = {"host": "CANARY_HOST", "vm_url": "CANARY_VM_URL", "peer": "CANARY_PEER",
            "third": "CANARY_THIRD", "pg_container": "CANARY_PG_CONTAINER",
            "pg_user": "CANARY_PG_USER", "pg_db": "CANARY_PG_DB",
            "redis_container": "CANARY_REDIS_CONTAINER", "cpu": "CANARY_CPU",
            "pin": "CANARY_PIN", "state_dir": "CANARY_STATE_DIR",
            "cpu_budget_ms": "CANARY_CPU_BUDGET_MS", "cpu_hard_cap_ms": "CANARY_CPU_HARD_CAP_MS"}
    cfg = {k: env[v] for k, v in keys.items() if env.get(v)}
    cfg.setdefault("host", socket.gethostname())
    cfg.setdefault("vm_url", "http://127.0.0.1:8428")
    cfg.setdefault("state_dir", env.get("STATE_DIRECTORY", "/var/lib/host-canary"))
    return cfg


def next_run_at(now, second=30):
    """Next hh:mm:<second> at least half a second after `now`."""
    t = now // 60 * 60 + second
    return t if t > now + 0.5 else t + 60


def serve(cfg, sleep=time.sleep, clock=time.time, runs=None):
    """Run once a minute at hh:mm:30 in this one process (host-canary.service).

    A long-lived process pays Python start-up once. Started every minute by a
    timer instead, start-up alone cost 400-600 ms of CPU in the worst minutes of
    an episode, and no in-process cap can bound that."""
    n = 0
    while runs is None or n < runs:
        sleep(max(0.0, next_run_at(clock()) - clock()))
        try:
            run(cfg)
        except Exception as e:  # noqa: BLE001 - keep measuring next minute
            print("canary run failed: %r" % e, file=sys.stderr, flush=True)
        n += 1


if __name__ == "__main__":
    args = sys.argv[1:]
    conf = config_from_env()
    if "--dry-run" in args:
        conf["state_dir"] = os.environ.get("CANARY_STATE_DIR", "/tmp")
        sys.exit(run(conf, dry_run=True))
    if "--serve" in args:
        serve(conf)
    sys.exit(run(conf))
