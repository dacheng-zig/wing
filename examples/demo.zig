//! Wing + Falcon full-featured demo server.
//!
//! Demonstrates:
//! - Single-generic `wing.Router(State)` with `nest`, `merge`, `scope`, `static`, and `RouteOptions`
//! - Optional `*Ctx` handler signatures, explicit `ctx.state`, and typed extractors
//! - `wing.respond.*` (`Json`, `Created`, `Redirect`, `Empty`)
//! - `wing.sse.Stream` and `wing.ws.accept` with explicit `Origin` check
//! - Two-stage graceful shutdown (`beginDrain()` -> drain window -> `shutdown(timeout)`)
//!
//! Run:  zig build run-demo
//! Try:  curl http://127.0.0.1:8080/
//!       curl http://127.0.0.1:8080/api/v1/users/42
//!       curl 'http://127.0.0.1:8080/api/v1/users?page=2&q=ada'
//!       curl -X POST http://127.0.0.1:8080/api/v1/users -H 'content-type: application/json' -d '{"name":"grace"}'
//!       curl http://127.0.0.1:8080/assets/guide.md
//!       curl -N http://127.0.0.1:8080/events
//!       curl http://127.0.0.1:8080/readyz

const std = @import("std");
const wing = @import("wing");
const zio = wing.zio;
const falcon = wing.falcon;

// ── State (explicit, no DI container) ────────────────────────────────────

const Db = struct {
    next_id: std.atomic.Value(u64) = .init(1),

    fn createUser(self: *Db, name: []const u8) User {
        const id = self.next_id.fetchAdd(1, .monotonic);
        return .{ .id = id, .name = name };
    }
};

const Config = struct {
    greeting: []const u8 = "hello from wing on falcon\n",
    admin_token: []const u8 = "demo-secret",
};

const State = struct {
    db: Db = .{},
    cfg: Config = .{},
};

const Ctx = wing.Context(State);

// ── Models ───────────────────────────────────────────────────────────────

const User = struct { id: u64, name: []const u8 };
const CreateUserReq = struct { name: []const u8 };
const UserQuery = struct { page: u32 = 1, q: ?[]const u8 };

// ── Stateless group middleware ───────────────────────────────────────────

const AdminAuth = struct {
    pub fn run(ctx: anytype, next: anytype) anyerror!void {
        const token = ctx.req.header("x-admin-token") orelse return error.Unauthorized;
        if (!std.mem.eql(u8, token, ctx.state.cfg.admin_token)) return error.Forbidden;
        return next.call(ctx);
    }
};

// ── Handlers ─────────────────────────────────────────────────────────────

fn home(ctx: *Ctx) []const u8 {
    return ctx.state.cfg.greeting;
}

fn getUser(path: wing.extract.Path(struct { id: u64 })) wing.respond.Json(User) {
    return .{ .value = .{ .id = path.value.id, .name = "ada" } };
}

fn listUsers(ctx: *Ctx, q: wing.extract.Query(UserQuery)) ![]const u8 {
    return ctx.arena.print("users page={d} q={s}\n", .{
        q.value.page,
        q.value.q orelse "<none>",
    });
}

fn createUser(
    ctx: *Ctx,
    body: wing.extract.Json(CreateUserReq),
) !wing.respond.Created(User) {
    const user = ctx.state.db.createUser(body.value.name);
    return .{
        .value = user,
        .location = try ctx.arena.print("/api/v1/users/{d}", .{user.id}),
    };
}

fn legacy() wing.respond.Redirect {
    return .{ .location = "/", .status = .moved_permanently };
}

fn healthz() []const u8 {
    return "ok\n";
}

fn readyz(ctx: *Ctx) !void {
    if (ctx.req.isDraining()) {
        try ctx.res.text(.service_unavailable, "draining\n");
        return;
    }
    try ctx.res.text(.ok, "ready\n");
}

fn setTheme(ctx: *Ctx, q: wing.extract.Query(struct { theme: []const u8 = "dark" })) ![]const u8 {
    try ctx.setCookie(.{
        .name = "theme",
        .value = q.value.theme,
        .path = "/",
        .max_age = 7 * 24 * 3600,
        .http_only = true,
        .same_site = .lax,
    });
    return "theme saved\n";
}

fn readTheme(ctx: *Ctx) ![]const u8 {
    return ctx.arena.print("theme={s}\n", .{ctx.cookie("theme") orelse "<unset>"});
}

fn upload(ctx: *Ctx, mp: wing.extract.Multipart) ![]const u8 {
    const f = mp.file("file") orelse return error.InvalidMultipartBody;
    return ctx.arena.print("got {s} ({d} bytes), note={s}\n", .{
        f.filename.?,
        f.data.len,
        mp.field("note") orelse "<none>",
    });
}

fn adminPanel(ctx: *Ctx) ![]const u8 {
    return ctx.arena.print("admin panel (request {s})\n", .{ctx.request_id});
}

fn events(ctx: *Ctx) !void {
    var stream = try wing.sse.Stream.start(ctx.req, ctx.res, .{});
    try stream.keepAlive();

    var seq: u64 = 1;
    while (seq <= 3 and !stream.isShuttingDown()) : (seq += 1) {
        // Use a stack buffer in long-lived SSE loops instead of accumulating into `ctx.arena`.
        var id_buf: [24]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "{d}", .{seq}) catch unreachable;
        try stream.send(.{ .id = id, .event = "tick", .data = "wing sse tick" });
        switch (try stream.sleepOrShutdown(.fromMilliseconds(200))) {
            .stop => break,
            .elapsed => {},
        }
    }
    try stream.close();
}

fn wsEcho(ctx: *Ctx) !void {
    if (ctx.req.header("origin")) |origin| {
        if (!std.mem.eql(u8, origin, "http://127.0.0.1:8080") and
            !std.mem.eql(u8, origin, "http://localhost:8080"))
        {
            try ctx.res.text(.forbidden, "forbidden origin\n");
            return;
        }
    }

    // Reuses the server's long-lived allocator by default (override via `.allocator = ...`).
    var conn = (try wing.ws.accept(ctx.req, ctx.res, .{})) orelse return;
    defer conn.deinit();

    while (true) {
        const msg = conn.readMessage() catch |err| switch (err) {
            error.ServerShuttingDown => {
                conn.close(.going_away, "server shutting down") catch {};
                return;
            },
            error.Canceled => return error.Canceled,
            else => {
                if (wing.ws.isDisconnectError(err)) return;
                return err;
            },
        };
        switch (msg) {
            .text => |txt| try conn.sendText(txt),
            .binary => |bin| try conn.sendBinary(bin),
            .close => return,
            .ping, .pong => {},
        }
    }
}

fn notFound() []const u8 {
    return "wing: no such route\n";
}

// ── App assembly ─────────────────────────────────────────────────────────

fn buildRouter(gpa: std.mem.Allocator) !wing.Router(State) {
    var users = wing.Router(State).init(gpa);
    defer users.deinit();
    try users.get("/:id", getUser);
    try users.get("/", listUsers);
    try users.add(.post, "/", createUser, .{
        .max_body_bytes = .{ .value = 64 * 1024 },
        .timeout = .{ .value = .fromSeconds(5) },
    });

    var ops = wing.Router(State).init(gpa);
    defer ops.deinit();
    try ops.get("/healthz", healthz);
    try ops.get("/readyz", readyz);
    try ops.get("/theme", readTheme);
    try ops.get("/theme/set", setTheme);

    var root = wing.Router(State).init(gpa);
    errdefer root.deinit();
    try root.get("/", home);
    try root.get("/legacy", legacy);
    try root.post("/upload", upload);
    try root.get("/events", events);
    try root.get("/ws", wsEcho);
    try root.static("/assets", "docs");
    try root.nest("/api/v1/users", &users);
    try root.merge(&ops);
    var admin = try root.scope("/admin", .{AdminAuth{}});
    try admin.get("/panel", adminPanel);
    root.fallback(notFound);
    return root;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const runtime = try zio.Runtime.init(
        gpa,
        falcon.defaultRuntimeOptions(.exact(2)),
    );
    defer runtime.deinit();

    var router = try buildRouter(gpa);
    defer router.deinit();

    var state: State = .{};
    var app = try wing.initApp(&router, &state, .{
        wing.middleware.request_id,
        // wing.middleware.logger,
        try wing.middleware.Cors.init(.{ .allow_origins = &.{"*"} }),
        wing.middleware.recover_default,
    });

    var server = falcon.Server.init(gpa, runtime, .{});
    defer server.deinit();

    _ = try server.listen("127.0.0.1", 8080);
    std.log.info("listening on http://127.0.0.1:8080 ({d} routes)", .{router.routeCount()});

    try server.serveWithSignals(&app, .{
        .drain_window = .fromMilliseconds(200),
        .shutdown_timeout = .fromSeconds(5),
    });
}
