"""What a connected UDP socket beside a port's shared ones does, for step 3
of TODO/multicore.md. Prints one line per question; run on macOS and Linux."""
import errno, select, socket, sys, time

V4 = "127.0.0.1"


def bound(port=0, family=socket.AF_INET):
    s = socket.socket(family, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    if family == socket.AF_INET6:
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::" if family == socket.AF_INET6 else V4, port))
    s.setblocking(False)
    return s


def client():
    c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    c.bind((V4, 0))
    c.setblocking(False)
    return c


def drain(socks, wait=0.15):
    """Per socket, the (payload, source) pairs it had queued."""
    got = [[] for _ in socks]
    while True:
        r, _, _ = select.select(socks, [], [], wait)
        if not r:
            return got
        for s in r:
            try:
                data, src = s.recvfrom(100)
                got[socks.index(s)].append((data, src[1]))
            except OSError as e:
                got[socks.index(s)].append((errno.errorcode[e.errno], 0))


def counts(got):
    return [len(g) for g in got]


def err(fn):
    try:
        fn()
        return "ok"
    except OSError as e:
        return errno.errorcode[e.errno]


print(sys.platform)
shared = [bound()]
port = shared[0].getsockname()[1]
shared += [bound(port) for _ in range(3)]
to = (V4, port)

# A. What lands on a new socket between bind and connect stays, with its source.
c1, c2 = client(), client()
per = bound(port)
for _ in range(8):
    c2.sendto(b"stray", to)
time.sleep(0.05)
per.connect(c1.getsockname())
c1.sendto(b"mine", to)
c2.sendto(b"after", to)
got = drain(shared + [per])
strays = [p for p in got[4] if p[0] == b"stray"]
print("A. new socket, before connect: took", len(strays), "of 8 of another peer's;",
      "source kept" if strays and all(s[1] == c2.getsockname()[1] for s in strays) else "source lost or none",
      "| after connect: its peer's", sum(1 for p in got[4] if p[0] == b"mine"),
      "another's", sum(1 for p in got[4] if p[0] == b"after"), "| shared", counts(got[:4]))

# B. Sending on it.
print("B. send without an address:", err(lambda: per.send(b"x")),
      "| sendto its peer:", err(lambda: per.sendto(b"x", c1.getsockname())),
      "| sendto another:", err(lambda: per.sendto(b"x", c2.getsockname())))
got = drain([c1, c2])
print("   peer received", len(got[0]), "from port", {p[1] for p in got[0]} == {port}, "| the other received", len(got[1]))

# C. A second socket connected to the same peer.
dup = bound(port)
print("C. second socket, same peer: connect", err(lambda: dup.connect(c1.getsockname())))
for _ in range(8):
    c1.sendto(b"x", to)
got = drain(shared + [per, dup])
print("   peer's 8 went: first", len(got[4]), "second", len(got[5]), "shared", counts(got[:4]))
dup.close()

# D. Connecting again, to another peer.
c3 = client()
print("D. connect again to a new peer:", err(lambda: per.connect(c3.getsockname())))
for _ in range(4):
    c1.sendto(b"old", to)
    c3.sendto(b"new", to)
got = drain(shared + [per])
print("   new peer's on it", sum(1 for p in got[4] if p[0] == b"new"),
      "old peer's on it", sum(1 for p in got[4] if p[0] == b"old"), "| shared", counts(got[:4]))

# E. With connected sockets about, who gets everyone else; and once one closes.
pers = []
peers = [client() for _ in range(32)]
for p in peers:
    s = bound(port)
    s.connect(p.getsockname())
    pers.append(s)
drain(shared + pers + [per])
others = [client() for _ in range(64)]
for o in others:
    o.sendto(b"x", to)
for p in peers:
    p.sendto(b"x", to)
got = drain(shared + pers)
print("E. 32 connected sockets: each got its own", all(len(g) == 1 for g in got[4:]),
      "| 64 other peers on shared", counts(got[:4]))
for s in pers[:16]:
    s.close()
for p in peers:
    p.sendto(b"x", to)
got = drain(shared + pers[16:])
print("   16 closed: their peers on shared", counts(got[:4]), "| the rest still own", all(len(g) == 1 for g in got[4:]))

# F. A peer that went away: the ICMP error on a connected socket.
gone = client()
s = bound(port)
s.connect(gone.getsockname())
gone.close()
first = err(lambda: s.send(b"x"))
time.sleep(0.05)
print("F. peer's port closed: send", first, "| then recv", err(lambda: s.recv(10)),
      "| recv again", err(lambda: s.recv(10)), "| send again", err(lambda: s.send(b"x")),
      "| readable", bool(select.select([s], [], [], 0.05)[0]))

# G. Dual stack: an IPv6 socket connected to a v4-mapped peer.
six = bound(0, socket.AF_INET6)
port6 = six.getsockname()[1]
c4 = client()
per6 = bound(port6, socket.AF_INET6)
mapped = ("::ffff:" + V4, c4.getsockname()[1])
print("G. v6 socket, connect to v4-mapped:", err(lambda: per6.connect(mapped)), end=" ")
c4.sendto(b"x", (V4, port6))
got = drain([six, per6])
print("| peer's datagram: shared", len(got[0]), "connected", len(got[1]),
      "| send", err(lambda: per6.send(b"x")), "| received", len(drain([c4])[0]))

# H. The shared socket sending to a peer another socket is connected to.
c5 = client()
per5 = bound(port)
per5.connect(c5.getsockname())
print("H. shared socket, sendto a connected socket's peer:", err(lambda: shared[0].sendto(b"x", c5.getsockname())),
      "| received", len(drain([c5])[0]))
