const std = @import("std");
const protocol = @import("session_protocol");
const tree = protocol.json;
const Value = protocol.frames.Value;
const Allocator = std.mem.Allocator;

pub const namespace = "cpi-minimal.ctx";
pub const action = "assign";
pub const contract: protocol.Extensions.Contract = .{
    .version = .{ .id = "cpi-minimal.ctx", .version = "1" },
    .initial_state = initial,
    .validate = validate,
    .reduce = reduce,
    .replay_strings = replay,
};

pub fn selection(a: Allocator, ctx: Value) !?[]const u8 {
    if (ctx != .object) return error.InvalidMinimalContext;
    const session = ctx.object.get("session") orelse return null;
    if (session != .object) return error.InvalidMinimalContext;
    const head = session.object.get("head") orelse return null;
    if (head == .null) return null;
    if (head != .string) return error.InvalidMinimalContext;
    return try a.dupe(u8, head.string);
}

pub fn navigationTarget(before: Value, after: Value) ?[]const u8 {
    if (before != .object or after != .object) return null;
    const chosen = after.object.get("tree_navigation") orelse return null;
    if (chosen != .object) return null;
    const target = chosen.object.get("target") orelse return null;
    const revision = chosen.object.get("revision") orelse return null;
    if (target != .string or revision != .integer) return null;
    if (before.object.get("tree_navigation")) |prior| {
        if (prior == .object) {
            if (prior.object.get("revision")) |old| {
                if (old == .integer and old.integer == revision.integer) return null;
            }
        }
    }
    return target.string;
}

pub fn capture(a: Allocator, before: Value, after: Value) !?Value {
    if (before != .object or after != .object) return error.InvalidMinimalContext;
    var assignments: Value = .{ .array = .init(a) };
    var removals: Value = .{ .array = .init(a) };
    for (after.object.keys(), after.object.values()) |key, value| {
        const old = before.object.get(key);
        if (old) |prior| if (try tree.equal(a, prior, value)) continue;
        var entry: Value = .{ .object = .empty };
        try entry.object.put(a, "name", .{ .string = try a.dupe(u8, key) });
        const encoded = try encode(a, value);
        if (patchable(key) and old != null and old.? == .object and value == .object) {
            const delta = try objectDelta(a, old.?, value);
            // Keep the simpler replacement for new objects or wholesale edits.
            if (delta.len < encoded.len) {
                try entry.object.put(a, "patch", .{ .string = delta });
            } else try entry.object.put(a, "json", .{ .string = encoded });
        } else try entry.object.put(a, "json", .{ .string = encoded });
        try assignments.array.append(entry);
    }
    for (before.object.keys()) |key| {
        if (!after.object.contains(key)) try removals.array.append(.{ .string = try a.dupe(u8, key) });
    }
    if (assignments.array.items.len == 0 and removals.array.items.len == 0) return null;
    var result: Value = .{ .object = .empty };
    try result.object.put(a, "assign", assignments);
    try result.object.put(a, "erase", removals);
    return result;
}

fn patchable(key: []const u8) bool {
    return std.mem.eql(u8, key, "session") or std.mem.eql(u8, key, "__capture");
}

fn objectDelta(a: Allocator, before: Value, after: Value) ![]u8 {
    var set: Value = .{ .object = .empty };
    defer set.object.deinit(a);
    var erase: Value = .{ .array = .init(a) };
    defer erase.array.deinit();
    var append: Value = .{ .object = .empty };
    defer append.object.deinit(a);
    for (after.object.keys(), after.object.values()) |key, value| {
        if (before.object.get(key)) |old| {
            if (try tree.equal(a, old, value)) continue;
            if (std.mem.eql(u8, key, "observations") and old == .array and value == .array and old.array.items.len < value.array.items.len) match: {
                for (old.array.items, value.array.items[0..old.array.items.len]) |prior, current| {
                    if (!try tree.equal(a, prior, current)) break :match;
                }
                // The tail is borrowed only until encode below. Its header is
                // independent and never mutated or deinitialized here.
                var tail: Value = .{ .array = .init(a) };
                tail.array.items = value.array.items[old.array.items.len..];
                try append.object.put(a, key, tail);
                continue;
            }
        }
        try set.object.put(a, key, value);
    }
    for (before.object.keys()) |key| if (!after.object.contains(key)) try erase.array.append(.{ .string = key });
    var delta: Value = .{ .object = .empty };
    defer delta.object.deinit(a);
    try delta.object.put(a, "set", set);
    try delta.object.put(a, "erase", erase);
    if (append.object.count() != 0) try delta.object.put(a, "append", append);
    return encode(a, delta);
}

fn applyDelta(a: Allocator, encoded: []const u8, delta: []const u8) ![]u8 {
    var value = try decode(a, encoded);
    const patch = try decode(a, delta);
    if (value != .object or patch != .object) return error.InvalidMinimalContext;
    const set = patch.object.get("set") orelse return error.InvalidMinimalContext;
    const erase = patch.object.get("erase") orelse return error.InvalidMinimalContext;
    const append = patch.object.get("append");
    if (patch.object.count() != @as(usize, if (append == null) 2 else 3) or set != .object or erase != .array or
        (set.object.count() == 0 and erase.array.items.len == 0 and append == null)) return error.InvalidMinimalContext;
    for (erase.array.items) |key| {
        if (key != .string or set.object.contains(key.string) or !value.object.orderedRemove(key.string))
            return error.InvalidMinimalContext;
    }
    if (append) |additions| {
        if (additions != .object or additions.object.count() != 1 or set.object.contains("observations")) return error.InvalidMinimalContext;
        const tail = additions.object.get("observations") orelse return error.InvalidMinimalContext;
        const observations = value.object.getPtr("observations") orelse return error.InvalidMinimalContext;
        if (tail != .array or tail.array.items.len == 0 or observations.* != .array) return error.InvalidMinimalContext;
        try observations.array.appendSlice(tail.array.items);
    }
    for (set.object.keys(), set.object.values()) |key, item| try value.object.put(a, key, item);
    return encode(a, value);
}

pub fn materialize(a: Allocator, state: Value) !Value {
    if (state != .object) return error.InvalidMinimalContext;
    var result: Value = .{ .object = .empty };
    for (state.object.keys(), state.object.values()) |key, encoded| {
        if (encoded != .string) return error.InvalidMinimalContext;
        try result.object.put(a, try a.dupe(u8, key), try decode(a, encoded.string));
    }
    return result;
}

pub fn viewDocuments(a: Allocator, state: Value) !Value {
    if (state != .object) return error.InvalidMinimalContext;
    var docs: Value = .{ .object = .empty };
    for ([_][]const u8{ "model_selection", "launch_model_selection", "tree_reopen" }) |name| {
        const saved = state.object.get(name) orelse continue;
        if (saved != .string) return error.InvalidMinimalContext;
        try docs.object.put(a, name, try decode(a, saved.string));
    }
    return docs;
}

pub fn hasLiveRun(a: Allocator, state: Value) !bool {
    if (state != .object) return error.InvalidMinimalContext;
    if (state.object.get("after_run")) |encoded| {
        if (encoded != .string) return error.InvalidMinimalContext;
        if (try decode(a, encoded.string) != .null) return true;
    }
    const encoded = state.object.get("session") orelse return false;
    if (encoded != .string) return error.InvalidMinimalContext;
    const session = try decode(a, encoded.string);
    if (session != .object) return error.InvalidMinimalContext;
    const run = session.object.get("run") orelse return false;
    return run != .null;
}

fn initial(_: Allocator) !Value {
    return .{ .object = .empty };
}

fn validate(previous: Value, name: []const u8, input: Value) !void {
    if (!std.mem.eql(u8, name, action) or previous != .object or input != .object or input.object.count() != 2) return error.InvalidMinimalContext;
    const assignments = input.object.get("assign") orelse return error.InvalidMinimalContext;
    const removals = input.object.get("erase") orelse return error.InvalidMinimalContext;
    if (assignments != .array or removals != .array) return error.InvalidMinimalContext;
    if (assignments.array.items.len == 0 and removals.array.items.len == 0) return error.EmptyContextChange;
    for (previous.object.values()) |value| if (value != .string) return error.InvalidMinimalContext;
    for (assignments.array.items) |entry| {
        if (entry != .object or entry.object.count() != 2) return error.InvalidMinimalContext;
        const key = entry.object.get("name") orelse return error.InvalidMinimalContext;
        if (key != .string) return error.InvalidMinimalContext;
        if (entry.object.get("json")) |value| {
            if (value != .string) return error.InvalidMinimalContext;
        } else {
            const value = entry.object.get("patch") orelse return error.InvalidMinimalContext;
            if (value != .string or !patchable(key.string) or !previous.object.contains(key.string)) return error.InvalidMinimalContext;
        }
    }
    for (removals.array.items) |key| {
        if (key != .string or !previous.object.contains(key.string)) return error.InvalidMinimalContext;
    }
}

fn reduce(a: Allocator, previous: Value, _: []const u8, input: Value) !Value {
    return reduceInto(null, a, a, previous, input);
}

fn replay(pool: *protocol.Extensions.ReplayStorage, retained: Allocator, scratch: Allocator, previous: Value, input: Value) !Value {
    return reduceInto(pool, retained, scratch, previous, input);
}

fn reduceInto(pool: ?*protocol.Extensions.ReplayStorage, retained: Allocator, scratch: Allocator, previous: Value, input: Value) !Value {
    var result: Value = .{ .object = try previous.object.clone(retained) };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(scratch);
    for (input.object.get("erase").?.array.items) |key| {
        if ((try seen.getOrPut(scratch, key.string)).found_existing) return error.DuplicateContextEdit;
        _ = result.object.orderedRemove(key.string);
    }
    for (input.object.get("assign").?.array.items) |entry| {
        const key = entry.object.get("name").?.string;
        if ((try seen.getOrPut(scratch, key)).found_existing) return error.DuplicateContextEdit;
        const encoded = if (entry.object.get("json")) |json| json.string else try applyDelta(scratch, previous.object.get(key).?.string, entry.object.get("patch").?.string);
        if (pool) |intern| {
            try intern.put(&result, retained, scratch, key, encoded);
        } else {
            try tree.text.validate(scratch, encoded);
            try result.object.put(retained, key, .{ .string = encoded });
        }
    }
    return result;
}

fn encode(a: Allocator, value: Value) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    tree.write(a, &output.writer, value) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return output.toOwnedSlice();
}

fn decode(a: Allocator, bytes: []const u8) !Value {
    return tree.text.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .max_value_len = bytes.len });
}
