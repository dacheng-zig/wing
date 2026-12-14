//! Comptime middleware pipeline composer (zero vtable / zero dynamic dispatch, L2).
//!
//! Accepts a plain tuple of middleware values (0-byte stateless structs or stateful
//! structs initialized explicitly by the caller):
//! - Stateless middleware: `pub fn run(ctx: anytype, next: anytype) anyerror!void`
//! - Stateful middleware:  `pub fn run(self: *const Self, ctx: anytype, next: anytype) anyerror!void`

const std = @import("std");

/// Returns `true` if middleware type `M` is stateful (3-parameter `run(self, ctx, next)`),
/// `false` if stateless (2-parameter `run(ctx, next)`).
pub fn isStateful(comptime M: type) bool {
    if (M == type) {
        @compileError("wing: middleware must be a struct value (e.g. `MyMiddleware{}`), got bare `type`");
    }
    const info = @typeInfo(M);
    if (info != .@"struct") {
        @compileError("wing: middleware must be a struct type, got " ++ @typeName(M));
    }
    if (!@hasDecl(M, "run")) {
        @compileError("wing: middleware " ++ @typeName(M) ++ " must declare `pub fn run(...) anyerror!void`");
    }
    const run_info = @typeInfo(@TypeOf(M.run));
    if (run_info != .@"fn") {
        @compileError("wing: middleware " ++ @typeName(M) ++ ".run must be a function");
    }
    return switch (run_info.@"fn".param_types.len) {
        2 => false,
        3 => true,
        else => @compileError("wing: middleware " ++ @typeName(M) ++
            ".run must take 2 parameters `(ctx, next)` (stateless) or 3 parameters `(self, ctx, next)` (stateful)"),
    };
}

/// Validates that `Tuple` is a tuple of middleware struct values (stateless or stateful).
pub fn validateMiddlewaresTuple(comptime Tuple: type) void {
    const info = @typeInfo(Tuple);
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("wing: `middlewares` must be a tuple of middleware values (e.g. `.{ mw1, mw2 }`), got " ++ @typeName(Tuple));
    }
    inline for (info.@"struct".field_types) |M| {
        _ = isStateful(M);
    }
}

/// Returns `true` when `Tuple` contains at least one error-boundary middleware
/// (declaring `pub const is_error_boundary = true`, such as `wing.middleware.recover(...)`).
pub fn hasErrorBoundary(comptime Tuple: type) bool {
    const info = @typeInfo(Tuple);
    if (info != .@"struct" or !info.@"struct".is_tuple) return false;
    inline for (info.@"struct".field_types) |M| {
        if (@typeInfo(M) == .@"struct" and @hasDecl(M, "is_error_boundary") and M.is_error_boundary) {
            return true;
        }
    }
    return false;
}

/// Normalizes an anonymous tuple literal type (whose comptime-known elements may be
/// `comptime` fields) into a concrete runtime `@Tuple` so `&mws[idx]` is always valid.
pub fn RuntimeTuple(comptime Tuple: type) type {
    comptime validateMiddlewaresTuple(Tuple);
    return @Tuple(@typeInfo(Tuple).@"struct".field_types);
}

/// Comptime-inlined middleware chain executing a tuple of middleware values before `terminal`.
/// `Terminal` must provide `pub fn call(self: @This(), ctx: *Ctx) anyerror!void`.
pub fn Chain(comptime Ctx: type, comptime Middlewares: type) type {
    comptime validateMiddlewaresTuple(Middlewares);
    const mw_types = @typeInfo(Middlewares).@"struct".field_types;

    return struct {
        pub fn run(
            mws: *const Middlewares,
            ctx: *Ctx,
            terminal: anytype,
        ) anyerror!void {
            return Step(0, @TypeOf(terminal)).exec(mws, ctx, terminal);
        }

        fn Step(comptime idx: usize, comptime Terminal: type) type {
            return struct {
                const Next = struct {
                    mws: *const Middlewares,
                    terminal: Terminal,

                    pub inline fn call(self: @This(), ctx: *Ctx) anyerror!void {
                        return Step(idx + 1, Terminal).exec(self.mws, ctx, self.terminal);
                    }
                };

                inline fn exec(mws: *const Middlewares, ctx: *Ctx, terminal: Terminal) anyerror!void {
                    if (idx == mw_types.len) {
                        return terminal.call(ctx);
                    }
                    const M = mw_types[idx];
                    const next: Next = .{ .mws = mws, .terminal = terminal };
                    if (comptime isStateful(M)) {
                        return M.run(&mws[idx], ctx, next);
                    } else {
                        return M.run(ctx, next);
                    }
                }
            };
        }
    };
}

/// Fuses a tuple of middleware values (stateless and/or runtime-initialized stateful values)
/// into a single `LayerType` backed by `pipeline.Chain` and owned by `arena` (zero allocation
/// when all middlewares in the tuple are zero-sized; returns `null` for empty `.{}`).
pub fn makeGroupLayer(
    comptime Ctx: type,
    comptime NextType: type,
    comptime LayerType: type,
    arena: std.mem.Allocator,
    middlewares: anytype,
) error{OutOfMemory}!?LayerType {
    const Raw = @TypeOf(middlewares);
    comptime validateMiddlewaresTuple(Raw);
    if (comptime @typeInfo(Raw).@"struct".field_types.len == 0) return null;

    const Mws = comptime RuntimeTuple(Raw);
    const C = Chain(Ctx, Mws);

    const TailAdapter = struct {
        next: NextType,

        pub inline fn call(self: @This(), ctx: *Ctx) anyerror!void {
            return self.next.call(@ptrCast(ctx));
        }
    };

    if (comptime @sizeOf(Mws) == 0) {
        const Runner = struct {
            fn run(_: ?*const anyopaque, ptr: *anyopaque, tail: NextType) anyerror!void {
                const ctx: *Ctx = @ptrCast(@alignCast(ptr));
                const empty_mws: Mws = undefined;
                return C.run(&empty_mws, ctx, TailAdapter{ .next = tail });
            }
        };
        return .{
            .run = Runner.run,
            .data = null,
            .data_size = 0,
            .data_align = .@"1",
        };
    }

    comptime {
        if (@sizeOf(Mws) > std.math.maxInt(u32)) {
            @compileError("wing: scope middleware tuple exceeds u32 size limit");
        }
    }
    const copy = try arena.create(Mws);
    copy.* = middlewares;

    const Runner = struct {
        fn run(data: ?*const anyopaque, ptr: *anyopaque, tail: NextType) anyerror!void {
            const mws: *const Mws = @ptrCast(@alignCast(data.?));
            const ctx: *Ctx = @ptrCast(@alignCast(ptr));
            return C.run(mws, ctx, TailAdapter{ .next = tail });
        }
    };
    return .{
        .run = Runner.run,
        .data = @ptrCast(copy),
        .data_size = @sizeOf(Mws),
        .data_align = .fromByteUnits(@alignOf(Mws)),
    };
}

// ── Tests ────────────────────────────────────────────────────────────────

test "pipeline: mixes stateless and stateful middleware values without vtables" {
    const TestCtx = struct {
        log: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), c: u8) void {
            self.log[self.len] = c;
            self.len += 1;
        }
    };

    const Stateless = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            ctx.push('A');
            try next.call(ctx);
            ctx.push('a');
        }
    };

    const Stateful = struct {
        byte: u8,

        pub fn run(self: *const @This(), ctx: anytype, next: anytype) anyerror!void {
            ctx.push(self.byte);
            try next.call(ctx);
            ctx.push(std.ascii.toLower(self.byte));
        }
    };

    const raw_mws = .{ Stateless{}, Stateful{ .byte = 'X' }, Stateful{ .byte = 'Q' } };
    const Mws = RuntimeTuple(@TypeOf(raw_mws));
    const mws: Mws = raw_mws;
    const C = Chain(TestCtx, Mws);

    const Terminal = struct {
        pub fn call(_: @This(), ctx: *TestCtx) anyerror!void {
            ctx.push('!');
        }
    };

    var ctx: TestCtx = .{};
    try C.run(&mws, &ctx, Terminal{});
    try std.testing.expectEqualStrings("AXQ!qxa", ctx.log[0..ctx.len]);
}
