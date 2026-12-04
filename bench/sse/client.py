"""N server-sent event streams held open against one server: events a second
that arrive, the gaps between them on a connection, and the server's CPU,
memory and threads meanwhile.

  python3 client.py NAME EXE CONNS [SECONDS]     (TICK_MS, PROCS in the environment; probe/ built)
"""
import json, os, resource, socket, subprocess, sys, time

TICK_MS = int(os.environ.get("TICK_MS", "100"))
PROCS = int(os.environ.get("PROCS", "4"))
PROBE = os.environ.get("PROBE") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "probe/target/release/sse-probe")

def ps(pid, field):
    return subprocess.check_output(["ps", "-p", str(pid), "-o", field + "="]).decode().strip()

def cpu(pid):
    if sys.platform != "darwin":  # ps counts whole seconds there
        f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
        return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")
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
    # "auto" outwaits TIME_WAIT (30 s on macOS, 60 on Linux): the kernel reaping the
    # last server's sockets all at once is a 20-30 ms stall in whoever runs then.
    cool = os.environ.get("COOL", "0"); time.sleep((34 if sys.platform == "darwin" else 64) + conns / 1000 if cool == "auto" else float(cool))
    # AWAKE=n busy processes beside the run. An idle Mac clocks its cores down
    # under whoever asks least of them, so the server that uses less CPU reads
    # as the later one; a machine with other work to do doesn't.
    awake = [subprocess.Popen([sys.executable, "-c", "while True: pass"]) for _ in range(int(os.environ.get("AWAKE", "0")))]
    port = 19000 + os.getpid() % 500
    # Room for two descriptors a stream: an epoll loop keeps a second for each it writes to.
    hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
    files = 60000 if hard == resource.RLIM_INFINITY else min(hard, 60000)
    try: resource.setrlimit(resource.RLIMIT_NOFILE, (files, files))
    except (ValueError, OSError): resource.setrlimit(resource.RLIMIT_NOFILE, (20000, 20000))  # macOS caps it per process
    srv = subprocess.Popen([exe], env={**os.environ, "PORT": str(port), "TICK_MS": str(TICK_MS), "HOST": "127.0.0.1"}, stdout=subprocess.DEVNULL, stderr=open(os.environ["ERR"], "w") if os.environ.get("ERR") else subprocess.DEVNULL)
    try:
        for _ in range(300):
            try: socket.create_connection(("127.0.0.1", port), 0.2).close(); break
            except OSError: time.sleep(0.02)
        idle = mem(srv.pid)
        # The streams are held by probe/ (compiled: a Python reader's lateness showed in the gaps).
        probe = subprocess.Popen([PROBE, str(port), str(conns), str(PROCS), str(2 + conns / 4000), str(secs)], stdout=subprocess.PIPE, stdin=subprocess.PIPE)
        assert probe.stdout.readline().strip() == b"on"
        c0 = cpu(srv.pid); t0 = time.time()
        time.sleep(secs - 1); cores = (cpu(srv.pid) - c0) / (time.time() - t0)
        r = json.loads(probe.stdout.readline())
        # After the timing: top stops the machine for longer than a gap's tail.
        rss = int(ps(srv.pid, "rss")) / 1024; foot = mem(srv.pid); thr = threads(srv.pid)
        probe.stdin.close(); probe.wait()
    finally:
        srv.kill(); srv.wait()
        for a in awake: a.kill(); a.wait()
    row = dict(name=name, conns=conns, **r, events_s=r["events"] / secs, ideal=conns * 1000 / TICK_MS, cores=cores, awake=len(awake), rss=rss, mem=foot, idle=idle, threads=thr)
    print(f"{name:<9} conns {conns:>6} open {row['open']:>6} lost {row['lost']:>4} | {row['events_s']:>8.0f} ev/s of {row['ideal']:>7.0f} | gap p50 {row['gap_p50']:>6.2f} p99 {row['gap_p99']:>6.2f} p99.9 {row['gap_p999']:>6.2f} max {row['gap_max']:>6.1f} ms | (at {row.get('worst_at_ms', 0) / 1000:.1f}s) | cores {cores:>5.2f} mem {foot:>5.0f} rss {rss:>5.0f} MiB threads {thr}", flush=True)
    if os.environ.get("OUT"): open(os.environ["OUT"], "a").write(json.dumps(row) + "\n")

if __name__ == "__main__": main()
