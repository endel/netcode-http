# Handlers that may block

A handler runs on its event loop's thread, so a database call stalls every
request on that loop, and in the embedded case, the game too. `ctx.offload`
works, but per call: the function it runs can't touch `ctx`, and `before`
middleware (auth that looks a token up) still runs on the loop.

## What std.Io gives us, Zig 0.17.1

Checked 2026-11-08 with spikes, not just by reading the source.

- `std.Io.Threaded` works. From a thread it doesn't own, which is what
  quic-zig's loop is to it:
  - 200 handlers blocking 50 ms each on a TCP round trip took 109 ms in all.
  - `concurrent_limit = 16` turned 34 of 50 simultaneous requests away with
    `ConcurrencyUnavailable`.
  - A handler blocked in a socket read was canceled in 1.3 ms. Threaded
    interrupts the syscall with a signal.
- `std.Io.Evented` doesn't compile on any OS. Uring (Linux) and Dispatch
  (macOS) match on `Operation.net_accept`, which no longer exists. Kqueue
  (BSD) fills `VTable` fields that were renamed. Behind that, Uring has no
  TCP listen, accept, connect or lookup, `net_read` and `net_send` return a
  TODO `NetworkDown`, and `net_write` panics. Dispatch panics on all four.
  Others report the same, and zlay moved back to Threaded.
- zio (github.com/lalinsky/zio, MIT) implements `std.Io` with stackful
  coroutines on io_uring/epoll/kqueue/IOCP: TCP, UDP, DNS, cancellation and
  timeouts. v0.20 (2026-11) is tagged for 0.17. A thread it doesn't own may
  spawn into it, await and cancel (phase 6).
- Zig master (0.18.0-dev.1452, 2026-12-04), read not built: Uring and
  Dispatch still answer `netListenIp` and `netConnectIp` with `NetworkDown`.

So: take whatever `std.Io` the app hands us. Threaded now. zio, or a working
Evented, later: the app passes a different `io` and handlers don't change.

## Gotchas

- Never `io.async` from the loop. When Threaded is out of threads, `async`
  runs the task on the caller (`Threaded.zig`, `fn async`): the loop. Only
  `concurrent` refuses instead.
- A task that posts its answer isn't done. After the handler returns,
  Threaded's worker still touches its future, so the request can't be
  freed on the answer's post: it waits for the reaper's await or cancel.
- `std.Io.Reader`/`Writer` turn `error.Canceled` into `ReadFailed` and
  `WriteFailed`. Whatever cancels a handler has to remember it did, not
  read it off the handler's error, or a deadline answers 500, not 504.
- Threaded is a thread per request in flight, kept in its pool afterwards.
  `concurrent_limit` is both the backpressure and the memory cap.
- Fibers on `std.Io.fiber` (phase 7's spike):
  - Never let `contextSwitch` inline. Its asm lists x30 as clobbered and Zig
    passes that on (`~{x30}` in the IR), but LLVM kept the fiber's pointer
    live in x30 across it on aarch64, and the fiber switched to overwrites
    x30: the loop came back to a wild pointer, in optimized builds only.
    Behind one `noinline` function nothing is live after the asm and the
    epilogue reloads x30. std's own backends inline it, so they'd hit this.
  - A fiber's first frame needs fp and lr zeroed, or anything that walks the
    stack from a fiber segfaults: the debug allocator does on every alloc.
  - libxev reports a canceled timer as a result (`.cancel`), not an error:
    a canceled sleep has to ask the fiber why it woke.
  - libxev's backends disagree on cancel. kqueue and io_uring call the
    canceled operation back with `error.Canceled`. epoll drops a canceled
    fd operation and never calls it back (`stop_completion`), so its waiter
    has to be woken from the cancel's own callback. io_uring removes a
    timer with `timer_remove`, not `cancel`. An upstream PR making epoll
    call back would retire the first.
  - Docker's default seccomp refuses io_uring (`PermissionDenied` at
    `Loop.init`): epoll there.
- Evented backends keep per-thread state. Uring's `concurrent` reads
  `Thread.current()`, which is null on a thread it doesn't own. Spawning
  into one from quic-zig's loop needs a queue and a wakeup of our own.

## Phases

1. **In:** `Scope.blocking(io)`. Its routes' handlers run as `io` tasks.
   Their answers come back through the loop's Mailbox. A refusal is 503.
   `ctx.io` is the scope's `io`, or `std.Io.failing` on the loop, so I/O
   there errors instead of stalling. `testing.Client` takes answers made
   off the loop too.
2. **In:** a handler whose client left is canceled, and a scope's
   `deadline` cancels one and answers 504. Each request is a `Future`
   collected by a reaper thread per router and `Io` (`src/serve/reaper.zig`),
   since `Future.cancel` waits for the task. Who acts first (the handler
   returning, the deadline, the client leaving) is one atomic state. Each
   request owes the loop two posts: its task's `done` and the reaper's
   `reaped`, which frees it. Left over:
   - quic-zig's HTTP/1.1 never reports a client gone mid-exchange. In the
     `.exchange` phase, end of input (FIN or reset alike, `onSocketEof`)
     only clears keep-alive: it's taken as a half-close that still wants
     its answer. But a client that leaves while it waits (a closed tab,
     curl ^C) sends a FIN, so the fix is to read end of input there as
     gone, as Go's net/http and nginx (499) do, with an opt-out for
     clients that half-close on purpose. Until then `http.Server`, HTTP/1.1
     only, never cancels for a client leaving. HTTP/3 not checked.
   - A handler that never reaches a cancelation point holds the reaper
     while it's canceled: other deadlines and frees wait, answers don't.
     A reaper handing slow cancels to helper threads would fix it.
   - The reaper is a `std.Thread`, calling `Future.cancel` from outside the
     `Io`. Fine for Threaded. Whether zio allows that is part of phase 6.
   - One reaper per router and `Io` means a thread started while routes
     are registered, `Io`s matched by vtable and userdata, and `addAll`
     rehoming routes. An app-owned `http.Blocking.init(io)` passed to
     `blocking(&b, ...)` would drop all three. Worth it by phase 6.
3. **In,** as `around` middleware, which runs where the handler does: on
   the task in a blocking scope, so auth can query. `before` stays on the
   loop at the head, where it can refuse before the body is read.
4. **In:** `ctx.onLoop(func, args)` runs `func` on the loop and waits for
   it, so a blocking handler reaches game state without locks. It calls
   the Mailbox's `expect` off the loop (`Call.loop` says why it's safe).
   A quic-zig `Mailbox.expectWhileOwed`, an atomic add asserting something
   is owed, would make that the Mailbox's promise.
5. **In:** `Pool` and `ctx.offload` are gone. A blocking scope's
   `max_running` and `max_waiting` take the pool's threads and queue, and
   a handler may return an `http.Reply`. netcode still uses them
   (`src/wasm/routes.zig`, `src/wasm/upload.zig`), so before it bumps its
   http pin past this, those routes move to blocking scopes
   (`netcode.md`).
6. **Spiked, 2026-12-08:** zio v0.20.1 as the `io`, nothing else changed.
   quic-zig's loop thread spawns into it with `io.concurrent`, and the
   reaper, a plain `std.Thread`, awaits and cancels: no queue or wakeup of
   ours needed. 12 of the 13 tests in `blocking_test.zig` pass on it. The
   13th wants a 503 from `concurrent_limit`, which zio doesn't have: it
   takes every task, so a scope's `max_running` is the only limit there.
   Left: Linux (io_uring), and its 8 MiB reserved / 256 KiB committed stack
   per handler under load.
7. **Spiked, 2026-12-08:** handlers as fibers on the loop thread, on a
   `std.Io` of ours over libxev (~900 lines). It passes on kqueue (macOS),
   epoll and io_uring (aarch64 Linux), and on x86_64 Linux with epoll
   under emulation. Of the vtable's
   106 functions, 19 are native (tasks, groups, cancelation, futex, sleep,
   TCP connect/accept/read/write), 23 are called where they are, and one
   comptime wrapper sends the other 64 to a pool thread against a
   `std.Io.Threaded` while the fiber parks. Reads and writes try the
   syscall first and ask the loop only on `EAGAIN`.

   Not a drop-in for `blocking(io)`: it spawns, awaits and cancels on the
   loop thread only, so the host needs a path with no reaper and no
   Mailbox, and quic-zig has to run the ready fibers each turn of its loop
   (an ask of quic-zig, not ours to build). Not done: batches (so no
   `operateTimeout`), guard pages, a fiber that burns CPU stalling
   the loop.

Measured on the Mac at load 5, lowest of 5 rotated runs, one harness on
all three (a foreign thread spawning handlers that make a TCP round trip
to a backend 50 ms slow):

| | Threaded | zio | ours on libxev |
|---|---|---|---|
| Loop thread's time to spawn 200 handlers | 3.1 ms | 0.7 ms | 0.3 ms |
| An empty task, spawned and awaited (CPU) | 31 µs | 0.30 µs | 0.06 µs |
| CPU for 200 handlers blocked 50 ms | 30 ms | 24 ms | 20 ms |
| Round trips/s, 64 handlers, no delay | 85,500 | 86,000 | 95,400 |
| Canceling a handler blocked in a read | 0.07 ms | 0.05 ms | 0.05 ms |

The round trips include the backend's own CPU, the same in all three, so
the gap between them is understated. Threaded's spawn cost is threads
starting; it keeps them, so a warm pool pays less.

On Linux (Colima VM, aarch64, 8 vCPUs, idle), same harness:

| | Threaded | zio | ours, epoll | ours, io_uring |
|---|---|---|---|---|
| Loop thread's time to spawn 200 handlers | 5.5 ms | 0.7 ms | 0.8 ms | 0.8 ms |
| An empty task, spawned and awaited (CPU) | 22 µs | 0.69 µs | 0.06 µs | 0.05 µs |
| CPU for 200 handlers blocked 50 ms | 50 ms | 38 ms | 34 ms | 35 ms |
| Round trips/s, 64 handlers, no delay | 483,000 | 178,000 | 95,500 | 106,600 |
| CPU per round trip, backend included | 8.4 µs | 21 µs | 23 µs | 23 µs |
| Canceling a handler blocked in a read | 0.13 ms | 0.15 ms | 0.05 ms | 0.05 ms |

The round trips turn the Mac's result over: with cores to spare, Linux's
blocking sockets on 64 threads do five times what one loop thread does, at
a third of the CPU. Ours is one thread by design, so its ceiling here is
one core; why a trip costs it more CPU too isn't profiled (a syscall that
fails with `EAGAIN` and a registration with the loop per read are the
suspects). Fibers on the loop buy cheap spawns, cheap cancels and the
loop's state without a hop, not throughput for handlers that wait on I/O.

On the builder (x86_64, 2 vCPUs, idle, kernel 6.1, no container), where
Threaded has no cores to spare, the gap closes:

| | Threaded | zio | ours, epoll | ours, io_uring |
|---|---|---|---|---|
| Loop thread's time to spawn 200 handlers | 32 ms | 3.1 ms | 2.7 ms | 2.6 ms |
| An empty task, spawned and awaited (CPU) | 17 µs | 1.1 µs | 0.12 µs | 0.10 µs |
| Round trips/s, 64 handlers, no delay | 69,700 | 76,900 | 42,800 | 61,500 |
| CPU per round trip, backend included | 24 µs | 23 µs | 30 µs | 29 µs |
| Canceling a handler blocked in a read | 0.18 ms | 0.18 ms | 0.11 ms | 0.10 ms |

So the five times was cores, not the model. Ours still pays more CPU a
trip than either, and epoll more than io_uring.

Decided 2026-12-08: no zio in this project, as a dependency or as the
`io` we recommend. An app may still pass one, as it may any `std.Io`.
Threaded stays the answer for blocking scopes. Evented handlers, if we
want them, are ours on libxev, and each Zig bump is then a port.

## A handler asks for io (prototype, branch `io-in-spec`)

Phases 1 to 5 make a scope blocking. This makes a handler say so instead:
`http.Context(.{ .io = true })` runs on the router's `Io`
(`router.useIo(io, opts)`), any other stays on the loop, and the app
writes `std.Io` code with no `.blocking()` in sight. The backend behind
`useIo` can change later without a handler changing.

- `Spec.io` is the server's, not the contract's: `http.Spec` is
  `endpoint.Spec` and `io`, and a bound handler takes
  `http.IoContextOf(e)`.
- Chosen when the route is added, so the loop's path is the code it was.
  A scope's `blocking` still wins over the router's `Io`.
- A route that asks before `useIo` is `error.RouterHasNoIo`; a WebSocket's
  `open` that asks doesn't compile.

Measured 2026-12-08, one handler returning three scores as JSON, oha at 64
connections, server CPU per request, lowest of 4 rotated runs:

| | on the loop | asks for io | in a blocking scope |
|---|---|---|---|
| Linux builder (x86_64, 2 vCPUs, idle, ab) | 11.5 µs | 41.6 µs | 42.6 µs |
| Linux (Colima VM) | 9.2 µs | 42.2 µs | 41.4 µs |
| Mac, busy (load 20) | 9.3 µs | 23.8 µs | 24.0 µs |

Asking costs what a blocking scope does, and the hop is 15 to 33 µs a
request: the task's start, its `done` post and the reaper's `reaped` post
are three wakeups of another thread. So io stays something a handler asks
for, not the default, and those wakeups are what to shave next. With a
1 ms wait in the handler the same request is 44 µs on the builder.

Left before it replaces `blocking`:
- `ctx.io` gone from a context that didn't ask, so I/O on the loop doesn't
  compile. Today it's still `std.Io.failing` there, since handlers in a
  blocking scope use it without asking.
- `around` middleware that blocks has no way to ask yet.
- `deadline` and the gate are the router's for every io handler: a scope
  can't set its own without `blocking`.
- README, `examples/notes.zig`, netcode's routes (`netcode.md`).

## The same, with io handlers as fibers (simulation)

Phase 7's `Io` wired into a scratch copy of this branch: `http.Server`,
plain, one thread, runs the ready fibers each turn of its loop, and a
handler that asks for io is a fiber that answers where it is, no reaper
and no Mailbox. Nothing of quic-zig changed: plain `http.Server` owns its
loop. Not there: deadlines, cancel on a client leaving, gates, streams.

Builder, `ab` on the same 2 vCPUs, median of 4 alternating rounds, CPU the
lowest:

| | req/s, threads | req/s, fibers | CPU/req, threads | CPU/req, fibers |
|---|---|---|---|---|
| On the loop, 64 connections | 76,500 | 72,900 | 12.6 µs | 12.5 µs |
| Asks for io, returns at once, 64 | 32,400 | 76,300 | 46.1 µs | 12.2 µs |
| Asks for io, waits 1 ms, 64 | 27,000 | 30,200 | 46.7 µs | 15.4 µs |
| Asks for io, waits 1 ms, 512 | 23,400 | 46,700 | 64.4 µs | 20.4 µs |

As a fiber, asking for io costs nothing a loop handler doesn't pay, and
the server keeps 7 threads where Threaded grew to 201 at 512 waiting
requests. The 64-connection wait is held by the timer, a whole
millisecond late at worst, not by the server. This is the case for phase
7 that the harness alone didn't make: the hop was the cost, not the I/O.

### Over HTTP/3 too, and against Tokio

The same simulation with TLS on: quic-zig's server owns the loop, and
`http.Server` starts it and runs it a turn at a time, fibers in between.
Nothing of quic-zig changed. A `flush()` after each turn is wrong: it
stops HTTP/3 answering at all, and the send a fiber's answer needs is
scheduled without it.

Against axum 0.8.9 over HTTP/1.1 and quinn 0.11.12 + h3 0.0.8 over HTTP/3,
both on tokio 1.54.1 with one worker and with two, same routes and body.
Builder, `oha` on the same 2 vCPUs, median of 3 rotated rounds, CPU the
lowest. HTTP/3's 512 is 64 connections of 8 streams.

req/s:

| | threads | fibers | tokio, 1 worker | tokio, 2 |
|---|---|---|---|---|
| HTTP/1.1, returns at once, 64 | 29,100 | 47,300 | 47,200 | 47,200 |
| HTTP/1.1, waits 1 ms, 64 | 24,400 | 40,600 | 21,400 | 19,000 |
| HTTP/1.1, waits 1 ms, 512 | 21,500 | 30,900 | 30,500 | 29,900 |
| HTTP/3, returns at once, 64 | 15,500 | 21,500 | 18,200 | 17,300 |
| HTTP/3, waits 1 ms, 64 | 15,700 | 20,700 | 17,100 | 14,700 |
| HTTP/3, waits 1 ms, 512 | 22,100 | 35,000 | 32,100 | 30,400 |

Server CPU per request, µs:

| | threads | fibers | tokio, 1 worker | tokio, 2 |
|---|---|---|---|---|
| HTTP/1.1, returns at once, 64 | 39.6 | 13.7 | 16.6 | 16.7 |
| HTTP/1.1, waits 1 ms, 64 | 51.7 | 16.0 | 24.0 | 26.9 |
| HTTP/1.1, waits 1 ms, 512 | 55.6 | 19.9 | 27.0 | 26.8 |
| HTTP/3, returns at once, 64 | 55.0 | 26.9 | 40.0 | 44.6 |
| HTTP/3, waits 1 ms, 64 | 58.3 | 28.3 | 45.8 | 54.0 |
| HTTP/3, waits 1 ms, 512 | 47.0 | 17.9 | 26.0 | 27.8 |

The load generator has half the machine, so req/s is held by it as much as
by the server: CPU per request is the number that separates them. A
handler on the loop costs 14.4 µs over HTTP/1.1 and 23.3 over HTTP/3, so a
fiber adds nothing over HTTP/1.1 and about 4 µs over HTTP/3. HTTP/1.1's
1 ms wait at 64 is the timers' rounding, ours and tokio's, not the servers.

### More scenarios, against axum

Thirteen scenarios, the same routes on axum 0.8.9 (tokio 1.54.1), which
for HTTP/3 is the same axum router served by quinn 0.11.12 + h3 0.0.8.
Builder, `oha` on the same 2 vCPUs, 3 rotated rounds of 4 s, no failed
request anywhere. Server CPU per request in µs, the lowest of the rounds;
tokio is the better of one worker and two. The first column is the loop
where the handler does no I/O, and Threaded where it does (marked T).

| HTTP/1.1 | loop / T | fibers | tokio |
|---|---|---|---|
| text, 64 | 13.5 | 14.0 | 17.4 |
| text, 512 at once | 18.0 | 17.2 | 25.6 |
| text, a connection each | 58.3 | 56.7 | 94.3 |
| json, 20 rooms | 19.7 | 18.8 | 28.9 |
| params and query | 14.5 | 13.7 | 21.9 |
| json body | 15.0 | 15.8 | 20.9 |
| 256 KiB down, 16 | 149.5 | 142.4 | 107.1 |
| 1 MiB up, 16 | 1345 | 1383 | 686 |
| cpu work | 51.1 | 52.4 | 58.2 |
| wait 1 ms, 64 | T 51.2 | 16.1 | 24.4 |
| wait 1 ms, 512 at once | T 57.7 | 20.4 | 30.0 |
| wait 20 ms, 2048 at once | T 66.7 | 26.5 | 38.7 |
| upstream call, a connection each | T 124.1 | 85.4 | 100.9 |

| HTTP/3 | loop / T | fibers | tokio |
|---|---|---|---|
| text, 64 | 23.1 | 28.1 | 45.3 |
| text, 64 x 8 streams | 12.0 | 13.5 | 28.1 |
| json, 20 rooms | 36.1 | 36.1 | 63.3 |
| params and query | 26.1 | 28.0 | 47.6 |
| json body | 26.3 | 28.8 | 47.3 |
| 256 KiB down, 16 | 713 | 742 | 852 |
| 1 MiB up, 16 | 5068 | 5179 | 3512 |
| cpu work | 53.6 | 57.3 | 83.1 |
| wait 1 ms, 64 | T 60.4 | 28.4 | 48.0 |
| wait 1 ms, 64 x 8 | T 51.4 | 18.4 | 36.9 |
| wait 20 ms, 64 x 32 | T 62.2 | 34.1 | 34.2 |
| upstream call | T 148.9 | 114.2 | 155.8 |

Where axum wins: a body coming in, twice as cheap over HTTP/1.1 and a
third cheaper over HTTP/3, and a large answer over HTTP/1.1. Those are
quic-zig's and the body path's to look at, not the fibers'. With 2048
requests parked over HTTP/3, level on CPU and tokio ahead on req/s (28,000
to 26,500), where memory is 69 MiB to its 26: a 256 KiB stack per fiber.
Threaded at 2048 parked is 853 threads and 466 MiB.

### Where axum won, and why

Profiled on the builder (`perf -e cpu-clock`, `strace -c`), then measured
again, server CPU per request in µs:

| | before | after | axum |
|---|---|---|---|
| 1 MiB up, HTTP/1.1 | 1345 | 303 | 628 |
| 1 MiB up, HTTP/3 | 5068 | 3667 | 3497 |
| 256 KiB down, HTTP/1.1 | 150 | 123 | 115 |

- **A body coming in.** Half the CPU was the kernel handing over fresh
  pages: `Pendings` kept 512 KiB of a request's arena at most, so a larger
  body was a new mapping every request. Now 2 MiB each, 32 MiB a pool. A
  budget of 8 MiB got half of it at 16 connections.
- **A large answer over HTTP/1.1.** quic-zig's socket copies what the
  kernel doesn't take at once (`Socket.enqueue`, 28% of the CPU). A body
  past `writable_mark` now goes as a file does, a piece at a time as the
  client reads. Not for a handler off the loop yet: its request is the
  reaper's to free.
- **A body coming in over HTTP/3: quic-zig's.** `FrameSorter` chunks grow
  to 64 KiB, past the allocator's classes, so each is mapped, grown with
  `mremap` and unmapped, and `ReceiveStream.read` hands the allocation to
  `H3Connection.pullChunk`, which copies it into `stream_bufs` and frees
  it. Prototyped on the pinned quic-zig, not in `../quic-zig`: the sorter
  keeps two allocations of chunks read (`spares`, 16 KiB and up), and
  `pullChunk` reads with a `readInto` that appends to its buffer and
  leaves the allocation behind. 3718 µs to 2805 a request, axum 3513;
  mapping calls a quarter of what they were; small requests within 1 µs.
  Left: `recvmmsg` is twice quinn's calls for the same bytes, and a
  stream keeps its spares while it lives.

After the cleanup of our side, the thirteen scenarios again: nothing of
ours moved past what axum's unchanged binary moves between runs (8%).

## Fibers, in the tree (2026-12-08)

How it works and why it is built so: `DECISIONS/fibers.md`.

Depends on quic-zig's `onLoopTurn` (branch `loop-turn-hook`, not
committed): `build.zig.zon` points at `../quic-zig` until that is pushed
and pinned.

Left:

- `useIo`'s deadline isn't applied to a fiber. One timer on the loop for
  the earliest.
- A fiber's large answer takes `respond`, the copy: its request waits for
  `Fibers.collect`, as a task's does for the reaper.
- Where an io route runs is copied into it when it is added, so `useIo`
  has to come first (`error.IoAfterItsRoutes`). Resolved at the request
  instead, the order wouldn't matter; a mounted router's io routes would
  then take the host router's `Io` and gate.
- `http.testing.Client` picks fibers from the router; no way to ask for
  them for a router that has `useIo`.
- `max_connections` reaches HTTP/1.1 only; QUIC keeps quic-zig's default.
- Over HTTP/1.1 a client that left after its whole request is missed
  until a write fails: quic-zig reads it as half-closed
  (`Conn.onSocketEof`, `.stream`). The same for a blocking handler.
- A fiber's `Stream.write` still goes through the mailbox and a loop
  turn, though it is on the loop's thread already: `pour` where it is,
  parking only for room.
- `Fibers.collect` cancels one leaving fiber at a time, each a wait on the loop.
  Ask them all first, then wait.
- A `std.Io.Threaded` and two hop threads per worker; one of each for the
  server would do.
- `FiberIo`: a write is one `send` per slice and connects don't set
  `TCP_NODELAY`; futex waiters are one list, walked per wake; stacks freed
  by a burst are all kept.
- A stream keeps a 256 KiB stack while it lives; no guard page under it.
- `FiberIo` off the loop's thread: `concurrent` is refused, `await` and
  `cancel` panic.
