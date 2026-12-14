# Wing

[English](README.md) | [简体中文](README.zh_CN.md)

[![Zig 0.17.0+](https://img.shields.io/badge/Zig-0.17.0%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![falcon 0.7.0](https://img.shields.io/badge/falcon-0.7.0-0ea5e9)](https://github.com/dacheng-zig/falcon)
[![zio v0.20.1](https://img.shields.io/badge/zio-v0.20.1-2563eb)](https://github.com/lalinsky/zio)
[![License: MIT](https://img.shields.io/badge/License-MIT-10b981.svg)](LICENSE)

**An explicit, compile-time-bound web framework for Zig 0.17+**, built directly on [`falcon`](https://github.com/dacheng-zig/falcon) (`0.7.0`) and [`lalinsky/zio`](https://github.com/lalinsky/zio) (`v0.20.1`) with zero C dependencies.

Wing layers a single-generic `Router(State)` & `Context(State)`, compile-time handler binding, typed extractors & responders, a single-tuple zero-vtable middleware pipeline, safe static file serving, and RFC 6265bis cookies directly over `*falcon.Request` and `*falcon.Response` — preserving **explicit ownership, zero swallowed engine errors, and a steady-state zero-allocation hot path**.

> **Part of the `dacheng-zig` web stack:** `zio` (coroutine runtime) → [`falcon`](https://github.com/dacheng-zig/falcon) (HTTP/1.1 + SSE + WebSocket engine) → **`wing`** (web framework) / [`wing-app`](https://github.com/dacheng-zig/wing-app) (service starter), alongside [`kite`](https://github.com/dacheng-zig/kite) (HTTP client) and [`swoop`](https://github.com/dacheng-zig/swoop) (load testing).
> Use **Wing** for REST/web services with routing, extractors, middleware, and static assets; use **Falcon directly** when you want a bare HTTP/WS engine or custom protocol.

---

## Why Wing?

- **Compile-time binding & startup validation**: Handlers declare only what they need (optional `*wing.Context(State)`, head extractors `Path`/`Query`/`Headers`, at most one trailing body extractor `Json`/`JsonWith`/`Form`/`Bytes`/`Multipart`/`MultipartWith`, and declarative responders `Json`/`Created`/`Text`/`Html`/`Bytes`/`Empty`/`Redirect`). `App.init` validates required `extract.Path(T)` parameters against registered routes at startup.
- **Single-tuple zero-vtable middleware pipeline**: `wing.initApp(&router, &state, .{ ... })` inlines stateless and stateful middlewares at comptime in declared order. Error recovery (`wing.middleware.recover` / `recover_default`) is a first-class composable middleware whose placement is enforced at comptime, preserving outer headers (`request_id`, `logger`, `Cors`) and propagating `falcon.isEngineError(...)` untouched.
- **Steady-state zero-allocation hot path**: Verified by an automated `CountingAllocator` regression gate (`tests/zero_alloc.zig`) covering `GET` with `Path`/`Query`/`Set-Cookie`/`Cors`/`Json`, `2 KiB` `POST` JSON via `falcon.Request.readBody`, CORS preflight, and custom JSON `404`/`405`/`400`/`429` error responses with `0` server `gpa` allocations.
- **Idiomatic, explicit Zig**: Single response header source (`ctx.res`), explicit `AppState` and optional compile-time `State.Locals` (0 bytes when omitted), native per-route `RouteOptions` (`max_body_bytes` enforced before `100 Continue` and cooperative `timeout`), safe `sendFile`-backed `static`, and direct access to `wing.sse` and `wing.ws`.

---

## Quick Start

### Prerequisites

- **Zig `0.17.0+`** (`minimum_zig_version = "0.17.0"`)
- **Zero system C dependencies** (built on `falcon 0.7.0` and `lalinsky/zio v0.20.1`)

### 1. Add `zio`, `falcon`, and `wing` to Your Project

```bash
zig fetch --save https://github.com/lalinsky/zio/archive/refs/tags/v0.20.1.tar.gz
zig fetch --save git+https://github.com/dacheng-zig/falcon#0.7.0
zig fetch --save git+https://github.com/dacheng-zig/wing#0.3.0
```

Wire the modules in `build.zig`:

```zig
const zio_dep = b.dependency("zio", .{
    .target = target,
    .optimize = optimize,
});
const falcon_dep = b.dependency("falcon", .{
    .target = target,
    .optimize = optimize,
});
const wing_dep = b.dependency("wing", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("zio", zio_dep.module("zio"));
exe.root_module.addImport("falcon", falcon_dep.module("falcon"));
exe.root_module.addImport("wing", wing_dep.module("wing"));
```

> **Shared `zio` convention**: Keep `zio` aligned on `v0.20.1` and pass only `{ .target = target, .optimize = optimize }` to `b.dependency(...)` so Zig's build cache deduplicates `zio` and `falcon` into single shared module instances. Configure `zio` compile-time options in your executable's root source file (`pub const zio_options: zio.Options = .{ .scheduling = .pinned };`).

### 2. Minimal Server

```zig
const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");
const wing = @import("wing");

const User = struct { id: u64, name: []const u8 };

fn home() []const u8 {
    return "Hello from Wing on Falcon!\n";
}

fn getUser(path: wing.extract.Path(struct { id: u64 })) wing.respond.Json(User) {
    return .{ .value = .{ .id = path.value.id, .name = "ada" } };
}

pub fn main(init: std.process.Init) !void {
    const runtime = try zio.Runtime.init(init.gpa, falcon.defaultRuntimeOptions(.auto));
    defer runtime.deinit();

    var router = wing.Router(void).init(init.gpa);
    defer router.deinit();
    try router.get("/", home);
    try router.get("/users/:id", getUser);

    var app = try wing.defaultApp(&router, {});

    var server = falcon.Server.init(init.gpa, runtime, .{});
    defer server.deinit();

    _ = try server.listen("127.0.0.1", 8080);
    try server.serveWithSignals(&app, .{ .shutdown_timeout = .fromSeconds(10) });
}
```

---

## Common Patterns

### Explicit State, Groups, `RouteOptions`, and Middleware Pipeline

```zig
const AppState = struct {
    pub const Locals = struct {
        user_id: ?u64 = null,
    };
    db: Db = .{},
};

var users = wing.Router(AppState).init(gpa);
defer users.deinit();
try users.get("/:id", getUser);
try users.add(.post, "/", createUser, .{
    .max_body_bytes = .{ .value = 64 * 1024 },
    .timeout = .{ .value = .fromSeconds(5) },
});

var router = wing.Router(AppState).init(gpa);
defer router.deinit();
var api = try router.scopeWith("/api/v1", .{AuthMiddleware{}}, .{
    .timeout = .{ .value = .fromSeconds(10) },
});
try api.nest("/users", &users);
try router.static("/assets", "public");

var state: AppState = .{};
var app = try wing.initApp(&router, &state, .{
    wing.middleware.request_id,
    wing.middleware.logger,
    try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://app.example.com"} }),
    wing.middleware.recover(jsonErrorEnvelope),
});
```

### SSE & WebSocket (Direct Falcon 0.7 Integration)

```zig
fn events(ctx: *Ctx) !void {
    var stream = try wing.sse.Stream.start(ctx.req, ctx.res, .{});
    try stream.send(.{ .event = "tick", .data = "hello" });
    try stream.close();
}

fn wsEcho(ctx: *Ctx) !void {
    // Validate `Origin` before accepting; `ws.accept` reuses Falcon's server allocator by default.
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
```

---

## Defaults, Platforms & Scope

- **Safe extractor & static defaults**: `extract.Json` / `extract.Form` default to `1 MiB`, `extract.Bytes` to `4 MiB`, `extract.Multipart` to `4 MiB` / `128` parts / `4 KiB` part headers (all overridden by `RouteOptions.max_body_bytes` and capped by `falcon.Limits.max_body_bytes`). `static` is intended for development and lightweight local assets (use a CDN/reverse proxy for heavy production static traffic); it rejects path traversal, dotfiles (`.env`, `.git`), directories, control characters, and symlink escapes (`.follow_symlinks = false`), releasing directory FDs before `sendFile`.
- **Platforms**: Tested on Linux and macOS, and cross-compiled for Windows (`x86_64-windows`).
- **Non-Goals (kept outside core)**:
  - **Response compression, sessions, rate limiting, caching, OpenAPI**: Intended as companion packages (`wing-compress`, `wing-session`, `wing-ratelimit`, `wing-cache`, `wing-openapi`) so core stays lean and allocation-free.
  - **TLS / HTTP/2 / HTTP/3**: Inherited from Falcon — deploy behind a reverse proxy (Nginx, Envoy, Cloudflare, L4 LB).
- **Versioning**: Wing follows [Semantic Versioning](https://semver.org/) (`0.x` minor releases may refine public APIs).

---

## Examples & Documentation

### Runnable Examples

| Example | Command | Covers |
| --- | --- | --- |
| [examples/hello.zig](examples/hello.zig) | `zig build run-hello` | Minimal server, `Router(void)`, `extract.Path`, `respond.Json`, `defaultApp`, `serveWithSignals` |
| [examples/demo.zig](examples/demo.zig) | `zig build run-demo` | Full showcase: `Router(State)`, `nest`/`merge`/`scope`, `RouteOptions`, cookies, multipart, `static`, SSE, WebSocket, `/readyz` drain |

### Documentation

| Document | Audience |
| --- | --- |
| [User & Production Guide](docs/guide.md) | Application & service developers: routing, middleware pipeline, `recover`, `State.Locals`, extractors, lifetimes, static files, SSE/WS, testing |
| [Architecture & Internals](docs/architecture.md) | Maintainers & auditors: strict L6→L1 acyclic DAG, `RouteTable`, zero-alloc hot path, cancellation/timeout contracts |

---

## Development & Testing

```bash
zig build check                                  # Fast semantic check without emitting binaries
zig build fmt                                    # Format all Zig and ZON sources
zig build test --summary all                     # Unit (incl. OOM/fuzz), integration, and zero-alloc tests
zig build test -Doptimize=safe --summary all     # Full test suite under ReleaseSafe
```

---

## Acknowledgements & License

Built directly on [`falcon`](https://github.com/dacheng-zig/falcon) and [`lalinsky/zio`](https://github.com/lalinsky/zio).

MIT — Copyright (c) 2026 Dacheng Gao. See [LICENSE](LICENSE).
