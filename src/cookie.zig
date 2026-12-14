//! Cookie component: strongly-typed `Set-Cookie` assembly and zero-copy request
//! `Cookie` reading, grounded in RFC 6265 / 6265bis (L1).
//!
//! Reuses `falcon.http.isToken` and `falcon.http.formatHttpDate` (preserving
//! negative-timestamp clamping to the Unix epoch).

const std = @import("std");
const falcon = @import("falcon");

pub const SameSite = enum { strict, lax, none };

pub const CookieError = error{
    /// Name is empty or contains a non-token byte (CTL, separator, space).
    InvalidCookieName,
    /// Value contains a byte outside the cookie-octet set (space, `"`, `,`,
    /// `;`, `\`, CTL). Encode it first if you need arbitrary bytes.
    InvalidCookieValue,
    /// Path or Domain is empty or contains a non-printable/non-ASCII byte or `;`.
    InvalidCookieAttribute,
    /// `__Host-`/`__Secure-` prefix constraints are not met.
    CookiePrefixViolation,
    /// `SameSite=None` (or `Partitioned`) was set without `Secure`.
    InsecureCookie,
};

/// A `Set-Cookie` directive. Construct with a struct literal; defaults are the
/// modern baseline (session cookie, no attributes).
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    path: ?[]const u8 = null,
    domain: ?[]const u8 = null,
    /// Lifetime in seconds. `null` = session cookie; `<= 0` deletes the cookie now.
    max_age: ?i64 = null,
    /// Absolute expiry as a Unix timestamp; serialized as an IMF-fixdate.
    expires: ?i64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,
    partitioned: bool = false,

    /// A deletion directive for `name`: empty value, already expired. Set
    /// `path`/`domain` to match the cookie you are clearing, or the UA keeps it.
    pub fn removal(name: []const u8) Cookie {
        return .{ .name = name, .value = "", .max_age = 0 };
    }

    /// Checks the RFC 6265bis invariants without writing anything. `serialize`
    /// calls this first, so handlers normally don't need it directly.
    pub fn validate(self: Cookie) CookieError!void {
        if (self.name.len == 0 or !falcon.http.isToken(self.name)) return error.InvalidCookieName;
        if (!isCookieValue(self.value)) return error.InvalidCookieValue;
        if (self.path) |p| if (!isAttrValue(p)) return error.InvalidCookieAttribute;
        if (self.domain) |d| if (!isDomainAttrValue(d)) return error.InvalidCookieAttribute;

        if (self.same_site == .none and !self.secure) return error.InsecureCookie;
        if (self.partitioned and !self.secure) return error.InsecureCookie;

        // RFC 6265bis §5.7: prefix constraints match ASCII case-insensitively.
        if (std.ascii.startsWithIgnoreCase(self.name, "__Secure-")) {
            if (!self.secure) return error.CookiePrefixViolation;
        }
        if (std.ascii.startsWithIgnoreCase(self.name, "__Host-")) {
            if (!self.secure or self.domain != null) return error.CookiePrefixViolation;
            const p = self.path orelse return error.CookiePrefixViolation;
            if (!std.mem.eql(u8, p, "/")) return error.CookiePrefixViolation;
        }
    }

    /// Writes the `Set-Cookie` header value into `w`. Validates first, so on a
    /// `CookieError` nothing is written.
    pub fn serialize(self: Cookie, w: *std.Io.Writer) (CookieError || std.Io.Writer.Error)!void {
        try self.validate();
        try w.writeAll(self.name);
        try w.writeByte('=');
        try w.writeAll(self.value);
        if (self.path) |p| try w.print("; Path={s}", .{p});
        if (self.domain) |d| try w.print("; Domain={s}", .{d});
        if (self.max_age) |ma| try w.print("; Max-Age={d}", .{ma});
        if (self.expires) |ts| {
            const max_secs: i64 = 253402300799; // 9999-12-31T23:59:59Z
            const clamped: i64 = if (ts < 0) 0 else @min(ts, max_secs);
            var buf: [29]u8 = undefined;
            const date = falcon.http.formatHttpDate(clamped, &buf);
            try w.print("; Expires={s}", .{date});
        }
        if (self.secure) try w.writeAll("; Secure");
        if (self.http_only) try w.writeAll("; HttpOnly");
        if (self.same_site) |ss| try w.writeAll(switch (ss) {
            .strict => "; SameSite=Strict",
            .lax => "; SameSite=Lax",
            .none => "; SameSite=None",
        });
        if (self.partitioned) try w.writeAll("; Partitioned");
    }
};

/// Validates and appends a `Set-Cookie` header onto `res` (512 B stack fast path,
/// pre-sized `1 KiB` `arena` fallback for oversized cookies).
pub fn appendToResponse(
    res: *falcon.Response,
    arena: std.mem.Allocator,
    c: Cookie,
) !void {
    var stack_buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&stack_buf);
    if (c.serialize(&w)) |_| {
        try res.appendHeader("Set-Cookie", w.buffered());
        return;
    } else |err| switch (err) {
        error.WriteFailed => {
            var alloc_w = try std.Io.Writer.Allocating.initCapacity(arena, 1024);
            defer alloc_w.deinit();
            c.serialize(&alloc_w.writer) catch |inner| switch (inner) {
                error.WriteFailed => return error.OutOfMemory,
                else => |cookie_err| return cookie_err,
            };
            try res.appendHeader("Set-Cookie", alloc_w.written());
            return;
        },
        else => |cookie_err| return cookie_err,
    }
}

/// A lazy, allocation-free view over a single request `Cookie` header value.
/// Returned slices borrow the header buffer.
pub const View = struct {
    raw: []const u8,

    pub const Pair = struct { name: []const u8, value: []const u8 };

    pub fn init(header_value: []const u8) View {
        return .{ .raw = header_value };
    }

    /// First cookie named `name`, or `null`.
    pub fn get(self: View, name: []const u8) ?[]const u8 {
        var it = self.iterator();
        while (it.next()) |pair| {
            if (std.mem.eql(u8, pair.name, name)) return pair.value;
        }
        return null;
    }

    pub fn iterator(self: View) Iterator {
        return .{ .rest = self.raw };
    }

    pub const Iterator = struct {
        rest: []const u8,

        pub fn next(self: *Iterator) ?Pair {
            while (self.rest.len > 0) {
                const end = std.mem.findScalar(u8, self.rest, ';') orelse self.rest.len;
                const seg = std.mem.trim(u8, self.rest[0..end], " \t");
                self.rest = self.rest[@min(end + 1, self.rest.len)..];
                if (seg.len == 0) continue;
                const eq = std.mem.findScalar(u8, seg, '=') orelse continue;
                const name = std.mem.trim(u8, seg[0..eq], " \t");
                if (name.len == 0) continue;
                const raw_val = std.mem.trim(u8, seg[eq + 1 ..], " \t");
                const val = if (raw_val.len >= 2 and raw_val[0] == '"' and raw_val[raw_val.len - 1] == '"')
                    raw_val[1 .. raw_val.len - 1]
                else
                    raw_val;
                return .{
                    .name = name,
                    .value = val,
                };
            }
            return null;
        }
    };
};

/// Finds the first cookie named `name` across all `Cookie` request headers
/// (RFC 6265 / HTTP/2-translated proxies). Duck-typed over `req` for lightweight testing.
pub fn findInRequest(req: anytype, name: []const u8) ?[]const u8 {
    var iter = req.headerValues("cookie");
    while (iter.next()) |hdr| {
        if (View.init(hdr).get(name)) |val| return val;
    }
    return null;
}

fn isCookieValue(s: []const u8) bool {
    const inner = if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"')
        s[1 .. s.len - 1]
    else
        s;
    for (inner) |c| if (!isCookieOctet(c)) return false;
    return true;
}

fn isCookieOctet(c: u8) bool {
    return switch (c) {
        0x21, 0x23...0x2B, 0x2D...0x3A, 0x3C...0x5B, 0x5D...0x7E => true,
        else => false,
    };
}

fn isAttrValue(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < 0x20 or c >= 0x7F or c == ';') return false;
    return true;
}

fn isDomainAttrValue(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c <= 0x20 or c >= 0x7F or c == ';') return false;
    return true;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn serializeBuf(c: Cookie, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try c.serialize(&w);
    return w.buffered();
}

test "Cookie.serialize: attributes, IMF-fixdate clamping, and removal" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "sid=abc; Path=/; Max-Age=3600; Secure; HttpOnly; SameSite=Lax",
        try serializeBuf(.{
            .name = "sid",
            .value = "abc",
            .path = "/",
            .max_age = 3600,
            .secure = true,
            .http_only = true,
            .same_site = .lax,
        }, &buf),
    );
    try testing.expectEqualStrings(
        "old=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
        try serializeBuf(.{ .name = "old", .value = "1", .expires = -500 }, &buf),
    );
    try testing.expectEqualStrings(
        "sid=; Max-Age=0",
        try serializeBuf(Cookie.removal("sid"), &buf),
    );
}

test "Cookie.validate: enforces RFC 6265bis invariants including case-insensitive prefixes and ASCII attrs" {
    try testing.expectError(error.InvalidCookieName, (Cookie{ .name = "", .value = "a" }).validate());
    try testing.expectError(error.InvalidCookieName, (Cookie{ .name = "bad name", .value = "a" }).validate());
    try testing.expectError(error.InvalidCookieValue, (Cookie{ .name = "k", .value = "a;b" }).validate());
    try testing.expectError(error.InvalidCookieAttribute, (Cookie{ .name = "k", .value = "v", .path = "/;x" }).validate());
    try testing.expectError(error.InvalidCookieAttribute, (Cookie{ .name = "k", .value = "v", .path = "" }).validate());
    try testing.expectError(error.InvalidCookieAttribute, (Cookie{ .name = "k", .value = "v", .domain = "ex\x80mple.com" }).validate());
    try testing.expectError(error.InvalidCookieAttribute, (Cookie{ .name = "k", .value = "v", .domain = "bad domain.com" }).validate());
    try testing.expectError(error.InsecureCookie, (Cookie{ .name = "k", .value = "v", .same_site = .none }).validate());
    try testing.expectError(error.InsecureCookie, (Cookie{ .name = "k", .value = "v", .partitioned = true }).validate());
    try testing.expectError(error.CookiePrefixViolation, (Cookie{ .name = "__Secure-k", .value = "v" }).validate());
    try testing.expectError(error.CookiePrefixViolation, (Cookie{ .name = "__secure-k", .value = "v" }).validate());
    try testing.expectError(error.CookiePrefixViolation, (Cookie{ .name = "__Host-k", .value = "v", .secure = true, .path = "/sub" }).validate());
    try testing.expectError(error.CookiePrefixViolation, (Cookie{ .name = "__host-k", .value = "v", .secure = true, .path = "/sub" }).validate());
    try (Cookie{ .name = "__Host-k", .value = "v", .secure = true, .path = "/" }).validate();
}

test "View: parses multiple cookies, skips bare tokens without '=', unquotes DQUOTE, and trims OWS" {
    const view = View.init(" a=1 ;  b = \"two\" ; bare ; =noname ; ; c=3 ");
    try testing.expectEqualStrings("1", view.get("a").?);
    try testing.expectEqualStrings("two", view.get("b").?);
    try testing.expectEqual(@as(?[]const u8, null), view.get("bare"));
    try testing.expectEqualStrings("3", view.get("c").?);
    try testing.expectEqual(@as(?[]const u8, null), view.get("missing"));
}

test "cookie: fuzz View parser and Cookie.validate/serialize safety" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) !void {
            var raw_buf: [256]u8 = undefined;
            const raw = raw_buf[0..smith.slice(&raw_buf)];

            var it = View.init(raw).iterator();
            while (it.next()) |pair| {
                try testing.expect(pair.name.len > 0);
                try testing.expect(pair.value.len <= raw.len);
            }

            var name_buf: [32]u8 = undefined;
            var val_buf: [64]u8 = undefined;
            const c: Cookie = .{
                .name = name_buf[0..smith.slice(&name_buf)],
                .value = val_buf[0..smith.slice(&val_buf)],
                .secure = smith.value(bool),
                .http_only = smith.value(bool),
            };
            var ser_buf: [256]u8 = undefined;
            if (serializeBuf(c, &ser_buf)) |line| {
                try testing.expect(std.mem.findAny(u8, line, "\r\n\x00") == null);
            } else |_| {}
        }
    }.testOne, .{});
}
