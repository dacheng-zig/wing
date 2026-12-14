//! Single-generic request context (`wing.Context(State)`, L3).
//!
//! Targets `*falcon.Response` (`ctx.res`) directly as the sole response header source.
//! Keeps framework control-plane fields encapsulated in `ctx.internal` while exposing
//! read-only accessors (`extractDetail`, `handledError`, `allowedMethods`, `endpoint`,
//! `routePattern`) and zero-copy convenience helpers (`cookie`, `setCookie`, `queryParam`,
//! `bearerToken`, `authSchemeToken`).

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");
const RouteTable = @import("RouteTable.zig");
const cookie_mod = @import("cookie.zig");
const percent = @import("percent.zig");

/// Origin of an extractor validation error (zero-allocation diagnostic metadata).
pub const ExtractSource = enum {
    path,
    query,
    header,
    form,
    json,
    multipart,
};

/// Zero-allocation diagnostic recorded when a built-in extractor fails
/// (e.g. `MissingQueryParam`, `InvalidPathParam`, `InvalidJsonBody`), read via `ctx.extractDetail()`.
/// `field` is always a comptime-known struct field or header name (`""` for whole-body errors).
pub const ExtractDetail = struct {
    source: ExtractSource,
    field: []const u8 = "",
};

pub fn Context(comptime State: type) type {
    if (State == void) return ContextImpl(void, void, void);
    return switch (@typeInfo(State)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(State, "Locals"))
            ContextImpl(State, *State, State.Locals)
        else
            ContextImpl(State, *State, void),
        else => ContextImpl(State, *State, void),
    };
}

fn ContextImpl(comptime State: type, comptime StateField: type, comptime LocalsT: type) type {
    comptime validateLocalsType(LocalsT);

    return struct {
        const Self = @This();
        pub const StateType = State;
        pub const StatePtr = StateField;
        /// Optional per-request typed locals declared via `State.Locals` (defaults to `void`, 0 bytes).
        pub const Locals = LocalsT;

        /// Framework-managed per-request control plane (not part of the stable user-mutated surface).
        pub const Internal = struct {
            endpoint: ?*const RouteTable.Endpoint = null,
            /// Active per-route `AutoCancel` timer armed by `App` so scoped `recover` can render
            /// route timeouts while preserving external `Server.shutdown()` cancellation priority.
            route_timeout: ?*zio.AutoCancel = null,
            /// Optional zero-allocation diagnostic set when a built-in extractor rejects input.
            extract_detail: ?ExtractDetail = null,
            /// Application or timeout error handled by `recover` for outer `logger` observability.
            handled_error: ?anyerror = null,
            /// Allowed HTTP methods recorded by the router on `405 Method Not Allowed` for `recover` to emit `Allow`.
            allowed_methods: RouteTable.MethodSet = .{},
            /// Set when per-route `AutoCancel` fired so `recover` shields the final error reply.
            need_shield: bool = false,

            /// Single source of truth shared by `App.runWithTimeout` and `middleware.recover`
            /// to claim a triggered per-route `AutoCancel` timer and map it consistently to
            /// `error.RequestTimeout` while preserving external `Server.shutdown()` cancel priority.
            pub fn claimRouteTimeout(
                self: *Internal,
                req: *const falcon.Request,
                res: *falcon.Response,
                ac: *zio.AutoCancel,
                err: anyerror,
                only_if_triggered: bool,
            ) anyerror {
                const is_cancel_err = err == error.Canceled or
                    (err == error.ReadFailed and if (req.transportError()) |te| te == error.Canceled else false);
                if (only_if_triggered and !is_cancel_err and !ac.triggered.load(.acquire)) {
                    return err;
                }
                ac.clear();
                if (!ac.check(error.Canceled)) return err;

                // Writing `100 Continue` failed mid-stream: Falcon forbids any further final response.
                if (err == error.ContinueFailed) {
                    res.abort();
                    return err;
                }

                self.need_shield = true;
                if (is_cancel_err) {
                    if (res.isCommitted()) {
                        self.handled_error = error.RequestTimeout;
                        res.abort();
                    } else {
                        res.disableKeepAlive();
                    }
                    return error.RequestTimeout;
                }

                res.disableKeepAlive();
                return err;
            }
        };

        req: *falcon.Request,
        res: *falcon.Response,
        arena: std.mem.Allocator,
        io: std.Io,
        state: StateField,
        /// Request identifier set by `middleware.request_id` (or external tracing middleware).
        request_id: []const u8 = "",
        /// Framework-managed control state; use public accessors (`extractDetail`, `handledError`, etc.).
        internal: Internal = .{},
        /// Per-request strongly typed local storage (0 bytes when `State` omits `pub const Locals`).
        /// Keep `State.Locals` small (IDs/pointers); allocate larger per-request buffers in `ctx.arena`.
        locals: LocalsT = if (LocalsT == void) {} else .{},
        /// Placed last so the 520 B inline path-param buffer never splits hot fields across cache lines
        /// on static routes.
        params: RouteTable.PathParams = .{},

        comptime {
            if (LocalsT == void) {
                if (@offsetOf(Self, "params") > 128) {
                    @compileError(std.fmt.comptimePrint(
                        "Context hot prefix ({d} B) exceeds 128 B (2 cache lines) budget",
                        .{@offsetOf(Self, "params")},
                    ));
                }
                if (@sizeOf(Self) > 648) {
                    @compileError(std.fmt.comptimePrint(
                        "Context size ({d} B) exceeds 648 B budget",
                        .{@sizeOf(Self)},
                    ));
                }
            }
        }

        /// Returns the matched `Endpoint` once routing succeeds, or `null` for unmatched/fallback requests.
        pub fn endpoint(self: *const Self) ?*const RouteTable.Endpoint {
            return self.internal.endpoint;
        }

        /// Returns the matched route pattern (e.g. `"/users/:id"`), or `null` when unmatched.
        pub fn routePattern(self: *const Self) ?[]const u8 {
            return if (self.internal.endpoint) |ep| ep.pattern else null;
        }

        /// Returns zero-allocation diagnostic metadata from the most recent extractor failure, if any.
        pub fn extractDetail(self: *const Self) ?ExtractDetail {
            return self.internal.extract_detail;
        }

        /// Records diagnostic metadata for a custom extractor failure.
        pub fn setExtractDetail(self: *Self, detail: ExtractDetail) void {
            self.internal.extract_detail = detail;
        }

        /// Clears any previously recorded extractor diagnostic metadata.
        pub fn clearExtractDetail(self: *Self) void {
            self.internal.extract_detail = null;
        }

        /// Returns the application or timeout error caught by `middleware.recover`, if any.
        pub fn handledError(self: *const Self) ?anyerror {
            return self.internal.handled_error;
        }

        /// Returns the set of HTTP methods allowed for the request path on `405 Method Not Allowed`.
        pub fn allowedMethods(self: *const Self) RouteTable.MethodSet {
            return self.internal.allowed_methods;
        }

        /// Looks up a request cookie by `name` across all `Cookie` headers (zero-copy; borrows `req`).
        pub fn cookie(self: *const Self, name: []const u8) ?[]const u8 {
            return cookie_mod.findInRequest(self.req, name);
        }

        /// Validates and appends a `Set-Cookie` header directly onto `ctx.res`.
        pub fn setCookie(self: *Self, c: cookie_mod.Cookie) !void {
            return cookie_mod.appendToResponse(self.res, self.arena, c);
        }

        /// Looks up the first query parameter named `name` in `ctx.req.query`.
        /// Zero-copy / zero-allocation when the matched value contains no `%` or `+`;
        /// otherwise percent-decodes into `ctx.arena` (valid for the request lifetime).
        pub fn queryParam(self: *const Self, name: []const u8) percent.PercentError!?[]const u8 {
            const raw = self.req.query orelse return null;
            return findQueryParam(self.arena, raw, name);
        }

        /// Extracts the credentials token from `Authorization: <scheme> <token>`
        /// (ASCII case-insensitive scheme match, zero-copy; returns `null` if absent,
        /// mismatched, empty, or containing internal whitespace).
        pub fn authSchemeToken(self: *const Self, scheme: []const u8) ?[]const u8 {
            const raw = self.req.header("authorization") orelse return null;
            return parseAuthSchemeToken(raw, scheme);
        }

        /// Extracts the Bearer token from `Authorization: Bearer <token>` (zero-copy).
        pub fn bearerToken(self: *const Self) ?[]const u8 {
            return self.authSchemeToken("Bearer");
        }
    };
}

fn findQueryParam(
    arena: std.mem.Allocator,
    raw_query: []const u8,
    name: []const u8,
) percent.PercentError!?[]const u8 {
    if (raw_query.len == 0 or name.len == 0) return null;

    var key_buf: [64]u8 = undefined;
    var it = std.mem.splitScalar(u8, raw_query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=');
        const raw_key = if (eq) |i| pair[0..i] else pair;
        const raw_val = if (eq) |i| pair[i + 1 ..] else "";

        if (raw_key.len > name.len * 3) continue;

        const key_matches = if (std.mem.findAny(u8, raw_key, "%+") == null)
            std.mem.eql(u8, raw_key, name)
        else if (name.len <= key_buf.len) blk: {
            const decoded_key = percent.percentDecodeBuf(&key_buf, raw_key, true) catch continue;
            break :blk std.mem.eql(u8, decoded_key, name);
        } else blk: {
            const decoded_key = percent.percentDecode(arena, raw_key, true) catch |err| switch (err) {
                error.InvalidEncoding => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            break :blk std.mem.eql(u8, decoded_key, name);
        };

        if (key_matches) {
            return try percent.percentDecode(arena, raw_val, true);
        }
    }
    return null;
}

fn parseAuthSchemeToken(raw: []const u8, scheme: []const u8) ?[]const u8 {
    if (scheme.len == 0) return null;
    const trimmed = falcon.http.trimOws(raw);
    if (trimmed.len <= scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..scheme.len], scheme)) return null;
    const after_scheme = trimmed[scheme.len..];
    if (after_scheme[0] != ' ' and after_scheme[0] != '\t') return null;

    const token = falcon.http.trimOws(after_scheme);
    if (token.len == 0) return null;
    for (token) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') return null;
    }
    return token;
}

fn validateLocalsType(comptime L: type) void {
    if (L == void) return;
    const info = @typeInfo(L);
    if (info != .@"struct") {
        @compileError("wing.Context: `State.Locals` must be a struct type or `void`, got " ++ @typeName(L));
    }
    inline for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs) |fname, FT, attrs| {
        if (attrs.defaultValue(FT) == null) {
            @compileError("wing.Context: `State.Locals` field '" ++ fname ++
                "' must declare a default value (e.g. `= null` or `= 0`)");
        }
    }
}

test "Context.Locals defaults to zero-sized void and supports typed State.Locals" {
    const PlainState = struct { x: u32 = 0 };
    const VoidCtx = Context(void);
    const PlainCtx = Context(PlainState);
    try std.testing.expectEqual(void, VoidCtx.Locals);
    try std.testing.expectEqual(void, PlainCtx.Locals);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(PlainCtx.Locals));

    const RichState = struct {
        pub const Locals = struct {
            user_id: ?u64 = null,
            tenant: []const u8 = "",
        };
        x: u32 = 0,
    };
    const RichCtx = Context(RichState);
    try std.testing.expectEqual(RichState.Locals, RichCtx.Locals);
    try std.testing.expectEqual(void, Context(u32).Locals);
    const default_locals: RichCtx.Locals = .{};
    try std.testing.expectEqual(@as(?u64, null), default_locals.user_id);
    try std.testing.expectEqualStrings("", default_locals.tenant);
}

test "Context helpers: findQueryParam (zero-alloc fast path + decode) and parseAuthSchemeToken" {
    // Plain value borrows directly with ZERO allocations (`failing_allocator`).
    const plain = (try findQueryParam(std.testing.failing_allocator, "a=1&token=abc.def_123&b=2", "token")).?;
    try std.testing.expectEqualStrings("abc.def_123", plain);
    try std.testing.expectEqual(@as(?[]const u8, null), try findQueryParam(std.testing.failing_allocator, "a=1&b=2", "token"));
    try std.testing.expectEqualStrings("", (try findQueryParam(std.testing.failing_allocator, "flag&b=2", "flag")).?);
    // First matching occurrence wins; malformed unrelated key is skipped.
    try std.testing.expectEqualStrings("first", (try findQueryParam(std.testing.failing_allocator, "bad%zz=1&k=first&k=second", "k")).?);
    // Percent-encoded key matches without arena allocation when <= 64 B.
    try std.testing.expectEqualStrings("ok", (try findQueryParam(std.testing.failing_allocator, "my%5Fkey=ok", "my_key")).?);

    // Percent-encoded value allocates into arena and rejects invalid hex.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const decoded = (try findQueryParam(arena_state.allocator(), "q=hello+zig%21", "q")).?;
    try std.testing.expectEqualStrings("hello zig!", decoded);
    try std.testing.expectError(error.InvalidEncoding, findQueryParam(arena_state.allocator(), "q=%zz", "q"));

    // Auth scheme token extraction.
    try std.testing.expectEqualStrings("tok123", parseAuthSchemeToken("Bearer tok123", "Bearer").?);
    try std.testing.expectEqualStrings("tok123", parseAuthSchemeToken("  bearer   tok123  ", "Bearer").?);
    try std.testing.expectEqualStrings("dXNlcjpwYXNz", parseAuthSchemeToken("Basic dXNlcjpwYXNz", "Basic").?);
    try std.testing.expectEqual(@as(?[]const u8, null), parseAuthSchemeToken("Bearer", "Bearer"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseAuthSchemeToken("Bearer   ", "Bearer"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseAuthSchemeToken("Bearer tok extra", "Bearer"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseAuthSchemeToken("Basic abc", "Bearer"));
    try std.testing.expectEqual(@as(?[]const u8, null), parseAuthSchemeToken("Bearertok", "Bearer"));
}
