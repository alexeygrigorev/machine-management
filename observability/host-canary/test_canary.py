"""Offline tests for the host canary's measurement code (no host, no network)."""
import importlib.util
import os
import pathlib
import shutil
import socket
import struct
import tempfile
import threading

HERE = pathlib.Path(__file__).parent


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


canary = load("host_canary", HERE / "canary.py")
episodes = load("host_canary_episodes", HERE / "episodes.py")
gap_probe = load("hidden_steal_gap_probe", HERE.parent / "hidden-steal" / "gap_probe.py")


def stat_lines(t, per_cpu):
    tot = [sum(c[i] for c in per_cpu) for i in range(10)]
    lines = ["T %s" % t, "cpu " + " ".join(map(str, tot))]
    lines += ["cpu%d " % i + " ".join(map(str, c)) for i, c in enumerate(per_cpu)]
    return lines


def test_steal_metrics_missing_and_busy():
    z = [0] * 10
    a = stat_lines(0.0, [z, z])
    # 60 s, 2 vCPUs: cpu0 accounts 6000 jiffies (3000 user, 3000 idle),
    # cpu1 only 4800 (all idle) -> 1200 missing.
    b = stat_lines(60.0, [[3000, 0, 0, 3000, 0, 0, 0, 0, 0, 0], [0, 0, 0, 4800, 0, 0, 0, 0, 0, 0]])
    m = canary.steal_metrics(a, b, cpu=1)
    miss_all, busy_all = m["all"]
    assert abs(miss_all - 0.1) < 1e-9
    assert abs(busy_all - 3000 / 10800) < 1e-9
    miss_pinned, busy_pinned = m["pinned"]
    assert abs(miss_pinned - 0.2) < 1e-9 and busy_pinned == 0


def test_steal_metrics_skips_first_and_stale_samples():
    z = [0] * 10
    assert canary.steal_metrics([], stat_lines(1.0, [z]), cpu=0) == {}
    assert canary.steal_metrics(stat_lines(0.0, [z]), stat_lines(3600.0, [z]), cpu=0) == {}


def test_echo_request_checksum_and_reply_parsing():
    pkt = canary.echo_request(0x1234, 3)
    assert canary.icmp_checksum(pkt) == 0  # a valid packet sums to zero
    assert pkt[:2] == b"\x08\x00"
    reply = b"\x00\x00" + pkt[2:]  # type 0 = echo reply
    ip = bytes([0x45]) + bytes(19)  # 20-byte IPv4 header
    assert canary.parse_echo_reply(ip + reply, 0x1234) == 3
    assert canary.parse_echo_reply(ip + reply, 0x9999) is None  # someone else's ping
    assert canary.parse_echo_reply(ip + pkt, 0x1234) is None  # a request, not a reply


def test_ping_stats():
    assert canary.ping_stats([1.0, 3.0], 4) == (2.0, 3.0, 0.5)
    avg, mx, loss = canary.ping_stats([], 5)
    assert avg != avg and loss == 1.0


def test_measure_loop_reports_wall_and_cpu():
    res = canary.measure_loop(runs=2, n=1000)
    assert len(res) == 2 and all(w > 0 and c >= 0 for w, c in res)


def test_busy_gaps_with_fake_clock():
    ticks = iter([0.0, 0.0, 0.0005, 0.010, 0.010, 0.0105, 0.031, 0.031, 1.0])
    snaps = iter([(0, 0), (2_000_000, 1), (2_000_000, 1)])
    gaps = gap_probe.busy_gaps(0.03, clock=lambda: next(ticks), snap=lambda: next(snaps))
    assert [round(g, 1) for _, g, _, _ in gaps] == [9.5, 20.5]
    assert [rd for _, _, rd, _ in gaps] == [2.0, 0.0]


def fake_server(fn):
    a, b = socket.socketpair()
    t = threading.Thread(target=fn, args=(b,), daemon=True)
    t.start()
    return a, t


def test_redis_rtts_against_fake_server():
    def serve(s):
        for _ in range(3):
            assert s.recv(6) == b"PING\r\n"
            s.sendall(b"+PONG\r\n")
    c, t = fake_server(serve)
    assert len(canary.redis_rtts(c, count=3)) == 3
    t.join(1)


def pg_msg(typ, body):
    return typ + struct.pack("!I", len(body) + 4) + body


def test_pg_trust_startup_and_select1():
    def serve(s):
        ln = struct.unpack("!I", s.recv(4))[0]
        startup = s.recv(ln - 4)
        assert b"default_transaction_read_only=on" in startup and b"pgadmin" in startup
        s.sendall(pg_msg(b"R", struct.pack("!I", 0)) + pg_msg(b"S", b"a\0b\0") + pg_msg(b"Z", b"I"))
        for _ in range(2):
            assert s.recv(1) == b"Q"
            ln = struct.unpack("!I", s.recv(4))[0]
            assert s.recv(ln - 4) == b"SELECT 1\0"
            s.sendall(pg_msg(b"T", b"x") + pg_msg(b"D", b"y") + pg_msg(b"C", b"SELECT 1\0")
                      + pg_msg(b"Z", b"I"))
        assert s.recv(1) == b"X"
    c, t = fake_server(serve)
    canary.pg_startup(c, "pgadmin", "postgres")
    assert len(canary.pg_select1_rtts(c, count=2)) == 2
    t.join(1)


def test_pg_refuses_password_auth():
    def serve(s):
        ln = struct.unpack("!I", s.recv(4))[0]
        s.recv(ln - 4)
        s.sendall(pg_msg(b"R", struct.pack("!I", 10) + b"SCRAM-SHA-256\0\0"))
    c, t = fake_server(serve)
    try:
        canary.pg_startup(c, "pgadmin", "postgres")
    except RuntimeError as e:
        assert "only trust" in str(e)
    else:
        raise AssertionError("password auth must be refused")


def test_to_prometheus_labels_and_nan():
    body = canary.to_prometheus("contabo-a", 1000, [
        ("canary_loop_wall_ms", {"stat": "min"}, 12.5),
        ("canary_redis_ping_ms", {"stat": "p50"}, float("nan"))])
    assert body == 'canary_loop_wall_ms{host="contabo-a",stat="min"} 12.5 1000\n'


def test_container_pid_uses_cache(tmp_path):
    import os
    pid = str(os.getpid())
    calls = []
    assert canary.container_pid("x", str(tmp_path), inspect=lambda n: calls.append(n) or pid) == int(pid)
    assert canary.container_pid("x", str(tmp_path), inspect=lambda n: calls.append(n) or pid) == int(pid)
    assert calls == ["x"]


def test_episode_detection_merges_and_measures():
    base = {"loop": 12.0, "redis": 0.1, "select1": 0.15}
    rows = []
    for m in range(30):
        slow = 10 <= m < 16 or m == 17  # one-minute dip at 16 is bridged
        rows.append({"t": m * 60, "loop": 30.0 if slow else 12.0,
                     "redis": 0.4 if slow else 0.1, "select1": 0.15})
    eps = episodes.find_episodes(rows, base, min_minutes=3)
    assert len(eps) == 1
    e = eps[0]
    assert (e["start"], e["end"]) == (600, 17 * 60 + 60)
    assert abs(e["inflation"]["loop"] - 2.5) < 1e-9
    assert abs(e["inflation"]["redis"] - 4.0) < 1e-9
    assert not e["cut_start"] and not e["cut_end"]


def test_episode_cut_off_at_end_of_range():
    base = {"loop": 12.0, "redis": 0.1, "select1": 0.15}
    rows = [{"t": m * 60, "loop": 30.0 if m >= 6 else 12.0} for m in range(10)]
    (e,) = episodes.find_episodes(rows, base)
    assert (e["start"], e["end"], e["cut_start"], e["cut_end"]) == (360, 600, False, True)


def test_minute_rows_label_samples_with_their_own_minute():
    # canary ran at 14:36:30 (value 1) and 14:37:30 (value 2); VM evaluates
    # last_over_time(..[1m]) at 14:37:00 and 14:38:00
    t0 = 1796827000 // 60 * 60  # some whole minute
    res = [{"values": [[t0 + 60, "1"], [t0 + 120, "2"]]}]
    cols = {}
    episodes.minute_rows(res, "loop", t0, t0 + 120, cols)
    assert cols == {t0: {"loop": 1.0}, t0 + 60: {"loop": 2.0}}


def test_push_posts_prometheus_text():
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    got = {}

    def serve():
        c, _ = srv.accept()
        data = b""
        while b"\r\n\r\n" not in data or not data.endswith(b"1000\n"):
            data += c.recv(4096)
        got["req"] = data
        c.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
        c.close()
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    canary.push("http://127.0.0.1:%d" % srv.getsockname()[1], 'm{host="a"} 1 1000\n')
    t.join(1)
    assert got["req"].startswith(b"POST /api/v1/import/prometheus HTTP/1.0\r\n")
    assert got["req"].endswith(b'\r\n\r\nm{host="a"} 1 1000\n')
    srv.close()


def test_busy_gaps_reports_sub_threshold_max():
    # every step is below the 1 ms threshold: no gaps, but the max step is kept
    ticks = iter([0.0, 0.0, 0.0002, 0.0007, 0.0009, 0.0012, 1.0])
    stats = {}
    gaps = gap_probe.busy_gaps(0.001, clock=lambda: next(ticks), snap=lambda: (0, 0), stats=stats)
    assert gaps == []
    assert abs(stats["max_gap_ms"] - 0.5) < 1e-9


def test_gap_seconds_fits_budget():
    assert canary.gap_seconds(1000.0) == canary.GAP_SECONDS
    assert abs(canary.gap_seconds(120.0) - 0.1) < 1e-9
    assert canary.gap_seconds(30.0) == 0.0  # under 20 ms of spin: skip


def test_measure_loop_stops_when_budget_is_short():
    assert len(canary.measure_loop(runs=3, n=1000, room_ms=lambda: -1.0)) == 1
    assert len(canary.measure_loop(runs=3, n=1000, room_ms=lambda: 1e9)) == 3


def test_docker_api_pid_over_unix_socket():
    d = tempfile.mkdtemp(prefix="hc-", dir="/tmp")  # AF_UNIX paths are limited to 108 bytes
    path = os.path.join(d, "docker.sock")
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    srv.listen(1)
    seen = {}

    def serve():
        c, _ = srv.accept()
        seen["req"] = c.recv(4096)
        body = b'{"State": {"Pid": 4242, "Running": true}}'
        c.sendall(b"HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" + body)
        c.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    assert canary.docker_api_pid("website-redis", sock=path) == "4242"
    t.join(2)
    assert seen["req"].startswith(b"GET /containers/website-redis/json HTTP/1.0\r\n")
    srv.close()
    shutil.rmtree(d)


def test_run_dry_run_stays_within_budget(tmp_path, capsys):
    cfg = {"host": "test", "state_dir": str(tmp_path), "cpu_budget_ms": "0",
           "cpu_hard_cap_ms": "10000"}
    assert canary.run(cfg, dry_run=True) == 0
    out = capsys.readouterr().out
    # budget already spent: one loop run, no busy loop, flagged as limited
    assert 'canary_loop_runs{host="test"} 1 ' in out
    assert 'canary_gap_seconds{host="test"} 0 ' in out
    assert 'canary_budget_limited{host="test"} 1 ' in out
    assert "canary_gap_max_ms" not in out


def test_fixed_loop_chunks_do_the_same_work():
    progress = {}
    assert canary.fixed_loop(1003, progress) == sum(i * i for i in range(1003))
    assert progress["chunks"] == canary.LOOP_CHUNKS


def test_hard_cap_aborts_a_long_loop_and_reports_it_scaled(tmp_path, capsys, monkeypatch):
    # make one loop run cost ~0.3-1 s; the cap allows only ~80 ms more CPU
    monkeypatch.setattr(canary, "LOOP_N", 10_000_000)
    cfg = {"host": "test", "state_dir": str(tmp_path), "cpu_budget_ms": "1e9",
           "cpu_hard_cap_ms": "80"}
    t0 = canary.self_cpu_ms()
    assert canary.run(cfg, dry_run=True) == 0
    used = canary.self_cpu_ms() - t0
    out = capsys.readouterr().out
    assert used < 250, used  # stopped near the cap, not after the whole loop
    assert 'canary_budget_exceeded{host="test"} 1 ' in out
    assert 'canary_loop_partial{host="test"} 1 ' in out
    assert 'canary_loop_runs{host="test"} 1 ' in out
    assert 'canary_loop_wall_ms{host="test",stat="min"}' in out
    assert canary._cap_ms[0] is None


def test_cap_tripping_after_the_last_tenth_keeps_the_complete_run(tmp_path, capsys, monkeypatch):
    calls = []

    def check():  # call 1 is at the start of the run, calls 2-11 follow the ten tenths
        calls.append(1)
        if len(calls) == 11:
            raise canary.BudgetExceeded()

    monkeypatch.setattr(canary, "check_cap", check)
    monkeypatch.setattr(canary, "LOOP_N", 10_000)
    assert canary.run({"host": "test", "state_dir": str(tmp_path)}, dry_run=True) == 0
    out = capsys.readouterr().out
    assert 'canary_loop_runs{host="test"} 1 ' in out
    assert 'canary_budget_exceeded{host="test"} 1 ' in out
    assert "canary_loop_partial" not in out


def test_next_run_at_is_the_next_half_minute():
    assert canary.next_run_at(120.0) == 150
    assert canary.next_run_at(149.8) == 210  # too close: skip to the next minute
    assert canary.next_run_at(151.0) == 210


def test_serve_runs_each_minute_and_survives_a_failing_run(monkeypatch, capsys):
    now = [100.0]
    slept, calls = [], []

    def fake_sleep(d):
        slept.append(round(d, 3))
        now[0] += d

    def fake_run(cfg):
        calls.append(now[0])
        now[0] += 1.2
        if len(calls) == 1:
            raise RuntimeError("boom")

    monkeypatch.setattr(canary, "run", fake_run)
    canary.serve({}, sleep=fake_sleep, clock=lambda: now[0], runs=3)
    assert calls == [150.0, 210.0, 270.0]
    assert "canary run failed" in capsys.readouterr().err
