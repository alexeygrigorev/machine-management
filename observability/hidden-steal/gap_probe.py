"""Busy-loop gap detector.

Records gaps > threshold between consecutive clock reads, with this thread's
scheduler run_delay and involuntary context-switch deltas. A long gap with a
small run_delay means the guest scheduler did not take the CPU away: the time
went missing below the guest (hypervisor steal that the guest cannot see).

CLI (unchanged): gap_probe.py <seconds> <cpu>
Library: busy_gaps(seconds) is used by observability/host-canary/canary.py.
"""
import os
import sys
import time


def sched_snapshot():
    """(run_delay_ns, involuntary_ctx_switches) of the calling thread."""
    r = open('/proc/thread-self/schedstat').read().split()
    st = open('/proc/thread-self/status').read()
    inv = int(st.split('nonvoluntary_ctxt_switches:')[1].split()[0])
    return int(r[1]), inv


def busy_gaps(dur, threshold=0.001, clock=time.monotonic, snap=sched_snapshot):
    """Spin for `dur` seconds; return [(wall_ts, gap_ms, run_delay_ms, invol)]."""
    end = clock() + dur
    prev = clock()
    d0, i0 = snap()
    out = []
    while prev < end:
        now = clock()
        g = now - prev
        if g > threshold:
            d1, i1 = snap()
            out.append((time.time(), g * 1000, (d1 - d0) / 1e6, i1 - i0))
            d0, i0 = d1, i1
            now = clock()
        prev = now
    return out


def main(argv):
    dur = float(argv[1])
    cpu = int(argv[2])
    os.sched_setaffinity(0, {cpu})
    for ts, gap, rd, inv in busy_gaps(dur):
        print("%.3f cpu%d gap=%.2fms rundelay=%.2fms invol=%d" % (ts, cpu, gap, rd, inv))


if __name__ == "__main__":
    main(sys.argv)
