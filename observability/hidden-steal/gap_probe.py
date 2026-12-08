import time, os, sys
# Busy-loop gap detector: records gaps > 1 ms between consecutive clock reads,
# along with this thread's scheduler run_delay and involuntary ctx switches deltas.
dur=float(sys.argv[1]); cpu=int(sys.argv[2])
os.sched_setaffinity(0,{cpu})
def ss():
    r=open('/proc/thread-self/schedstat').read().split()
    st=open('/proc/thread-self/status').read()
    inv=int(st.split('nonvoluntary_ctxt_switches:')[1].split()[0])
    return int(r[1]),inv
end=time.monotonic()+dur
prev=time.monotonic(); d0,i0=ss()
out=[]
n=0
while prev<end:
    now=time.monotonic()
    g=now-prev
    if g>0.001:
        d1,i1=ss()
        out.append((time.time(),cpu,g*1000,(d1-d0)/1e6,i1-i0))
        d0,i0=d1,i1
        now=time.monotonic()
    prev=now
for o in out: print("%.3f cpu%d gap=%.2fms rundelay=%.2fms invol=%d"%o)
