//! Pure `multipart/form-data` parser (RFC 7578 / RFC 2046 §5.1.1, L4).
//!
//! - Uses a `[74]u8` stack delimiter buffer (zero arena allocation for delimiter).
//! - Validates RFC 2046 boundary suffix (`[SP|HTAB]*(\r\n|--)`) so payload bytes containing
//!   `\r\n--<boundary>suffix` never cause false truncation.
//! - Bounds part-header scanning to `max_part_header_bytes + 4` BEFORE searching for `\r\n\r\n`.
//! - Supports `\"`/`\\` escapes in quoted parameters, rejects duplicate `Content-Disposition`
//!   and empty `name=""`.
//! - Lifetime: all `Part` slices borrow `body` / `arena` (request lifetime).

const std = @import("std");

pub const default_max_bytes: usize = 4 * 1024 * 1024; // 4 MiB
pub const default_max_parts: usize = 128;
pub const default_max_part_header_bytes: usize = 4 * 1024; // 4 KiB

pub const Error = error{InvalidMultipartBody};

pub const Part = struct {
    /// Form-field name from `Content-Disposition` (always non-empty).
    name: []const u8,
    /// Present iff the part is a file upload.
    filename: ?[]const u8 = null,
    /// Part's own `Content-Type` header, when sent.
    content_type: ?[]const u8 = null,
    /// Raw payload borrowing the collected body buffer (request lifetime).
    data: []const u8,
};

pub fn boundaryOf(ct: []const u8) ?[]const u8 {
    var it: ParamIterator = .{ .rest = ct };
    _ = it.next();
    while (it.nextParam()) |param| {
        if (std.ascii.eqlIgnoreCase(param.key, "boundary")) {
            const v = unquote(param.value);
            return if (isValidBoundary(v)) v else null;
        }
    }
    return null;
}

/// RFC 2046 §5.1.1: 1..70 `bchars` (no trailing space).
fn isValidBoundary(b: []const u8) bool {
    if (b.len == 0 or b.len > 70) return false;
    if (b[b.len - 1] == ' ') return false;
    for (b) |c| {
        const ok = (c >= '0' and c <= '9') or
            (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            switch (c) {
                '\'', '(', ')', '+', '_', ',', '-', '.', '/', ':', '=', '?', ' ' => true,
                else => false,
            };
        if (!ok) return false;
    }
    return true;
}

fn hasValidBoundaryTail(body: []const u8, after_delim: usize) bool {
    var p = after_delim;
    while (p < body.len and (body[p] == ' ' or body[p] == '\t')) p += 1;
    if (std.mem.startsWith(u8, body[p..], "--")) return true;
    if (std.mem.startsWith(u8, body[p..], "\r\n")) return true;
    return false;
}

fn findBoundary(body: []const u8, start: usize, delim: []const u8) ?usize {
    var search_from = start;
    while (std.mem.findPos(u8, body, search_from, delim)) |idx| {
        if (hasValidBoundaryTail(body, idx + delim.len)) return idx;
        search_from = idx + 1;
    }
    return null;
}

pub fn parseBounded(
    arena: std.mem.Allocator,
    body: []const u8,
    boundary: []const u8,
    max_parts: usize,
    max_part_header_bytes: usize,
) error{ InvalidMultipartBody, OutOfMemory }![]const Part {
    if (boundary.len == 0 or boundary.len > 70) return error.InvalidMultipartBody;
    var delim_buf: [74]u8 = undefined;
    @memcpy(delim_buf[0..4], "\r\n--");
    @memcpy(delim_buf[4 .. 4 + boundary.len], boundary);
    const delim = delim_buf[0 .. 4 + boundary.len];
    const first_delim = delim[2..];

    // Pre-size for common small forms to avoid bump-arena realloc waste.
    var parts = try std.ArrayList(Part).initCapacity(arena, @min(max_parts, 8));

    var pos: usize = 0;
    if (std.mem.startsWith(u8, body, first_delim) and hasValidBoundaryTail(body, first_delim.len)) {
        pos = first_delim.len;
    } else if (findBoundary(body, 0, delim)) |i| {
        pos = i + delim.len;
    } else return error.InvalidMultipartBody;

    while (true) {
        while (pos < body.len and (body[pos] == ' ' or body[pos] == '\t')) pos += 1;
        if (std.mem.startsWith(u8, body[pos..], "--")) break;
        if (!std.mem.startsWith(u8, body[pos..], "\r\n")) return error.InvalidMultipartBody;
        pos += 2;

        if (parts.items.len >= max_parts) return error.InvalidMultipartBody;

        // Bound the header search window BEFORE scanning to prevent multi-MiB CPU DoS.
        const hdr_window_end = @min(body.len, pos +| max_part_header_bytes +| 4);
        const rel_hdr_end = std.mem.find(u8, body[pos..hdr_window_end], "\r\n\r\n") orelse
            return error.InvalidMultipartBody;
        if (rel_hdr_end > max_part_header_bytes) return error.InvalidMultipartBody;
        const hdr_end = pos + rel_hdr_end;

        var part = try parsePartHeaders(arena, body[pos..hdr_end]);
        // RFC 2046 §5.1.1: `\r\n\r\n` terminates the header block; the part payload begins at
        // `hdr_end + 4` and ends before the next `\r\n--<boundary>`. Starting the boundary search
        // at `body_start` handles standard empty parts (`\r\n\r\n\r\n--<boundary>`) without
        // falsely truncating payloads that begin with `--<boundary>`.
        const body_start = hdr_end + 4;
        const data_end = findBoundary(body, body_start, delim) orelse
            return error.InvalidMultipartBody;
        part.data = body[body_start..data_end];
        try parts.append(arena, part);
        pos = data_end + delim.len;
    }
    return parts.items;
}

fn parsePartHeaders(arena: std.mem.Allocator, raw: []const u8) error{ InvalidMultipartBody, OutOfMemory }!Part {
    var name: ?[]const u8 = null;
    var filename: ?[]const u8 = null;
    var content_type: ?[]const u8 = null;
    var saw_disposition = false;
    var saw_content_type = false;

    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse
            return error.InvalidMultipartBody;
        const hname = std.mem.trim(u8, line[0..colon], " \t");
        const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(hname, "content-disposition")) {
            if (saw_disposition) return error.InvalidMultipartBody;
            saw_disposition = true;

            var it: ParamIterator = .{ .rest = hval };
            const disp = std.mem.trim(u8, it.next() orelse "", " \t");
            if (!std.ascii.eqlIgnoreCase(disp, "form-data")) return error.InvalidMultipartBody;
            while (it.nextParam()) |param| {
                if (it.malformed) return error.InvalidMultipartBody;
                if (std.ascii.eqlIgnoreCase(param.key, "name")) {
                    if (name != null) return error.InvalidMultipartBody;
                    name = try unquoteEscaped(arena, param.value);
                } else if (std.ascii.eqlIgnoreCase(param.key, "filename")) {
                    if (filename != null) return error.InvalidMultipartBody;
                    filename = try unquoteEscaped(arena, param.value);
                }
            }
            if (it.malformed) return error.InvalidMultipartBody;
        } else if (std.ascii.eqlIgnoreCase(hname, "content-type")) {
            if (saw_content_type) return error.InvalidMultipartBody;
            saw_content_type = true;
            content_type = hval;
        }
    }
    const final_name = name orelse return error.InvalidMultipartBody;
    if (final_name.len == 0) return error.InvalidMultipartBody;
    return .{
        .name = final_name,
        .filename = filename,
        .content_type = content_type,
        .data = "",
    };
}

const ParamIterator = struct {
    const Param = struct { key: []const u8, value: []const u8 };

    rest: []const u8,
    malformed: bool = false,

    fn nextParam(self: *ParamIterator) ?Param {
        while (self.next()) |raw| {
            const eq = std.mem.findScalar(u8, raw, '=') orelse continue;
            return .{
                .key = std.mem.trim(u8, raw[0..eq], " \t"),
                .value = std.mem.trim(u8, raw[eq + 1 ..], " \t"),
            };
        }
        return null;
    }

    fn next(self: *ParamIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var in_quotes = false;
        var i: usize = 0;
        while (i < self.rest.len) : (i += 1) {
            const c = self.rest[i];
            if (in_quotes and c == '\\') {
                if (i + 1 >= self.rest.len) {
                    self.malformed = true;
                    break;
                }
                i += 1;
                continue;
            }
            switch (c) {
                '"' => in_quotes = !in_quotes,
                ';' => if (!in_quotes) break,
                else => {},
            }
        }
        if (in_quotes) self.malformed = true;
        const out = self.rest[0..i];
        self.rest = if (i < self.rest.len) self.rest[i + 1 ..] else self.rest[0..0];
        return out;
    }
};

fn unquote(v: []const u8) []const u8 {
    if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') return v[1 .. v.len - 1];
    return v;
}

fn unquoteEscaped(arena: std.mem.Allocator, v: []const u8) error{ InvalidMultipartBody, OutOfMemory }![]const u8 {
    if (v.len == 0) return v;
    if (v[0] != '"') {
        for (v) |c| {
            if (c < 0x20 or c == 0x7f or c == '"') return error.InvalidMultipartBody;
        }
        return v;
    }
    if (v.len < 2 or v[v.len - 1] != '"') return error.InvalidMultipartBody;

    // Validate strict RFC 9110 §5.6.4 quoted-string: no unescaped interior '"' and no dangling '\'.
    var has_escape = false;
    var i: usize = 1;
    while (i < v.len) : (i += 1) {
        const c = v[i];
        if (c == '\\') {
            has_escape = true;
            if (i + 1 >= v.len - 1) return error.InvalidMultipartBody; // escapes closing '"' or EOF
            i += 1;
        } else if (c == '"') {
            if (i != v.len - 1) return error.InvalidMultipartBody;
            break;
        }
    }
    if (i != v.len - 1) return error.InvalidMultipartBody;

    const inner = v[1 .. v.len - 1];
    if (!has_escape) return inner;
    var out = try arena.alloc(u8, inner.len);
    var n: usize = 0;
    var j: usize = 0;
    while (j < inner.len) : (j += 1) {
        if (inner[j] == '\\') {
            j += 1;
        }
        out[n] = inner[j];
        n += 1;
    }
    return out[0..n];
}

// ── Tests ────────────────────────────────────────────────────────────────

const t = std.testing;

fn testParse(arena: std.mem.Allocator, body: []const u8) ![]const Part {
    return parseBounded(arena, body, "XX", default_max_parts, default_max_part_header_bytes);
}

test "multipart: text field + file part, zero-copy data" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = "--XX\r\n" ++
        "content-disposition: form-data; name=\"note\"\r\n" ++
        "\r\n" ++
        "hello\r\n" ++
        "--XX\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"a;b.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "line1\r\nline2\r\n" ++
        "--XX--\r\n";
    const parts = try testParse(arena, body);

    try t.expectEqual(@as(usize, 2), parts.len);
    try t.expectEqualStrings("note", parts[0].name);
    try t.expectEqual(@as(?[]const u8, null), parts[0].filename);
    try t.expectEqualStrings("hello", parts[0].data);
    try t.expectEqualStrings("a;b.txt", parts[1].filename.?);
    try t.expectEqualStrings("text/plain", parts[1].content_type.?);
    try t.expectEqualStrings("line1\r\nline2", parts[1].data);
    const off = std.mem.find(u8, body, "hello").?;
    try t.expectEqual(body.ptr + off, parts[0].data.ptr);
}

test "multipart: boundary prefix inside payload, escaped quotes, duplicate disposition, and empty name" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Payload contains `\r\n--XXfoo` which must NOT truncate the part.
    const tricky = "preamble\r\n--XXnotyet\r\n--XX\r\n" ++
        "Content-Disposition: form-data; name=\"doc\"; filename=\"a\\\";b.txt\"\r\n" ++
        "\r\n" ++
        "before\r\n--XXfoo\r\nafter\r\n" ++
        "--XX--\r\n";
    const parts = try testParse(arena, tricky);
    try t.expectEqual(@as(usize, 1), parts.len);
    try t.expectEqualStrings("a\";b.txt", parts[0].filename.?);
    try t.expectEqualStrings("before\r\n--XXfoo\r\nafter", parts[0].data);

    // Duplicate Content-Disposition rejected.
    const dup_disp = "--XX\r\nContent-Disposition: form-data; name=\"a\"\r\n" ++
        "Content-Disposition: form-data; name=\"b\"\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, dup_disp));

    // Empty name="" rejected.
    const empty_name = "--XX\r\nContent-Disposition: form-data; name=\"\"\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, empty_name));

    // OWS around '=' in boundary parameter accepted; trailing space rejected.
    try t.expectEqualStrings("abc", boundaryOf("multipart/form-data; boundary = \"abc\"").?);
    try t.expectEqual(@as(?[]const u8, null), boundaryOf("multipart/form-data; boundary=\"abc \""));

    // Payload beginning with `--<boundary>\r\n` must NOT be falsely truncated as an empty part,
    // while standard RFC 7578 empty parts (`\r\n\r\n\r\n--<boundary>`) decode to `""`.
    const starts_with_dash = "--XX\r\nContent-Disposition: form-data; name=\"raw\"\r\n\r\n--XX\r\nkeep\r\n" ++
        "--XX\r\nContent-Disposition: form-data; name=\"empty\"\r\n\r\n\r\n--XX--\r\n";
    const edge_parts = try testParse(arena, starts_with_dash);
    try t.expectEqual(@as(usize, 2), edge_parts.len);
    try t.expectEqualStrings("--XX\r\nkeep", edge_parts[0].data);
    try t.expectEqualStrings("", edge_parts[1].data);

    // Duplicate name / filename / Content-Type and unterminated quoted strings rejected.
    const dup_name = "--XX\r\nContent-Disposition: form-data; name=\"a\"; name=\"b\"\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, dup_name));
    const dup_ct = "--XX\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Type: text/plain\r\nContent-Type: text/html\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, dup_ct));
    const bad_quote = "--XX\r\nContent-Disposition: form-data; name=\"unterminated\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, bad_quote));
    const escaped_close = "--XX\r\nContent-Disposition: form-data; name=\"a\\\"\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, escaped_close));
    const interior_quote = "--XX\r\nContent-Disposition: form-data; name=\"a\"junk\"\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, interior_quote));
    const unquoted_quote = "--XX\r\nContent-Disposition: form-data; name=bad\"val\r\n\r\n1\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, testParse(arena, unquoted_quote));

    // Escaped trailing backslash (`\\`) before closing quote is valid and decodes to single `\`.
    const valid_backslash = "--XX\r\nContent-Disposition: form-data; name=\"doc\"; filename=\"a\\\\\"\r\n\r\n1\r\n--XX--\r\n";
    const bs_parts = try testParse(arena, valid_backslash);
    try t.expectEqualStrings("a\\", bs_parts[0].filename.?);
}

test "multipart: enforces max_parts, max_part_header_bytes, and 70-byte boundary limit" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const two_parts = "--XX\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
        "--XX\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n2\r\n--XX--\r\n";
    try t.expectError(error.InvalidMultipartBody, parseBounded(arena, two_parts, "XX", 1, 4096));
    try t.expectError(error.InvalidMultipartBody, parseBounded(arena, two_parts, "XX", 10, 10));

    var long_boundary: [71]u8 = @splat('a');
    var ct_buf: [128]u8 = undefined;
    const ct = try std.fmt.bufPrint(&ct_buf, "multipart/form-data; boundary={s}", .{&long_boundary});
    try t.expectEqual(@as(?[]const u8, null), boundaryOf(ct));
}

test "multipart: OOM injection and fuzz robustness" {
    try std.testing.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const body =
                "--B\r\nContent-Disposition: form-data; name=\"p1\"; filename=\"a\\\"b\"\r\n\r\n1\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p2\"\r\n\r\n2\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p3\"\r\n\r\n3\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p4\"\r\n\r\n4\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p5\"\r\n\r\n5\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p6\"\r\n\r\n6\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p7\"\r\n\r\n7\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p8\"\r\n\r\n8\r\n" ++
                "--B\r\nContent-Disposition: form-data; name=\"p9\"\r\n\r\n9\r\n" ++
                "--B--\r\n";
            const parts = try parseBounded(arena_state.allocator(), body, "B", 16, 1024);
            try t.expectEqual(@as(usize, 9), parts.len);
        }
    }.run, .{});

    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) !void {
            var ct_buf: [128]u8 = undefined;
            const ct = ct_buf[0..smith.slice(&ct_buf)];
            const maybe_b = boundaryOf(ct);
            if (maybe_b) |b| {
                try t.expect(b.len > 0 and b.len <= 70);
            }

            var body_buf: [512]u8 = undefined;
            const body = body_buf[0..smith.slice(&body_buf)];
            const boundary = maybe_b orelse "B";

            var arena_state = std.heap.ArenaAllocator.init(t.allocator);
            defer arena_state.deinit();

            const parts = parseBounded(arena_state.allocator(), body, boundary, 16, 256) catch |err| switch (err) {
                error.InvalidMultipartBody => return,
                error.OutOfMemory => return err,
            };
            try t.expect(parts.len <= 16);
            for (parts) |p| {
                try t.expect(p.name.len > 0);
                try t.expect(p.data.len <= body.len);
            }
        }
    }.testOne, .{});
}
