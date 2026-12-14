//! Wing: explicit, compile-time-bound Zig web framework built directly on `falcon`.
//!
//! Public facade re-exporting `falcon` (HTTP/SSE/WS) and `zio` alongside `wing`'s
//! single-stage pipeline `App` (`initApp`/`defaultApp`), single-generic `Router(State)` & `Context(State)`,
//! compile-time extractors & responders, core middlewares, cookies, and static file serving.

const std = @import("std");
const build_options = @import("wing_build_options");

/// Semantic version string from `build.zig.zon`.
pub const version = build_options.version;

// Re-exported underlying protocol engine and async runtime namespaces
pub const falcon = @import("falcon");
pub const zio = @import("zio");
pub const http = falcon.http;
pub const sse = falcon.sse;
pub const ws = falcon.ws;

// Core framework types
pub const App = app_mod.App;
pub const initApp = app_mod.initApp;
pub const defaultApp = app_mod.defaultApp;
pub const defaultErrorStatus = recover_mod.defaultErrorStatus;
pub const defaultErrorHandler = recover_mod.defaultErrorHandler;
pub const Router = router_mod.Router;
pub const RouteError = router_mod.RouteError;
pub const RouteInfo = router_mod.RouteInfo;
pub const RouteValidationError = router_mod.ValidationError;
pub const RouteValidationMismatch = router_mod.ValidationMismatch;
pub const Context = context_mod.Context;
pub const ExtractDetail = context_mod.ExtractDetail;
pub const ExtractSource = context_mod.ExtractSource;
pub const Endpoint = RouteTable.Endpoint;
pub const OptionOverride = RouteTable.OptionOverride;
pub const RouteOptions = RouteTable.RouteOptions;
pub const PathParams = RouteTable.PathParams;

// Submodules & helpers
pub const extract = @import("extract.zig");
pub const respond = @import("respond.zig");
pub const middleware = @import("middleware.zig");
pub const static = @import("static.zig");
pub const cookie = @import("cookie.zig");
pub const testing = struct {
    pub const TestClient = @import("testing/TestClient.zig");
};

// Internal modules referenced for unit test discovery
const percent = @import("percent.zig");
const scalar = @import("scalar.zig");
const RouteTable = @import("RouteTable.zig");
const pipeline = @import("pipeline.zig");
const context_mod = @import("context.zig");
const binding = @import("binding.zig");
const router_mod = @import("router.zig");
const recover_mod = @import("middleware/recover.zig");
const app_mod = @import("app.zig");

test "wing module boots" {
    try std.testing.expectEqualStrings("wing", build_options.name);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(percent);
    std.testing.refAllDecls(scalar);
    std.testing.refAllDecls(cookie);
    std.testing.refAllDecls(RouteTable);
    std.testing.refAllDecls(pipeline);
    std.testing.refAllDecls(context_mod);
    std.testing.refAllDecls(binding);
    std.testing.refAllDecls(extract);
    std.testing.refAllDecls(respond);
    std.testing.refAllDecls(static);
    std.testing.refAllDecls(router_mod);
    std.testing.refAllDecls(middleware);
    std.testing.refAllDecls(app_mod);
    std.testing.refAllDecls(testing);
    std.testing.refAllDecls(testing.TestClient);
}
