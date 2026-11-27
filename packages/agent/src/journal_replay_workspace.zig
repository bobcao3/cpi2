//! A chunk-local bump heap. Grow a slab only when it has no live slices:
//! parsed transactions borrow these addresses until the chunk is recycled.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Fixed = std.heap.FixedBufferAllocator;
const Alignment = std.mem.Alignment;
const Self = @This();

gpa: Allocator,
slabs: [2]Fixed = @splat(.init(&.{})),

pub const initial_capacity = 1024 * 1024;
const max_slab_capacity = 8 * initial_capacity;

pub fn deinit(self: *Self) void {
    for (self.slabs) |slab| self.gpa.free(slab.buffer);
}

pub fn reset(self: *Self) void {
    for (&self.slabs) |*slab| slab.reset();
    // Prefer the larger slab on the next pass to leave fewer chunks split.
    if (self.slabs[1].buffer.len > self.slabs[0].buffer.len) std.mem.swap(Fixed, &self.slabs[0], &self.slabs[1]);
}

pub fn owns(self: *Self, ptr: [*]u8) bool {
    return self.slabs[0].ownsPtr(ptr) or self.slabs[1].ownsPtr(ptr);
}

pub fn allocator(self: *Self) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Self = @ptrCast(@alignCast(ctx));
    if (len > max_slab_capacity) return self.gpa.rawAlloc(len, alignment, ra);
    for (&self.slabs) |*slab| {
        if (Fixed.alloc(slab, len, alignment, ra)) |ptr| return ptr;
        if (slab.end_index != 0) continue;
        const needed = std.math.add(usize, len, alignment.toByteUnits() - 1) catch break;
        if (needed > max_slab_capacity) break;
        const capacity = @max(initial_capacity, std.math.ceilPowerOfTwoAssert(usize, needed));
        const fresh = self.gpa.alloc(u8, capacity) catch break;
        self.gpa.free(slab.buffer);
        slab.* = .init(fresh);
        return slab.allocator().rawAlloc(len, alignment, ra);
    }
    return self.gpa.rawAlloc(len, alignment, ra);
}

fn resize(ctx: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const self: *Self = @ptrCast(@alignCast(ctx));
    for (&self.slabs) |*slab| {
        if (slab.ownsPtr(bytes.ptr)) return slab.allocator().rawResize(bytes, alignment, len, ra);
    }
    return self.gpa.rawResize(bytes, alignment, len, ra);
}

fn remap(ctx: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const self: *Self = @ptrCast(@alignCast(ctx));
    for (&self.slabs) |*slab| {
        if (slab.ownsPtr(bytes.ptr)) return slab.allocator().rawRemap(bytes, alignment, len, ra);
    }
    return self.gpa.rawRemap(bytes, alignment, len, ra);
}

fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    for (&self.slabs) |*slab| {
        if (slab.ownsPtr(bytes.ptr)) return slab.allocator().rawFree(bytes, alignment, ra);
    }
    self.gpa.rawFree(bytes, alignment, ra);
}
