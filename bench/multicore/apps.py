import json, os, socket, subprocess, sys, time, statistics as st
B = "../topcoat/benchmarks"
APPS = {"axum": (B + "/apps/axum-maud", "target/benchmark/harbor-axum-maud"), "netcode": (B + "/apps/netcode-http", "zig-out/bin/harbor-netcode-http")}
for kv in os.environ.get("EXTRA", "").split(","):
    if kv: n, d, e = kv.split("="); APPS[n] = (d, e)
threads = [int(x) for x in os.environ.get("T", "1,2,4,6,10,0").split(",")]
path = os.environ.get("URL", "/health"); reps = int(os.environ.get("REPS", "3")); dur = os.environ.get("DUR", "5s")
conns = os.environ.get("C", "64"); only = os.environ.get("ONLY", ",".join(APPS)).split(",")
RATE = ["-q", os.environ["Q"], "--latency-correction"] if os.environ.get("Q") else []
def cpu(pid):
    t = subprocess.check_output(["ps", "-p", str(pid), "-o", "cputime="]).decode().strip().split(":")
    return float(t[-1]) + 60 * int(t[-2]) + (3600 * int(t[-3]) if len(t) > 2 else 0)
def oha(port, d):
    return subprocess.run(["oha", "--no-tui", "--output-format", "json", "-z", d, "-c", conns, "-w", "-r", "0", "-H", "Cookie: cart_count=3",
                           "--disable-compression", *RATE, f"http://127.0.0.1:{port}{path}"], capture_output=True)
def one(name, t, port):
    d, exe = APPS[name]
    p = subprocess.Popen([d + "/" + exe], cwd=d, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         env={**os.environ, "PORT": str(port), "BENCH_THREADS": str(t), "BENCH_DATA_DIR": B + "/data", "BENCH_COMPRESSION": "off"})
    try:
        for _ in range(300):
            try: socket.create_connection(("127.0.0.1", port), 0.2).close(); break
            except OSError: time.sleep(0.02)
        oha(port, "1s"); c0 = cpu(p.pid); t0 = time.time(); r = oha(port, dur)
        cores = (cpu(p.pid) - c0) / (time.time() - t0); j = json.loads(r.stdout)
        return dict(rps=j["summary"]["requestsPerSec"], p50=j["latencyPercentiles"]["p50"] * 1e3, p99=j["latencyPercentiles"]["p99"] * 1e3, cores=cores)
    finally:
        p.kill(); p.wait()
rows = {}; port = 18400
for rep in range(reps):
    for t in threads:
        for name in only:
            port += 1; rows.setdefault((t, name), []).append(one(name, t, port))
print(f"{path} c={conns} {RATE}\n{'thr':>3} {'app':<10} {'req/s':>8} {'min':>8} {'max':>8} {'p50 ms':>7} {'p99 ms':>7} {'cores':>5}")
for (t, name), rs in rows.items():
    m = lambda k: st.median(r[k] for r in rs)
    print(f"{t:>3} {name:<10} {m('rps'):>8.0f} {min(r['rps'] for r in rs):>8.0f} {max(r['rps'] for r in rs):>8.0f} {m('p50'):>7.3f} {m('p99'):>7.3f} {m('cores'):>5.2f}")
