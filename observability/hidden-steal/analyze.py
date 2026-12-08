#!/usr/bin/env python3
"""Hidden-steal analysis for collect.sh output.

Contabo KVM guests report steal=0, so CPU time the hypervisor takes from a busy
vCPU just goes missing from /proc/stat. For each sampling interval this prints
how much of the expected HZ * ncpu * dt jiffies is missing ("miss").

Usage: analyze.py collect.txt [cpu cpu3 ...]
"""
import sys

HZ = 100


def parse(lines):
    blocks, cur = [], None
    for line in lines:
        p = line.split()
        if not p:
            continue
        if p[0] == "T":
            cur = {"t": float(p[1]), "cpu": {}}
            blocks.append(cur)
        elif cur is None:
            continue
        elif p[0].startswith("cpu"):
            cur["cpu"][p[0]] = list(map(int, p[1:]))
        elif p[0] == "PSI":
            cur["psi"] = p[2]
        elif p[0] == "CT":
            cur["ct"] = int(p[1])
        elif p[0] == "INTR":
            cur["ctxt"] = int(p[3])
            cur["procs"] = int(p[5])
    return blocks


def missing_fraction(a, b, cpu="cpu"):
    """Fraction of expected jiffies not accounted to any mode between samples a and b."""
    dt = b["t"] - a["t"]
    ncpu = sum(1 for k in a["cpu"] if k != "cpu") if cpu == "cpu" else 1
    expected = dt * HZ * ncpu
    got = sum(y - x for x, y in zip(a["cpu"][cpu][:8], b["cpu"][cpu][:8]))
    return (expected - got) / expected, expected


def main(argv):
    blocks = parse(open(argv[1]))
    focus = argv[2:] or ["cpu"]
    tot_miss = tot_exp = 0.0
    for a, b in zip(blocks, blocks[1:]):
        dt = b["t"] - a["t"]
        row = ["%.0f dt=%.2f" % (b["t"], dt)]
        for c in focus:
            d = [y - x for x, y in zip(a["cpu"][c], b["cpu"][c])]
            frac, exp = missing_fraction(a, b, c)
            row.append("%s us=%d sy=%d id=%d irq=%d si=%d st=%d miss=%.0f%%"
                       % (c, d[0] + d[1], d[2], d[3], d[5], d[6], d[7], 100 * frac))
            if c == "cpu":
                tot_miss += frac * exp
                tot_exp += exp
        if "procs" in a and "procs" in b:
            row.append("fork/s=%d ctx/s=%d ct=%s %s" % (
                (b["procs"] - a["procs"]) / dt, (b["ctxt"] - a["ctxt"]) / dt,
                b.get("ct"), b.get("psi")))
        print(" | ".join(row))
    if tot_exp:
        print("overall missing jiffies %.1f%%" % (100 * tot_miss / tot_exp))


if __name__ == "__main__":
    main(sys.argv)
