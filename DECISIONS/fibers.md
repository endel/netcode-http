# Fibers: handlers that wait, on the loop's thread

How `Server.Options.fibers` works, and why it is built the way it is.
Experimental, as `std.Io` is. Measurements and the spikes behind them are
in `TODO/blocking.md`; what is left to do is at its end.

## What it is for

A handler on the event loop must not wait: a database query there stalls
every other request. `blocking` scopes move such handlers to threads
(`std.Io.Threaded`). That is right for work that blocks a thread or burns
CPU, but most handlers that leave the loop only *wait*: a query, an
upstream call, a timer. For those, the trip to a thread and back is the
whole cost: about 40-50 µs of CPU a request against 12-14 for a handler on
the loop, and a thread per request in flight (853 at 2048 waiting).

A fiber is a handler with a stack of its own that runs on the loop's
thread. When it waits, it gives the thread back to the loop and to the
other fibers. Measured on the builder (2 vCPUs), a handler that asks for
`io` costs as a fiber what a loop handler costs: 13.7 µs over HTTP/1.1
against 39.6 on threads, with 7 threads where threads grew to hundreds.

## A request, start to end

```
quic-zig loop turn          netcode-http
──────────────────          ────────────
callbacks: onHttpHead/End → Host.start: the route asks for io
                              → spawnFiber: a fiber, ready, not yet run
loop.run(.once) returns
onLoopTurn                → Host.onLoopTurn
                              → FiberIo.runReady: the fiber runs
                                  handler calls ctx.io.sleep / read / ...
                                  → parks: a completion on the loop
                              → collect: nothing finished yet
next turn: the completion fires, its callback marks the fiber ready
onLoopTurn                → runReady: the fiber resumes, returns
                                  → answers where it is (respond)
                              → collect: awaits its future, frees the request
```

1. **Route.** A handler whose context is `http.Context(.{ .io = true })`,
   in a scope with no `blocking` io, is marked `Target.asks_io`.
2. **Spawn.** `Host.start` picks: a fiber if the host has fibers, else a
   task on the router's `Io` (`Router.useIo`). `spawnFiber` gives the call
   the fiber `Io` as `ctx.io` and calls `io.concurrent(runFiber, ...)`,
   which only queues it.
3. **Run.** Between the loop's turns quic-zig calls the handler's
   `onLoopTurn`; `Host.onLoopTurn` runs every ready fiber until none can
   run, then frees those done with.
4. **Wait.** A `ctx.io` call that can't finish puts a completion on the
   loop (a timer, a socket's readiness) and switches back to the loop's
   stack. Its callback, in a later turn, puts the fiber back in the ready
   list.
5. **Answer.** `runFiber` answers from the fiber, on the loop's thread:
   no mailbox post, no wake-up. Then it files the request as done.
6. **Free.** `Fibers.collect`, in the same `onLoopTurn`, awaits the
   fiber's future and releases the request.
7. **Cancel.** A client that leaves (`onHttpGone`) files its request as
   leaving; `collect` cancels the fiber, whose next `ctx.io` call returns
   `error.Canceled`, and waits for it to return.

## The pieces

| | |
|---|---|
| `src/fiber_io.zig` | The `std.Io`. Imports `std` and quic-zig's loop type; nothing of HTTP. |
| `src/serve/host.zig` | `Host.Fibers` (the requests on fibers), `LoopFibers` (an `Io`, its thread pool and those requests, one per loop), `spawnFiber`, `runFiber`, `onLoopTurn`. |
| `src/serve/server.zig` | `Options.fibers`: a `LoopFibers` on the server's loop, or one per worker. |
| `src/testing.zig` | `testing.Client` makes one on its own loop when the router has io routes and no `Io`. |
| quic-zig | `onLoopTurn`, `http1.Server.run`, `http1.Pool.eventLoop(i)`. Nothing that knows of fibers. |

### `FiberIo`

- **Stacks.** 256 KiB each from the allocator, kept on a free list.
  No guard page. Switched with `std.Io.fiber.contextSwitch`.
- **Its own** (19 of the vtable's functions): tasks (`async`,
  `concurrent`, `await`, `cancel`), groups, futex (so `Mutex`,
  `Condition`, `Event`, `Semaphore` park the fiber, not the thread),
  `sleep`, and TCP connect, accept, read, write.
- **Hopped.** Everything else (files, DNS, processes) parks the fiber and
  runs on one of two pool threads against a `std.Io.Threaded`; the result
  comes back through an `xev.Async`.
- **One thread.** Tasks are spawned, awaited and canceled on the loop's
  thread only: `runReady` makes the calling thread the `Io`'s. From
  another thread `concurrent` is refused; futex wake from another thread
  is posted to the loop.

## Decisions

**Our own `Io`, on libxev.** `std.Io`'s evented backends don't work in Zig
0.17.1: `Uring`, `Dispatch` and `Kqueue` fail to compile and stub out TCP
(still so on master, 2026-12; codeberg.org/ziglang/zig/issues/31723).
`zio` works and was spiked, but it is a dependency with its own runtime
and threads, and this project takes none. An `Io` on the loop quic-zig
already runs adds no second scheduler and no thread.

**In netcode-http, not quic-zig.** None of it is transport, quic-zig's
own code would never call it, and its C API, WebTransport and MoQ users
would carry hand-written context switches for it. quic-zig gets one
generic hook; the `Io` stays a module that imports nothing of HTTP, so it
can leave this repo whole if something else wants it.

**Fibers run between the loop's turns, never in a callback.** Awaiting or
canceling a fiber may have to run the loop (`loop.run(.once)`), and libxev
isn't re-entrant. So a callback only marks work; `onLoopTurn` does it.
This is the reason the hook exists, and why a request on a fiber is freed
by `collect` rather than where it finishes.

**The hook is `onLoopTurn`, an optional handler callback.** It fits how
quic-zig handlers already opt in (`onPollComplete`), is per handler and so
per worker for free, and costs nothing for a handler without it: those
keep `loop.run(.until_done)`. It is called before the first turn and
after each.

**The last turn is on a loop that still runs.** A QUIC server stopped its
own loop from inside a callback, so a fiber still running at shutdown was
canceled against a loop that would never turn again: a hang. With the
hook, `Server.run` stops the loop itself, after the handler's last turn.

**A fiber answers where it is.** It is on the loop's thread, outside a
callback: it writes the response itself. The thread path needs a mailbox
post and a loop wake-up for the same answer, which was most of its cost.

**`blocking` scopes keep threads.** A fiber that computes, or blocks
without `ctx.io`, holds every request on its loop. The scope is how a
route says it does that. Asking for `io` in the context says only "I
wait"; where that runs is the server's choice (`fibers`), so the same
handler runs on threads when the server has none.

**`useIo` is optional with fibers.** The router records that a route asks
for `io`; `Server.create` refuses (`error.RouterHasNoIo`) only when there
are neither fibers nor a router `Io`. The route's home is still copied at
registration, which is why `useIo` after such a route is
`error.IoAfterItsRoutes`.

**One `Io` per loop; none on the shared queue.** With `workers`, each
worker's loop has its own fibers and its handlers run in parallel with
the others'. The shared queue's workers have no loop to park on, so
`fibers` with `scheduler = .shared` is `error.FibersNeedLoops`, and
`.auto` takes loops.

## What a handler can assume

- With one worker, fibers and loop handlers share a thread, and a fiber
  yields only inside a `ctx.io` call. State touched between two such
  calls needs no lock.
- It needs one when the critical section spans a `ctx.io` call, with
  `workers` above 1, or when a `blocking` scope's handlers share the
  state. And the same handler runs on threads when the server has no
  fibers.
- Lock with `ctx.io` from a fiber: it parks the fiber. A lock taken
  through another `Io` blocks the loop's thread, and a fiber holding that
  lock across a wait could then never resume to release it.
- A handler canceled before it first ran sees `error.Canceled` from its
  first `ctx.io` call: cleanup registered after that call doesn't run.

## Building on `std.Io.fiber`, what bit

- `contextSwitch` goes behind a `noinline` function. Inlined, LLVM kept a
  value in x30 across its asm on aarch64 despite the clobber, and the
  fiber switched to overwrote it.
- A fiber's first frame needs fp and lr zeroed, or anything that walks
  the stack from a fiber segfaults: the debug allocator does on every
  allocation.
- A canceled timer isn't an error to libxev: a canceled sleep asks the
  fiber why it woke.
- Flushing quic-zig's sends after each turn (`server.flush()`) stopped
  HTTP/3 answering at all; quic-zig schedules the send a fiber's answer
  needs by itself.
