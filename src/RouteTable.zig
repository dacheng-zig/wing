//! Non-generic segment-granularity trie for HTTP route matching (L2).
//!
//! - Fixed `[8]Node` index over routable standard HTTP methods (`.connect` is rejected
//!   by Falcon at the protocol layer; extension `.other` methods return unmatched).
//! - All nodes, child lists, static labels, capture names, and route `pattern` strings
//!   live inside `arena`, eliminating recursive node deallocation and cross-allocator
//!   free hazards (`nest`/`merge` copy routes into `self.arena` after read-only pre-check).
//! - Validates path grammar at registration time (rejects `//`, non-root trailing slashes,
//!   invalid wildcards, duplicate parameter names, and paths exceeding `PathParams.max_params`).

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");

const RouteTable = @This();

/// Inline path-parameter container captured during route matching (zero heap allocation).
/// `Param.name` borrows `RouteTable`'s arena; `Param.value` borrows the request's URL path buffer.
pub const PathParams = struct {
    pub const max_params: usize = 16;

    pub const Param = struct {
        name: []const u8,
        value: []const u8,
    };

    items: [max_params]Param = undefined,
    len: usize = 0,

    pub fn get(self: *const PathParams, name: []const u8) ?[]const u8 {
        for (self.items[0..self.len]) |p| {
            if (std.mem.eql(u8, p.name, name)) return p.value;
        }
        return null;
    }

    pub fn append(self: *PathParams, name: []const u8, value: []const u8) void {
        std.debug.assert(self.len < max_params);
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
    }

    pub fn clear(self: *PathParams) void {
        self.len = 0;
    }

    pub fn slice(self: *const PathParams) []const Param {
        return self.items[0..self.len];
    }
};

/// Type-erased handler thunk stored in `RouteTable` (`*Context(State)` erased to `*anyopaque`).
pub const Handler = *const fn (*anyopaque) anyerror!void;

/// Runtime continuation passed through `Router.Group` middleware layers.
pub const LayerNext = struct {
    layers: []const GroupLayer,
    handler: Handler,

    pub inline fn call(self: LayerNext, ctx_ptr: *anyopaque) anyerror!void {
        if (self.layers.len == 0) {
            return self.handler(ctx_ptr);
        }
        const layer = self.layers[0];
        return layer.run(layer.data, ctx_ptr, .{
            .layers = self.layers[1..],
            .handler = self.handler,
        });
    }
};

/// Type-erased scope middleware layer (stateless or arena-owned runtime value)
/// executed around a bound `Endpoint` handler.
pub const GroupLayer = struct {
    run: *const fn (?*const anyopaque, *anyopaque, LayerNext) anyerror!void,
    data: ?*const anyopaque = null,
    data_size: u32 = 0,
    data_align: std.mem.Alignment = .@"1",
};

/// Tri-state option override for `RouteOptions` inheritance across `scopeWith`, `nest`, and `add`:
/// - `.inherit`: keep the enclosing scope's setting (or the default when at root).
/// - `.none`: explicitly disable / clear an inherited scope setting.
/// - `.{ .value = v }`: override with an explicit value.
pub fn OptionOverride(comptime T: type) type {
    return union(enum) {
        inherit,
        none,
        value: T,

        /// Returns the explicit value if set, or `null` for `.inherit` / `.none`.
        pub fn resolve(self: @This()) ?T {
            return switch (self) {
                .inherit, .none => null,
                .value => |v| v,
            };
        }

        /// Merges an outer `base` option with an inner `override`:
        /// `.inherit` keeps `base`, `.none` clears `base`, and `.value` replaces `base`.
        pub fn merge(base: @This(), override: @This()) @This() {
            return switch (override) {
                .inherit => base,
                .none => .none,
                .value => override,
            };
        }
    };
}

/// Per-route policy overrides stored directly on `Endpoint`.
pub const RouteOptions = struct {
    /// Per-route request body size limit (enforced before `100 Continue` and respected by body extractors).
    /// Use `.{ .value = n }` to set, `.none` to clear an inherited scope limit, or `.inherit` (default).
    max_body_bytes: OptionOverride(u64) = .inherit,
    /// Optional per-route execution and body-read timeout.
    /// Use `.{ .value = d }` to set, `.none` to disable an inherited scope timeout, or `.inherit` (default).
    timeout: OptionOverride(zio.Duration) = .inherit,

    /// Returns `override` with `.inherit` fields falling back to `base`, while `.none` explicitly
    /// clears an inherited option and `.value` overrides it.
    pub fn merge(base: RouteOptions, override: RouteOptions) RouteOptions {
        return .{
            .max_body_bytes = OptionOverride(u64).merge(base.max_body_bytes, override.max_body_bytes),
            .timeout = OptionOverride(zio.Duration).merge(base.timeout, override.timeout),
        };
    }

    /// Returns the resolved request body limit if explicitly set (`.value`), or `null` otherwise.
    pub fn resolvedMaxBodyBytes(self: RouteOptions) ?u64 {
        return self.max_body_bytes.resolve();
    }

    /// Returns the resolved timeout duration if explicitly set (`.value`), or `null` otherwise.
    pub fn resolvedTimeout(self: RouteOptions) ?zio.Duration {
        return self.timeout.resolve();
    }

    /// Validates per-route options (rejects `.{ .value = .zero }` for `timeout`, allowing `.inherit` and `.none`).
    pub fn validate(self: RouteOptions) error{InvalidRouteOptions}!void {
        if (self.timeout == .value and self.timeout.value.toNanoseconds() == 0) {
            return error.InvalidRouteOptions;
        }
    }
};

/// Static leaf entry stored in `RouteTable`.
pub const Endpoint = struct {
    handler: Handler,
    /// Optional outer-to-inner group middleware layers attached by `Router.Group` / `nest` / `merge`
    /// (owned by `RouteTable`'s arena; empty for direct routes and empty-middleware scopes).
    group_layers: []const GroupLayer = &.{},
    /// Normalized route template (e.g. `"/api/v1/users/:id"`), owned by `RouteTable`'s arena.
    pattern: []const u8 = "",
    options: RouteOptions = .{},
    /// Comptime-known required `extract.Path` parameter names validated at startup.
    required_params: []const []const u8 = &.{},

    /// Invokes any outer `group_layers` in order followed by `handler` (zero heap allocation).
    pub inline fn execute(self: *const Endpoint, ctx_ptr: *anyopaque) anyerror!void {
        if (self.group_layers.len == 0) {
            return self.handler(ctx_ptr);
        }
        const layer = self.group_layers[0];
        return layer.run(layer.data, ctx_ptr, .{
            .layers = self.group_layers[1..],
            .handler = self.handler,
        });
    }
};

pub const RouteError = error{
    /// Path must start with '/', contain no empty '//' segments or non-root
    /// trailing slash, have non-empty unique param/wildcard names, place '*wildcard'
    /// last, and stay within `PathParams.max_params` (16).
    MalformedPath,
    /// Two routes claim the same method+path, disagree on a param/wildcard name,
    /// or attempt to nest/merge a router into itself.
    RouteConflict,
    /// Method is not routable in the standard method table (e.g. `.connect` or `.other`).
    UnsupportedMethod,
    /// Invalid `RouteOptions` (for example `timeout = .zero`).
    InvalidRouteOptions,
    OutOfMemory,
};

pub const ValidationError = error{
    /// A route handler's required `extract.Path(T)` field does not appear in its final route pattern.
    UnmatchedPathParam,
};

pub const ValidationMismatch = struct {
    method: falcon.http.Method,
    pattern: []const u8,
    param: []const u8,
};

pub const RouteInfo = struct {
    method: falcon.http.Method,
    endpoint: *const Endpoint,
};

pub const MethodSlot = enum(u3) {
    get = 0,
    head = 1,
    post = 2,
    put = 3,
    patch = 4,
    delete = 5,
    options = 6,
    trace = 7,

    pub const count: usize = 8;

    pub fn fromFalcon(method: falcon.http.Method) ?MethodSlot {
        return switch (method) {
            .get => .get,
            .head => .head,
            .post => .post,
            .put => .put,
            .patch => .patch,
            .delete => .delete,
            .options => .options,
            .trace => .trace,
            .connect, .other => null,
        };
    }

    pub fn toFalcon(self: MethodSlot) falcon.http.Method {
        return switch (self) {
            .get => .get,
            .head => .head,
            .post => .post,
            .put => .put,
            .patch => .patch,
            .delete => .delete,
            .options => .options,
            .trace => .trace,
        };
    }

    pub fn asSlice(self: MethodSlot) []const u8 {
        return self.toFalcon().asSlice();
    }
};

pub const MethodSet = std.EnumSet(MethodSlot);

const StaticChild = struct {
    label: []const u8,
    node: *Node,
};

const Node = struct {
    /// Param or wildcard capture name ("" for static / root nodes).
    capture: []const u8 = "",
    /// Arena-allocated endpoint pointer (keeps `Node` <= 64 B so intermediate nodes fit a single cache line
    /// and `*const Endpoint` pointers stay stable across `ArrayList` growth).
    endpoint: ?*Endpoint = null,
    /// Lexicographically sorted contiguous `(label, *Node)` table searched via binary search.
    static_children: std.ArrayList(StaticChild) = .empty,
    param_child: ?*Node = null,
    wildcard_child: ?*Node = null,

    comptime {
        // Release `Node` fits inside a single 64 B cache line (`std.ArrayList` adds a
        // `SafetyLock` only in runtime-safety builds).
        std.debug.assert(@sizeOf(Node) <= 64 + @sizeOf(std.debug.SafetyLock));
    }

    fn findStatic(self: *const Node, seg: []const u8) ?*Node {
        const items = self.static_children.items;
        if (items.len <= 8) {
            for (items) |child| {
                if (child.label.len == seg.len and
                    (seg.len == 0 or child.label[0] == seg[0]) and
                    std.mem.eql(u8, child.label, seg))
                {
                    return child.node;
                }
            }
            return null;
        }
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, items[mid].label, seg)) {
                .eq => return items[mid].node,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    fn insertStaticAssumeCapacity(
        self: *Node,
        label: []const u8,
        child: *Node,
    ) void {
        const items = self.static_children.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, items[mid].label, label) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        self.static_children.insertAssumeCapacity(lo, .{ .label = label, .node = child });
    }

    fn removeStaticChild(self: *Node, child: *const Node) void {
        for (self.static_children.items, 0..) |entry, idx| {
            if (entry.node == child) {
                _ = self.static_children.orderedRemove(idx);
                return;
            }
        }
        unreachable;
    }
};

arena: std.heap.ArenaAllocator,
trees: [MethodSlot.count]Node = @splat(.{}),
static_routes: [MethodSlot.count]std.StringHashMapUnmanaged(*const Endpoint) = @splat(.{}),
registered_methods: MethodSet = .{},
has_dynamic: MethodSet = .{},
route_count: usize = 0,
fallback_handler: ?Handler = null,

pub fn init(gpa: std.mem.Allocator) RouteTable {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(self: *RouteTable) void {
    self.arena.deinit();
}

/// Validates a route prefix (`nest` / `scope` / `static`): must start with '/',
/// have no empty '//' segments or non-root trailing slash, and no wildcards.
pub fn validatePrefix(prefix: []const u8) error{MalformedPath}!void {
    _ = try validatePath(prefix, false);
}

/// Registers a route on one of the 8 routable standard HTTP methods.
pub fn add(
    self: *RouteTable,
    method: falcon.http.Method,
    path: []const u8,
    handler: Handler,
    options: RouteOptions,
) RouteError!void {
    return self.addBound(method, path, handler, options, &.{});
}

/// Registers a route along with comptime-known required `extract.Path` parameter names
/// checked by `validate()`.
pub fn addBound(
    self: *RouteTable,
    method: falcon.http.Method,
    path: []const u8,
    handler: Handler,
    options: RouteOptions,
    required_params: []const []const u8,
) RouteError!void {
    return self.addBoundWithLayers(method, path, handler, &.{}, options, required_params);
}

/// Like `addBound`, attaching arena-owned `owned_layers` (from `Router.Group`).
pub fn addBoundWithLayers(
    self: *RouteTable,
    method: falcon.http.Method,
    path: []const u8,
    handler: Handler,
    owned_layers: []const GroupLayer,
    options: RouteOptions,
    required_params: []const []const u8,
) RouteError!void {
    const slot = MethodSlot.fromFalcon(method) orelse return error.UnsupportedMethod;
    return self.addSlot(slot, path, handler, owned_layers, options, required_params, null);
}

const BranchKind = enum { none, static, param, wildcard };

const UndoEntry = struct {
    slot: MethodSlot,
    branch_node: ?*Node = null,
    branch_kind: BranchKind = .none,
    attached_child: ?*Node = null,
    leaf_node: *Node,
    static_pattern: ?[]const u8 = null,
};

fn addSlot(
    self: *RouteTable,
    slot: MethodSlot,
    path: []const u8,
    handler: Handler,
    owned_layers: []const GroupLayer,
    options: RouteOptions,
    required_params: []const []const u8,
    undo_out: ?*UndoEntry,
) RouteError!void {
    try options.validate();
    const param_count = try validatePath(path, true);

    const slot_idx = @backingInt(slot);
    const root = &self.trees[slot_idx];
    try checkPathConflict(root, path);

    const arena_alloc = self.arena.allocator();
    const pattern = try arena_alloc.dupe(u8, path);
    const ep = try arena_alloc.create(Endpoint);
    ep.* = .{
        .handler = handler,
        .group_layers = owned_layers,
        .pattern = pattern,
        .options = options,
        .required_params = required_params,
    };

    // Walk existing nodes until the first missing segment, then construct any new chain
    // completely detached so OOM never leaves orphan `:param` / `*wildcard` / static nodes.
    var branch_node = root;
    var branch_kind: BranchKind = .none;
    var branch_label: []const u8 = "";
    var head_child: ?*Node = null;
    var leaf_node = root;

    if (path.len > 1) {
        var it = std.mem.splitScalar(u8, path[1..], '/');
        while (it.next()) |seg| {
            if (seg[0] == ':' or seg[0] == '*') {
                const is_wild = seg[0] == '*';
                const name = seg[1..];
                const existing = if (is_wild) branch_node.wildcard_child else branch_node.param_child;
                if (existing) |child| {
                    std.debug.assert(std.mem.eql(u8, child.capture, name));
                    branch_node = child;
                    leaf_node = child;
                    if (is_wild) break;
                } else {
                    const dup_name = try arena_alloc.dupe(u8, name);
                    const first = try self.newChild(.{ .capture = dup_name });
                    branch_kind = if (is_wild) .wildcard else .param;
                    head_child = first;
                    leaf_node = if (is_wild) first else try self.buildDetachedChain(arena_alloc, first, &it);
                    break;
                }
            } else {
                if (branch_node.findStatic(seg)) |child| {
                    branch_node = child;
                    leaf_node = child;
                } else {
                    const dup_seg = try arena_alloc.dupe(u8, seg);
                    const first = try self.newChild(.{});
                    branch_kind = .static;
                    branch_label = dup_seg;
                    head_child = first;
                    leaf_node = try self.buildDetachedChain(arena_alloc, first, &it);
                    break;
                }
            }
        }
    }
    std.debug.assert(leaf_node.endpoint == null);

    // Reserve all table capacities BEFORE mutating any existing node or map.
    if (branch_kind == .static) {
        try branch_node.static_children.ensureUnusedCapacity(arena_alloc, 1);
    }
    if (param_count == 0) {
        try self.static_routes[slot_idx].ensureUnusedCapacity(arena_alloc, 1);
    }

    // All fallible allocations succeeded; commit invariants atomically.
    switch (branch_kind) {
        .none => {},
        .static => branch_node.insertStaticAssumeCapacity(branch_label, head_child.?),
        .param => branch_node.param_child = head_child.?,
        .wildcard => branch_node.wildcard_child = head_child.?,
    }
    leaf_node.endpoint = ep;
    self.registered_methods.insert(slot);
    if (param_count == 0) {
        self.static_routes[slot_idx].putAssumeCapacity(pattern, ep);
    } else {
        self.has_dynamic.insert(slot);
    }
    self.route_count += 1;

    if (undo_out) |out| {
        out.* = .{
            .slot = slot,
            .branch_node = if (branch_kind == .none) null else branch_node,
            .branch_kind = branch_kind,
            .attached_child = head_child,
            .leaf_node = leaf_node,
            .static_pattern = if (param_count == 0) pattern else null,
        };
    }
}

fn buildDetachedChain(
    self: *RouteTable,
    arena_alloc: std.mem.Allocator,
    start: *Node,
    it: *std.mem.SplitIterator(u8, .scalar),
) error{OutOfMemory}!*Node {
    var cur = start;
    while (it.next()) |seg| {
        if (seg[0] == ':' or seg[0] == '*') {
            const is_wild = seg[0] == '*';
            const dup_name = try arena_alloc.dupe(u8, seg[1..]);
            const child = try self.newChild(.{ .capture = dup_name });
            if (is_wild) {
                cur.wildcard_child = child;
                return child;
            }
            cur.param_child = child;
            cur = child;
        } else {
            const dup_seg = try arena_alloc.dupe(u8, seg);
            const child = try self.newChild(.{});
            try cur.static_children.ensureUnusedCapacity(arena_alloc, 1);
            cur.insertStaticAssumeCapacity(dup_seg, child);
            cur = child;
        }
    }
    return cur;
}

/// Mounts `other` under `prefix` (sub-router `"/"` maps to `prefix` itself).
/// Move semantics: on success `other` is cleared and safe to `deinit()`;
/// on `RouteConflict` / `MalformedPath` / `InvalidRouteOptions` / `OutOfMemory`,
/// neither table is mutated.
pub fn nest(self: *RouteTable, prefix: []const u8, other: *RouteTable) RouteError!void {
    return self.nestWith(prefix, other, &.{}, .{});
}

/// Like `nest`, prepending `outer_layers` (already owned by `self.arena`) before each route's
/// existing `group_layers` (cloning each unique stateful layer payload once into `self.arena`)
/// and applying `default_options` via `RouteOptions.merge(default_options, endpoint.options)`.
/// Move semantics: on success `other` is cleared; on any error (including `OutOfMemory`),
/// neither table is mutated.
pub fn nestWith(
    self: *RouteTable,
    prefix: []const u8,
    other: *RouteTable,
    outer_layers: []const GroupLayer,
    default_options: RouteOptions,
) RouteError!void {
    try default_options.validate();
    _ = try validatePath(prefix, false);
    if (self == other) return error.RouteConflict;
    if (other.registered_methods.count() == 0) return;

    const gpa = self.arena.child_allocator;
    const CheckCtx = struct { dst: *const RouteTable, prefix: []const u8 };
    const CheckVisitor = struct {
        fn check(ctx: CheckCtx, info: RouteInfo) RouteError!void {
            var stack_buf: [512]u8 = undefined;
            const joined = try joinPathTemp(&stack_buf, ctx.dst.arena.child_allocator, ctx.prefix, info.endpoint.pattern);
            defer joined.free(ctx.dst.arena.child_allocator);

            _ = try validatePath(joined.slice, true);
            const slot = MethodSlot.fromFalcon(info.method).?;
            try checkPathConflict(&ctx.dst.trees[@backingInt(slot)], joined.slice);
        }
    };
    try other.visit(CheckCtx{ .dst = self, .prefix = prefix }, CheckVisitor.check);

    // Pre-allocate rollback log so any OOM mid-copy restores `self` atomically.
    const saved_registered = self.registered_methods;
    const saved_dynamic = self.has_dynamic;
    const saved_count = self.route_count;

    var undos: std.ArrayList(UndoEntry) = .empty;
    defer undos.deinit(gpa);
    try undos.ensureTotalCapacity(gpa, other.route_count);

    errdefer {
        var i = undos.items.len;
        while (i > 0) {
            i -= 1;
            const u = undos.items[i];
            u.leaf_node.endpoint = null;
            if (u.static_pattern) |pat| {
                _ = self.static_routes[@backingInt(u.slot)].remove(pat);
            }
            switch (u.branch_kind) {
                .none => {},
                .param => u.branch_node.?.param_child = null,
                .wildcard => u.branch_node.?.wildcard_child = null,
                .static => u.branch_node.?.removeStaticChild(u.attached_child.?),
            }
        }
        self.registered_methods = saved_registered;
        self.has_dynamic = saved_dynamic;
        self.route_count = saved_count;
    }

    // Deduplicate stateful `GroupLayer.data` clones so N routes sharing a scope clone data once.
    var cloned_data: std.AutoHashMapUnmanaged(usize, *const anyopaque) = .empty;
    defer cloned_data.deinit(gpa);

    const AddCtx = struct {
        dst: *RouteTable,
        prefix: []const u8,
        outer_layers: []const GroupLayer,
        default_options: RouteOptions,
        cloned_data: *std.AutoHashMapUnmanaged(usize, *const anyopaque),
        undos: *std.ArrayList(UndoEntry),
    };
    const AddVisitor = struct {
        fn copy(ctx: AddCtx, info: RouteInfo) RouteError!void {
            const child_gpa = ctx.dst.arena.child_allocator;
            var stack_buf: [512]u8 = undefined;
            const joined = try joinPathTemp(&stack_buf, child_gpa, ctx.prefix, info.endpoint.pattern);
            defer joined.free(child_gpa);

            const merged_opts = RouteOptions.merge(ctx.default_options, info.endpoint.options);
            const src_layers = info.endpoint.group_layers;
            const dst_arena = ctx.dst.arena.allocator();
            const owned_layers: []const GroupLayer = if (src_layers.len == 0)
                ctx.outer_layers
            else blk: {
                const combined = try dst_arena.alloc(GroupLayer, ctx.outer_layers.len + src_layers.len);
                @memcpy(combined[0..ctx.outer_layers.len], ctx.outer_layers);
                for (src_layers, 0..) |layer, idx| {
                    var cloned = layer;
                    if (layer.data) |src_ptr| {
                        if (layer.data_size > 0) {
                            const key = @intFromPtr(src_ptr);
                            if (ctx.cloned_data.get(key)) |existing| {
                                cloned.data = existing;
                            } else {
                                try ctx.cloned_data.ensureUnusedCapacity(child_gpa, 1);
                                const dst_ptr = dst_arena.rawAlloc(
                                    layer.data_size,
                                    layer.data_align,
                                    @returnAddress(),
                                ) orelse return error.OutOfMemory;
                                const src_bytes: [*]const u8 = @ptrCast(src_ptr);
                                @memcpy(dst_ptr[0..layer.data_size], src_bytes[0..layer.data_size]);
                                ctx.cloned_data.putAssumeCapacityNoClobber(key, dst_ptr);
                                cloned.data = dst_ptr;
                            }
                        }
                    }
                    combined[ctx.outer_layers.len + idx] = cloned;
                }
                break :blk combined;
            };

            var undo_entry: UndoEntry = undefined;
            try ctx.dst.addSlot(
                MethodSlot.fromFalcon(info.method).?,
                joined.slice,
                info.endpoint.handler,
                owned_layers,
                merged_opts,
                info.endpoint.required_params,
                &undo_entry,
            );
            ctx.undos.appendAssumeCapacity(undo_entry);
        }
    };
    try other.visit(AddCtx{
        .dst = self,
        .prefix = prefix,
        .outer_layers = outer_layers,
        .default_options = default_options,
        .cloned_data = &cloned_data,
        .undos = &undos,
    }, AddVisitor.copy);

    other.trees = @splat(.{});
    other.static_routes = @splat(.{});
    other.registered_methods = .{};
    other.has_dynamic = .{};
    other.route_count = 0;
    _ = other.arena.reset(.free_all);
}

/// Merges `other` at the root. Move semantics: on success `other` is cleared
/// and safe to `deinit()`; on `RouteConflict`, neither table is mutated.
pub fn merge(self: *RouteTable, other: *RouteTable) RouteError!void {
    try self.nest("/", other);
    if (self.fallback_handler == null and other.fallback_handler != null) {
        self.fallback_handler = other.fallback_handler;
    }
    other.fallback_handler = null;
}

/// Zero-allocation route lookup. When `params` is non-null, captured parameter
/// values borrow `path` and names borrow the table arena.
pub fn match(
    self: *const RouteTable,
    method: falcon.http.Method,
    path: []const u8,
    params: ?*PathParams,
) ?*const Endpoint {
    const slot = MethodSlot.fromFalcon(method) orelse return null;
    return self.matchSlot(slot, path, params);
}

/// Zero-allocation lookup for a `MethodSlot`.
pub fn matchSlot(
    self: *const RouteTable,
    slot: MethodSlot,
    path: []const u8,
    params: ?*PathParams,
) ?*const Endpoint {
    if (!self.registered_methods.contains(slot)) return null;
    if (path.len == 0 or path[0] != '/') return null;

    const slot_idx = @backingInt(slot);
    const static_map = &self.static_routes[slot_idx];
    if (static_map.count() > 0) {
        if (static_map.get(path)) |ep| return ep;
        if (!self.has_dynamic.contains(slot)) return null;
    }

    const root = &self.trees[slot_idx];
    return matchNode(root, path[1..], path.len == 1, params);
}

/// Single-lookup match with RFC 9110 `HEAD -> GET` fallback (never double-matches explicit `HEAD`).
pub fn matchWithHeadFallback(
    self: *const RouteTable,
    method: falcon.http.Method,
    path: []const u8,
    params: ?*PathParams,
) ?*const Endpoint {
    if (method == .head) {
        return self.matchSlot(.head, path, params) orelse
            self.matchSlot(.get, path, params);
    }
    return self.match(method, path, params);
}

/// Returns all standard methods that match `path` (automatically includes `.head` when `.get` matches).
pub fn allowedMethods(self: *const RouteTable, path: []const u8) MethodSet {
    var set: MethodSet = .{};
    if (path.len == 0 or path[0] != '/') return set;

    var it = self.registered_methods.iterator();
    while (it.next()) |m| {
        if (self.matchSlot(m, path, null) != null) {
            set.insert(m);
        }
    }
    if (set.contains(.get)) set.insert(.head);
    return set;
}

/// Returns the total number of registered routes across all standard methods.
pub fn routeCount(self: *const RouteTable) usize {
    return self.route_count;
}

/// Visits every registered route in deterministic order (method order, then sorted static
/// children, param child, wildcard child). Zero heap allocation.
pub fn visit(
    self: *const RouteTable,
    ctx: anytype,
    comptime visitor: anytype,
) VisitReturnType(@TypeOf(visitor)) {
    const Ret = VisitReturnType(@TypeOf(visitor));
    var it = self.registered_methods.iterator();
    while (it.next()) |slot| {
        const res = visitNode(&self.trees[@backingInt(slot)], slot, ctx, visitor);
        if (@typeInfo(Ret) == .error_union) try res;
    }
}

/// Pure query returning the first route whose handler requires an `extract.Path` parameter
/// absent from the final resolved pattern, or `null` when every route is valid.
pub fn findParamMismatch(self: *const RouteTable) ?ValidationMismatch {
    var mismatch: ?ValidationMismatch = null;
    const Finder = struct {
        fn check(out: *?ValidationMismatch, info: RouteInfo) void {
            if (out.* != null) return;
            for (info.endpoint.required_params) |req_name| {
                if (!patternCapturesParam(info.endpoint.pattern, req_name)) {
                    out.* = .{
                        .method = info.method,
                        .pattern = info.endpoint.pattern,
                        .param = req_name,
                    };
                    return;
                }
            }
        }
    };
    self.visit(&mismatch, Finder.check);
    return mismatch;
}

/// Validates that every registered route satisfies its handler's comptime-known required
/// `extract.Path` parameters against the final resolved route pattern (after `scope`/`nest`/`merge`).
pub fn validate(self: *const RouteTable) ValidationError!void {
    if (self.findParamMismatch()) |m| {
        std.log.scoped(.wing).warn(
            "route '{s} {s}' requires path param ':{s}' not present in route pattern",
            .{ m.method.asSlice(), m.pattern, m.param },
        );
        return error.UnmatchedPathParam;
    }
}

/// Formats `Allow` header value (e.g. `"GET, HEAD, POST"`) into `buf` (stack fast path; max 8 methods < 72 bytes).
pub fn formatAllowHeader(set: MethodSet, buf: *[96]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    var it = set.iterator();
    while (it.next()) |m| {
        if (!first) w.writeAll(", ") catch unreachable;
        w.writeAll(m.asSlice()) catch unreachable;
        first = false;
    }
    return w.buffered();
}

// ── Internal helpers ─────────────────────────────────────────────────────

pub const TempPath = struct {
    slice: []const u8,
    owned: ?[]u8 = null,

    pub fn free(self: TempPath, gpa: std.mem.Allocator) void {
        if (self.owned) |buf| gpa.free(buf);
    }
};

pub fn joinPathTemp(
    stack_buf: []u8,
    gpa: std.mem.Allocator,
    prefix: []const u8,
    path: []const u8,
) error{OutOfMemory}!TempPath {
    if (std.mem.eql(u8, prefix, "/")) return .{ .slice = path };
    if (std.mem.eql(u8, path, "/")) return .{ .slice = prefix };
    const total = prefix.len + path.len;
    if (total <= stack_buf.len) {
        @memcpy(stack_buf[0..prefix.len], prefix);
        @memcpy(stack_buf[prefix.len..total], path);
        return .{ .slice = stack_buf[0..total] };
    }
    const owned = try gpa.alloc(u8, total);
    @memcpy(owned[0..prefix.len], prefix);
    @memcpy(owned[prefix.len..total], path);
    return .{ .slice = owned, .owned = owned };
}

fn validatePath(path: []const u8, allow_wildcard: bool) error{MalformedPath}!usize {
    if (path.len == 0 or path[0] != '/') return error.MalformedPath;
    if (path.len == 1) return 0; // "/"
    if (path[path.len - 1] == '/') return error.MalformedPath; // reject non-root trailing slash

    var param_names: [PathParams.max_params][]const u8 = undefined;
    var param_count: usize = 0;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return error.MalformedPath; // reject "//"
        if (seg[0] == ':' or seg[0] == '*') {
            const is_wild = seg[0] == '*';
            const name = seg[1..];
            if (name.len == 0) return error.MalformedPath;
            if (is_wild and (!allow_wildcard or it.next() != null)) return error.MalformedPath;
            if (param_count >= PathParams.max_params) return error.MalformedPath;
            for (param_names[0..param_count]) |prev| {
                if (std.mem.eql(u8, prev, name)) return error.MalformedPath;
            }
            param_names[param_count] = name;
            param_count += 1;
            if (is_wild) break;
        }
    }
    return param_count;
}

fn checkPathConflict(root: *const Node, path: []const u8) error{RouteConflict}!void {
    if (path.len == 1) {
        if (root.endpoint != null) return error.RouteConflict;
        return;
    }
    var node = root;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg[0] == ':' or seg[0] == '*') {
            const is_wild = seg[0] == '*';
            const child = (if (is_wild) node.wildcard_child else node.param_child) orelse return;
            if (!std.mem.eql(u8, child.capture, seg[1..])) return error.RouteConflict;
            node = child;
            if (is_wild) break;
        } else {
            node = node.findStatic(seg) orelse return;
        }
    }
    if (node.endpoint != null) return error.RouteConflict;
}

fn newChild(self: *RouteTable, init_node: Node) error{OutOfMemory}!*Node {
    const child = try self.arena.allocator().create(Node);
    child.* = init_node;
    return child;
}

fn matchNode(
    start_node: *const Node,
    start_rest: []const u8,
    start_at_end: bool,
    params: ?*PathParams,
) ?*const Endpoint {
    var node = start_node;
    var rest = start_rest;
    var at_end = start_at_end;

    while (true) {
        if (at_end) {
            return node.endpoint;
        }

        const slash = std.mem.findScalar(u8, rest, '/');
        const seg = if (slash) |i| rest[0..i] else rest;
        const tail = if (slash) |i| rest[i + 1 ..] else rest[rest.len..];
        const tail_end = slash == null;

        // Zero-recursion fast path when no param/wildcard backtracking is possible here.
        if (node.param_child == null and node.wildcard_child == null) {
            node = node.findStatic(seg) orelse return null;
            rest = tail;
            at_end = tail_end;
            continue;
        }

        if (node.findStatic(seg)) |child| {
            if (matchNode(child, tail, tail_end, params)) |ep| return ep;
        }
        if (node.param_child) |child| {
            if (seg.len > 0) {
                if (params) |p| {
                    if (p.len < PathParams.max_params) {
                        p.append(child.capture, seg);
                        if (matchNode(child, tail, tail_end, p)) |ep| return ep;
                        p.len -= 1; // backtrack
                    }
                } else {
                    if (matchNode(child, tail, tail_end, null)) |ep| return ep;
                }
            }
        }
        if (node.wildcard_child) |child| {
            if (seg.len > 0) {
                if (child.endpoint) |ep| {
                    if (params) |p| {
                        if (p.len < PathParams.max_params) {
                            p.append(child.capture, rest);
                            return ep;
                        }
                    } else {
                        return ep;
                    }
                }
            }
        }
        return null;
    }
}

fn VisitReturnType(comptime VisitorFn: type) type {
    const info = @typeInfo(VisitorFn);
    if (info != .@"fn") @compileError("wing: RouteTable.visit expects a function");
    return info.@"fn".return_type orelse @compileError("wing: RouteTable.visit visitor cannot have generic return type");
}

fn visitNode(
    node: *const Node,
    slot: MethodSlot,
    ctx: anytype,
    comptime visitor: anytype,
) VisitReturnType(@TypeOf(visitor)) {
    const Ret = VisitReturnType(@TypeOf(visitor));
    const is_err = comptime @typeInfo(Ret) == .error_union;
    if (node.endpoint) |ep| {
        const res = visitor(ctx, RouteInfo{ .method = slot.toFalcon(), .endpoint = ep });
        if (is_err) try res;
    }
    for (node.static_children.items) |child| {
        const res = visitNode(child.node, slot, ctx, visitor);
        if (is_err) try res;
    }
    if (node.param_child) |child| {
        const res = visitNode(child, slot, ctx, visitor);
        if (is_err) try res;
    }
    if (node.wildcard_child) |child| {
        const res = visitNode(child, slot, ctx, visitor);
        if (is_err) try res;
    }
}

pub fn patternCapturesParam(pattern: []const u8, name: []const u8) bool {
    if (pattern.len <= 1) return false;
    var it = std.mem.splitScalar(u8, pattern[1..], '/');
    while (it.next()) |seg| {
        if (seg.len > 1 and (seg[0] == ':' or seg[0] == '*') and std.mem.eql(u8, seg[1..], name)) {
            return true;
        }
    }
    return false;
}

// ── Tests ────────────────────────────────────────────────────────────────

fn dummyHandler(_: *anyopaque) anyerror!void {}

test "RouteTable: precedence, backtracking, dynamic path copy, and unsupported methods" {
    var table = RouteTable.init(std.testing.allocator);
    defer table.deinit();

    // Register from a stack buffer that is overwritten immediately afterwards.
    {
        var dyn_buf: [32]u8 = undefined;
        const dyn = try std.fmt.bufPrint(&dyn_buf, "/users/:id/posts", .{});
        try table.add(.get, dyn, dummyHandler, .{});
        @memset(&dyn_buf, 'X');
    }
    try table.add(.get, "/users/new", dummyHandler, .{});
    try table.add(.get, "/users/:id", dummyHandler, .{});
    try table.add(.get, "/assets/*path", dummyHandler, .{});

    try std.testing.expectError(error.UnsupportedMethod, table.add(.connect, "/t", dummyHandler, .{}));
    try std.testing.expectError(error.UnsupportedMethod, table.add(.{ .other = "PURGE" }, "/t", dummyHandler, .{}));

    var p: PathParams = .{};
    const ep1 = table.match(.get, "/users/new", &p).?;
    try std.testing.expectEqualStrings("/users/new", ep1.pattern);
    try std.testing.expectEqual(@as(usize, 0), p.len);

    // Backtracking: /users/new/posts must backtrack from static "new" into param ":id".
    p.clear();
    const ep2 = table.match(.get, "/users/new/posts", &p).?;
    try std.testing.expectEqualStrings("/users/:id/posts", ep2.pattern);
    try std.testing.expectEqualStrings("new", p.get("id").?);

    p.clear();
    const ep3 = table.match(.get, "/assets/js/app.js", &p).?;
    try std.testing.expectEqualStrings("/assets/*path", ep3.pattern);
    try std.testing.expectEqualStrings("js/app.js", p.get("path").?);

    // Wildcard requires non-empty first segment (rejects trailing slash and double slash).
    p.clear();
    try std.testing.expectEqual(@as(?*const Endpoint, null), table.match(.get, "/assets/", &p));
    try std.testing.expectEqual(@as(?*const Endpoint, null), table.match(.get, "/assets//js/app.js", &p));
    try std.testing.expectEqual(@as(usize, 0), p.len);

    // Zero timeout duration rejected at registration; `.none` and `.inherit` are valid.
    try std.testing.expectError(
        error.InvalidRouteOptions,
        table.add(.get, "/zero-timeout", dummyHandler, .{ .timeout = .{ .value = .zero } }),
    );
    try table.add(.get, "/no-timeout", dummyHandler, .{ .timeout = .none, .max_body_bytes = .none });
    try std.testing.expectEqual(@as(?zio.Duration, null), table.match(.get, "/no-timeout", null).?.options.resolvedTimeout());
    try std.testing.expectEqual(@as(?u64, null), table.match(.get, "/no-timeout", null).?.options.resolvedMaxBodyBytes());

    // OptionOverride tri-state merge semantics: `.inherit` keeps base, `.none` clears base, `.value` overrides.
    const base_opts: RouteOptions = .{
        .max_body_bytes = .{ .value = 1024 },
        .timeout = .{ .value = .fromSeconds(5) },
    };
    const cleared_opts = RouteOptions.merge(base_opts, .{ .timeout = .none, .max_body_bytes = .none });
    try std.testing.expectEqual(@as(?u64, null), cleared_opts.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(?zio.Duration, null), cleared_opts.resolvedTimeout());
    // Re-merging under another outer scope keeps `.none` cleared.
    const still_cleared = RouteOptions.merge(base_opts, cleared_opts);
    try std.testing.expectEqual(@as(?u64, null), still_cleared.resolvedMaxBodyBytes());
    try std.testing.expectEqual(@as(?zio.Duration, null), still_cleared.resolvedTimeout());

    // Self-nest and self-merge are rejected cleanly without mutating or clearing the table.
    try std.testing.expectError(error.RouteConflict, table.nest("/v1", &table));
    try std.testing.expectError(error.RouteConflict, table.merge(&table));
    try std.testing.expectEqualStrings("/users/new", table.match(.get, "/users/new", null).?.pattern);

    // HEAD falls back to GET; null params performs zero-stack presence match.
    try std.testing.expectEqualStrings("/users/new", table.matchWithHeadFallback(.head, "/users/new", null).?.pattern);
    try std.testing.expectEqual(@as(?*const Endpoint, null), table.match(.{ .other = "PURGE" }, "/users/new", null));
}

test "RouteTable: malformed paths, duplicate param names, trailing slashes, and >16 params rejected" {
    var table = RouteTable.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectError(error.MalformedPath, table.add(.get, "", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "users", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/users/", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/a//b", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/:", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/*", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/*a/b", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/orgs/:id/users/:id", dummyHandler, .{}));
    try std.testing.expectError(error.MalformedPath, table.add(.get, "/:a/*a", dummyHandler, .{}));

    const too_many = "/:p1/:p2/:p3/:p4/:p5/:p6/:p7/:p8/:p9/:p10/:p11/:p12/:p13/:p14/:p15/:p16/:p17";
    try std.testing.expectError(error.MalformedPath, table.add(.get, too_many, dummyHandler, .{}));
}

test "RouteTable: nest/merge work across distinct allocators and remain atomic on RouteConflict" {
    var gpa_a: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer std.debug.assert(gpa_a.deinit() == 0);
    var gpa_b: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer std.debug.assert(gpa_b.deinit() == 0);

    var root = RouteTable.init(gpa_a.allocator());
    defer root.deinit();

    {
        var sub = RouteTable.init(gpa_b.allocator());
        defer sub.deinit();
        try sub.add(.get, "/", dummyHandler, .{});
        try sub.add(.get, "/:id", dummyHandler, .{});
        try root.nest("/api/v1/users", &sub);
    }

    var p: PathParams = .{};
    const ep_index = root.match(.get, "/api/v1/users", &p).?;
    try std.testing.expectEqualStrings("/api/v1/users", ep_index.pattern);

    p.clear();
    const ep_item = root.match(.get, "/api/v1/users/99", &p).?;
    try std.testing.expectEqualStrings("/api/v1/users/:id", ep_item.pattern);
    try std.testing.expectEqualStrings("99", p.get("id").?);

    // Allowed methods include HEAD when GET is registered.
    const allowed = root.allowedMethods("/api/v1/users/99");
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("GET, HEAD", RouteTable.formatAllowHeader(allowed, &buf));

    // Atomic conflict check: second tree conflicts, first tree must NOT be mutated into root.
    var conflicting = RouteTable.init(gpa_b.allocator());
    defer conflicting.deinit();
    try conflicting.add(.post, "/brand-new", dummyHandler, .{});
    try conflicting.add(.get, "/api/v1/users", dummyHandler, .{});
    try std.testing.expectError(error.RouteConflict, root.merge(&conflicting));
    try std.testing.expectEqual(@as(?*const Endpoint, null), root.match(.post, "/brand-new", null));
    try std.testing.expect(conflicting.match(.post, "/brand-new", null) != null);

    // Duplicate param name across nest prefix + child is rejected.
    var dup_sub = RouteTable.init(gpa_b.allocator());
    defer dup_sub.deinit();
    try dup_sub.add(.get, "/:id", dummyHandler, .{});
    try std.testing.expectError(error.MalformedPath, root.nest("/orgs/:id", &dup_sub));

    // Nesting that pushes combined params past 16 is rejected.
    var deep = RouteTable.init(gpa_b.allocator());
    defer deep.deinit();
    try deep.add(.get, "/:p1/:p2/:p3/:p4/:p5/:p6/:p7/:p8/:p9/:p10", dummyHandler, .{});
    try std.testing.expectError(
        error.MalformedPath,
        root.nest("/:a1/:a2/:a3/:a4/:a5/:a6/:a7", &deep),
    );
}

test "RouteTable: wide static nodes binary search, nest, validatePrefix, visit, and validate()" {
    var table = RouteTable.init(std.testing.allocator);
    defer table.deinit();

    const names = [_][]const u8{
        "/api/zeta",  "/api/alpha", "/api/omega", "/api/beta",  "/api/gamma",
        "/api/delta", "/api/iota",  "/api/kappa", "/api/theta", "/api/sigma",
        "/api/mu",    "/api/nu",
    };
    for (names) |p| try table.add(.get, p, dummyHandler, .{});

    var sub = RouteTable.init(std.testing.allocator);
    defer sub.deinit();
    try sub.add(.get, "/epsilon", dummyHandler, .{});
    try sub.add(.get, "/lambda", dummyHandler, .{});
    try table.nest("/api", &sub);

    for (names) |p| {
        try std.testing.expectEqualStrings(p, table.match(.get, p, null).?.pattern);
    }
    try std.testing.expectEqualStrings("/api/epsilon", table.match(.get, "/api/epsilon", null).?.pattern);
    try std.testing.expectEqualStrings("/api/lambda", table.match(.get, "/api/lambda", null).?.pattern);
    try std.testing.expectEqual(@as(?*const Endpoint, null), table.match(.get, "/api/missing", null));
    try std.testing.expectEqual(@as(?*const Endpoint, null), table.match(.delete, "/api/alpha", null));

    try RouteTable.validatePrefix("/");
    try RouteTable.validatePrefix("/api/v1");
    try std.testing.expectError(error.MalformedPath, RouteTable.validatePrefix(""));
    try std.testing.expectError(error.MalformedPath, RouteTable.validatePrefix("api"));
    try std.testing.expectError(error.MalformedPath, RouteTable.validatePrefix("/api/"));
    try std.testing.expectError(error.MalformedPath, RouteTable.validatePrefix("/api/*rest"));

    // Empty nest/merge is a no-op.
    var empty = RouteTable.init(std.testing.allocator);
    defer empty.deinit();
    try table.nest("/empty", &empty);
    try table.merge(&empty);

    // Sub-router with required parent param passes validate() once nested under /:org.
    var org_sub = RouteTable.init(std.testing.allocator);
    defer org_sub.deinit();
    try org_sub.addBound(.get, "/members/:id", dummyHandler, .{}, &.{ "org", "id" });
    try org_sub.addBound(.get, "/files/*path", dummyHandler, .{}, &.{ "org", "path" });
    try table.nest("/orgs/:org", &org_sub);
    try table.validate();

    // routeCount and deterministic visit count match.
    try std.testing.expectEqual(@as(usize, 16), table.routeCount());
    var visited: usize = 0;
    table.visit(&visited, struct {
        fn count(n: *usize, _: RouteInfo) void {
            n.* += 1;
        }
    }.count);
    try std.testing.expectEqual(@as(usize, 16), visited);

    // Mismatched required param fails validate() and exposes public `falcon.http.Method`.
    try table.addBound(.post, "/items/:item_id", dummyHandler, .{}, &.{"id"});
    const mm = table.findParamMismatch().?;
    try std.testing.expectEqual(falcon.http.Method.post, mm.method);
    try std.testing.expectEqualStrings("/items/:item_id", mm.pattern);
    try std.testing.expectEqualStrings("id", mm.param);
    try std.testing.expectError(error.UnmatchedPathParam, table.validate());
}

test "RouteTable: nestWith deduplicates shared GroupLayer.data across child routes" {
    var root = RouteTable.init(std.testing.allocator);
    defer root.deinit();
    var sub = RouteTable.init(std.testing.allocator);
    defer sub.deinit();

    const DummyLayer = struct {
        fn run(_: ?*const anyopaque, ctx: *anyopaque, next: LayerNext) anyerror!void {
            return next.call(ctx);
        }
    };
    const sub_arena = sub.arena.allocator();
    const payload = try sub_arena.create(u64);
    payload.* = 0xdeadbeef;
    const shared_layers = try sub_arena.dupe(GroupLayer, &.{.{
        .run = DummyLayer.run,
        .data = @ptrCast(payload),
        .data_size = @sizeOf(u64),
        .data_align = .fromByteUnits(@alignOf(u64)),
    }});

    try sub.addBoundWithLayers(.get, "/a", dummyHandler, shared_layers, .{}, &.{});
    try sub.addBoundWithLayers(.get, "/b", dummyHandler, shared_layers, .{}, &.{});
    try sub.addBoundWithLayers(.post, "/c", dummyHandler, shared_layers, .{}, &.{});

    try root.nest("/api", &sub);

    const ep_a = root.match(.get, "/api/a", null).?;
    const ep_b = root.match(.get, "/api/b", null).?;
    const ep_c = root.match(.post, "/api/c", null).?;
    try std.testing.expectEqual(@as(usize, 1), ep_a.group_layers.len);
    // All three nested routes share ONE deduplicated clone inside `root.arena`.
    try std.testing.expect(ep_a.group_layers[0].data != null);
    try std.testing.expectEqual(ep_a.group_layers[0].data, ep_b.group_layers[0].data);
    try std.testing.expectEqual(ep_a.group_layers[0].data, ep_c.group_layers[0].data);
    const cloned_val: *const u64 = @ptrCast(@alignCast(ep_a.group_layers[0].data.?));
    try std.testing.expectEqual(@as(u64, 0xdeadbeef), cloned_val.*);
}

test "RouteTable: OOM injection preserves atomicity (no orphan nodes, nestWith rollback) without leaks" {
    const Scenario = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var table = RouteTable.init(gpa);
            defer table.deinit();

            const routes = [_]struct { m: falcon.http.Method, p: []const u8 }{
                .{ .m = .get, .p = "/" },
                .{ .m = .get, .p = "/health" },
                .{ .m = .get, .p = "/users/:id" },
                .{ .m = .get, .p = "/users/:id/posts" },
                .{ .m = .post, .p = "/users" },
                .{ .m = .get, .p = "/assets/*path" },
            };
            for (routes) |r| {
                table.add(r.m, r.p, dummyHandler, .{}) catch |err| {
                    var visited: usize = 0;
                    table.visit(&visited, struct {
                        fn count(n: *usize, _: RouteInfo) void {
                            n.* += 1;
                        }
                    }.count);
                    std.debug.assert(visited == table.routeCount());
                    return err;
                };
            }

            // OOM while adding a multi-segment param route must NOT leave orphan `:old` node.
            var sub = RouteTable.init(gpa);
            defer sub.deinit();
            try sub.add(.get, "/ping", dummyHandler, .{});
            try sub.add(.get, "/items/:item_id/details", dummyHandler, .{});
            const before_count = table.routeCount();
            table.nest("/sub", &sub) catch |err| {
                std.debug.assert(table.routeCount() == before_count);
                std.debug.assert(sub.routeCount() == 2);
                std.debug.assert(table.match(.get, "/sub/ping", null) == null);
                var visited: usize = 0;
                table.visit(&visited, struct {
                    fn count(n: *usize, _: RouteInfo) void {
                        n.* += 1;
                    }
                }.count);
                std.debug.assert(visited == before_count);
                return err;
            };
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}

test "RouteTable: fuzz match and allowedMethods invariants" {
    var table = RouteTable.init(std.testing.allocator);
    defer table.deinit();

    try table.add(.get, "/", dummyHandler, .{});
    try table.add(.get, "/users/new", dummyHandler, .{});
    try table.add(.get, "/users/:id", dummyHandler, .{});
    try table.add(.post, "/users/:id/posts", dummyHandler, .{});
    try table.add(.get, "/assets/*path", dummyHandler, .{});

    const Context = struct { table: *const RouteTable };
    try std.testing.fuzz(Context{ .table = &table }, struct {
        fn testOne(ctx: Context, smith: *std.testing.Smith) !void {
            var buf: [128]u8 = undefined;
            const path = buf[0..smith.slice(&buf)];
            const slot = smith.value(MethodSlot);

            var params: PathParams = .{};
            const matched = ctx.table.matchSlot(slot, path, &params);
            try std.testing.expect(params.len <= PathParams.max_params);
            const allowed = ctx.table.allowedMethods(path);
            if (matched != null) {
                try std.testing.expect(allowed.contains(slot));
                if (slot == .get) try std.testing.expect(allowed.contains(.head));
            }
        }
    }.testOne, .{});
}
