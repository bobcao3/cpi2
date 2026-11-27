const std = @import("std");
const root = @import("root.zig");
const j = root.json;
const Operation = @This();

pub const Limits = struct { arguments: usize, result: usize };
pub const Recovery = enum { read_only, receipt, never };

name: []const u8,
limits: Limits,
recovery: Recovery,
prepare_arguments: *const fn (std.mem.Allocator, j.Value) anyerror!?*const anyopaque,
prepare_text: ?*const fn (std.mem.Allocator, []const u8) anyerror!*const anyopaque = null,
arguments_schema: *const fn (std.mem.Allocator) anyerror!j.Value,
result_schema: *const fn (std.mem.Allocator) anyerror!j.Value,
call_prepared: *const fn (*anyopaque, root.Context, j.Value, ?*const anyopaque) anyerror!j.Value,

pub fn define(comptime name: []const u8, comptime Owner: type, comptime Args: type, comptime Result: type, comptime limits: Limits, comptime recovery: Recovery, comptime implementation: fn (*Owner, root.Context, Args) anyerror!Result) Operation {
    const Forward = struct {
        fn call(owner: *Owner, context: root.Context, args: Args, _: j.Value) anyerror!Result {
            return implementation(owner, context, args);
        }
    };
    var operation = defineWithInput(name, Owner, Args, Result, limits, recovery, Forward.call);
    if (Args != j.Value) {
        const Wire = struct {
            fn prepare(a: std.mem.Allocator, bytes: []const u8) !*const anyopaque {
                var window: j.Cursor.Window = undefined;
                var cursor = j.Cursor.init(bytes, &window, a);
                defer cursor.deinit();
                const args = try decodeWire(Args, a, &cursor);
                try cursor.finish();
                try validateTyped(Args, args);
                const stored = try a.create(Args);
                stored.* = args;
                return stored;
            }
        };
        operation.prepare_text = Wire.prepare;
    }
    return operation;
}

/// Also supply the original input for persisted wire identity.
pub fn defineWithInput(comptime name: []const u8, comptime Owner: type, comptime Args: type, comptime Result: type, comptime limits: Limits, comptime recovery: Recovery, comptime implementation: fn (*Owner, root.Context, Args, j.Value) anyerror!Result) Operation {
    const Bridge = struct {
        fn prepare(a: std.mem.Allocator, value: j.Value) !?*const anyopaque {
            if (Args == j.Value) return null;
            const args = try decodeArgs(Args, a, value);
            const stored = try a.create(Args);
            stored.* = args;
            return stored;
        }
        fn call(pointer: *anyopaque, context: root.Context, value: j.Value, prepared: ?*const anyopaque) !j.Value {
            const args: Args = if (Args == j.Value) value else @as(*const Args, @ptrCast(@alignCast(prepared.?))).*;
            const result = try implementation(@ptrCast(@alignCast(pointer)), context, args, value);
            validateTyped(Result, result) catch return error.InvalidServiceResult;
            return j.value(context.allocator, result) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.InvalidServiceResult,
            };
        }
    };
    return declaration(name, Args, Result, limits, recovery, Bridge.prepare, Bridge.call);
}

pub fn defineJson(comptime name: []const u8, comptime Args: type, comptime Result: type, comptime limits: Limits, comptime recovery: Recovery, comptime implementation: fn (*anyopaque, root.Context, []const u8, j.Value) anyerror!j.Value) Operation {
    const Bridge = struct {
        fn prepare(a: std.mem.Allocator, value: j.Value) !?*const anyopaque {
            _ = try decodeArgs(Args, a, value);
            return null;
        }
        fn call(pointer: *anyopaque, context: root.Context, value: j.Value, _: ?*const anyopaque) !j.Value {
            const result = try implementation(pointer, context, name, value);
            var scratch: std.heap.ArenaAllocator = .init(context.allocator);
            defer scratch.deinit();
            _ = decodeArgs(Result, scratch.allocator(), result) catch return error.InvalidServiceResult;
            return result;
        }
    };
    return declaration(name, Args, Result, limits, recovery, Bridge.prepare, Bridge.call);
}

fn declaration(comptime name: []const u8, comptime Args: type, comptime Result: type, comptime limits: Limits, comptime recovery: Recovery, comptime prepare: @FieldType(Operation, "prepare_arguments"), comptime call: @FieldType(Operation, "call_prepared")) Operation {
    const Contract = struct {
        fn argsSchema(a: std.mem.Allocator) !j.Value {
            return schema(Args, a);
        }
        fn resultSchema(a: std.mem.Allocator) !j.Value {
            return schema(Result, a);
        }
    };
    return .{ .name = name, .limits = limits, .recovery = recovery, .prepare_arguments = prepare, .arguments_schema = Contract.argsSchema, .result_schema = Contract.resultSchema, .call_prepared = call };
}

fn decodeArgs(comptime T: type, a: std.mem.Allocator, value: j.Value) anyerror!T {
    const parsed = try decodeValue(T, a, value);
    try validateTyped(T, parsed);
    return parsed;
}

fn validateTyped(comptime T: type, value: T) !void {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "validate")) try value.validate();
}

fn decodeValue(comptime T: type, a: std.mem.Allocator, value: j.Value) anyerror!T {
    if (T == j.Value) return value;
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (value != .object) return error.InvalidSchema;
            const Fields = j.fixed.Fields(T);
            var fields: Fields = .{};
            var result: T = undefined;
            for (value.object.keys(), value.object.values()) |key, item| {
                const field = fields.take(key) catch return error.InvalidSchema;
                switch (field) {
                    inline else => |f| @field(result, @tagName(f)) = try decodeValue(@FieldType(T, @tagName(f)), a, item),
                }
            }
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!fields.seen.contains(@field(Fields.Field, name))) @field(result, name) = attrs.defaultValue(Field) orelse return error.InvalidSchema;
            }
            break :blk result;
        },
        .optional => |info| if (value == .null) null else try decodeValue(info.child, a, value),
        .pointer => |info| blk: {
            if (info.size != .slice) @compileError("operation contracts require slices");
            if (info.child == u8) {
                if (value != .string) return error.InvalidSchema;
                const str = if (info.sentinel()) |sentinel| try a.allocSentinel(u8, value.string.len, sentinel) else try a.alloc(u8, value.string.len);
                @memcpy(str, value.string);
                break :blk str;
            }
            if (value != .array) return error.InvalidSchema;
            const items = if (info.sentinel()) |sentinel| try a.allocSentinel(info.child, value.array.items.len, sentinel) else try a.alloc(info.child, value.array.items.len);
            for (value.array.items, items) |item, *slot| slot.* = try decodeValue(info.child, a, item);
            break :blk items;
        },
        .bool => if (value == .bool) value.bool else error.InvalidSchema,
        .int => if (value == .integer) std.math.cast(T, value.integer) orelse error.InvalidSchema else error.InvalidSchema,
        .float => switch (value) {
            .float => |number| @as(T, @floatCast(number)),
            .integer => |number| @as(T, @floatFromInt(number)),
            else => error.InvalidSchema,
        },
        .@"enum" => if (value == .string) std.json.parseFromValueLeaky(T, a, value, .{}) catch error.InvalidSchema else error.InvalidSchema,
        else => @compileError("unsupported operation contract type: " ++ @typeName(T)),
    };
}

/// Read the exact same strict schema as decodeValue. std.json's usual
/// typed parser coerces strings into numbers, which service admission forbids.
fn decodeWire(comptime T: type, a: std.mem.Allocator, cursor: *j.Cursor) anyerror!T {
    if (T == j.Value) {
        const value = try cursor.read(T, a, .{ .allocate = .alloc_always });
        // Match the Value path's structural checks before calling the service.
        try @import("json_tree").validate(a, value, null);
        return value;
    }
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (try cursor.peekKind() != .object_begin) return error.InvalidSchema;
            try cursor.beginObject();
            const Fields = j.fixed.Fields(T);
            var fields: Fields = .{};
            var result: T = undefined;
            while (try cursor.nextField()) |key| switch (fields.take(key) catch return error.InvalidSchema) {
                inline else => |field| @field(result, @tagName(field)) = try decodeWire(@FieldType(T, @tagName(field)), a, cursor),
            };
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!fields.seen.contains(@field(Fields.Field, name))) @field(result, name) = attrs.defaultValue(Field) orelse return error.InvalidSchema;
            }
            break :blk result;
        },
        .optional => |info| if (try cursor.peekKind() == .null) blk: {
            try cursor.skip();
            break :blk null;
        } else try decodeWire(info.child, a, cursor),
        .pointer => |info| blk: {
            if (info.child == u8) {
                const text = (try (try cursor.capture()).string(a)) orelse return error.InvalidSchema;
                break :blk if (info.sentinel()) |sentinel| try a.dupeSentinel(u8, text, sentinel) else text;
            }
            if (try cursor.peekKind() != .array_begin) return error.InvalidSchema;
            try cursor.beginArray();
            var list: std.ArrayList(info.child) = .empty;
            while (try cursor.nextElement()) try list.append(a, try decodeWire(info.child, a, cursor));
            break :blk if (info.sentinel()) |sentinel| try list.toOwnedSliceSentinel(a, sentinel) else list.items;
        },
        .bool => switch ((try cursor.capture()).kind) {
            .true => true,
            .false => false,
            else => error.InvalidSchema,
        },
        .int => blk: {
            const raw = try cursor.capture();
            const number = raw.integer() orelse return error.InvalidSchema;
            break :blk std.math.cast(T, number) orelse return error.InvalidSchema;
        },
        .float => blk: {
            const raw = try cursor.capture();
            if (raw.kind != .number) return error.InvalidSchema;
            switch (j.Value.parseFromNumberSlice(raw.bytes)) {
                .integer => |number| break :blk @floatFromInt(number),
                .float => |number| if (std.math.isFinite(number)) break :blk @floatCast(number),
                else => {},
            }
            return error.InvalidSchema;
        },
        .@"enum" => std.meta.stringToEnum(T, (try (try cursor.capture()).string(a)) orelse return error.InvalidSchema) orelse error.InvalidSchema,
        else => @compileError("unsupported operation contract type: " ++ @typeName(T)),
    };
}

fn schema(comptime T: type, a: std.mem.Allocator) anyerror!j.Value {
    if (T == j.Value) return .{ .object = .empty };
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            var properties: j.Value = .{ .object = .empty };
            var required: j.Value = .{ .array = std.json.Array.init(a) };
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                try j.put(a, &properties, name, try schema(Field, a));
                if (attrs.default_value_ptr == null) try required.array.append(.{ .string = name });
            }
            break :blk j.value(a, .{ .type = "object", .properties = properties, .required = required, .additionalProperties = false });
        },
        .optional => |info| j.value(a, .{ .anyOf = .{ try schema(info.child, a), try j.value(a, .{ .type = "null" }) } }),
        .pointer => |info| if (info.child == u8) j.value(a, .{ .type = "string" }) else j.value(a, .{ .type = "array", .items = try schema(info.child, a) }),
        .bool => j.value(a, .{ .type = "boolean" }),
        .int => j.value(a, .{ .type = "integer" }),
        .float => j.value(a, .{ .type = "number" }),
        .@"enum" => |info| blk: {
            var values: j.Value = .{ .array = std.json.Array.init(a) };
            inline for (info.field_names) |name| try values.array.append(.{ .string = name });
            break :blk j.value(a, .{ .type = "string", .@"enum" = values });
        },
        else => @compileError("unsupported operation contract type"),
    };
}
