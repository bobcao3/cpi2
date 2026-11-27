const std = @import("std");
const tree = @import("json_tree");
const json_text = tree.text;
const fixed = tree.fixed;
const tracing = @import("kit").tracing;
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const SizeSink = struct {
    context: ?*anyopaque = null,
    notify: *const fn (?*anyopaque, []const u8, usize, usize) void = logWarning,

    pub fn report(self: SizeSink, measurement: []const u8, actual: usize, threshold: usize) void {
        if (actual > threshold) self.notify(self.context, measurement, actual, threshold);
    }

    fn logWarning(_: ?*anyopaque, measurement: []const u8, actual: usize, threshold: usize) void {
        std.log.warn("session {s} is {d}, above the expected {d}", .{ measurement, actual, threshold });
    }
};

pub const max_sequence: u64 = 9007199254740991;
pub const max_frame_bytes: usize = 8 * 1024 * 1024;

pub const Class = enum { capability, control, document };
pub const Role = enum { system, developer, user, assistant, tool };
pub const Status = enum { completed, failed, cancelled, interrupted };
pub const Recovery = enum { never, retry_safe, reconcile };
pub const EffectStatus = enum { completed, failed, cancelled, indeterminate };
pub const Version = struct { id: []const u8, version: []const u8 };
pub const HarnessValue = struct { contract: Version, value: Value };
pub const Endpoint = struct { name: []const u8, binding: u64 };
pub const Placement = struct { context: []const u8, after: ?[]const u8 };
pub const ContextBase = struct {
    context: []const u8,
    at: u64,
    through: ?[]const u8 = null,
    /// Exact historical selection and its logical parent, which can itself
    /// have inherited the entry from the context that wrote it.
    fork: ?struct { parent: []const u8, anchor: u64, selected: []const []const u8 } = null,
};
pub const Provenance = struct { source: []const u8, sha256: []const u8 };
pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: Value };
pub const ContentPart = Value;
pub const Message = struct {
    id: []const u8,
    role: Role,
    content: []const ContentPart,
    tool_calls: ?[]const ToolCall = null,
    tool_call_id: ?[]const u8 = null,
};
pub const MessageAppend = struct {
    message: Message,
    placement: ?Placement,
    request: ?[]const u8 = null,
    source: ?u64 = null,
    provenance: ?Provenance = null,
    display_only: ?bool = null,
};
pub const Edit = union(enum) {
    drop: []const []const u8,
    insert: struct { after: ?[]const u8, ids: []const []const u8 },

    const Drop = struct { op: enum { drop }, ids: []const []const u8 };
    const Insert = struct { op: enum { insert }, after: ?[]const u8, ids: []const []const u8 };

    fn check(value: Value) anyerror!void {
        if (value != .object) return error.InvalidMutation;
        const op = value.object.get("op") orelse return error.MissingField;
        if (op != .string) return error.InvalidMutation;
        if (std.mem.eql(u8, op.string, "drop")) return shape(Drop, value);
        if (std.mem.eql(u8, op.string, "insert")) return shape(Insert, value);
        return error.InvalidMutation;
    }

    pub fn jsonParseFromValue(a: Allocator, value: Value, options: std.json.ParseOptions) std.json.ParseFromValueError!Edit {
        check(value) catch return error.UnexpectedToken;
        if (std.mem.eql(u8, value.object.get("op").?.string, "drop")) {
            const drop = try std.json.parseFromValueLeaky(Drop, a, value, options);
            return .{ .drop = drop.ids };
        }
        const insert = try std.json.parseFromValueLeaky(Insert, a, value, options);
        return .{ .insert = .{ .after = insert.after, .ids = insert.ids } };
    }
};
pub const Action = union(enum) {
    @"capability.bind": struct { name: []const u8, service: Version, config: Value },
    @"capability.unbind": struct { name: []const u8, binding: u64 },
    @"control.set_model": struct { provider: []const u8, model: []const u8, route: []const u8, credential_ref: ?[]const u8, adapter: Version, kwargs: Value, selection: ?Value = null },
    @"control.provider_tool.register": struct { name: []const u8, definition: Value, handler: ?HarnessValue },
    @"control.provider_tool.deregister": struct { name: []const u8, registration: u64 },
    @"control.extension": struct { namespace: []const u8, expected_head: u64, action: []const u8, input: HarnessValue },
    @"document.message.append": MessageAppend,
    @"control.context.create": struct { id: []const u8, base: ?ContextBase },
    @"control.context.select": struct { context: []const u8 },
    @"control.document_mutation": struct { context: []const u8, expected_head: u64, edits: []const Edit },
    @"control.model.request": struct { request_id: []const u8, input_at: u64, context: []const u8, conversation: ?[]const u8 = null, model_frame: u64, renderer: Version, kwargs: Value, instructions_sha256: []const u8, messages_sha256: []const u8, tools_sha256: []const u8 },
    @"control.model.progress": struct {
        request_id: []const u8,
        response_id: []const u8,
        cursor: u64,
        next_poll_ms: ?u64 = null,
        poll_failures: ?u8 = null,
        reattach: ?enum { stream } = null,
        deferred: ?struct { adapter: []const u8, handle: Value } = null,
    },
    @"control.model.finish": struct { request_id: []const u8, status: Status, usage: Value, diagnostic: Value },
    @"control.effect.intent": struct { effect_id: []const u8, endpoint: Endpoint, arguments: Value, source_message: ?[]const u8, key: []const u8, recovery: Recovery },
    @"control.effect.result": struct { effect_id: []const u8, status: EffectStatus, result: Value },
    @"control.cancel": struct { target: u64, reason: []const u8 },

    pub fn class(self: Action) Class {
        const name = @tagName(self);
        if (std.mem.startsWith(u8, name, "capability.")) return .capability;
        if (std.mem.startsWith(u8, name, "document.")) return .document;
        return .control;
    }
};
pub const Transaction = struct { id: []const u8, index: u64, count: u64 };
pub const Actor = struct { kind: enum { host, user, agent, service }, id: []const u8 };
const Envelope = struct { v: u8, session_id: []const u8, seq: u64, tx: Transaction, class: Class, op: []const u8, actor: Actor, cause: ?u64, data: Value };
const EnvelopeField = std.meta.FieldEnum(Envelope);
pub const envelope_order = std.enums.values(EnvelopeField);
const Cursor = json_text.Cursor;
pub const Frame = struct {
    session_id: []const u8,
    seq: u64,
    tx: Transaction,
    actor: Actor,
    cause: ?u64,
    action: Action,
};

/// The transaction owns its arena and any input referenced by this frame.
pub const Decoded = struct {
    frame: Frame,
    order: [@typeInfo(EnvelopeField).@"enum".field_names.len]EnvelopeField,
    deferred_payload: ?[]const u8 = null,

    pub fn decode(a: Allocator, scratch: Allocator, bytes: []const u8, sink: ?SizeSink) !Decoded {
        return decodeBytes(a, scratch, bytes, sink, false, false);
    }

    /// Strings can reference the line, with escapes decoded into consumed bytes.
    pub fn decodeInPlace(a: Allocator, scratch: Allocator, bytes: []u8, sink: ?SizeSink) !Decoded {
        return decodeBytes(a, scratch, bytes, sink, false, false);
    }

    pub fn decodeForReplay(a: Allocator, scratch: Allocator, bytes: []u8, sink: ?SizeSink) !Decoded {
        // The writer puts this flag last in data. This is a cheap hint, not
        // authority: the parsed action must also say the message is display-only.
        const candidate = std.mem.endsWith(u8, bytes, ",\"display_only\":true}}");
        return decodeBytes(a, scratch, bytes, sink, true, candidate);
    }

    fn decodeBytes(a: Allocator, scratch: Allocator, bytes: anytype, sink: ?SizeSink, replay: bool, defer_display: bool) !Decoded {
        var deferred: ?[]const u8 = null;
        var action: ?Action = null;
        var late: ?[]const u8 = null;
        var window: fixed.Tokenizer.Window = undefined;
        var src = fixed.Tokenizer.init(bytes, &window);
        var order: @FieldType(Decoded, "order") = undefined;
        const wire = blk: {
            const span = tracing.beginEvent("cpi.json.journal.frame_decode");
            defer tracing.endEvent(span);
            var record = fixed.Record(Envelope).begin(&src) catch |err| return if (err == error.UnexpectedToken) error.InvalidPayload else err;
            var envelope: Envelope = undefined;
            var count: usize = 0;
            while (try record.next(a, bytes, &src)) |field| {
                order[count] = field;
                count += 1;
                switch (field) {
                    .data => {
                        envelope.data = .null;
                        if (record.fields.seen.contains(.op)) {
                            action = try readAction(a, scratch, bytes, &src, envelope.op, if (replay) &deferred else null, defer_display);
                        } else {
                            var cursor = Cursor.initAtValue(src, scratch);
                            defer cursor.deinit();
                            late = (try cursor.capture()).bytes;
                            src = cursor.afterValue();
                        }
                    },
                    inline else => |f| @field(envelope, @tagName(f)) = try readActionField(@FieldType(Envelope, @tagName(f)), a, scratch, bytes, &src, null),
                }
            }
            if (count != order.len) return error.MissingField;
            if (!try src.isEnd()) return error.SyntaxError;
            if (late) |raw| {
                // Field order is not a schema rule. Only this uncommon order
                // needs a second token pass, over data alone.
                const offset = @intFromPtr(raw.ptr) - @intFromPtr(bytes.ptr);
                const payload = bytes[offset..][0..raw.len];
                var pending = fixed.Tokenizer.init(payload, &window);
                action = try readAction(a, scratch, payload, &pending, envelope.op, if (replay) &deferred else null, defer_display);
                if (!try pending.isEnd()) return error.SyntaxError;
            }
            break :blk envelope;
        };
        var result: Decoded = .{ .frame = try decodeFrame(wire, sink, action.?), .order = order, .deferred_payload = deferred };
        if (deferred != null and result.frame.action == .@"document.message.append" and !(result.frame.action.@"document.message.append".display_only orelse false))
            try result.materialize(a, sink);
        return result;
    }

    pub fn materialize(self: *Decoded, a: Allocator, sink: ?SizeSink) !void {
        const raw = self.deferred_payload orelse return;
        const value = try parseDeferred(a, self.frame.action, raw, sink);
        switch (self.frame.action) {
            .@"document.message.append" => |*append| append.message.content = value.array.items,
            .@"control.effect.intent" => |*intent| intent.arguments = value,
            .@"control.effect.result" => |*result| result.result = value,
            else => unreachable,
        }
        self.deferred_payload = null;
    }

    fn deferredSlot(data: *Value, action: Action) *Value {
        return switch (action) {
            .@"document.message.append" => data.object.getPtr("message").?.object.getPtr("content").?,
            .@"control.effect.intent" => data.object.getPtr("arguments").?,
            .@"control.effect.result" => data.object.getPtr("result").?,
            else => unreachable,
        };
    }

    fn parseDeferred(a: Allocator, action: Action, raw: []const u8, sink: ?SizeSink) !Value {
        const value = try json_text.parseFromSliceLeaky(Value, a, raw, .{ .duplicate_field_behavior = .@"error" });
        try validateValue(a, value);
        if (action == .@"document.message.append") for (value.array.items) |part| try content(sink, part);
        return value;
    }

    fn readAction(a: Allocator, scratch: Allocator, bytes: anytype, src: *fixed.Tokenizer, op: []const u8, deferred: ?*?[]const u8, defer_display: bool) !Action {
        const tag = std.meta.stringToEnum(std.meta.Tag(Action), op) orelse return error.UnknownAction;
        switch (tag) {
            inline else => |kind| {
                const name = @tagName(kind);
                const field: ?[]const u8 = switch (kind) {
                    .@"control.effect.intent" => "arguments",
                    .@"control.effect.result" => "result",
                    .@"document.message.append" => if (defer_display) "content" else null,
                    else => null,
                };
                const skip: ?SkipField = if (deferred) |span| if (field) |key| .{ .name = key, .span = span } else null else null;
                return @unionInit(Action, name, try readActionRecord(@FieldType(Action, name), a, scratch, bytes, src, skip));
            },
        }
    }

    const SkipField = struct { name: []const u8, span: *?[]const u8 };

    fn readActionRecord(comptime T: type, a: Allocator, scratch: Allocator, bytes: anytype, src: *fixed.Tokenizer, skip: ?SkipField) anyerror!T {
        const info = @typeInfo(T).@"struct";
        var record = try fixed.Record(T).begin(src);
        var result: T = undefined;
        while (try record.next(a, bytes, src)) |field| switch (field) {
            inline else => |tag| {
                const name = @tagName(tag);
                const Field = @FieldType(T, name);
                if (info.field_attrs[@backingInt(tag)].default_value_ptr != null and src.peekByte() == 'n') return error.InvalidPayload;
                if (comptime Field == Value or (T == Message and std.mem.eql(u8, name, "content"))) {
                    if (skip) |lazy| if (std.mem.eql(u8, name, lazy.name)) {
                        var cursor = Cursor.initAtValue(src.*, scratch);
                        defer cursor.deinit();
                        const raw = try cursor.capture();
                        src.* = cursor.afterValue();
                        if (Field == Value) {
                            @field(result, name) = .null;
                        } else {
                            if (raw.kind != .array_begin) return error.InvalidPayload;
                            @field(result, name) = &.{};
                        }
                        lazy.span.* = raw.bytes;
                        continue;
                    };
                }
                @field(result, name) = try readActionField(Field, a, scratch, bytes, src, if (T == MessageAppend and Field == Message) skip else null);
            },
        };
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            if (!record.fields.seen.contains(@field(fixed.Fields(T).Field, name))) @field(result, name) = attrs.defaultValue(Field) orelse return error.MissingField;
        }
        return result;
    }

    fn readString(a: Allocator, bytes: anytype, src: *fixed.Tokenizer) ![]const u8 {
        if (@TypeOf(bytes) == []u8) return fixed.readString(a, bytes, src);
        const token = try src.expectString();
        const raw = token.text(bytes);
        if (token.tag == .string) return a.dupe(u8, raw);
        return fixed.Tokenizer.unescape(raw, try a.alloc(u8, raw.len));
    }

    fn readActionField(comptime T: type, a: Allocator, scratch: Allocator, bytes: anytype, src: *fixed.Tokenizer, skip: ?SkipField) anyerror!T {
        if (T == Value) {
            var cursor = Cursor.initAtValue(src.*, scratch);
            defer cursor.deinit();
            const value = if (@TypeOf(bytes) == []u8)
                try parseValueInPlace(a, scratch, &cursor, bytes)
            else blk: {
                const value = try cursor.read(Value, a, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" });
                try validateValue(scratch, value);
                break :blk value;
            };
            src.* = cursor.afterValue();
            return value;
        }
        if (T == Edit) {
            const Wire = struct { op: enum { drop, insert }, ids: []const []const u8, after: ?[]const u8 };
            var record = try fixed.Record(Wire).begin(src);
            var wire: Wire = undefined;
            while (try record.next(a, bytes, src)) |field| switch (field) {
                inline else => |f| @field(wire, @tagName(f)) = try readActionField(@FieldType(Wire, @tagName(f)), a, scratch, bytes, src, null),
            };
            if (!record.fields.seen.contains(.op) or !record.fields.seen.contains(.ids)) return error.MissingField;
            const after = record.fields.seen.contains(.after);
            if (wire.op == .drop and after) return error.UnknownField;
            if (wire.op == .insert and !after) return error.MissingField;
            return if (wire.op == .drop) .{ .drop = wire.ids } else .{ .insert = .{ .after = wire.after, .ids = wire.ids } };
        }
        return switch (@typeInfo(T)) {
            .@"struct" => try readActionRecord(T, a, scratch, bytes, src, skip),
            .optional => |info| blk: {
                if (src.peekByte() != 'n') break :blk try readActionField(info.child, a, scratch, bytes, src, skip);
                if ((try src.next() orelse return error.UnexpectedEndOfInput).tag != .null) return error.InvalidPayload;
                break :blk null;
            },
            .pointer => |info| blk: {
                if (T == []const u8) break :blk try readString(a, bytes, src);
                if (!src.skipIf('[')) return src.unexpected();
                if (src.skipIf(']')) break :blk &.{};
                var list: std.ArrayList(info.child) = .empty;
                while (true) {
                    try list.append(a, try readActionField(info.child, a, scratch, bytes, src, null));
                    if (!src.skipIf(',')) break;
                }
                if (!src.skipIf(']')) return src.unexpected();
                break :blk list.items;
            },
            .int => blk: {
                const token = (try src.next()) orelse return error.UnexpectedEndOfInput;
                if (token.tag != .number) return error.InvalidPayload;
                const value = try parseNumber(token.text(bytes));
                if (value != .integer or value.integer < 0) return error.InvalidPayload;
                break :blk std.math.cast(T, value.integer) orelse return error.InvalidNumber;
            },
            .bool => switch ((try src.next() orelse return error.UnexpectedEndOfInput).tag) {
                .true => true,
                .false => false,
                else => error.InvalidPayload,
            },
            .@"enum" => std.meta.stringToEnum(T, try fixed.readString(a, bytes, src)) orelse error.InvalidPayload,
            else => @compileError("unsupported journal action field: " ++ @typeName(T)),
        };
    }

    /// Construct a JSON document only for callers that explicitly request one.
    pub fn documentValue(self: Decoded, a: Allocator) !Value {
        const frame = self.frame;
        const wire: Envelope = .{
            .v = 1,
            .session_id = frame.session_id,
            .seq = frame.seq,
            .tx = frame.tx,
            .class = frame.action.class(),
            .op = @tagName(frame.action),
            .actor = frame.actor,
            .cause = frame.cause,
            .data = blk: {
                var data = switch (frame.action) {
                    inline else => |payload| try @import("SessionEncoding.zig").borrowedValue(a, payload),
                };
                if (self.deferred_payload) |raw| deferredSlot(&data, frame.action).* = try parseDeferred(a, frame.action, raw, null);
                break :blk data;
            },
        };
        var fields: std.json.ObjectMap = .empty;
        try fields.ensureTotalCapacity(a, self.order.len);
        for (self.order) |field| switch (field) {
            inline else => |f| {
                const name = @tagName(f);
                fields.putAssumeCapacityNoClobber(name, try tree.fromAny(a, @field(wire, name)));
            },
        };
        return .{ .object = fields };
    }
};

pub fn writeFrame(a: Allocator, writer: *std.Io.Writer, frame: Frame, order: []const EnvelopeField) !void {
    const encode = @import("SessionEncoding.zig");
    const wire: Envelope = .{ .v = 1, .session_id = frame.session_id, .seq = frame.seq, .tx = frame.tx, .class = frame.action.class(), .op = @tagName(frame.action), .actor = frame.actor, .cause = frame.cause, .data = .null };
    try writer.writeByte('{');
    for (order, 0..) |field, index| {
        if (index != 0) try writer.writeByte(',');
        switch (field) {
            .data => {
                try writer.writeAll("\"data\":");
                switch (frame.action) {
                    inline else => |payload| try encode.write(a, writer, payload),
                }
            },
            inline else => |tag| {
                const name = @tagName(tag);
                try writer.writeAll("\"" ++ name ++ "\":");
                try encode.write(a, writer, @field(wire, name));
            },
        }
    }
    try writer.writeByte('}');
}

/// Decoded records have unique keys and reject explicit null for fields with
/// omission defaults, so typed equality is structural JSON equality. Dynamic
/// leaves still compare their original JSON kinds and keys.
pub fn equal(a: Allocator, comptime T: type, left: T, right: T) Allocator.Error!bool {
    if (T == Value) return tree.equal(a, left, right);
    return switch (@typeInfo(T)) {
        .optional => |info| if (left) |item| if (right) |other| try equal(a, info.child, item, other) else false else right == null,
        .pointer => |info| blk: {
            if (T == []const u8) break :blk tree.equalBytes(left, right);
            if (left.len != right.len) break :blk false;
            for (left, right) |item, other| if (!try equal(a, info.child, item, other)) break :blk false;
            break :blk true;
        },
        .@"struct" => |info| blk: {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (!try equal(a, Field, @field(left, name), @field(right, name))) break :blk false;
            }
            break :blk true;
        },
        .@"union" => switch (left) {
            inline else => |payload, tag| if (right == tag) try equal(a, @TypeOf(payload), payload, @field(right, @tagName(tag))) else false,
        },
        else => left == right,
    };
}

pub const Owned = struct {
    document: std.json.Parsed(Value),
    frame: Frame,

    pub fn parse(gpa: Allocator, bytes: []const u8, max_bytes: usize) !Owned {
        if (bytes.len > max_bytes) std.log.warn("session frame bytes is {d}, above the expected {d}", .{ bytes.len, max_bytes });
        return decode(gpa, bytes);
    }

    pub fn decode(gpa: Allocator, bytes: []const u8) !Owned {
        return decodeObserved(gpa, bytes, .{});
    }

    pub fn decodeObserved(gpa: Allocator, bytes: []const u8, sink: ?SizeSink) !Owned {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        var buffer: [4096]u8 = undefined;
        var scratch = std.heap.BufferFirstAllocator.init(&buffer, gpa);
        const result = try Decoded.decode(arena.allocator(), scratch.allocator(), bytes, sink);
        return .{ .document = .{ .arena = arena, .value = try result.documentValue(arena.allocator()) }, .frame = result.frame };
    }

    pub fn deinit(self: *Owned) void {
        self.document.deinit();
        self.* = undefined;
    }
};

fn decodeFrame(wire: Envelope, sink: ?SizeSink, action: Action) !Frame {
    if (wire.v != 1) return error.UnsupportedFrameVersion;
    try id(sink, wire.session_id);
    try id(sink, wire.tx.id);
    try id(sink, wire.actor.id);
    try reference(wire.seq);
    if (wire.tx.count == 0 or wire.tx.index >= wire.tx.count) return error.InvalidTransaction;
    if (wire.cause) |cause| if (cause == 0 or cause >= wire.seq) return error.InvalidReference;
    if (action.class() != wire.class) return error.InvalidFrameClass;
    try validate(sink, action);
    return .{
        .session_id = wire.session_id,
        .seq = wire.seq,
        .tx = wire.tx,
        .actor = wire.actor,
        .cause = wire.cause,
        .action = action,
    };
}

const ParseContainer = struct {
    value: Value,
    key: ?[]const u8 = null,
};

fn parseValueInPlace(a: Allocator, scratch: Allocator, cursor: *Cursor, bytes: []u8) !Value {
    var stack: std.ArrayList(ParseContainer) = .empty;
    defer stack.deinit(scratch);
    while (true) {
        const token = try cursor.nextInPlace(bytes);
        if (token == .string and stack.items.len != 0) {
            const parent = &stack.items[stack.items.len - 1];
            if (parent.value == .object and parent.key == null) {
                parent.key = token.string;
                continue;
            }
        }
        const value: Value = switch (token) {
            .string => |text| .{ .string = text },
            .object_begin, .array_begin => {
                try stack.append(scratch, .{ .value = if (token == .object_begin) .{ .object = .empty } else .{ .array = .init(a) } });
                continue;
            },
            .object_end, .array_end => stack.pop().?.value,
            .number => |encoded| try parseNumber(encoded),
            .null => .null,
            .true => .{ .bool = true },
            .false => .{ .bool = false },
            .end_of_document => return error.UnexpectedEndOfInput,
            else => unreachable,
        };
        if (stack.items.len == 0) return value;
        const parent = &stack.items[stack.items.len - 1];
        switch (parent.value) {
            .array => try parent.value.array.append(value),
            .object => {
                const entry = try parent.value.object.getOrPut(a, parent.key.?);
                if (entry.found_existing) return error.DuplicateField;
                entry.value_ptr.* = value;
                parent.key = null;
            },
            else => unreachable,
        }
    }
}

fn parseNumber(bytes: []const u8) !Value {
    const value = Value.parseFromNumberSlice(bytes);
    switch (value) {
        .integer => |number| if (number < -@as(i64, max_sequence) or number > max_sequence) return error.InvalidJsonDomain,
        .float => |number| if (!std.math.isFinite(number)) return error.InvalidJsonDomain,
        .number_string => return error.InvalidJsonDomain,
        else => unreachable,
    }
    return value;
}

/// Copies protocol values into the caller's lifetime, including opaque JSON.
pub fn copy(comptime T: type, a: Allocator, value: T) Allocator.Error!T {
    if (T == Value) return @import("json_tree").copy(a, value);
    return switch (@typeInfo(T)) {
        .optional => |info| if (value) |item| try copy(info.child, a, item) else null,
        .pointer => |info| blk: {
            const result = try a.alloc(info.child, value.len);
            for (value, result) |item, *target| target.* = try copy(info.child, a, item);
            break :blk result;
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| @field(result, name) = try copy(Field, a, @field(value, name));
            break :blk result;
        },
        .@"union" => |info| blk: {
            inline for (info.field_names, info.field_types) |name, Field| if (@backingInt(value) == @backingInt(@field(info.tag_type.?, name))) break :blk @unionInit(T, name, try copy(Field, a, @field(value, name)));
            unreachable;
        },
        else => value,
    };
}

fn shape(comptime T: type, value: Value) anyerror!void {
    if (T == Value) return;
    if (T == Edit) return Edit.check(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (value != .object) return error.InvalidPayload;
            for (value.object.keys()) |key| {
                var known = false;
                inline for (info.field_names) |name| if (std.mem.eql(u8, key, name)) {
                    known = true;
                };
                if (!known) return error.UnknownField;
            }
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (value.object.get(name)) |item| {
                    if (attrs.default_value_ptr != null and item == .null) return error.InvalidPayload;
                    try shape(Field, item);
                } else if (attrs.default_value_ptr == null) return error.MissingField;
            }
        },
        .optional => |info| if (value != .null) {
            try shape(info.child, value);
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("frame payloads must not contain runtime pointers");
            if (info.child == u8) {
                if (value != .string) return error.InvalidPayload;
            } else {
                if (value != .array) return error.InvalidPayload;
                for (value.array.items) |item| try shape(info.child, item);
            }
        },
        .int => {
            if (value != .integer or value.integer < 0 or value.integer > max_sequence) return error.InvalidPayload;
        },
        .bool => if (value != .bool) return error.InvalidPayload,
        .@"enum" => if (value != .string) return error.InvalidPayload,
        else => @compileError("unsupported frame payload type"),
    }
}

pub fn validateValue(a: Allocator, root: Value) !void {
    var pending: std.ArrayList([]const Value) = .empty;
    defer pending.deinit(a);
    var next = root;
    while (true) {
        const children: []const Value = switch (next) {
            .object => |fields| blk: {
                for (fields.keys()) |key| if (!std.unicode.utf8ValidateSlice(key)) return error.InvalidJsonDomain;
                break :blk fields.values();
            },
            .array => |array| array.items,
            .string => |bytes| if (std.unicode.utf8ValidateSlice(bytes)) &.{} else return error.InvalidJsonDomain,
            .integer => |number| if (number >= -@as(i64, max_sequence) and number <= max_sequence) &.{} else return error.InvalidJsonDomain,
            .float => |number| if (std.math.isFinite(number)) &.{} else return error.InvalidJsonDomain,
            .number_string => return error.InvalidJsonDomain,
            .null, .bool => &.{},
        };
        if (children.len != 0) {
            if (children.len > 1) try pending.append(a, children[1..]);
            next = children[0];
        } else {
            const siblings = pending.pop() orelse return;
            if (siblings.len > 1) pending.appendAssumeCapacity(siblings[1..]);
            next = siblings[0];
        }
    }
}

fn id(sink: ?SizeSink, bytes: []const u8) !void {
    if (bytes.len == 0 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidId;
    for (bytes) |byte| if (byte < 32 or byte == 127) return error.InvalidId;
    if (sink) |reporter| reporter.report("identifier bytes", bytes.len, 256);
}
pub fn validProviderResponseId(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}
fn reference(seq: u64) !void {
    if (seq == 0 or seq > max_sequence) return error.InvalidReference;
}
fn version(sink: ?SizeSink, value: Version) !void {
    try id(sink, value.id);
}
fn hash(bytes: []const u8) !void {
    if (bytes.len != 64) return error.InvalidHash;
    for (bytes) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return error.InvalidHash;
}
fn object(value: Value) !void {
    if (value != .object) return error.InvalidPayload;
}
fn nullableObject(value: Value) !void {
    if (value != .null) try object(value);
}
fn harness(sink: ?SizeSink, value: HarnessValue) !void {
    try version(sink, value.contract);
}
fn validate(sink: ?SizeSink, action: Action) !void {
    switch (action) {
        .@"capability.bind" => |value| {
            try id(sink, value.name);
            try version(sink, value.service);
            try object(value.config);
        },
        .@"capability.unbind" => |value| {
            try id(sink, value.name);
            try reference(value.binding);
        },
        .@"control.set_model" => |value| {
            try id(sink, value.provider);
            try id(sink, value.model);
            try id(sink, value.route);
            if (value.credential_ref) |credential| try id(sink, credential);
            try version(sink, value.adapter);
            try object(value.kwargs);
            if (value.selection) |selection| try object(selection);
        },
        .@"control.provider_tool.register" => |value| {
            try id(sink, value.name);
            try object(value.definition);
            if (value.handler) |handler| try harness(sink, handler);
        },
        .@"control.provider_tool.deregister" => |value| {
            try id(sink, value.name);
            try reference(value.registration);
        },
        .@"control.extension" => |value| {
            try id(sink, value.namespace);
            try id(sink, value.action);
            try harness(sink, value.input);
        },
        .@"document.message.append" => |value| {
            const message = value.message;
            try id(sink, message.id);
            if (value.display_only) |display| {
                if (!display or message.role != .system or message.tool_calls != null or value.request != null or value.placement == null) return error.InvalidMessage;
            }
            if (message.tool_calls) |calls| {
                if (message.role != .assistant) return error.InvalidMessage;
                if (calls.len > 0 and value.request == null) return error.InvalidMessage;
                for (calls) |call| {
                    try id(sink, call.id);
                    try id(sink, call.name);
                }
            }
            if (message.role == .tool) {
                try id(sink, message.tool_call_id orelse return error.InvalidMessage);
            } else if (message.tool_call_id != null) return error.InvalidMessage;
            if (value.request) |request| try id(sink, request);
            if (value.source) |source| try reference(source);
            if (value.placement) |placement| {
                try id(sink, placement.context);
                if (placement.after) |after| try id(sink, after);
            }
            if (value.provenance) |provenance| {
                try hash(provenance.sha256);
            }
            for (message.content) |part| try content(sink, part);
        },
        .@"control.context.create" => |value| {
            try id(sink, value.id);
            if (value.base) |base| {
                try id(sink, base.context);
                if (base.through) |entry| try id(sink, entry);
                if (base.fork) |fork| {
                    if (base.through != null or fork.anchor > base.at) return error.InvalidReference;
                    try id(sink, fork.parent);
                    try reference(fork.anchor);
                    for (fork.selected) |entry| try id(sink, entry);
                }
            }
        },
        .@"control.context.select" => |value| try id(sink, value.context),
        .@"control.document_mutation" => |value| {
            try id(sink, value.context);
            if (value.edits.len == 0) return error.InvalidMutation;
            for (value.edits) |edit| {
                const ids = switch (edit) {
                    .drop => |ids| ids,
                    .insert => |insert| insert.ids,
                };
                if (ids.len == 0) return error.InvalidMutation;
                for (ids) |name| try id(sink, name);
                if (edit == .insert) if (edit.insert.after) |after| try id(sink, after);
            }
        },
        .@"control.model.request" => |value| {
            try id(sink, value.request_id);
            try id(sink, value.context);
            if (value.conversation) |scope| try id(sink, scope);
            try reference(value.model_frame);
            try version(sink, value.renderer);
            try object(value.kwargs);
            try hash(value.instructions_sha256);
            try hash(value.messages_sha256);
            try hash(value.tools_sha256);
        },
        .@"control.model.progress" => |value| {
            try id(sink, value.request_id);
            if (value.deferred) |deferred| {
                try id(sink, deferred.adapter);
                if (value.response_id.len != 0 or value.reattach != null or deferred.handle == .null or (value.next_poll_ms orelse 0) == 0) return error.InvalidProviderProgress;
            } else {
                if (!validProviderResponseId(value.response_id)) return error.InvalidProviderResponseId;
                if (sink) |reporter| reporter.report("provider response identifier bytes", value.response_id.len, 256);
            }
            if (value.cursor > max_sequence or (value.next_poll_ms orelse 0) > max_sequence) return error.InvalidProviderProgress;
        },
        .@"control.model.finish" => |value| {
            try id(sink, value.request_id);
            try nullableObject(value.usage);
            try nullableObject(value.diagnostic);
        },
        .@"control.effect.intent" => |value| {
            try id(sink, value.effect_id);
            try id(sink, value.endpoint.name);
            try reference(value.endpoint.binding);
            try id(sink, value.key);
            if (value.source_message) |message| try id(sink, message);
        },
        .@"control.effect.result" => |value| try id(sink, value.effect_id),
        .@"control.cancel" => |value| try reference(value.target),
    }
}

fn content(sink: ?SizeSink, part: Value) !void {
    if (part != .object) return error.InvalidContent;
    const kind = part.object.get("type") orelse return error.MissingField;
    if (kind != .string) return error.InvalidContent;
    const allowed: []const []const u8 = if (std.mem.eql(u8, kind.string, "text")) &.{ "type", "text" } else if (std.mem.eql(u8, kind.string, "json")) &.{ "type", "value" } else if (std.mem.eql(u8, kind.string, "binary")) &.{ "type", "media_type", "base64", "sha256" } else if (std.mem.eql(u8, kind.string, "provider_state")) &.{ "type", "provider", "format", "base64", "sha256" } else return error.InvalidContent;
    if (part.object.count() != allowed.len) return error.InvalidContent;
    for (allowed) |key| {
        const value = part.object.get(key) orelse return error.MissingField;
        if (!std.mem.eql(u8, key, "value") and value != .string) return error.InvalidContent;
    }
    if (part.object.get("provider")) |value| try id(sink, value.string);
    if (part.object.get("sha256")) |value| {
        try hash(value.string);
        try validateContentHash(part.object.get("base64").?.string, value.string);
    }
}

fn validateContentHash(encoded: []const u8, expected: []const u8) !void {
    const decoder = std.base64.standard.Decoder;
    const encoder = std.base64.standard.Encoder;
    _ = decoder.calcSizeForSlice(encoded) catch return error.InvalidContent;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var sha = Sha256.init(.{});
    var buffer: [3072]u8 = undefined;
    const chunk_size = encoder.calcSize(buffer.len);
    var offset: usize = 0;
    while (encoded.len - offset > chunk_size) : (offset += chunk_size) {
        const chunk = encoded[offset..][0..chunk_size];
        if (chunk[chunk_size - 1] == '=') return error.InvalidContent;
        decoder.decode(&buffer, chunk) catch return error.InvalidContent;
        sha.update(&buffer);
    }
    const last = encoded[offset..];
    const size = decoder.calcSizeForSlice(last) catch return error.InvalidContent;
    const decoded = buffer[0..size];
    decoder.decode(decoded, last) catch return error.InvalidContent;
    sha.update(decoded);
    const hex = std.fmt.bytesToHex(sha.finalResult(), .lower);
    if (!std.mem.eql(u8, &hex, expected)) return error.InvalidHash;

    // Complete four-character groups have a unique encoding. Check only
    // the last group, which may contain padding bits.
    if (last.len != 0) {
        const final_group_length = (decoded.len - 1) % 3 + 1;
        var canonical: [4]u8 = undefined;
        if (!std.mem.eql(u8, encoder.encode(&canonical, decoded[decoded.len - final_group_length ..]), last[last.len - 4 ..])) return error.InvalidContent;
    }
}

test "standard messages and opaque hosted tools need no runtime contract" {
    const a = std.testing.allocator;
    var message = try Owned.parse(a,
        \\{"v":1,"session_id":"test","seq":1,"tx":{"id":"t1","index":0,"count":1},"class":"document","op":"document.message.append","actor":{"kind":"user","id":"operator"},"cause":null,"data":{"message":{"id":"m1","role":"user","content":[{"type":"text","text":"hello"}]},"placement":{"context":"main","after":null}}}
    , 8192);
    defer message.deinit();
    try std.testing.expectEqual(Role.user, message.frame.action.@"document.message.append".message.role);
    var hosted = try Owned.parse(a,
        \\{"v":1,"session_id":"test","seq":2,"tx":{"id":"t2","index":0,"count":1},"class":"control","op":"control.provider_tool.register","actor":{"kind":"host","id":"host"},"cause":1,"data":{"name":"search","definition":{"type":"web_search"},"handler":null}}
    , 8192);
    defer hosted.deinit();
    try std.testing.expect(hosted.frame.action.@"control.provider_tool.register".handler == null);
}

test "missing nullable fields, unknown lifecycle actions and role misuse reject" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnknownAction, Owned.parse(a,
        \\{"v":1,"session_id":"test","seq":1,"tx":{"id":"t1","index":0,"count":1},"class":"control","op":"control.session.open","actor":{"kind":"host","id":"host"},"cause":null,"data":{}}
    , 8192));
    try std.testing.expectError(error.MissingField, Owned.parse(a,
        \\{"v":1,"session_id":"test","seq":1,"tx":{"id":"t1","index":0,"count":1},"class":"document","op":"document.message.append","actor":{"kind":"host","id":"host"},"cause":null,"data":{"message":{"id":"m1","role":"user","content":[]}}}
    , 8192));
    try std.testing.expectError(error.InvalidMessage, Owned.parse(a,
        \\{"v":1,"session_id":"test","seq":1,"tx":{"id":"t1","index":0,"count":1},"class":"document","op":"document.message.append","actor":{"kind":"host","id":"host"},"cause":null,"data":{"message":{"id":"m1","role":"user","content":[],"tool_calls":[]},"placement":null}}
    , 8192));
}
