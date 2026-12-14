//! Sanitized access logger middleware (L5).
//!
//! - `logger`: emits a single structured line per request on `std.log.scoped(.wing)`
//!   (deferred field extraction when the status's log level is disabled; zero timer
//!   overhead if `.wing` `.err` logging is disabled at comptime).
//! - `loggerWith(sink)`: passes a zero-allocation `AccessLog` value to a custom sink
//!   (a plain `fn (AccessLog) void`, or a stateful/stateless struct value or pointer
//!   declaring `pub fn log(...) void`) to avoid `std.log`'s global stderr mutex under
//!   high multi-core concurrency without forcing global singletons.
//! - Sanitizes paths (truncated to 256 B, NEVER logs query strings by default).
//! - Log levels: `5xx` (except `503`/`504`) or uncaught non-engine error -> `.err`;
//!   `4xx`, `503`, `504`, or engine error -> `.warn`; `2xx`/`3xx` -> `.info`.

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");

const max_log_path_bytes: usize = 256;
const ns_per_us: u64 = 1000;

/// Zero-allocation access log record passed to `loggerWith(sink)`.
/// String slices (`method`, `path`, `pattern`, `request_id`) are valid only during the sink call.
pub const AccessLog = struct {
    level: std.log.Level,
    method: []const u8,
    path: []const u8,
    pattern: []const u8,
    status: u16,
    bytes: u64,
    duration: zio.Duration,
    request_id: []const u8,
    conn_id: u64,
    err: ?anyerror,
};

const SinkSpec = struct {
    kind: enum { fn_ptr, method },
    pass_ctx: bool = false,
    deref: bool = false,
};

fn SinkStorage(comptime T: type) type {
    return if (@typeInfo(T) == .@"fn") *const T else T;
}

fn inspectSink(comptime Sink: type) SinkSpec {
    switch (@typeInfo(Sink)) {
        .pointer => |p| {
            if (p.size != .one) {
                @compileError("wing.middleware.loggerWith: expected `fn (AccessLog) void` or an object value/pointer with `pub fn log(self, ...) void`, got " ++ @typeName(Sink));
            }
            if (@typeInfo(p.child) == .@"fn") {
                const fn_info = @typeInfo(p.child).@"fn";
                if (fn_info.param_types.len != 1 or fn_info.param_types[0] != AccessLog or fn_info.return_type != void) {
                    @compileError("wing.middleware.loggerWith: function sink must have signature `fn (AccessLog) void`, got " ++ @typeName(p.child));
                }
                return .{ .kind = .fn_ptr };
            }
            var spec = inspectObjectSink(p.child, !p.attrs.@"const");
            spec.deref = true;
            return spec;
        },
        .@"struct", .@"union", .@"enum" => return inspectObjectSink(Sink, false),
        else => @compileError("wing.middleware.loggerWith: expected `fn (AccessLog) void` or an object with `pub fn log(self, ...) void`, got " ++ @typeName(Sink)),
    }
}

fn inspectObjectSink(comptime S: type, comptime is_mut_ptr: bool) SinkSpec {
    if (!@hasDecl(S, "log") or @typeInfo(@TypeOf(S.log)) != .@"fn") {
        @compileError("wing.middleware.loggerWith: sink " ++ @typeName(S) ++
            " must declare `pub fn log(self: *const " ++ @typeName(S) ++ ", rec: AccessLog) void` (or optional 3rd `ctx` arg)");
    }
    const fn_info = @typeInfo(@TypeOf(S.log)).@"fn";
    if (fn_info.return_type != void) {
        @compileError("wing.middleware.loggerWith: " ++ @typeName(S) ++ ".log must return `void`");
    }
    const params = fn_info.param_types;
    if (params.len != 2 and params.len != 3) {
        @compileError("wing.middleware.loggerWith: " ++ @typeName(S) ++
            ".log must take `(self, rec: AccessLog)` or `(self, rec: AccessLog, ctx)`");
    }
    if (params[0] == *S and !is_mut_ptr) {
        @compileError("wing.middleware.loggerWith: " ++ @typeName(S) ++
            ".log takes mutable `*" ++ @typeName(S) ++ "`; pass `loggerWith(&sink)` or change `self` to `*const " ++ @typeName(S) ++ "`");
    }
    if (params[1] != AccessLog) {
        @compileError("wing.middleware.loggerWith: " ++ @typeName(S) ++ ".log second parameter must be `AccessLog`");
    }
    return .{
        .kind = .method,
        .pass_ctx = params.len == 3,
    };
}

fn callSink(comptime Sink: type, sink: *const Sink, rec: AccessLog, ctx: anytype) void {
    const spec = comptime inspectSink(Sink);
    switch (spec.kind) {
        .fn_ptr => sink.*(rec),
        .method => {
            const self_ptr = if (spec.deref) sink.* else sink;
            if (spec.pass_ctx) self_ptr.log(rec, ctx) else self_ptr.log(rec);
        },
    }
}

/// Access-logger middleware type dispatching zero-allocation `AccessLog` records to `Sink`.
/// Supports two forms:
/// - Function pointer: `fn (AccessLog) void`
/// - Object value or pointer declaring `pub fn log(self, rec: AccessLog) void` or `pub fn log(self, rec: AccessLog, ctx) void`
pub fn LoggerWith(comptime Sink: type) type {
    comptime _ = inspectSink(Sink);
    return struct {
        const Self = @This();
        sink: Sink,

        pub fn run(self: *const Self, ctx: anytype, next: anytype) anyerror!void {
            return runLogged(Sink, &self.sink, ctx, next);
        }
    };
}

/// Returns an access-logger middleware value dispatching zero-allocation `AccessLog` records to `sink`.
/// Accepts a function (`fn (AccessLog) void`) or an object value/pointer declaring `pub fn log(self, ...) void`.
pub fn loggerWith(sink: anytype) LoggerWith(SinkStorage(@TypeOf(sink))) {
    return .{ .sink = if (@typeInfo(@TypeOf(sink)) == .@"fn") &sink else sink };
}

/// Default stateless access logger writing to `std.log.scoped(.wing)`.
pub const Logger = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        if (comptime !std.log.logEnabled(.err, .wing)) {
            return next.call(ctx);
        }
        return runLogged(void, null, ctx, next);
    }
};

/// Zero-sized `Logger` middleware value for direct use in `wing.initApp`'s middleware tuple.
pub const logger: Logger = .{};

inline fn runLogged(comptime Sink: type, sink: ?*const Sink, ctx: anytype, next: anytype) anyerror!void {
    var stopwatch = zio.Stopwatch.start();

    next.call(ctx) catch |err| {
        const level: std.log.Level = if (falcon.isEngineError(ctx.req, ctx.res, err)) .warn else .err;
        emitRecord(Sink, sink, ctx, level, &stopwatch, err);
        return err;
    };

    const status_num: u16 = if (ctx.res.status()) |s| @backingInt(s) else 0;
    const level = levelForStatus(status_num);
    const CtxT = @TypeOf(ctx.*);
    const handled_err: ?anyerror = if (@hasDecl(CtxT, "handledError"))
        ctx.handledError()
    else if (@hasField(CtxT, "handled_error"))
        ctx.handled_error
    else
        null;
    emitRecord(Sink, sink, ctx, level, &stopwatch, handled_err);
}

inline fn emitRecord(
    comptime Sink: type,
    sink: ?*const Sink,
    ctx: anytype,
    level: std.log.Level,
    stopwatch: *zio.Stopwatch,
    err: ?anyerror,
) void {
    if (Sink == void and !isLevelEnabled(level)) return;
    const status_num: u16 = if (ctx.res.status()) |s| @backingInt(s) else 0;
    const rec = buildRecord(ctx, level, status_num, stopwatch.read(), err);
    if (Sink == void) emitStdLog(rec) else callSink(Sink, sink.?, rec, ctx);
}

fn buildRecord(
    ctx: anytype,
    level: std.log.Level,
    status_num: u16,
    duration: zio.Duration,
    err: ?anyerror,
) AccessLog {
    const CtxT = @TypeOf(ctx.*);
    const pattern: []const u8 = if (@hasDecl(CtxT, "routePattern"))
        ctx.routePattern() orelse "-"
    else if (@hasField(CtxT, "endpoint"))
        if (ctx.endpoint) |ep| ep.pattern else "-"
    else
        "-";
    return .{
        .level = level,
        .method = ctx.req.method.asSlice(),
        .path = truncatePath(ctx.req.path),
        .pattern = pattern,
        .status = status_num,
        .bytes = ctx.res.bytesWritten(),
        .duration = duration,
        .request_id = if (ctx.request_id.len > 0) ctx.request_id else "-",
        .conn_id = ctx.req.conn_info.conn_id,
        .err = err,
    };
}

fn emitStdLog(rec: AccessLog) void {
    const log = std.log.scoped(.wing);
    const dur = roundToMicros(rec.duration);
    inline for (.{ .err, .warn, .info, .debug }) |lvl| {
        if (rec.level == lvl) {
            const logFn = @field(log, @tagName(lvl));
            if (rec.err) |err| {
                logFn(
                    "{s} {s} route={s} status={d} bytes={d} dur={f} req_id={s} conn={d} err={t}",
                    .{ rec.method, rec.path, rec.pattern, rec.status, rec.bytes, dur, rec.request_id, rec.conn_id, err },
                );
            } else {
                logFn(
                    "{s} {s} route={s} status={d} bytes={d} dur={f} req_id={s} conn={d}",
                    .{ rec.method, rec.path, rec.pattern, rec.status, rec.bytes, dur, rec.request_id, rec.conn_id },
                );
            }
            return;
        }
    }
}

fn isLevelEnabled(level: std.log.Level) bool {
    return switch (level) {
        .err => comptime std.log.logEnabled(.err, .wing),
        .warn => comptime std.log.logEnabled(.warn, .wing),
        .info => comptime std.log.logEnabled(.info, .wing),
        .debug => comptime std.log.logEnabled(.debug, .wing),
    };
}

fn levelForStatus(status_num: u16) std.log.Level {
    if (status_num >= 500 and status_num != 503 and status_num != 504) return .err;
    if (status_num >= 400) return .warn;
    return .info;
}

fn truncatePath(path: []const u8) []const u8 {
    return if (path.len > max_log_path_bytes) path[0..max_log_path_bytes] else path;
}

fn roundToMicros(d: zio.Duration) zio.Duration {
    const ns = d.toNanoseconds();
    return zio.Duration.fromNanoseconds((ns +| (ns_per_us / 2)) / ns_per_us * ns_per_us);
}

test "logger: roundToMicros keeps adaptive us/ms/s units and truncatePath bounds length" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { ns: u64, expected: []const u8 }{
        .{ .ns = 400, .expected = "0s" },
        .{ .ns = 1_499, .expected = "1us" },
        .{ .ns = 530_123, .expected = "530us" },
        .{ .ns = 21_537_042, .expected = "21.537ms" },
        .{ .ns = 1_500_000_000, .expected = "1.5s" },
    };
    for (cases) |c| {
        const rounded = roundToMicros(zio.Duration.fromNanoseconds(c.ns));
        const out = try std.fmt.bufPrint(&buf, "{f}", .{rounded});
        try std.testing.expectEqualStrings(c.expected, out);
    }

    const long_path: [512]u8 = @splat('a');
    try std.testing.expectEqual(max_log_path_bytes, truncatePath(&long_path).len);

    try std.testing.expectEqual(std.log.Level.info, levelForStatus(200));
    try std.testing.expectEqual(std.log.Level.info, levelForStatus(304));
    try std.testing.expectEqual(std.log.Level.warn, levelForStatus(404));
    try std.testing.expectEqual(std.log.Level.warn, levelForStatus(503));
    try std.testing.expectEqual(std.log.Level.warn, levelForStatus(504));
    try std.testing.expectEqual(std.log.Level.err, levelForStatus(500));
    try std.testing.expectEqual(std.log.Level.err, levelForStatus(502));
}

test "loggerWith supports function sinks, stateful value/pointer sinks, and 3-param ctx sinks" {
    const FakeLocals = struct { user_id: ?u64 = null };
    const FakeCtx = struct { locals: FakeLocals = .{} };
    const rec: AccessLog = .{
        .level = .info,
        .method = "GET",
        .path = "/items/1",
        .pattern = "/items/:id",
        .status = 200,
        .bytes = 12,
        .duration = .fromMicroseconds(42),
        .request_id = "req-1",
        .conn_id = 7,
        .err = null,
    };
    const ctx: FakeCtx = .{ .locals = .{ .user_id = 99 } };

    // 1. Plain function sink
    const FnSink = struct {
        var count: u32 = 0;
        fn record(r: AccessLog) void {
            if (r.status == 200) count += 1;
        }
    };
    FnSink.count = 0;
    {
        const mw = loggerWith(FnSink.record);
        callSink(@TypeOf(mw.sink), &mw.sink, rec, &ctx);
        try std.testing.expectEqual(@as(u32, 1), FnSink.count);
    }

    // 2. Stateful value sink (explicit ownership, no globals)
    const StatefulSink = struct {
        hits: *u32,
        last_conn: *u64,
        pub fn log(self: *const @This(), r: AccessLog) void {
            self.hits.* += 1;
            self.last_conn.* = r.conn_id;
        }
    };
    var hits: u32 = 0;
    var last_conn: u64 = 0;
    {
        const mw = loggerWith(StatefulSink{ .hits = &hits, .last_conn = &last_conn });
        callSink(@TypeOf(mw.sink), &mw.sink, rec, &ctx);
        try std.testing.expectEqual(@as(u32, 1), hits);
        try std.testing.expectEqual(@as(u64, 7), last_conn);
    }

    // 3. Mutable pointer to stateful 3-param sink (supports atomics/mutexes and reads `ctx.locals`)
    const AuditSink = struct {
        seen_user: std.atomic.Value(u64) = .init(0),
        seen_status: std.atomic.Value(u16) = .init(0),
        pub fn log(self: *@This(), r: AccessLog, c: *const FakeCtx) void {
            self.seen_status.store(r.status, .monotonic);
            if (c.locals.user_id) |uid| {
                self.seen_user.store(uid, .monotonic);
            }
        }
    };
    var audit: AuditSink = .{};
    {
        const mw = loggerWith(&audit);
        callSink(@TypeOf(mw.sink), &mw.sink, rec, &ctx);
        try std.testing.expectEqual(@as(u16, 200), audit.seen_status.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 99), audit.seen_user.load(.monotonic));
    }

    // 4. Zero-sized object sink with `self` and 3-param `ctx`
    const ZeroSizedSink = struct {
        var saw_user: u64 = 0;
        var saw_ns: u64 = 0;
        pub fn log(_: *const @This(), r: AccessLog, c: *const FakeCtx) void {
            if (r.status == 200) {
                saw_user = c.locals.user_id orelse 0;
                saw_ns = r.duration.toNanoseconds();
            }
        }
    };
    ZeroSizedSink.saw_user = 0;
    ZeroSizedSink.saw_ns = 0;
    {
        var sub_us_rec = rec;
        sub_us_rec.duration = .fromNanoseconds(400);
        const mw = loggerWith(ZeroSizedSink{});
        callSink(@TypeOf(mw.sink), &mw.sink, sub_us_rec, &ctx);
        try std.testing.expectEqual(@as(u64, 99), ZeroSizedSink.saw_user);
        try std.testing.expectEqual(@as(u64, 400), ZeroSizedSink.saw_ns);
    }
}
