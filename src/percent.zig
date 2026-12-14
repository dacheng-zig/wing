//! Zero-dependency RFC 3986 percent-decoding (L1).
//!
//! Shared by `extract` (`Path`, `Query`, `Form`) and `static` without introducing
//! lateral L4-to-L4 imports.

const std = @import("std");

pub const PercentError = error{
    InvalidEncoding,
    OutOfMemory,
};

/// Percent-decodes `raw` (mapping `'+'` to `' '` when `plus_as_space == true`).
/// Zero-copy fast path: borrows `raw` directly when no `%` (or `+`) is present.
pub fn percentDecode(
    arena: std.mem.Allocator,
    raw: []const u8,
    plus_as_space: bool,
) PercentError![]const u8 {
    const needles: []const u8 = if (plus_as_space) "%+" else "%";
    if (std.mem.findAny(u8, raw, needles) == null) return raw;

    const out = try arena.alloc(u8, raw.len);
    const n = decodeInto(out, raw, plus_as_space) catch |err| switch (err) {
        error.InvalidEncoding => return error.InvalidEncoding,
        error.NoSpaceLeft => unreachable,
    };
    return out[0..n];
}

/// Decodes `raw` with zero heap allocation.
/// Zero-copy fast path: returns `raw` borrowed directly when no `%` (or `+`) is present
/// (regardless of `buf.len`). Only writes into `buf` when escape decoding is required,
/// returning `error.NoSpaceLeft` if the decoded length exceeds `buf.len`.
pub fn percentDecodeBuf(
    buf: []u8,
    raw: []const u8,
    plus_as_space: bool,
) error{ InvalidEncoding, NoSpaceLeft }![]const u8 {
    const needles: []const u8 = if (plus_as_space) "%+" else "%";
    if (std.mem.findAny(u8, raw, needles) == null) return raw;
    const n = try decodeInto(buf, raw, plus_as_space);
    return buf[0..n];
}

fn decodeInto(
    out: []u8,
    raw: []const u8,
    plus_as_space: bool,
) error{ InvalidEncoding, NoSpaceLeft }!usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (n >= out.len) return error.NoSpaceLeft;
        const c = raw[i];
        if (plus_as_space and c == '+') {
            out[n] = ' ';
        } else if (c == '%') {
            if (i + 2 >= raw.len) return error.InvalidEncoding;
            const hi = hexVal(raw[i + 1]) orelse return error.InvalidEncoding;
            const lo = hexVal(raw[i + 2]) orelse return error.InvalidEncoding;
            out[n] = (@as(u8, hi) << 4) | lo;
            i += 2;
        } else {
            out[n] = c;
        }
        n += 1;
    }
    return n;
}

fn hexVal(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

test "percentDecode: borrow fast path, plus_as_space toggle, stack buf, and invalid hex" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = "hello+world";
    const borrowed = try percentDecode(arena, plain, false);
    try std.testing.expectEqual(plain.ptr, borrowed.ptr);

    try std.testing.expectEqualStrings("a b+c", try percentDecode(arena, "a+b%2Bc", true));
    try std.testing.expectEqualStrings("a+b c", try percentDecode(arena, "a+b%20c", false));
    try std.testing.expectError(error.InvalidEncoding, percentDecode(arena, "%2", false));
    try std.testing.expectError(error.InvalidEncoding, percentDecode(arena, "%zz", true));

    var stack_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a b", try percentDecodeBuf(&stack_buf, "a%20b", false));
    var tiny: [2]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, percentDecodeBuf(&tiny, "a%20b", false));
}

test "percentDecode: OOM injection and fuzz consistency" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const res = try percentDecode(arena_state.allocator(), "hello%20world+zig%21", true);
            try std.testing.expectEqualStrings("hello world zig!", res);
        }
    }.run, .{});

    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) !void {
            var in_buf: [128]u8 = undefined;
            const raw = in_buf[0..smith.slice(&in_buf)];
            const plus = smith.value(bool);

            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();

            var out_buf: [128]u8 = undefined;
            const r_alloc = percentDecode(arena_state.allocator(), raw, plus);
            const r_stack = percentDecodeBuf(&out_buf, raw, plus);
            if (r_alloc) |a| {
                const b = try r_stack;
                try std.testing.expect(a.len <= raw.len);
                try std.testing.expectEqualStrings(a, b);
            } else |err| {
                try std.testing.expectEqual(error.InvalidEncoding, err);
                try std.testing.expectError(error.InvalidEncoding, r_stack);
            }
        }
    }.testOne, .{});
}
