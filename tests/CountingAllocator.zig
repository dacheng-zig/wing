//! Thread-safe counting wrapper allocator for steady-state zero-allocation verification.

const std = @import("std");

const CountingAllocator = @This();

child: std.mem.Allocator,
alloc_count: std.atomic.Value(usize) = .init(0),
resize_count: std.atomic.Value(usize) = .init(0),
remap_count: std.atomic.Value(usize) = .init(0),
free_count: std.atomic.Value(usize) = .init(0),
bytes_allocated: std.atomic.Value(usize) = .init(0),

pub const Snapshot = struct {
    alloc_count: usize,
    resize_count: usize,
    remap_count: usize,
    free_count: usize,
    bytes_allocated: usize,
};

pub fn init(child: std.mem.Allocator) CountingAllocator {
    return .{ .child = child };
}

pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        },
    };
}

pub fn snapshot(self: *const CountingAllocator) Snapshot {
    return .{
        .alloc_count = self.alloc_count.load(.acquire),
        .resize_count = self.resize_count.load(.acquire),
        .remap_count = self.remap_count.load(.acquire),
        .free_count = self.free_count.load(.acquire),
        .bytes_allocated = self.bytes_allocated.load(.acquire),
    };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    _ = self.alloc_count.fetchAdd(1, .monotonic);
    _ = self.bytes_allocated.fetchAdd(len, .monotonic);
    return self.child.rawAlloc(len, alignment, ret_addr);
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    _ = self.resize_count.fetchAdd(1, .monotonic);
    return self.child.rawResize(memory, alignment, new_len, ret_addr);
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    _ = self.remap_count.fetchAdd(1, .monotonic);
    return self.child.rawRemap(memory, alignment, new_len, ret_addr);
}

fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
    _ = self.free_count.fetchAdd(1, .monotonic);
    self.child.rawFree(memory, alignment, ret_addr);
}
