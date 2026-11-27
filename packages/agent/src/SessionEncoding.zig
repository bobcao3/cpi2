const std = @import("std");
const tree = @import("json_tree");
const F = @import("SessionFrame.zig");
const Value = F.Value;
const Allocator = std.mem.Allocator;
const Drop = struct { op: enum { drop }, ids: []const []const u8 };
const Insert = struct { op: enum { insert }, after: ?[]const u8, ids: []const []const u8 };

pub fn value(a: Allocator, input: anytype) !Value {
    return project(a, input, true);
}

pub fn borrowedValue(a: Allocator, input: anytype) !Value {
    return project(a, input, false);
}

fn project(a: Allocator, input: anytype, comptime owned: bool) !Value {
    const T = @TypeOf(input);
    if (T == Value) return if (owned) tree.copy(a, input) else input;
    if (T == F.Edit) return switch (input) {
        .drop => |ids| project(a, Drop{ .op = .drop, .ids = ids }, owned),
        .insert => |edit| project(a, Insert{ .op = .insert, .after = edit.after, .ids = edit.ids }, owned),
    };
    return switch (@typeInfo(T)) {
        .optional => if (input) |item| project(a, item, owned) else .null,
        .null => .null,
        .bool => .{ .bool = input },
        .int, .comptime_int => .{ .integer = std.math.cast(i64, input) orelse return error.InvalidNumber },
        .@"enum" => .{ .string = @tagName(input) },
        .pointer => |info| if (info.size == .slice) blk: {
            if (info.child == u8) break :blk .{ .string = if (owned) try a.dupe(u8, input) else input };
            var result: Value = .{ .array = .init(a) };
            try result.array.ensureTotalCapacity(input.len);
            for (input) |item| result.array.appendAssumeCapacity(try project(a, item, owned));
            break :blk result;
        } else if (info.size == .one and @typeInfo(info.child) == .array) blk: {
            const slice: []const @typeInfo(info.child).array.child = input;
            break :blk project(a, slice, owned);
        } else @compileError("unsupported journal value"),
        .array => |info| blk: {
            const slice: []const info.child = &input;
            break :blk project(a, slice, owned);
        },
        .@"struct" => |info| blk: {
            var result: Value = .{ .object = .empty };
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                const item = @field(input, name);
                const omitted = if (@typeInfo(Field) == .optional and attrs.default_value_ptr != null) item == null else false;
                if (!omitted) try result.object.put(a, name, try project(a, item, owned));
            }
            break :blk result;
        },
        else => @compileError("unsupported journal value"),
    };
}

/// Serialize fixed records directly; only dynamic leaves use the tree writer.
pub fn write(a: Allocator, writer: *std.Io.Writer, input: anytype) anyerror!void {
    const T = @TypeOf(input);
    if (T == Value) return tree.write(a, writer, input);
    if (T == F.Edit) return switch (input) {
        .drop => |ids| write(a, writer, Drop{ .op = .drop, .ids = ids }),
        .insert => |item| write(a, writer, Insert{ .op = .insert, .after = item.after, .ids = item.ids }),
    };
    switch (@typeInfo(T)) {
        .optional => if (input) |item| try write(a, writer, item) else try writer.writeAll("null"),
        .pointer => |info| if (info.child == u8) {
            if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidJsonValue;
            try std.json.Stringify.encodeJsonString(input, .{}, writer);
        } else {
            try writer.writeByte('[');
            for (input, 0..) |item, index| {
                if (index != 0) try writer.writeByte(',');
                try write(a, writer, item);
            }
            try writer.writeByte(']');
        },
        .@"struct" => |info| {
            try writer.writeByte('{');
            var first = true;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                const item = @field(input, name);
                const omitted = if (@typeInfo(Field) == .optional and attrs.default_value_ptr != null) item == null else false;
                if (!omitted) {
                    if (!first) try writer.writeByte(',');
                    first = false;
                    try writer.writeAll("\"" ++ name ++ "\":");
                    try write(a, writer, item);
                }
            }
            try writer.writeByte('}');
        },
        .int => try std.json.Stringify.value(std.math.cast(i64, input) orelse return error.InvalidNumber, .{}, writer),
        .bool, .@"enum" => try std.json.Stringify.value(input, .{}, writer),
        else => @compileError("unsupported journal field: " ++ @typeName(T)),
    }
}

pub fn transaction(a: Allocator, session: []const u8, id: []const u8, first: u64, actor: F.Actor, actions: []const F.Action) ![]u8 {
    if (actions.len == 0) return error.EmptyTransaction;
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for (actions, 0..) |action, index| {
        const frame: F.Frame = .{
            .session_id = session,
            .seq = first + index,
            .tx = .{ .id = id, .index = index, .count = actions.len },
            .actor = actor,
            .cause = null,
            .action = action,
        };
        F.writeFrame(a, &output.writer, frame, F.envelope_order) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        output.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return output.toOwnedSlice();
}
