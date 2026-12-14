//! Extractors: typed request-data binding for handler parameters (L4).
//!
//! Exports head extractors (`Path`, `Query`, `Headers`), body extractors
//! (`Json`, `JsonWith`, `Form`, `Bytes`, `Multipart`, `Part`), shared codecs
//! (`parseScalar`, `percentDecode`, `PercentError`), default body caps, and `Error`.
//!
//! - Body extractors use `falcon.Request.readBody` so buffered payloads
//!   are borrowed with zero copy, respect `RouteOptions.max_body_bytes` (capped by
//!   `falcon`'s global limit), and never swallow `falcon.BodyReadError` or `OutOfMemory`.
//! - Lifetime: all `[]const u8` slices inside extracted values borrow the request
//!   buffer or `ctx.arena` and are valid only until the handler returns.

const std = @import("std");
const falcon = @import("falcon");
const scalar = @import("scalar.zig");
const percent = @import("percent.zig");
const multipart = @import("extract/multipart.zig");

// Shared codecs
pub const parseScalar = scalar.parseScalar;
pub const percentDecode = percent.percentDecode;
pub const PercentError = percent.PercentError;

// Default body caps applied when `RouteOptions.max_body_bytes == null`.
pub const default_json_max_bytes: usize = 1024 * 1024; // 1 MiB
pub const default_form_max_bytes: usize = 1024 * 1024; // 1 MiB
pub const default_bytes_max_bytes: usize = 4 * 1024 * 1024; // 4 MiB
pub const default_multipart_max_bytes = multipart.default_max_bytes;
pub const default_multipart_max_parts = multipart.default_max_parts;
pub const default_multipart_max_part_header_bytes = multipart.default_max_part_header_bytes;

pub const Part = multipart.Part;

/// Comptime extractor classification exposed via `pub const wing_meta: Meta` on every
/// built-in extractor (`Path`, `Query`, `Headers`, `Json`, `JsonWith`, `Form`, `Bytes`,
/// `Multipart`, `MultipartWith`) for zero-coupling introspection (e.g. `wing-openapi`).
pub const Meta = struct {
    pub const Kind = enum {
        path,
        query,
        headers,
        json,
        form,
        bytes,
        multipart,
    };

    kind: Kind,
    Payload: type = void,
};

/// Aggregate of built-in extractor contract errors (excluding `falcon.BodyReadError` and `OutOfMemory`,
/// which propagate transparently to `recover` / `falcon`).
pub const Error = error{
    MissingPathParam,
    InvalidPathParam,
    MissingQueryParam,
    InvalidQueryParam,
    MissingHeader,
    InvalidHeader,
    /// Request `Content-Type` does not match the extractor's media type (415).
    UnsupportedMediaType,
    InvalidJsonBody,
    MissingFormField,
    InvalidFormField,
} || multipart.Error;

const UrlEncodedError = error{
    MissingField,
    InvalidField,
    OutOfMemory,
};

// ── Head extractors (`fromRequestParts`) ─────────────────────────────────

/// Binds percent-decoded path parameters captured by the router to `T`'s fields (`fromRequestParts`).
/// Supports optional and default-valued fields while rejecting missing required params.
pub fn Path(comptime T: type) type {
    requireStruct("wing.extract.Path", T);
    return struct {
        pub const wing_meta: Meta = .{ .kind = .path, .Payload = T };
        /// Comptime list of required (non-optional, no-default) field names, used by
        /// `Router.validate()` / `App.init()` to reject route/handler param mismatches at startup.
        pub const required_path_params: []const []const u8 = collectRequiredFields(T);

        value: T,

        pub fn fromRequestParts(ctx: anytype) !@This() {
            clearDetail(ctx);
            const s = @typeInfo(T).@"struct";
            var value: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attrs| {
                if (ctx.params.get(fname)) |raw| {
                    @field(value, fname) = decodeAndParseField(
                        FT,
                        @typeName(T),
                        fname,
                        ctx.arena,
                        raw,
                        false,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            recordDetail(ctx, .path, fname);
                            return error.InvalidPathParam;
                        },
                    };
                } else {
                    @field(value, fname) = missingField(FT, attrs, error.MissingPathParam) catch |err| {
                        recordDetail(ctx, .path, fname);
                        return err;
                    };
                }
            }
            return .{ .value = value };
        }
    };
}

/// Decodes the URL query string (`ctx.req.query`) into `T` (`fromRequestParts`).
pub fn Query(comptime T: type) type {
    requireStruct("wing.extract.Query", T);
    return struct {
        pub const wing_meta: Meta = .{ .kind = .query, .Payload = T };
        value: T,

        pub fn fromRequestParts(ctx: anytype) !@This() {
            clearDetail(ctx);
            const raw = ctx.req.query orelse "";
            var failed_field: []const u8 = "";
            return .{
                .value = parseUrlEncoded(T, ctx.arena, raw, &failed_field) catch |err| switch (err) {
                    error.MissingField => {
                        recordDetail(ctx, .query, failed_field);
                        return error.MissingQueryParam;
                    },
                    error.InvalidField => {
                        recordDetail(ctx, .query, failed_field);
                        return error.InvalidQueryParam;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                },
            };
        }
    };
}

/// Binds request headers to `T`'s fields (`_` maps to `-`, case-insensitive, first occurrence wins).
pub fn Headers(comptime T: type) type {
    requireStruct("wing.extract.Headers", T);
    comptime validateUniqueHeaderNames(T);
    return struct {
        pub const wing_meta: Meta = .{ .kind = .headers, .Payload = T };
        value: T,

        pub fn fromRequestParts(ctx: anytype) !@This() {
            clearDetail(ctx);
            const s = @typeInfo(T).@"struct";
            if (comptime s.field_names.len == 0) return .{ .value = .{} };

            var value: T = undefined;
            var seen: [s.field_names.len]bool = @splat(false);
            var remaining: usize = s.field_names.len;

            for (ctx.req.headers) |hdr| {
                inline for (s.field_names, s.field_types, 0..) |fname, FT, fi| {
                    const target_name = comptime headerName(fname);
                    if (!seen[fi] and
                        hdr.name.len == target_name.len and
                        std.ascii.eqlIgnoreCase(hdr.name, target_name))
                    {
                        @field(value, fname) = scalar.parseScalarField(FT, @typeName(T), fname, hdr.value) catch {
                            recordDetail(ctx, .header, target_name);
                            return error.InvalidHeader;
                        };
                        seen[fi] = true;
                        remaining -= 1;
                        break;
                    }
                }
                if (remaining == 0) break;
            }
            if (remaining > 0) {
                inline for (s.field_names, s.field_types, s.field_attrs, 0..) |fname, FT, attrs, fi| {
                    if (!seen[fi]) {
                        @field(value, fname) = missingField(FT, attrs, error.MissingHeader) catch |err| {
                            recordDetail(ctx, .header, comptime headerName(fname));
                            return err;
                        };
                    }
                }
            }
            return .{ .value = value };
        }
    };
}

// ── Body extractors (`fromRequest`) ──────────────────────────────────────

/// Consumes and parses an `application/json` (or `application/*+json`) body into `T`
/// using custom `std.json.ParseOptions` (for example `.{ .ignore_unknown_fields = true }`).
pub fn JsonWith(comptime T: type, comptime parse_options: std.json.ParseOptions) type {
    const resolved_options: std.json.ParseOptions = comptime blk: {
        var opts = parse_options;
        if (opts.allocate == null) opts.allocate = .alloc_if_needed;
        break :blk opts;
    };
    return struct {
        pub const wing_meta: Meta = .{ .kind = .json, .Payload = T };
        value: T,

        pub fn fromRequest(ctx: anytype) !@This() {
            clearDetail(ctx);
            if (!isJsonContentType(ctx.req.header("content-type") orelse "")) {
                recordDetail(ctx, .json, "");
                return error.UnsupportedMediaType;
            }

            const raw = try collectBody(ctx, default_json_max_bytes);
            const value = std.json.parseFromSliceLeaky(
                T,
                ctx.arena,
                raw,
                resolved_options,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    recordDetail(ctx, .json, "");
                    return error.InvalidJsonBody;
                },
            };
            return .{ .value = value };
        }
    };
}

/// Consumes and parses an `application/json` (or `application/*+json`) body into `T`.
pub fn Json(comptime T: type) type {
    return JsonWith(T, .{});
}

/// Consumes and parses an `application/x-www-form-urlencoded` body into struct `T`.
pub fn Form(comptime T: type) type {
    requireStruct("wing.extract.Form", T);
    return struct {
        pub const wing_meta: Meta = .{ .kind = .form, .Payload = T };
        value: T,

        pub fn fromRequest(ctx: anytype) !@This() {
            clearDetail(ctx);
            if (!isFormContentType(ctx.req.header("content-type") orelse "")) {
                recordDetail(ctx, .form, "");
                return error.UnsupportedMediaType;
            }

            const raw = try collectBody(ctx, default_form_max_bytes);
            var failed_field: []const u8 = "";
            return .{
                .value = parseUrlEncoded(T, ctx.arena, raw, &failed_field) catch |err| switch (err) {
                    error.MissingField => {
                        recordDetail(ctx, .form, failed_field);
                        return error.MissingFormField;
                    },
                    error.InvalidField => {
                        recordDetail(ctx, .form, failed_field);
                        return error.InvalidFormField;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                },
            };
        }
    };
}

/// Collects the raw request body bytes (default cap `4 MiB`, overridable via `RouteOptions.max_body_bytes`).
pub const Bytes = struct {
    pub const wing_meta: Meta = .{ .kind = .bytes, .Payload = []const u8 };
    value: []const u8,

    pub fn fromRequest(ctx: anytype) !Bytes {
        clearDetail(ctx);
        return .{ .value = try collectBody(ctx, default_bytes_max_bytes) };
    }
};

/// Options for `MultipartWith`.
pub const MultipartOptions = struct {
    max_parts: usize = default_multipart_max_parts,
    max_part_header_bytes: usize = default_multipart_max_part_header_bytes,
};

/// Parses `multipart/form-data` with customizable `max_parts` and `max_part_header_bytes`
/// (body byte cap defaults to `4 MiB` and is overridable via `RouteOptions.max_body_bytes`).
pub fn MultipartWith(comptime opts: MultipartOptions) type {
    comptime {
        if (opts.max_parts == 0) {
            @compileError("wing.extract.MultipartWith: `max_parts` must be > 0");
        }
        if (opts.max_part_header_bytes == 0) {
            @compileError("wing.extract.MultipartWith: `max_part_header_bytes` must be > 0");
        }
    }
    return struct {
        const Self = @This();
        pub const wing_meta: Meta = .{ .kind = .multipart, .Payload = []const Part };

        parts: []const Part,

        pub fn fromRequest(ctx: anytype) !Self {
            clearDetail(ctx);
            const ct = ctx.req.header("content-type") orelse "";
            if (!std.ascii.eqlIgnoreCase(mediaTypeOf(ct), "multipart/form-data")) {
                recordDetail(ctx, .multipart, "");
                return error.UnsupportedMediaType;
            }
            const boundary = multipart.boundaryOf(ct) orelse {
                recordDetail(ctx, .multipart, "");
                return error.InvalidMultipartBody;
            };
            const raw = try collectBody(ctx, default_multipart_max_bytes);
            return .{
                .parts = multipart.parseBounded(
                    ctx.arena,
                    raw,
                    boundary,
                    opts.max_parts,
                    opts.max_part_header_bytes,
                ) catch |err| {
                    if (err == error.InvalidMultipartBody) recordDetail(ctx, .multipart, "");
                    return err;
                },
            };
        }

        /// First non-file part with this name, or `null`.
        pub fn field(self: Self, name: []const u8) ?[]const u8 {
            for (self.parts) |p| {
                if (p.filename == null and std.mem.eql(u8, p.name, name)) return p.data;
            }
            return null;
        }

        /// First file part with this name, or `null`.
        pub fn file(self: Self, name: []const u8) ?Part {
            for (self.parts) |p| {
                if (p.filename != null and std.mem.eql(u8, p.name, name)) return p;
            }
            return null;
        }
    };
}

/// Parses `multipart/form-data` with default `4 MiB` body cap (overridable via
/// `RouteOptions.max_body_bytes`), `128` max parts, and `4 KiB` max part header bytes.
pub const Multipart = MultipartWith(.{});

// ── Internal helpers ─────────────────────────────────────────────────────

fn collectBody(ctx: anytype, default_max_bytes: usize) (falcon.BodyReadError || error{OutOfMemory})![]const u8 {
    const CtxT = @TypeOf(ctx.*);
    const route_limit: ?u64 = if (@hasDecl(CtxT, "endpoint")) blk: {
        break :blk if (ctx.endpoint()) |ep| ep.options.resolvedMaxBodyBytes() else null;
    } else if (@hasField(CtxT, "endpoint")) blk: {
        break :blk if (ctx.endpoint) |ep| ep.options.resolvedMaxBodyBytes() else null;
    } else null;
    const cap_u64 = route_limit orelse @as(u64, default_max_bytes);
    const effective_u64 = @min(cap_u64, ctx.req.body_reader.maxBodyBytes());
    // Tighten upfront so oversized chunked payloads fail at the chunk header with 0 bytes allocated
    // and fixed `Expect: 100-continue` bodies are rejected before transmitting 100 Continue.
    try ctx.req.body_reader.restrictMaxBytes(effective_u64);
    const effective: usize = @intCast(@min(effective_u64, @as(u64, std.math.maxInt(usize))));
    return ctx.req.readBody(effective);
}

fn mediaTypeOf(value: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, value, ';') orelse value.len;
    return std.mem.trim(u8, value[0..end], " \t");
}

fn isJsonContentType(value: []const u8) bool {
    const mt = mediaTypeOf(value);
    if (std.ascii.eqlIgnoreCase(mt, "application/json")) return true;
    return mt.len > "application/".len + "+json".len and
        std.ascii.startsWithIgnoreCase(mt, "application/") and
        std.ascii.endsWithIgnoreCase(mt, "+json");
}

fn isFormContentType(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mediaTypeOf(value), "application/x-www-form-urlencoded");
}

/// Decodes `x-www-form-urlencoded` `raw` into struct `T`'s fields by name.
/// Bounds key decoding strictly to `maxFieldNameLen(T)` on the stack, ignores unknown keys
/// consistently, and only percent-decodes values for matched fields.
fn parseUrlEncoded(
    comptime T: type,
    arena: std.mem.Allocator,
    raw: []const u8,
    failed_field: ?*[]const u8,
) UrlEncodedError!T {
    requireStruct("wing.extract.parseUrlEncoded", T);
    const s = @typeInfo(T).@"struct";
    if (comptime s.field_names.len == 0) return .{};

    var value: T = undefined;
    var seen: [s.field_names.len]bool = @splat(false);

    if (raw.len > 0) {
        const max_key_len = comptime maxFieldNameLen(s.field_names);
        var key_buf: [max_key_len]u8 = undefined;
        var it = std.mem.splitScalar(u8, raw, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.findScalar(u8, pair, '=');
            const raw_key = if (eq) |i| pair[0..i] else pair;
            const raw_val = if (eq) |i| pair[i + 1 ..] else "";

            // Even if every character were %XX (3 bytes -> 1 byte), a longer raw key cannot match.
            if (raw_key.len > max_key_len * 3) continue;

            const key = percent.percentDecodeBuf(&key_buf, raw_key, true) catch |err| switch (err) {
                error.InvalidEncoding, error.NoSpaceLeft => continue,
            };
            if (key.len > max_key_len) continue;

            inline for (s.field_names, s.field_types, 0..) |fname, FT, fi| {
                if (std.mem.eql(u8, fname, key)) {
                    @field(value, fname) = decodeAndParseField(
                        FT,
                        @typeName(T),
                        fname,
                        arena,
                        raw_val,
                        true,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            if (failed_field) |out| out.* = fname;
                            return error.InvalidField;
                        },
                    };
                    seen[fi] = true;
                    break;
                }
            }
        }
    }

    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |fname, FT, attrs, fi| {
        if (!seen[fi]) {
            @field(value, fname) = missingField(FT, attrs, error.MissingField) catch |err| {
                if (failed_field) |out| out.* = fname;
                return err;
            };
        }
    }
    return value;
}

inline fn clearDetail(ctx: anytype) void {
    const CtxT = @TypeOf(ctx.*);
    if (@hasDecl(CtxT, "clearExtractDetail")) {
        ctx.clearExtractDetail();
    } else if (@hasField(CtxT, "extract_detail")) {
        ctx.extract_detail = null;
    }
}

inline fn recordDetail(ctx: anytype, comptime source: anytype, field: []const u8) void {
    const CtxT = @TypeOf(ctx.*);
    if (@hasDecl(CtxT, "setExtractDetail")) {
        ctx.setExtractDetail(.{ .source = source, .field = field });
    } else if (@hasField(CtxT, "extract_detail")) {
        ctx.extract_detail = .{ .source = source, .field = field };
    }
}

/// Percent-decodes `raw` and parses it into `FT`. For pure by-value scalars (`int`/`float`/
/// `bool`/standard `enum`) that never retain slices, decodes into a 64 B stack buffer first.
fn decodeAndParseField(
    comptime FT: type,
    comptime struct_name: []const u8,
    comptime field_name: []const u8,
    arena: std.mem.Allocator,
    raw: []const u8,
    plus_as_space: bool,
) !FT {
    if (comptime isValueScalar(FT)) {
        var stack_buf: [64]u8 = undefined;
        const decoded = percent.percentDecodeBuf(&stack_buf, raw, plus_as_space) catch |err| switch (err) {
            error.InvalidEncoding => return error.InvalidEncoding,
            error.NoSpaceLeft => try percent.percentDecode(arena, raw, plus_as_space),
        };
        return scalar.parseScalarField(FT, struct_name, field_name, decoded);
    }
    const decoded = try percent.percentDecode(arena, raw, plus_as_space);
    return scalar.parseScalarField(FT, struct_name, field_name, decoded);
}

fn isValueScalar(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| isValueScalar(o.child),
        .int, .float, .bool => true,
        .@"enum" => !@hasDecl(T, "fromScalar"),
        else => false,
    };
}

fn collectRequiredFields(comptime T: type) []const []const u8 {
    comptime {
        const s = @typeInfo(T).@"struct";
        var count: usize = 0;
        for (s.field_types, s.field_attrs) |FT, attrs| {
            if (attrs.defaultValue(FT) == null and @typeInfo(FT) != .optional) count += 1;
        }
        if (count == 0) return &.{};
        var out: [count][]const u8 = undefined;
        var idx: usize = 0;
        for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attrs| {
            if (attrs.defaultValue(FT) == null and @typeInfo(FT) != .optional) {
                out[idx] = fname;
                idx += 1;
            }
        }
        const final = out;
        return &final;
    }
}

fn maxFieldNameLen(comptime field_names: []const []const u8) usize {
    comptime var max_len: usize = 1;
    inline for (field_names) |fname| {
        if (fname.len > max_len) max_len = fname.len;
    }
    return max_len;
}

fn requireStruct(comptime caller: []const u8, comptime T: type) void {
    const info = @typeInfo(T);
    if (info != .@"struct") {
        @compileError(caller ++ " requires a struct type, got " ++ @typeName(T));
    }
    if (info.@"struct".is_tuple) {
        @compileError(caller ++ " requires a struct with named fields (tuples are not supported), got " ++ @typeName(T));
    }
    inline for (info.@"struct".field_names, info.@"struct".field_attrs) |fname, attrs| {
        if (attrs.@"comptime") {
            @compileError(caller ++ ": field `" ++ @typeName(T) ++ "." ++ fname ++ "` cannot be `comptime`");
        }
    }
}

fn validateUniqueHeaderNames(comptime T: type) void {
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, 0..) |fname_a, i| {
        const name_a = comptime headerName(fname_a);
        inline for (s.field_names[i + 1 ..]) |fname_b| {
            const name_b = comptime headerName(fname_b);
            if (comptime std.ascii.eqlIgnoreCase(name_a, name_b)) {
                @compileError("wing.extract.Headers: fields `" ++ fname_a ++ "` and `" ++ fname_b ++
                    "` map to the same HTTP header `" ++ name_a ++ "`");
            }
        }
    }
}

fn missingField(
    comptime FT: type,
    comptime attrs: std.lang.Type.Struct.FieldAttributes,
    comptime missing_err: anytype,
) @TypeOf(missing_err)!FT {
    if (attrs.defaultValue(FT)) |d| return d;
    if (@typeInfo(FT) == .optional) return null;
    return missing_err;
}

fn headerName(comptime field: []const u8) []const u8 {
    comptime {
        var buf: [field.len]u8 = undefined;
        for (field, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
        const out = buf;
        return &out;
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

test {
    std.testing.refAllDecls(multipart);
}

test "headerName: underscores become hyphens" {
    try std.testing.expectEqualStrings("user-agent", comptime headerName("user_agent"));
    try std.testing.expectEqualStrings("x-request-id", comptime headerName("x_request_id"));
    try std.testing.expectEqualStrings("host", comptime headerName("host"));
}

test "parseUrlEncoded: types, defaults, optionals, required, and zero alloc on unknown params" {
    const P = struct {
        page: u32 = 1,
        per_page: u32 = 20,
        q: ?[]const u8,
        strict: bool = false,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const p1 = try parseUrlEncoded(P, arena, "page=3&q=zig%20web&strict=true", null);
    try std.testing.expectEqual(@as(u32, 3), p1.page);
    try std.testing.expectEqual(@as(u32, 20), p1.per_page);
    try std.testing.expectEqualStrings("zig web", p1.q.?);
    try std.testing.expectEqual(true, p1.strict);

    const long_key: [300]u8 = @splat('k');
    const long_qs = "a%zz=1&unknown+key=very%20long%20ignored+value&" ++ long_key ++ "%zz=val&page=7&extra=a%20b%20c";
    const p_zero = try parseUrlEncoded(
        struct { page: u32 = 1 },
        std.testing.failing_allocator,
        long_qs,
        null,
    );
    try std.testing.expectEqual(@as(u32, 7), p_zero.page);

    _ = try parseUrlEncoded(struct {}, std.testing.failing_allocator, "a=1&b=2%203", null);

    const p2 = try parseUrlEncoded(P, arena, "", null);
    try std.testing.expectEqual(@as(u32, 1), p2.page);
    try std.testing.expectEqual(@as(?[]const u8, null), p2.q);

    const R = struct { id: u64 };
    var failed: []const u8 = "";
    try std.testing.expectError(error.MissingField, parseUrlEncoded(R, arena, "", &failed));
    try std.testing.expectEqualStrings("id", failed);
    failed = "";
    try std.testing.expectError(error.InvalidField, parseUrlEncoded(R, arena, "id=abc", &failed));
    try std.testing.expectEqualStrings("id", failed);
}

test "Headers and Path extractors work with lightweight fake contexts" {
    const FakeReq = struct {
        const Hdr = struct { name: []const u8, value: []const u8 };
        headers: []const Hdr,
    };
    const FakeCtx = struct { req: *const FakeReq };

    const req: FakeReq = .{
        .headers = &.{
            .{ .name = "X-Api-Key", .value = "secret" },
            .{ .name = "x-api-key", .value = "ignored-dup" },
            .{ .name = "X-Retry", .value = "3" },
        },
    };
    var ctx: FakeCtx = .{ .req = &req };
    const H = Headers(struct {
        x_api_key: []const u8,
        x_retry: u8 = 0,
        x_opt: ?[]const u8,
    });
    const hdrs = try H.fromRequestParts(&ctx);
    try std.testing.expectEqualStrings("secret", hdrs.value.x_api_key);
    try std.testing.expectEqual(@as(u8, 3), hdrs.value.x_retry);
    try std.testing.expectEqual(@as(?[]const u8, null), hdrs.value.x_opt);

    const MissingH = Headers(struct { x_missing: []const u8 });
    try std.testing.expectError(error.MissingHeader, MissingH.fromRequestParts(&ctx));

    const PathParams = @import("RouteTable.zig").PathParams;
    const FakePathCtx = struct {
        params: PathParams = .{},
        arena: std.mem.Allocator = std.testing.failing_allocator,
    };
    var pctx: FakePathCtx = .{};
    const OptPath = Path(struct { id: ?u64, tab: []const u8 = "overview" });
    const absent = try OptPath.fromRequestParts(&pctx);
    try std.testing.expectEqual(@as(?u64, null), absent.value.id);
    try std.testing.expectEqualStrings("overview", absent.value.tab);
    pctx.params.append("id", "99");
    const present = try OptPath.fromRequestParts(&pctx);
    try std.testing.expectEqual(@as(?u64, 99), present.value.id);
    try std.testing.expectEqualStrings("overview", present.value.tab);
    try std.testing.expectEqual(@as(usize, 0), OptPath.required_path_params.len);

    // Percent-encoded value scalars decode on the stack with ZERO arena allocations.
    const ReqPath = Path(struct { id: u64, flag: bool, opt: ?u32 });
    try std.testing.expectEqual(@as(usize, 2), ReqPath.required_path_params.len);
    try std.testing.expectEqualStrings("id", ReqPath.required_path_params[0]);
    try std.testing.expectEqualStrings("flag", ReqPath.required_path_params[1]);
    var enc_ctx: FakePathCtx = .{};
    enc_ctx.params.append("id", "%34%32");
    enc_ctx.params.append("flag", "%74rue");
    const enc_res = try ReqPath.fromRequestParts(&enc_ctx);
    try std.testing.expectEqual(@as(u64, 42), enc_res.value.id);
    try std.testing.expectEqual(true, enc_res.value.flag);
    try std.testing.expectEqual(@as(?u32, null), enc_res.value.opt);

    const enc_q = try parseUrlEncoded(
        struct { page: u32, ok: bool = false },
        std.testing.failing_allocator,
        "page=%37&ok=%31",
        null,
    );
    try std.testing.expectEqual(@as(u32, 7), enc_q.page);
    try std.testing.expectEqual(true, enc_q.ok);
}

test "content-type matching strips parameters and handles json/+json and form" {
    try std.testing.expectEqualStrings("application/json", mediaTypeOf("  application/json ; charset=utf-8 "));
    try std.testing.expectEqualStrings("text/plain", mediaTypeOf("text/plain"));

    try std.testing.expect(isJsonContentType("application/json"));
    try std.testing.expect(isJsonContentType("application/json; charset=utf-8"));
    try std.testing.expect(isJsonContentType("Application/JSON"));
    try std.testing.expect(isJsonContentType("application/problem+json"));
    try std.testing.expect(isJsonContentType("application/vnd.api+JSON"));
    try std.testing.expect(!isJsonContentType("text/json"));
    try std.testing.expect(!isJsonContentType("application/jsonp"));
    try std.testing.expect(!isJsonContentType("application/+json"));
    try std.testing.expect(!isJsonContentType("text/plain"));
    try std.testing.expect(!isJsonContentType(""));

    try std.testing.expect(isFormContentType("application/x-www-form-urlencoded"));
    try std.testing.expect(isFormContentType("application/x-www-form-urlencoded; charset=utf-8"));
    try std.testing.expect(isFormContentType("Application/X-WWW-Form-Urlencoded"));
    try std.testing.expect(isFormContentType("  application/x-www-form-urlencoded  "));
    try std.testing.expect(!isFormContentType("application/json"));
    try std.testing.expect(!isFormContentType("multipart/form-data; boundary=x"));
    try std.testing.expect(!isFormContentType(""));
}

test "wing_meta describes every built-in extractor and extraction clears stale extract_detail" {
    const P = struct { id: u64 };
    const Q = struct { page: u32 = 1 };
    const H = struct { x_api_key: []const u8 };
    const B = struct { name: []const u8 };

    try std.testing.expectEqual(Meta.Kind.path, Path(P).wing_meta.kind);
    try std.testing.expectEqual(P, Path(P).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.query, Query(Q).wing_meta.kind);
    try std.testing.expectEqual(Q, Query(Q).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.headers, Headers(H).wing_meta.kind);
    try std.testing.expectEqual(H, Headers(H).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.json, Json(B).wing_meta.kind);
    try std.testing.expectEqual(B, Json(B).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.json, JsonWith(B, .{ .ignore_unknown_fields = true }).wing_meta.kind);
    try std.testing.expectEqual(B, JsonWith(B, .{ .ignore_unknown_fields = true }).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.form, Form(B).wing_meta.kind);
    try std.testing.expectEqual(B, Form(B).wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.bytes, Bytes.wing_meta.kind);
    try std.testing.expectEqual([]const u8, Bytes.wing_meta.Payload);
    try std.testing.expectEqual(Meta.Kind.multipart, Multipart.wing_meta.kind);
    try std.testing.expectEqual(Meta.Kind.multipart, MultipartWith(.{ .max_parts = 4 }).wing_meta.kind);

    const context_mod = @import("context.zig");
    const PathParams = @import("RouteTable.zig").PathParams;
    const FakePathCtx = struct {
        params: PathParams = .{},
        arena: std.mem.Allocator = std.testing.failing_allocator,
        extract_detail: ?context_mod.ExtractDetail = null,
    };
    var ctx: FakePathCtx = .{
        .extract_detail = .{ .source = .query, .field = "stale" },
    };
    ctx.params.append("id", "42");
    _ = try Path(P).fromRequestParts(&ctx);
    try std.testing.expectEqual(@as(?context_mod.ExtractDetail, null), ctx.extract_detail);
}

test "parseUrlEncoded: OOM injection and fuzz robustness" {
    const Q = struct {
        page: u32 = 1,
        q: ?[]const u8,
        ok: bool = false,
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const parsed = try parseUrlEncoded(Q, arena_state.allocator(), "page=5&q=hello%20zig&ok=1", null);
            try std.testing.expectEqual(@as(u32, 5), parsed.page);
            try std.testing.expectEqualStrings("hello zig", parsed.q.?);
            try std.testing.expect(parsed.ok);
        }
    }.run, .{});

    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) !void {
            var raw_buf: [256]u8 = undefined;
            const raw = raw_buf[0..smith.slice(&raw_buf)];
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();

            var failed: []const u8 = "";
            _ = parseUrlEncoded(Q, arena_state.allocator(), raw, &failed) catch |err| switch (err) {
                error.MissingField, error.InvalidField => return,
                error.OutOfMemory => return err,
            };
        }
    }.testOne, .{});
}
