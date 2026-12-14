//! Application adapter (`wing.App` / `wing.initApp` / `wing.defaultApp`, L6) bridging
//! `wing.Router` and `falcon.Server.serve(&app)` via a single comptime-inlined middleware tuple:
//!
//!   `middlewares` (e.g. `request_id -> logger -> Cors -> recover(onError) -> RateLimit ...`)
//!     -> `RouteTerminal` (HEAD->GET / 405 `allowed_methods` / fallback / 404)
//!     -> Built-in `RouteOptions` (`max_body_bytes` before `100 Continue` + `timeout`)
//!     -> `executeEndpoint` (nested scope layers -> bound handler + `res.finishStreaming()`)
//!
//! Error recovery is a first-class middleware (`wing.middleware.recover` / `recover_default`):
//! place it anywhere in the tuple so middlewares above it wrap error responses (preserving
//! headers and observing final status) and middlewares below it have their errors formatted
//! uniformly. Empty `.{}` automatically wraps the router with `recover_default`; non-empty
//! tuples must place an error boundary explicitly (enforced at comptime).

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");
const RouteTable = @import("RouteTable.zig");
const pipeline = @import("pipeline.zig");
const context_mod = @import("context.zig");
const router_mod = @import("router.zig");
const middleware = @import("middleware.zig");

pub const MinimalMiddlewares = struct { middleware.RecoverDefault };
pub const DefaultMiddlewares = struct {
    middleware.RequestId,
    middleware.Logger,
    middleware.RecoverDefault,
};

/// Builds an application type for `State` (may be `void`) and a single ordered middleware tuple
/// `Middlewares` (0-byte stateless values and/or caller-initialized stateful values).
pub fn App(comptime State: type, comptime Middlewares: type) type {
    comptime validateAppMiddlewares(Middlewares);
    const Ctx = context_mod.Context(State);
    const Chain = pipeline.Chain(Ctx, Middlewares);

    return struct {
        const Self = @This();
        pub const Context = Ctx;
        pub const StatePtr = Ctx.StatePtr;

        router: *const router_mod.Router(State),
        state: StatePtr,
        middlewares: Middlewares,

        /// Validates route-to-handler `extract.Path` parameter contracts and returns an initialized `App`.
        pub fn init(
            router: *const router_mod.Router(State),
            state: StatePtr,
            middlewares: Middlewares,
        ) RouteTable.ValidationError!Self {
            try router.validate();
            return .{
                .router = router,
                .state = state,
                .middlewares = middlewares,
            };
        }

        /// `falcon.Server.serve(&app)` handler entrypoint.
        pub fn serveHttp(
            self: *const Self,
            req: *falcon.Request,
            res: *falcon.Response,
        ) anyerror!void {
            var ctx: Ctx = .{
                .req = req,
                .res = res,
                .arena = req.arena,
                .io = req.io,
                .state = self.state,
            };
            try Chain.run(&self.middlewares, &ctx, RouteTerminal{ .app = self });
        }

        const RouteTerminal = struct {
            app: *const Self,

            pub fn call(self: RouteTerminal, ctx: *Ctx) anyerror!void {
                const table: *const RouteTable = &self.app.router.table;
                const path = ctx.req.path;

                if (table.matchWithHeadFallback(ctx.req.method, path, &ctx.params)) |ep| {
                    ctx.internal.endpoint = ep;
                    if (ep.options.resolvedMaxBodyBytes()) |limit| {
                        try ctx.req.body_reader.restrictMaxBytes(limit);
                    }
                    const res = if (ep.options.resolvedTimeout()) |limit|
                        runWithTimeout(ctx, ep, limit)
                    else
                        executeEndpoint(ctx, ep);

                    return res catch |err| {
                        if (err == error.MethodNotAllowed and ctx.internal.allowed_methods.count() == 0) {
                            ctx.internal.allowed_methods = allowedExcludingMethod(table, ctx.req.method, path);
                        }
                        return err;
                    };
                }

                // Unmatched: 405 + Allow if another method matches this path; else fallback or 404.
                const allowed = table.allowedMethods(path);
                if (allowed.count() > 0) {
                    ctx.internal.allowed_methods = allowed;
                    return error.MethodNotAllowed;
                }

                if (table.fallback_handler) |fb| {
                    try fb(@ptrCast(ctx));
                    try ctx.res.finishStreaming();
                    return;
                }

                return error.NotFound;
            }
        };

        inline fn executeEndpoint(ctx: *Ctx, ep: *const RouteTable.Endpoint) anyerror!void {
            try ep.execute(@ptrCast(ctx));
            try ctx.res.finishStreaming();
        }

        noinline fn runWithTimeout(
            ctx: *Ctx,
            ep: *const RouteTable.Endpoint,
            limit: zio.Duration,
        ) anyerror!void {
            var ac: zio.AutoCancel = .init;
            ac.set(.{ .duration = limit });
            const prev_timeout = ctx.internal.route_timeout;
            ctx.internal.route_timeout = &ac;
            defer ctx.internal.route_timeout = prev_timeout;

            const result = executeEndpoint(ctx, ep);
            if (result) |_| {
                ac.clear();
                if (ac.check(error.Canceled)) ctx.res.disableKeepAlive();
                return;
            } else |err| {
                return ctx.internal.claimRouteTimeout(ctx.req, ctx.res, &ac, err, false);
            }
        }
    };
}

/// Initializes an `App` from `&router`, `state` (`&state` or `{}` when `State == void`),
/// and a single ordered tuple of middleware values:
/// - Pass `.{}` for a minimal app with `wing.middleware.recover_default`.
/// - Non-empty tuples must include `wing.middleware.recover_default` or `wing.middleware.recover(onError)`
///   at the exact layer where errors should be converted to HTTP responses.
///
/// Example:
/// ```zig
/// var app = try wing.initApp(&router, &state, .{
///     wing.middleware.request_id,
///     wing.middleware.logger,
///     try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://app.example.com"} }),
///     wing.middleware.recover(jsonErrorEnvelope),
///     RateLimit{ .limiter = &state.limiter },
/// });
/// ```
pub fn initApp(
    router: anytype,
    state: anytype,
    middlewares: anytype,
) RouteTable.ValidationError!App(
    RouterState(@TypeOf(router)),
    InitMiddlewaresType(@TypeOf(middlewares)),
) {
    const State = comptime RouterState(@TypeOf(router));
    const Raw = @TypeOf(middlewares);
    const Mws = comptime InitMiddlewaresType(Raw);
    const AppT = App(State, Mws);

    if (comptime isEmptyTuple(Raw)) {
        return AppT.init(router, state, .{middleware.recover_default});
    }
    return AppT.init(router, state, middlewares);
}

/// Convenience initializer with `request_id -> logger -> recover_default`.
pub fn defaultApp(
    router: anytype,
    state: anytype,
) RouteTable.ValidationError!App(RouterState(@TypeOf(router)), DefaultMiddlewares) {
    return initApp(router, state, .{
        middleware.request_id,
        middleware.logger,
        middleware.recover_default,
    });
}

// ── Internal helpers ─────────────────────────────────────────────────────

fn allowedExcludingMethod(
    table: *const RouteTable,
    method: falcon.http.Method,
    path: []const u8,
) RouteTable.MethodSet {
    var allowed = table.allowedMethods(path);
    if (RouteTable.MethodSlot.fromFalcon(method)) |slot| {
        allowed.remove(slot);
        // Remove implicit HEAD fallback when GET itself was rejected and no explicit HEAD route exists.
        if (slot == .get and table.matchSlot(.head, path, null) == null) {
            allowed.remove(.head);
        }
    }
    return allowed;
}

fn RouterState(comptime RouterPtr: type) type {
    const info = @typeInfo(RouterPtr);
    if (info != .pointer or info.pointer.size != .one or !@hasDecl(info.pointer.child, "StateType")) {
        @compileError("wing.initApp expects `*const wing.Router(State)` as first argument, got " ++ @typeName(RouterPtr));
    }
    return info.pointer.child.StateType;
}

fn isEmptyTuple(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .@"struct" and info.@"struct".is_tuple and info.@"struct".field_types.len == 0;
}

fn InitMiddlewaresType(comptime Raw: type) type {
    const info = @typeInfo(Raw);
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("wing.initApp expects a middleware tuple (e.g. `.{ wing.middleware.request_id, wing.middleware.recover_default }`) or `.{}`, got " ++ @typeName(Raw));
    }
    if (info.@"struct".field_types.len == 0) {
        return MinimalMiddlewares;
    }
    return pipeline.RuntimeTuple(Raw);
}

fn validateAppMiddlewares(comptime Middlewares: type) void {
    pipeline.validateMiddlewaresTuple(Middlewares);
    if (!pipeline.hasErrorBoundary(Middlewares)) {
        @compileError("wing: non-empty middleware pipeline must include an error boundary " ++
            "(e.g. `wing.middleware.recover_default` or `wing.middleware.recover(onError)`) " ++
            "so error-handling placement is explicit");
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

test "allowedExcludingMethod removes implicit HEAD when GET is rejected on GET-only route" {
    var table = RouteTable.init(std.testing.allocator);
    defer table.deinit();

    const H = struct {
        fn noop(_: *anyopaque) anyerror!void {}
    };

    try table.add(.get, "/only-get", H.noop, .{});
    try table.add(.post, "/only-post", H.noop, .{});
    try table.add(.get, "/sse", H.noop, .{});
    try table.add(.post, "/sse", H.noop, .{});
    try table.add(.get, "/explicit-head", H.noop, .{});
    try table.add(.head, "/explicit-head", H.noop, .{});

    // Rejecting GET on a GET-only route must NOT emit fabricated `Allow: HEAD`.
    try std.testing.expectEqual(@as(usize, 0), allowedExcludingMethod(&table, .get, "/only-get").count());
    // Rejecting POST on a POST-only route must NOT emit fabricated `Allow: GET`.
    try std.testing.expectEqual(@as(usize, 0), allowedExcludingMethod(&table, .post, "/only-post").count());
    // Rejecting HEAD on GET+POST `/sse` emits exact `GET, POST`.
    const sse_allowed = allowedExcludingMethod(&table, .head, "/sse");
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("GET, POST", RouteTable.formatAllowHeader(sse_allowed, &buf));
    // Rejecting GET when an explicit HEAD route exists preserves HEAD.
    const head_allowed = allowedExcludingMethod(&table, .get, "/explicit-head");
    try std.testing.expectEqualStrings("HEAD", RouteTable.formatAllowHeader(head_allowed, &buf));
}
