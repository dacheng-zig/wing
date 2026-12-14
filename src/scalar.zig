//! Scalar field parsing shared by the struct-binding extractors
//! (Query/Form/Path/Headers). One decode rule for every typed binder so
//! they stay consistent: integers, finite floats, bool, enums, `[]const u8`,
//! optionals thereof — plus any struct declaring `pub fn fromScalar(raw: []const u8) !T`.
//! Operates on an already-decoded string; transport decoding (URL percent-decoding)
//! is the caller's job.

const std = @import("std");

pub fn parseScalar(comptime T: type, raw: []const u8) !T {
    return parseScalarField(T, "", "", raw);
}

pub fn parseScalarField(
    comptime T: type,
    comptime struct_name: []const u8,
    comptime field_name: []const u8,
    raw: []const u8,
) !T {
    return switch (@typeInfo(T)) {
        .optional => |o| try parseScalarField(o.child, struct_name, field_name, raw),
        .int => std.fmt.parseInt(T, raw, 10),
        .float => blk: {
            const v = try std.fmt.parseFloat(T, raw);
            if (!std.math.isFinite(v)) return error.InvalidCharacter;
            break :blk v;
        },
        .bool => if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1"))
            true
        else if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0"))
            false
        else
            error.InvalidCharacter,
        .@"enum" => if (comptime hasFromScalar(T))
            T.fromScalar(raw)
        else
            std.meta.stringToEnum(T, raw) orelse error.InvalidCharacter,
        .pointer => if (T == []const u8) raw else unsupportedScalar(T, struct_name, field_name),
        .@"struct", .@"union" => if (comptime hasFromScalar(T))
            T.fromScalar(raw)
        else
            unsupportedScalar(T, struct_name, field_name),
        else => unsupportedScalar(T, struct_name, field_name),
    };
}

fn hasFromScalar(comptime T: type) bool {
    if (!@hasDecl(T, "fromScalar")) return false;
    return @typeInfo(@TypeOf(@field(T, "fromScalar"))) == .@"fn";
}

fn unsupportedScalar(
    comptime T: type,
    comptime struct_name: []const u8,
    comptime field_name: []const u8,
) noreturn {
    const loc = if (struct_name.len > 0 and field_name.len > 0)
        " for `" ++ struct_name ++ "." ++ field_name ++ "`"
    else
        "";
    @compileError("wing: unsupported Query/Form/Path/Headers field type " ++ @typeName(T) ++ loc ++
        " — supported: integers, finite floats, bool, enums, []const u8, optionals thereof, " ++
        "and struct/enum/union types declaring `pub fn fromScalar(raw: []const u8) !T`");
}

test "parseScalar: enums, finite floats, and optionals" {
    const Color = enum { red, green };
    try std.testing.expectEqual(Color.red, try parseScalar(Color, "red"));
    try std.testing.expectError(error.InvalidCharacter, parseScalar(Color, "blue"));
    try std.testing.expectEqual(@as(?u32, 7), try parseScalar(?u32, "7"));
    try std.testing.expectEqual(true, try parseScalar(bool, "1"));
    try std.testing.expectEqual(false, try parseScalar(bool, "0"));
    try std.testing.expectEqualStrings("hi", try parseScalar([]const u8, "hi"));
    try std.testing.expectEqual(@as(f64, 3.5), try parseScalar(f64, "3.5"));
    try std.testing.expectError(error.InvalidCharacter, parseScalar(f64, "nan"));
    try std.testing.expectError(error.InvalidCharacter, parseScalar(f64, "inf"));
    try std.testing.expectError(error.InvalidCharacter, parseScalar(f64, "-inf"));
}

test "parseScalar: fromScalar convention on structs" {
    const Wrapped = struct {
        n: u32,
        pub fn fromScalar(raw: []const u8) !@This() {
            return .{ .n = try std.fmt.parseInt(u32, raw, 10) };
        }
    };
    try std.testing.expectEqual(@as(u32, 7), (try parseScalar(Wrapped, "7")).n);
    try std.testing.expectEqual(@as(u32, 7), (try parseScalar(?Wrapped, "7")).?.n);
    try std.testing.expectError(error.InvalidCharacter, parseScalar(Wrapped, "x"));

    const Sort = enum {
        created_at,
        updated_at,
        pub fn fromScalar(raw: []const u8) !@This() {
            if (std.mem.eql(u8, raw, "created-at")) return .created_at;
            if (std.mem.eql(u8, raw, "updated-at")) return .updated_at;
            return error.InvalidCharacter;
        }
    };
    try std.testing.expectEqual(Sort.created_at, try parseScalar(Sort, "created-at"));
    try std.testing.expectError(error.InvalidCharacter, parseScalar(Sort, "created_at"));

    const Filter = union(enum) {
        all,
        id: u32,
        pub fn fromScalar(raw: []const u8) !@This() {
            if (std.mem.eql(u8, raw, "all")) return .all;
            return .{ .id = try std.fmt.parseInt(u32, raw, 10) };
        }
    };
    try std.testing.expectEqual(Filter.all, try parseScalar(Filter, "all"));
    try std.testing.expectEqual(Filter{ .id = 42 }, try parseScalar(Filter, "42"));
}
