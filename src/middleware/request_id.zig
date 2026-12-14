//! Request ID middleware (`X-Request-Id`, L5).
//!
//! - Validates and passes through an incoming `X-Request-Id` header if it is 1..128
//!   ASCII bytes matching `[A-Za-z0-9._-]` (prevents log/header injection).
//! - Otherwise generates a unique 16-hex-char ID via a thread-local counter (zero
//!   cross-core atomic contention on the hot path), writes it to `ctx.res`, and sets
//!   `ctx.request_id` to the arena-owned header slice.
//! - Use `RequestIdWith(Hooks)` / `requestIdWith(hooks)` to plug in a custom ID
//!   generator (e.g. UUIDv7) and/or a `wrap(ctx, id, next)` scope hook (e.g. binding
//!   the request ID to a `zio.TaskLocal` in `wing-trace`) while inheriting Wing's
//!   header validation, passthrough, response header setting, and zero-alloc behavior.

const std = @import("std");

var process_seed: std.atomic.Value(u32) = .init(0);
var next_worker_slot: std.atomic.Value(u32) = .init(1);
threadlocal var tl_worker_prefix: u32 = 0;
threadlocal var tl_initialized: bool = false;
threadlocal var tl_seq: u32 = 0;

/// Bijective 32-bit mixer (Prospector/Murmur finalizer): distinct inputs always map
/// to distinct outputs, guaranteeing zero intra-process collisions across worker slots
/// while randomizing prefixes across restarts and pods.
fn mix32(x_in: u32) u32 {
    var x = x_in;
    x ^= x >> 16;
    x *%= 0x7feb352d;
    x ^= x >> 15;
    x *%= 0x846ca68b;
    x ^= x >> 16;
    return x;
}

fn ensureProcessSeed(io: ?std.Io) u32 {
    const existing = process_seed.load(.acquire);
    if (existing != 0) return existing;

    var seed: u32 = 0;
    if (io) |rt_io| {
        var bytes: [4]u8 = undefined;
        rt_io.random(&bytes);
        seed = std.mem.readInt(u32, &bytes, .little);
    }
    if (seed == 0) seed = 0x9e3779b9;
    return process_seed.cmpxchgStrong(0, seed, .acq_rel, .acquire) orelse seed;
}

fn nextId(io: ?std.Io) u64 {
    if (!tl_initialized) {
        const slot = next_worker_slot.fetchAdd(1, .monotonic);
        tl_worker_prefix = mix32(slot ^ ensureProcessSeed(io));
        tl_initialized = true;
    }
    const seq = tl_seq;
    tl_seq +%= 1;
    if (tl_seq == 0) {
        // Re-claim a fresh upper slot on 32-bit wrap-around to prevent ID reuse.
        const slot = next_worker_slot.fetchAdd(1, .monotonic);
        tl_worker_prefix = mix32(slot ^ ensureProcessSeed(io));
    }
    return (@as(u64, tl_worker_prefix) << 32) | seq;
}

const hex_digits = "0123456789abcdef";

inline fn formatHex64(id: u64, out: *[16]u8) []const u8 {
    var v = id;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        out[i] = hex_digits[@as(usize, @intCast(v & 0xF))];
        v >>= 4;
    }
    return out[0..16];
}

fn validateHooks(comptime Hooks: type) void {
    const info = @typeInfo(Hooks);
    if (info != .@"struct") {
        @compileError("wing.middleware.RequestIdWith: Hooks must be a struct type, got " ++ @typeName(Hooks));
    }
    if (@hasDecl(Hooks, "header_name")) {
        const hdr: []const u8 = Hooks.header_name;
        if (hdr.len == 0) {
            @compileError("wing.middleware.RequestIdWith: `header_name` must be non-empty");
        }
    }
    if (@hasDecl(Hooks, "generate")) {
        const fn_info = @typeInfo(@TypeOf(Hooks.generate));
        if (fn_info != .@"fn" or (fn_info.@"fn".param_types.len != 2 and fn_info.@"fn".param_types.len != 3)) {
            @compileError("wing.middleware.RequestIdWith: `generate` must take `(ctx, buf: []u8)` or `(self, ctx, buf: []u8)`");
        }
    }
    if (@hasDecl(Hooks, "wrap")) {
        const fn_info = @typeInfo(@TypeOf(Hooks.wrap));
        if (fn_info != .@"fn" or (fn_info.@"fn".param_types.len != 3 and fn_info.@"fn".param_types.len != 4)) {
            @compileError("wing.middleware.RequestIdWith: `wrap` must take `(ctx, id: []const u8, next)` or `(self, ctx, id: []const u8, next)`");
        }
    }
}

inline fn callGenerate(
    comptime Hooks: type,
    hooks: ?*const Hooks,
    ctx: anytype,
    buf: []u8,
) anyerror![]const u8 {
    const param_len = comptime @typeInfo(@TypeOf(Hooks.generate)).@"fn".param_types.len;
    const res = if (comptime param_len == 3)
        hooks.?.generate(ctx, buf)
    else
        Hooks.generate(ctx, buf);
    return if (@typeInfo(@TypeOf(res)) == .error_union) try res else res;
}

inline fn callWrap(
    comptime Hooks: type,
    hooks: ?*const Hooks,
    ctx: anytype,
    id: []const u8,
    next: anytype,
) anyerror!void {
    if (comptime !@hasDecl(Hooks, "wrap")) {
        return next.call(ctx);
    }
    const param_len = comptime @typeInfo(@TypeOf(Hooks.wrap)).@"fn".param_types.len;
    if (comptime param_len == 4) {
        return hooks.?.wrap(ctx, id, next);
    }
    return Hooks.wrap(ctx, id, next);
}

inline fn runWithHooks(
    comptime Hooks: type,
    hooks: ?*const Hooks,
    comptime header_name: []const u8,
    ctx: anytype,
    next: anytype,
) anyerror!void {
    if (ctx.req.header(header_name)) |incoming| {
        if (isValidRequestId(incoming)) {
            try ctx.res.setHeader(header_name, incoming);
            // `incoming` already borrows `ctx.req`'s request-lifetime header buffer.
            ctx.request_id = incoming;
            return callWrap(Hooks, hooks, ctx, incoming, next);
        }
    }

    if (comptime @hasDecl(Hooks, "generate")) {
        var buf: [128]u8 = undefined;
        const generated = try callGenerate(Hooks, hooks, ctx, &buf);
        try ctx.res.setHeader(header_name, generated);
    } else {
        const io: ?std.Io = if (@hasField(@TypeOf(ctx.*), "io")) ctx.io else null;
        const id = nextId(io);
        var buf: [16]u8 = undefined;
        const formatted = formatHex64(id, &buf);
        try ctx.res.setHeader(header_name, formatted);
    }

    const hdrs = ctx.res.headers();
    const stored_id = if (hdrs.len > 0 and std.ascii.eqlIgnoreCase(hdrs[hdrs.len - 1].name, header_name))
        hdrs[hdrs.len - 1].value
    else
        ctx.res.header(header_name).?;
    ctx.request_id = stored_id;
    return callWrap(Hooks, hooks, ctx, stored_id, next);
}

/// Configurable Request ID middleware parameterized by a comptime `Hooks` struct.
///
/// Optional declarations on `Hooks`:
/// - `pub const header_name: []const u8 = "X-Request-Id";`
/// - `pub fn generate(ctx, buf: []u8) []const u8` (or `![]const u8`, or stateful `generate(self, ctx, buf)`)
///   writing a custom ID into the 128 B stack `buf` when no valid incoming header is present.
/// - `pub fn wrap(ctx, id: []const u8, next) anyerror!void` (or stateful `wrap(self, ctx, id, next)`)
///   wrapping `next.call(ctx)` after `ctx.request_id` and the response header are set
///   (e.g. binding `id` into a `zio.TaskLocal` in `wing-trace`).
pub fn RequestIdWith(comptime Hooks: type) type {
    comptime validateHooks(Hooks);
    const has_fields = comptime @typeInfo(Hooks).@"struct".field_types.len > 0;
    const hdr_name: []const u8 = comptime if (@hasDecl(Hooks, "header_name")) Hooks.header_name else "X-Request-Id";

    if (!has_fields) {
        return struct {
            pub fn run(ctx: anytype, next: anytype) anyerror!void {
                return runWithHooks(Hooks, null, hdr_name, ctx, next);
            }
        };
    }

    return struct {
        const Self = @This();
        hooks: Hooks,

        pub fn run(self: *const Self, ctx: anytype, next: anytype) anyerror!void {
            return runWithHooks(Hooks, &self.hooks, hdr_name, ctx, next);
        }
    };
}

/// Returns a configured `RequestIdWith` middleware value from a hooks struct instance.
pub fn requestIdWith(hooks: anytype) RequestIdWith(@TypeOf(hooks)) {
    const H = @TypeOf(hooks);
    if (comptime @typeInfo(H).@"struct".field_types.len == 0) return .{};
    return .{ .hooks = hooks };
}

/// Default zero-sized `X-Request-Id` middleware type.
pub const RequestId = RequestIdWith(struct {});

/// Zero-sized `RequestId` middleware value for direct use in `wing.initApp`'s middleware tuple.
pub const request_id: RequestId = .{};

pub fn isValidRequestId(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '.' or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

test "isValidRequestId enforces charset and 1..128 byte length, and nextId is monotonic" {
    try std.testing.expect(isValidRequestId("req-123_abc.42"));
    try std.testing.expect(!isValidRequestId(""));
    try std.testing.expect(!isValidRequestId("bad space"));
    try std.testing.expect(!isValidRequestId("bad\r\ninject"));
    try std.testing.expect(!isValidRequestId("bad/slash"));
    const long_ok: [128]u8 = @splat('a');
    const long_bad: [129]u8 = @splat('a');
    try std.testing.expect(isValidRequestId(&long_ok));
    try std.testing.expect(!isValidRequestId(&long_bad));

    const a = nextId(null);
    const b = nextId(null);
    try std.testing.expectEqual(a + 1, b);
    try std.testing.expect(mix32(1) != mix32(2));
}

test "RequestIdWith supports custom generator, wrap hook, passthrough, and zero-sized stateless form" {
    const Hdr = struct { name: []const u8, value: []const u8 };
    const FakeReq = struct {
        incoming: ?[]const u8 = null,
        pub fn header(self: *const @This(), name: []const u8) ?[]const u8 {
            if (std.ascii.eqlIgnoreCase(name, "x-request-id")) return self.incoming;
            return null;
        }
    };
    const FakeRes = struct {
        buf: [128]u8 = undefined,
        hdr_storage: [1]Hdr = undefined,
        hdr_len: usize = 0,
        pub fn setHeader(self: *@This(), name: []const u8, val: []const u8) !void {
            @memcpy(self.buf[0..val.len], val);
            self.hdr_storage[0] = .{ .name = name, .value = self.buf[0..val.len] };
            self.hdr_len = 1;
        }
        pub fn headers(self: *const @This()) []const Hdr {
            return self.hdr_storage[0..self.hdr_len];
        }
        pub fn header(self: *const @This(), name: []const u8) ?[]const u8 {
            for (self.headers()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
            }
            return null;
        }
    };
    const FakeCtx = struct {
        req: *const FakeReq,
        res: *FakeRes,
        request_id: []const u8 = "",
        wrapped_id: []const u8 = "",
    };
    const Next = struct {
        seen_id: *[]const u8,
        pub fn call(self: @This(), ctx: *FakeCtx) anyerror!void {
            self.seen_id.* = ctx.request_id;
        }
    };

    const TraceHooks = struct {
        pub fn generate(_: *FakeCtx, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "uuidv7-fixed-0001", .{}) catch unreachable;
        }
        pub fn wrap(ctx: *FakeCtx, id: []const u8, next: anytype) anyerror!void {
            ctx.wrapped_id = id;
            return next.call(ctx);
        }
    };
    const TraceMw = RequestIdWith(TraceHooks);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(RequestId));
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(TraceMw));

    // Generated ID path
    var req1: FakeReq = .{ .incoming = "bad\r\ninject" };
    var res1: FakeRes = .{};
    var ctx1: FakeCtx = .{ .req = &req1, .res = &res1 };
    var seen1: []const u8 = "";
    try TraceMw.run(&ctx1, Next{ .seen_id = &seen1 });
    try std.testing.expectEqualStrings("uuidv7-fixed-0001", ctx1.request_id);
    try std.testing.expectEqualStrings("uuidv7-fixed-0001", ctx1.wrapped_id);
    try std.testing.expectEqualStrings("uuidv7-fixed-0001", seen1);

    // Valid incoming passthrough still calls `wrap` and sets response header
    var req2: FakeReq = .{ .incoming = "upstream-trace-99" };
    var res2: FakeRes = .{};
    var ctx2: FakeCtx = .{ .req = &req2, .res = &res2 };
    var seen2: []const u8 = "";
    try TraceMw.run(&ctx2, Next{ .seen_id = &seen2 });
    try std.testing.expectEqualStrings("upstream-trace-99", ctx2.request_id);
    try std.testing.expectEqualStrings("upstream-trace-99", ctx2.wrapped_id);
    try std.testing.expectEqualStrings("upstream-trace-99", res2.header("x-request-id").?);

    // Stateful `requestIdWith`
    const StatefulHooks = struct {
        prefix: []const u8,
        wrap_calls: *u32,
        pub fn generate(self: *const @This(), _: *FakeCtx, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "{s}-42", .{self.prefix}) catch unreachable;
        }
        pub fn wrap(self: *const @This(), ctx: *FakeCtx, id: []const u8, next: anytype) anyerror!void {
            self.wrap_calls.* += 1;
            ctx.wrapped_id = id;
            return next.call(ctx);
        }
    };
    var wrap_calls: u32 = 0;
    const smw = requestIdWith(StatefulHooks{ .prefix = "pod1", .wrap_calls = &wrap_calls });
    var req3: FakeReq = .{};
    var res3: FakeRes = .{};
    var ctx3: FakeCtx = .{ .req = &req3, .res = &res3 };
    var seen3: []const u8 = "";
    try smw.run(&ctx3, Next{ .seen_id = &seen3 });
    try std.testing.expectEqual(@as(u32, 1), wrap_calls);
    try std.testing.expectEqualStrings("pod1-42", seen3);
}
