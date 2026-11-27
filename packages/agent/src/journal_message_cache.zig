const std = @import("std");
const frames = @import("session_protocol").frames;
const Allocator = std.mem.Allocator;
const Cache = @This();

const Entry = struct {
    reference: u64,
    payload: union(enum) { message: *const frames.Message, control: *const frames.Frame },
};

arena: std.heap.ArenaAllocator,
entries: std.ArrayList(Entry) = .empty,

pub fn init(gpa: Allocator) Cache {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(self: *Cache) void {
    self.entries.deinit(self.arena.child_allocator);
    self.arena.deinit();
    self.* = undefined;
}

/// Own only payloads used by historical model verification, not the full
/// compressed transactions or display-only messages. Slab growth is stable.
pub fn remember(self: *Cache, frame: frames.Frame) !void {
    switch (frame.action) {
        .@"document.message.append" => |message| if (message.display_only orelse false) return,
        .@"control.set_model", .@"control.provider_tool.register", .@"control.context.create" => {},
        else => return,
    }
    if (self.entries.getLastOrNull()) |last| std.debug.assert(last.reference < frame.seq);
    try self.add(self.arena.allocator(), frame);
}

fn add(self: *Cache, a: Allocator, frame: frames.Frame) !void {
    var entry: Entry = .{ .reference = frame.seq, .payload = undefined };
    switch (frame.action) {
        .@"document.message.append" => |append| {
            const owned = try a.create(frames.Message);
            owned.* = try frames.copy(frames.Message, a, append.message);
            entry.payload = .{ .message = owned };
        },
        else => {
            const owned = try a.create(frames.Frame);
            owned.* = try frames.copy(frames.Frame, a, frame);
            entry.payload = .{ .control = owned };
        },
    }
    try self.entries.append(self.arena.child_allocator, entry);
}

fn lookup(self: *const Cache, reference: u64) ?Entry {
    const index = std.sort.binarySearch(Entry, self.entries.items, reference, struct {
        fn compare(needle: u64, entry: Entry) std.math.Order {
            return std.math.order(needle, entry.reference);
        }
    }.compare) orelse return null;
    return self.entries.items[index];
}

pub fn getMessage(self: *const Cache, reference: u64) ?frames.Message {
    const entry = self.lookup(reference) orelse return null;
    return if (entry.payload == .message) entry.payload.message.* else null;
}

pub fn getFrame(self: *const Cache, reference: u64) ?*const frames.Frame {
    const entry = self.lookup(reference) orelse return null;
    return if (entry.payload == .control) entry.payload.control else null;
}
