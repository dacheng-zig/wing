//! Full-stack integration test suite for Wing on Falcon.
//!
//! Runs with `debug_cancel = true` and `std.heap.SafeAllocator`, covering routing,
//! extractors, responders, CORS, static files, SSE, WebSocket, graceful drain,
//! custom `recover`, `fallback`, `nest`/`merge`/nested `scope`, and
//! per-route `timeout` end-to-end over loopback TCP (`wing.testing.TestClient`).

const std = @import("std");
const zio = @import("zio");
const wing = @import("wing");
const falcon = wing.falcon;
const TestClient = wing.testing.TestClient;

pub const zio_options: zio.Options = .{
    .debug_cancel = true,
};

const Db = struct {
    next_id: std.atomic.Value(u64) = .init(1),
    post_hits: std.atomic.Value(u32) = .init(0),
    admin_hits: std.atomic.Value(u32) = .init(0),
    explicit_options_hits: std.atomic.Value(u32) = .init(0),
};

const AuthCfg = struct {
    token: []const u8 = "secret-token",
};

const AppState = struct {
    gpa: std.mem.Allocator,
    db: Db = .{},
    auth: *const AuthCfg,
    entered_shutdown_timeout: zio.Event = .init,
    saw_external_cancel: std.atomic.Value(bool) = .init(false),
};

const Ctx = wing.Context(AppState);

const User = struct {
    id: u64,
    name: []const u8,
};

const CreateUserReq = struct {
    name: []const u8,
};

const ApiResult = union(enum) {
    ok: wing.respond.Json(User),
    empty: wing.respond.Empty,

    pub fn toResponse(self: ApiResult, ctx: anytype) !void {
        switch (self) {
            .ok => |j| try j.toResponse(ctx),
            .empty => |e| try e.toResponse(ctx),
        }
    }
};

const EnumResponder = enum {
    accepted,
    gone,

    pub fn toResponse(self: EnumResponder, ctx: anytype) !void {
        switch (self) {
            .accepted => try ctx.res.text(.accepted, "accepted"),
            .gone => try ctx.res.text(.gone, "gone"),
        }
    }
};

// Stateless group auth middleware reading secret from `ctx.state.auth`.
const AdminAuth = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        const hdr = ctx.req.header("authorization") orelse return error.Unauthorized;
        const expected_prefix = "Bearer ";
        if (!std.mem.startsWith(u8, hdr, expected_prefix)) return error.Unauthorized;
        if (!std.mem.eql(u8, hdr[expected_prefix.len..], ctx.state.auth.token)) {
            return error.Forbidden;
        }
        return next.call(ctx);
    }
};

const SubTag = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        try ctx.res.setHeader("X-Sub-Group", "yes");
        return next.call(ctx);
    }
};

fn customErrorHandler(ctx: *Ctx, err: anyerror) anyerror!void {
    const status: wing.http.Status = switch (err) {
        error.UsernameTaken => .conflict,
        else => wing.defaultErrorStatus(err),
    };
    try ctx.res.text(status, status.phrase() orelse "Error");
}

// ── Handlers ─────────────────────────────────────────────────────────────

// Optional *Ctx omitted + percent-decoded Path & Query extractors.
fn getUserByName(
    path: wing.extract.Path(struct { name: []const u8 }),
    q: wing.extract.Query(struct { page: u32 = 1 }),
) !wing.respond.Json(User) {
    return .{ .value = .{ .id = q.value.page, .name = path.value.name } };
}

fn createUser(
    ctx: *Ctx,
    body: wing.extract.Json(CreateUserReq),
) !wing.respond.Created(User) {
    _ = ctx.state.db.post_hits.fetchAdd(1, .monotonic);
    const id = ctx.state.db.next_id.fetchAdd(1, .monotonic);
    return .{
        .value = .{ .id = id, .name = body.value.name },
        .location = try ctx.arena.print("/api/users/{d}", .{id}),
    };
}

fn patchUser(
    ctx: *Ctx,
    path: wing.extract.Path(struct { id: u64 }),
    body: wing.extract.Json(CreateUserReq),
) !wing.respond.Json(User) {
    _ = ctx;
    return .{ .value = .{ .id = path.value.id, .name = body.value.name } };
}

fn largeJson(_: *Ctx) !wing.respond.Json([]const u8) {
    // > 4 KiB exercises single-pass spill to ctx.arena while keeping exact Content-Length.
    const big: [5000]u8 = @splat('J');
    return .{ .value = &big };
}

fn unionResponder(q: wing.extract.Query(struct { empty: bool = false })) ApiResult {
    if (q.value.empty) return .{ .empty = .{} };
    return .{ .ok = .{ .value = .{ .id = 7, .name = "union-ok" } } };
}

fn enumResponder() EnumResponder {
    return .accepted;
}

fn htmlResponder() wing.respond.Html {
    return .{ .body = "<h1>hi</h1>" };
}

fn bytesResponder() wing.respond.Bytes {
    return .{ .body = "raw-bytes", .content_type = "application/x-custom" };
}

fn redirectResponder() wing.respond.Redirect {
    return .{ .location = "/target", .status = .moved_permanently };
}

fn headersEcho(
    ctx: *Ctx,
    hdrs: wing.extract.Headers(struct { x_client_ver: u16, x_tag: []const u8 = "def" }),
) ![]const u8 {
    return ctx.arena.print("v{d}:{s}", .{ hdrs.value.x_client_ver, hdrs.value.x_tag });
}

fn dirtyConflictHandler(ctx: *Ctx) !void {
    try ctx.res.setHeader("Content-Type", "application/json");
    try ctx.res.appendHeader("Set-Cookie", "dirty=1; Path=/");
    try ctx.res.setStatus(.created);
    return error.UsernameTaken;
}

fn multiCookieHandler(ctx: *Ctx) ![]const u8 {
    const a = ctx.cookie("a") orelse return error.BadRequest;
    const b_raw = ctx.cookie("b") orelse return error.BadRequest;
    const b = std.fmt.parseInt(u32, b_raw, 10) catch return error.BadRequest;
    try ctx.setCookie(.{ .name = "seen", .value = "yes", .path = "/", .http_only = true });
    return ctx.arena.print("{s}:{d}", .{ a, b });
}

fn formHandler(
    ctx: *Ctx,
    f: wing.extract.Form(struct { user: []const u8, age: u16 = 0 }),
) ![]const u8 {
    return ctx.arena.print("{s}={d}", .{ f.value.user, f.value.age });
}

fn multipartHandler(ctx: *Ctx, mp: wing.extract.Multipart) ![]const u8 {
    const f = mp.file("doc") orelse return error.InvalidMultipartBody;
    return ctx.arena.print("{s}:{s}:{s}", .{
        f.filename.?,
        f.data,
        mp.field("note") orelse "",
    });
}

fn limitedLogin(body: wing.extract.Bytes) ![]const u8 {
    return body.value;
}

fn explicitHeadHandler(ctx: *Ctx, path: wing.extract.Path(struct { id: u64 })) !void {
    try ctx.res.setHeader("X-Head-Count", try ctx.arena.print("{d}:{d}", .{ path.value.id, ctx.params.len }));
    try ctx.res.empty(.ok);
}

fn explicitOptionsHandler(ctx: *Ctx) ![]const u8 {
    _ = ctx.state.db.explicit_options_hits.fetchAdd(1, .monotonic);
    return "explicit-options";
}

fn adminAudit(ctx: *Ctx) ![]const u8 {
    _ = ctx.state.db.admin_hits.fetchAdd(1, .monotonic);
    return ctx.arena.print("audit:{s}", .{ctx.request_id});
}

fn nestedInfo() []const u8 {
    return "nested-ok";
}

fn mergedPing() []const u8 {
    return "merged-pong";
}

fn streamingHandler(ctx: *Ctx) !void {
    const bw = try ctx.res.startStreaming(.ok, null);
    try bw.writeAll("part1-");
    try bw.writeAll("part2");
    // Deliberately omit bw.finish() so App's ExecuteTerminal finishStreaming() completes it.
}

fn sseHandler(ctx: *Ctx) !void {
    var stream = try wing.sse.Stream.start(ctx.req, ctx.res, .{});
    try stream.send(.{ .event = "ping", .data = "hello-sse" });
    try stream.close();
}

fn wsHandler(ctx: *Ctx) !void {
    const origin = ctx.req.header("origin") orelse {
        try ctx.res.text(.forbidden, "origin forbidden");
        return;
    };
    if (!std.mem.eql(u8, origin, "https://app.example.com")) {
        try ctx.res.text(.forbidden, "origin forbidden");
        return;
    }
    var conn = try wing.ws.upgrade(ctx.req, ctx.res, .{});
    defer conn.deinit();
    try conn.sendText("ws-hello");
    try conn.close(.normal, "bye");
    return error.PostUpgradeErrorShouldNotCount500;
}

fn readyzHandler(ctx: *Ctx) !void {
    if (ctx.req.isDraining()) {
        try ctx.res.text(.service_unavailable, "draining");
        return;
    }
    try ctx.res.text(.ok, "ready");
}

fn slowSleepHandler(ctx: *Ctx) !void {
    try ctx.res.setHeader("Content-Type", "application/json");
    try ctx.res.appendHeader("Set-Cookie", "timeout_dirty=1");
    try zio.sleep(.fromSeconds(5));
    try ctx.res.text(.ok, "too-late");
}

fn slowBodyHandler(body: wing.extract.Bytes) ![]const u8 {
    return body.value;
}

fn slowStreamHandler(ctx: *Ctx) !void {
    const bw = try ctx.res.startStreaming(.ok, null);
    try bw.writeAll("stream-head");
    try bw.flush();
    try zio.sleep(.fromSeconds(5));
    try bw.finish();
}

fn shutdownRaceHandler(ctx: *Ctx) !void {
    ctx.state.entered_shutdown_timeout.set();
    zio.sleep(.fromSeconds(5)) catch |err| {
        if (err == error.Canceled) {
            ctx.state.saw_external_cancel.store(true, .release);
        }
        return err;
    };
}

fn translatedTimeoutHandler() ![]const u8 {
    zio.sleep(.fromSeconds(5)) catch return error.UsernameTaken;
    return "never";
}

const LenientResp = struct {
    name: []const u8,
    optional_note: ?[]const u8 = null,
};

fn lenientJsonHandler(
    body: wing.extract.JsonWith(CreateUserReq, .{ .ignore_unknown_fields = true }),
) wing.respond.Json(LenientResp) {
    return .{
        .value = .{ .name = body.value.name },
        .options = .{ .emit_null_optional_fields = false },
    };
}

fn sentinelStringHandler() [:0]const u8 {
    return "sentinel-ok";
}

fn buildTestRouter(gpa: std.mem.Allocator) !wing.Router(AppState) {
    var r = wing.Router(AppState).init(gpa);
    errdefer r.deinit();

    try r.get("/users/:name", getUserByName);
    try r.post("/api/users", createUser);
    try r.patch("/api/users/:id", patchUser);
    try r.get("/large-json", largeJson);
    try r.get("/union", unionResponder);
    try r.get("/enum", enumResponder);
    try r.get("/html", htmlResponder);
    try r.get("/bytes", bytesResponder);
    try r.get("/redirect", redirectResponder);
    try r.get("/headers", headersEcho);
    try r.get("/dirty-conflict", dirtyConflictHandler);
    try r.get("/cookies", multiCookieHandler);
    try r.post("/form", formHandler);
    try r.post("/multipart", multipartHandler);
    try r.add(.post, "/api/login", limitedLogin, .{ .max_body_bytes = .{ .value = 64 } });
    try r.head("/items/:id", explicitHeadHandler);
    try r.options("/custom-opt", explicitOptionsHandler);
    try r.get("/stream", streamingHandler);
    try r.get("/sse", sseHandler);
    try r.post("/sse", sseHandler);
    try r.get("/ws", wsHandler);
    try r.get("/readyz", readyzHandler);
    try r.static("/assets", "docs");
    try r.static("/src-static", "src");

    // Per-route timeouts (timeout << server grace_period so tests are race-free).
    try r.add(.get, "/slow-get", slowSleepHandler, .{ .timeout = .{ .value = .fromMilliseconds(40) } });
    try r.add(.post, "/slow-post-unread", slowSleepHandler, .{ .timeout = .{ .value = .fromMilliseconds(40) } });
    try r.add(.post, "/slow-body", slowBodyHandler, .{ .timeout = .{ .value = .fromMilliseconds(35) } });
    try r.add(.get, "/slow-stream", slowStreamHandler, .{ .timeout = .{ .value = .fromMilliseconds(40) } });
    try r.add(.get, "/shutdown-race", shutdownRaceHandler, .{ .timeout = .{ .value = .fromSeconds(5) } });
    try r.add(.get, "/timeout-translated", translatedTimeoutHandler, .{ .timeout = .{ .value = .fromMilliseconds(30) } });
    try r.post("/api/lenient-json", lenientJsonHandler);
    try r.get("/sentinel", sentinelStringHandler);

    // Stateless auth scope + nested sub-scope
    var admin = try r.scope("/admin", .{AdminAuth{}});
    try admin.get("/audit", adminAudit);
    var admin_sub = try admin.scope("/sub", .{SubTag{}});
    try admin_sub.get("/ping", mergedPing);

    // nest & merge composition
    var sub = wing.Router(AppState).init(gpa);
    defer sub.deinit();
    try sub.get("/info", nestedInfo);
    try r.nest("/nested", &sub);

    var extra = wing.Router(AppState).init(gpa);
    defer extra.deinit();
    try extra.get("/merged", mergedPing);
    try r.merge(&extra);

    return r;
}

test "full-stack Wing integration suite" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(2)));
    defer runtime.deinit();

    var router = try buildTestRouter(gpa);
    defer router.deinit();

    const auth_cfg: AuthCfg = .{};
    var state: AppState = .{ .gpa = gpa, .auth = &auth_cfg };
    var app = try wing.initApp(&router, &state, .{
        wing.middleware.request_id,
        wing.middleware.logger,
        try wing.middleware.Cors.init(.{
            .allow_origins = &.{"https://app.example.com"},
            .allow_methods = "GET, POST, PATCH, OPTIONS",
            .allow_credentials = true,
        }),
        wing.middleware.recover(customErrorHandler),
    });

    var client = try TestClient.start(gpa, gpa, runtime, .{
        .limits = .{
            .min_request_body_rate = .{
                .bytes_per_sec = 500,
                // Significantly larger than /slow-body's 35ms route timeout to prevent timer race flakes.
                .grace_period = .fromMilliseconds(150),
            },
        },
    }, &app);
    defer client.deinit();

    // ── Extractors, Responders, PATCH, 100-continue, Chunked request, Nest/Merge ──
    {
        var r = try client.request(.GET, "/users/ada%20lovelace?page=3", .{
            .headers = &.{
                .{ .name = "Origin", .value = "https://app.example.com" },
                .{ .name = "X-Request-Id", .value = "trace-123" },
            },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("trace-123", r.header("x-request-id").?);
        try std.testing.expectEqualStrings("https://app.example.com", r.header("access-control-allow-origin").?);
        try std.testing.expect(wing.http.headersContainToken(r.headers, "vary", "Origin"));
        const parsed = try r.json(User, gpa);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(u64, 3), parsed.value.id);
        try std.testing.expectEqualStrings("ada lovelace", parsed.value.name);
    }
    {
        // Request without Origin under non-wildcard CORS still emits Vary: Origin (cache poisoning defense).
        var r = try client.post("/api/users", "{\"name\":\"grace\"}", "application/json; charset=utf-8");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.created, r.status);
        try std.testing.expectEqualStrings("/api/users/1", r.header("location").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("access-control-allow-origin"));
        try std.testing.expect(wing.http.headersContainToken(r.headers, "vary", "Origin"));
    }
    {
        // TestClient.patch() + Expect: 100-continue skipped cleanly without poisoning keep-alive.
        var r_patch = try client.patch("/api/users/7", "{\"name\":\"patched\"}", "application/json");
        defer r_patch.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_patch.status);
        try std.testing.expect(std.mem.find(u8, r_patch.body, "\"patched\"") != null);

        var r_100 = try client.request(.POST, "/api/users", .{
            .headers = &.{.{ .name = "Expect", .value = "100-continue" }},
            .content_type = "application/json",
            .body = "{\"name\":\"after-100\"}",
        });
        defer r_100.deinit();
        try std.testing.expectEqual(wing.http.Status.created, r_100.status);

        // Chunked request body sent through `std.http.Client` chunked framing.
        var r_chunked = try client.request(.POST, "/api/users", .{
            .chunked = true,
            .content_type = "application/json",
            .body = "{\"name\":\"chunked\"}",
        });
        defer r_chunked.deinit();
        try std.testing.expectEqual(wing.http.Status.created, r_chunked.status);
    }
    {
        var r = try client.get("/large-json");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expect(r.header("content-length") != null);
        try std.testing.expectEqual(@as(usize, 5002), r.body.len);
    }
    {
        var r1 = try client.get("/union");
        defer r1.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r1.status);
        try std.testing.expect(std.mem.find(u8, r1.body, "union-ok") != null);

        var r2 = try client.get("/union?empty=true");
        defer r2.deinit();
        try std.testing.expectEqual(wing.http.Status.no_content, r2.status);
        try std.testing.expectEqual(@as(usize, 0), r2.body.len);

        var r_enum = try client.get("/enum");
        defer r_enum.deinit();
        try std.testing.expectEqual(wing.http.Status.accepted, r_enum.status);

        var r_html = try client.get("/html");
        defer r_html.deinit();
        try std.testing.expectEqualStrings("text/html; charset=utf-8", r_html.header("content-type").?);
        try std.testing.expectEqualStrings("<h1>hi</h1>", r_html.body);

        var r_bytes = try client.get("/bytes");
        defer r_bytes.deinit();
        try std.testing.expectEqualStrings("application/x-custom", r_bytes.header("content-type").?);
        try std.testing.expectEqualStrings("raw-bytes", r_bytes.body);

        var r_redir = try client.get("/redirect");
        defer r_redir.deinit();
        try std.testing.expectEqual(wing.http.Status.moved_permanently, r_redir.status);
        try std.testing.expectEqualStrings("/target", r_redir.header("location").?);

        var r_hdrs = try client.request(.GET, "/headers", .{
            .headers = &.{.{ .name = "X-Client-Ver", .value = "42" }},
        });
        defer r_hdrs.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_hdrs.status);
        try std.testing.expectEqualStrings("v42:def", r_hdrs.body);

        var r_nested = try client.get("/nested/info");
        defer r_nested.deinit();
        try std.testing.expectEqualStrings("nested-ok", r_nested.body);

        var r_merged = try client.get("/merged");
        defer r_merged.deinit();
        try std.testing.expectEqualStrings("merged-pong", r_merged.body);

        // extract.JsonWith(ignore_unknown_fields) + TestClient.postJson + respond.Json(emit_null_optional_fields = false)
        var r_lenient = try client.postJson("/api/lenient-json", .{
            .name = "linus",
            .ignored_extra = @as(u32, 999),
        });
        defer r_lenient.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_lenient.status);
        try std.testing.expectEqualStrings("{\"name\":\"linus\"}", r_lenient.body);

        var r_sent = try client.get("/sentinel");
        defer r_sent.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_sent.status);
        try std.testing.expectEqualStrings("sentinel-ok", r_sent.body);
    }
    {
        // Multi-header Cookie extraction + Set-Cookie output.
        var r = try client.request(.GET, "/cookies", .{
            .headers = &.{
                .{ .name = "Cookie", .value = "a=hello" },
                .{ .name = "Cookie", .value = "b=42" },
            },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("hello:42", r.body);
        try std.testing.expect(std.mem.find(u8, r.header("set-cookie").?, "seen=yes") != null);
    }
    {
        var r = try client.post("/form", "user=ada+lovelace&age=36", "application/x-www-form-urlencoded");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("ada lovelace=36", r.body);
    }
    {
        const mp_body = "--B\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n" ++
            "--B\r\nContent-Disposition: form-data; name=\"doc\"; filename=\"a.txt\"\r\n\r\nbody\r\n--B--\r\n";
        var r = try client.post("/multipart", mp_body, "multipart/form-data; boundary=B");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("a.txt:body:hi", r.body);
    }

    // ── Dirty header wipe + outer header replay in recover ──
    {
        var r = try client.request(.GET, "/dirty-conflict", .{
            .headers = &.{
                .{ .name = "Origin", .value = "https://app.example.com" },
                .{ .name = "X-Request-Id", .value = "err-req-1" },
            },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.conflict, r.status);
        try std.testing.expectEqualStrings("err-req-1", r.header("x-request-id").?);
        try std.testing.expectEqualStrings("https://app.example.com", r.header("access-control-allow-origin").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("set-cookie"));
        try std.testing.expect(std.mem.startsWith(u8, r.header("content-type").?, "text/plain"));
    }

    // ── Early 413 before 100 Continue, slow-body 408, malformed chunk 400 penetrate recover ──
    {
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll(
            "POST /api/login HTTP/1.1\r\nHost: localhost\r\nExpect: 100-continue\r\nContent-Length: 4096\r\n\r\n",
            .fromSeconds(2),
        );
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "100 Continue") == null);
        try std.testing.expect(std.mem.find(u8, buf[0..n], "413 Payload Too Large") != null);
        try std.testing.expect(std.mem.find(u8, buf[0..n], "Connection: close") != null);
    }
    {
        const before_400 = client.server().metricsSnapshot().bad_request_400;
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll(
            "POST /api/login HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\nZZZ\r\n",
            .fromSeconds(2),
        );
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "400 Bad Request") != null);
        try std.testing.expect(client.server().metricsSnapshot().bad_request_400 > before_400);
    }
    {
        const before_408 = client.server().metricsSnapshot().body_slow_408;
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll(
            "POST /api/login HTTP/1.1\r\nHost: localhost\r\nContent-Length: 32\r\n\r\na",
            .fromSeconds(2),
        );
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "408 Request Timeout") != null);
        try std.testing.expect(client.server().metricsSnapshot().body_slow_408 > before_408);
    }

    // ── CORS preflight guard, disallowed preflight, non-CORS OPTIONS, explicit OPTIONS, groups, HEAD, 405 ──
    {
        const hits_before = state.db.post_hits.load(.monotonic);
        var r = try client.options("/api/users", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.no_content, r.status);
        try std.testing.expectEqualStrings("https://app.example.com", r.header("access-control-allow-origin").?);
        try std.testing.expect(wing.http.headersContainToken(r.headers, "vary", "Origin"));
        try std.testing.expect(wing.http.headersContainToken(r.headers, "vary", "Access-Control-Request-Method"));
        try std.testing.expect(wing.http.headersContainToken(r.headers, "vary", "Access-Control-Request-Headers"));
        try std.testing.expectEqual(hits_before, state.db.post_hits.load(.monotonic));

        // Disallowed origin preflight -> 403.
        var r_bad_orig = try client.options("/api/users", &.{
            .{ .name = "Origin", .value = "https://evil.example" },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r_bad_orig.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r_bad_orig.status);

        // OPTIONS without Origin is NOT a CORS preflight (Fetch §4.9) -> falls through to 405.
        var r_no_orig = try client.options("/api/users", &.{
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r_no_orig.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r_no_orig.status);

        // Preflight is answered directly from Cors.Config (decoupled from RouteTable).
        var r_unmatched_pre = try client.options("/does-not-exist", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r_unmatched_pre.deinit();
        try std.testing.expectEqual(wing.http.Status.no_content, r_unmatched_pre.status);
        try std.testing.expectEqualStrings("https://app.example.com", r_unmatched_pre.header("access-control-allow-origin").?);
        try std.testing.expect(wing.http.headersContainToken(r_unmatched_pre.headers, "vary", "Origin"));

        // Preflight requesting a method disallowed by Cors.Config -> 403.
        var r_bad_method = try client.options("/api/users", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
            .{ .name = "Access-Control-Request-Method", .value = "DELETE" },
        });
        defer r_bad_method.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r_bad_method.status);
    }
    {
        // Non-preflight OPTIONS (no Access-Control-Request-Method) reaches explicit OPTIONS route.
        var r = try client.options("/custom-opt", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("explicit-options", r.body);
        try std.testing.expectEqual(@as(u32, 1), state.db.explicit_options_hits.load(.monotonic));
    }
    {
        // Stateless group + nested sub-group auth middleware
        var r401 = try client.get("/admin/audit");
        defer r401.deinit();
        try std.testing.expectEqual(wing.http.Status.unauthorized, r401.status);
        try std.testing.expectEqual(@as(u32, 0), state.db.admin_hits.load(.monotonic));

        var r200 = try client.request(.GET, "/admin/audit", .{
            .headers = &.{.{ .name = "Authorization", .value = "Bearer secret-token" }},
        });
        defer r200.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r200.status);
        try std.testing.expect(std.mem.startsWith(u8, r200.body, "audit:"));
        try std.testing.expectEqual(@as(u32, 1), state.db.admin_hits.load(.monotonic));

        var r_sub = try client.request(.GET, "/admin/sub/ping", .{
            .headers = &.{.{ .name = "Authorization", .value = "Bearer secret-token" }},
        });
        defer r_sub.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_sub.status);
        try std.testing.expectEqualStrings("yes", r_sub.header("x-sub-group").?);
    }
    {
        // Explicit HEAD must match once (params.len == 1, no duplicate append).
        var r = try client.head("/items/99");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("99:1", r.header("x-head-count").?);

        // 405 + Allow includes HEAD when GET exists.
        var r405 = try client.delete("/users/ada");
        defer r405.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r405.status);
        try std.testing.expect(std.mem.find(u8, r405.header("allow").?, "GET") != null);
        try std.testing.expect(std.mem.find(u8, r405.header("allow").?, "HEAD") != null);
    }

    // ── Static files via sendFile + traversal/dotfile/directory rejection ──
    {
        var r = try client.get("/assets/guide.md");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("text/markdown; charset=utf-8", r.header("content-type").?);
        try std.testing.expect(r.body.len > 0);

        var r_head = try client.head("/assets/guide.md");
        defer r_head.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_head.status);
        try std.testing.expectEqual(@as(usize, 0), r_head.body.len);

        for ([_][]const u8{
            "/assets/..%2Fbuild.zig",
            "/assets/..\\build.zig",
            "/src-static/extract",
            "/assets/.env",
            "/assets/a%00b.txt",
        }) |bad_path| {
            var r_bad = try client.get(bad_path);
            defer r_bad.deinit();
            try std.testing.expectEqual(wing.http.Status.not_found, r_bad.status);
        }
    }

    // ── Chunked streaming, SSE (HEAD 405 with accurate Allow: GET, POST), WS ──
    {
        var r = try client.get("/stream");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("part1-part2", r.body);
    }
    {
        var r_head = try client.head("/sse");
        defer r_head.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r_head.status);
        try std.testing.expectEqualStrings("GET, POST", r_head.header("allow").?);

        var r_post = try client.post("/sse", "", null);
        defer r_post.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_post.status);
        try std.testing.expect(std.mem.find(u8, r_post.body, "data: hello-sse\n\n") != null);
        try std.testing.expect(r_post.header("x-request-id") != null);
    }
    {
        var r403 = try client.request(.GET, "/ws", .{
            .headers = &.{.{ .name = "Origin", .value = "https://evil.example" }},
        });
        defer r403.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r403.status);

        var r426 = try client.request(.GET, "/ws", .{
            .headers = &.{.{ .name = "Origin", .value = "https://app.example.com" }},
        });
        defer r426.deinit();
        try std.testing.expectEqual(wing.http.Status.upgrade_required, r426.status);
        try std.testing.expectEqualStrings("websocket", r426.header("upgrade").?);
        try std.testing.expect(falcon.http.csvContainsToken(r426.header("connection").?, "Upgrade"));

        const before_500 = client.server().metricsSnapshot().handler_error_500;
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll(
            "GET /ws HTTP/1.1\r\nHost: localhost\r\nOrigin: https://app.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .fromSeconds(2),
        );
        var buf: [512]u8 = undefined;
        var total: usize = 0;
        while (total < buf.len) {
            const n = raw.read(buf[total..], .fromSeconds(2)) catch break;
            if (n == 0) break;
            total += n;
        }
        try std.testing.expect(std.mem.find(u8, buf[0..total], "101 Switching Protocols") != null);
        try std.testing.expect(std.mem.find(u8, buf[0..total], "X-Request-Id:") != null);
        try std.testing.expectEqual(before_500, client.server().metricsSnapshot().handler_error_500);
    }

    // ── Per-route timeout (bodyless 504, unread-body POST 504, body-read 504, committed abort) ──
    {
        var r = try client.request(.GET, "/slow-get", .{
            .headers = &.{.{ .name = "X-Request-Id", .value = "t-get" }},
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.gateway_timeout, r.status);
        try std.testing.expectEqualStrings("t-get", r.header("x-request-id").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("set-cookie"));
    }
    {
        var raw = try client.openRawStream();
        defer raw.close();
        var chunk: [2048]u8 = @splat('X');
        try raw.writeAll("POST /slow-post-unread HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4096\r\n\r\n", .fromSeconds(2));
        // Ignore expected peer write reset if server already closed after 504.
        raw.writeAll(&chunk, .fromSeconds(2)) catch {};
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "504 Gateway Timeout") != null);
    }
    {
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll("POST /slow-body HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nhi", .fromSeconds(2));
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "504 Gateway Timeout") != null);
    }
    {
        const before_500 = client.server().metricsSnapshot().handler_error_500;
        const before_cancel = client.server().metricsSnapshot().shutdown_force_cancel;
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll("GET /slow-stream HTTP/1.1\r\nHost: localhost\r\n\r\n", .fromSeconds(2));
        var buf: [512]u8 = undefined;
        var got_head = false;
        while (true) {
            const n = raw.read(&buf, .fromSeconds(2)) catch break;
            if (n == 0) break;
            if (std.mem.find(u8, buf[0..n], "stream-head") != null) got_head = true;
        }
        try std.testing.expect(got_head);
        try zio.sleep(.fromMilliseconds(30));
        try std.testing.expectEqual(before_500, client.server().metricsSnapshot().handler_error_500);
        try std.testing.expectEqual(before_cancel, client.server().metricsSnapshot().shutdown_force_cancel);
    }
    {
        // Regression: handler catches timeout `error.Canceled` and returns a non-cancel error.
        // AutoCancel state must be drained and keep-alive disabled so `recover` writes 409
        // cleanly with `Connection: close`, zero `debug_cancel` warning, and subsequent requests succeed.
        var r409 = try client.get("/timeout-translated");
        defer r409.deinit();
        try std.testing.expectEqual(wing.http.Status.conflict, r409.status);
        try std.testing.expectEqualStrings("close", r409.header("connection").?);

        var r_after = try client.get("/merged");
        defer r_after.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_after.status);
        try std.testing.expectEqualStrings("merged-pong", r_after.body);
    }

    // ── Two-stage beginDrain() -> /readyz 503 + shutdown cancel priority ──
    {
        var r_ready = try client.get("/readyz");
        defer r_ready.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_ready.status);

        client.server().beginDrain();
        var r_drain = try client.get("/readyz");
        defer r_drain.deinit();
        try std.testing.expectEqual(wing.http.Status.service_unavailable, r_drain.status);
        try std.testing.expectEqualStrings("close", r_drain.header("connection").?);

        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll("GET /shutdown-race HTTP/1.1\r\nHost: localhost\r\n\r\n", .fromSeconds(2));
        try zio.withTimeout(.{ .duration = .fromSeconds(2) }, zio.Event.wait, .{&state.entered_shutdown_timeout});
        client.closeConn();
        client.server().shutdown(.fromMilliseconds(20));
        try std.testing.expect(state.saw_external_cancel.load(.acquire));
    }
}

test "State == void app, void fallback 404 default, and recover JSON envelope" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const Handlers = struct {
        fn ping() []const u8 {
            return "pong";
        }
        fn boom() ![]const u8 {
            return error.NotFound;
        }
        fn voidFallback(ctx: *wing.Context(void)) !void {
            // Sets a header without committing: must default to 404 Not Found, never 200 OK.
            try ctx.res.setHeader("X-Fallback", "1");
        }
        fn jsonErrorWriter(ctx: *wing.Context(void), err: anyerror) anyerror!void {
            const status = wing.defaultErrorStatus(err);
            try ctx.res.json(status, .{
                .@"error" = @errorName(err),
                .request_id = ctx.request_id,
            });
        }
    };

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    try router.get("/ping", Handlers.ping);
    try router.get("/boom", Handlers.boom);
    router.fallback(Handlers.voidFallback);

    var app = try wing.initApp(&router, {}, .{
        wing.middleware.request_id,
        wing.middleware.logger,
        wing.middleware.recover(Handlers.jsonErrorWriter),
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    var r = try client.get("/ping");
    defer r.deinit();
    try std.testing.expectEqual(wing.http.Status.ok, r.status);
    try std.testing.expectEqualStrings("pong", r.body);
    try std.testing.expect(r.header("x-request-id") != null);

    var r_fb = try client.get("/does-not-exist");
    defer r_fb.deinit();
    try std.testing.expectEqual(wing.http.Status.not_found, r_fb.status);
    try std.testing.expectEqualStrings("1", r_fb.header("x-fallback").?);

    var r_err = try client.get("/boom");
    defer r_err.deinit();
    try std.testing.expectEqual(wing.http.Status.not_found, r_err.status);
    try std.testing.expectEqualStrings("application/json", r_err.header("content-type").?);
    try std.testing.expect(std.mem.find(u8, r_err.body, "\"error\":\"NotFound\"") != null);
}

test "Wildcard Cors emits Access-Control-Allow-Origin: * unconditionally without Vary: Origin" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const H = struct {
        fn hello() []const u8 {
            return "hi";
        }
    };

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    try router.get("/hello", H.hello);

    var app = try wing.initApp(&router, {}, .{
        try wing.middleware.Cors.init(.{ .allow_origins = &.{"*"} }),
        wing.middleware.recover_default,
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // Request WITHOUT Origin header must still emit `ACAO: *` (prevents CDN cache poisoning).
    var r = try client.get("/hello");
    defer r.deinit();
    try std.testing.expectEqual(wing.http.Status.ok, r.status);
    try std.testing.expectEqualStrings("*", r.header("access-control-allow-origin").?);
    try std.testing.expectEqual(@as(?[]const u8, null), r.header("vary"));

    // Default Cors.allow_methods permits HEAD preflight.
    var r_head_pre = try client.options("/hello", &.{
        .{ .name = "Origin", .value = "https://web.example" },
        .{ .name = "Access-Control-Request-Method", .value = "HEAD" },
    });
    defer r_head_pre.deinit();
    try std.testing.expectEqual(wing.http.Status.no_content, r_head_pre.status);
    try std.testing.expectEqualStrings("*", r_head_pre.header("access-control-allow-origin").?);

    // Wildcard 404 still emits `ACAO: *` (even without Origin header).
    var r_miss = try client.get("/missing");
    defer r_miss.deinit();
    try std.testing.expectEqual(wing.http.Status.not_found, r_miss.status);
    try std.testing.expectEqualStrings("*", r_miss.header("access-control-allow-origin").?);
}

test "Unified recover renders JSON 404/405/504, requestJson sends headers, and App.init rejects bad Path params" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const H = struct {
        const EchoReq = struct { msg: []const u8 };
        fn echo(
            hdrs: wing.extract.Headers(struct { x_token: []const u8 }),
            body: wing.extract.Json(EchoReq),
        ) wing.respond.Json(struct { token: []const u8, msg: []const u8 }) {
            return .{ .value = .{ .token = hdrs.value.x_token, .msg = body.value.msg } };
        }
        fn slow(ctx: *wing.Context(void)) !void {
            try ctx.res.setHeader("Set-Cookie", "dirty=1");
            try zio.sleep(.fromSeconds(5));
        }
        fn mismatched(_: wing.extract.Path(struct { id: u64 })) void {}
        fn jsonError(ctx: *wing.Context(void), err: anyerror) anyerror!void {
            const status = wing.defaultErrorStatus(err);
            const detail_field = if (ctx.extractDetail()) |d| d.field else "";
            const detail_src = if (ctx.extractDetail()) |d| @tagName(d.source) else "";
            try ctx.res.json(status, .{
                .@"error" = @errorName(err),
                .source = detail_src,
                .field = detail_field,
                .request_id = ctx.request_id,
            });
        }
    };

    // Startup validation: mismatched required Path param rejected in initApp.
    {
        var bad_router = wing.Router(void).init(gpa);
        defer bad_router.deinit();
        try bad_router.get("/items/:item_id", H.mismatched);
        try std.testing.expectError(error.UnmatchedPathParam, wing.initApp(&bad_router, {}, .{}));
    }

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    try router.post("/echo", H.echo);
    try router.add(.get, "/slow", H.slow, .{ .timeout = .{ .value = .fromMilliseconds(30) } });

    var app = try wing.initApp(&router, {}, .{
        wing.middleware.request_id,
        wing.middleware.recover(H.jsonError),
    });
    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // TestClient.requestJson carries custom headers + JSON body seamlessly.
    {
        var r = try client.requestJson(.POST, "/echo", .{ .msg = "hi" }, .{
            .headers = &.{.{ .name = "X-Token", .value = "sec42" }},
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("{\"token\":\"sec42\",\"msg\":\"hi\"}", r.body);
    }

    // Missing required header populates zero-alloc `ctx.extractDetail()` (source + header name).
    {
        var r = try client.postJson("/echo", .{ .msg = "hi" });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.bad_request, r.status);
        try std.testing.expect(std.mem.find(u8, r.body, "\"source\":\"header\"") != null);
        try std.testing.expect(std.mem.find(u8, r.body, "\"field\":\"x-token\"") != null);
    }

    // Unmatched 404 (no fallback) flows through recover -> JSON envelope.
    {
        var r = try client.get("/nope");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r.status);
        try std.testing.expectEqualStrings("application/json", r.header("content-type").?);
        try std.testing.expect(std.mem.find(u8, r.body, "\"error\":\"NotFound\"") != null);
    }

    // 405 flows through recover -> JSON envelope + accurate Allow header.
    {
        var r = try client.delete("/echo");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r.status);
        try std.testing.expectEqualStrings("POST", r.header("allow").?);
        try std.testing.expectEqualStrings("application/json", r.header("content-type").?);
        try std.testing.expect(std.mem.find(u8, r.body, "\"error\":\"MethodNotAllowed\"") != null);
    }

    // Uncommitted route timeout 504 flows through recover -> JSON envelope + clean headers.
    {
        var r = try client.request(.GET, "/slow", .{
            .headers = &.{.{ .name = "X-Request-Id", .value = "json-504" }},
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.gateway_timeout, r.status);
        try std.testing.expectEqualStrings("json-504", r.header("x-request-id").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("set-cookie"));
        try std.testing.expectEqualStrings("close", r.header("connection").?);
        try std.testing.expectEqualStrings("application/json", r.header("content-type").?);
        try std.testing.expect(std.mem.find(u8, r.body, "\"error\":\"RequestTimeout\"") != null);
    }
}

test "App with recover_default serves 404, 405 (+Allow), and shielded 504 timeout" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const H = struct {
        fn ok() []const u8 {
            return "ok";
        }
        fn slow(ctx: *wing.Context(void)) !void {
            try ctx.res.setHeader("Set-Cookie", "dirty=1");
            try zio.sleep(.fromSeconds(5));
        }
    };

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    try router.get("/ok", H.ok);
    try router.add(.get, "/slow", H.slow, .{ .timeout = .{ .value = .fromMilliseconds(30) } });

    var app = try wing.initApp(&router, {}, .{
        wing.middleware.request_id,
        wing.middleware.recover_default,
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    var r404 = try client.get("/missing");
    defer r404.deinit();
    try std.testing.expectEqual(wing.http.Status.not_found, r404.status);

    var r405 = try client.post("/ok", "", null);
    defer r405.deinit();
    try std.testing.expectEqual(wing.http.Status.method_not_allowed, r405.status);
    try std.testing.expectEqualStrings("GET, HEAD", r405.header("allow").?);

    var r504 = try client.request(.GET, "/slow", .{
        .headers = &.{.{ .name = "X-Request-Id", .value = "bare-504" }},
    });
    defer r504.deinit();
    try std.testing.expectEqual(wing.http.Status.gateway_timeout, r504.status);
    try std.testing.expectEqualStrings("bare-504", r504.header("x-request-id").?);
    try std.testing.expectEqual(@as(?[]const u8, null), r504.header("set-cookie"));
    try std.testing.expectEqualStrings("close", r504.header("connection").?);
}

test "Router.scope nested middlewares, coalesced CORS Vary, and chunked default-cap 413 rejection" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const OuterTag = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            try ctx.res.setHeader("X-Outer", "1");
            return next.call(ctx);
        }
    };
    const InnerTag = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            try ctx.res.setHeader("X-Inner", "2");
            return next.call(ctx);
        }
    };
    const H = struct {
        fn scopedOk(path: wing.extract.Path(struct { id: u32 })) wing.respond.Json(struct { id: u32 }) {
            return .{ .value = .{ .id = path.value.id } };
        }
        fn jsonEcho(body: wing.extract.Json(struct { name: []const u8 })) wing.respond.Json(struct { name: []const u8 }) {
            return .{ .value = .{ .name = body.value.name } };
        }
    };

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    var api = try router.scope("/api", .{OuterTag{}});
    var v2 = try api.scope("/v2", .{InnerTag{}});
    try v2.get("/items/:id", H.scopedOk);
    try v2.post("/items", H.jsonEcho);

    var app = try wing.initApp(&router, {}, .{
        wing.middleware.request_id,
        try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://app.example.com"} }),
        wing.middleware.recover_default,
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // 1. Nested scope executes both outer & inner stateless middlewares and delegates JSON to falcon.Response.jsonWith.
    {
        var r = try client.get("/api/v2/items/77");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("1", r.header("x-outer").?);
        try std.testing.expectEqualStrings("2", r.header("x-inner").?);
        try std.testing.expectEqualStrings("application/json", r.header("content-type").?);
        try std.testing.expectEqualStrings("{\"id\":77}", r.body);
    }

    // 2. CORS preflight coalesces Vary tokens into a single header line.
    {
        var r = try client.options("/api/v2/items", &.{
            .{ .name = "Origin", .value = "https://app.example.com" },
            .{ .name = "Access-Control-Request-Method", .value = "POST" },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.no_content, r.status);
        var vary_it = r.headerValues("vary");
        const first_vary = vary_it.next().?;
        try std.testing.expectEqualStrings("Origin, Access-Control-Request-Method, Access-Control-Request-Headers", first_vary);
        try std.testing.expectEqual(@as(?[]const u8, null), vary_it.next());
    }

    // 3. Chunked request declaring a 2 MiB chunk (> extract.Json's 1 MiB default cap) on a route
    // without RouteOptions.max_body_bytes is rejected at the chunk-size header with 413 without
    // sending or buffering any payload bytes.
    {
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll(
            "POST /api/v2/items HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n200000\r\n",
            .fromSeconds(2),
        );
        var buf: [512]u8 = undefined;
        const n = try raw.read(&buf, .fromSeconds(2));
        const resp = buf[0..n];
        try std.testing.expect(std.mem.find(u8, resp, "413 ") != null);
        try std.testing.expect(std.mem.find(u8, resp, "Connection: close") != null);
    }
}

test "loggerWith custom sink, static.serveFromOpenDir, and scopeWith RouteOptions inheritance" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(1)));
    defer runtime.deinit();

    const OpenDirState = struct {
        docs_dir: std.Io.Dir,
    };
    const Sink = struct {
        var hits: std.atomic.Value(u32) = .init(0);
        var last_status: std.atomic.Value(u16) = .init(0);
        fn record(rec: wing.middleware.AccessLog) void {
            last_status.store(rec.status, .monotonic);
            _ = hits.fetchAdd(1, .release);
        }
        fn waitForHits(expected: u32) !void {
            for (0..200) |_| {
                if (hits.load(.acquire) >= expected) return;
                try zio.sleep(.fromMilliseconds(1));
            }
            return error.TestTimedOut;
        }
    };
    Sink.hits.store(0, .release);
    Sink.last_status.store(0, .release);

    const H = struct {
        fn serveDoc(ctx: *wing.Context(OpenDirState)) !void {
            const rel = ctx.params.get("path") orelse return error.NotFound;
            return wing.static.serveFromOpenDir(ctx, ctx.state.docs_dir, rel);
        }
        fn echoBody(body: wing.extract.Bytes) []const u8 {
            return body.value;
        }
        fn slowOp() !void {
            try zio.sleep(.fromSeconds(5));
        }
    };

    var docs_dir = try std.Io.Dir.cwd().openDir(runtime.io(), "docs", .{});
    defer docs_dir.close(runtime.io());
    var state: OpenDirState = .{ .docs_dir = docs_dir };

    var router = wing.Router(OpenDirState).init(gpa);
    defer router.deinit();
    try router.get("/open-docs/*path", H.serveDoc);

    // scopeWith propagates default `max_body_bytes` and `timeout` to all routes inside the scope.
    var guarded = try router.scopeWith("/guarded", .{}, .{
        .max_body_bytes = .{ .value = 16 },
        .timeout = .{ .value = .fromMilliseconds(30) },
    });
    try guarded.post("/echo", H.echoBody);
    try guarded.get("/slow", H.slowOp);

    var app = try wing.initApp(&router, &state, .{
        wing.middleware.request_id,
        wing.middleware.loggerWith(Sink.record),
        wing.middleware.recover_default,
    });
    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // 1. Persistent open std.Io.Dir serves files safely without per-request openDir(cwd, root).
    {
        var r = try client.get("/open-docs/guide.md");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("text/markdown; charset=utf-8", r.header("content-type").?);
        try std.testing.expect(r.body.len > 0);
        try Sink.waitForHits(1);
        try std.testing.expectEqual(@as(u16, 200), Sink.last_status.load(.acquire));

        var r_bad = try client.get("/open-docs/..%2Fbuild.zig");
        defer r_bad.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r_bad.status);
        try Sink.waitForHits(2);
    }

    // 2. scopeWith inherited max_body_bytes (16 B) rejects 32-byte payload with 413 natively.
    {
        var r413 = try client.post("/guarded/echo", "0123456789abcdef0123456789abcdef", "text/plain");
        defer r413.deinit();
        try std.testing.expectEqual(wing.http.Status.payload_too_large, r413.status);
        try Sink.waitForHits(3);
        try std.testing.expectEqual(@as(u16, 413), Sink.last_status.load(.acquire));
    }

    // 3. scopeWith inherited timeout (30 ms) returns 504 natively with zero middleware boilerplate.
    {
        var r504 = try client.get("/guarded/slow");
        defer r504.deinit();
        try std.testing.expectEqual(wing.http.Status.gateway_timeout, r504.status);
        try Sink.waitForHits(4);
        try std.testing.expectEqual(@as(u16, 504), Sink.last_status.load(.acquire));
    }

    try std.testing.expectEqual(@as(u32, 4), Sink.hits.load(.acquire));
}

test "unified single-chain recover, stateful error formatter, per-scope HTML recover, State.Locals, and Group.nest/merge" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(2)));
    defer runtime.deinit();

    const GuardState = struct {
        pub const Locals = struct {
            user_id: ?u64 = null,
            tenant: []const u8 = "",
            retry_after: ?[]const u8 = null,
            trace_len: usize = 0,
            trace_buf: [16]u8 = undefined,

            fn push(self: *@This(), c: u8) void {
                self.trace_buf[self.trace_len] = c;
                self.trace_len += 1;
            }
            fn trace(self: *const @This()) []const u8 {
                return self.trace_buf[0..self.trace_len];
            }
        };

        admin_secret: []const u8 = "top-secret",
    };
    const GuardCtx = wing.Context(GuardState);

    // Stateful audit sink (explicit pointer, no globals) reading `ctx.locals` after `next`.
    const AuditSink = struct {
        hits: std.atomic.Value(u32) = .init(0),
        last_status: std.atomic.Value(u16) = .init(0),
        last_user_id: std.atomic.Value(u64) = .init(0),
        last_tenant_len: std.atomic.Value(usize) = .init(0),
        last_was_503_err: std.atomic.Value(bool) = .init(false),

        pub fn log(self: *@This(), rec: wing.middleware.AccessLog, ctx: *const GuardCtx) void {
            self.last_status.store(rec.status, .monotonic);
            self.last_user_id.store(ctx.locals.user_id orelse 0, .monotonic);
            self.last_tenant_len.store(ctx.locals.tenant.len, .monotonic);
            self.last_was_503_err.store(rec.err == @as(?anyerror, error.ServiceUnavailable), .monotonic);
            _ = self.hits.fetchAdd(1, .release);
        }

        fn waitForHits(self: *const @This(), expected: u32) !void {
            for (0..200) |_| {
                if (self.hits.load(.acquire) >= expected) return;
                try zio.sleep(.fromMilliseconds(1));
            }
            return error.TestTimedOut;
        }
    };
    var audit: AuditSink = .{};

    // Stateful JSON error formatter passed to `wing.middleware.recover(...)`.
    const JsonErrorFormatter = struct {
        service_name: []const u8,

        pub fn handle(self: *const @This(), ctx: *GuardCtx, err: anyerror) !void {
            const status = wing.defaultErrorStatus(err);
            if (ctx.locals.retry_after) |ra| {
                try ctx.res.setHeader("Retry-After", ra);
            }
            try ctx.res.json(status, .{
                .service = self.service_name,
                .@"error" = @errorName(err),
                .tenant = ctx.locals.tenant,
                .request_id = ctx.request_id,
            });
        }
    };

    // Middlewares placed AFTER `recover(...)` in the single chain: their errors are formatted by `recover`.
    const RateLimitMw = struct {
        retry_seconds: []const u8,

        pub fn run(self: *const @This(), ctx: anytype, next: anytype) anyerror!void {
            ctx.locals.push('R');
            if (ctx.req.header("x-force-limit") != null) {
                try ctx.res.setHeader("X-Guard-Dirty", "must-be-rolled-back");
                ctx.locals.retry_after = self.retry_seconds;
                return error.TooManyRequests;
            }
            return next.call(ctx);
        }
    };
    const TenantMw = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            ctx.locals.push('T');
            if (ctx.req.header("x-tenant")) |t| {
                ctx.locals.tenant = t;
            }
            if (ctx.req.header("x-maintenance") != null) {
                return error.ServiceUnavailable;
            }
            return next.call(ctx);
        }
    };

    // Scoped middlewares: stateless value + comptime stateful value + per-scope HTML error recovery.
    const ScopedAdminAuth = struct {
        pub fn run(ctx: anytype, next: anytype) anyerror!void {
            ctx.locals.push('A');
            const tok = ctx.req.header("x-admin-token") orelse return error.Unauthorized;
            if (!std.mem.eql(u8, tok, ctx.state.admin_secret)) return error.Forbidden;
            ctx.locals.user_id = 42;
            return next.call(ctx);
        }
    };
    const TagMw = struct {
        tag: u8,
        pub fn run(self: *const @This(), ctx: anytype, next: anytype) anyerror!void {
            ctx.locals.push(self.tag);
            try next.call(ctx);
        }
    };

    const H = struct {
        fn getUser(ctx: *GuardCtx, path: wing.extract.Path(struct { id: u64 })) !wing.respond.Json(struct {
            id: u64,
            user_id: u64,
            tenant: []const u8,
            trace: []const u8,
        }) {
            ctx.locals.push('H');
            return .{ .value = .{
                .id = path.value.id,
                .user_id = ctx.locals.user_id orelse 0,
                .tenant = ctx.locals.tenant,
                .trace = ctx.locals.trace(),
            } };
        }
        fn echoLimited(body: wing.extract.Bytes) []const u8 {
            return body.value;
        }
        fn adminPing(ctx: *GuardCtx) ![]const u8 {
            return ctx.arena.print("pong:{d}:{s}", .{ ctx.locals.user_id orelse 0, ctx.locals.tenant });
        }
        fn webDenied() ![]const u8 {
            return error.Forbidden;
        }
        fn htmlError(ctx: *GuardCtx, err: anyerror) !void {
            const status = wing.defaultErrorStatus(err);
            const body = try ctx.arena.print("<h1>{s}</h1>", .{@errorName(err)});
            try ctx.res.send(status, "text/html; charset=utf-8", body);
        }
    };

    // Modular users sub-router with a comptime stateful middleware value + explicit max_body_bytes override.
    var users_router = wing.Router(GuardState).init(gpa);
    defer users_router.deinit();
    var users_inner = try users_router.scope("/", .{TagMw{ .tag = 'S' }});
    try users_inner.get("/:id", H.getUser);
    try users_inner.post("/small", H.echoLimited);
    try users_inner.add(.post, "/larger", H.echoLimited, .{ .max_body_bytes = .{ .value = 64 } });

    // Modular ops sub-router mounted via `Group.merge`.
    var ops_router = wing.Router(GuardState).init(gpa);
    defer ops_router.deinit();
    try ops_router.get("/ping", H.adminPing);

    var root = wing.Router(GuardState).init(gpa);
    defer root.deinit();
    var admin = try root.scopeWith("/admin", .{ScopedAdminAuth{}}, .{ .max_body_bytes = .{ .value = 16 } });
    try admin.nest("/users", &users_router);
    try admin.merge(&ops_router);

    // Per-scope error boundary override: `/web/*` renders HTML error pages instead of global JSON.
    var web = try root.scope("/web", .{wing.middleware.recover(H.htmlError)});
    try web.get("/secret", H.webDenied);

    var state: GuardState = .{};
    var app = try wing.initApp(&root, &state, .{
        wing.middleware.request_id,
        wing.middleware.loggerWith(&audit),
        try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://console.example.com"} }),
        wing.middleware.recover(JsonErrorFormatter{ .service_name = "wing-api" }),
        RateLimitMw{ .retry_seconds = "60" },
        TenantMw{},
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // 1. Happy path through single chain -> Group.nest -> comptime stateful TagMw -> handler.
    {
        var r = try client.request(.GET, "/admin/users/7", .{
            .headers = &.{
                .{ .name = "Origin", .value = "https://console.example.com" },
                .{ .name = "X-Tenant", .value = "acme" },
                .{ .name = "X-Admin-Token", .value = "top-secret" },
            },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("https://console.example.com", r.header("access-control-allow-origin").?);
        try std.testing.expect(std.mem.find(u8, r.body, "\"id\":7") != null);
        try std.testing.expect(std.mem.find(u8, r.body, "\"user_id\":42") != null);
        try std.testing.expect(std.mem.find(u8, r.body, "\"tenant\":\"acme\"") != null);
        try std.testing.expect(std.mem.find(u8, r.body, "\"trace\":\"RTASH\"") != null);
        try audit.waitForHits(1);
        try std.testing.expectEqual(@as(u16, 200), audit.last_status.load(.acquire));
        try std.testing.expectEqual(@as(u64, 42), audit.last_user_id.load(.acquire));
        try std.testing.expectEqual(@as(usize, 4), audit.last_tenant_len.load(.acquire));
    }

    // 2. Group.merge mounts `/ping` under `/admin/ping` protected by ScopedAdminAuth.
    {
        var r_unauth = try client.get("/admin/ping");
        defer r_unauth.deinit();
        try std.testing.expectEqual(wing.http.Status.unauthorized, r_unauth.status);
        try std.testing.expect(std.mem.find(u8, r_unauth.body, "\"service\":\"wing-api\"") != null);
        try audit.waitForHits(2);

        var r_ok = try client.request(.GET, "/admin/ping", .{
            .headers = &.{
                .{ .name = "X-Tenant", .value = "globex" },
                .{ .name = "X-Admin-Token", .value = "top-secret" },
            },
        });
        defer r_ok.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_ok.status);
        try std.testing.expectEqualStrings("pong:42:globex", r_ok.body);
        try audit.waitForHits(3);
    }

    // 3. Stateful middleware after `recover`: 429 JSON + Retry-After + outer CORS & X-Request-Id preserved,
    //    dirty inner header rolled back, 0 handler_error_500.
    {
        var r429 = try client.request(.GET, "/admin/users/7", .{
            .headers = &.{
                .{ .name = "Origin", .value = "https://console.example.com" },
                .{ .name = "X-Request-Id", .value = "rl-req-1" },
                .{ .name = "X-Force-Limit", .value = "1" },
            },
        });
        defer r429.deinit();
        try std.testing.expectEqual(wing.http.Status.too_many_requests, r429.status);
        try std.testing.expectEqualStrings("60", r429.header("retry-after").?);
        try std.testing.expectEqualStrings("rl-req-1", r429.header("x-request-id").?);
        try std.testing.expectEqualStrings("https://console.example.com", r429.header("access-control-allow-origin").?);
        try std.testing.expectEqual(@as(?[]const u8, null), r429.header("x-guard-dirty"));
        try std.testing.expect(std.mem.find(u8, r429.body, "\"TooManyRequests\"") != null);
        try audit.waitForHits(4);
        try std.testing.expectEqual(@as(u16, 429), audit.last_status.load(.acquire));
    }

    // 4. Stateless middleware after `recover`: 503 JSON + outer audit logger observes error.ServiceUnavailable.
    {
        var r503 = try client.request(.GET, "/admin/ping", .{
            .headers = &.{
                .{ .name = "X-Tenant", .value = "acme" },
                .{ .name = "X-Maintenance", .value = "1" },
            },
        });
        defer r503.deinit();
        try std.testing.expectEqual(wing.http.Status.service_unavailable, r503.status);
        try std.testing.expect(std.mem.find(u8, r503.body, "\"ServiceUnavailable\"") != null);
        try std.testing.expect(std.mem.find(u8, r503.body, "\"tenant\":\"acme\"") != null);
        try audit.waitForHits(5);
        try std.testing.expectEqual(@as(u16, 503), audit.last_status.load(.acquire));
        try std.testing.expect(audit.last_was_503_err.load(.acquire));
    }

    // 5. Per-scope HTML `recover` overrides global JSON formatter on `/web/*` while keeping outer headers & logging.
    {
        var r_html = try client.request(.GET, "/web/secret", .{
            .headers = &.{.{ .name = "X-Request-Id", .value = "web-err-1" }},
        });
        defer r_html.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r_html.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", r_html.header("content-type").?);
        try std.testing.expectEqualStrings("web-err-1", r_html.header("x-request-id").?);
        try std.testing.expectEqualStrings("<h1>Forbidden</h1>", r_html.body);
        try audit.waitForHits(6);
        try std.testing.expectEqual(@as(u16, 403), audit.last_status.load(.acquire));
    }

    // 6. Group.nest inherits scopeWith `max_body_bytes = 16`, while explicit route override (64) wins.
    {
        const payload32 = "0123456789abcdef0123456789abcdef";
        var r413 = try client.request(.POST, "/admin/users/small", .{
            .headers = &.{.{ .name = "X-Admin-Token", .value = "top-secret" }},
            .body = payload32,
            .content_type = "text/plain",
        });
        defer r413.deinit();
        try std.testing.expectEqual(wing.http.Status.payload_too_large, r413.status);
        try audit.waitForHits(7);

        var r_ok = try client.request(.POST, "/admin/users/larger", .{
            .headers = &.{.{ .name = "X-Admin-Token", .value = "top-secret" }},
            .body = payload32,
            .content_type = "text/plain",
        });
        defer r_ok.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_ok.status);
        try std.testing.expectEqualStrings(payload32, r_ok.body);
        try audit.waitForHits(8);
    }

    // 7. Minimal `initApp(&r, {}, .{})` auto-attaches `recover_default` (404/405 without boilerplate).
    {
        var min_router = wing.Router(void).init(gpa);
        defer min_router.deinit();
        try min_router.get("/hi", struct {
            fn hi() []const u8 {
                return "hi";
            }
        }.hi);
        var min_app = try wing.initApp(&min_router, {}, .{});
        var min_client = try TestClient.startSimple(gpa, runtime, &min_app);
        defer min_client.deinit();

        var r404 = try min_client.get("/nope");
        defer r404.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r404.status);

        var r405 = try min_client.post("/hi", "", null);
        defer r405.deinit();
        try std.testing.expectEqual(wing.http.Status.method_not_allowed, r405.status);
        try std.testing.expectEqualStrings("GET, HEAD", r405.header("allow").?);
    }

    try std.testing.expectEqual(@as(u64, 0), client.server().metricsSnapshot().handler_error_500);
}

test "scoped runtime Cors, scoped recover with RouteOptions.timeout, recover fallback, Cors fallthrough, MultipartWith, and deep JSON" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(2)));
    defer runtime.deinit();

    const S = struct {
        entered_shutdown: zio.Event = .init,
        saw_external_cancel: std.atomic.Value(bool) = .init(false),
    };
    const SCtx = wing.Context(S);

    const H = struct {
        fn ping() []const u8 {
            return "pong";
        }
        fn slowHtml() ![]const u8 {
            try zio.sleep(.fromSeconds(5));
            return "never";
        }
        fn translatedSlowHtml() ![]const u8 {
            zio.sleep(.fromSeconds(5)) catch return error.Forbidden;
            return "never";
        }
        fn shutdownInScope(ctx: *SCtx) !void {
            ctx.state.entered_shutdown.set();
            zio.sleep(.fromSeconds(5)) catch |err| {
                if (err == error.Canceled) {
                    ctx.state.saw_external_cancel.store(true, .release);
                }
                return err;
            };
        }
        fn htmlError(ctx: *SCtx, err: anyerror) !void {
            const status = wing.defaultErrorStatus(err);
            const body = try ctx.arena.print("<err>{s}</err>", .{@errorName(err)});
            try ctx.res.send(status, "text/html; charset=utf-8", body);
        }
        fn jsonError(ctx: *SCtx, err: anyerror) !void {
            const status = wing.defaultErrorStatus(err);
            try ctx.res.json(status, .{ .@"error" = @errorName(err) });
        }
        fn forgettingRecover(ctx: *SCtx, _: anyerror) !void {
            // Deliberately forgets to commit a response: must fall back to error status, never 200 OK.
            try ctx.res.setHeader("X-Forgot", "1");
        }
        fn streamingRecover(ctx: *SCtx, err: anyerror) !void {
            const bw = try ctx.res.startStreaming(wing.defaultErrorStatus(err), null);
            try bw.writeAll("streamed-err");
            // Deliberately omit bw.finish() so `recover` finishes it before outer `logger` runs.
        }
        fn failNotFound() ![]const u8 {
            return error.NotFound;
        }
        fn onePartMultipart(mp: wing.extract.MultipartWith(.{ .max_parts = 1 })) ![]const u8 {
            return mp.field("a") orelse error.InvalidMultipartBody;
        }
        fn deepJsonVal(body: wing.extract.Json(std.json.Value)) ![]const u8 {
            return if (body.value == .array) "array-ok" else "other";
        }
        fn deepJsonSkip(
            body: wing.extract.JsonWith(struct { ok: bool }, .{ .ignore_unknown_fields = true }),
        ) ![]const u8 {
            return if (body.value.ok) "skip-ok" else "skip-false";
        }
        fn customOpt() []const u8 {
            return "fallthrough-opt";
        }
    };

    // 1. Runtime-configured Cors inside `scope` + cross-allocator `nest` cloning stateful layer data.
    var sub_safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = sub_safe.deinit();
        if (leaks != 0) std.debug.panic("sub router memory leak detected: {d}", .{leaks});
    }

    var root = wing.Router(S).init(gpa);
    defer root.deinit();

    {
        var sub = wing.Router(S).init(sub_safe.allocator());
        defer sub.deinit();
        const cors_mw = try wing.middleware.Cors.init(.{
            .allow_origins = &.{"https://scoped.example"},
            .allow_methods = "GET, OPTIONS",
        });
        var scoped = try sub.scope("/cors", .{cors_mw});
        try scoped.get("/ping", H.ping);
        try root.nest("/ext", &sub);
    }

    // 2. Per-scope HTML `recover` combined with `RouteOptions.timeout`.
    var web = try root.scopeWith("/web", .{wing.middleware.recover(H.htmlError)}, .{
        .timeout = .{ .value = .fromMilliseconds(35) },
    });
    try web.get("/slow", H.slowHtml);
    try web.get("/slow-translated", H.translatedSlowHtml);
    try web.add(.get, "/shutdown", H.shutdownInScope, .{ .timeout = .{ .value = .fromSeconds(5) } });

    // 3. Per-scope `recover` that forgets to commit (must NOT return 200) and streaming `recover`.
    var forget = try root.scope("/forget", .{wing.middleware.recover(H.forgettingRecover)});
    try forget.get("/fail", H.failNotFound);
    var stream_err = try root.scope("/stream-err", .{wing.middleware.recover(H.streamingRecover)});
    try stream_err.get("/fail", H.failNotFound);

    // 4. `MultipartWith(.{ .max_parts = 1 })` and deep JSON parsing on 64 KiB coroutine stack.
    try root.post("/mp1", H.onePartMultipart);
    try root.post("/deep-json", H.deepJsonVal);
    try root.post("/deep-skip", H.deepJsonSkip);

    // 5. Wildcard Cors with `reject_disallowed_preflight = false` inside a scope.
    var fallthrough_cors = try root.scope("/ft", .{
        try wing.middleware.Cors.init(.{
            .allow_origins = &.{"*"},
            .allow_methods = "GET",
            .reject_disallowed_preflight = false,
        }),
    });
    try fallthrough_cors.options("/item", H.customOpt);

    const BytesSink = struct {
        last_bytes: std.atomic.Value(u64) = .init(0),
        hits: std.atomic.Value(u32) = .init(0),

        pub fn log(self: *@This(), rec: wing.middleware.AccessLog) void {
            self.last_bytes.store(rec.bytes, .monotonic);
            _ = self.hits.fetchAdd(1, .release);
        }
    };
    var bytes_sink: BytesSink = .{};

    var state: S = .{};
    var app = try wing.initApp(&root, &state, .{
        wing.middleware.request_id,
        wing.middleware.loggerWith(&bytes_sink),
        wing.middleware.recover(H.jsonError),
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // Scoped runtime Cors survived cross-allocator `nest` + `sub.deinit()`.
    {
        var r = try client.request(.GET, "/ext/cors/ping", .{
            .headers = &.{.{ .name = "Origin", .value = "https://scoped.example" }},
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("https://scoped.example", r.header("access-control-allow-origin").?);
        try std.testing.expectEqualStrings("pong", r.body);
    }

    // Scoped `recover` renders HTML 504 on `RouteOptions.timeout` instead of leaking to global JSON recover.
    {
        var r = try client.get("/web/slow");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.gateway_timeout, r.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", r.header("content-type").?);
        try std.testing.expectEqualStrings("<err>RequestTimeout</err>", r.body);
        try std.testing.expectEqualStrings("close", r.header("connection").?);
    }
    // Handler catching timeout `error.Canceled` -> custom error inside scoped `recover` renders HTML 403 cleanly.
    {
        var r = try client.get("/web/slow-translated");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r.status);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", r.header("content-type").?);
        try std.testing.expectEqualStrings("<err>Forbidden</err>", r.body);
        try std.testing.expectEqualStrings("close", r.header("connection").?);
    }

    // Forgetting `recover` never silently returns 200 OK.
    {
        var r = try client.get("/forget/fail");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r.status);
        try std.testing.expectEqualStrings("1", r.header("x-forgot").?);
    }

    // Streaming `recover` finishes streaming cleanly and outer `loggerWith` observes full bytes.
    {
        const before_hits = bytes_sink.hits.load(.acquire);
        var r = try client.get("/stream-err/fail");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r.status);
        try std.testing.expectEqualStrings("streamed-err", r.body);
        for (0..200) |_| {
            if (bytes_sink.hits.load(.acquire) > before_hits) break;
            try zio.sleep(.fromMilliseconds(1));
        }
        try std.testing.expectEqual(@as(u64, "streamed-err".len), bytes_sink.last_bytes.load(.monotonic));
    }

    // Disallowed preflight fallthrough with `reject_disallowed_preflight = false` neither pollutes Vary nor emits ACAO: *.
    {
        var r = try client.options("/ft/item", &.{
            .{ .name = "Origin", .value = "https://other.example" },
            .{ .name = "Access-Control-Request-Method", .value = "DELETE" },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("fallthrough-opt", r.body);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("access-control-allow-origin"));
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("vary"));
    }

    // `MultipartWith(.{ .max_parts = 1 })` accepts 1 part and rejects 2 parts.
    {
        const one = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nok\r\n--B--\r\n";
        var r_ok = try client.post("/mp1", one, "multipart/form-data; boundary=B");
        defer r_ok.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_ok.status);
        try std.testing.expectEqualStrings("ok", r_ok.body);

        const two = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
            "--B\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n2\r\n--B--\r\n";
        var r_bad = try client.post("/mp1", two, "multipart/form-data; boundary=B");
        defer r_bad.deinit();
        try std.testing.expectEqual(wing.http.Status.bad_request, r_bad.status);
    }

    // Deeply nested JSON (2000 levels) parses & skips cleanly on zio's 64 KiB coroutine stack.
    {
        const depth = 2000;
        const nested = try gpa.alloc(u8, depth * 2);
        defer gpa.free(nested);
        @memset(nested[0..depth], '[');
        @memset(nested[depth..], ']');

        var r_val = try client.post("/deep-json", nested, "application/json");
        defer r_val.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_val.status);
        try std.testing.expectEqualStrings("array-ok", r_val.body);

        const skip_payload = try gpa.print("{{\"extra\":{s},\"ok\":true}}", .{nested});
        defer gpa.free(skip_payload);
        var r_skip = try client.post("/deep-skip", skip_payload, "application/json");
        defer r_skip.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_skip.status);
        try std.testing.expectEqualStrings("skip-ok", r_skip.body);
    }

    // External `Server.shutdown()` cancel still penetrates scoped `recover` with highest priority.
    {
        var raw = try client.openRawStream();
        defer raw.close();
        try raw.writeAll("GET /web/shutdown HTTP/1.1\r\nHost: localhost\r\n\r\n", .fromSeconds(2));
        try zio.withTimeout(.{ .duration = .fromSeconds(2) }, zio.Event.wait, .{&state.entered_shutdown});
        client.closeConn();
        client.server().shutdown(.fromMilliseconds(20));
        try std.testing.expect(state.saw_external_cancel.load(.acquire));
    }

    try std.testing.expectEqual(@as(u64, 0), client.server().metricsSnapshot().handler_error_500);
}

test "RouteOptions .none override, non-wildcard Cors fallthrough Vary, 426 headers, fallback Json 404, RequestIdWith, stale extract_detail, queryParam/bearerToken/put" {
    try std.testing.expect(zio_options.debug_cancel);

    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer {
        const leaks = safe.deinit();
        if (leaks != 0) std.debug.panic("memory leak detected: {d}", .{leaks});
    }
    const gpa = safe.allocator();

    const runtime = try zio.Runtime.init(gpa, falcon.defaultRuntimeOptions(.exact(2)));
    defer runtime.deinit();

    const S = struct {
        pub const Locals = struct {
            wrapped_req_id: []const u8 = "",
        };
    };
    const SCtx = wing.Context(S);

    const CustomIdHooks = struct {
        pub fn generate(_: *SCtx, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "trace-v7-001", .{}) catch unreachable;
        }
        pub fn wrap(ctx: *SCtx, id: []const u8, next: anytype) anyerror!void {
            ctx.locals.wrapped_req_id = id;
            return next.call(ctx);
        }
    };

    const CatchBadQueryMw = struct {
        pub fn run(ctx: *SCtx, next: anytype) anyerror!void {
            // Triggers a query extraction failure (`extract_detail = .query / "page"`) and swallows it.
            _ = wing.extract.Query(struct { page: u32 }).fromRequestParts(ctx) catch {};
            return next.call(ctx);
        }
    };

    const H = struct {
        fn sleepWithoutTimeout() ![]const u8 {
            try zio.sleep(.fromMilliseconds(45));
            return "no-timeout-ok";
        }
        fn echoBody(body: wing.extract.Bytes) []const u8 {
            return body.value;
        }
        fn wsDirectUpgrade(ctx: *SCtx) !void {
            var conn = try wing.ws.upgrade(ctx.req, ctx.res, .{});
            defer conn.deinit();
        }
        fn customOpt() []const u8 {
            return "opt-fallthrough";
        }
        fn authCheck(ctx: *SCtx) !wing.respond.Json(struct {
            token: ?[]const u8,
            q: ?[]const u8,
            req_id: []const u8,
            wrapped: []const u8,
            body_len: usize,
        }) {
            const raw = try ctx.req.readBody(1024);
            return .{ .value = .{
                .token = ctx.bearerToken(),
                .q = try ctx.queryParam("tag"),
                .req_id = ctx.request_id,
                .wrapped = ctx.locals.wrapped_req_id,
                .body_len = raw.len,
            } };
        }
        fn failForbidden() ![]const u8 {
            return error.Forbidden;
        }
        fn jsonFallback() wing.respond.Json(struct { @"error": []const u8 }) {
            // Unspecified `.status` must default to `404 Not Found` inside `router.fallback`!
            return .{ .value = .{ .@"error" = "custom_not_found" } };
        }
        fn jsonError(ctx: *SCtx, err: anyerror) !void {
            const status = wing.defaultErrorStatus(err);
            const detail_field = if (ctx.extractDetail()) |d| d.field else "";
            try ctx.res.json(status, .{
                .@"error" = @errorName(err),
                .field = detail_field,
            });
        }
    };

    var router = wing.Router(S).init(gpa);
    defer router.deinit();

    // Scoped timeout (25ms) + body cap (16 B), with child routes disabling them via `.none`.
    var limited = try router.scopeWith("/limited", .{}, .{
        .timeout = .{ .value = .fromMilliseconds(25) },
        .max_body_bytes = .{ .value = 16 },
    });
    try limited.get("/timed", H.sleepWithoutTimeout);
    try limited.add(.get, "/unlimited-time", H.sleepWithoutTimeout, .{ .timeout = .none });
    try limited.post("/small", H.echoBody);
    try limited.add(.post, "/unlimited-body", H.echoBody, .{ .max_body_bytes = .none });

    // Direct `ws.upgrade` error propagation into `recover` -> RFC 9110 / RFC 6455 426 headers.
    try router.get("/ws", H.wsDirectUpgrade);

    // Explicit OPTIONS handler to inspect non-wildcard Cors fallthrough `Vary: Origin`.
    try router.options("/opt", H.customOpt);

    // PUT route exercising `TestClient.put`, `ctx.bearerToken`, `ctx.queryParam`, and `RequestIdWith`.
    try router.put("/auth", H.authCheck);

    // Stale `extract_detail` clearing: middleware swallows extraction error, handler fails with Forbidden.
    var stale = try router.scope("/stale", .{CatchBadQueryMw{}});
    try stale.get("/check", H.failForbidden);

    // Fallback returning `respond.Json` with default status must emit `404 Not Found`.
    router.fallback(H.jsonFallback);

    var state: S = .{};
    var app = try wing.initApp(&router, &state, .{
        wing.middleware.RequestIdWith(CustomIdHooks){},
        try wing.middleware.Cors.init(.{
            .allow_origins = &.{"https://allowed.example"},
            .allow_methods = "GET, PUT",
            .reject_disallowed_preflight = false,
        }),
        wing.middleware.recover(H.jsonError),
    });

    var client = try TestClient.startSimple(gpa, runtime, &app);
    defer client.deinit();

    // 1. RouteOptions tri-state `.none` disables inherited scope timeout & body cap.
    {
        var r_timeout = try client.get("/limited/timed");
        defer r_timeout.deinit();
        try std.testing.expectEqual(wing.http.Status.gateway_timeout, r_timeout.status);

        var r_no_timeout = try client.get("/limited/unlimited-time");
        defer r_no_timeout.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_no_timeout.status);
        try std.testing.expectEqualStrings("no-timeout-ok", r_no_timeout.body);

        const payload32 = "0123456789abcdef0123456789abcdef";
        var r_small = try client.post("/limited/small", payload32, "text/plain");
        defer r_small.deinit();
        try std.testing.expectEqual(wing.http.Status.payload_too_large, r_small.status);

        var r_big = try client.post("/limited/unlimited-body", payload32, "text/plain");
        defer r_big.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r_big.status);
        try std.testing.expectEqualStrings(payload32, r_big.body);
    }

    // 2. Non-wildcard Cors with `reject_disallowed_preflight = false` still emits `Vary: Origin`.
    {
        var r = try client.options("/opt", &.{
            .{ .name = "Origin", .value = "https://other.example" },
            .{ .name = "Access-Control-Request-Method", .value = "DELETE" },
        });
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r.status);
        try std.testing.expectEqualStrings("opt-fallthrough", r.body);
        try std.testing.expectEqual(@as(?[]const u8, null), r.header("access-control-allow-origin"));
        try std.testing.expect(falcon.http.csvContainsToken(r.header("vary").?, "Origin"));
    }

    // 3. RFC 9110 §15.5.22 / RFC 6455 `426 Upgrade Required` headers emitted by `recover`.
    {
        var r_req = try client.get("/ws");
        defer r_req.deinit();
        try std.testing.expectEqual(wing.http.Status.upgrade_required, r_req.status);
        try std.testing.expectEqualStrings("websocket", r_req.header("upgrade").?);
        try std.testing.expect(falcon.http.csvContainsToken(r_req.header("connection").?, "Upgrade"));
        try std.testing.expectEqual(@as(?[]const u8, null), r_req.header("sec-websocket-version"));
        try std.testing.expect(std.mem.find(u8, r_req.body, "\"error\":\"UpgradeRequired\"") != null);

        var r_ver = try client.request(.GET, "/ws", .{
            .headers = &.{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Connection", .value = "Upgrade" },
                .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" },
                .{ .name = "Sec-WebSocket-Version", .value = "8" },
            },
        });
        defer r_ver.deinit();
        try std.testing.expectEqual(wing.http.Status.upgrade_required, r_ver.status);
        try std.testing.expectEqualStrings("websocket", r_ver.header("upgrade").?);
        try std.testing.expect(falcon.http.csvContainsToken(r_ver.header("connection").?, "Upgrade"));
        try std.testing.expectEqualStrings("13", r_ver.header("sec-websocket-version").?);
        try std.testing.expect(std.mem.find(u8, r_ver.body, "\"error\":\"UnsupportedVersion\"") != null);
    }

    // 4. `router.fallback` returning `respond.Json` emits `404 Not Found` (not `200 OK`).
    {
        var r = try client.get("/no-such-endpoint");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.not_found, r.status);
        try std.testing.expectEqualStrings("application/json", r.header("content-type").?);
        try std.testing.expectEqualStrings("{\"error\":\"custom_not_found\"}", r.body);
    }

    // 5. `RequestIdWith`, `ctx.bearerToken`, `ctx.queryParam`, and `TestClient.put`.
    {
        var r1 = try client.request(.PUT, "/auth?tag=hello+wing", .{
            .headers = &.{.{ .name = "Authorization", .value = "Bearer secret-jwt" }},
            .body = "payload",
            .content_type = "text/plain",
        });
        defer r1.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r1.status);
        try std.testing.expectEqualStrings("trace-v7-001", r1.header("x-request-id").?);
        try std.testing.expect(std.mem.find(u8, r1.body, "\"token\":\"secret-jwt\"") != null);
        try std.testing.expect(std.mem.find(u8, r1.body, "\"q\":\"hello wing\"") != null);
        try std.testing.expect(std.mem.find(u8, r1.body, "\"wrapped\":\"trace-v7-001\"") != null);
        try std.testing.expect(std.mem.find(u8, r1.body, "\"body_len\":7") != null);

        var r2 = try client.put("/auth?tag=plain", "abc", "text/plain");
        defer r2.deinit();
        try std.testing.expectEqual(wing.http.Status.ok, r2.status);
        try std.testing.expect(std.mem.find(u8, r2.body, "\"token\":null") != null);
        try std.testing.expect(std.mem.find(u8, r2.body, "\"q\":\"plain\"") != null);
        try std.testing.expect(std.mem.find(u8, r2.body, "\"body_len\":3") != null);
    }

    // 6. Stale `extract_detail` from a caught middleware extraction error does not leak to handler error.
    {
        var r = try client.get("/stale/check?page=notanumber");
        defer r.deinit();
        try std.testing.expectEqual(wing.http.Status.forbidden, r.status);
        try std.testing.expectEqualStrings("{\"error\":\"Forbidden\",\"field\":\"\"}", r.body);
    }

    try std.testing.expectEqual(@as(u64, 0), client.server().metricsSnapshot().handler_error_500);
}
