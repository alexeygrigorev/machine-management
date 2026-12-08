import os, time, sys, psycopg
dur=float(sys.argv[1]); iv=float(sys.argv[2]) if len(sys.argv)>2 else 0.2
c=psycopg.connect(os.environ["DATABASE_URL"], autocommit=True)
end=time.time()+dur
while time.time()<end:
    t0=time.perf_counter(); c.execute("SELECT 1").fetchone(); dt=(time.perf_counter()-t0)*1000
    print("%.3f %.3f"%(time.time(),dt), flush=True)
    time.sleep(iv)
