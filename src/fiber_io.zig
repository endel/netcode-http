//! A `std.Io` whose tasks are fibers on one libxev loop's thread: a task
//! that waits gives the thread to the loop, and to the other tasks.
//! Unsettled, as `std.Io` is.
//!
//! Its own: tasks, groups, cancelation, futex, sleep, TCP connect, accept,
//! read and write. Everything else parks the fiber and runs on a pool
//! thread against `base`, a `std.Io.Threaded` (`Hopped`). A fiber that
//! computes, or blocks without this `Io`, holds the loop for as long.
//!
//! Tasks are spawned, awaited and canceled on the loop's thread only;
//! from another, `concurrent` is `error.ConcurrencyUnavailable`. Not
//! there: batches, guard pages under the stacks, architectures besides
//! aarch64 and x86_64.
//!
//! Nothing of HTTP here: it needs a loop, and its thread to call
//! `runReady` between the loop's turns.
const std = @import("std");
const builtin = @import("builtin");
pub const xev = @import("quic").event_loop.Xev;
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

const XevIo = @This();

pub const stack_size = 256 * 1024;

gpa: std.mem.Allocator,
loop: *xev.Loop,
base: Io,
root: Io.fiber.Context = undefined,
current: ?*Fiber = null,
root_protection: Io.CancelProtection = .unblocked,
ready_head: ?*Fiber = null,
ready_tail: ?*Fiber = null,
free: ?*Fiber = null,
futex_waits: ?*FutexWait = null,
fiber_waiters: std.atomic.Value(u32) = .init(0),
foreign_waiters: std.atomic.Value(u32) = .init(0),
inbox: std.atomic.Value(?*Post) = .init(null),
wake_async: xev.Async,
wake_c: xev.Completion = .{},
pool: Pool = .{},

threadlocal var on_loop: ?*XevIo = null;

/// On `loop`, which no thread is running yet. `base` serves what isn't
/// this `Io`'s own, from `pool_threads` threads. `self` stays where it is.
pub fn init(self: *XevIo, gpa: std.mem.Allocator, loop: *xev.Loop, base: Io, pool_threads: usize) !void {
    self.* = .{ .gpa = gpa, .loop = loop, .base = base, .wake_async = try .init() };
    self.wake_async.wait(loop, &self.wake_c, XevIo, self, onWake);
    try self.pool.start(gpa, pool_threads);
}

/// The fibers that can run, until none can: the loop's thread, between
/// the loop's turns and outside its callbacks. The first call, before the
/// loop's first turn, makes that thread this `Io`'s.
pub fn runReady(self: *XevIo) void {
    on_loop = self;
    self.drain();
}

pub fn deinit(self: *XevIo) void {
    self.pool.stop(self.gpa);
    while (self.free) |f| {
        self.free = f.next;
        self.gpa.free(f.slab);
    }
    self.wake_async.deinit();
    on_loop = null;
}

pub fn io(self: *XevIo) Io {
    return .{ .userdata = self, .vtable = &vtable };
}

// ---- fibers ----

const Fiber = struct {
    context: Io.fiber.Context,
    slab: []align(16) u8,
    xio: *XevIo,
    next: ?*Fiber = null,
    start: Start,
    context_ptr: *const anyopaque,
    result_ptr: [*]u8,
    awaiter: ?*Fiber = null,
    group: ?*GroupState = null,
    group_prev: ?*Fiber = null,
    group_next: ?*Fiber = null,
    /// The xev operation it waits on, for whoever cancels it.
    op: ?*OpWait = null,
    cancel_c: xev.Completion = .{},
    /// Completions of ours the loop still holds: the slab outlives them.
    pins: u8 = 0,
    parked: bool = false,
    done: bool = false,
    zombie: bool = false,
    cancel_pending: bool = false,
    protection: Io.CancelProtection = .unblocked,

    const Start = union(enum) {
        future: *const fn (context: *const anyopaque, result: *anyopaque) void,
        group: *const fn (context: *const anyopaque) void,
    };

    fn canceled(f: *Fiber) bool {
        return f.cancel_pending and f.protection == .unblocked;
    }

    /// error.Canceled, once per cancel.
    fn checkCancel(f: *Fiber) Io.Cancelable!void {
        if (!f.canceled()) return;
        f.cancel_pending = false;
        return error.Canceled;
    }
};

/// Never inlined: LLVM keeps values live in x30 across `contextSwitch`'s asm
/// though it lists x30 as clobbered, and the fiber switched to overwrites it.
/// Here nothing is live after the asm, and the epilogue reloads x30.
noinline fn switchContext(old: *Io.fiber.Context, new: *Io.fiber.Context) void {
    const message: Io.fiber.Switch = .{ .old = old, .new = new };
    _ = Io.fiber.contextSwitch(&message);
}

fn entry() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ mov x0, sp
            \\ mov x29, #0
            \\ mov x30, #0
            \\ b %[call]
            :
            : [call] "X" (&call),
        ),
        .x86_64 => asm volatile (
            \\ leaq 8(%%rsp), %%rdi
            \\ jmp %[call:P]
            :
            : [call] "X" (&call),
        ),
        else => |arch| @compileError("unimplemented architecture: " ++ @tagName(arch)),
    }
}

fn call(slot: *const *Fiber, _: *const Io.fiber.Switch) callconv(.withStackAlign(.c, @alignOf(usize))) noreturn {
    const f = slot.*;
    switch (f.start) {
        .future => |start| start(f.context_ptr, f.result_ptr),
        .group => |start| start(f.context_ptr),
    }
    f.done = true;
    switchContext(&f.context, &f.xio.root);
    unreachable;
}

fn spawn(self: *XevIo, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: Fiber.Start) !*Fiber {
    const slab: []align(16) u8 = if (self.free) |f| blk: {
        self.free = f.next;
        break :blk f.slab;
    } else blk: {
        break :blk try self.gpa.alignedAlloc(u8, .@"16", stack_size);
    };
    const end = @intFromPtr(slab.ptr) + slab.len;
    const fiber_addr = std.mem.alignBackward(usize, end - @sizeOf(Fiber), @max(16, @alignOf(Fiber)));
    const result_addr = result_alignment.backward(fiber_addr - result_len);
    const context_addr = context_alignment.backward(result_addr - context.len);
    const sp = std.mem.alignBackward(usize, context_addr - 16, 16);
    const f: *Fiber = @ptrFromInt(fiber_addr);
    const context_ptr: [*]u8 = @ptrFromInt(context_addr);
    @memcpy(context_ptr[0..context.len], context);
    @as(**Fiber, @ptrFromInt(sp)).* = f;
    @as(*usize, @ptrFromInt(sp - 8)).* = 0; // x86_64: the return address an unwinder stops at
    f.* = .{
        .context = switch (builtin.cpu.arch) {
            .aarch64 => .{ .sp = sp, .fp = 0, .pc = @intFromPtr(&entry) },
            .x86_64 => .{ .rsp = sp - 8, .rbp = 0, .rip = @intFromPtr(&entry) },
            else => unreachable,
        },
        .slab = slab,
        .xio = self,
        .start = start,
        .context_ptr = context_ptr,
        .result_ptr = @ptrFromInt(result_addr),
    };
    self.pushReady(f);
    return f;
}

fn recycle(self: *XevIo, f: *Fiber) void {
    if (f.pins > 0) {
        f.zombie = true;
        return;
    }
    f.next = self.free;
    self.free = f;
}

fn pushReady(self: *XevIo, f: *Fiber) void {
    f.next = null;
    if (self.ready_tail) |t| t.next = f else self.ready_head = f;
    self.ready_tail = f;
}

/// Makes a parked fiber runnable. The loop thread's own stack (null) rechecks by itself.
fn wake(self: *XevIo, maybe: ?*Fiber) void {
    const f = maybe orelse return;
    if (!f.parked) return;
    f.parked = false;
    self.pushReady(f);
}

/// Loop thread, its own stack: runs every runnable fiber until it parks or ends.
fn drain(self: *XevIo) void {
    assert(self.current == null);
    while (self.ready_head) |f| {
        self.ready_head = f.next;
        if (f.next == null) self.ready_tail = null;
        self.current = f;
        switchContext(&self.root, &f.context);
        self.current = null;
        if (f.done) self.retire(f);
    }
}

fn retire(self: *XevIo, f: *Fiber) void {
    if (f.group) |g| {
        g.unlink(f);
        if (g.pending == 0) self.wake(g.waiter);
        self.recycle(f);
    } else self.wake(f.awaiter);
}

/// Gives the thread away until something may have changed: callers loop on their condition.
fn park(self: *XevIo) void {
    if (self.current) |f| {
        f.parked = true;
        switchContext(&f.context, &self.root);
    } else if (self.ready_head != null) {
        self.drain();
    } else {
        self.loop.run(.once) catch |err| std.debug.panic("xev: {t}", .{err});
    }
}

fn selfOnLoop(userdata: ?*anyopaque) ?*XevIo {
    const self: *XevIo = @ptrCast(@alignCast(userdata));
    return if (on_loop == self) self else null;
}

// ---- other threads to the loop ----

const Post = struct {
    next: ?*Post = null,
    run: *const fn (*Post, *XevIo) void,
};

fn post(self: *XevIo, p: *Post) void {
    var head = self.inbox.load(.acquire);
    while (true) {
        p.next = head;
        head = self.inbox.cmpxchgWeak(head, p, .acq_rel, .acquire) orelse break;
    }
    self.wake_async.notify() catch {};
}

fn onWake(ud: ?*XevIo, _: *xev.Loop, _: *xev.Completion, _: xev.Async.WaitError!void) xev.CallbackAction {
    const self = ud.?;
    var p = self.inbox.swap(null, .acq_rel);
    while (p) |one| {
        p = one.next;
        one.run(one, self);
    }
    return .rearm;
}

// ---- xev operations ----

const OpWait = struct {
    xio: *XevIo,
    fiber: ?*Fiber,
    c: xev.Completion = .{},
    result: xev.Result = undefined,
    done: bool = false,
    timer: bool = false,
    /// Stopped with no result: libxev's epoll drops an fd operation canceled before the loop armed it, without calling back.
    dropped: bool = false,

    /// What stops this operation: io_uring removes a timer with an op of its own.
    fn canceler(w: *OpWait) xev.Sys.Operation {
        if (@hasField(xev.Sys.Operation, "timer_remove") and w.timer) return .{ .timer_remove = .{ .timer = &w.c } };
        return .{ .cancel = .{ .c = &w.c } };
    }

    fn callback(ud: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, r: xev.Result) xev.CallbackAction {
        const w: *OpWait = @ptrCast(@alignCast(ud));
        w.result = r;
        w.done = true;
        w.xio.wake(w.fiber);
        return .disarm;
    }
};

/// Runs `op` on the loop and parks until it completes. Null: canceled with nothing to report.
fn perform(self: *XevIo, op: xev.Sys.Operation) ?xev.Result {
    var w: OpWait = .{ .xio = self, .fiber = self.current };
    w.c = .{ .op = op, .userdata = &w, .callback = OpWait.callback };
    self.loop.add(&w.c);
    const result = self.finish(&w);
    return if (w.dropped) null else result;
}

fn finish(self: *XevIo, w: *OpWait) xev.Result {
    if (self.current) |f| {
        f.op = w;
        // Canceled before it was filed: `kick` found nothing to cancel.
        if (f.canceled()) self.cancelOp(f);
    }
    while (!w.done) self.park();
    if (self.current) |f| f.op = null;
    return w.result;
}

fn cancelOp(self: *XevIo, f: *Fiber) void {
    const w = f.op orelse return;
    if (w.done or f.pins > 0) return;
    f.pins += 1;
    f.cancel_c = .{ .op = w.canceler(), .userdata = f, .callback = onCanceled };
    self.loop.add(&f.cancel_c);
}

fn onCanceled(ud: ?*anyopaque, _: *xev.Loop, _: *xev.Completion, _: xev.Result) xev.CallbackAction {
    const f: *Fiber = @ptrCast(@alignCast(ud));
    f.pins -= 1;
    if (xev.backend == .epoll) if (f.op) |w| if (!w.done and !w.timer) {
        w.dropped = true;
        w.done = true;
        f.xio.wake(f);
    };
    if (f.zombie and f.pins == 0) f.xio.recycle(f);
    return .disarm;
}

/// Asks `f` to stop: its next cancelation point, or the one it waits in.
fn kick(self: *XevIo, f: *Fiber) void {
    if (f.done) return;
    f.cancel_pending = true;
    if (f.protection == .blocked) return;
    self.cancelOp(f);
    self.wake(f);
}

/// Stops an operation of our own (a timeout's timer) and waits it out: it's on this stack.
fn abandon(self: *XevIo, w: *OpWait) void {
    if (w.done) return;
    var cw: OpWait = .{ .xio = self, .fiber = self.current };
    cw.c = .{ .op = w.canceler(), .userdata = &cw, .callback = OpWait.callback };
    self.loop.add(&cw.c);
    while (!w.done or !cw.done) self.park();
}

fn timeoutMs(self: *XevIo, timeout: Io.Timeout) ?u64 {
    const d = timeout.toDurationFromNow(self.base) orelse return null;
    if (d.raw.nanoseconds <= 0) return 0;
    return @intCast(@divFloor(d.raw.nanoseconds + 999_999, 1_000_000));
}

// ---- tasks ----

fn asyncImpl(userdata: ?*anyopaque, result: []u8, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (context: *const anyopaque, result: *anyopaque) void) ?*Io.AnyFuture {
    return concurrentImpl(userdata, result.len, result_alignment, context, context_alignment, start) catch {
        start(context.ptr, result.ptr);
        return null;
    };
}

fn concurrentImpl(userdata: ?*anyopaque, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: *const fn (context: *const anyopaque, result: *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
    const self = selfOnLoop(userdata) orelse return error.ConcurrencyUnavailable;
    const f = self.spawn(result_len, result_alignment, context, context_alignment, .{ .future = start }) catch return error.ConcurrencyUnavailable;
    return @ptrCast(f);
}

fn join(self: *XevIo, any_future: *Io.AnyFuture, result: []u8) void {
    const f: *Fiber = @ptrCast(@alignCast(any_future));
    if (!f.done) {
        f.awaiter = self.current;
        while (!f.done) self.park();
    }
    @memcpy(result, f.result_ptr[0..result.len]);
    self.recycle(f);
}

fn awaitImpl(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: Alignment) void {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: await off the loop thread");
    self.join(any_future, result);
}

fn cancelImpl(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: Alignment) void {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: cancel off the loop thread");
    self.kick(@ptrCast(@alignCast(any_future)));
    self.join(any_future, result);
}

const GroupState = struct {
    pending: usize = 0,
    members: ?*Fiber = null,
    waiter: ?*Fiber = null,

    fn unlink(g: *GroupState, f: *Fiber) void {
        if (f.group_prev) |p| p.group_next = f.group_next else g.members = f.group_next;
        if (f.group_next) |n| n.group_prev = f.group_prev;
        g.pending -= 1;
    }
};

fn groupAsyncImpl(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (context: *const anyopaque) void) void {
    groupConcurrentImpl(userdata, group, context, context_alignment, start) catch start(context.ptr);
}

fn groupConcurrentImpl(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: Alignment, start: *const fn (context: *const anyopaque) void) Io.ConcurrentError!void {
    const self = selfOnLoop(userdata) orelse return error.ConcurrencyUnavailable;
    const g: *GroupState = if (group.token.load(.acquire)) |t| @ptrCast(@alignCast(t)) else blk: {
        const g = self.gpa.create(GroupState) catch return error.ConcurrencyUnavailable;
        g.* = .{};
        group.token.store(g, .release);
        break :blk g;
    };
    const f = self.spawn(0, .@"1", context, context_alignment, .{ .group = start }) catch return error.ConcurrencyUnavailable;
    f.group = g;
    f.group_next = g.members;
    if (g.members) |m| m.group_prev = f;
    g.members = f;
    g.pending += 1;
}

fn groupAwaitImpl(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: group await off the loop thread");
    const g: *GroupState = @ptrCast(@alignCast(token));
    g.waiter = self.current;
    while (g.pending > 0) {
        if (self.current) |f| try f.checkCancel();
        self.park();
    }
    group.token.store(null, .release);
    self.gpa.destroy(g);
}

fn groupCancelImpl(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: group cancel off the loop thread");
    const g: *GroupState = @ptrCast(@alignCast(token));
    var it = g.members;
    while (it) |f| : (it = f.group_next) self.kick(f);
    g.waiter = self.current;
    while (g.pending > 0) self.park();
    group.token.store(null, .release);
    self.gpa.destroy(g);
}

fn recancelImpl(userdata: ?*anyopaque) void {
    const self = selfOnLoop(userdata) orelse return;
    if (self.current) |f| f.cancel_pending = true;
}

fn swapCancelProtectionImpl(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const self = selfOnLoop(userdata) orelse return .unblocked;
    const slot = if (self.current) |f| &f.protection else &self.root_protection;
    defer slot.* = new;
    return slot.*;
}

fn checkCancelImpl(userdata: ?*anyopaque) Io.Cancelable!void {
    const self = selfOnLoop(userdata) orelse return;
    if (self.current) |f| try f.checkCancel();
}

// ---- futex: fibers wait in a list here, other threads in the kernel ----

const FutexWait = struct {
    ptr: *const u32,
    fiber: ?*Fiber,
    woken: bool = false,
    next: ?*FutexWait = null,
};

fn futexRemove(self: *XevIo, w: *FutexWait) void {
    var link = &self.futex_waits;
    while (link.*) |one| : (link = &one.next) if (one == w) {
        link.* = one.next;
        return;
    };
}

fn futexWaitLoop(self: *XevIo, ptr: *const u32, expected: u32, timeout: Io.Timeout, cancelable: bool) Io.Cancelable!void {
    var fw: FutexWait = .{ .ptr = ptr, .fiber = self.current };
    fw.next = self.futex_waits;
    self.futex_waits = &fw;
    _ = self.fiber_waiters.fetchAdd(1, .seq_cst);
    defer _ = self.fiber_waiters.fetchSub(1, .seq_cst);

    var timer: OpWait = .{ .xio = self, .fiber = self.current, .done = true, .timer = true };
    if (self.timeoutMs(timeout)) |ms| {
        timer.done = false;
        self.loop.timer(&timer.c, ms, &timer, OpWait.callback);
    }
    defer self.abandon(&timer);
    defer if (!fw.woken) self.futexRemove(&fw);

    const armed = !timer.done;
    while (@atomicLoad(u32, ptr, .seq_cst) == expected and !fw.woken) {
        if (armed and timer.done) return;
        if (cancelable) if (self.current) |f| try f.checkCancel();
        self.park();
    }
}

fn futexWaitImpl(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
    const self: *XevIo = @ptrCast(@alignCast(userdata));
    if (on_loop != self) {
        _ = self.foreign_waiters.fetchAdd(1, .seq_cst);
        defer _ = self.foreign_waiters.fetchSub(1, .seq_cst);
        return self.base.vtable.futexWait(self.base.userdata, ptr, expected, timeout);
    }
    return self.futexWaitLoop(ptr, expected, timeout, true);
}

fn futexWaitUncancelableImpl(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
    const self: *XevIo = @ptrCast(@alignCast(userdata));
    if (on_loop != self) {
        _ = self.foreign_waiters.fetchAdd(1, .seq_cst);
        defer _ = self.foreign_waiters.fetchSub(1, .seq_cst);
        return self.base.vtable.futexWaitUncancelable(self.base.userdata, ptr, expected);
    }
    self.futexWaitLoop(ptr, expected, .none, false) catch unreachable;
}

fn futexWakeLocal(self: *XevIo, ptr: *const u32, max_waiters: u32) void {
    var left = max_waiters;
    var link = &self.futex_waits;
    while (link.*) |one| {
        if (left == 0) return;
        if (one.ptr != ptr) {
            link = &one.next;
            continue;
        }
        link.* = one.next;
        one.woken = true;
        self.wake(one.fiber);
        left -= 1;
    }
}

const WakePost = struct {
    post: Post = .{ .run = deliver },
    ptr: *const u32,
    max_waiters: u32,

    fn deliver(p: *Post, self: *XevIo) void {
        const w: *WakePost = @alignCast(@fieldParentPtr("post", p));
        self.futexWakeLocal(w.ptr, w.max_waiters);
        self.gpa.destroy(w);
    }
};

fn futexWakeImpl(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    const self: *XevIo = @ptrCast(@alignCast(userdata));
    if (self.foreign_waiters.load(.seq_cst) > 0) self.base.vtable.futexWake(self.base.userdata, ptr, max_waiters);
    if (on_loop == self) return self.futexWakeLocal(ptr, max_waiters);
    if (self.fiber_waiters.load(.seq_cst) == 0) return;
    const w = self.gpa.create(WakePost) catch @panic("OOM");
    w.* = .{ .ptr = ptr, .max_waiters = max_waiters };
    self.post(&w.post);
}

// ---- time ----

fn sleepImpl(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const self = selfOnLoop(userdata) orelse {
        const base = @as(*XevIo, @ptrCast(@alignCast(userdata))).base;
        return base.vtable.sleep(base.userdata, timeout);
    };
    if (self.current) |f| try f.checkCancel();
    const ms = self.timeoutMs(timeout) orelse std.math.maxInt(u32);
    var w: OpWait = .{ .xio = self, .fiber = self.current, .timer = true };
    self.loop.timer(&w.c, ms, &w, OpWait.callback);
    // A canceled timer isn't an error to xev: ask the fiber why it woke.
    _ = self.finish(&w).timer catch {};
    if (self.current) |f| try f.checkCancel();
}

// ---- TCP ----

const setNonBlocking = @import("quic").sys.setNonBlocking;

fn netConnectIpImpl(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: connect off the loop thread");
    if (self.current) |f| try f.checkCancel();
    var storage: Io.Threaded.PosixAddress = undefined;
    _ = Io.Threaded.addressToPosix(address, &storage);
    assert(options.mode == .stream);
    const fd = std.c.socket(storage.any.family, posix.SOCK.STREAM, 0);
    if (fd < 0) return error.SystemResources;
    errdefer _ = std.c.close(fd);
    setNonBlocking(fd);
    const Addr = @FieldType(@FieldType(xev.Sys.Operation, "connect"), "addr");
    const connected = self.perform(.{ .connect = .{ .socket = fd, .addr = Addr.initPosix(&storage.any) } }) orelse return error.Canceled;
    connected.connect catch |err| {
        if (self.current) |f| try f.checkCancel();
        return switch (err) {
            error.ConnectionRefused => error.ConnectionRefused,
            else => error.Unexpected,
        };
    };
    var local: Io.Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
    _ = std.c.getsockname(fd, &local.any, &len);
    return .{ .handle = fd, .address = Io.Threaded.addressFromPosix(&local) };
}

fn netListenIpImpl(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ListenOptions) net.IpAddress.ListenError!net.Socket {
    const self: *XevIo = @ptrCast(@alignCast(userdata));
    const socket = try self.base.vtable.netListenIp(self.base.userdata, address, options);
    setNonBlocking(socket.handle);
    return socket;
}

fn netAcceptImpl(userdata: ?*anyopaque, server: net.Socket.Handle, _: net.Server.AcceptOptions) net.Server.AcceptError!net.Socket {
    const self = selfOnLoop(userdata) orelse @panic("fiber io: accept off the loop thread");
    if (self.current) |f| try f.checkCancel();
    const accepted = self.perform(.{ .accept = .{ .socket = server } }) orelse return error.Canceled;
    const fd = accepted.accept catch {
        if (self.current) |f| try f.checkCancel();
        return error.Unexpected;
    };
    setNonBlocking(fd);
    var peer: Io.Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
    _ = std.c.getpeername(fd, &peer.any, &len);
    return .{ .handle = fd, .address = Io.Threaded.addressFromPosix(&peer) };
}

fn netRead(self: *XevIo, op: Io.Operation.NetRead) Io.Cancelable!Io.Operation.NetRead.Result {
    if (self.current) |f| try f.checkCancel();
    const buf = for (op.data) |b| {
        if (b.len > 0) break b;
    } else return @as(Io.Operation.NetRead.Result, net.Stream.ReadResult{ .data_len = 0 });
    while (true) {
        // The data is usually there: ask the loop only when it isn't.
        const n = std.c.recv(op.socket_handle, buf.ptr, buf.len, 0);
        if (n >= 0) return @as(Io.Operation.NetRead.Result, net.Stream.ReadResult{ .data_len = @intCast(n) });
        switch (posix.errno(n)) {
            .INTR => continue,
            .AGAIN => {},
            .CONNRESET => return @as(Io.Operation.NetRead.Result, error.ConnectionResetByPeer),
            .NOTCONN => return @as(Io.Operation.NetRead.Result, error.SocketUnconnected),
            else => return @as(Io.Operation.NetRead.Result, error.Unexpected),
        }
        const received = self.perform(.{ .recv = .{ .fd = op.socket_handle, .buffer = .{ .slice = buf } } }) orelse {
            if (self.current) |f| try f.checkCancel();
            continue;
        };
        const got = received.recv catch |err| {
            if (self.current) |f| try f.checkCancel();
            if (err == error.EOF) return @as(Io.Operation.NetRead.Result, net.Stream.ReadResult{ .data_len = 0 });
            if (err == error.Canceled) continue;
            return @as(Io.Operation.NetRead.Result, error.ConnectionResetByPeer);
        };
        return @as(Io.Operation.NetRead.Result, net.Stream.ReadResult{ .data_len = got });
    }
}

fn netWrite(self: *XevIo, op: Io.Operation.NetWrite) Io.Cancelable!Io.Operation.NetWrite.Result {
    if (self.current) |f| try f.checkCancel();
    // One piece a call: the writer comes back for the rest.
    const buf: []const u8 = if (op.header.len > 0) op.header else for (op.data, 0..) |b, i| {
        if (b.len == 0) continue;
        if (i + 1 == op.data.len and op.splat == 0) continue;
        break b;
    } else return @as(Io.Operation.NetWrite.Result, 0);
    while (true) {
        const n = std.c.send(op.socket_handle, buf.ptr, buf.len, if (builtin.os.tag == .linux) posix.MSG.NOSIGNAL else 0);
        if (n >= 0) return @as(Io.Operation.NetWrite.Result, @as(usize, @intCast(n)));
        switch (posix.errno(n)) {
            .INTR => continue,
            .AGAIN => {},
            .CONNRESET, .PIPE => return @as(Io.Operation.NetWrite.Result, error.ConnectionResetByPeer),
            else => return @as(Io.Operation.NetWrite.Result, error.Unexpected),
        }
        const written = self.perform(.{ .send = .{ .fd = op.socket_handle, .buffer = .{ .slice = buf } } }) orelse {
            if (self.current) |f| try f.checkCancel();
            continue;
        };
        const sent = written.send catch |err| {
            if (self.current) |f| try f.checkCancel();
            if (err == error.Canceled) continue;
            return @as(Io.Operation.NetWrite.Result, error.ConnectionResetByPeer);
        };
        return @as(Io.Operation.NetWrite.Result, sent);
    }
}

fn operateImpl(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    if (selfOnLoop(userdata)) |self| switch (operation) {
        .net_read => |op| return .{ .net_read = try self.netRead(op) },
        .net_write => |op| return .{ .net_write = try self.netWrite(op) },
        else => {},
    };
    return Hopped("operate")(userdata, operation);
}

// ---- everything else: on a pool thread, against the Threaded ----

const Pool = struct {
    io: Io = undefined,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    head: ?*Job = null,
    tail: ?*Job = null,
    threads: []std.Thread = &.{},
    stopping: bool = false,

    const Job = struct {
        next: ?*Job = null,
        run: *const fn (*Job) void,
    };

    fn start(pool: *Pool, gpa: std.mem.Allocator, n: usize) !void {
        pool.io = @as(*XevIo, @alignCast(@fieldParentPtr("pool", pool))).base;
        pool.threads = try gpa.alloc(std.Thread, n);
        for (pool.threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{pool});
    }

    fn stop(pool: *Pool, gpa: std.mem.Allocator) void {
        pool.mutex.lockUncancelable(pool.io);
        pool.stopping = true;
        pool.mutex.unlock(pool.io);
        pool.cond.broadcast(pool.io);
        for (pool.threads) |t| t.join();
        gpa.free(pool.threads);
    }

    fn submit(pool: *Pool, job: *Job) void {
        pool.mutex.lockUncancelable(pool.io);
        if (pool.tail) |t| t.next = job else pool.head = job;
        pool.tail = job;
        pool.mutex.unlock(pool.io);
        pool.cond.signal(pool.io);
    }

    fn work(pool: *Pool) void {
        while (true) {
            pool.mutex.lockUncancelable(pool.io);
            while (pool.head == null and !pool.stopping) pool.cond.waitUncancelable(pool.io, &pool.mutex);
            const job = pool.head orelse {
                pool.mutex.unlock(pool.io);
                return;
            };
            pool.head = job.next;
            if (job.next == null) pool.tail = null;
            pool.mutex.unlock(pool.io);
            job.run(job);
        }
    }
};

/// Calls that are quick, or tied to their thread: made where they are.
const direct = [_][]const u8{
    "crashHandler",        "now",                  "clockResolution",        "random",
    "randomSecure",        "fileClose",            "dirClose",               "netClose",
    "netShutdown",         "lockStderr",           "tryLockStderr",          "unlockStderr",
    "fileMemoryMapCreate", "fileMemoryMapDestroy", "fileMemoryMapSetLength", "fileMemoryMapRead",
    "fileMemoryMapWrite",  "fileIsTty",            "netBindIp",              "netSocketCreatePair",
    "batchAwaitAsync",     "batchAwaitConcurrent", "batchCancel",
};

fn isDirect(comptime name: []const u8) bool {
    for (direct) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The vtable's `name`, made on the Threaded: from a fiber, on a pool thread while the fiber parks.
fn Hopped(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const F = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
    const info = @typeInfo(F).@"fn";
    const R = info.return_type.?;
    const P = info.param_types;
    const Args = std.meta.ArgsTuple(F);

    const impl = struct {
        fn go(args: Args) R {
            const self: *XevIo = @ptrCast(@alignCast(args[0]));
            var real = args;
            real[0] = self.base.userdata;
            const func = @field(self.base.vtable, name);
            const f = (if (on_loop == self) self.current else null) orelse return @call(.auto, func, real);
            if (comptime isDirect(name)) return @call(.auto, func, real);

            const Hop = struct {
                job: Pool.Job = .{ .run = onPool },
                back: Post = .{ .run = onLoopAgain },
                xio: *XevIo,
                fiber: *Fiber,
                func: @TypeOf(func),
                args: Args,
                result: R = undefined,
                done: bool = false,

                fn onPool(job: *Pool.Job) void {
                    const hop: *@This() = @alignCast(@fieldParentPtr("job", job));
                    hop.result = @call(.auto, hop.func, hop.args);
                    hop.xio.post(&hop.back);
                }

                fn onLoopAgain(p: *Post, xio: *XevIo) void {
                    const hop: *@This() = @alignCast(@fieldParentPtr("back", p));
                    hop.done = true;
                    xio.wake(hop.fiber);
                }
            };
            var hop: Hop = .{ .xio = self, .fiber = f, .func = func, .args = real };
            self.pool.submit(&hop.job);
            while (!hop.done) self.park();
            return hop.result;
        }
    };

    return switch (P.len) {
        1 => struct {
            fn w(a0: P[0].?) R {
                return impl.go(.{a0});
            }
        }.w,
        2 => struct {
            fn w(a0: P[0].?, a1: P[1].?) R {
                return impl.go(.{ a0, a1 });
            }
        }.w,
        3 => struct {
            fn w(a0: P[0].?, a1: P[1].?, a2: P[2].?) R {
                return impl.go(.{ a0, a1, a2 });
            }
        }.w,
        4 => struct {
            fn w(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?) R {
                return impl.go(.{ a0, a1, a2, a3 });
            }
        }.w,
        5 => struct {
            fn w(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?) R {
                return impl.go(.{ a0, a1, a2, a3, a4 });
            }
        }.w,
        6 => struct {
            fn w(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?) R {
                return impl.go(.{ a0, a1, a2, a3, a4, a5 });
            }
        }.w,
        7 => struct {
            fn w(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?, a6: P[6].?) R {
                return impl.go(.{ a0, a1, a2, a3, a4, a5, a6 });
            }
        }.w,
        else => @compileError("arity of " ++ name),
    };
}

const native = .{
    .async = asyncImpl,
    .concurrent = concurrentImpl,
    .await = awaitImpl,
    .cancel = cancelImpl,
    .groupAsync = groupAsyncImpl,
    .groupConcurrent = groupConcurrentImpl,
    .groupAwait = groupAwaitImpl,
    .groupCancel = groupCancelImpl,
    .recancel = recancelImpl,
    .swapCancelProtection = swapCancelProtectionImpl,
    .checkCancel = checkCancelImpl,
    .futexWait = futexWaitImpl,
    .futexWaitUncancelable = futexWaitUncancelableImpl,
    .futexWake = futexWakeImpl,
    .operate = operateImpl,
    .sleep = sleepImpl,
    .netConnectIp = netConnectIpImpl,
    .netListenIp = netListenIpImpl,
    .netAccept = netAcceptImpl,
};

const vtable: Io.VTable = blk: {
    var v: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
        @field(v, name) = if (@hasField(@TypeOf(native), name)) @field(native, name) else Hopped(name);
    }
    break :blk v;
};
