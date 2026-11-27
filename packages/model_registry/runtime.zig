const std = @import("std");
const c = @import("registry_bridge");

pub const safepoint_limit = 1000000;

pub fn check(status: c_int) !void {
    return switch (status) {
        0 => {},
        1 => error.OutOfMemory,
        2 => error.RegistryHeapLimit,
        3 => error.RegistryExecutionLimit,
        4 => error.RegistrySyntax,
        5 => error.RegistryRuntime,
        6 => error.InvalidRegistryShape,
        7 => error.UnknownField,
        8 => error.InvalidRegistryNumber,
        10 => error.RegistryCycle,
        11 => error.RegistryMetatable,
        else => unreachable,
    };
}

pub fn allocate(ud: ?*anyopaque, ptr: ?*anyopaque, old_size: usize, size: usize) callconv(.c) ?*anyopaque {
    const a: *std.mem.Allocator = @ptrCast(@alignCast(ud.?));
    const alignment: std.mem.Alignment = .@"16";
    if (size == 0) {
        if (ptr) |p| a.rawFree(@as([*]u8, @ptrCast(p))[0..old_size], alignment, @returnAddress());
        return null;
    }
    if (ptr) |p| {
        const old = @as([*]u8, @ptrCast(p))[0..old_size];
        if (a.rawResize(old, alignment, size, @returnAddress())) return p;
        const next = a.rawAlloc(size, alignment, @returnAddress()) orelse return null;
        @memcpy(next[0..@min(size, old_size)], old[0..@min(size, old_size)]);
        a.rawFree(old, alignment, @returnAddress());
        return next;
    }
    return a.rawAlloc(size, alignment, @returnAddress());
}

export fn cpi_registry_compile(raw: *c.cpi_registry_runtime, source: [*]const u8, length: usize, size: *usize) ?[*]u8 {
    const a: *std.mem.Allocator = @ptrCast(@alignCast(raw.allocator.?));
    const code = @import("agent").compileBytecode(a.*, source[0..length]) catch {
        size.* = 0;
        return null;
    };
    size.* = code.len;
    return code.ptr;
}
