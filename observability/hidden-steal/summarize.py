"""Summarise one window.sh run: hidden steal, busy-loop gaps, pings, SELECT 1 percentiles, origin p95.
usage: summarize.py <out-dir> [trend-30m.csv]"""
import sys,re,os,statistics,subprocess,csv
d=sys.argv[1]; R=os.path.dirname(os.path.abspath(__file__))
TREND=sys.argv[2] if len(sys.argv)>2 else "/home/alexey/tmp/agent-reports/site-speed/trend-30m.csv"
def pct(v,p):
    v=sorted(v); 
    return v[min(len(v)-1,int(round(p/100*(len(v)-1))))] if v else float('nan')
def ping(f):
    v=[float(m) for m in re.findall(r'time=([\d.]+)',open(os.path.join(d,f)).read())]
    sent=open(os.path.join(d,f)).read()
    loss=re.search(r'([\d.]+)% packet loss',sent)
    return "n=%d p50 %.2f p95 %.2f p99 %.2f max %.2f loss %s%%"%(len(v),pct(v,50),pct(v,95),pct(v,99),max(v),loss.group(1) if loss else '?')
def s1(f):
    v=[float(l.split()[1]) for l in open(os.path.join(d,f)) if len(l.split())==2]
    if not v: return "no data"
    t=[float(l.split()[0]) for l in open(os.path.join(d,f)) if len(l.split())==2]
    return "n=%d (%.0f s) p50 %.2f p95 %.2f p99 %.2f max %.1f >20ms %.1f%%"%(len(v),t[-1]-t[0],pct(v,50),pct(v,95),pct(v,99),max(v),100*sum(x>20 for x in v)/len(v))
def gaps(f):
    g=[float(m) for m in re.findall(r'gap=([\d.]+)ms',open(os.path.join(d,f)).read())]
    rd=[float(m) for m in re.findall(r'rundelay=([\d.]+)ms',open(os.path.join(d,f)).read())]
    big=sorted(g,reverse=True)[:3]
    return ">20ms: %d, >50ms: %d, top3 %s ms, max run_delay %.2f ms"%(sum(x>20 for x in g),sum(x>50 for x in g),", ".join("%.1f"%x for x in big),max(rd) if rd else 0)
def steal(f):
    out=subprocess.run([sys.executable,os.path.join(R,'analyze.py'),os.path.join(d,f),'cpu'],capture_output=True,text=True).stdout.splitlines()
    m=[float(x) for x in re.findall(r'miss=(-?\d+)%',"\n".join(out))]
    return out[-1]+"; per-second miss p95 %.0f%%, max %.0f%%"%(pct(m,95),max(m))
print("window",open(os.path.join(d,'start.txt')).read().strip(),"->",open(os.path.join(d,'end.txt')).read().strip() if os.path.exists(os.path.join(d,'end.txt')) else '')
for lbl,f in [("contabo-a hidden steal","a_collect.txt"),("contabo-b hidden steal","b_collect.txt")]: print(lbl,":",steal(f))
for lbl,f in [("contabo-a gaps cpu12","a_gaps.txt"),("contabo-b gaps cpu12","b_gaps.txt")]: print(lbl,":",gaps(f))
for lbl,f in [("A->B WireGuard ping","a_wg.txt"),("B loopback","b_lo.txt"),("Hetzner->A","h_a.txt"),("Hetzner->B","h_b.txt")]: print(lbl,":",ping(f))
for lbl,f in [("SELECT 1 web->primary (PgBouncer->pg-shared)","s1_primary.txt"),("SELECT 1 web->pg-website (same VM, PgBouncer)","s1_samevm.txt")]: print(lbl,":",s1(f))
# datatalks.club origin p95 from the 20-min trend checks inside [start-35 min, end+35 min]
import datetime as dt
s=dt.datetime.fromisoformat(open(os.path.join(d,'start.txt')).read().strip())
e=dt.datetime.fromisoformat(open(os.path.join(d,'end.txt')).read().strip()) if os.path.exists(os.path.join(d,'end.txt')) else s
s1lines=[l.split() for l in open(os.path.join(d,'s1_primary.txt')) if len(l.split())==2]
if s1lines: e=max(e,dt.datetime.fromtimestamp(float(s1lines[-1][0]),tz=s.tzinfo))
for r in csv.DictReader(open(TREND)):
    t=dt.datetime.fromisoformat(r['ts'])
    if s-dt.timedelta(minutes=35)<=t<=e+dt.timedelta(minutes=35):
        print("origin p95 (check30) %s %-9s p95 %s ms n=%s"%(r['ts'],r['group'],r['p95_now'],r['n_now']))
