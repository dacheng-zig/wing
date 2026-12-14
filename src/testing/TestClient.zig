//! Public integration test client (`wing.testing.TestClient`) combining
//! `falcon.testing.TestServer` with `std.http.Client` driven through `zio.Runtime.io()`.

const std = @import("std");
const zio = @import("zio");
const falcon = @import("falcon");

const TestClient = @This();

pub const RequestOptions = struct {
    headers: []const falcon.http.Header = &.{},
    body: []const u8 = "",
    content_type: ?[]const u8 = null,
    chunked: bool = false,
};

pub const Response = struct {
    gpa: std.mem.Allocator,
    raw_head: []u8,
    status: falcon.http.Status,
    headers: []falcon.http.Header,
    body: []u8,

    pub fn deinit(self: *Response) void {
        self.gpa.free(self.body);
        self.gpa.free(self.headers);
        self.gpa.free(self.raw_head);
        self.* = undefined;
    }

    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        return falcon.http.getHeader(self.headers, name);
    }

    pub fn headerValues(self: *const Response, name: []const u8) falcon.http.HeaderValueIter {
        return falcon.http.headerValues(self.headers, name);
    }

    pub fn json(self: *const Response, comptime T: type, allocator: std.mem.Allocator) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, allocator, self.body, .{});
    }
};

client_gpa: std.mem.Allocator,
test_server: falcon.testing.TestServer,
http: std.http.Client,

pub fn start(
    client_gpa: std.mem.Allocator,
    server_gpa: std.mem.Allocator,
    runtime: *zio.Runtime,
    config: falcon.Server.Config,
    handler: anytype,
) !TestClient {
    const ts = try falcon.testing.TestServer.start(server_gpa, runtime, config, handler);
    return .{
        .client_gpa = client_gpa,
        .test_server = ts,
        .http = .{
            .allocator = client_gpa,
            .io = runtime.io(),
        },
    };
}

pub fn startSimple(
    gpa: std.mem.Allocator,
    runtime: *zio.Runtime,
    handler: anytype,
) !TestClient {
    return start(gpa, gpa, runtime, .{}, handler);
}

/// Closes all pooled client sockets BEFORE shutting down `TestServer` so
/// `TestServer.deinit()`'s `active_connections == 0` assertion always holds.
pub fn deinit(self: *TestClient) void {
    self.http.deinit();
    self.test_server.deinit();
}

/// Closes idle keep-alive sockets in the client pool without stopping the server.
pub fn closeConn(self: *TestClient) void {
    const prev_size = self.http.connection_pool.free_size;
    self.http.connection_pool.resize(self.http.io, 0) catch {};
    self.http.connection_pool.resize(self.http.io, prev_size) catch {};
}

pub fn server(self: *TestClient) *falcon.Server {
    return self.test_server.server();
}

pub fn openRawStream(self: *const TestClient) !zio.net.Stream {
    return self.test_server.connect();
}

// ── Convenience request methods ──────────────────────────────────────────

pub fn get(self: *TestClient, target: []const u8) !Response {
    return self.request(.GET, target, .{});
}

pub fn head(self: *TestClient, target: []const u8) !Response {
    return self.request(.HEAD, target, .{});
}

pub fn post(self: *TestClient, target: []const u8, body: []const u8, content_type: ?[]const u8) !Response {
    return self.request(.POST, target, .{ .body = body, .content_type = content_type });
}

pub fn put(self: *TestClient, target: []const u8, body: []const u8, content_type: ?[]const u8) !Response {
    return self.request(.PUT, target, .{ .body = body, .content_type = content_type });
}

pub fn patch(self: *TestClient, target: []const u8, body: []const u8, content_type: ?[]const u8) !Response {
    return self.request(.PATCH, target, .{ .body = body, .content_type = content_type });
}

pub fn delete(self: *TestClient, target: []const u8) !Response {
    return self.request(.DELETE, target, .{});
}

pub fn options(self: *TestClient, target: []const u8, headers: []const falcon.http.Header) !Response {
    return self.request(.OPTIONS, target, .{ .headers = headers });
}

pub fn postJson(self: *TestClient, target: []const u8, value: anytype) !Response {
    return self.requestJson(.POST, target, value, .{});
}

pub fn requestJson(
    self: *TestClient,
    method: std.http.Method,
    target: []const u8,
    value: anytype,
    opts: RequestOptions,
) !Response {
    const body = try std.json.Stringify.valueAlloc(self.client_gpa, value, .{});
    defer self.client_gpa.free(body);
    var merged = opts;
    merged.body = body;
    if (merged.content_type == null) merged.content_type = "application/json";
    return self.request(method, target, merged);
}

pub fn request(
    self: *TestClient,
    method: std.http.Method,
    target: []const u8,
    opts: RequestOptions,
) !Response {
    const q_idx = std.mem.findScalar(u8, target, '?');
    const raw_path = if (q_idx) |i| target[0..i] else target;
    const raw_query: ?std.Uri.Component = if (q_idx) |i| .{ .percent_encoded = target[i + 1 ..] } else null;
    const uri: std.Uri = .{
        .scheme = "http",
        .host = .{ .raw = "127.0.0.1" },
        .port = self.test_server.port(),
        .path = .{ .percent_encoded = raw_path },
        .query = raw_query,
    };

    var req = try self.http.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .accept_encoding = .omit,
            .content_type = if (opts.content_type) |ct| .{ .override = ct } else .omit,
        },
        .extra_headers = opts.headers,
    });
    defer req.deinit();

    const needs_zero_cl = opts.body.len == 0 and (method == .POST or method == .PUT or method == .PATCH);
    if (opts.chunked) {
        req.transfer_encoding = .chunked;
        var bw = try req.sendBodyUnflushed(&.{});
        if (opts.body.len > 0) try bw.writer.writeAll(opts.body);
        try bw.end();
        try req.connection.?.flush();
    } else if (opts.body.len > 0 or needs_zero_cl) {
        req.transfer_encoding = .{ .content_length = opts.body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        if (opts.body.len > 0) try bw.writer.writeAll(opts.body);
        try bw.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var res = try req.receiveHead(&.{});
    const status = res.head.status;

    const raw_head = try self.client_gpa.dupe(u8, res.head.bytes);
    errdefer self.client_gpa.free(raw_head);

    var hdrs: std.ArrayList(falcon.http.Header) = .empty;
    errdefer hdrs.deinit(self.client_gpa);
    var it = std.http.HeaderIterator.init(raw_head);
    while (it.next()) |h| {
        try hdrs.append(self.client_gpa, .{ .name = h.name, .value = h.value });
    }
    const owned_headers = try hdrs.toOwnedSlice(self.client_gpa);
    errdefer self.client_gpa.free(owned_headers);

    const no_body = method == .HEAD or status == .no_content or status == .not_modified or status == .switching_protocols;
    const body: []u8 = if (no_body) blk: {
        req.reader.state = .ready;
        break :blk try self.client_gpa.alloc(u8, 0);
    } else blk: {
        var transfer_buf: [4096]u8 = undefined;
        const reader = res.reader(&transfer_buf);
        break :blk try reader.allocRemaining(self.client_gpa, .unlimited);
    };

    return .{
        .gpa = self.client_gpa,
        .raw_head = raw_head,
        .status = status,
        .headers = owned_headers,
        .body = body,
    };
}
