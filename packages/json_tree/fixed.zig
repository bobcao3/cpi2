const std = @import("std");
pub const Tokenizer = @import("kit").json.Tokenizer;
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub fn Fields(comptime T: type) type {
    return struct {
        pub const Field = std.meta.FieldEnum(T);
        const names = blk: {
            const fields = @typeInfo(T).@"struct".field_names;
            var pairs: [fields.len]struct { []const u8, Field } = undefined;
            for (fields, &pairs) |name, *pair| pair.* = .{ name, @field(Field, name) };
            break :blk std.StaticStringMap(Field).initComptime(pairs);
        };
        seen: std.EnumSet(Field) = .empty,

        pub fn take(self: *@This(), key: []const u8) !Field {
            const field = names.get(key) orelse return error.UnknownField;
            if (self.seen.contains(field)) return error.DuplicateField;
            self.seen.insert(field);
            return field;
        }
    };
}

/// Field dispatch for a fixed object embedded in a larger token stream.
/// The caller consumes each value before asking for the next field.
pub fn Record(comptime T: type) type {
    return struct {
        fields: Fields(T) = .{},
        first: bool = true,

        pub fn begin(src: *Tokenizer) !@This() {
            try expect(src, '{');
            return .{};
        }

        pub fn next(self: *@This(), a: Allocator, input: anytype, src: *Tokenizer) !?Fields(T).Field {
            if (src.skipIf('}')) return null;
            if (!self.first) try expect(src, ',');
            self.first = false;
            const field = try self.fields.take(try readString(a, input, src));
            try expect(src, ':');
            return field;
        }
    };
}

/// Plain strings borrow `input`. Decoded escapes and slice storage live in `arena`.
pub fn parse(comptime T: type, arena: Allocator, input: []const u8) !T {
    return document(T, arena, input);
}

/// Requires exclusive input; all strings borrow it, including compacted escapes.
/// Slice storage lives in `arena`. Both must outlive the result.
pub fn parseInPlace(comptime T: type, arena: Allocator, input: []u8) !T {
    return document(T, arena, input);
}

fn document(comptime T: type, arena: Allocator, input: anytype) !T {
    var window: Tokenizer.Window = undefined;
    var src = Tokenizer.init(input, &window);
    const value = try decode(T, arena, input, &src);
    if (!try src.isEnd()) return error.UnexpectedToken;
    return value;
}

inline fn expect(src: *Tokenizer, comptime byte: u8) !void {
    if (!src.skipIf(byte)) return src.unexpected();
}

pub inline fn readString(a: Allocator, input: anytype, src: *Tokenizer) ![]const u8 {
    const token = try src.expectString();
    const raw = input[token.start..token.end];
    if (token.tag == .string) return raw;
    if (@TypeOf(input) == []const u8) return Tokenizer.unescape(raw, try a.alloc(u8, raw.len));
    return text.unescapeInPlace(raw);
}

fn decode(comptime T: type, a: Allocator, input: anytype, src: *Tokenizer) !T {
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (src.peekByte() != 'n') return try decode(opt.child, a, input, src);
            _ = try src.next();
            return null;
        },
        .pointer => |ptr| {
            if (T == []const u8) return readString(a, input, src);
            if (ptr.size != .slice) @compileError("expected a slice, got " ++ @typeName(T));
            try expect(src, '[');
            if (src.skipIf(']')) return &.{};
            var list: std.ArrayList(ptr.child) = .empty;
            while (true) {
                try list.append(a, try decode(ptr.child, a, input, src));
                if (!src.skipIf(',')) break;
            }
            try expect(src, ']');
            return list.items;
        },
        .int => {
            const token = try src.next() orelse return src.unexpected();
            if (token.tag != .number) return src.unexpected();
            return std.fmt.parseInt(T, token.text(input), 10);
        },
        .float => return @floatCast(try src.expectFloat()),
        .bool => return switch ((try src.next() orelse return src.unexpected()).tag) {
            .true => true,
            .false => false,
            else => src.unexpected(),
        },
        .@"struct" => {
            const info = @typeInfo(T).@"struct";
            var record = try Record(T).begin(src);
            var value: T = undefined;
            while (try record.next(a, input, src)) |field| switch (field) {
                inline else => |f| @field(value, @tagName(f)) = try decode(@FieldType(T, @tagName(f)), a, input, src),
            };
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                if (!record.fields.seen.contains(@field(Fields(T).Field, name))) @field(value, name) = attrs.defaultValue(F) orelse return error.MissingField;
            }
            return value;
        },
        else => @compileError("unsupported fixed JSON type: " ++ @typeName(T)),
    }
}
