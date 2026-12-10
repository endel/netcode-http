# Every core: the plan

Written 2026-12-02 from a session of measurements, for a session that
implements. Nothing here is implemented beyond "Where the code is now". The
prototypes and their results are in `bench/multicore/`; the numbers below
are from this Mac (M1 Pro, 8P+2E, busy desktop) and the Colima VM (8 vCPUs),
always with the load generator on the same machine. Single runs swing about
10%; orderings held across rounds.

The aim: `http.Server`'s `workers` serving HTTP/1.1 and HTTP/3 from every
core, competitive with Axum on Topcoat's benchmark (which is run on macOS),
with no workaround in the benchmark app.

## Sessions

One session does one group of steps, then stops and asks for a fresh one:

1. Steps 1 and 2.
2. Step 3.
3. Step 4.
4. Steps 5 and 6, and the full benchmark run.

Before stopping, a session updates "Where the code is now" and adds a line
to "Progress" saying what landed, what it measured and what it left open.
It does not start the next group, even with time to spare.

## Progress

- 2026-12-02: plan written. No step started.
- 2026-12-02, group 1 (steps 1 and 2). Landed: `event_loop.Pool` on top
  of `http1.Pool`, merged to quic-zig main and pushed (5e0d568); http
  pinned there and committed, `workers` with `tls`. Tests pass on
  macOS and Linux, quic-zig's whole suite and http's. Measured, macOS,
  HTTP/3 `/health`, 64 connections (`results/h3-real.txt`): one worker
  90k req/s at 10.5 µs of CPU per request (a plain server: 88k, 10.8);
  two 113k at 13.9; three 118k at 16.1, where the prototype's router and
  three workers did 115k at 19.2; six 103k and ten 94k with p99 5.8 and
  7.8 ms against 1.6 at two. oha is the limit past about 110k, as before.
  Left open:
  - http's commits are not pushed.
  - Too many workers still costs throughput and tail (step 5).
  - Nothing measured on Linux; there the tests can't tell the kernel's
    steering by connection id from the servers passing datagrams on.
  - `preferred_port` in a pool is untested.
  - One full macOS run of quic-zig's suite failed before any change of
    this session and not again in a dozen runs since; the test wasn't
    identified.
- 2026-12-02, group 2 (step 3). Landed: `Config.connected_sockets` in
  quic-zig, one commit (2dc247e) on branch `connected-sockets`, not
  merged, not pushed; http's pin not moved, and http needs no change.
  Tests pass on macOS and Linux, quic-zig's whole suite and http's
  against the branch (`--fork`). Measured, macOS, HTTP/3 `/health`, 64
  connections, the pinned build against the branch
  (`results/h3-connected.txt`): two workers 115k to 140k req/s, 13.5 to
  9.6 µs of CPU per request; three 118k to 146k, 16.3 to 11.4; six 112k
  to 135k; ten 101k to 111k. One worker is unchanged (no pool, no
  sockets). At a fixed 60k req/s p99 is level and CPU per request falls
  the same way. At full load p99 is higher with it (2.4 against 1.4 ms at
  two workers): oha has less of the machine left. Left open:
  - Merge, push and the pin: for the owner to say.
  - On Linux it is off unless asked for, and then needs dealing: a
    reuse_port group with connected sockets in it gave 54 of 64 new peers
    to its first socket (`results/udp3.txt`), and before 6.13 every
    datagram scans all of the port's sockets. Tested there, not measured.
  - One file descriptor a connection, and nothing raises the limit: past
    it, connections stay on the shared socket and the ring, with a
    warning. Not tested at the limit (EMFILE is reached by code only).
  - A new socket's strays, between its bind and its connect, are routed
    by connection id like anything else; no test holds that window open.
  - On kqueue a socket is read once a wake-up unless the datagram was
    full size; reading until empty cost 4-5% of CPU per request. Chosen on
    `/health` alone.
  - oha with `-q` saw "Remote is closing the connection" on a request or
    two in 9 runs of 49 on the branch, 2 of 49 on the pinned build. The
    server sends no GOAWAY outside a drain, so it is the client's own
    shutdown, but why more often with the branch was not found.
  - Too many workers still costs throughput and tail (step 5).
- 2026-12-02, group 3 (step 4). Landed: the shared ready queue in
  quic-zig, `http1.Pool`'s `balance = .shared`, one commit on branch
  `shared-queue`, not merged, not pushed; http's pin not moved, and http
  needs no change while `auto` doesn't pick it. Tests pass on macOS and
  Linux, quic-zig's whole suite and http's against the branch
  (`--fork`); the queue's own tests 150 times over on macOS and 100 on
  Linux. Measured with `bench/multicore/h1-pool`, the real pool, 64
  connections (`results/pool-shared-macos.txt`, `pool-shared-linux.txt`):
  - macOS, a 100k-iteration handler: p99 5.6 ms at 4 threads and 5.9 at
    10, where dealing gives 8.4 and 22.8 and the prototype 5.6 and 5.4;
    throughput level (17.5k and 26.3k req/s). At 20k iterations and 10
    threads, 3.5 ms against 10.7.
  - macOS, an empty handler: 102k req/s at 4 threads and 94k at 10,
    level with dealing, at 20.0 and 25.8 µs of CPU per request against
    17.2 and 20.2, and the prototype's 13.7 and 16.7.
  - Linux, the VM with oha in it: nothing to choose. Ahead at 4 threads
    and 20k iterations (p99 2.5 ms against 3.8 for a listener each),
    behind at 8 threads and 100k (27 ms against 15, dealing 32), where
    eight workers and the client share eight vCPUs.

  Left open:
  - Merge, push and the pin: for the owner to say. The branch is cut from
    main, as `connected-sockets` is; they touch different files.
  - `auto` doesn't pick it anywhere. That waits for step 6: http keeps a
    `Host` per worker on the connection's thread.
  - `event_loop.Pool` can't ask for it, so `workers` with `tls` stays a
    server per thread for HTTP/1.1. TLS over TCP on the queue works and
    is tested through `http1.Pool`.
  - The CPU an empty handler costs over the prototype (6 to 9 µs a
    request on macOS) wasn't profiled. The queue reports a socket once
    per change and is never re-armed, unlike the prototype's one-shot
    events; the two weren't measured against each other.
  - Handlers with `onHttpExchange` or `onRawOpen` have every request
    moved to a loop, so they gain nothing; WebSockets move at the
    upgrade. With loops beside the queue a pool runs twice the threads.
  - A connection that sends as fast as it is read gives its worker up
    after 16 rounds; untuned.
  - `Pool.drain` polls, and waits out a callback that is running.
  - The seat's lock and `pending` need seq_cst (a request was left
    unread about once in 100k on this Mac with less). Run on x86 since:
    see below.
  - No IOCP. Awake workers following load is step 5.
  - The abort seen once in a full Linux run didn't come back in 16 more.
- 2026-12-02, group 4 (steps 5 and 6, and the benchmark run), in the
  same session as group 3 at the owner's word. Landed, all unpushed:
  parking in the shared queue and `Balance.preferred` on quic-zig's
  `every-core` (which also joins steps 3 and 4), and `scheduler` on
  http's `every-core`. Tests pass on macOS and Linux: quic-zig's suite,
  the queue's tests 60 and 100 times over, http's suite against the
  branch. **The benchmark run settled nothing**: the Mac was at a load
  average of 17 to 29 from its desktop throughout (a terminal and a
  browser near a core each, screen recording), and Axum's own `plaintext`
  came out at 75k and 102k req/s in two runs against 140k the night
  before. What was run:
  - Topcoat, twice, the app built with `--fork` and otherwise as it is
    (`../topcoat/benchmarks/results/20261202-185050-standard` and
    `-190319-`). netcode-http passes `verify` (47 checks). Ahead of Axum
    in most scenarios of both runs and behind in others, with no scenario
    the same way round twice by a margin the noise doesn't cover.
  - Minimal responders (`results/pool-follow-macos.txt`,
    `pool-follow-linux.txt`), servers interleaved within a round. macOS,
    10 threads: the queue's p99 is 6.3 ms at 20k iterations and 14.9 at
    100k where dealing has 20.5 and 44.1, parked or not. Parking shows
    no gain there: an empty handler did 79k req/s with it and 89k
    without, at the same CPU per request; a quieter run earlier in the
    day had 91k for both at 2.19 cores against 2.55
    (`pool-follow-macos-earlier.txt`). Linux VM: a listener each is still
    ahead on empty handlers (306k against 247k at 8 threads) and at 100k
    iterations; the queue has the better tail at 8 threads and 20k (5.1
    ms against 9.9).

  Left open:
  - The benchmark run itself, on a quiet machine: Topcoat, the
    responders, HTTP/3, per-thread CPU. Nothing here says yet whether
    the light scenarios are level with Axum or whether parking earns its
    keep; `FOLLOW=0` on `h1-pool` is the comparison.
  - Step 5 for owned connections is not done. Dealing new connections
    to the awake workers only puts a burst of connections that arrives
    before its load (a benchmark's, a browser's) on one worker and
    leaves it there, since nothing moves a connection afterwards: it
    needs the handover the plan put off, or it is worse than dealing in
    turn. So too many workers still costs HTTP/3 throughput and tail.
  - `event_loop.Pool` still can't use the queue: with `tls`, HTTP/1.1
    stays a server per thread, and `scheduler` says so.
  - A parked-to-be worker stays on the queue until an event reaches it:
    one last request each on macOS, and on Linux, where epoll wakes the
    last waiter first, it may never leave, which costs nothing there.
  - Under `shared`, every WebSocket of an `http.Server` is on one
    thread. One loop was chosen so a route reaches every socket; more
    would need routes that reach across threads (`TODO/server.md`).
  - `Pendings` takes a lock per request now, with `loops` too.
  - Merge, push and http's pin: for the owner to say. http's
    `every-core` can't merge to main before the pin moves.
- 2026-12-02, x86_64 (the builder: Debian 12, kernel 6.1,
  2 vCPUs of one Skylake core, 3 GiB; test binaries cross-built on the
  Mac and copied, with the trees, to `/root/qz-every-core`, still there).
  The queue's tests pass 100 times over, http's 85 five times, quic-zig's
  other suites twice. That settles the open item of group 3: the queue
  had only run on arm64. Two hardware threads can't say anything of
  spreading over cores; the responders were run all the same, at one
  and two workers with oha beside them (`results/pool-builder-x86.txt`,
  the machine otherwise idle). Throughput is the same for the queue and
  a listener each within 2% in every row. At two workers the queue has
  the tail: p99 2.7 ms against 7.4 on empty handlers, 6.3 against 10.4
  at 20k iterations, 13.8 against 16.4 at 100k. The real pool is 20 to
  25% behind the bare responders on an empty handler, as on the Mac.
  Tokio's responder beside it (`results/pool-builder-x86-tokio.txt`):
  57k req/s on an empty handler against the pool's 45k, 24k against 21k
  at 20k iterations, level at 100k. That responder parses nothing, so
  it is the pool's own cost per request this shows, not Axum's: the
  comparison of servers is Topcoat's, not run there (no Rust toolchain
  on the machine).
  - `handover: streams and datagrams carry on across it, and the client
    moves to the new server's CIDs` times out there about one run in
    four, on quic-zig's main (5e0d568) as on both branches: not this
    work's, and not looked into. The build has no AES there (TLS on
    ChaCha20 in software), which may be all it is.
- 2026-12-02, Topcoat's benchmark on the builder
  (`results/topcoat-builder-x86/`): Axum + Maud against the netcode-http
  app on http's `every-core`, both built there, two workers each, oha on
  the same two hardware threads, the machine otherwise idle, one 10 s
  run a scenario; `verify` passes (47 checks). On Linux the app's
  default is a listener each, so this is not the shared queue.
  Requests per second, netcode-http over Axum: `api-list` 1.83,
  `api-detail` 1.61, `api-cart` 1.19, `orders` 1.15, `plaintext` 1.09,
  `detail` 0.94, `home` 0.92, `listing` 0.87, `about` 0.63 (18.5k
  against 29.4k). Requests per CPU-second, median over scenarios: 8.8k
  against 5.5k. p99 is higher than Axum's in six of nine (`about` 12.8
  ms against 4.9, `api-detail` 9.8 against 5.0), lower in `api-cart`
  and `api-list`. Peak memory 102 MiB against 58, on `orders`; idle
  14 against 55. Left open: `about`, behind Axum on the Mac too, and
  the HTML pages' tails; neither is about cores.
- 2026-12-02, why `about` was behind, and the tails (builder again).
  - Every HTML page cost an mmap and a munmap: the app's pages start
    with a 32 KiB buffer from `ctx.arena`, a kept request's arena was
    cut back to 8 KiB, and past smp_allocator's classes an allocation is
    a mapping of its own (`strace -c`: one of each a request on
    `/about`, none on `/health`). Fixed in http, 9f9aa72 on
    `every-core`: `Pendings` keeps what a request used, up to 512 KiB
    each and 8 MiB a pool. The app is unchanged.
  - Topcoat again with it (`results/topcoat-builder-x86-fixed/`),
    netcode-http over Axum in requests per second: `orders` 2.32,
    `home` 1.98, `api-list` 1.89, `detail` 1.86, `listing` 1.71,
    `api-detail` 1.44, `about` 1.38, `api-cart` 1.21, `plaintext` 1.07.
    Ahead in all nine; before the fix, in five. `orders` peaks at 145
    MiB now against 102, and Axum's 58.
  - The p99 that is left is the scheduler's. With a listener each, p99
    is above Axum's on `about` (8.9 ms against 4.2) and `api-detail`
    (9.5 against 4.4). The same app with `.scheduler = .shared` patched
    in (`results/topcoat-builder-x86-shared/`; the patch was for the run
    only): p99 under Axum's in all nine (`about` 3.2, `api-detail` 3.0,
    `plaintext` 2.1 against 3.0, `orders` 41 against 88), requests per
    second within 7% of the listener each either way. Three rounds of
    oha on `/about` alone agree: 2.5 ms against 8.9.
  - So on this machine the queue is the better default on Linux too.
    It is one core's two threads with the client on them; the 8-vCPU VM
    had the queue 15 to 20% behind on empty handlers. Which of the two
    a real multi-core Linux machine looks like is the open question
    before `Balance.preferred` changes there.
- 2026-12-02, the Mac, quiet enough: load average 5 before each run (a
  system service, `ANECompilerService`, on one core throughout, and the
  terminal on half of one), against 17 to 29 for the run that was
  spoiled. Both `every-core` branches at f06328c and a4b0c63.
  - Topcoat (`results/topcoat-macos/`), ten threads, the shared queue
    as the app's default here; `verify` passes. The client is the limit
    near 137k requests a second, where `plaintext`, `about` and the API
    routes of all three apps sit level. Below it, netcode-http against
    Axum + Maud: `home` 110k against 114k, `listing` 85k against 86k,
    `detail` 102k against 109k, `orders` 28.4k against 19.6k. It does
    that on fewer cores: 2.4 to 3.0 where Axum uses 2.7 to 5.6 (`orders`
    4.9 against 6.8), 46k requests per CPU-second against 32k. p99 is
    under 1 ms on every page but `orders` (0.80 `home`, 0.97 `listing`,
    0.85 `detail`, against Axum's 1.07, 2.21, 1.40); `orders` 13.7 ms
    against 12.0. Startup read 1089 ms once, not looked into.
  - The responders (`results/pool-macos-quiet.txt`). Heavy handlers:
    the queue's p99 at ten threads is 2.1 ms against the dealt loops'
    6.7 (20k iterations) and 3.2 against 6.5 (100k), throughput within
    2%; parking changes nothing there. Empty handlers: the pool is 20 to
    25% under bare libxev and Tokio whichever way it balances (110k
    against 144k at four threads), so that gap is `http1`'s per request,
    not the queue's; the queue costs 17% more CPU per request than
    dealing at four threads (45k against 54k a CPU-second). Without
    parking, ten threads on empty handlers spend 3.65 cores for 96k;
    with it, 2.54 for 109k.
- 2026-12-02, whether parking holds the HTML pages back on the Mac: no.
  `/products/1` at 64 connections, four interleaved rounds, load 6 to
  12: Axum 90k on 3.9 cores, the queue 92k on 2.65, loops 90k on 2.5,
  the queue with every worker awake 87k on 3.05, `busy_percent` 40 and
  25 no better (86k, 85k). 256 connections give the same 84 to 89k for
  all, 16 give 71 to 79k. So about 90k of a 32 KiB page is what this
  machine's loopback and oha carry, and the 7% behind Axum in the
  Topcoat run was the order of its runs. The lead that is there is in
  cores, and in p99 (1.05 ms against 2.46).
- 2026-12-02, `http1`'s cost per request beside the bare responders.
  A profile on the Mac has parsing and dispatch at about 3% of the CPU
  time, the rest in system calls, and `strace -c` on the builder counted
  them: two `sendto` a request where libxev and Tokio make one,
  `HttpRequest.respond` writing head and body apart. One `sendmsg` now
  (quic-zig `every-core`). Builder, two threads, three rounds, requests
  a second: a listener each 44k to 54k, the queue 42k to 56k, libxev 58k,
  Tokio 55k. Mac, four threads: dealt 109k to 137k, the queue 107k to
  133k, libxev and Tokio 143k; requests per CPU-second 55k to 77k dealt
  and 45k to 63k on the queue. http's own path already made one send
  (`strace` on `/health`), so Topcoat's numbers don't move with this.
  What the queue still adds on Linux is an `epoll_pwait` a request, one
  event a wait.
- 2026-12-02, `orders` and its memory (builder).
  - Topcoat's peak memory on Linux is the process's PSS once for each of
    its threads: its sampler takes every task whose parent is in the
    tree, and reads `smaps_rollup` for each. The 145 MiB was 47, three
    threads; Axum's 58 is 19, three threads too. The ratio between apps
    with as many threads holds, the figures don't. Not ours to fix; the
    Mac's figures are RSS and right.
  - Of our 47 MiB, about 30 were send buffers: a connection kept two of
    the page's size, `pending` and `active` trading places at each send.
    One now (quic-zig b91f40b): 52 MiB to 35 at the same 2.8k requests
    a second, p99 48 ms. Against Axum's 19, what is left is the arenas'
    budget (8 MiB a worker, the price of no mmap a request) and one
    buffer a connection for what the kernel didn't take at once.
- 2026-12-02, exploring with the Mac near idle (load 3 to 13, said
  each time).
  - Linux in the 8-CPU VM, after the one send: the pool level with
    libxev on empty handlers (485k and 456k a listener each, 472k and
    456k the queue, at four and eight threads), where the queue was 15
    to 20% behind before. The queue's cost is CPU, 139k to 153k
    requests a CPU-second against 150k to 181k. Heavy handlers at four
    threads: p99 0.99 ms against 2.24. So nothing in throughput speaks
    against `shared` as Linux's default any more; a machine of real
    cores is still to say so.
  - Several events a wait: the prototypes measured it (`linux-shared.txt`,
    `shared.txt`): 9% at four threads on empty handlers, and heavy
    handlers' p99 from 2.2 ms to 5.7 at ten. Not taken.
  - The Mac's ceiling of about 137k is the machine's loopback, not oha:
    two and four generators at once give the same total.
  - With two generators, Axum passed the app on 32 KiB pages (103k
    against 93k) while the app did 104k with three threads. Not parking
    as such (off: 84k), not wake latency to be spun away (a worker
    polling up to 200 us before sleeping changed nothing): too many
    awake. `busy_percent` 60 kept about five for three cores of work.
    At 85 (macOS only, quic-zig `every-core`): `/products/1` 90k to 95k
    and 101k at 95, `/health` 127k to 139k, the listing 82k to 87k,
    fewer cores each time; the responder on empty handlers 133k to 142k
    and 62k to 84k a CPU-second, heavy handlers unchanged. In the VM 85
    is 2 to 5% worse on empty handlers and in the heavy p99, so Linux
    stays at 60.
- 2026-12-02, Topcoat on the Mac with all of it in
  (`results/topcoat-macos-2/`; quic-zig 5efffa1, http a4b0c63), load
  average 2.8 at the start: netcode-http ahead of Axum + Maud in all
  nine in requests a second (`orders` 1.65, `listing` 1.21, `detail`
  1.13, `plaintext` 1.10, the rest 1.02 to 1.08), in p99 in all nine
  (`listing` 1.17 ms against 2.85, `detail` 1.13 against 2.36, `orders`
  10.9 against 14.2), on fewer cores in all nine (1.8 to 2.8, `orders`
  4.4, against 2.5 to 4.9 and 5.9) and in peak memory (28 MiB against
  35). 49k requests a CPU-second against 31k. `verify` passes. Startup
  read 581 ms beside Axum's 620 and Topcoat's 433: the runner's first
  launch of a fresh binary here, not the server (22 ms on the builder).
  The shared-queue tests 100 runs of 100 on macOS and in the Linux VM,
  http's suite 40 of 40 on macOS.

## Where the code is now

quic-zig main is pushed and http's main is pinned to it. Steps 3 to 5
are on quic-zig's branch `every-core`, unpushed, and step 6 on http's
branch of the same name, which needs it; http's own commits are local.

- **quic-zig**, branch `every-core` at 8c561cc, worktree
  `../quic-zig/.claude/worktrees/every-core`: `shared-queue` with
  `connected-sockets` merged in, and on top of them:
  - The shared queue parks the workers the load doesn't need
    (`Options.follow_load`, `Pool.awake`): every 10 ms, as many stay as
    would be 60% busy with the last window's work, and one more; more at
    once, fewer one at a time after five windows. One parked worker has
    the watch for when the awake are held by handlers, and dozes when a
    window had no work.
  - `Balance.preferred`: the queue on macOS, `auto` on Linux.
  - A WebSocket upgrade goes to the pool's loops whatever the worker's
    handlers take.
- **http**, branch `every-core` at 1a53664: `Options.scheduler` (`auto`,
  `loops`, `shared`) for plain HTTP/1.1 under `workers`; a queue worker's
  handlers take no WebSocket, and a router with WebSocket routes gets one
  loop beside the queue for them; `Pendings` is locked, a request's state
  going back to the worker it came from. At 9f9aa72 it also keeps a
  request's arena as large as the request needed, within a budget. Builds with
  `--fork=../quic-zig/.claude/worktrees/every-core` only; main is
  unchanged and builds against its pin.
- **quic-zig**, branch `shared-queue` at ed2fa01, worktree
  `../quic-zig/.claude/worktrees/shared-queue`, cut from main:
  - `http1.Pool` with `balance = .shared` (`src/http1/shared.zig`,
    `queue.zig`): one kqueue or epoll that every worker waits on,
    edge-triggered and never re-armed, one event a wake-up. A `Seat` per
    connection (lock, deadline, mailbox) says which worker has it; a
    worker that can't have it leaves what it wanted in the seat's
    `pending` and the holder sees to it. Each worker has a `Server` of
    its own as its view (handlers, config, deferred work), which a
    connection is attached to for as long as that worker serves it.
  - On the queue: `onHttpRequest`, `onHttpHead` and its answers,
    static files, TLS over TCP, timeouts (a sweep every 500 ms while any
    is set), blocked writes, drain. `Exchange.mailbox` is the
    connection's own there, a post run by whichever worker takes it.
  - Off it: a WebSocket upgrade, and every request of handlers with
    `onHttpExchange` or `onRawOpen`, go with their connection, the
    request unread, to a server on a loop (`Server.give`):
    `Options.loops` of them beside the queue, as many as workers unless
    said. `Pool.count` is workers and loops, the workers first
    (`Pool.queued`).
  - `auto` doesn't pick it, so http, which takes the default, is
    unchanged. `event_loop.Pool` (the pool under `tls`) has no way to ask
    for it yet. Not on Windows.
  - To build http against it: `zig build --fork=<that worktree>`.
- **quic-zig**, branch `connected-sockets` at 2dc247e, worktree
  `../quic-zig/.claude/worktrees/connected-sockets`, cut from main:
  - `Config.connected_sockets` (`src/conn_socket.zig`, and `event_loop`):
    once a connection's handshake is done and its path validated, a
    socket bound to the port and connected to the peer, on its server's
    loop; its packets leave on it (`SendBatch` carries a socket per
    packet). Everything read from it is routed by connection id. It
    follows a peer's move once the new path is validated, and closes with
    the connection or its handover. `Pool` turns it on where it deals
    (not Linux) and refuses it with the kernel's balancing
    (`ConnectedSocketsNeedDealing`).
  - To build http against it: `zig build --fork=<that worktree>`.
- **quic-zig**, main at 5e0d568 (the `http1-pool` branch, merged; its
  worktree `../quic-zig/.claude/worktrees/http1-pool` is still there):
  - 0d5c4e4 `http1.Pool` (a server per thread; Linux binds a listener each
    under SO_REUSEPORT, elsewhere one server accepts and deals fds
    round-robin), `Server.share`, `ListenOptions.listen`.
  - `event_loop.Pool` (`src/pool.zig`, the commit after it): a QUIC server per thread,
    a QUIC-LB id each (the last byte of the server id), shared reset,
    retry and ticket keys, an id range each. `Config.deal_new` offers
    every new connection's datagrams; off Linux the pool deals them by a
    hash of the peer's address and port, each server keeping its share.
    Between loops, a byte ring per pair of servers, made on first use,
    and one wake-up per burst (`Inbox`). The HTTP/1.1 listener is a
    listener each on Linux, else dealt (`Config.http1_listen`). On Linux
    the reuse_port group is also steered by connection id
    (`quic_lb.steerReuseportGroup`). A drain stops no server until all
    have drained.
- **http**, this working tree: `Options.workers` (default 1, 0 is one per
  core), over `http1.Pool`, or with `tls` over `event_loop.Pool`, a `Host`
  per worker either way; tests, README, CHANGELOG, `TODO/server.md`.
  Committed, pinned at quic-zig 5e0d568; passes on macOS and Linux.
- **topcoat**, `../topcoat/benchmarks/apps/netcode-http` (untracked there):
  uses `workers`; `app.toml` builds with a plain `zig build -Drelease`.
- **bench/multicore/** here: the prototypes (see its files below),
  `h3-server`, the real `http.Server`, and `h1-pool`, the real
  `http1.Pool`.

## What was measured

### HTTP/1.1

1. **Loop per core spreads light load too thin.** Topcoat `plaintext`, 64
   connections: netcode-http does 138k req/s at 2 loops and 123k at 10;
   Axum is flat near 131k from 3 workers up. At 1 and 2 threads we beat
   Axum by 9-14%. The minimal responders show the same without our HTTP
   code (`results/mac.txt`, `results/plaintext-by-threads.txt`).
2. **Loop per core has long tails on macOS when the client shares the
   cores.** 45 µs of work per request, 10 threads: p99 10 ms for libxev
   loops, 3 ms for Tokio work-stealing, same throughput. Tokio with a
   runtime per core has our tail, so it is the scheduler, not libxev.
3. **No fixed loop count fixes both**, spinning before sleeping makes it
   worse, and taking several ready connections per wake-up brings the tail
   back.
4. **A shared ready queue fixes the tail.** Every connection registered
   once on one kqueue with `EV_DISPATCH` (epoll: `EPOLLONESHOT`), workers
   blocking on it and taking one ready connection at a time. macOS wakes
   the waiters in turn, so with all ten waiting, light load is thin again
   (114k); parking the threads the last 10 ms of work did not need brings
   it to 126k. 10 threads, macOS (`results/shared.txt`,
   `results/elastic.txt`):

   | design | light req/s | medium req/s | medium p99 | heavy req/s | heavy p99 |
   |---|---|---|---|---|---|
   | libxev, loop per core | 121,755 | 77,911 | 10.4 ms | 28,595 | 15.1 ms |
   | Tokio work-stealing | 133,178 | 71,741 | 3.3 ms | 26,910 | 6.3 ms |
   | shared queue, all waiting | 114,027 | 67,333 | 3.7 ms | 26,612 | 6.0 ms |
   | shared queue, threads follow load | 126,135 | 79,068 | 2.8 ms | 28,521 | 5.3 ms |

5. **On Linux the shared queue is level on throughput, better on tails at
   8 threads, and costs 20-50% more CPU on light requests** (the re-arm
   syscall): 3.15 cores against 2.51 for the same load
   (`results/linux-shared.txt`). Loop per core with SO_REUSEPORT is
   already ahead of Tokio there (431k against 279k light requests at 4
   threads).

### HTTP/3

6. **One loop already beats quinn + h3.** `/health`, 64 connections,
   macOS: 87k req/s at 10.7 µs of CPU per request, against quinn's best of
   72k (2 threads); quinn gets slower with more threads
   (`results/h3pool.txt`).
7. **A router plus workers, built from today's hooks, reaches 111k** and
   then the load generator is the limit (oha was on 3.8 cores). More
   workers than needed raise p99 (1.3 ms at one, 6.6 ms at six): the same
   thin-spreading as HTTP/1.1. The router's loop was at 55% of a core, so
   routing every packet through one thread tops out near 200k req/s
   (extrapolated).
8. **macOS gives every UDP peer to the socket bound last.** Linux hashes
   by 4-tuple. Checked with sockets closed and bound later (`udp2.py`).
9. **A connected UDP socket takes its peer's packets on both systems, and
   is not slower**: UDP echo on one loop, 64 peers, 155-200k round trips/s
   with a connected socket per peer against 130-145k on one shared socket.
   Between `bind` and `connect` such a socket is the last bound and
   receives other peers' packets.

## Decisions

- **One pool, two schedulers.** The pool (threads, per-worker state,
  drain) and dealing are common to HTTP/1.1 and HTTP/3. The shared ready
  queue is HTTP/1.1 only: a QUIC connection has timers, streams and a
  table entry on its owner, so it stays owned by one worker.
- **Defaults by system.** HTTP/1.1: shared queue on macOS, loop per core
  under SO_REUSEPORT on Linux, the other selectable. HTTP/3: owned
  connections on both.
- **The number of awake workers follows load**, for both protocols.
- **Handler contract:** a handler may run on any worker thread; state it
  keeps between requests is per worker or its own to lock. Both schedulers
  satisfy that, and loop per core keeps it true trivially.
- **Transport stays in quic-zig.** http only passes `workers` through.

## The work, in order

Each step lands with tests, on macOS and Linux
(`-Dtarget=aarch64-linux-musl`, run in the VM: it is 3 GiB and shared, so
build on the Mac).

### 1. Land what exists (quic-zig, then http)

- Done: the pool tests and the whole suite on Linux.
- Done: `http1-pool` merged and pushed, http's pin moved, `--fork` gone
  from the Topcoat app's `app.toml`.

### 2. A QUIC worker pool (quic-zig `event_loop`, new file beside it)

Done, as "Where the code is now" says. The prototype's stall was not
reproduced: the variant that stalled wasn't in `h3-pool`. The wake is
batched another way, with an `idle` flag the giver reads after its push
and the taker sets before a last look, and a three-thread test that sleeps
the taker between bursts. A giver that decides from the ring's emptiness
before it pushes loses the wake-up when the taker empties the ring in
between, which is the likely cause.

What `SteerWorker`/`SteerRouter` do in the tests, exported:
`h3-pool` (below) was the shape, minus its shortcuts.

- A server per worker, a QUIC-LB server id each, shared reset key and
  retry token key, an id range each (`id_base`).
- New connections dealt **by peer address**, not in turn: two datagrams of
  one handshake sent to different workers time the connection out.
- A dealing hook for a server that is not draining. The prototype drains
  the receiving server to get `new_while_draining`; the real one needs
  "offer every new connection", and lets the receiving server keep some.
- The inbox between loops: an SPSC ring and an `xev.Async`. Waking only
  when the ring was empty stalled the workers in the prototype and the
  cause was not found; waking per packet works. Find it or batch the wake
  another way before relying on it. `http1.Server`'s `Inbox` has the same
  shape and wakes on every push.
- Linux: SO_REUSEPORT spreads peers, so dealing is only for migrated peers
  (already there). macOS: everything arrives on the last-bound socket.
- http: `workers` with `tls` stops returning `TlsWorkersUnsupported`;
  HTTP/1.1 over TLS on the same port goes through the HTTP/1.1 pool.

### 3. Connected sockets (quic-zig)

Done, as "Where the code is now" says; `udp3.py` is the prototype it
started with. What that changed below: a socket's strays are not
forwarded specially, they are routed by connection id like every
datagram; the socket is opened after the handshake, not at ownership, so
a handshake still goes through the dealer and the ring; and macOS wants
sends on it without an address (EISCONN) and refuses a second socket
connected to the same peer (EADDRINUSE), so a connection handed to
another server drops its socket first.

Removes the router from the packet path on macOS, and the per-packet copy.

- Once a worker owns a connection: a socket bound to the port with
  SO_REUSEPORT, connected to the peer, on that worker's loop. Sends go
  through it.
- What it receives between `bind` and `connect` belongs to others: read
  and forward it as a foreign datagram. On macOS it must not remain the
  last-bound unconnected socket; the test showed a connected one no longer
  takes other peers.
- A peer that changes address arrives on the shared socket again:
  steering by CID takes it to its owner, which reconnects the socket.
- File descriptors: one per connection; say so where `max_connections` is
  documented.
- Not verified at all inside quic-zig: this step starts with a prototype.

### 4. The shared ready queue for HTTP/1.1 (quic-zig `http1`)

Done on branch `shared-queue`: see "Progress". What differs from the
notes below: events are edge-triggered and never re-armed, deadlines are
per connection and fired by a worker under its lock rather than by
shutting sockets down, and a WebSocket's connection moves before the
upgrade is answered, not after.

`bench/multicore/responder/src/shared.zig` is the mechanism, with none of
a server's duties.

- `conn.zig` and `websocket.zig` have no libxev in them; `socket.zig`,
  `timers.zig` and `server.zig` hold all of it. The queue is a second
  backend behind `socket.zig`'s interface, on kqueue and epoll directly:
  libxev's loop is single-threaded and the fork rule (every change an
  upstream PR) rules out teaching it this.
- One ready connection per wake-up. Re-arm rides the next `kevent` call
  on kqueue; on epoll it is a syscall.
- Decide per-server state first: handlers, config, allocator, connection
  list and counters are read per connection today. Shared and read-only
  where they can be, per worker (looked up by the running thread) where
  not.
- Timeouts: none in the prototype. One sweeper over last-activity stamps
  that shuts down expired sockets is the cheap way; they then surface as
  EOF on a worker.
- A write that would block: wait for writability on the same queue, any
  worker continues it.
- WebSockets: after the upgrade, hand the socket to a worker's own loop,
  as `Server.adopt` does today.
- Start with plain HTTP/1.1. TLS over TCP after, on the same queue.
- Drain: stop accepting, let requests in flight finish, close idle ones.

### 5. Awake workers follow load (quic-zig, both pools)

Done for the shared queue; not for owned connections, and "Progress"
says why.

- Prototype: every 10 ms, workers needed = 1 + busy time / (window × 60%);
  grow at once, shrink by one after five windows below. Untuned: on Linux
  at 4 threads one heavy run was worse with it (8.3 ms against 6.8).
- Shared queue: park the surplus threads; nothing moves.
- Owned connections (HTTP/3, and HTTP/1.1 loop per core): deal new
  connections to the awake workers only. Moving existing ones
  (`Session.handOver`, the WebSocket handover) is a later step, only if
  the numbers ask for it.

### 6. http

Done on http's `every-core` for plain HTTP/1.1; see "Progress" for what
`tls` still lacks.

http owns no transport here: it passes `workers` to quic-zig's pools and
adapts its own per-loop state. That state is the part to get right:

- A `Host` per worker (its sockets and `Pendings`), as `startPool` does
  for HTTP/1.1 today, and the same for `http.quic.Host` under the QUIC
  pool. With the shared queue a request runs on whichever worker took it,
  so the host is found by the running thread, not kept on the connection.
- `ctx.onLoop` and blocking scopes: "the loop" becomes the worker that
  runs the request. Check what they assume.
- `workers` documented with the handler contract; `tls` allowed.
- WebSocket routes reaching sockets on other workers (`TODO/server.md`).
- Remove the notes in `TODO/server.md` this replaces.

## Benchmarks to run again, on the real implementation

No `--fork`, no knobs in the app, defaults only.

- **Topcoat:** `cd ../topcoat && PATH=$PWD/.bench-tools/bin:$PATH
  RUSTUP_TOOLCHAIN=1.99.0 ./target/release/bench-web run --only
  axum-maud,topcoat,netcode-http`, then `bench-web verify --only
  netcode-http`. Last run (loop per core, 10 loops): ahead on `listing`
  and `orders`, 8-16% behind on the light scenarios, p99 31 ms on `orders`
  against 10-13 and 5.8 ms on `listing` against 2.5. Expect the light
  scenarios level with Axum and those two tails under Axum's.
- **Minimal responders:** `bench/multicore/run.py` (libxev loops, Tokio
  work-stealing and per-core, the shared-queue prototype), macOS and the
  VM. The real pool should match the prototype's rows. `pool-deal`,
  `pool-kernel` and `pool-shared` are the real pool's.
- **HTTP/3:** `bench/multicore/h3.py` with `OHA_H3` naming an oha built
  with `--features http3`. oha is the limit above about 110k req/s here;
  a second machine or a lighter client is needed to see a ceiling.
- **Per-thread CPU and "Cores busy"** in each, to see the awake count
  track the load.

## Not known yet

- Connected sockets on Linux, measured; and anywhere at thousands of
  connections or at the descriptor limit.
- HTTP/3 on Linux: the tests pass there; nothing was measured.
- Server ceilings for HTTP/3: every multi-worker number was client-bound.
- quinn at anything but its defaults.
- Whether the shared queue should be Linux's default for apps with heavy
  handlers; measured only in a saturated VM.
- Windows: dealing accepted sockets is untested, the shared queue has no
  IOCP design.

## bench/multicore

- `responder/`: `main.zig` libxev loop per thread with an acceptor
  dealing; `shared.zig` the shared queue (`BATCH`, `BATON`, `ELASTIC`,
  `UTIL`); `udpecho.zig` shared against connected UDP sockets.
- `tokio/`: the same responder, `MODE=mt` or `ct`.
- `h3-quinn/`: `/health` on quinn + h3.
- `h3-pool/`: the router-and-workers HTTP/3 prototype `results/h3pool.txt`
  was measured on. Removed once `event_loop.Pool` did its work: in git
  up to 4e358e6. `h3-server/` is what an app writes now.
- `h1-pool/`: the responders' request on quic-zig's `http1.Pool`,
  `BALANCE` one of its (`pool-deal`, `pool-kernel`, `pool-shared` in
  `run.py`; `pool-shared-all` is `FOLLOW=0`, no worker parked). Build
  with `-Drelease --fork=<the every-core worktree>` until http's pin
  has it.
- `h3-server/`: `/health` on `http.Server` with `workers` and `tls`,
  `http` in `h3.py` (`BIN=label=path` adds other builds of it, `Q` fixes
  the request rate). Build both with `-Drelease`: without it they are
  debug builds, five times slower.
- `run.py`, `apps.py` (the two Topcoat apps by thread count), `h3.py`,
  `udp.py`, `udp2.py`, `udp3.py` (what a connected socket beside the
  port's shared ones does); `results/` holds the tables quoted here.
- Per request work in the responders: `WORK=0` light, `20000` about 45 µs,
  `100000` about 220 µs.
