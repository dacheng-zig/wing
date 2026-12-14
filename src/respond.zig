//! Responders: value types returned by handlers and converted via `toResponse(ctx)` (L4).
//!
//! Declarative return-value responders directly targeting `*falcon.Response` (`ctx.res`):
//! - `Json(T)` and `Created(T)` delegate directly to `falcon.Response.jsonWith`
//!   (`std.Io.Writer.Allocating` backed by `req.arena`'s `6 KiB` scratch buffer with
//!   automatic heap spill, exact `Content-Length`, RFC 8259 `application/json`).
//! - `Text`, `Html`, `Bytes`, `Empty`, `Redirect`.
//! - `Json(T)`, `Text`, `Html`, and `Bytes` leave `status = null` by default so they
//!   automatically inherit `ctx.res.status() orelse default_status` (`200 OK` on normal
//!   routes, `404 Not Found` inside `Router.fallback`), while honoring explicit `.status`.
//! - For imperative responses inside multi-branch handlers or `wing.middleware.recover`
//!   handlers, call `ctx.res.json(status, val)` / `ctx.res.jsonWith(...)` / `ctx.res.text(...)`
//!   directly on `*falcon.Response`; for local files, keep OS ownership explicit with
//!   `defer file.close(ctx.io); try ctx.res.sendFile(...)`.

const std = @import("std");
const falcon = @import("falcon");

/// Comptime responder classification exposed via `pub const wing_meta: Meta` on every
/// built-in responder (`Json`, `Created`, `Text`, `Html`, `Bytes`, `Empty`, `Redirect`)
/// for zero-coupling introspection (e.g. `wing-openapi`).
pub const Meta = struct {
    pub const Kind = enum {
        json,
        text,
        html,
        bytes,
        empty,
        redirect,
    };

    kind: Kind,
    Payload: type = void,
    default_status: falcon.http.Status = .ok,
};

fn resolveStatus(
    explicit: ?falcon.http.Status,
    res: anytype,
    default_status: falcon.http.Status,
) falcon.http.Status {
    if (explicit) |s| return s;
    const ResT = @TypeOf(res.*);
    if (@hasDecl(ResT, "status")) {
        if (res.status()) |s| return s;
    }
    return default_status;
}

/// Serializes `value` as JSON with `status`, `ctx.res.status()`, or the route default
/// (`200 OK` on normal routes, `404 Not Found` inside `Router.fallback`).
pub fn Json(comptime T: type) type {
    return struct {
        pub const wing_meta: Meta = .{ .kind = .json, .Payload = T, .default_status = .ok };

        value: T,
        status: ?falcon.http.Status = null,
        options: std.json.Stringify.Options = .{},

        pub fn toResponse(self: @This(), ctx: anytype) !void {
            return self.toResponseWithDefault(ctx, .ok);
        }

        pub fn toResponseWithDefault(self: @This(), ctx: anytype, default_status: falcon.http.Status) !void {
            try ctx.res.jsonWith(resolveStatus(self.status, ctx.res, default_status), self.value, self.options);
        }
    };
}

/// `201 Created` with a JSON body and optional `Location` header.
pub fn Created(comptime T: type) type {
    return struct {
        pub const wing_meta: Meta = .{ .kind = .json, .Payload = T, .default_status = .created };

        value: T,
        location: []const u8 = "",
        options: std.json.Stringify.Options = .{},

        pub fn toResponse(self: @This(), ctx: anytype) !void {
            if (self.location.len > 0) {
                try ctx.res.setHeader("Location", self.location);
            }
            try ctx.res.jsonWith(.created, self.value, self.options);
        }
    };
}

/// UTF-8 plain text response (`text/plain; charset=utf-8`), defaulting to the route default status
/// (`200 OK`, or `404 Not Found` inside `Router.fallback`) unless `.status` is set.
pub const Text = struct {
    pub const wing_meta: Meta = .{ .kind = .text, .Payload = []const u8, .default_status = .ok };

    body: []const u8,
    status: ?falcon.http.Status = null,

    pub fn toResponse(self: Text, ctx: anytype) !void {
        return self.toResponseWithDefault(ctx, .ok);
    }

    pub fn toResponseWithDefault(self: Text, ctx: anytype, default_status: falcon.http.Status) !void {
        try ctx.res.text(resolveStatus(self.status, ctx.res, default_status), self.body);
    }
};

/// UTF-8 HTML response (`text/html; charset=utf-8`), defaulting to the route default status
/// (`200 OK`, or `404 Not Found` inside `Router.fallback`) unless `.status` is set.
pub const Html = struct {
    pub const wing_meta: Meta = .{ .kind = .html, .Payload = []const u8, .default_status = .ok };

    body: []const u8,
    status: ?falcon.http.Status = null,

    pub fn toResponse(self: Html, ctx: anytype) !void {
        return self.toResponseWithDefault(ctx, .ok);
    }

    pub fn toResponseWithDefault(self: Html, ctx: anytype, default_status: falcon.http.Status) !void {
        try ctx.res.send(resolveStatus(self.status, ctx.res, default_status), "text/html; charset=utf-8", self.body);
    }
};

/// Raw byte slice response (defaults to `application/octet-stream` and route default status).
pub const Bytes = struct {
    pub const wing_meta: Meta = .{ .kind = .bytes, .Payload = []const u8, .default_status = .ok };

    body: []const u8,
    content_type: []const u8 = "application/octet-stream",
    status: ?falcon.http.Status = null,

    pub fn toResponse(self: Bytes, ctx: anytype) !void {
        return self.toResponseWithDefault(ctx, .ok);
    }

    pub fn toResponseWithDefault(self: Bytes, ctx: anytype, default_status: falcon.http.Status) !void {
        try ctx.res.send(resolveStatus(self.status, ctx.res, default_status), self.content_type, self.body);
    }
};

/// Bodyless response (defaults to `204 No Content`).
pub const Empty = struct {
    pub const wing_meta: Meta = .{ .kind = .empty, .Payload = void, .default_status = .no_content };

    status: falcon.http.Status = .no_content,

    pub fn toResponse(self: Empty, ctx: anytype) !void {
        try ctx.res.empty(self.status);
    }
};

/// HTTP redirect response (defaults to `302 Found`).
pub const Redirect = struct {
    pub const wing_meta: Meta = .{ .kind = .redirect, .Payload = void, .default_status = .found };

    location: []const u8,
    status: falcon.http.Status = .found,

    pub fn toResponse(self: Redirect, ctx: anytype) !void {
        try ctx.res.setHeader("Location", self.location);
        try ctx.res.empty(self.status);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

test "respond: delegates Json/Created to res.jsonWith, honors fallback default_status, and exposes wing_meta" {
    const FakeRes = struct {
        code: ?falcon.http.Status = null,
        ct: []const u8 = "",
        body: []const u8 = "",
        location: []const u8 = "",
        buf: [512]u8 = undefined,

        pub fn status(self: *const @This()) ?falcon.http.Status {
            return self.code;
        }
        pub fn send(self: *@This(), code: falcon.http.Status, ct: []const u8, body: []const u8) !void {
            self.code = code;
            self.ct = ct;
            self.body = body;
        }
        pub fn jsonWith(
            self: *@This(),
            code: falcon.http.Status,
            value: anytype,
            options: std.json.Stringify.Options,
        ) !void {
            var w: std.Io.Writer = .fixed(&self.buf);
            var s: std.json.Stringify = .{ .writer = &w, .options = options };
            try s.write(value);
            self.code = code;
            self.ct = "application/json";
            self.body = w.buffered();
        }
        pub fn text(self: *@This(), code: falcon.http.Status, body: []const u8) !void {
            return self.send(code, "text/plain; charset=utf-8", body);
        }
        pub fn empty(self: *@This(), code: falcon.http.Status) !void {
            self.code = code;
            self.body = "";
        }
        pub fn setHeader(self: *@This(), name: []const u8, val: []const u8) !void {
            if (std.ascii.eqlIgnoreCase(name, "location")) self.location = val;
        }
    };
    const FakeCtx = struct {
        res: *FakeRes,
        arena: std.mem.Allocator,
    };

    var res1: FakeRes = .{};
    var ctx1: FakeCtx = .{ .res = &res1, .arena = std.testing.failing_allocator };

    try (Json(struct { ok: bool }){ .value = .{ .ok = true } }).toResponse(&ctx1);
    try std.testing.expectEqual(falcon.http.Status.ok, res1.code.?);
    try std.testing.expectEqualStrings("application/json", res1.ct);
    try std.testing.expectEqualStrings("{\"ok\":true}", res1.body);

    // Fallback default status `.not_found` applies when `.status == null`, while explicit `.status` wins.
    res1.code = null;
    try (Json(struct { msg: []const u8 }){ .value = .{ .msg = "missing" } }).toResponseWithDefault(&ctx1, .not_found);
    try std.testing.expectEqual(falcon.http.Status.not_found, res1.code.?);

    res1.code = null;
    try (Json(struct { msg: []const u8 }){ .value = .{ .msg = "accepted" }, .status = .accepted }).toResponseWithDefault(&ctx1, .not_found);
    try std.testing.expectEqual(falcon.http.Status.accepted, res1.code.?);

    res1.code = null;
    try (Text{ .body = "nope" }).toResponseWithDefault(&ctx1, .not_found);
    try std.testing.expectEqual(falcon.http.Status.not_found, res1.code.?);

    res1.code = null;
    try (Html{ .body = "<h1>404</h1>" }).toResponseWithDefault(&ctx1, .not_found);
    try std.testing.expectEqual(falcon.http.Status.not_found, res1.code.?);

    res1.code = null;
    try (Bytes{ .body = "bin" }).toResponseWithDefault(&ctx1, .not_found);
    try std.testing.expectEqual(falcon.http.Status.not_found, res1.code.?);

    const Partial = struct { id: u32, nick: ?[]const u8 = null };
    res1.code = null;
    try (Json(Partial){
        .value = .{ .id = 5 },
        .options = .{ .emit_null_optional_fields = false },
    }).toResponse(&ctx1);
    try std.testing.expectEqualStrings("{\"id\":5}", res1.body);

    try (Created(Partial){
        .value = .{ .id = 7 },
        .location = "/items/7",
        .options = .{ .emit_null_optional_fields = false },
    }).toResponse(&ctx1);
    try std.testing.expectEqual(falcon.http.Status.created, res1.code.?);
    try std.testing.expectEqualStrings("/items/7", res1.location);
    try std.testing.expectEqualStrings("{\"id\":7}", res1.body);

    res1.code = null;
    try (Text{ .body = "hi" }).toResponse(&ctx1);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", res1.ct);
    res1.code = null;
    try (Html{ .body = "<b>x</b>" }).toResponse(&ctx1);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", res1.ct);
    res1.code = null;
    try (Bytes{ .body = "bin" }).toResponse(&ctx1);
    try std.testing.expectEqualStrings("application/octet-stream", res1.ct);
    try (Empty{}).toResponse(&ctx1);
    try std.testing.expectEqual(falcon.http.Status.no_content, res1.code.?);
    try (Redirect{ .location = "/next" }).toResponse(&ctx1);
    try std.testing.expectEqual(falcon.http.Status.found, res1.code.?);
    try std.testing.expectEqualStrings("/next", res1.location);

    // Comptime `wing_meta` inspection.
    try std.testing.expectEqual(Meta.Kind.json, Json(Partial).wing_meta.kind);
    try std.testing.expectEqual(Partial, Json(Partial).wing_meta.Payload);
    try std.testing.expectEqual(falcon.http.Status.ok, Json(Partial).wing_meta.default_status);
    try std.testing.expectEqual(Meta.Kind.json, Created(Partial).wing_meta.kind);
    try std.testing.expectEqual(falcon.http.Status.created, Created(Partial).wing_meta.default_status);
    try std.testing.expectEqual(Meta.Kind.text, Text.wing_meta.kind);
    try std.testing.expectEqual(Meta.Kind.html, Html.wing_meta.kind);
    try std.testing.expectEqual(Meta.Kind.bytes, Bytes.wing_meta.kind);
    try std.testing.expectEqual(Meta.Kind.empty, Empty.wing_meta.kind);
    try std.testing.expectEqual(falcon.http.Status.no_content, Empty.wing_meta.default_status);
    try std.testing.expectEqual(Meta.Kind.redirect, Redirect.wing_meta.kind);
    try std.testing.expectEqual(falcon.http.Status.found, Redirect.wing_meta.default_status);
}
