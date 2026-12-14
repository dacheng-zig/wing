//! Single-generic typed router builder (`wing.Router(State)`, L5) wrapping `RouteTable`.
//!
//! - `get`/`post`/`put`/`patch`/`delete`/`head`/`options`/`add` accept runtime `[]const u8`
//!   paths and `falcon.http.Method` directly (zero per-path monomorphization; seamless
//!   forwarding from thin wrappers such as `wing-openapi`).
//! - `scope(prefix, middlewares)` and `scopeWith(prefix, middlewares, default_opts)` return
//!   a non-generic `Group` handle supporting any middleware values (stateless or runtime-configured
//!   stateful values such as `RequireRole{ .role = "admin" }` or `wing.middleware.recover(...)`)
//!   and inherited `RouteOptions`, with nested `scope`/`scopeWith`, `nest`, `merge`, and `static`.
//!   Note: register `wing.middleware.Cors` globally before `recover` in `wing.initApp` (not inside
//!   `scope`) so `OPTIONS` preflight requests and error responses consistently receive CORS headers.
//! - `static(prefix, comptime root_dir)` mounts `wing.static.handler` on `<prefix>/*path`.

const std = @import("std");
const falcon = @import("falcon");
const RouteTable = @import("RouteTable.zig");
const context_mod = @import("context.zig");
const binding = @import("binding.zig");
const pipeline = @import("pipeline.zig");
const static_mod = @import("static.zig");

pub const RouteError = RouteTable.RouteError;
pub const RouteInfo = RouteTable.RouteInfo;
pub const ValidationError = RouteTable.ValidationError;
pub const ValidationMismatch = RouteTable.ValidationMismatch;

pub fn Router(comptime State: type) type {
    const Ctx = context_mod.Context(State);

    return struct {
        const Self = @This();
        pub const StateType = State;

        table: RouteTable,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .table = RouteTable.init(gpa) };
        }

        pub fn deinit(self: *Self) void {
            self.table.deinit();
        }

        // ── Registration ─────────────────────────────────────────────────

        pub fn add(
            self: *Self,
            method: falcon.http.Method,
            path: []const u8,
            comptime handler: anytype,
            opts: RouteTable.RouteOptions,
        ) RouteError!void {
            try self.table.addBound(
                method,
                path,
                binding.bind(State, handler),
                opts,
                comptime binding.requiredPathParams(State, handler),
            );
        }

        pub fn get(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.get, path, handler, .{});
        }

        pub fn head(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.head, path, handler, .{});
        }

        pub fn post(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.post, path, handler, .{});
        }

        pub fn put(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.put, path, handler, .{});
        }

        pub fn patch(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.patch, path, handler, .{});
        }

        pub fn delete(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.delete, path, handler, .{});
        }

        pub fn options(self: *Self, path: []const u8, comptime handler: anytype) RouteError!void {
            try self.add(.options, path, handler, .{});
        }

        /// Registers an unmatched-route fallback handler (replaces any previous fallback).
        /// Defaults uncommitted `void`, `[]const u8`, and `respond.{Json,Text,Html,Bytes}`
        /// responses without an explicit `.status` to `404 Not Found`.
        pub fn fallback(self: *Self, comptime handler: anytype) void {
            comptime {
                const req_params = binding.requiredPathParams(State, handler);
                if (req_params.len > 0) {
                    @compileError("wing: fallback handler cannot require path parameter `:" ++ req_params[0] ++
                        "` (unmatched routes capture no path parameters)");
                }
            }
            self.table.fallback_handler = binding.bindWithDefaultStatus(State, handler, .not_found);
        }

        /// Mounts static file serving from `root_dir` under `<prefix>/*path`.
        /// For runtime-configured directories or persistent `std.Io.Dir` handles, register
        /// `<prefix>/*path` and call `wing.static.serveFromDir` / `wing.static.serveFromOpenDir`.
        pub fn static(
            self: *Self,
            prefix: []const u8,
            comptime root_dir: []const u8,
        ) RouteError!void {
            return addStatic(
                self,
                self.table.arena.child_allocator,
                RouteTable.patternCapturesParam(prefix, "path"),
                prefix,
                root_dir,
            );
        }

        // ── Composition ──────────────────────────────────────────────────

        /// Mounts `other` under `prefix` (move semantics: `other` ends up empty).
        pub fn nest(self: *Self, prefix: []const u8, other: *Self) RouteError!void {
            try self.table.nest(prefix, &other.table);
        }

        /// Merges `other` at the root (move semantics: `other` ends up empty).
        pub fn merge(self: *Self, other: *Self) RouteError!void {
            try self.table.merge(&other.table);
        }

        // ── Introspection & Startup Validation ───────────────────────────

        /// Returns the total number of registered routes across all methods.
        pub fn routeCount(self: *const Self) usize {
            return self.table.routeCount();
        }

        /// Visits every registered route in deterministic order (zero heap allocation).
        pub fn forEachRoute(
            self: *const Self,
            ctx: anytype,
            comptime visitor: anytype,
        ) @TypeOf(self.table.visit(ctx, visitor)) {
            return self.table.visit(ctx, visitor);
        }

        /// Pure query returning the first unmatched required `extract.Path` parameter, if any.
        pub fn findParamMismatch(self: *const Self) ?ValidationMismatch {
            return self.table.findParamMismatch();
        }

        /// Verifies that every registered route satisfies its handler's required `extract.Path`
        /// parameters against the final resolved pattern (called automatically by `App.init`).
        pub fn validate(self: *const Self) ValidationError!void {
            return self.table.validate();
        }

        /// Returns a non-generic scoped route-group handle sharing `prefix` and `middlewares`
        /// (accepts a tuple of middleware values — stateless or runtime-configured stateful,
        /// e.g. `.{ AdminAuth{} }`, `.{ RequireRole{ .role = "admin" } }`, `.{ wing.middleware.recover(htmlError) }` —
        /// supporting nested `scope`, `scopeWith`, `nest`, `merge`, and `static`).
        ///
        /// Register `wing.middleware.Cors` globally before `recover` in `wing.initApp` rather than
        /// inside a scope so `OPTIONS` preflight requests and error responses receive CORS headers.
        /// ```zig
        /// var admin = try router.scope("/admin", .{AdminAuth{}});
        /// try admin.get("/panel", adminPanel);
        /// ```
        pub fn scope(
            self: *Self,
            prefix: []const u8,
            middlewares: anytype,
        ) RouteError!Group {
            return self.scopeWith(prefix, middlewares, .{});
        }

        /// Like `scope`, attaching default `RouteOptions` (`max_body_bytes`, `timeout`) inherited by
        /// every route and nested scope registered through this handle (overridable per-route via `add`).
        pub fn scopeWith(
            self: *Self,
            prefix: []const u8,
            middlewares: anytype,
            default_options: RouteTable.RouteOptions,
        ) RouteError!Group {
            try default_options.validate();
            try RouteTable.validatePrefix(prefix);
            const arena = self.table.arena.allocator();
            const owned_prefix = try arena.dupe(u8, prefix);
            const layers = try appendGroupLayer(arena, &.{}, middlewares);
            return .{
                .router = self,
                .prefix = owned_prefix,
                .layers = layers,
                .default_options = default_options,
            };
        }

        pub const Group = struct {
            router: *Self,
            prefix: []const u8,
            layers: []const RouteTable.GroupLayer = &.{},
            default_options: RouteTable.RouteOptions = .{},

            /// Returns this scope's accumulated URL prefix (e.g. `"/api/v1"`).
            pub fn pathPrefix(self: *const Group) []const u8 {
                return self.prefix;
            }

            pub fn add(
                self: *Group,
                method: falcon.http.Method,
                path: []const u8,
                comptime handler: anytype,
                opts: RouteTable.RouteOptions,
            ) RouteError!void {
                if (path.len == 0 or path[0] != '/') return error.MalformedPath;
                const child_gpa = self.router.table.arena.child_allocator;
                var stack_buf: [512]u8 = undefined;
                const joined = try RouteTable.joinPathTemp(&stack_buf, child_gpa, self.prefix, path);
                defer joined.free(child_gpa);
                try self.router.table.addBoundWithLayers(
                    method,
                    joined.slice,
                    binding.bind(State, handler),
                    self.layers,
                    RouteTable.RouteOptions.merge(self.default_options, opts),
                    comptime binding.requiredPathParams(State, handler),
                );
            }

            pub fn get(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.get, path, handler, .{});
            }

            pub fn head(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.head, path, handler, .{});
            }

            pub fn post(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.post, path, handler, .{});
            }

            pub fn put(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.put, path, handler, .{});
            }

            pub fn patch(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.patch, path, handler, .{});
            }

            pub fn delete(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.delete, path, handler, .{});
            }

            pub fn options(self: *Group, path: []const u8, comptime handler: anytype) RouteError!void {
                try self.add(.options, path, handler, .{});
            }

            /// Mounts static file serving inside this scope (protected by scope middlewares).
            pub fn static(self: *Group, sub_prefix: []const u8, comptime root_dir: []const u8) RouteError!void {
                const use_alt = RouteTable.patternCapturesParam(self.prefix, "path") or
                    RouteTable.patternCapturesParam(sub_prefix, "path");
                return addStatic(self, self.router.table.arena.child_allocator, use_alt, sub_prefix, root_dir);
            }

            /// Mounts `other` under `<self.prefix><sub_prefix>`, wrapping every moved route with
            /// this scope's `layers` and inherited `default_options`.
            /// Move semantics: on success `other` ends up empty; on conflict/malformed path neither
            /// router is mutated. Does not overwrite the root router's `fallback`.
            pub fn nest(self: *Group, sub_prefix: []const u8, other: *Self) RouteError!void {
                try RouteTable.validatePrefix(sub_prefix);
                const child_gpa = self.router.table.arena.child_allocator;
                var stack_buf: [512]u8 = undefined;
                const joined = try RouteTable.joinPathTemp(&stack_buf, child_gpa, self.prefix, sub_prefix);
                defer joined.free(child_gpa);
                try self.router.table.nestWith(joined.slice, &other.table, self.layers, self.default_options);
            }

            /// Mounts `other` directly at `self.prefix`, wrapping every moved route with this
            /// scope's `layers` and inherited `default_options`.
            /// Move semantics: on success `other` ends up empty; does not overwrite the root router's `fallback`.
            pub fn merge(self: *Group, other: *Self) RouteError!void {
                return self.nest("/", other);
            }

            /// Returns a nested scoped route-group handle concatenating both prefixes,
            /// middleware layers, and inherited `default_options`.
            pub fn scope(
                self: *Group,
                sub_prefix: []const u8,
                sub_middlewares: anytype,
            ) RouteError!Group {
                return self.scopeWith(sub_prefix, sub_middlewares, .{});
            }

            /// Like `scope`, overriding inherited `default_options` via `RouteOptions.merge`
            /// (`.inherit` keeps parent, `.none` clears parent, `.{ .value = v }` overrides).
            pub fn scopeWith(
                self: *Group,
                sub_prefix: []const u8,
                sub_middlewares: anytype,
                sub_options: RouteTable.RouteOptions,
            ) RouteError!Group {
                try sub_options.validate();
                try RouteTable.validatePrefix(sub_prefix);
                const arena = self.router.table.arena.allocator();
                const child_gpa = self.router.table.arena.child_allocator;
                var stack_buf: [512]u8 = undefined;
                const joined = try RouteTable.joinPathTemp(&stack_buf, child_gpa, self.prefix, sub_prefix);
                defer joined.free(child_gpa);
                try RouteTable.validatePrefix(joined.slice);
                const full_prefix = if (joined.slice.ptr == self.prefix.ptr)
                    self.prefix
                else
                    try arena.dupe(u8, joined.slice);
                const layers = try appendGroupLayer(arena, self.layers, sub_middlewares);
                return .{
                    .router = self.router,
                    .prefix = full_prefix,
                    .layers = layers,
                    .default_options = RouteTable.RouteOptions.merge(self.default_options, sub_options),
                };
            }
        };

        fn appendGroupLayer(
            arena: std.mem.Allocator,
            base: []const RouteTable.GroupLayer,
            middlewares: anytype,
        ) error{OutOfMemory}![]const RouteTable.GroupLayer {
            const maybe_layer = try pipeline.makeGroupLayer(
                Ctx,
                RouteTable.LayerNext,
                RouteTable.GroupLayer,
                arena,
                middlewares,
            );
            const layer = maybe_layer orelse return base;
            const out = try arena.alloc(RouteTable.GroupLayer, base.len + 1);
            @memcpy(out[0..base.len], base);
            out[base.len] = layer;
            return out;
        }
        fn addStatic(
            target: anytype,
            child_gpa: std.mem.Allocator,
            use_alt_param: bool,
            prefix: []const u8,
            comptime root_dir: []const u8,
        ) RouteError!void {
            try RouteTable.validatePrefix(prefix);
            var stack_buf: [512]u8 = undefined;
            const suffix = if (use_alt_param) "/*_wing_static_path" else "/*path";
            const joined = try RouteTable.joinPathTemp(&stack_buf, child_gpa, prefix, suffix);
            defer joined.free(child_gpa);
            if (use_alt_param) {
                try target.get(joined.slice, static_mod.handlerForParam(State, root_dir, "_wing_static_path"));
            } else {
                try target.get(joined.slice, static_mod.handler(State, root_dir));
            }
        }
    };
}

test "Router.scope, scopeWith RouteOptions inheritance, static prefix validation, and validate()" {
    var r = Router(void).init(std.testing.allocator);
    defer r.deinit();

    try std.testing.expectError(error.MalformedPath, r.scope("", .{}));
    try std.testing.expectError(error.MalformedPath, r.scope("no-slash", .{}));
    try std.testing.expectError(error.MalformedPath, r.scope("/trailing/", .{}));
    try std.testing.expectError(error.MalformedPath, r.static("", "docs"));
    try std.testing.expectError(error.MalformedPath, r.static("/assets/", "docs"));

    const H = struct {
        const extract = @import("extract.zig");
        fn noop() void {}
        fn needId(_: extract.Path(struct { id: u64 })) void {}
        fn optId(_: extract.Path(struct { id: ?u64, tab: []const u8 = "home" })) void {}
    };

    // Nested scope eagerly rejects duplicate param names and zero timeout options.
    var orgs = try r.scope("/orgs/:id", .{});
    try std.testing.expectEqualStrings("/orgs/:id", orgs.pathPrefix());
    try std.testing.expectError(error.MalformedPath, orgs.scope("/teams/:id", .{}));
    try std.testing.expectError(error.InvalidRouteOptions, r.scopeWith("/bad-timeout", .{}, .{ .timeout = .{ .value = .zero } }));
    try std.testing.expectError(error.InvalidRouteOptions, r.add(.get, "/bad-timeout", H.noop, .{ .timeout = .{ .value = .zero } }));

    // Static mount under a prefix containing `:path` avoids capture-name collision automatically.
    try r.static("/tenants/:path/assets", "docs");
    var static_params: RouteTable.PathParams = .{};
    const static_ep = r.table.match(.get, "/tenants/acme/assets/guide.md", &static_params).?;
    try std.testing.expectEqualStrings("acme", static_params.get("path").?);
    try std.testing.expectEqualStrings("guide.md", static_params.get("_wing_static_path").?);
    try std.testing.expectEqualStrings("/tenants/:path/assets/*_wing_static_path", static_ep.pattern);

    // Scope sub-paths missing leading '/' or empty must be rejected instead of silently concatenating.
    var admin = try r.scope("/admin", .{});
    try std.testing.expectError(error.MalformedPath, admin.get("audit", H.noop));
    try std.testing.expectError(error.MalformedPath, admin.get("", H.noop));

    // Startup validation catches required Path param mismatches while allowing optional/default fields.
    try r.get("/users", H.optId);
    try r.get("/users/:id", H.needId);
    try r.validate();
    try std.testing.expectEqual(@as(usize, 3), r.routeCount());

    var bad = Router(void).init(std.testing.allocator);
    defer bad.deinit();
    try bad.get("/users/:user_id", H.needId);
    try std.testing.expectError(error.UnmatchedPathParam, bad.validate());

    // Ergonomic `scopeWith` / nested `scope` owns its prefix in the router arena and inherits
    // or explicitly clears (`OptionOverride.none`) `RouteOptions`.
    var scoped_router = Router(void).init(std.testing.allocator);
    defer scoped_router.deinit();
    var pfx_buf = "/v1".*;
    var v1 = try scoped_router.scopeWith(&pfx_buf, .{}, .{
        .max_body_bytes = .{ .value = 64 * 1024 },
        .timeout = .{ .value = .fromSeconds(5) },
    });
    @memset(&pfx_buf, 'X');
    var sub = try v1.scopeWith("/items", .{}, .{ .max_body_bytes = .{ .value = 16 * 1024 } });
    try std.testing.expectEqualStrings("/v1/items", sub.pathPrefix());
    try sub.get("/:id", H.needId);
    try sub.add(.post, "/big", H.noop, .{ .max_body_bytes = .{ .value = 1024 * 1024 } });
    try sub.add(.get, "/stream", H.noop, .{ .timeout = .none, .max_body_bytes = .none });
    try scoped_router.validate();
    try std.testing.expectEqual(@as(usize, 3), scoped_router.routeCount());

    var params: RouteTable.PathParams = .{};
    const matched = scoped_router.table.match(.get, "/v1/items/42", &params).?;
    try std.testing.expectEqualStrings("/v1/items/:id", matched.pattern);
    try std.testing.expectEqualStrings("42", params.get("id").?);
    try std.testing.expectEqual(@as(?u64, 16 * 1024), matched.options.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(u64, 5_000_000_000), matched.options.resolvedTimeout().?.toNanoseconds());

    const big = scoped_router.table.match(.post, "/v1/items/big", null).?;
    try std.testing.expectEqual(@as(?u64, 1024 * 1024), big.options.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(u64, 5_000_000_000), big.options.resolvedTimeout().?.toNanoseconds());

    // Child route inside a timeout/body-limited scope disables both via `.none`.
    const stream = scoped_router.table.match(.get, "/v1/items/stream", null).?;
    try std.testing.expectEqual(@as(?u64, null), stream.options.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(?@import("zio").Duration, null), stream.options.resolvedTimeout());
}

test "Router.Group.nest and merge wrap sub-routers atomically with layered middlewares and RouteOptions" {
    const TraceState = struct {
        buf: [32]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), c: u8) void {
            self.buf[self.len] = c;
            self.len += 1;
        }
        fn str(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
    const Ctx = context_mod.Context(TraceState);

    const OuterMw = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            ctx.state.push('O');
            try next.call(ctx);
            ctx.state.push('o');
        }
    };
    const MidMw = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            ctx.state.push('M');
            try next.call(ctx);
            ctx.state.push('m');
        }
    };
    const LeafMw = struct {
        tag: u8,
        pub fn run(self: *const @This(), ctx: anytype, next: anytype) anyerror!void {
            ctx.state.push(self.tag);
            try next.call(ctx);
            ctx.state.push(std.ascii.toLower(self.tag));
        }
    };
    const NoopResp = struct {
        pub fn toResponse(_: @This(), _: anytype) void {}
    };
    const H = struct {
        const extract = @import("extract.zig");
        fn handle(ctx: *Ctx, _: extract.Path(struct { id: u64 })) NoopResp {
            ctx.state.push('!');
            return .{};
        }
        fn ping(ctx: *Ctx) NoopResp {
            ctx.state.push('P');
            return .{};
        }
        fn fb(_: *Ctx) NoopResp {
            return .{};
        }
    };

    // Innermost leaf router with a comptime stateful middleware value + explicit max_body_bytes override.
    var leaf = Router(TraceState).init(std.testing.allocator);
    defer leaf.deinit();
    var leaf_scope = try leaf.scope("/items", .{LeafMw{ .tag = 'L' }});
    try leaf_scope.add(.post, "/:id", H.handle, .{ .max_body_bytes = .{ .value = 4096 } });
    leaf.fallback(H.fb);

    // Mid router nests `leaf` under a scope using a stateless middleware value (`MidMw{}`).
    var mid = Router(TraceState).init(std.testing.allocator);
    defer mid.deinit();
    var mid_scope = try mid.scopeWith("/v1", .{MidMw{}}, .{
        .max_body_bytes = .{ .value = 1024 },
        .timeout = .{ .value = .fromSeconds(3) },
    });
    try std.testing.expectError(error.MalformedPath, mid_scope.nest("no-slash", &leaf));
    try mid_scope.nest("/catalog", &leaf);
    try std.testing.expectEqual(@as(usize, 0), leaf.routeCount());

    // Root router mounts `mid` inside an outer scope with OuterMw via `merge` and verifies
    // multi-level execution order, option inheritance, startup validation, and fallback preservation.
    var root = Router(TraceState).init(std.testing.allocator);
    defer root.deinit();
    var admin = try root.scopeWith("/admin", .{OuterMw{}}, .{
        .max_body_bytes = .{ .value = 512 },
        .timeout = .{ .value = .fromSeconds(9) },
    });
    try admin.merge(&mid);
    try std.testing.expectEqual(@as(usize, 0), mid.routeCount());
    try std.testing.expectEqual(@as(?RouteTable.Handler, null), root.table.fallback_handler);

    // Conflict rollback: neither router is mutated when `Group.nest` hits an existing path.
    var conflict = Router(TraceState).init(std.testing.allocator);
    defer conflict.deinit();
    try conflict.post("/catalog/items/:id", H.ping);
    try conflict.get("/fresh", H.ping);
    try std.testing.expectError(error.RouteConflict, admin.nest("/v1", &conflict));
    try std.testing.expectEqual(@as(usize, 2), conflict.routeCount());
    try std.testing.expectEqual(@as(usize, 1), root.routeCount());

    // Validate required path params against the final resolved nested pattern.
    try root.validate();

    var params: RouteTable.PathParams = .{};
    const ep = root.table.match(.post, "/admin/v1/catalog/items/42", &params).?;
    try std.testing.expectEqualStrings("/admin/v1/catalog/items/:id", ep.pattern);
    try std.testing.expectEqualStrings("42", params.get("id").?);
    // Child explicit override (4096) beats mid (1024) and outer (512); mid timeout (3s) beats outer (9s).
    try std.testing.expectEqual(@as(?u64, 4096), ep.options.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(u64, 3_000_000_000), ep.options.resolvedTimeout().?.toNanoseconds());

    // Execute nested layers directly and verify strict outer -> mid -> leaf -> handler -> unwind order.
    var st: TraceState = .{};
    var fake_ctx: Ctx = .{
        .req = undefined,
        .res = undefined,
        .arena = std.testing.failing_allocator,
        .io = undefined,
        .state = &st,
        .params = params,
    };
    try ep.execute(@ptrCast(&fake_ctx));
    try std.testing.expectEqualStrings("OML!lmo", st.str());
}
