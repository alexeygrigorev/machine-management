#!/usr/bin/env python3
"""Find slow episodes in host-canary data and print one markdown table per episode.

A minute is slow when the fixed loop's best wall time is >= 1.5x its baseline,
or when Redis PING and SELECT 1 (p50 of 20 round trips) are both >= 2x theirs.
Slow minutes 1 minute apart are merged; episodes shorter than 3 minutes are dropped.
Baseline = 20th percentile of each series over the queried range (or --baseline).

Minutes are the minutes the samples were taken in: the canary runs at hh:mm:30,
and row hh:mm holds that sample, so an episode [start, end) and the website
window [start, end) cover the same wall-clock minutes. An episode that touches
the first or last minute of the range is marked as cut off there, and website
containers created in or just before a window are listed (a fresh gunicorn
worker is slower), with cpu_ms also given for warm containers only.

Runs where VictoriaMetrics/VictoriaLogs are reachable (on contabo-a):
  ssh contabo-a python3 - --from 2026-12-09T14:20Z --to 2026-12-09T20:00Z < episodes.py
Stdlib only.
"""
import argparse
import datetime as dt
import json
import statistics
import sys
import urllib.parse
import urllib.request

SERIES = {
    "loop": 'canary_loop_wall_ms{host="%s",stat="min"}',
    "loop_cpu": 'canary_loop_cpu_ms{host="%s",stat="min"}',
    "gap": 'canary_gap_max_ms{host="%s"}',
    "redis": 'canary_redis_ping_ms{host="%s",stat="p50"}',
    "select1": 'canary_select1_ms{host="%s",stat="p50"}',
    "peer": 'canary_ping_ms{host="%s",target="peer",stat="avg"}',
    "third": 'canary_ping_ms{host="%s",target="third",stat="avg"}',
    "missing": 'canary_missing_jiffies_ratio{host="%s",cpu="all"}',
    "busy": 'canary_guest_busy_ratio{host="%s",cpu="all"}',
}
# DB-free website requests on contabo-a: no ORM and no raw queries.
WEB_BASE = '_time:[%s, %s) host:contabo-a label.coolify.resourceName:website-production-rolling-web* '
WEB_QUERY = (WEB_BASE + '%s"cpu_ms=" | extract "cpu_ms=<cpu_ms> db_n=<db_n> db_ms=<_> dbp_n=<dbp_n> " '
             '| filter db_n:=0 dbp_n:=0 '
             '| stats quantile(0.5, cpu_ms) p50, quantile(0.95, cpu_ms) p95, count() n')
# Containers that served requests in a window, with their creation time.
WEB_CONTAINERS = WEB_BASE + '"cpu_ms=" | stats by (container_name, container_created_at) count() n'
WARM_SECONDS = 300  # a container counts as warm 5 min after it was created


def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(p / 100 * (len(v) - 1))))] if v else float("nan")


def parse_time(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def iso(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%d %H:%M")


def rfc3339(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def minute_rows(results, key, start, end, cols):
    """Add VM query_range values to cols, keyed by the minute the sample was taken in.

    last_over_time(x[1m]) evaluated at whole minute T returns the sample from
    (T-60, T], i.e. the run at T-30 s; that sample belongs to minute T-60."""
    for r in results:
        for t, v in r["values"]:
            m = int(t) - 60
            if start <= m < end:
                cols.setdefault(m, {})[key] = float(v)


def vm_rows(vm, host, start, end):
    """[{t, loop, redis, ...}] one row per sample minute t (sample taken in [t, t+60))."""
    start, end = int(start) // 60 * 60, int(end) // 60 * 60
    cols = {}
    for key, sel in SERIES.items():
        q = "last_over_time(%s[1m])" % (sel % host)
        url = "%s/api/v1/query_range?%s" % (vm, urllib.parse.urlencode(
            {"query": q, "start": start + 60, "end": end + 60, "step": "60s"}))
        res = json.load(urllib.request.urlopen(url, timeout=30))["data"]["result"]
        minute_rows(res, key, start, end, cols)
    return [dict(t=t, **cols[t]) for t in sorted(cols)]


def baseline(rows, keys=SERIES):
    return {k: pct([r[k] for r in rows if k in r], 20) for k in keys}


def is_slow(r, base):
    if r.get("loop", 0) >= 1.5 * base["loop"]:
        return True
    return ("redis" in r and "select1" in r and r["redis"] >= 2 * base["redis"]
            and r["select1"] >= 2 * base["select1"])


def find_episodes(rows, base, min_minutes=3, bridge=60):
    eps, cur = [], None
    for r in rows:
        if not is_slow(r, base):
            continue
        if cur and r["t"] - cur["rows"][-1]["t"] <= 60 + bridge:
            cur["rows"].append(r)
        else:
            cur = {"rows": [r]}
            eps.append(cur)
    out = []
    for e in eps:
        start, end = e["rows"][0]["t"], e["rows"][-1]["t"] + 60
        if end - start < min_minutes * 60:
            continue
        inside = [r for r in rows if start <= r["t"] < end]
        med = {k: statistics.median([r[k] for r in inside if k in r])
               for k in base if any(k in r for r in inside)}
        out.append({"start": start, "end": end, "median": med,
                    "inflation": {k: med[k] / base[k] for k in med if base.get(k)},
                    "cut_start": start <= rows[0]["t"], "cut_end": end > rows[-1]["t"]})
    return out


def vl_query(vl, q):
    url = "%s/select/logsql/query?%s" % (vl, urllib.parse.urlencode({"query": q}))
    lines = urllib.request.urlopen(url, timeout=60).read().decode().strip().splitlines()
    return [json.loads(x) for x in lines if x]


def web_cpu(vl, start, end, warm_before=None):
    """cpu_ms p50/p95/n of DB-free requests in [start, end); with warm_before, only
    from containers created before that time."""
    extra = ('container_created_at:string_range("0", "%s") ' % rfc3339(warm_before)) if warm_before else ""
    res = vl_query(vl, WEB_QUERY % (rfc3339(start), rfc3339(end), extra))
    return res[0] if res else {}


def new_containers(vl, start, end, warm=WARM_SECONDS):
    """Website containers that served requests in [start, end) and were created after start - warm."""
    out = []
    for r in vl_query(vl, WEB_CONTAINERS % (rfc3339(start), rfc3339(end))):
        created = r.get("container_created_at", "")
        if created and parse_time(created[:19] + "Z") >= start - warm:
            out.append(created[:19] + "Z")
    return sorted(out)


def fmt(x, nd=2):
    return "-" if x is None or x != x else ("%.*f" % (nd, x))


def report(host, rows, base, eps, vl):
    print("## %s: %d minutes, %s .. %s UTC" % (host, len(rows), iso(rows[0]["t"]), iso(rows[-1]["t"]))
          if rows else "## %s: no data" % host)
    if not rows:
        return
    print("Baseline (p20): loop %s ms (thread CPU %s), Redis PING %s ms, SELECT 1 %s ms, "
          "ping peer %s / third %s ms, guest busy %s%%, missing jiffies %s%%\n" % (
              fmt(base["loop"]), fmt(base["loop_cpu"]), fmt(base["redis"], 3), fmt(base["select1"], 3),
              fmt(base["peer"]), fmt(base["third"]), fmt(100 * base["busy"], 1),
              fmt(100 * base["missing"], 1)))
    if not eps:
        print("No slow episode.\n")
    for e in eps:
        m, inf = e["median"], e["inflation"]
        cut = [x for x, c in (("start: slow from the first minute of the range", e["cut_start"]),
                              ("end: still slow at the last minute of the range, so the true end is later",
                               e["cut_end"])) if c]
        print("### Episode %s - %s UTC (%d min)%s\n" % (
            iso(e["start"]), iso(e["end"]), (e["end"] - e["start"]) // 60,
            "".join(" - cut off at the " + x for x in cut)))
        print("| Metric | Baseline | Episode median | Inflation |\n| --- | --- | --- | --- |")
        for k, label, nd in (("loop", "Fixed loop wall, ms", 2), ("loop_cpu", "Fixed loop thread CPU, ms", 2),
                             ("gap", "Largest busy-loop gap, ms", 2), ("redis", "Redis PING, ms", 3),
                             ("select1", "SELECT 1, ms", 3), ("peer", "Ping other host, ms", 2),
                             ("third", "Ping third host, ms", 2), ("busy", "Guest busy share", 3),
                             ("missing", "Missing jiffies share", 3)):
            if k in m:
                print("| %s | %s | %s | %sx |" % (label, fmt(base[k], nd), fmt(m[k], nd), fmt(inf.get(k), 1)))
        if host == "contabo-a" and vl:
            dur = e["end"] - e["start"]
            b0 = e["start"] - dur
            ep, before = web_cpu(vl, e["start"], e["end"]), web_cpu(vl, b0, e["start"])
            print("| Website cpu_ms p50 / p95, DB-free routes | %s / %s (n=%s, the %d min before) | %s / %s (n=%s) | |"
                  % (before.get("p50"), before.get("p95"), before.get("n"), dur // 60,
                     ep.get("p50"), ep.get("p95"), ep.get("n")))
            fresh_ep, fresh_b = new_containers(vl, e["start"], e["end"]), new_containers(vl, b0, e["start"])
            if fresh_ep or fresh_b:
                ep_w = web_cpu(vl, e["start"], e["end"], warm_before=e["start"] - WARM_SECONDS)
                b_w = web_cpu(vl, b0, e["start"], warm_before=b0 - WARM_SECONDS)
                print("| Same, containers created >= 5 min before the window only | %s / %s (n=%s) | %s / %s (n=%s) | |"
                      % (b_w.get("p50"), b_w.get("p95"), b_w.get("n"), ep_w.get("p50"), ep_w.get("p95"), ep_w.get("n")))
            print()
            if fresh_ep:
                print("Website containers created during or just before the episode (rolling deploy): %s.\n"
                      % ", ".join(fresh_ep))
        else:
            print()


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="start", required=True)
    ap.add_argument("--to", dest="end", default=None)
    ap.add_argument("--hosts", default="contabo-a,contabo-b")
    ap.add_argument("--vm", default="http://127.0.0.1:8428")
    ap.add_argument("--vl", default="http://127.0.0.1:9428")
    ap.add_argument("--baseline", default=None, help="FROM,TO of a known healthy period")
    a = ap.parse_args(argv)
    start = parse_time(a.start)
    end = parse_time(a.end) if a.end else dt.datetime.now(dt.timezone.utc).timestamp()
    for host in a.hosts.split(","):
        rows = vm_rows(a.vm, host, start, end)
        if a.baseline:
            b0, b1 = (parse_time(x) for x in a.baseline.split(","))
            base = baseline(vm_rows(a.vm, host, b0, b1))
        else:
            base = baseline(rows)
        report(host, rows, base, find_episodes(rows, base) if rows else [], a.vl)


if __name__ == "__main__":
    main(sys.argv[1:])
