//! Composable error-boundary middleware (`wing.middleware.recover` / `recover_default`, L5).
//!
//! Place `recover` anywhere in `wing.initApp`'s single middleware tuple (or inside `router.scope`
//! for per-group error rendering such as HTML error pages vs JSON API envelopes):
//! - Middlewares BEFORE `recover` wrap error responses too (`request_id`, `logger`, `Cors`).
//! - Middlewares and routes AFTER `recover` have their uncommitted non-engine errors caught,
//!   dirty inner response headers rolled back with zero heap allocation via
//!   `falcon.Response.headerMark()` / `rollbackHeadersUncommitted()`, `ctx.handledError()`
//!   recorded for outer loggers, protocol invariants applied (`413 disableKeepAlive`,
//!   `405 Allow`, `426 Upgrade` / `Connection: Upgrade` / `Sec-WebSocket-Version: 13`,
//!   `ShieldGuard` on route timeout), and rendered by `handler`.
//! - Engine, transport, cancellation, or already-committed errors (`falcon.isEngineError`) always
//!   propagate untouched to `falcon`.

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");
const RouteTable = @import("../RouteTable.zig");

const max_shielded_reply_write: zio.Duration = .fromSeconds(2);

/// Default semantic error -> HTTP status mapping used by `defaultErrorHandler`.
pub fn defaultErrorStatus(err: anyerror) falcon.http.Status {
    return switch (err) {
        error.MissingQueryParam,
        error.InvalidQueryParam,
        error.MissingPathParam,
        error.InvalidPathParam,
        error.MissingHeader,
        error.InvalidHeader,
        error.InvalidJsonBody,
        error.MissingFormField,
        error.InvalidFormField,
        error.InvalidMultipartBody,
        error.BadRequest,
        => .bad_request,
        error.UpgradeRequired,
        error.UnsupportedVersion,
        error.UpgradeNotSupported,
        => .upgrade_required,
        error.UnsupportedMediaType => .unsupported_media_type,
        error.ContentTooLarge => .payload_too_large,
        error.MethodNotAllowed => .method_not_allowed,
        error.NotFound => .not_found,
        error.Unauthorized => .unauthorized,
        error.Forbidden => .forbidden,
        error.TooManyRequests => .too_many_requests,
        error.ServiceUnavailable => .service_unavailable,
        error.RequestTimeout => .gateway_timeout,
        else => .internal_server_error,
    };
}

/// Default plain-text error response writer using `defaultErrorStatus`.
pub fn defaultErrorHandler(ctx: anytype, err: anyerror) anyerror!void {
    const status = defaultErrorStatus(err);
    try ctx.res.text(status, status.phrase() orelse "Error");
}

/// Zero-sized internal default error handler backing `recover_default`.
const DefaultHandler = struct {
    pub fn handle(_: *const @This(), ctx: anytype, err: anyerror) anyerror!void {
        return defaultErrorHandler(ctx, err);
    }
};

const HandlerSpec = struct {
    kind: enum { fn_ptr, method },
    deref: bool = false,
};

fn HandlerStorage(comptime T: type) type {
    return if (@typeInfo(T) == .@"fn") *const T else T;
}

fn validateReturnType(comptime owner: []const u8, comptime maybe_ret: ?type) void {
    const Ret = maybe_ret orelse @compileError(owner ++ " return type cannot be generic");
    const payload = if (@typeInfo(Ret) == .error_union) @typeInfo(Ret).error_union.payload else Ret;
    if (payload != void) {
        @compileError(owner ++ " must return `void` or `!void`, got " ++ @typeName(Ret));
    }
}

fn inspectHandler(comptime Handler: type) HandlerSpec {
    switch (@typeInfo(Handler)) {
        .pointer => |p| {
            if (p.size != .one) {
                @compileError("wing.middleware.recover: expected `fn (*Ctx, anyerror) !void` or an object value/pointer with `pub fn handle(self, ctx, err) !void`, got " ++ @typeName(Handler));
            }
            if (@typeInfo(p.child) == .@"fn") {
                const fn_info = @typeInfo(p.child).@"fn";
                if (fn_info.param_types.len != 2 or fn_info.param_types[1] != anyerror) {
                    @compileError("wing.middleware.recover: function handler must take `(ctx: *Ctx, err: anyerror) !void`, got " ++ @typeName(p.child));
                }
                if (fn_info.param_types[0] == null) {
                    @compileError("wing.middleware.recover: generic function handler cannot be stored by pointer; use a concrete `*Ctx` parameter or an object declaring `pub fn handle(self: *const @This(), ctx: anytype, err: anyerror) !void`");
                }
                validateReturnType("wing.middleware.recover: function handler", fn_info.return_type);
                return .{ .kind = .fn_ptr };
            }
            var spec = inspectObjectHandler(p.child, !p.attrs.@"const");
            spec.deref = true;
            return spec;
        },
        .@"struct", .@"union", .@"enum" => return inspectObjectHandler(Handler, false),
        else => @compileError("wing.middleware.recover: expected `fn (*Ctx, anyerror) !void` or an object with `pub fn handle(self, ctx, err) !void`, got " ++ @typeName(Handler)),
    }
}

fn inspectObjectHandler(comptime S: type, comptime is_mut_ptr: bool) HandlerSpec {
    if (!@hasDecl(S, "handle") or @typeInfo(@TypeOf(S.handle)) != .@"fn") {
        @compileError("wing.middleware.recover: handler " ++ @typeName(S) ++
            " must declare `pub fn handle(self: *const " ++ @typeName(S) ++ ", ctx, err: anyerror) !void`");
    }
    const fn_info = @typeInfo(@TypeOf(S.handle)).@"fn";
    validateReturnType("wing.middleware.recover: " ++ @typeName(S) ++ ".handle", fn_info.return_type);
    const params = fn_info.param_types;
    if (params.len != 3) {
        @compileError("wing.middleware.recover: " ++ @typeName(S) ++
            ".handle must take 3 params `(self, ctx, err: anyerror)`");
    }
    if (params[0] == *S and !is_mut_ptr) {
        @compileError("wing.middleware.recover: " ++ @typeName(S) ++
            ".handle takes mutable `*" ++ @typeName(S) ++ "`; pass `recover(&handler)` or change `self` to `*const " ++ @typeName(S) ++ "`");
    }
    if (params[2] != anyerror) {
        @compileError("wing.middleware.recover: " ++ @typeName(S) ++ ".handle last parameter must be `anyerror`");
    }
    return .{ .kind = .method };
}

fn callHandler(comptime Handler: type, handler: *const Handler, ctx: anytype, err: anyerror) anyerror!void {
    const spec = comptime inspectHandler(Handler);
    const res = switch (spec.kind) {
        .fn_ptr => handler.*(ctx, err),
        .method => (if (spec.deref) handler.* else handler).handle(ctx, err),
    };
    if (@typeInfo(@TypeOf(res)) == .error_union) try res;
}

/// Error-boundary middleware type wrapping `Handler`.
/// Declares `is_error_boundary = true` so `wing.initApp` recognizes it at comptime.
pub fn Recover(comptime Handler: type) type {
    comptime _ = inspectHandler(Handler);

    return struct {
        const Self = @This();
        pub const is_error_boundary = true;

        handler: Handler,

        pub fn run(self: *const Self, ctx: anytype, next: anytype) anyerror!void {
            const mark = ctx.res.headerMark();

            next.call(ctx) catch |err| {
                // If an active per-route `AutoCancel` fired inside this scope, claim it here
                // via the shared control-plane state machine so scoped `recover` renders the
                // route's 504 while preserving external `Server.shutdown()` cancellation priority.
                const effective_err = if (@hasField(@TypeOf(ctx.*), "internal") and
                    @hasDecl(@TypeOf(ctx.internal), "claimRouteTimeout"))
                blk: {
                    break :blk if (ctx.internal.route_timeout) |ac|
                        ctx.internal.claimRouteTimeout(ctx.req, ctx.res, ac, err, true)
                    else
                        err;
                } else err;

                // Engine, transport, cancellation, or already-committed errors must reach Falcon untouched.
                if (falcon.isEngineError(ctx.req, ctx.res, effective_err)) return effective_err;

                try self.handleError(ctx, mark, effective_err);
            };
        }

        noinline fn handleError(
            self: *const Self,
            ctx: anytype,
            mark: falcon.Response.HeaderMark,
            err: anyerror,
        ) anyerror!void {
            try ctx.res.rollbackHeadersUncommitted(mark);
            ctx.internal.handled_error = err;

            if (err == error.ContentTooLarge) {
                ctx.res.disableKeepAlive();
            } else if (err == error.MethodNotAllowed) {
                try applyAllowHeader(ctx);
            } else if (defaultErrorStatus(err) == .upgrade_required) {
                try applyUpgradeRequiredHeaders(ctx.res, err);
            }

            const shield: ?ShieldGuard = if (ctx.internal.need_shield) blk: {
                ctx.internal.need_shield = false;
                break :blk ShieldGuard.enter(ctx.res);
            } else null;
            defer if (shield) |g| g.leave();
            // If an inner `recover` fails before committing, preserve `need_shield` for outer `recover`.
            errdefer if (shield != null) {
                ctx.internal.need_shield = true;
            };

            try callHandler(Handler, &self.handler, ctx, err);
            if (!ctx.res.isCommitted()) {
                if (ctx.res.status()) |status| {
                    try ctx.res.empty(status);
                } else {
                    try defaultErrorHandler(ctx, err);
                }
            }
            try ctx.res.finishStreaming();
        }
    };
}

/// Default zero-sized error-boundary middleware type using `defaultErrorHandler`.
pub const RecoverDefault = Recover(DefaultHandler);

/// Zero-sized default error-boundary middleware value for direct use in `wing.initApp` or `router.scope`.
pub const recover_default: RecoverDefault = .{ .handler = .{} };

/// Returns an error-boundary middleware value backed by `handler`:
/// - Concrete function `fn (*Ctx, anyerror) !void` (or `void` / `*const fn ...`)
/// - Object value or pointer (`&formatter`) declaring `pub fn handle(self, ctx, err: anyerror) !void | void`
pub fn recover(handler: anytype) Recover(HandlerStorage(@TypeOf(handler))) {
    return .{ .handler = if (@typeInfo(@TypeOf(handler)) == .@"fn") &handler else handler };
}

// ── Internal helpers ─────────────────────────────────────────────────────

fn applyAllowHeader(ctx: anytype) !void {
    if (ctx.res.hasHeader("allow")) return;
    const allowed = ctx.allowedMethods();
    if (allowed.count() == 0) return;
    var buf: [96]u8 = undefined;
    try ctx.res.setHeader("Allow", RouteTable.formatAllowHeader(allowed, &buf));
}

/// RFC 9110 §15.5.22 & RFC 6455: `426 Upgrade Required` responses must advertise
/// `Upgrade` and `Connection: Upgrade`, and `UnsupportedVersion` must advertise
/// `Sec-WebSocket-Version: 13`.
fn applyUpgradeRequiredHeaders(res: *falcon.Response, err: anyerror) !void {
    if (!res.hasHeader("upgrade")) {
        try res.setHeader("Upgrade", "websocket");
    }
    if (!res.hasHeader("connection")) {
        try res.setHeader("Connection", "Upgrade");
    }
    if (err == error.UnsupportedVersion and !res.hasHeader("sec-websocket-version")) {
        try res.setHeader("Sec-WebSocket-Version", "13");
    }
}

/// Bounds write timeout (`<= 2s`), disables keep-alive, and shields a final error reply
/// after a consumed `AutoCancel` (zio v0.20.1 `checkAutoCancel` does not clear `cancel_debug.trace`).
const ShieldGuard = struct {
    res: *falcon.Response,
    prev_timeout: zio.Duration,

    fn enter(res: *falcon.Response) ShieldGuard {
        res.disableKeepAlive();
        const prev = res.writeTimeout();
        const bounded: zio.Duration = if (prev.toNanoseconds() == 0 or
            prev.toNanoseconds() > max_shielded_reply_write.toNanoseconds())
            max_shielded_reply_write
        else
            prev;
        res.setWriteTimeout(bounded) catch unreachable;
        zio.beginShield();
        return .{ .res = res, .prev_timeout = prev };
    }

    fn leave(self: ShieldGuard) void {
        zio.endShield();
        if (self.prev_timeout.toNanoseconds() > 0) {
            self.res.setWriteTimeout(self.prev_timeout) catch unreachable;
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

test "defaultErrorStatus maps every extract.Error to 4xx and standard semantic errors" {
    const extract = @import("../extract.zig");
    const err_names = @typeInfo(extract.Error).error_set.error_names.?;
    inline for (err_names) |ename| {
        const status = defaultErrorStatus(@field(anyerror, ename));
        const raw: u16 = @backingInt(status);
        try std.testing.expect(raw >= 400 and raw < 500);
    }

    try std.testing.expectEqual(falcon.http.Status.bad_request, defaultErrorStatus(error.InvalidJsonBody));
    try std.testing.expectEqual(falcon.http.Status.upgrade_required, defaultErrorStatus(error.UpgradeRequired));
    try std.testing.expectEqual(falcon.http.Status.upgrade_required, defaultErrorStatus(error.UnsupportedVersion));
    try std.testing.expectEqual(falcon.http.Status.upgrade_required, defaultErrorStatus(error.UpgradeNotSupported));
    try std.testing.expectEqual(falcon.http.Status.unsupported_media_type, defaultErrorStatus(error.UnsupportedMediaType));
    try std.testing.expectEqual(falcon.http.Status.payload_too_large, defaultErrorStatus(error.ContentTooLarge));
    try std.testing.expectEqual(falcon.http.Status.method_not_allowed, defaultErrorStatus(error.MethodNotAllowed));
    try std.testing.expectEqual(falcon.http.Status.not_found, defaultErrorStatus(error.NotFound));
    try std.testing.expectEqual(falcon.http.Status.unauthorized, defaultErrorStatus(error.Unauthorized));
    try std.testing.expectEqual(falcon.http.Status.forbidden, defaultErrorStatus(error.Forbidden));
    try std.testing.expectEqual(falcon.http.Status.too_many_requests, defaultErrorStatus(error.TooManyRequests));
    try std.testing.expectEqual(falcon.http.Status.service_unavailable, defaultErrorStatus(error.ServiceUnavailable));
    try std.testing.expectEqual(falcon.http.Status.gateway_timeout, defaultErrorStatus(error.RequestTimeout));
    try std.testing.expectEqual(falcon.http.Status.internal_server_error, defaultErrorStatus(error.UnexpectedFailure));
}

test "recover accepts concrete fn, zero-sized object, stateful value, and mutable pointer handlers" {
    const FakeCtx = struct { seen: ?anyerror = null };

    const FnH = struct {
        fn onErr(ctx: *FakeCtx, err: anyerror) !void {
            ctx.seen = err;
        }
    };
    const ZeroSizedH = struct {
        pub fn handle(_: *const @This(), ctx: anytype, err: anyerror) void {
            ctx.seen = err;
        }
    };
    const StatefulVal = struct {
        tag: *u32,
        pub fn handle(self: *const @This(), ctx: *FakeCtx, err: anyerror) !void {
            self.tag.* += 1;
            ctx.seen = err;
        }
    };
    const StatefulMut = struct {
        hits: std.atomic.Value(u32) = .init(0),
        pub fn handle(self: *@This(), ctx: *FakeCtx, err: anyerror) !void {
            _ = self.hits.fetchAdd(1, .monotonic);
            ctx.seen = err;
        }
    };

    try std.testing.expect(@sizeOf(RecoverDefault) == 0);
    try std.testing.expect(RecoverDefault.is_error_boundary);

    var ctx: FakeCtx = .{};
    const r_fn = recover(FnH.onErr);
    try callHandler(@TypeOf(r_fn.handler), &r_fn.handler, &ctx, error.NotFound);
    try std.testing.expectEqual(@as(?anyerror, error.NotFound), ctx.seen);

    const r_zero = recover(ZeroSizedH{});
    try callHandler(@TypeOf(r_zero.handler), &r_zero.handler, &ctx, error.Forbidden);
    try std.testing.expectEqual(@as(?anyerror, error.Forbidden), ctx.seen);

    var tag: u32 = 0;
    const r_val = recover(StatefulVal{ .tag = &tag });
    try callHandler(@TypeOf(r_val.handler), &r_val.handler, &ctx, error.TooManyRequests);
    try std.testing.expectEqual(@as(u32, 1), tag);
    try std.testing.expectEqual(@as(?anyerror, error.TooManyRequests), ctx.seen);

    var mut_h: StatefulMut = .{};
    const r_mut = recover(&mut_h);
    try callHandler(@TypeOf(r_mut.handler), &r_mut.handler, &ctx, error.ServiceUnavailable);
    try std.testing.expectEqual(@as(u32, 1), mut_h.hits.load(.monotonic));
    try std.testing.expectEqual(@as(?anyerror, error.ServiceUnavailable), ctx.seen);
}
