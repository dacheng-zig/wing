# Wing User & Production Guide

This guide is for developers building and operating **Wing** services on top of **Falcon** (`0.7.0`) and **`lalinsky/zio`** (`v0.20.1`).

For a quick start and installation instructions, see [README.md](../README.md). For internal design details (module topology, `RouteTable`, zero-allocation hot path, cancellation/timeout contracts), see [architecture.md](architecture.md).

---

## 1. Runtime, Shared `zio` & Build Integration

Wing never creates hidden global runtimes, threads, or singletons. Your application owns the `std.mem.Allocator`, `*zio.Runtime`, `AppState`, `Router(State)`, `App`, and `falcon.Server`.

### Shared `zio` & `falcon` Convention

Align `zio` on `v0.20.1` and `falcon` on `0.7.0`, and pass only `{ .target = target, .optimize = optimize }` to every `b.dependency(...)` call so Zig's `std.Build` cache deduplicates them into a single shared module graph:

```zig
const zio_dep = b.dependency("zio", .{ .target = target, .optimize = optimize });
const falcon_dep = b.dependency("falcon", .{ .target = target, .optimize = optimize });
const wing_dep = b.dependency("wing", .{ .target = target, .optimize = optimize });

exe.root_module.addImport("zio", zio_dep.module("zio"));
exe.root_module.addImport("falcon", falcon_dep.module("falcon"));
exe.root_module.addImport("wing", wing_dep.module("wing"));
```

- **Compile-time `zio` options**: Declare `pub const zio_options: zio.Options = .{ .scheduling = .pinned };` (or `.debug_cancel = true` in test suites) in your executable/test root source file rather than forwarding custom build options through dependencies.
- **Local co-development**: Use `zig build --fork ../falcon` (or `--fork ../wing`) without modifying `build.zig.zon`.
- **Strict teardown order**: `server.serve(...)` must return and `server.deinit()` must run **before** `runtime.deinit()`, and `router.deinit()` must outlive `app` and `server.serve(&app)`.

---

## 2. Routing, Groups & `RouteOptions`

`wing.Router(State)` registers runtime `[]const u8` paths with `wing.http.Method` (`get`, `head`, `post`, `put`, `patch`, `delete`, `options`, `add`):

- **Strict path validation at registration**: Rejects `//`, non-root trailing slashes, duplicate parameter names, invalid wildcards, and more than `16` path parameters. Trailing slashes are never redirected automatically.
- **Single-route & group `RouteOptions` (`OptionOverride`)**:
  ```zig
  try router.add(.post, "/api/login", login, .{
      .max_body_bytes = .{ .value = 16 * 1024 },
      .timeout = .{ .value = .fromSeconds(5) },
  });
  ```
  `max_body_bytes` and `timeout` use tri-state `wing.OptionOverride(T)` (`.inherit`, `.none`, `.{ .value = v }`): `.inherit` (default) keeps the enclosing scope's value, `.none` explicitly disables an inherited timeout or body limit on a child route (e.g. a long-lived stream inside a timed scope), and `.{ .value = v }` overrides it. Every `wing.App` (`initApp` / `defaultApp`) enforces resolved `RouteOptions` natively with zero overhead when unset. `max_body_bytes` tightens `ctx.req.body_reader.restrictMaxBytes` before `100 Continue`; `timeout` applies cooperative `zio.AutoCancel` (it does not preempt tight non-yielding CPU loops).
- **Composition & startup validation**:
  - `router.nest("/api/v1", &sub)` (sub-route `"/"` maps to `"/api/v1"`) and `router.merge(&ops)` validate before mutating and roll back atomically on OOM, so failures leave both routers intact.
  - `router.routeCount()` and `router.forEachRoute(ctx, visitor)` (passing `wing.RouteInfo` with `falcon.http.Method`) support introspection (e.g. OpenAPI / route tables).
  - `router.validate()` (called automatically by `App.init` / `initApp` / `defaultApp`) verifies that every handler's required `extract.Path(T)` fields exist in its expanded route pattern, returning `error.UnmatchedPathParam` at startup on mismatch (`router.findParamMismatch()` returns `?wing.RouteValidationMismatch`).
- **Scopes & group middleware (`scope` / `scopeWith`)**:
  ```zig
  var admin = try router.scopeWith("/admin", .{ AdminAuth{}, RequireRole{ .role = "admin" } }, .{
      .timeout = .{ .value = .fromSeconds(5) },
  });
  try admin.get("/panel", adminPanel);
  try admin.add(.get, "/events", adminEvents, .{ .timeout = .none });
  try admin.nest("/users", &users_router);
  ```
  `scope` / `scopeWith` return a non-generic `Router(State).Group` handle (`group.pathPrefix()`) that accepts a tuple of middleware values (stateless or runtime-configured stateful values such as `RequireRole{ .role = "admin" }` or `wing.middleware.recover(htmlError)`, identical to `initApp`), supporting nested scopes, protected `static(...)`, and `nest`/`merge` (deduplicating stateful layer payloads across child routes when cloning into the destination router's arena and inheriting `RouteOptions` without overwriting the root `fallback`). Register `wing.middleware.Cors` globally before `recover` in `wing.initApp` rather than inside `router.scope(...)` so `OPTIONS` preflight requests and error responses consistently receive CORS headers.
- **Fallback**: `router.fallback(handler)` defaults uncommitted `void`, `[]const u8`, and `respond.{Json,Text,Html,Bytes}` responses without an explicit `.status` to `404 Not Found` (overridable via `.status = ...` or `ctx.res.setStatus(...)`) and rejects required `extract.Path` parameters at comptime. Without a `fallback`, unmatched `404` and `405` flow through `wing.middleware.recover` so custom error envelopes apply uniformly.

---

## 3. Middleware Pipeline, `recover` & One-Way Commit Discipline

`wing.initApp(&router, &state, .{ ... })` takes a **single ordered middleware tuple** inlined at comptime in declared order:

```zig
var app = try wing.initApp(&router, &state, .{
    wing.middleware.request_id,
    wing.middleware.loggerWith(&audit_sink),
    try wing.middleware.Cors.init(.{ .allow_origins = &.{"https://app.example.com"} }),
    wing.middleware.recover(jsonErrorEnvelope),
    RateLimit{ .limiter = &state.limiter },
});
```

- **`wing.defaultApp(&router, &state)`** expands to `.{ request_id, logger, recover_default }`.
- **Empty tuple `.{}`** automatically wraps the router with `recover_default`. Non-empty tuples **must** explicitly include `recover_default` or `recover(handler)` (enforced at comptime).
- **Custom middleware signatures**:
  - Stateless: `pub fn run(ctx: anytype, next: anytype) anyerror!void`
  - Stateful: `pub fn run(self: *const @This(), ctx: anytype, next: anytype) anyerror!void`
- **One-way commit discipline**: `*falcon.Response` (`ctx.res`) is the sole response header source. Write response headers **before** `next.call(ctx)`; after `next.call(ctx)` returns, only inspect `ctx.res.status()` and `ctx.res.bytesWritten()`.
- **First-class `recover` error boundary**:
  - Middlewares **before** `recover` (`request_id`, `logger`, `Cors`) wrap error responses too: their headers are preserved with zero heap allocation via `falcon.Response.headerMark()` / `rollbackHeadersUncommitted()` regardless of header count, and `logger` observes the final status and `ctx.handledError()`.
  - Middlewares and routes **after** `recover` have uncommitted non-engine errors caught, dirty inner headers rolled back via `ctx.res.rollbackHeadersUncommitted(mark)`, protocol invariants applied (`413` `disableKeepAlive`, `405` `Allow` from `ctx.allowedMethods()`, `426` `Upgrade: websocket` / `Connection: Upgrade` / `Sec-WebSocket-Version: 13`, shielded reply on route timeout), and rendered by `handler`.
  - `falcon.isEngineError(ctx.req, ctx.res, err)` errors always propagate untouched to Falcon.
  - `recover(handler)` accepts a concrete `fn (*Ctx, anyerror) !void` (or `void`) or an object value/pointer declaring `pub fn handle(self, ctx, err: anyerror) !void | void`, and can also be placed inside `router.scope(...)` / `scopeWith(...)` (e.g. HTML error pages for `/web` vs JSON envelopes for `/api`, including per-route `RouteOptions.timeout` 504 replies while preserving `Server.shutdown()` cancel priority). Uncommitted `recover` handlers automatically fall back to `wing.defaultErrorHandler` so errors never silently become `200 OK`.
- **CORS (`wing.middleware.Cors`)**: Always register `Cors` globally before `recover` in `wing.initApp` (not inside `router.scope`) so `OPTIONS` preflight requests and error responses consistently receive CORS headers. `Cors.Config` borrows all slices (`allow_origins`, `allow_methods`, `allow_headers`, `expose_headers`), which must outlive `Cors` and `App`.
- **Extensible request IDs (`request_id` / `RequestIdWith`)**: Use `wing.middleware.request_id` for zero-config thread-local 16-hex IDs, or `wing.middleware.RequestIdWith(Hooks)` / `requestIdWith(hooks)` to plug in a custom ID generator (e.g. UUIDv7) and/or a `wrap(ctx, id, next)` scope hook (e.g. binding `zio.TaskLocal` in `wing-trace`) while inheriting Wing's incoming `X-Request-Id` validation and response header handling.
- **Compile-time per-request locals (`State.Locals`)**: Declare `pub const Locals = struct { user_id: ?u64 = null };` on `AppState` (every field must have a default value) to share small typed per-request fields across middlewares, handlers, `recover`, and audit loggers with zero heap allocation (0 bytes when omitted).
- **Access logging (`logger` / `loggerWith`)**: Default `logger` logs one sanitized line per request on `std.log.scoped(.wing)` (never logs `req.query`; truncates paths to `256 B`; `2xx`/`3xx` → `.info`, `4xx`/`503`/`504`/engine error → `.warn`, other `5xx`/uncaught error → `.err`). Use `wing.middleware.loggerWith(sink)` (plain `fn (AccessLog) void`, or an object value/pointer declaring `pub fn log(self, rec: AccessLog[, ctx]) void` — receiving exact nanosecond `AccessLog.duration`) to avoid `std.log`'s global stderr lock under high concurrency.

---

## 4. Extractors, Responders & Slice Lifetimes

### Lifetime Contract

Every `[]const u8` slice returned by extractors (`Path`, `Query`, `Headers`, `Json`, `JsonWith`, `Form`, `Bytes`, `Multipart`), `ctx.cookie(name)`, or `ctx.params.get(name)` borrows the request buffer or per-request `ctx.arena` and is **valid only until the handler returns**. Duplicate values into a long-lived allocator if you retain them in `AppState` or pass them to another task.

### Head Extractors (`fromRequestParts`, any count)

- `wing.extract.Path(T)` — decodes route parameters (supports optional/default fields and custom `pub fn fromScalar(raw: []const u8) !T`).
- `wing.extract.Query(T)` — parses URL query parameters.
- `wing.extract.Headers(T)` — single-pass early-exit header extraction (`snake_case` field names map to `kebab-case` headers).
- Cookies & ad-hoc request helpers on `ctx`: `ctx.cookie(name)` (zero-copy scan across all `Cookie` headers), `ctx.setCookie(c)` (RFC 6265bis validation + `wing.cookie.Cookie.removal(name)`), `ctx.queryParam(name)` (zero-alloc for plain values, percent-decodes into `ctx.arena` when needed), and `ctx.bearerToken()` / `ctx.authSchemeToken(scheme)` (zero-copy `Authorization` extraction).
- Failures record zero-allocation diagnostic metadata accessible via `ctx.extractDetail()` (`.source` + comptime `.field`), automatically cleared at the start of extraction so caught failures never leak into later errors.
- Every built-in extractor (`extract.*`) and responder (`respond.*`) exposes comptime `pub const wing_meta` metadata for zero-coupling introspection (e.g. `wing-openapi`).

### Body Extractors (`fromRequest`, at most one, must be last)

- `wing.extract.Json(T)` / `wing.extract.JsonWith(T, parse_options)` (default `1 MiB`)
- `wing.extract.Form(T)` (default `1 MiB`)
- `wing.extract.Bytes` (default `4 MiB`)
- `wing.extract.Multipart` / `wing.extract.MultipartWith(opts)` (default `4 MiB` / `128` parts / `4 KiB` part headers)

All body extractors respect `RouteOptions.max_body_bytes` (capped by `falcon.Limits.max_body_bytes`) and borrow buffered fixed-length payloads zero-copy via `falcon.Request.readBody`.

### Responders (`wing.respond.*`)

- `Json(T)` / `Created(T)` — delegate directly to `falcon.Response.jsonWith` (`6 KiB` per-connection scratch buffer with automatic heap fallback; supports optional `.options: std.json.Stringify.Options`).
- `Text`, `Html`, `Bytes`, `Empty` (default `204`), `Redirect` (default `302`).
- Handlers may also return `[]const u8` / `[:0]const u8`, `void` (commits `200` with `Content-Length: 0` if uncommitted), or any custom type declaring `pub fn toResponse(self, ctx) !void`.
- For imperative responses inside multi-branch handlers or `recover`, write directly to `ctx.res` (`ctx.res.json(...)`, `ctx.res.text(...)`, `ctx.res.sendFile(...)`).

---

## 5. Static Files, SSE, WebSocket & Graceful Shutdown

- **Static files** *(development & lightweight local assets)*:
  - Designed for local development and lightweight local assets (intentionally omits ETag / Last-Modified / 304 / Range; put a CDN or reverse proxy such as Nginx or Cloudflare in front of heavy production static traffic).
  - Route helper: `try router.static("/assets", "public");`
  - Dynamic directory: `try wing.static.serveFromDir(ctx, root_dir, raw_rel);`
  - Pre-opened directory handle (avoids per-request `openDir` for hot local roots): `try wing.static.serveFromOpenDir(ctx, state.assets_dir, raw_rel);`
  - Performs percent-decoding, segment-by-segment `.follow_symlinks = false` traversal, rejects dotfiles (`.env`, `.git`), directories, backslashes, and control characters, closes intermediate/root directory FDs **before** `ctx.res.sendFile`, and propagates `error.Canceled` / FD exhaustion errors.
- **SSE**: Call `wing.sse.Stream.start(ctx.req, ctx.res, .{})` (rejects `HEAD`; supports `GET`/`POST`). Format per-event data in stack buffers and wait with `try stream.sleepOrShutdown(...)` (or `stream.shutdownSignal()` in `zio.select`) instead of accumulating into `ctx.arena`.
- **WebSocket**: Validate `ctx.req.header("origin")` to prevent CSWSH, then call `wing.ws.accept(ctx.req, ctx.res, .{})` or `try wing.ws.upgrade(ctx.req, ctx.res, .{})` (when returning `ws.upgrade` errors to `recover`, Wing automatically emits RFC 9110 / RFC 6455 `426` `Upgrade: websocket`, `Connection: Upgrade`, and `Sec-WebSocket-Version: 13` headers alongside your error formatter). WebSocket connections reuse `Server`'s long-lived allocator automatically (override via `.allocator = ...` in `ws.Config` only when needed; never pass `ctx.arena`); classify normal peer disconnects in `readMessage()` loops with `wing.ws.isDisconnectError(err)` while propagating `error.Canceled`.
- **Two-stage graceful shutdown**: Use `server.serveWithSignals(&app, .{ .drain_window = .fromSeconds(5), .shutdown_timeout = .fromSeconds(15) })`. On `SIGINT`/`SIGTERM`, Falcon flips `ctx.req.isDraining()` to `true` (so `/readyz` returns `503`) during `drain_window`, then calls `server.shutdown(shutdown_timeout)` to wake keep-alive, SSE, and WebSocket handlers. See [Falcon's Production Guide](https://github.com/dacheng-zig/falcon/blob/main/docs/guide.md) for Nginx upstream tuning and `falcon.Limits`.

---

## 6. End-to-End Testing

Use `wing.testing.TestClient` (`TestClient.startSimple(gpa, runtime, &app)` or `TestClient.start(client_gpa, server_gpa, runtime, config, &app)`), which pairs `falcon.testing.TestServer` with `std.http.Client` driven through `runtime.io()` and tears down client sockets before stopping `TestServer` so `active_connections == 0` always holds. Production builds that do not reference `wing.testing` pay zero compile or binary cost.

Enable `debug_cancel` in your integration test root file to catch swallowed cancellations:

```zig
pub const zio_options: zio.Options = .{
    .debug_cancel = true,
};
```
