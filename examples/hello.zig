//! Minimal Wing + Falcon HTTP/1.1 server.
//!
//! Run:  zig build run-hello
//! Try:  curl http://127.0.0.1:8080/
//!       curl http://127.0.0.1:8080/users/42

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");
const wing = @import("wing");

const User = struct {
    id: u64,
    name: []const u8,
};

fn home() []const u8 {
    return "Hello from Wing on Falcon!\n";
}

fn getUser(path: wing.extract.Path(struct { id: u64 })) wing.respond.Json(User) {
    return .{ .value = .{ .id = path.value.id, .name = "ada" } };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const runtime = try zio.Runtime.init(
        gpa,
        falcon.defaultRuntimeOptions(.exact(1)),
    );
    defer runtime.deinit();

    var router = wing.Router(void).init(gpa);
    defer router.deinit();
    try router.get("/", home);
    try router.get("/users/:id", getUser);

    // init simple app without `state` and `middlewares`
    var app = try wing.initApp(&router, {}, .{});

    var server = falcon.Server.init(gpa, runtime, .{});
    defer server.deinit();

    _ = try server.listen("127.0.0.1", 8080);
    std.log.info("listening on http://127.0.0.1:8080", .{});

    try server.serveWithSignals(&app, .{ .shutdown_timeout = .fromSeconds(10) });
}
