import socket, select, sys
def bound(port=0):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    s.bind(("127.0.0.1", port)); s.setblocking(False); return s
def drain(socks):
    got = [0] * len(socks)
    while True:
        r, _, _ = select.select(socks, [], [], 0.15)
        if not r: return got
        for s in r: s.recv(100); got[socks.index(s)] += 1
def send(port, n=32):
    cs = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(n)]
    for c in cs: c.sendto(b"x", ("127.0.0.1", port))
    return cs
for trial in range(3):
    a = bound(); port = a.getsockname()[1]; ls = [a] + [bound(port) for _ in range(3)]
    keep = send(port); r1 = drain(ls)
    ls[3].close(); keep += send(port); r2 = drain(ls[:3])           # last one closed
    late = bound(port); keep += send(port); r3 = drain(ls[:3] + [late])  # a new one bound after
    print(f"trial {trial}: 4 sockets {r1}; last closed {r2}; one bound later {r3}")
# window between bind and connect on a per-peer socket
a = bound(); port = a.getsockname()[1]; c1 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); c1.bind(("127.0.0.1", 0)); c2 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
per = bound(port); c2.sendto(b"x", ("127.0.0.1", port)); got = drain([a, per]); per.connect(c1.getsockname())
print("another peer's packet between bind and connect: listener", got[0], "new socket", got[1])
