"""N server-sent event streams held open against one server: events a second
that arrive, the gaps between them on a connection, and the server's CPU,
memory and threads meanwhile.

  python3 client.py NAME EXE CONNS [SECONDS]     (TICK_MS, PROCS in the environment)
"""
import asyncio, json, multiprocessing as mp, os, resource, socket, subprocess, sys, time

TICK_MS = int(os.environ.get("TICK_MS", "100"))
PROCS = int(os.environ.get("PROCS", "4"))
REQ = b"GET /ticks HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n"

class Stream(asyncio.Protocol):
    def __init__(self, stats): self.stats = stats; self.last = None
    def connection_made(self, t): t.write(REQ); self.stats["open"] += 1
    def data_received(self, data):
        n = data.count(b"data: ")
        if not n: return
        now = time.perf_counter()
        if self.stats["on"]:
            self.stats["events"] += n
            if self.last is not None: self.stats["gaps"].append(now - self.last)
        self.last = now
    def connection_lost(self, exc): self.stats["lost"] += 1

async def hold(port, conns, warm, secs, out):
    stats = {"open": 0, "lost": 0, "events": 0, "gaps": [], "on": False}
    loop = asyncio.get_running_loop(); failed = 0
    for i in range(conns):
        # A full listen queue refuses: come back, so the count held is the count asked.
        for attempt in range(50):
            try: await loop.create_connection(lambda: Stream(stats), "127.0.0.1", port); break
            except OSError: await asyncio.sleep(0.02)
        else: failed += 1
        if i % 100 == 99: await asyncio.sleep(0.02)
    await asyncio.sleep(warm)
    stats["on"] = True; await asyncio.sleep(secs); stats["on"] = False
    out.put({"open": stats["open"], "lost": stats["lost"], "failed": failed, "events": stats["events"], "gaps": stats["gaps"][:: max(1, len(stats["gaps"]) // 200000)]})

def worker(port, conns, warm, secs, out):
    resource.setrlimit(resource.RLIMIT_NOFILE, (20000, 20000))
    asyncio.run(hold(port, conns, warm, secs, out))

def ps(pid, field):
    return subprocess.check_output(["ps", "-p", str(pid), "-o", field + "="]).decode().strip()

def cpu(pid):
    p = ps(pid, "cputime").split(":")
    return float(p[-1]) + 60 * int(p[-2]) + (3600 * int(p[-3]) if len(p) > 2 else 0)

def threads(pid):
    if sys.platform == "darwin": return len(subprocess.check_output(["ps", "-M", "-p", str(pid)]).decode().splitlines()) - 1
    return len(os.listdir(f"/proc/{pid}/task"))

def mem(pid):
    """MiB the process answers for. On macOS RSS leaves out what was compressed
    under pressure, so a bigger server can read smaller: the footprint counts it."""
    if sys.platform != "darwin": return int(ps(pid, "rss")) / 1024
    v = subprocess.check_output(["top", "-l", "1", "-pid", str(pid), "-stats", "mem"]).decode().split()[-1].rstrip("+-")
    return float(v[:-1]) * {"K": 1 / 1024, "M": 1, "G": 1024}[v[-1]]

def main():
    name, exe, conns = sys.argv[1], sys.argv[2], int(sys.argv[3]); secs = float(sys.argv[4]) if len(sys.argv) > 4 else 8
    time.sleep(float(os.environ.get("COOL", "0")))  # the last server's ports, out of TIME_WAIT
    port = 19000 + os.getpid() % 500
    resource.setrlimit(resource.RLIMIT_NOFILE, (20000, 20000))
    srv = subprocess.Popen([exe], env={**os.environ, "PORT": str(port), "TICK_MS": str(TICK_MS), "HOST": "127.0.0.1"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(300):
            try: socket.create_connection(("127.0.0.1", port), 0.2).close(); break
            except OSError: time.sleep(0.02)
        idle = mem(srv.pid)
        out = mp.Queue(); warm = 2 + conns / 1000
        ws = [mp.Process(target=worker, args=(port, conns // PROCS, warm, secs, out)) for _ in range(PROCS)]
        for w in ws: w.start()
        time.sleep(warm + conns / 5000 + 0.5); c0 = cpu(srv.pid); t0 = time.time()
        time.sleep(secs - 1.5); cores = (cpu(srv.pid) - c0) / (time.time() - t0)
        rss = int(ps(srv.pid, "rss")) / 1024; foot = mem(srv.pid); thr = threads(srv.pid)
        rs = [out.get() for _ in ws]
        for w in ws: w.join()
    finally:
        srv.kill(); srv.wait()
    gaps = sorted(g for r in rs for g in r["gaps"]); ev = sum(r["events"] for r in rs)
    q = lambda p: gaps[min(len(gaps) - 1, int(len(gaps) * p))] * 1e3 if gaps else float("nan")
    row = dict(name=name, conns=conns, open=sum(r["open"] for r in rs), lost=sum(r["lost"] for r in rs), failed=sum(r["failed"] for r in rs),
               events_s=ev / secs, ideal=conns * 1000 / TICK_MS, gap_p50=q(0.5), gap_p99=q(0.99), gap_max=q(1.0), cores=cores, rss=rss, mem=foot, idle=idle, threads=thr)
    print(f"{name:<9} conns {conns:>6} open {row['open']:>6} lost {row['lost']:>4} | {row['events_s']:>8.0f} ev/s of {row['ideal']:>7.0f} | gap p50 {row['gap_p50']:>6.1f} p99 {row['gap_p99']:>6.1f} max {row['gap_max']:>7.1f} ms | cores {cores:>5.2f} mem {foot:>5.0f} rss {rss:>5.0f} MiB threads {thr}", flush=True)
    if os.environ.get("OUT"): open(os.environ["OUT"], "a").write(json.dumps(row) + "\n")

if __name__ == "__main__": main()
