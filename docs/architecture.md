# Wing Architecture & Internals

> **Audience:** Maintainers, contributors, and engineers auditing Wing's module boundaries, routing table, comptime middleware pipeline, error/timeout contracts, and zero-allocation hot path.
> **Applies to:** Wing `0.3.0+` (Falcon `0.7.0`, Zig `0.17.0+`, `lalinsky/zio v0.20.1`).

---

## 1. Strict Acyclic Layered Topology (L6 → L1)

Wing enforces a strict top-down acyclic module DAG with **zero lateral same-layer imports** and **zero references to `talon`**:

- **Root facade (`src/wing.zig`)**: Exports `version` (from `wing_build_options`), re-exports `falcon`, `zio`, `http`, `sse`, `ws`, core framework types (`OptionOverride`, `RouteOptions`, `RouteValidationMismatch`, etc.), and submodules (`extract`, `respond`, `middleware`, `static`, `cookie`, `testing`), while hiding internal engine modules (`percent`, `scalar`, `RouteTable`, `pipeline`).
- **L1 (zero internal back-references)**: `percent.zig`, `scalar.zig`, `cookie.zig`.
- **L2 (non-generic core)**: `RouteTable.zig` (file-as-struct), `pipeline.zig`.
- **L3**: `context.zig` (`Context(State)`).
- **L4**: `binding.zig`, `extract.zig` (+ pure `extract/multipart.zig`), `respond.zig`, `static.zig` (imports only L1 `percent.zig` and L3 `context.zig`).
- **L5**: `router.zig`, `middleware.zig` + `middleware/{request_id,logger,cors,recover}.zig`.
- **L6**: `app.zig` (`App(State, Middlewares)`, `initApp`, `defaultApp`, per-route `timeout`).

```mermaid
flowchart TD
    Root["wing.zig (Root Facade)<br/>version / falcon / zio / http / sse / ws<br/>App / Router / Context / extract / respond / middleware / static / cookie"]

    Root --> App["L6: app.zig<br/>Single middleware tuple -> RouteTerminal -> RouteOptions / timeout -> executeEndpoint"]
    App --> Router["L5: router.zig<br/>Router(State) / scope / scopeWith / nest / merge / validate / fallback"]
    App --> Mw["L5: middleware.zig<br/>request_id / logger / cors / recover"]

    Router --> Binding["L4: binding.zig<br/>Comptime handler thunk + requiredPathParams"]
    Router --> Static["L4: static.zig<br/>Safe sendFile / follow_symlinks=false / O(1) MIME"]
    Root --> Extract["L4: extract.zig<br/>Path / Query / Headers / Json / Form / Bytes / Multipart (pure multipart.zig)"]
    Root --> Respond["L4: respond.zig<br/>Json / Created / Text / Html / Bytes / Empty / Redirect"]

    App --> Ctx["L3: context.zig<br/>Context(State) + optional State.Locals + ctx.res direct target"]
    Binding --> Ctx
    Static --> Ctx
    Router --> Ctx

    App --> RT["L2: RouteTable.zig (file-as-struct)<br/>[8]Node method tries + O(1) static_routes + arena-backed nest/merge"]
    App --> Pipe["L2: pipeline.zig<br/>Zero-vtable comptime Chain / makeGroupLayer"]
    Router --> RT
    Router --> Pipe
    Ctx --> RT
    Binding --> RT
    Mw --> RT

    Ctx --> Cookie["L1: cookie.zig<br/>RFC 6265bis serialize & zero-copy lookup"]
    Ctx --> Percent["L1: percent.zig"]
    Extract --> Percent
    Extract --> Scalar["L1: scalar.zig<br/>Built-in scalars + fromScalar hook"]
    Static --> Percent
```

### File Naming Convention

Matching Zig `0.17` and Falcon conventions:
- Files with top-level struct fields (`const T = @This();`) use `TitleCase.zig`: `RouteTable.zig`, `TestClient.zig`, `CountingAllocator.zig`.
- Namespace modules without top-level fields use `snake_case.zig`: `wing.zig`, `app.zig`, `router.zig`, `context.zig`, `pipeline.zig`, etc.

---

## 2. Core Subsystems

### `RouteTable` (Non-Generic Segment Trie, L2)

- Fixed `[8]Node` table indexed by routable standard HTTP methods (`.connect` is rejected by Falcon at the protocol layer; extension `.other` methods return unmatched), paired with `registered_methods` and `has_dynamic` bitmasks.
- Lightweight `static_routes` `StringHashMapUnmanaged` gives O(1) lookup for static paths and O(1) 404 short-circuiting on static-only methods.
- Dynamic tries use single-cache-line `Node` entries, sorted contiguous `StaticChild` slices (linear length/first-byte filter for `<= 8`, binary search for `> 8`), iterative static-prefix descent without recursion, and bounded backtracking for `:param` and `*wildcard`.
- All route strings, nodes, and slices live in one internal `std.heap.ArenaAllocator` owned by `RouteTable`; `addSlot` builds detached chains before committing and `nestWith` pre-validates, deduplicates cloned `GroupLayer.data`, and rolls back via an undo log on OOM so failures never corrupt either table.

### Comptime Pipeline & Handler Binding (`pipeline.zig`, `binding.zig`)

- `pipeline.Chain(Ctx, Middlewares)` unrolls the entire middleware tuple at comptime with zero vtables and zero heap allocation; `App` enforces `pipeline.hasErrorBoundary(Middlewares)` at comptime on every non-empty tuple.
- `Router(State).scope` / `scopeWith` return a non-generic `Router(State).Group` handle backed by `pipeline.makeGroupLayer`, fusing each scope's middleware tuple (stateless or runtime-initialized stateful values such as `Cors`) into a single `RouteTable.GroupLayer` owned by `RouteTable`'s arena (cloning stateful payloads across `nest`/`merge`).
- `binding.bindWithDefaultStatus` validates handler signatures at comptime (optional `*Ctx` first, any head extractors, at most one trailing body extractor, valid return responder) and emits a single `RouteTable.Handler` thunk.
- `binding.requiredPathParams` extracts comptime-known `extract.Path(T)` field names so `Router.validate()` catches route-to-handler parameter mismatches at startup with zero runtime cost (`Router.fallback` rejects required path params at comptime).

### Error Boundary & Per-Route Timeout (`recover.zig`, `app.zig`)

- **Engine error pass-through**: `extract.zig`, `static.zig`, and `middleware/recover.zig` never swallow `falcon.isEngineError(ctx.req, ctx.res, err) == true` or `error.Canceled`, preserving Falcon's `408`/`400`/peer-reset classification, connection close policy, and server metrics.
- **Outer header preservation & commit safety**: `recover.run` captures a zero-allocation `falcon.Response.HeaderMark` (`ctx.res.headerMark()`) before calling `next.call(ctx)`. On uncommitted application errors, `ctx.res.rollbackHeadersUncommitted(mark)` restores outer headers and uncommitted status in O(1) with zero heap allocations regardless of outer header count, applies `413 disableKeepAlive`, `405 Allow`, and `426 Upgrade`/`Connection: Upgrade`/`Sec-WebSocket-Version: 13`, guarantees a response is committed (falling back to `defaultErrorHandler` if a custom handler forgets to commit), and finishes streaming before outer `logger` runs.
- **Cooperative per-route timeout (`app.zig` + `recover.zig` + `context.zig`)**: Invoked natively by `App` only when `RouteOptions.resolvedTimeout() != null` (zero timer cost otherwise; `.{ .value = .zero }` rejected at registration, `.none` clears inherited scope timeouts). Arms `zio.AutoCancel` in `ctx.internal.route_timeout` and shares one single `ctx.internal.claimRouteTimeout(...)` state machine across `App.runWithTimeout` and `middleware.recover` so both per-scope and global `recover` claim route timeouts, recognize `error.Canceled` / `ReadFailed(Canceled)`, abort on broken `100 Continue`, preserve external `Server.shutdown()` cancellation priority, and shield the final error reply under `ShieldGuard` (`writeTimeout <= 2s` + `zio.beginShield()`). `ctx.res.finishStreaming()` runs inside `executeEndpoint` so streaming completion is covered by both `timeout` and `logger`.

---

## 3. Memory Model, FD Budget & Zero-Allocation Hot Path

- **Single response header source**: Wing does not mirror or buffer headers on `Context`. All header writes target `*falcon.Response` (`ctx.res`), backed by Falcon's `<= 32 KiB` pooled `ConnSlab` (`16 KiB` read + `8 KiB` write + `6 KiB` `scratch` arena with heap fallback).
- **Zero-allocation steady state**:
  - `extract.Path` and `extract.Query` decode scalar values into a `64 B` stack buffer (zero arena allocation).
  - `extract.Json` / `Form` / `Bytes` call `falcon.Request.readBody`, borrowing buffered fixed-length payloads (`<= 15 KiB`) directly from `ConnSlab.read_buf`.
  - `respond.Json` / `Created` delegate to `falcon.Response.jsonWith`, which serializes into `req.arena`'s `6 KiB` scratch buffer and rewinds immediately on `deinit()`.
  - `cookie.appendToResponse` formats `<= 512 B` `Set-Cookie` headers on the stack (and rewinds `ConnSlab.scratch` immediately via `defer deinit()` on fallback); `middleware.request_id` uses a process-seeded bijective worker prefix + thread-local monotonic counter with branchless hex formatting (zero cross-core atomic contention, zero cross-pod collisions).
  - `Context(State)` places all hot request/response fields within the first `128 B` (2 cache lines, enforced at comptime) and moves the `520 B` `PathParams` buffer to the tail so static routes avoid touching cold cache lines.
- **Memory & FD budgeting**:
  - Per active connection: Falcon `ConnSlab <= 32 KiB` + Release coroutine initial stack `64 KiB` (`512 KiB` max) ≈ `96 KiB` resident baseline (excluding kernel socket buffers and arena overflow).
  - `RLIMIT_NOFILE` must cover the sum of per-listener `max_connections` (default `10,000` each) + concurrent static file transfers (`static` closes directory FDs before `sendFile`, so each active transfer holds only 1 FD) + headroom (`>= 256`).

---

## 4. Key Design Decisions & Trade-Offs

| Decision | Chosen Design | Rejected Alternative & Why |
| --- | --- | --- |
| Response abstraction | Target `*falcon.Response` (`ctx.res`) directly + one-way commit discipline | *Wrapping `Response` or buffering `ctx.extra_headers`* duplicates Falcon's header storage, breaks streaming/SSE/WS passthrough, and risks post-commit mutation bugs. |
| Error boundary placement | Explicit first-class `middleware.recover` in the single middleware tuple (comptime-checked) | *Implicit built-in recovery* hides whether `Cors`/`logger`/`request_id` wrap errors and prevents per-scope error formats (HTML vs JSON). |
| Per-request typed storage | Optional comptime `State.Locals` struct (0 bytes when omitted) | *Type-erased runtime `Extensions` map* adds hashing, pointer-casting, and per-request allocation overhead when the application owns all middlewares. |
| Route metadata | Single-generic `Router(State)` + `forEachRoute` introspection | *Second generic `RouteMeta` axis* doubles monomorphization across `Router`/`Context`/`App` when external wrappers (`wing-openapi`) can attach metadata cleanly. |
| Compression / Session / RateLimit | Companion ecosystem packages outside core | Bundling Zig `flate.Compress` (~224 KiB per instance) or session stores into core bloats memory budgets for API services behind reverse proxies. |

---

## 5. Verification

All test suites run with `pub const zio_options: zio.Options = .{ .debug_cancel = true };` and `std.heap.SafeAllocator` leak assertions:

```bash
# Formatting & static checks
zig fmt --check build.zig build.zig.zon src tests examples
zig build check --summary all

# Full test suites (unit + OOM + fuzz corpus + integration + steady-state zero-alloc gate)
zig build test --summary all
zig build test -Doptimize=safe --summary all
zig build test -Doptimize=fast --summary all

# Acyclic boundary checks
! grep -rn '@import("talon")' src/ tests/ examples/
! grep -rn '@import(".*\(RouteTable\|pipeline\|context\|binding\|extract\|respond\|static\|router\|middleware\|app\)' \
    src/percent.zig src/scalar.zig src/cookie.zig
! grep -rn '@import("extract\.zig")' src/static.zig
```
