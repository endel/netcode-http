import json, os, socket, subprocess, sys, time, statistics as st
S = os.path.dirname(os.path.abspath(__file__)); H = "."
OHA = os.environ.get("OHA_H3", "oha")  # cargo install oha --features http3
CERTS = "../quic-zig/interop/browser/certs"
SERVERS = {"netcode-http": lambda port, t: ([H + "/zig-out/bin/bench-server", "tls", str(port)], H, {}),
           "http": lambda port, t: ([S + "/h3-server/zig-out/bin/h3server", str(port), str(t)], S, {}),
           "h3pool": lambda port, t: ([S + "/h3-pool/zig-out/bin/h3pool", str(port), str(t)], S, {}),
           "quinn": lambda port, t: ([S + "/h3-quinn/target/release/h3rs"], S, {"PORT": str(port), "THREADS": str(t), "CERTS": CERTS})}
for kv in filter(None, os.environ.get("BIN", "").split(",")):  # BIN=label=/path/to/an/h3server,...: other builds of it
    SERVERS[kv.split("=")[0]] = lambda port, t, path=kv.split("=")[1]: ([path, str(port), str(t)], S, {})
cfgs = [tuple(x.split(":")) for x in os.environ.get("CFG", "netcode-http:1,quinn:1,quinn:0").split(",")]
conns = [int(x) for x in os.environ.get("C", "64").split(",")]; par = os.environ.get("P", "1")
rate = ["-q", os.environ["Q"]] if "Q" in os.environ else []  # Q: requests a second, for tails at one load
reps = int(os.environ.get("REPS", "3")); secs = int(os.environ.get("DUR", "5"))
def cpu(pid):
    t = subprocess.check_output(["ps", "-p", str(pid), "-o", "cputime="]).decode().strip().split(":")
    return float(t[-1]) + 60 * int(t[-2]) + (3600 * int(t[-3]) if len(t) > 2 else 0)
def oha(port, c, d):
    r = subprocess.run([OHA, "--no-tui", "--insecure", "--http-version", "3", "--output-format", "json", "-c", str(c), "-p", par, "-z", f"{d}s", *rate,
                        f"https://127.0.0.1:{port}/health"], capture_output=True)
    return json.loads(r.stdout) if r.stdout.strip().startswith(b"{") else {"err": r.stderr.decode()[-300:]}
def one(name, t, c, port):
    cmd, cwd, env = SERVERS[name](port, t)
    p = subprocess.Popen(cmd, cwd=cwd, env={**os.environ, **env}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(0.6); oha(port, c, 1); c0 = cpu(p.pid); j = oha(port, c, secs); c1 = cpu(p.pid)
        if "err" in j: return dict(rps=0, p50=0, p99=0, cores=0, uspr=0, bad=j["err"])
        ok = j["statusCodeDistribution"].get("200", 0)
        bad = {k: v for k, v in j.get("errorDistribution", {}).items() if "deadline" not in k}
        return dict(rps=ok / secs, p50=j["latencyPercentiles"]["p50"] * 1e3, p99=j["latencyPercentiles"]["p99"] * 1e3,
                    cores=(c1 - c0) / secs, uspr=(c1 - c0) * 1e6 / max(ok, 1), bad=bad)
    finally:
        p.kill(); p.wait()
rows = {}; port = 18700
for rep in range(reps):
    for c in conns:
        for name, t in cfgs:
            port += 1; rows.setdefault((c, name, t), []).append(one(name, int(t), c, port))
print(f"HTTP/3 /health, -p {par}\n{'conns':>5} {'server':<13} {'thr':>3} {'req/s':>8} {'p50 ms':>7} {'p99 ms':>7} {'cores':>5} {'cpu us/req':>10}  errors")
for (c, name, t), rs in rows.items():
    m = lambda k: st.median(r[k] for r in rs)
    print(f"{c:>5} {name:<13} {t:>3} {m('rps'):>8.0f} {m('p50'):>7.3f} {m('p99'):>7.3f} {m('cores'):>5.2f} {m('uspr'):>10.1f}  {[r['bad'] for r in rs if r['bad']] or ''}")
