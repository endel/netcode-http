import socket, select, sys
def bound(port=0):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    s.bind(("127.0.0.1", port)); s.setblocking(False); return s
a = bound(); port = a.getsockname()[1]; listeners = [a] + [bound(port) for _ in range(7)]
clients = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(64)]
for c in clients: c.bind(("127.0.0.1", 0))
def drain(socks):
    got = [0] * len(socks)
    while True:
        r, _, _ = select.select(socks, [], [], 0.2)
        if not r: return got
        for s in r:
            s.recv(100); got[socks.index(s)] += 1
for c in clients: c.sendto(b"x", ("127.0.0.1", port))
print(sys.platform, "64 peers over 8 reuseport UDP sockets:", drain(listeners))
# a socket connected to one peer, beside the listeners
peer = clients[0].getsockname(); conn = bound(port); conn.connect(peer)
for _ in range(10): clients[0].sendto(b"x", ("127.0.0.1", port))
for _ in range(10): clients[1].sendto(b"x", ("127.0.0.1", port))
got = drain(listeners + [conn])
print("after connect(): connected socket got", got[-1], "of peer 0's 10; listeners got", sum(got[:-1]), got[:-1])
