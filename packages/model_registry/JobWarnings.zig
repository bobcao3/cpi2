const std = @import("std");
const SizeSink = @import("root.zig").SizeSink;
const Self = @This();

const Warning = struct { measurement: []const u8, actual: usize, threshold: usize };

a: std.mem.Allocator,
items: std.ArrayList(Warning) = .empty,

pub fn sink(self: *Self) SizeSink {
    return .{ .context = self, .notify = record };
}

fn record(context: ?*anyopaque, measurement: []const u8, actual: usize, threshold: usize) void {
    const self: *Self = @ptrCast(@alignCast(context.?));
    // A loader can report a label borrowed from its scratch arena.
    self.items.append(self.a, .{
        .measurement = self.a.dupe(u8, measurement) catch return,
        .actual = actual,
        .threshold = threshold,
    }) catch return;
}

pub fn deliver(self: Self, target: SizeSink) void {
    for (self.items.items) |item| target.report(item.measurement, item.actual, item.threshold);
}
