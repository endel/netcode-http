//! HTTP routes for servers built on quic-zig, to embed in one that already
//! runs an event loop (a game server, say) or to serve on their own.
//!
//! ```zig
//! fn score(game: *Game, ctx: *http.Context(.{ .params = struct { id: u64 } })) !Score {
//!     return game.scores.get(ctx.params.id) orelse error.NotFound;
//! }
//!
//! var router: http.Router = .init(gpa);
//! defer router.deinit();
//! try router.get("/scores/:id", &game, score);
//! ```
//!
//! Handlers run on the thread that serves the request, inside its event
//! loop: they must not block it. A `blocking` scope's run as tasks on a
//! `std.Io` instead, where they may (`Scope.blocking`).

const std = @import("std");
const router = @import("router.zig");
const context = @import("context.zig");
const middleware = @import("middleware.zig");
const observe = @import("observe.zig");

pub const Router = router.Router;
pub const Scope = router.Scope;
/// How an app's own error answers (`Scope.errors`).
pub const ErrorAnswer = router.ErrorAnswer;
pub const statusOf = context.statusOf;

pub const Context = context.Context;
/// What a handler bound to an endpoint takes (`Router.bind`).
pub const ContextOf = router.ContextOf;
pub const IoContextOf = router.IoContextOf;
/// Endpoints' contracts, for code a server and its clients share.
pub const endpoint = @import("endpoint");
pub const Spec = context.Spec;
pub const Request = context.Request;
pub const Response = context.Response;
pub const Method = context.Method;
pub const Header = context.Header;

pub const Reply = context.Reply;
/// A directory's files, served by a route (`Scope.static`).
pub const Files = @import("files.zig").Files;

const stream = @import("stream.zig");
/// A blocking handler's answer as it's made (`Context.stream`).
pub const Stream = stream.Stream;
/// Server-sent events over a `Stream` (`Context.events`).
pub const Events = stream.Events;
pub const Emitter = stream.Emitter;
/// A body as it arrives (`endpoint.BodyStream`): a blocking handler's `ctx.body`.
pub const BodyReader = stream.BodyReader;

/// The JSON answers are written in, for a body built by hand (`Reply`).
pub const json = @import("json.zig");

/// Client addresses, and the proxies trusted to name them.
pub const address = @import("address.zig");
pub const Address = address.Address;

pub const Middleware = middleware.Middleware;
/// An accepted WebSocket, a `Scope.ws` route's.
pub const WebSocket = @import("websocket.zig").WebSocket;
/// A loop's WebSocket routes' sockets (`Host.sockets`), kept by an app
/// embedding the `Host`, one per loop.
pub const Sockets = @import("websocket.zig").Sockets;
/// A request and its answer, as middleware and the handler share them.
pub const Call = context.Call;
/// The way on from `around` middleware.
pub const Next = middleware.Next;
pub const Bearer = middleware.Bearer;
pub const Cors = middleware.Cors;
pub const RateLimit = middleware.RateLimit;
/// Another site's pages kept from acting as a visitor (CSRF), with no token.
pub const SameOrigin = middleware.SameOrigin;
const signed = @import("signed.zig");
/// Targets signed with a key, and the middleware that takes no others.
pub const Signer = signed.Signer;
/// An id per request, a proxy's kept, echoed on the answer.
pub const RequestId = observe.RequestId;
/// Requests and their latencies per route, for Prometheus.
pub const Metrics = observe.Metrics;
/// Whether the server takes traffic, for a load balancer to ask.
pub const Readiness = observe.Readiness;
pub const access_log = observe.access_log;
pub const access_log_json = observe.access_log_json;

/// Serving a router from quic-zig's listeners.
pub const quic = @import("serve/host.zig");
/// A router on a listener of its own.
pub const Server = @import("serve/server.zig").Server;
pub const testing = @import("testing.zig");

test {
    std.testing.refAllDecls(@This());
    _ = context;
    _ = address;
    _ = @import("tests/router_test.zig");
    _ = @import("tests/e2e_test.zig");
    _ = @import("tests/server_test.zig");
    _ = @import("tests/blocking_test.zig");
    _ = @import("tests/fibers_test.zig");
    _ = @import("tests/files_test.zig");
    _ = @import("tests/fuzz_test.zig");
    _ = middleware;
    _ = observe;
    _ = signed;
    _ = @import("tests/observe_test.zig");
}
