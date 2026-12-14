//! Comptime handler binding (L4).
//!
//! Digests a handler's signature at comptime into a uniform `RouteTable.Handler` thunk:
//! - Optional `*Context(State)` first parameter (omit when not needed; access app state via `ctx.state`).
//! - Any number of head extractors (`pub fn fromRequestParts(ctx) !Self`).
//! - At most one body extractor (`pub fn fromRequest(ctx) !Self`), which must be last.
//! - Return value: `void`, `[]const u8` / `[]u8`, or any `struct`/`union`/`enum` declaring
//!   `pub fn toResponse(self, ctx) !void` (or `void`).

const std = @import("std");
const falcon = @import("falcon");
const context_mod = @import("context.zig");
const RouteTable = @import("RouteTable.zig");

pub fn bind(comptime State: type, comptime handler: anytype) RouteTable.Handler {
    return bindWithDefaultStatus(State, handler, .ok);
}

/// Collects comptime-known required path parameter names declared by any extractor
/// parameter on `handler` (via `pub const required_path_params: []const []const u8`).
/// Returned slice lives in static comptime memory (0 heap allocation, 0 request overhead).
pub fn requiredPathParams(comptime State: type, comptime handler: anytype) []const []const u8 {
    comptime {
        const Ctx = context_mod.Context(State);
        const H = @TypeOf(handler);
        const info = @typeInfo(H);
        if (info != .@"fn") return &.{};
        const param_types = info.@"fn".param_types;
        const start_idx: usize = if (param_types.len > 0 and param_types[0] == *Ctx) 1 else 0;

        var total: usize = 0;
        for (param_types[start_idx..]) |maybe_p| {
            const P = maybe_p orelse continue;
            if (hasRequiredPathParams(P)) {
                total += P.required_path_params.len;
            }
        }
        if (total == 0) return &.{};

        var names: [total][]const u8 = undefined;
        var unique: usize = 0;
        for (param_types[start_idx..]) |maybe_p| {
            const P = maybe_p orelse continue;
            if (!hasRequiredPathParams(P)) continue;
            for (P.required_path_params) |req| {
                var dup = false;
                for (names[0..unique]) |prev| {
                    if (std.mem.eql(u8, prev, req)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    names[unique] = req;
                    unique += 1;
                }
            }
        }
        const final = names[0..unique].*;
        return &final;
    }
}

fn hasRequiredPathParams(comptime P: type) bool {
    return switch (@typeInfo(P)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(P, "required_path_params"),
        else => false,
    };
}

/// Like `bind`, but uses `default_status` when the handler returns `void` (uncommitted),
/// `[]const u8`, or a responder implementing `toResponseWithDefault` (such as `respond.Json`,
/// `Text`, `Html`, `Bytes`) without an explicit status (used by `Router.fallback` with `.not_found`).
pub fn bindWithDefaultStatus(
    comptime State: type,
    comptime handler: anytype,
    comptime default_status: falcon.http.Status,
) RouteTable.Handler {
    const Ctx = context_mod.Context(State);
    const H = @TypeOf(handler);
    const info = @typeInfo(H);
    if (info != .@"fn") {
        @compileError("wing: route handler must be a function, got " ++ @typeName(H));
    }
    const fn_info = info.@"fn";
    const param_types = fn_info.param_types;
    const has_ctx = param_types.len > 0 and param_types[0] == *Ctx;
    const start_idx: usize = if (has_ctx) 1 else 0;

    comptime var body_consumer_at: ?usize = null;
    comptime {
        for (param_types[start_idx..], start_idx..) |maybe_p, i| {
            const P = maybe_p orelse @compileError(std.fmt.comptimePrint(
                "wing: handler parameter #{d} cannot be anytype/generic — extractor binding needs a concrete type",
                .{i + 1},
            ));
            switch (classify(Ctx, P, i)) {
                .body => {
                    if (body_consumer_at) |prev| @compileError(std.fmt.comptimePrint(
                        "wing: handler parameter #{d} ({s}) consumes the body, " ++
                            "but parameter #{d} already does — only one body extractor per handler",
                        .{ i + 1, @typeName(P), prev + 1 },
                    ));
                    body_consumer_at = i;
                },
                .parts => {},
            }
        }
        if (body_consumer_at) |at| {
            if (at != param_types.len - 1) {
                const P = param_types[at].?;
                @compileError(std.fmt.comptimePrint(
                    "wing: handler parameter #{d} ({s}) consumes the body and must be " ++
                        "the last parameter, but parameter #{d} comes after it",
                    .{ at + 1, @typeName(P), at + 2 },
                ));
            }
        }
        const Ret = fn_info.return_type orelse @compileError(
            "wing: handler return type cannot be generic",
        );
        validateReturn(Ret);
    }

    return struct {
        fn thunk(ptr: *anyopaque) anyerror!void {
            const ctx: *Ctx = @ptrCast(@alignCast(ptr));
            ctx.clearExtractDetail();
            var args: std.meta.ArgsTuple(H) = undefined;
            if (comptime has_ctx) {
                args[0] = ctx;
            }
            inline for (param_types[start_idx..], start_idx..) |maybe_p, i| {
                args[i] = try extractArg(Ctx, maybe_p.?, i, ctx);
            }
            const Ret = fn_info.return_type.?;
            const ret = @call(.auto, handler, args);
            try writeResponse(ctx, if (@typeInfo(Ret) == .error_union) try ret else ret, default_status);
        }
    }.thunk;
}

const ParamKind = enum { parts, body };

fn hasFnDecl(comptime T: type, comptime name: []const u8) bool {
    if (!@hasDecl(T, name)) return false;
    return @typeInfo(@TypeOf(@field(T, name))) == .@"fn";
}

fn isContextPointer(comptime P: type) bool {
    const pinfo = @typeInfo(P);
    if (pinfo != .pointer or pinfo.pointer.size != .one) return false;
    return switch (@typeInfo(pinfo.pointer.child)) {
        .@"struct" => @hasDecl(pinfo.pointer.child, "StateType") and @hasDecl(pinfo.pointer.child, "Locals"),
        else => false,
    };
}

fn classify(comptime Ctx: type, comptime P: type, comptime index: usize) ParamKind {
    if (P == *Ctx) {
        @compileError(std.fmt.comptimePrint(
            "wing: handler parameter #{d} (*Context) must be the first parameter when present",
            .{index + 1},
        ));
    }
    if (P == *const Ctx) {
        @compileError(std.fmt.comptimePrint(
            "wing: handler parameter #{d} (*const Context) must be mutable `*{s}` and placed first",
            .{ index + 1, @typeName(Ctx) },
        ));
    }
    if (isContextPointer(P)) {
        const OtherState = @typeInfo(P).pointer.child.StateType;
        @compileError(std.fmt.comptimePrint(
            "wing: handler parameter #{d} Context State mismatch — router uses `wing.Context({s})`, " ++
                "but handler takes `*{s}` (State `{s}`)",
            .{ index + 1, @typeName(Ctx.StateType), @typeName(@typeInfo(P).pointer.child), @typeName(OtherState) },
        ));
    }
    switch (@typeInfo(P)) {
        .@"struct", .@"union", .@"enum" => {
            const is_body = hasFnDecl(P, "fromRequest");
            const is_parts = hasFnDecl(P, "fromRequestParts");
            if (is_body and is_parts) {
                @compileError(std.fmt.comptimePrint(
                    "wing: handler parameter #{d} ({s}) declares both `fromRequest` and `fromRequestParts` — choose one",
                    .{ index + 1, @typeName(P) },
                ));
            }
            if (is_body) return .body;
            if (is_parts) return .parts;
        },
        else => {},
    }
    @compileError(std.fmt.comptimePrint(
        "wing: handler parameter #{d} ({s}) is not an extractor — expected a type with " ++
            "`pub fn fromRequestParts(ctx)` or `pub fn fromRequest(ctx)` (access app state via `ctx.state`)",
        .{ index + 1, @typeName(P) },
    ));
}

fn extractArg(
    comptime Ctx: type,
    comptime P: type,
    comptime index: usize,
    ctx: *Ctx,
) !P {
    return switch (comptime classify(Ctx, P, index)) {
        .body => P.fromRequest(ctx),
        .parts => P.fromRequestParts(ctx),
    };
}

fn isStringReturn(comptime T: type) bool {
    return T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8;
}

fn validateReturn(comptime Ret: type) void {
    const Payload = if (@typeInfo(Ret) == .error_union)
        @typeInfo(Ret).error_union.payload
    else
        Ret;
    if (Payload == void) return;
    if (isStringReturn(Payload)) return;
    switch (@typeInfo(Payload)) {
        .@"struct", .@"union", .@"enum" => {
            if (hasFnDecl(Payload, "toResponse")) {
                const fn_info = @typeInfo(@TypeOf(@field(Payload, "toResponse"))).@"fn";
                if (fn_info.param_types.len != 2) {
                    @compileError("wing: responder " ++ @typeName(Payload) ++
                        ".toResponse must take exactly 2 parameters `(self, ctx)`");
                }
                return;
            }
        },
        else => {},
    }
    @compileError("wing: handler return type " ++ @typeName(Payload) ++
        " is not convertible to a response — return void, []const u8, or a struct/union/enum " ++
        "with `pub fn toResponse(self, ctx) !void` (wing.respond.Json, wing.respond.Created, ...)");
}

fn writeResponse(ctx: anytype, payload: anytype, comptime default_status: falcon.http.Status) !void {
    const P = @TypeOf(payload);
    if (P == void) {
        if (!ctx.res.isCommitted()) {
            try ctx.res.empty(ctx.res.status() orelse default_status);
        }
        return;
    }
    if (comptime isStringReturn(P)) {
        try ctx.res.text(ctx.res.status() orelse default_status, payload);
        return;
    }
    const res = if (comptime hasFnDecl(P, "toResponseWithDefault"))
        payload.toResponseWithDefault(ctx, default_status)
    else
        payload.toResponse(ctx);
    if (@typeInfo(@TypeOf(res)) == .error_union) {
        try res;
    }
}
