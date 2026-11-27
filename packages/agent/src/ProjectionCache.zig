//! Immutable renderer data and SHA-256 prefixes for one private replay.
const std = @import("std");
const Frame = @import("SessionFrame.zig");
const Canonical = @import("CanonicalJson.zig");
const Cache = @This();
const Allocator = std.mem.Allocator;
const Value = Frame.Value;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Entry = struct { stream: []const u8, value: Value };
const Decode = fn (Allocator, Frame.Message) anyerror!?Entry;
const Render = fn (Allocator, Frame.Message, ?Entry) anyerror![]const Value;
const Item = struct { decoded: ?Entry, rendered: ?[]const Value = null };
const Prefix = struct { identity: usize, sha256: Sha256 };
arena: std.heap.ArenaAllocator,
items: std.StringHashMapUnmanaged(Item) = .empty,
// Only rendered, immutable objects may reuse a canonical digest prefix.
identities: std.AutoHashMapUnmanaged(usize, void) = .empty,
prefix: std.ArrayList(Prefix) = .empty,

pub fn init(gpa: Allocator) Cache {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(self: *Cache) void {
    const gpa = self.arena.child_allocator;
    self.items.deinit(gpa);
    self.identities.deinit(gpa);
    self.prefix.deinit(gpa);
    self.arena.deinit();
}

pub fn decoded(self: *Cache, _: Allocator, message: Frame.Message, comptime decode: Decode) !?Entry {
    if (self.items.get(message.id)) |item| return item.decoded;
    const a = self.arena.allocator();
    var parsed = try decode(a, message);
    if (parsed) |*entry| entry.stream = try a.dupe(u8, entry.stream);
    try self.items.putNoClobber(self.arena.child_allocator, try a.dupe(u8, message.id), .{ .decoded = parsed });
    return parsed;
}

pub fn rendered(self: *Cache, a: Allocator, message: Frame.Message, entry: ?Entry, comptime render: Render) ![]const Value {
    const cached = self.items.getPtr(message.id) orelse return render(a, message, entry);
    if (cached.rendered) |items| return items;
    const stored = try render(self.arena.allocator(), message, cached.decoded);
    for (stored) |item| if (objectIdentity(item)) |id| {
        try self.identities.put(self.arena.child_allocator, id, {});
    };
    cached.rendered = stored;
    return stored;
}

fn objectIdentity(item: Value) ?usize {
    if (item != .object or item.object.count() == 0) return null;
    return @intFromPtr(item.object.keys().ptr);
}

fn identity(self: *const Cache, item: Value) ?usize {
    const id = objectIdentity(item) orelse return null;
    return if (self.identities.contains(id)) id else null;
}

pub fn hashMessages(self: *Cache, a: Allocator, input: Value) ![64]u8 {
    if (input != .array or self.identities.count() == 0) return Canonical.hash(a, input);
    const items = input.array.items;
    var common: usize = 0;
    const limit = @min(items.len, self.prefix.items.len);
    for (items[0..limit], self.prefix.items[0..limit]) |item, state| {
        if (self.identity(item) != state.identity) break;
        common += 1;
    }

    var buffer: [4096]u8 = undefined;
    var output: std.Io.Writer.Hashing(Sha256) = .init(&buffer);
    if (common == 0) {
        try output.writer.writeByte('[');
    } else {
        output.hasher = self.prefix.items[common - 1].sha256;
    }
    self.prefix.shrinkRetainingCapacity(common);
    var keep_prefix = true;
    for (items[common..], common..) |item, index| {
        if (index != 0) try output.writer.writeByte(',');
        try Canonical.write(a, &output.writer, item);
        if (keep_prefix) {
            if (self.identity(item)) |id| {
                try output.writer.flush();
                try self.prefix.append(self.arena.child_allocator, .{ .identity = id, .sha256 = output.hasher });
            } else keep_prefix = false;
        }
    }
    try output.writer.writeByte(']');
    try output.writer.flush();
    return std.fmt.bytesToHex(output.hasher.finalResult(), .lower);
}
