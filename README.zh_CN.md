# Wing

[English](README.md) | [简体中文](README.zh_CN.md)

[![Zig 0.17.0+](https://img.shields.io/badge/Zig-0.17.0%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![falcon 0.7.0](https://img.shields.io/badge/falcon-0.7.0-0ea5e9)](https://github.com/dacheng-zig/falcon)
[![zio v0.20.1](https://img.shields.io/badge/zio-v0.20.1-2563eb)](https://github.com/lalinsky/zio)
[![License: MIT](https://img.shields.io/badge/License-MIT-10b981.svg)](LICENSE)

面向 **Zig 0.17+** 的**显式、编译期绑定 Web 框架**，直接构建于 [`falcon`](https://github.com/dacheng-zig/falcon)（`0.7.0`）与 [`lalinsky/zio`](https://github.com/lalinsky/zio)（`v0.20.1`）之上，零系统 C 依赖。

Wing 在 `*falcon.Request` 与 `*falcon.Response` 之上提供单泛型 `Router(State)` 与 `Context(State)`、编译期 handler 绑定、类型化提取器与响应器、单一元组零虚表中间件管线、安全静态文件服务与 RFC 6265bis Cookie 组件，坚持**显式所有权、零误吞引擎错误与稳态零堆分配热路径**。

> **`dacheng-zig` Web 生态定位**：`zio`（协程运行时）→ [`falcon`](https://github.com/dacheng-zig/falcon)（HTTP/1.1 + SSE + WebSocket 引擎）→ **`wing`**（Web 框架）/ [`wing-app`](https://github.com/dacheng-zig/wing-app)（服务脚手架），配套 [`kite`](https://github.com/dacheng-zig/kite)（HTTP 客户端）与 [`swoop`](https://github.com/dacheng-zig/swoop)（压测框架）。
> 构建完整 REST / Web 业务服务时优先使用 **Wing**；需要极简 HTTP/WS 服务或自定义协议时**直接使用 Falcon**。

---

## 为什么选择 Wing？

- **编译期绑定与启动期校验**：handler 按需声明参数（可选首参 `*wing.Context(State)`、任意数量头部提取器 `Path`/`Query`/`Headers`、至多一个末尾正文提取器 `Json`/`JsonWith`/`Form`/`Bytes`/`Multipart`/`MultipartWith`）与声明式响应器（`Json`/`Created`/`Text`/`Html`/`Bytes`/`Empty`/`Redirect`）。`App.init` 在启动期校验所有 `extract.Path(T)` 必填路径参数。
- **单一元组零虚表中间件管线**：`wing.initApp(&router, &state, .{ ... })` 按声明顺序在编译期静态内联无状态与有状态中间件。错误恢复（`wing.middleware.recover` / `recover_default`）是一等公民可组合中间件，编译期强制显式摆放，自动保留外层响应头（`request_id`、`logger`、`Cors`），并原样透传 `falcon.isEngineError(...)`。
- **稳态零堆分配热路径**：由自动化 `CountingAllocator` 回归门禁（`tests/zero_alloc.zig`）持续守护，覆盖 `GET`（`Path` + `Query` + `Set-Cookie` + `Cors` + `Json`）、`2 KiB` `POST` JSON（经 `falcon.Request.readBody` 零拷贝借用）、CORS 预检以及自定义 JSON `404`/`405`/`400`/`429` 响应，服务端 `gpa` 稳态新增 `0` 次分配。
- **原生 Zig 显式设计**：以 `*falcon.Response`（`ctx.res`）作为唯一响应头来源；显式 `AppState` 与可选编译期 `State.Locals`（未声明时 0 字节）；原生执行单路由/分组 `RouteOptions`（`max_body_bytes` 在 `100 Continue` 之前生效，配合协作式 `timeout`）；基于 `sendFile` 的安全 `static`；直通 `wing.sse` 与 `wing.ws`。

---

## 快速开始

### 环境要求

- **Zig `0.17.0+`**（`minimum_zig_version = "0.17.0"`）
- **零系统 C 依赖**（基于 `falcon 0.7.0` 与 `lalinsky/zio v0.20.1`）

### 1. 在项目中引入 `zio`、`falcon` 与 `wing`

```bash
zig fetch --save https://github.com/lalinsky/zio/archive/refs/tags/v0.20.1.tar.gz
zig fetch --save git+https://github.com/dacheng-zig/falcon#0.7.0
zig fetch --save git+https://github.com/dacheng-zig/wing#0.3.0
```

在 `build.zig` 中显式接入模块：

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

> **共享 `zio` 约定**：各方对齐 `zio v0.20.1`，且调用 `b.dependency(...)` 时仅传 `{ .target = target, .optimize = optimize }`，Zig 构建缓存会自动去重为同一份 `zio` 与 `falcon` 模块实例。`zio` 编译期选项统一在应用根源文件中通过 `pub const zio_options: zio.Options = .{ .scheduling = .pinned };` 声明。

### 2. 最小服务示例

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

## 常见用法

### 显式状态、路由分组、`RouteOptions` 与中间件管线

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

### SSE 与 WebSocket（直通 Falcon 0.7）

```zig
fn events(ctx: *Ctx) !void {
    var stream = try wing.sse.Stream.start(ctx.req, ctx.res, .{});
    try stream.send(.{ .event = "tick", .data = "hello" });
    try stream.close();
}

fn wsEcho(ctx: *Ctx) !void {
    // 升级前按需校验 `Origin`；`ws.accept` 默认复用 Falcon Server 的长生命周期分配器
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

## 默认配置、平台与边界

- **开箱即用的安全默认上限**：`extract.Json` / `extract.Form` 默认上限 `1 MiB`，`extract.Bytes` 为 `4 MiB`，`extract.Multipart` 为 `4 MiB` / `128` parts / `4 KiB` part 头（设置 `RouteOptions.max_body_bytes` 时优先遵循，并始终受 `falcon.Limits.max_body_bytes` 封顶）。`static` 定位为本地开发与轻量静态资源服务（高流量生产静态资源建议前置 CDN 或反向代理），拒绝路径穿越、点文件（`.env`、`.git`）、目录、控制字符与符号链接逃逸（`.follow_symlinks = false`），且在 `sendFile` 前释放目录 FD。
- **平台支持**：在 Linux 与 macOS 持续测试，支持交叉编译 Windows（`x86_64-windows`）。
- **非目标（保持核心精简）**：
  - **动态压缩、Session、限流、缓存、OpenAPI**：以外围生态包形式演进（`wing-compress`、`wing-session`、`wing-ratelimit`、`wing-cache`、`wing-openapi`），避免将重型状态机引入核心。
  - **内建 TLS / HTTP/2 / HTTP/3**：继承自 Falcon，面向反向代理（Nginx / Envoy / Cloudflare / L4 LB）后置部署。
- **版本约定**：遵循 [Semantic Versioning](https://semver.org/)（`0.x` 次版本可能包含公开 API 精简调整）。

---

## 示例与文档

### 可运行示例

| 示例 | 运行命令 | 核心内容 |
| --- | --- | --- |
| [examples/hello.zig](examples/hello.zig) | `zig build run-hello` | 最小服务、`Router(void)`、`extract.Path`、`respond.Json`、`defaultApp`、`serveWithSignals` |
| [examples/demo.zig](examples/demo.zig) | `zig build run-demo` | 全功能演示：`Router(State)`、`nest`/`merge`/`scope`、`RouteOptions`、Cookie、Multipart、`static`、SSE、WebSocket、`/readyz` 摘流 |

### 文档导航

| 文档 | 适用读者 |
| --- | --- |
| [应用与生产使用指南（English）](docs/guide.md) | 业务与生产开发者：路由分组、中间件管线、`recover`、`State.Locals`、提取器生命周期、静态文件、SSE/WS、端到端测试 |
| [架构与内部实现（English）](docs/architecture.md) | 维护者与深度评审者：严格 L6→L1 无环拓扑、`RouteTable`、稳态零分配、取消/超时契约 |

---

## 开发与测试命令

```bash
zig build check                                  # 快速语义检查，不生成二进制产物
zig build fmt                                    # 格式化全部 Zig 与 ZON 源码
zig build test --summary all                     # 运行单元测试（含 OOM/fuzz）、端到端集成测试与零分配门禁
zig build test -Doptimize=safe --summary all     # 在 ReleaseSafe 下运行全量测试
```

---

## 致谢与许可证

直接构建于 [`falcon`](https://github.com/dacheng-zig/falcon) 与 [`lalinsky/zio`](https://github.com/lalinsky/zio) 之上。

MIT — Copyright (c) 2026 Dacheng Gao. 详见 [LICENSE](LICENSE)。
