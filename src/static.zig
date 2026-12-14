//! Lightweight static file serving handler built on `falcon.Response.sendFile` (L4).
//!
//! Designed for local development and lightweight local/embedded assets (intentionally
//! omits ETag / Last-Modified / 304 / Range; put a CDN or reverse proxy such as Nginx
//! or Cloudflare in front of heavy production static traffic).
//!
//! - Imports `percent.zig` (L1) directly (no lateral L4-to-L4 coupling to `extract.zig`).
//! - Opens `root_dir` per request via `ctx.io` in `handler`/`serveFromDir` so offline
//!   tooling (such as OpenAPI generators) can build routers without touching the filesystem
//!   and no directory FD is held across moves; use `serveFromOpenDir` with a pre-opened
//!   `std.Io.Dir` in `AppState` to avoid per-request `openDir` for hot local roots.
//! - Walks path segments inside `root_dir` with `.follow_symlinks = false` (blocking symlink
//!   escapes), closes the directory FD BEFORE `ctx.res.sendFile()` (halving peak FD usage),
//!   rejects dotfiles (`seg[0] == '.'`), and propagates `error.Canceled` / FD exhaustion errors
//!   instead of disguising them as `404 Not Found`.

const std = @import("std");
const builtin = @import("builtin");
const context_mod = @import("context.zig");
const percent = @import("percent.zig");

/// Returns a route handler serving files from compile-time `root_dir` for a wildcard
/// route capturing `*path` (e.g. `router.static("/assets", "public")`).
pub fn handler(
    comptime State: type,
    comptime root_dir: []const u8,
) fn (*context_mod.Context(State)) anyerror!void {
    return handlerForParam(State, root_dir, "path");
}

/// Like `handler`, reading the relative file path from wildcard parameter `param_name`.
pub fn handlerForParam(
    comptime State: type,
    comptime root_dir: []const u8,
    comptime param_name: []const u8,
) fn (*context_mod.Context(State)) anyerror!void {
    return struct {
        fn serve(ctx: *context_mod.Context(State)) anyerror!void {
            const raw_rel = ctx.params.get(param_name) orelse return error.NotFound;
            return serveFromDir(ctx, root_dir, raw_rel);
        }
    }.serve;
}

/// Serves a percent-encoded relative path `raw_rel` from a runtime-specified `root_dir` path.
/// Opens and closes `root_dir` per request (releasing the directory FD BEFORE `sendFile`).
pub fn serveFromDir(ctx: anytype, root_dir: []const u8, raw_rel: []const u8) anyerror!void {
    var stack_rel: [512]u8 = undefined;
    const rel = try decodeAndValidateRel(ctx.arena, &stack_rel, raw_rel);

    var root = std.Io.Dir.cwd().openDir(ctx.io, root_dir, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound, error.NotDir, error.AccessDenied => {
            std.log.scoped(.wing).warn("static: cannot open root_dir '{s}': {t}", .{ root_dir, err });
            return error.NotFound;
        },
        else => return mapFsError(err),
    };
    // Release root directory FD BEFORE transferring the file so slow downloads hold only 1 FD.
    const file = blk: {
        defer root.close(ctx.io);
        break :blk try openSafeFileFromDir(ctx.io, root, rel);
    };
    defer file.close(ctx.io);

    try sendOpenedFile(ctx, file, rel);
}

/// Serves a percent-encoded relative path `raw_rel` from an already-opened `std.Io.Dir`
/// (borrowed; caller retains ownership of `root` across requests, e.g. stored in `AppState`).
/// Avoids per-request `openDir(cwd, root_dir)` + `close` overhead for hot static roots.
pub fn serveFromOpenDir(ctx: anytype, root: std.Io.Dir, raw_rel: []const u8) anyerror!void {
    var stack_rel: [512]u8 = undefined;
    const rel = try decodeAndValidateRel(ctx.arena, &stack_rel, raw_rel);

    const file = try openSafeFileFromDir(ctx.io, root, rel);
    defer file.close(ctx.io);

    try sendOpenedFile(ctx, file, rel);
}

fn decodeAndValidateRel(
    arena: std.mem.Allocator,
    stack_rel: *[512]u8,
    raw_rel: []const u8,
) anyerror![]const u8 {
    const rel = percent.percentDecodeBuf(stack_rel, raw_rel, false) catch |err| switch (err) {
        error.InvalidEncoding => return error.NotFound,
        error.NoSpaceLeft => percent.percentDecode(arena, raw_rel, false) catch |inner| switch (inner) {
            error.InvalidEncoding => return error.NotFound,
            error.OutOfMemory => return error.OutOfMemory,
        },
    };
    if (!pathIsSafe(rel)) return error.NotFound;
    return rel;
}

fn sendOpenedFile(ctx: anytype, file: std.Io.File, rel: []const u8) anyerror!void {
    const st = file.stat(ctx.io) catch |err| return mapFsError(err);
    if (st.kind != .file) return error.NotFound;

    if (!ctx.res.hasHeader("content-type")) {
        try ctx.res.setHeader("Content-Type", contentTypeOf(rel));
    }
    try ctx.res.sendFile(.ok, file, 0, st.size);
}

/// Opens `rel` under borrowed `root` component-by-component with `.follow_symlinks = false`,
/// closing every intermediate directory FD before returning the opened regular file.
fn openSafeFileFromDir(io: std.Io, root: std.Io.Dir, rel: []const u8) anyerror!std.Io.File {
    var it = std.mem.splitScalar(u8, rel, '/');
    var seg = it.next() orelse return error.NotFound;

    var cur = root;
    var owns_cur = false;
    defer if (owns_cur) cur.close(io);

    while (it.next()) |next_seg| {
        const sub = cur.openDir(io, seg, .{ .follow_symlinks = false }) catch |err|
            return mapFsError(err);
        if (owns_cur) cur.close(io);
        cur = sub;
        owns_cur = true;
        seg = next_seg;
    }

    return cur.openFile(io, seg, .{
        .follow_symlinks = false,
        .allow_directory = false,
    }) catch |err| return mapFsError(err);
}

fn mapFsError(err: anyerror) anyerror {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        error.AccessDenied,
        => error.NotFound,
        else => err,
    };
}

/// Rejects traversal (`.`, `..`), dotfiles (`.env`, `.git`, ...), absolute paths,
/// backslashes, NUL / ASCII control characters, and empty segments. On Windows also
/// rejects `:` (drive letters / NTFS ADS), trailing dots/spaces, and reserved device names.
pub fn pathIsSafe(rel: []const u8) bool {
    return pathIsSafeForOs(rel, builtin.target.os.tag == .windows);
}

fn pathIsSafeForOs(rel: []const u8, comptime is_windows: bool) bool {
    if (rel.len == 0) return false;
    if (rel[0] == '/' or rel[rel.len - 1] == '/') return false;
    for (rel) |c| {
        if (c < 0x20 or c == 0x7f or c == '\\') return false;
        if (is_windows and c == ':') return false;
    }
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or seg[0] == '.') return false;
        if (is_windows) {
            const last = seg[seg.len - 1];
            if (last == '.' or last == ' ') return false;
            if (isWindowsReservedName(seg)) return false;
        }
    }
    return true;
}

fn isWindowsReservedName(seg: []const u8) bool {
    const stem = if (std.mem.findScalar(u8, seg, '.')) |dot| seg[0..dot] else seg;
    if (stem.len == 3) {
        return std.ascii.eqlIgnoreCase(stem, "CON") or
            std.ascii.eqlIgnoreCase(stem, "PRN") or
            std.ascii.eqlIgnoreCase(stem, "AUX") or
            std.ascii.eqlIgnoreCase(stem, "NUL");
    }
    if (stem.len == 4) {
        const d = stem[3];
        if (d < '1' or d > '9') return false;
        return std.ascii.eqlIgnoreCase(stem[0..3], "COM") or
            std.ascii.eqlIgnoreCase(stem[0..3], "LPT");
    }
    return false;
}

const mime_types = std.StaticStringMap([]const u8).initComptime(.{
    .{ ".html", "text/html; charset=utf-8" },
    .{ ".htm", "text/html; charset=utf-8" },
    .{ ".css", "text/css; charset=utf-8" },
    .{ ".js", "text/javascript; charset=utf-8" },
    .{ ".mjs", "text/javascript; charset=utf-8" },
    .{ ".json", "application/json" },
    .{ ".map", "application/json" },
    .{ ".webmanifest", "application/manifest+json" },
    .{ ".xml", "application/xml" },
    .{ ".txt", "text/plain; charset=utf-8" },
    .{ ".csv", "text/csv; charset=utf-8" },
    .{ ".md", "text/markdown; charset=utf-8" },
    .{ ".svg", "image/svg+xml" },
    .{ ".png", "image/png" },
    .{ ".jpg", "image/jpeg" },
    .{ ".jpeg", "image/jpeg" },
    .{ ".gif", "image/gif" },
    .{ ".webp", "image/webp" },
    .{ ".avif", "image/avif" },
    .{ ".ico", "image/x-icon" },
    .{ ".woff", "font/woff" },
    .{ ".woff2", "font/woff2" },
    .{ ".ttf", "font/ttf" },
    .{ ".otf", "font/otf" },
    .{ ".mp3", "audio/mpeg" },
    .{ ".ogg", "audio/ogg" },
    .{ ".wav", "audio/wav" },
    .{ ".mp4", "video/mp4" },
    .{ ".webm", "video/webm" },
    .{ ".wasm", "application/wasm" },
    .{ ".pdf", "application/pdf" },
});

/// Case-insensitive O(1) extension -> MIME Content-Type lookup.
pub fn contentTypeOf(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0 or ext.len > 16) return "application/octet-stream";
    var lower_buf: [16]u8 = undefined;
    for (ext, 0..) |c, i| {
        lower_buf[i] = std.ascii.toLower(c);
    }
    return mime_types.get(lower_buf[0..ext.len]) orelse "application/octet-stream";
}

test "static.pathIsSafe rejects traversal, dotfiles, backslash, NUL, and empty segments" {
    try std.testing.expect(pathIsSafe("css/site.css"));
    try std.testing.expect(pathIsSafe("a/b/c.JS"));
    try std.testing.expect(!pathIsSafe(""));
    try std.testing.expect(!pathIsSafe("/abs"));
    try std.testing.expect(!pathIsSafe("dir/"));
    try std.testing.expect(!pathIsSafe("../etc/passwd"));
    try std.testing.expect(!pathIsSafe("a/../../b"));
    try std.testing.expect(!pathIsSafe("./secret"));
    try std.testing.expect(!pathIsSafe(".env"));
    try std.testing.expect(!pathIsSafe("sub/.git/config"));
    try std.testing.expect(!pathIsSafe("a//b"));
    try std.testing.expect(!pathIsSafe("a\\..\\b"));
    try std.testing.expect(!pathIsSafe("a\x00b.txt"));
    try std.testing.expect(!pathIsSafe("a\nb.txt"));
    try std.testing.expect(!pathIsSafe("a\rb.txt"));
    try std.testing.expect(!pathIsSafe("a\x7fb.txt"));

    // Windows-specific hazards: ADS/colon, trailing dot/space, reserved device names.
    try std.testing.expect(pathIsSafeForOs("assets/app.js", true));
    try std.testing.expect(!pathIsSafeForOs("secret.txt::$DATA", true));
    try std.testing.expect(!pathIsSafeForOs("C:boot.ini", true));
    try std.testing.expect(!pathIsSafeForOs("file.txt.", true));
    try std.testing.expect(!pathIsSafeForOs("file.txt ", true));
    try std.testing.expect(!pathIsSafeForOs("sub/CON.txt", true));
    try std.testing.expect(!pathIsSafeForOs("nul", true));
    try std.testing.expect(!pathIsSafeForOs("COM1", true));
    try std.testing.expect(pathIsSafeForOs("COM0", true));
}

test "static.contentTypeOf is case-insensitive" {
    try std.testing.expectEqualStrings("text/css; charset=utf-8", contentTypeOf("a/b.CSS"));
    try std.testing.expectEqualStrings("image/png", contentTypeOf("LOGO.PNG"));
    try std.testing.expectEqualStrings("audio/mpeg", contentTypeOf("clip.MP3"));
    try std.testing.expectEqualStrings("application/octet-stream", contentTypeOf("a/b.unknown"));
    try std.testing.expectEqualStrings("application/octet-stream", contentTypeOf("a/b.superlongextensionname"));
}

test "static.mapFsError propagates Canceled and resource errors while mapping NotFound" {
    try std.testing.expectEqual(error.Canceled, mapFsError(error.Canceled));
    try std.testing.expectEqual(error.NotFound, mapFsError(error.FileNotFound));
    try std.testing.expectEqual(error.NotFound, mapFsError(error.SymLinkLoop));
    try std.testing.expectEqual(error.ProcessFdQuotaExceeded, mapFsError(error.ProcessFdQuotaExceeded));
}
