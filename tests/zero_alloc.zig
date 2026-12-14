//! Steady-state zero-allocation regression gate (`zig build test`).
//!
//! Uses `wing.testing.TestClient` with distinct `client_gpa` and `server_gpa`
//! (wrapped in `tests/CountingAllocator.zig`) so client allocations never pollute server counts.
//!
//! Verifies STRICTLY `0` server `gpa` `alloc`, `resize`, `remap`, and `free` calls across
//! steady-state keep-alive requests covering:
//! 1. `GET` API (`request_id -> loggerWith -> Cors -> >8 outer headers -> recover(jsonErrorEnvelope)`,
//!    `extract.Path`, `extract.Query`, `ctx.state.db`, `respond.Json(User)` <= 6 KiB scratch).
//! 2. `POST` write API with a `~2 KiB` JSON body (`falcon.Request.readBody`
//!    borrowing directly from `ConnSlab.read_buf` without spilling `6 KiB` `scratch`).
//! 3. CORS `OPTIONS` preflight, `404 Not Found`, `405 Method Not Allowed`, `recover` `400`
//!    with > 8 outer headers + dirty inner header rollback via `falcon.Response.headerMark()`,
//!    and `Set-Cookie` (`<= 512 B` stack fast path + > 512 B scratch rewind).

const std = @import("std");
const zio = @import("zio");
const wing = @import("wing");
const falcon = wing.falcon;
const TestClient = wing.testing.TestClient;
const CountingAllocator = @import("CountingAllocator.zig");

pub const zio_options: zio.Options = .{
    .debug_cancel = true,
};

const Db = struct {
    reads: std.atomic.Value(u32) = .init(0),
    writes: std.atomic.Value(u32) = .init(0),
};
const State = struct {
    pub const Locals = struct {
        user_id: ?u64 = null,
    };
    db: Db = .{},
};
const Ctx = wing.Context(State);
const User = struct { id: u64, page: u32, name: []const u8 };
const WriteReq = struct { name: []const u8, bio: []const u8 };
const WriteResp = struct { ok: bool, bio_len: usize };

const ZeroAllocGuard = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        if (ctx.req.header("x-rate-limit") != null) return error.TooManyRequests;
        return next.call(ctx);
    }
};

const ScopedTag = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        ctx.locals.user_id = 7;
        return next.call(ctx);
    }
};

/// Appends 8 security/trace headers before `recover` so total outer headers > 8,
/// proving `falcon.Response.headerMark()` / `rollbackHeadersUncommitted()` stays strictly zero-alloc.
const ManyOuterHeaders = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        try ctx.res.setHeader("X-Outer-1", "v1");
        try ctx.res.setHeader("X-Outer-2", "v2");
        try ctx.res.setHeader("X-Outer-3", "v3");
        try ctx.res.setHeader("X-Outer-4", "v4");
        try ctx.res.setHeader("X-Outer-5", "v5");
        try ctx.res.setHeader("X-Outer-6", "v6");
        try ctx.res.setHeader("X-Outer-7", "v7");
        try ctx.res.setHeader("X-Outer-8", "v8");
        return next.call(ctx);
    }
};

const ZeroAllocAuditSink = struct {
    hits: std.atomic.Value(u32) = .init(0),
    pub fn log(self: *@This(), _: wing.middleware.AccessLog, ctx: *const Ctx) void {
        if (ctx.locals.user_id != null or ctx.handledError() != null or ctx.res.status() != null) {
            _ = self.hits.fetchAdd(1, .monotonic);
        }
    }
};

fn getUser(
    ctx: *Ctx,
    path: wing.extract.Path(struct { id: u64 }),
    q: wing.extract.Query(struct { page: u32 = 1 }),
) !wing.respond.Json(User) {
    _ = ctx.state.db.reads.fetchAdd(1, .monotonic);
    try ctx.setCookie(.{ .name = "sid", .value = "tok123", .path = "/", .http_only = true });
    return .{ .value = .{ .id = path.value.id, .page = q.value.page, .name = "ada" } };
}

fn longCookieHandler(ctx: *Ctx) ![]const u8 {
    // > 512 B exercises `cookie.appendToResponse`'s arena fallback + `defer alloc_w.deinit()` scratch rewind.
    const big_val: [600]u8 = @splat('v');
    try ctx.setCookie(.{ .name = "big", .value = &big_val, .path = "/", .http_only = true });
    return "cookie-ok";
}

fn createUser(
    ctx: *Ctx,
    body: wing.extract.Json(WriteReq),
) !wing.respond.Json(WriteResp) {
    _ = ctx.state.db.writes.fetchAdd(1, .monotonic);
    return .{ .value = .{ .ok = true, .bio_len = body.value.bio.len } };
}

fn healthHandler() []const u8 {
    return "ok";
}

fn conflictHandler(ctx: *Ctx) !void {
    // Mutate an outer header and append a dirty inner header before failing to exercise
    // `falcon.Response.rollbackHeadersUncommitted()` with > 8 outer headers at 0 gpa ops.
    try ctx.res.setHeader("X-Outer-1", "spoofed");
    try ctx.res.appendHeader("X-Dirty-Inner", "should-be-dropped");
    return error.BadRequest;
}

fn jsonErrorEnvelope(ctx: *Ctx, err: anyerror) anyerror!void {
    const status = wing.defaultErrorStatus(err);
    const field = if (ctx.extractDetail()) |d| d.field else "";
    try ctx.res.json(status, .{
        .@"error" = @errorName(err),
        .field = field,
        .request_id = ctx.request_id,
    });
}

test "steady-state keep-alive Wing API (GET, 2KiB POST JSON, preflight, 404/405/recover) performs 0 server gpa ops" {
    try std.testing.expect(zio_options.debug_cancel);

    var server_safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = server_safe.deinit();
        if (leaks != 0) std.debug.panic("server memory leak detected: {d}", .{leaks});
    }
    var counting = CountingAllocator.init(server_safe.allocator());
    const server_gpa = counting.allocator();

    var client_safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = client_safe.deinit();
        if (leaks != 0) std.debug.panic("client memory leak detected: {d}", .{leaks});
    }
    const client_gpa = client_safe.allocator();

    const runtime = try zio.Runtime.init(client_gpa, falcon.defaultRuntimeOptions(.exact(2)));
    defer runtime.deinit();

    var sub_users = wing.Router(State).init(client_gpa);
    defer sub_users.deinit();
    try sub_users.get("/:id", getUser);
    try sub_users.post("/", createUser);

    var router = wing.Router(State).init(client_gpa);
    defer router.deinit();
    try router.get("/api/v1/health", healthHandler);
    try router.get("/api/v1/bad", conflictHandler);
    try router.get("/api/v1/long-cookie", longCookieHandler);
    var v1 = try router.scope("/api/v1", .{ScopedTag{}});
    try v1.nest("/users", &sub_users);

    var state: State = .{};
    var audit_sink: ZeroAllocAuditSink = .{};
    var app = try wing.initApp(&router, &state, .{
        wing.middleware.request_id,
        wing.middleware.loggerWith(&audit_sink),
        try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://app.example.com"} }),
        ManyOuterHeaders{},
        wing.middleware.recover(jsonErrorEnvelope),
        ZeroAllocGuard{},
    });

    var client = try TestClient.start(client_gpa, server_gpa, runtime, .{}, &app);
    defer client.deinit();

    const req_opts: TestClient.RequestOptions = .{
        .headers = &.{.{ .name = "Origin", .value = "https://app.example.com" }},
    };

    // Build a ~2 KiB JSON POST payload (tests zero-copy Request.readBody).
    const bio: [2048]u8 = @splat('b');
    const post_body = try client_gpa.print("{{\"name\":\"grace\",\"bio\":\"{s}\"}}", .{&bio});
    defer client_gpa.free(post_body);

    // Warmup allocates ConnSlab + DateCache slot on server_gpa.
    {
        var warmup = try client.request(.GET, "/api/v1/users/42?page=2", req_opts);
        defer warmup.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, warmup.status);
        try std.testing.expectEqualStrings("https://app.example.com", warmup.header("access-control-allow-origin").?);
    }

    const before = counting.snapshot();

    // 1. 100 GET requests with Path (including percent-encoded numeric scalar), Query, Set-Cookie, Cors, Json <= 6 KiB scratch
    for (0..100) |i| {
        const url = if (i % 2 == 0) "/api/v1/users/42?page=2" else "/api/v1/users/%34%32?page=%32";
        var r = try client.request(.GET, url, req_opts);
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expect(std.mem.find(u8, r.body, "\"ada\"") != null);
    }

    // 1b. 20 pure-static O(1) GET hits
    for (0..20) |_| {
        var r = try client.request(.GET, "/api/v1/health", req_opts);
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("ok", r.body);
    }

    // 2. 20 POST JSON write requests (~2 KiB payload, zero-copy borrowed from read_buf)
    for (0..20) |_| {
        var r = try client.request(.POST, "/api/v1/users", .{
            .headers = &.{.{ .name = "Origin", .value = "https://app.example.com" }},
            .content_type = "application/json",
            .body = post_body,
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expect(std.mem.find(u8, r.body, "2048") != null);
    }

    // 3. CORS preflight, JSON 404, JSON 405 (+Allow), and JSON recover 400 (all via falcon.Response.json scratch fast path)
    {
        var r_opt = try client.options("/api/v1/users", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r_opt.deinit();
        try std.testing.expectEqual(wing.http.Status.no_content, r_opt.status);

        var r_404 = try client.request(.GET, "/api/v1/missing", req_opts);
        defer r_404.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r_404.status);
        try std.testing.expectEqualStrings("application/json", r_404.header("content-type").?);

        var r_405 = try client.request(.DELETE, "/api/v1/users", req_opts);
        defer r_405.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r_405.status);
        try std.testing.expectEqualStrings("application/json", r_405.header("content-type").?);

        var r_400 = try client.request(.GET, "/api/v1/bad", req_opts);
        defer r_400.deinit();
        try std.testing.expectEqual(wing.http.Status.bad_request, r_400.status);
        try std.testing.expectEqualStrings("application/json", r_400.header("content-type").?);
        try std.testing.expectEqualStrings("v1", r_400.header("x-outer-1").?);
        try std.testing.expectEqualStrings("v8", r_400.header("x-outer-8").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r_400.header("x-dirty-inner"));

        // Invalid query param exercises zero-alloc `ctx.extractDetail()` field reporting.
        var r_bad_q = try client.request(.GET, "/api/v1/users/42?page=notanumber", req_opts);
        defer r_bad_q.deinit();
        try std.testing.expectEqual(wing.http.Status.bad_request, r_bad_q.status);
        try std.testing.expect(std.mem.find(u8, r_bad_q.body, "\"field\":\"page\"") != null);

        // Inner guard rejection (429) flows through JSON `recover` with zero server allocations.
        var r_429 = try client.request(.GET, "/api/v1/users/42", .{
            .headers = &.{
                .{ .name = "Origin", .value = "https://app.example.com" },
                .{ .name = "X-Rate-Limit", .value = "1" },
            },
        });
        defer r_429.deinit();
        try std.testing.expectEqual(wing.http.Status.too_many_requests, r_429.status);
        try std.testing.expectEqualStrings("application/json", r_429.header("content-type").?);

        // Oversized (> 512 B) Set-Cookie exercises scratch rewind without spilling to server_gpa.
        var r_cookie = try client.request(.GET, "/api/v1/long-cookie", req_opts);
        defer r_cookie.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_cookie.status);
        try std.testing.expect(r_cookie.header("set-cookie").?.len > 600);
    }

    const after = counting.snapshot();
    try std.testing.expectEqual(before.alloc_count, after.alloc_count);
    try std.testing.expectEqual(before.resize_count, after.resize_count);
    try std.testing.expectEqual(before.remap_count, after.remap_count);
    try std.testing.expectEqual(before.free_count, after.free_count);
    try std.testing.expectEqual(@as(u32, 101), state.db.reads.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 20), state.db.writes.load(.monotonic));
    try std.testing.expect(audit_sink.hits.load(.monotonic) >= 146);
}
