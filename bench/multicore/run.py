import json, os, socket, subprocess, sys, time, statistics as st
S = os.path.dirname(os.path.abspath(__file__))
XEV = os.environ.get("XEV", S + "/responder/zig-out/bin/rtxev")
TOK = os.environ.get("TOK", S + "/tokio/target/release/rttokio")
SHR = os.environ.get("SHR", S + "/responder/zig-out/bin/rtshared")
POOL = os.environ.get("POOL", S + "/h1-pool/zig-out/bin/h1pool")
OHA = os.environ.get("OHA", "oha")
SERVERS = {"libxev": (XEV, {}), "tokio-mt": (TOK, {"MODE": "mt"}), "tokio-ct": (TOK, {"MODE": "ct"}),
           "shared-1": (SHR, {"BATCH": "1"}), "shared-4": (SHR, {"BATCH": "4"}),
           "baton": (SHR, {"BATCH": "1", "BATON": "1"}),
           "elastic": (SHR, {"BATCH": "1", "ELASTIC": "1"}),
           "elastic40": (SHR, {"BATCH": "1", "ELASTIC": "1", "UTIL": "40"}),
           "shared-16": (SHR, {"BATCH": "16"}),
           "pool-deal": (POOL, {"BALANCE": "deal"}), "pool-shared": (POOL, {"BALANCE": "shared"}),
           "pool-kernel": (POOL, {"BALANCE": "kernel"}),
           "pool-auto": (POOL, {}), "pool-shared-all": (POOL, {"BALANCE": "shared", "FOLLOW": "0"})}
threads = [int(x) for x in os.environ.get("T", "1,4,10").split(",")]
works = [int(x) for x in os.environ.get("W", "0,50000").split(",")]
conns = [int(x) for x in os.environ.get("C", "64").split(",")]
reps = int(os.environ.get("REPS", "3")); dur = os.environ.get("DUR", "6s")
RATE = ["-q", os.environ["Q"]] if os.environ.get("Q") else []
only = os.environ.get("ONLY", "").split(",") if os.environ.get("ONLY") else list(SERVERS)

def cpu(pid):
    if sys.platform == "darwin":
        t = subprocess.check_output(["ps", "-p", str(pid), "-o", "cputime="]).decode().strip()
        p = t.split(":"); s = float(p[-1]) + 60 * int(p[-2]) + (3600 * int(p[-3]) if len(p) > 2 else 0)
        return s
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")

def one(name, t, w, c, port):
    exe, env = SERVERS[name]
    p = subprocess.Popen([exe], env={**os.environ, **env, "PORT": str(port), "THREADS": str(t), "WORK": str(w)})
    try:
        for _ in range(200):
            try: socket.create_connection(("127.0.0.1", port), 0.2).close(); break
            except OSError: time.sleep(0.02)
        subprocess.run([OHA, "-c", str(c), "-z", "1s", "--no-tui", "--output-format", "json", f"http://127.0.0.1:{port}/"], capture_output=True)
        c0 = cpu(p.pid); t0 = time.time()
        r = subprocess.run([OHA, *RATE, "-c", str(c), "-z", dur, "--no-tui", "--output-format", "json", f"http://127.0.0.1:{port}/"], capture_output=True)
        cores = (cpu(p.pid) - c0) / (time.time() - t0)
        j = json.loads(r.stdout)
        ok = j["statusCodeDistribution"].get("200", 0)
        return dict(rps=j["summary"]["requestsPerSec"], p50=j["latencyPercentiles"]["p50"] * 1e3, p99=j["latencyPercentiles"]["p99"] * 1e3,
                    p999=j["latencyPercentiles"]["p99.9"] * 1e3, cores=cores, ok=ok, err=sum(j.get("errorDistribution", {}).values()))
    finally:
        p.kill(); p.wait()

rows = {}; port = 18100
for rep in range(reps):
    for c in conns:
        for w in works:
            for t in threads:
                for name in only:
                    port += 1
                    rows.setdefault((c, w, t, name), []).append(one(name, t, w, c, port))
print(f"{'conns':>5} {'work':>6} {'thr':>3} {'server':<9} {'req/s':>9} {'p50 ms':>7} {'p99 ms':>7} {'p99.9':>7} {'cores':>5} {'req/cpu-s':>9} {'err':>4}")
for (c, w, t, name), rs in rows.items():
    m = lambda k: st.median(r[k] for r in rs)
    print(f"{c:>5} {w:>6} {t:>3} {name:<10} {m('rps'):>9.0f} {m('p50'):>7.3f} {m('p99'):>7.3f} {m('p999'):>7.2f} {m('cores'):>5.2f} {m('rps')/max(m('cores'),1e-9):>9.0f} {sum(r['err'] for r in rs):>4}")
json.dump({f"{k}": v for k, v in rows.items()}, open(os.environ.get("OUT", S + "/out.json"), "w"))
