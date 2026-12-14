//! Stateful global CORS middleware (`wing.middleware.Cors`, L5).
//!
//! Register globally BEFORE `wing.middleware.recover` in `wing.initApp`'s middleware tuple
//! (not inside `router.scope(...)`) so `OPTIONS` preflight requests and all 2xx, 4xx, 5xx,
//! and 404/405 responses consistently emit CORS headers:
//! - Validated explicitly via `Cors.init(cfg)` before passing into `wing.initApp`.
//! - Enforces RFC 6454 origin syntax (rejecting scheme-less origins, paths, and trailing
//!   slashes), `allow_credentials + "*"` prohibition, and RFC 9110 header value safety.
//! - Skips scanning request headers on non-OPTIONS requests under static wildcard policies.
//! - Emits `Vary: Origin` on ALL responses under non-wildcard policies (prevents shared
//!   cache/CDN poisoning).
//! - Decoupled from `RouteTable`: answers Fetch §4.9 preflight (`OPTIONS` + `Origin` +
//!   `Access-Control-Request-Method`) directly from `Cors.Config` without executing handlers.

const std = @import("std");
const falcon = @import("falcon");

const OriginHeader = union(enum) {
    absent,
    single: []const u8,
    duplicate,
};

fn singleOriginHeader(req: *const falcon.Request) OriginHeader {
    var iter = req.headerValues("origin");
    const first = iter.next() orelse return .absent;
    if (iter.next() != null) return .duplicate;
    return .{ .single = first };
}

pub const CorsError = error{
    /// `allow_credentials = true` combined with `"*"`, malformed origin, or invalid RFC 9110 header syntax.
    InvalidCorsPolicy,
};

pub const Cors = struct {
    /// CORS policy configuration.
    ///
    /// Lifetime contract: `Cors` borrows `allow_origins`, `allow_methods`, `allow_headers`,
    /// and `expose_headers` directly without copying. All slices must outlive `Cors` and `App`
    /// (for example comptime string literals or buffers owned by long-lived app configuration).
    pub const Config = struct {
        allow_origins: []const []const u8 = &.{"*"},
        allow_methods: []const u8 = "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS",
        allow_headers: []const u8 = "Content-Type, Authorization",
        expose_headers: []const u8 = "",
        allow_credentials: bool = false,
        max_age_seconds: u32 = 86400,
        /// When `true`, preflight requests with a disallowed `Origin` or method receive `403 Forbidden`.
        reject_disallowed_preflight: bool = true,
    };

    config: Config,
    wildcard_only: bool,
    max_age_buf: [12]u8,
    max_age_len: u8,

    /// Validates `cfg` and precomputes hot-path fields once before passing into `wing.initApp`.
    pub fn init(cfg: Config) CorsError!Cors {
        try validateConfig(cfg);
        var max_age_buf: [12]u8 = undefined;
        const formatted = std.fmt.bufPrint(&max_age_buf, "{d}", .{cfg.max_age_seconds}) catch unreachable;
        return .{
            .config = cfg,
            .wildcard_only = cfg.allow_origins.len == 1 and std.mem.eql(u8, cfg.allow_origins[0], "*"),
            .max_age_buf = max_age_buf,
            .max_age_len = @intCast(formatted.len),
        };
    }

    pub const MatchResult = struct {
        allow_origin: []const u8,
        vary_origin: bool,
    };

    /// Returns `true` strictly when the policy allows every origin statically (`&.{"*"}`).
    /// Mixed lists (e.g. `&.{ "https://a.example", "*" }`) vary by `Origin` and must emit `Vary: Origin`.
    pub fn isWildcardOnly(self: *const Cors) bool {
        return self.wildcard_only;
    }

    pub fn maxAgeHeader(self: *const Cors) []const u8 {
        return self.max_age_buf[0..self.max_age_len];
    }

    pub fn matchOrigin(self: *const Cors, request_origin: []const u8) ?MatchResult {
        for (self.config.allow_origins) |allowed| {
            if (std.mem.eql(u8, allowed, "*")) {
                return .{ .allow_origin = "*", .vary_origin = !self.wildcard_only };
            }
            if (std.mem.eql(u8, allowed, request_origin)) {
                return .{ .allow_origin = request_origin, .vary_origin = true };
            }
        }
        return null;
    }

    pub fn run(self: *const Cors, ctx: anytype, next: anytype) anyerror!void {
        const req = ctx.req;

        // Hot fast path: static wildcard never reflects `Origin`, so skip header scans on non-OPTIONS.
        if (self.wildcard_only) {
            if (req.method == .options) {
                switch (try self.maybeHandlePreflight(ctx, singleOriginHeader(req))) {
                    .handled => return,
                    .rejected_fallthrough => return next.call(ctx),
                    .not_preflight => {},
                }
            }
            try self.applyOriginHeaders(ctx.res, "*");
            return next.call(ctx);
        }

        const origin_res = singleOriginHeader(req);
        if (req.method == .options) {
            switch (try self.maybeHandlePreflight(ctx, origin_res)) {
                .handled => return,
                .rejected_fallthrough => {
                    // Keep `Vary: Origin` consistent with all other non-wildcard responses
                    // so shared caches never mix responses across origins.
                    if (self.config.allow_origins.len > 0) {
                        try appendVaryToken(ctx.res, "Origin");
                    }
                    return next.call(ctx);
                },
                .not_preflight => {},
            }
        }

        // Non-wildcard policies vary response headers on `Origin` regardless of whether
        // this request carried a matching `Origin` (prevents CDN/proxy cache poisoning).
        if (self.config.allow_origins.len > 0) {
            try appendVaryToken(ctx.res, "Origin");
        }
        if (origin_res == .single) {
            if (self.matchOrigin(origin_res.single)) |matched| {
                try self.applyOriginHeaders(ctx.res, matched.allow_origin);
            }
        }
        return next.call(ctx);
    }

    const PreflightOutcome = enum {
        not_preflight,
        handled,
        rejected_fallthrough,
    };

    fn applyOriginHeaders(self: *const Cors, res: *falcon.Response, allow_origin: []const u8) !void {
        try res.setHeader("Access-Control-Allow-Origin", allow_origin);
        if (self.config.allow_credentials) {
            try res.setHeader("Access-Control-Allow-Credentials", "true");
        }
        if (self.config.expose_headers.len > 0) {
            try res.setHeader("Access-Control-Expose-Headers", self.config.expose_headers);
        }
    }

    /// Fetch Standard §4.9: CORS preflight requires `OPTIONS` + `Origin` + `Access-Control-Request-Method`.
    /// Never mutates response headers before confirming CORS will handle the preflight.
    fn maybeHandlePreflight(
        self: *const Cors,
        ctx: anytype,
        origin_res: OriginHeader,
    ) anyerror!PreflightOutcome {
        if (origin_res == .absent) return .not_preflight;
        const acrm = ctx.req.header("access-control-request-method") orelse return .not_preflight;
        const target_method = falcon.http.Method.parse(falcon.http.trimOws(acrm)) catch return .not_preflight;

        const origin = switch (origin_res) {
            .single => |o| o,
            .duplicate => {
                try self.appendPreflightVary(ctx.res);
                try ctx.res.empty(.forbidden);
                return .handled;
            },
            .absent => unreachable,
        };

        const method_allowed = falcon.http.csvContainsToken(self.config.allow_methods, target_method.asSlice());
        const matched = if (method_allowed) self.matchOrigin(origin) else null;
        if (matched == null) {
            if (self.config.reject_disallowed_preflight) {
                try self.appendPreflightVary(ctx.res);
                try ctx.res.empty(.forbidden);
                return .handled;
            }
            return .rejected_fallthrough;
        }

        try self.appendPreflightVary(ctx.res);
        try ctx.res.setHeader("Access-Control-Allow-Origin", matched.?.allow_origin);
        if (self.config.allow_credentials) {
            try ctx.res.setHeader("Access-Control-Allow-Credentials", "true");
        }
        if (self.config.allow_methods.len > 0) {
            try ctx.res.setHeader("Access-Control-Allow-Methods", self.config.allow_methods);
        }
        if (self.config.allow_headers.len > 0) {
            try ctx.res.setHeader("Access-Control-Allow-Headers", self.config.allow_headers);
        }
        try ctx.res.setHeader("Access-Control-Max-Age", self.maxAgeHeader());
        try ctx.res.empty(.no_content);
        return .handled;
    }

    fn appendPreflightVary(self: *const Cors, res: *falcon.Response) !void {
        const non_wildcard = self.config.allow_origins.len > 0 and !self.wildcard_only;
        if (!res.hasHeader("vary")) {
            try res.appendHeader("Vary", if (non_wildcard)
                "Origin, Access-Control-Request-Method, Access-Control-Request-Headers"
            else
                "Access-Control-Request-Method, Access-Control-Request-Headers");
        } else {
            if (non_wildcard) {
                try appendVaryToken(res, "Origin");
            }
            try appendVaryToken(res, "Access-Control-Request-Method");
            try appendVaryToken(res, "Access-Control-Request-Headers");
        }
    }
};

fn validateConfig(cfg: Cors.Config) CorsError!void {
    for (cfg.allow_origins) |origin| {
        if (origin.len == 0) return error.InvalidCorsPolicy;
        if (std.mem.eql(u8, origin, "*")) {
            if (cfg.allow_credentials) return error.InvalidCorsPolicy;
            continue;
        }
        if (std.mem.eql(u8, origin, "null")) continue;

        falcon.http.validateHeaderValue(origin) catch return error.InvalidCorsPolicy;
        // RFC 6454 serialized origins must carry `<scheme>://<host>[:<port>]` with no userinfo/path/query/fragment.
        const scheme_sep = std.mem.find(u8, origin, "://") orelse return error.InvalidCorsPolicy;
        if (!isValidScheme(origin[0..scheme_sep])) return error.InvalidCorsPolicy;
        const authority = origin[scheme_sep + 3 ..];
        if (!isValidOriginAuthority(authority)) return error.InvalidCorsPolicy;
    }
    falcon.http.validateHeaderValue(cfg.allow_methods) catch return error.InvalidCorsPolicy;
    falcon.http.validateHeaderValue(cfg.allow_headers) catch return error.InvalidCorsPolicy;
    if (cfg.expose_headers.len > 0) {
        falcon.http.validateHeaderValue(cfg.expose_headers) catch return error.InvalidCorsPolicy;
    }
    // Fetch Standard §4.9: wildcard "*" is not treated as a wildcard when credentials are enabled.
    if (cfg.allow_credentials) {
        if (falcon.http.csvContainsToken(cfg.allow_methods, "*") or
            falcon.http.csvContainsToken(cfg.allow_headers, "*") or
            falcon.http.csvContainsToken(cfg.expose_headers, "*"))
        {
            return error.InvalidCorsPolicy;
        }
    }
}

fn isValidOriginAuthority(authority: []const u8) bool {
    if (authority.len == 0) return false;
    if (std.mem.findAny(u8, authority, "/?#@ \t") != null) return false;

    if (authority[0] == '[') {
        const close_bracket = std.mem.findScalar(u8, authority, ']') orelse return false;
        const inner = authority[1..close_bracket];
        if (inner.len == 0) return false;
        var has_colon = false;
        for (inner) |c| {
            if (c == ':') {
                has_colon = true;
            } else if (!std.ascii.isHex(c) and c != '.') {
                return false;
            }
        }
        if (!has_colon) return false;
        const rest = authority[close_bracket + 1 ..];
        if (rest.len == 0) return true;
        if (rest[0] != ':') return false;
        return isValidPort(rest[1..]);
    }

    if (std.mem.findScalar(u8, authority, ':')) |colon| {
        if (colon == 0) return false;
        return isValidPort(authority[colon + 1 ..]);
    }
    return true;
}

fn isValidPort(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 5) return false;
    var port: u32 = 0;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return false;
        port = port * 10 + (c - '0');
        if (port > 65535) return false;
    }
    return port > 0;
}

fn isValidScheme(scheme: []const u8) bool {
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme[1..]) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.';
        if (!ok) return false;
    }
    return true;
}

fn appendVaryToken(res: *falcon.Response, token: []const u8) !void {
    if (falcon.http.headersContainToken(res.headers(), "vary", token)) return;
    try res.appendHeader("Vary", token);
}

test "Cors.init validates credentials+wildcard, RFC 6454 origin scheme, and RFC 9110 header syntax" {
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"*"}, .allow_credentials = true }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://evil.com\r\nX-Inject: 1"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_methods = "GET\r\nPOST" }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{""} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"app.example.com"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"123://app.example.com"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://app.example.com/"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://app.example.com/api"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://user@app.example.com"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://app.example.com:99999"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{ .allow_origins = &.{"https://app.example.com:0"} }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{
            .allow_origins = &.{"https://app.example.com"},
            .allow_credentials = true,
            .allow_headers = "*",
        }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{
            .allow_origins = &.{"https://app.example.com"},
            .allow_credentials = true,
            .allow_methods = "GET, *",
        }),
    );
    try std.testing.expectError(
        error.InvalidCorsPolicy,
        Cors.init(.{
            .allow_origins = &.{"https://app.example.com"},
            .allow_credentials = true,
            .expose_headers = "*",
        }),
    );
    _ = try Cors.init(.{ .allow_origins = &.{"http://[::1]:8080"} });
    const wildcard = try Cors.init(.{ .allow_origins = &.{"*"} });
    try std.testing.expect(wildcard.isWildcardOnly());
    try std.testing.expectEqualStrings("86400", wildcard.maxAgeHeader());
    try std.testing.expect(falcon.http.csvContainsToken(wildcard.config.allow_methods, "HEAD"));

    const mixed = try Cors.init(.{ .allow_origins = &.{ "https://app.example.com", "*" } });
    try std.testing.expect(!mixed.isWildcardOnly());
    try std.testing.expect(mixed.matchOrigin("https://other.example").?.vary_origin);

    const valid = try Cors.init(.{
        .allow_origins = &.{"https://app.example.com"},
        .allow_credentials = true,
        .max_age_seconds = 600,
    });
    try std.testing.expectEqual(@as(usize, 1), valid.config.allow_origins.len);
    try std.testing.expectEqualStrings("600", valid.maxAgeHeader());
    const matched = valid.matchOrigin("https://app.example.com").?;
    try std.testing.expectEqualStrings("https://app.example.com", matched.allow_origin);
    try std.testing.expect(matched.vary_origin);
    try std.testing.expectEqual(@as(?Cors.MatchResult, null), valid.matchOrigin("https://evil.example"));
}
