//! Catalog ingestion: decode version 2 documents with Kit's tokenizer, merge
//! layers by origin, and materialize one exact-size catalog.
//!
//! Merging works on ordinary records whose slices point at whatever owns the
//! bytes for the duration of one build: the source documents, the build arena,
//! a caller's fetched data, or the catalog being replaced. `materialize` then
//! copies only the live records into a single allocation sized from exact
//! totals, so a published catalog holds no history and no slack.

const std = @import("std");
const types = @import("model.zig");
const Tokenizer = @import("kit").json.Tokenizer;
const SizeSink = @import("agent").session_protocol.Transaction.SizeSink;
const Allocator = std.mem.Allocator;

/// Advisory threshold for one catalog document. A larger document still loads;
/// the warning names the size so an operator can see why startup is slow.
pub const expected_config_bytes = 32 * 1024 * 1024;

/// What a refresh or an injection did to the effective catalog.
pub const Outcome = enum {
    changed,
    unchanged,
    /// A user or injected record outranks the incoming layer, so nothing changed.
    retained_override,
};

/// A published catalog: one allocation holding every provider, model, name
/// list and string byte, in that order.
pub const Catalog = struct {
    memory: []align(alignment.toByteUnits()) u8 = &.{},
    providers: []const types.Provider = &.{},

    pub fn deinit(self: *Catalog, gpa: Allocator) void {
        gpa.free(self.memory);
        self.* = .{};
    }
};

const alignment: std.mem.Alignment = .of(types.Model);
comptime {
    std.debug.assert(@alignOf(types.Provider) <= alignment.toByteUnits());
    std.debug.assert(@alignOf([]const u8) <= alignment.toByteUnits());
    std.debug.assert(@sizeOf(types.Provider) % @alignOf(types.Model) == 0);
    std.debug.assert(@sizeOf(types.Model) % @alignOf([]const u8) == 0);
}

/// A provider being merged. `record.models` is ignored until materialize.
pub const Work = struct {
    record: types.Provider,
    models: std.ArrayListUnmanaged(types.Model) = .empty,
};

pub const Document = struct {
    scope: types.OverrideScope,
    providers: []const Work,
};

pub const Builder = struct {
    arena: Allocator,
    warnings: SizeSink = .{},
    providers: std.ArrayListUnmanaged(Work) = .empty,
    /// The document being decoded, before it is merged into `providers`.
    layer: std.ArrayListUnmanaged(Work) = .empty,

    /// Decode one document. Strings borrow `bytes` or the arena, so `bytes`
    /// must outlive the build.
    pub fn decode(self: *Builder, bytes: []const u8) !Document {
        self.layer = .empty;
        self.warnings.report("model registry bytes", bytes.len, expected_config_bytes);
        var decoder: Decoder = .{ .builder = self, .input = bytes, .tok = undefined, .window = undefined };
        decoder.tok = Tokenizer.init(bytes, &decoder.window);
        const scope = try decoder.document();
        return .{ .scope = scope, .providers = self.layer.items };
    }

    /// Merge a decoded document at `origin`, lowest priority first.
    pub fn apply(self: *Builder, document: Document, origin: types.Origin) !void {
        for (document.providers) |incoming| {
            var next = incoming;
            stamp(&next, origin);
            const existing = self.find(next.record.id) orelse {
                try self.providers.append(self.arena, next);
                continue;
            };
            switch (document.scope) {
                .provider => existing.* = next,
                .model => {
                    // A model layer cannot re-point the provider it extends.
                    inline for (.{ "base_url", "api_key_env" }) |field| {
                        const value = @field(next.record, field);
                        if (value.len != 0 and !std.mem.eql(u8, value, @field(existing.record, field))) return error.ConflictingProviderRoute;
                    }
                    for (next.models.items) |model| try self.put(&existing.models, model);
                },
            }
        }
    }

    /// Start from the published catalog. Records keep pointing into it, which
    /// stays alive until the new catalog replaces it.
    pub fn seed(self: *Builder, current: []const types.Provider) !void {
        try self.providers.ensureUnusedCapacity(self.arena, current.len);
        for (current) |provider| self.providers.appendAssumeCapacity(try self.work(provider));
    }

    pub fn find(self: *Builder, id: []const u8) ?*Work {
        for (self.providers.items) |*provider| {
            if (std.mem.eql(u8, provider.record.id, id)) return provider;
        }
        return null;
    }

    /// Replace one public provider with freshly fetched data. The listing owns
    /// the provider's route fields and model membership; models the user or a
    /// harness owns are retained, and fields the listing leaves empty keep the
    /// values the catalog already knows. A user or injected provider is kept.
    pub fn refresh(self: *Builder, fetched: *const types.Provider) !Outcome {
        var next = try self.work(fetched.*);
        stamp(&next, .base);
        sortModels(next.models.items);
        const prior = self.find(fetched.id) orelse {
            try self.providers.append(self.arena, next);
            return .changed;
        };
        if (prior.record.origin != .base) return .retained_override;
        for (next.models.items) |*model| {
            if (findModel(prior.models.items, model.id)) |old| fillMissing(model, old);
        }
        for (prior.models.items) |model| {
            if (model.origin != .base) try self.put(&next.models, model);
        }
        sortModels(next.models.items);
        // Polling the same content must not publish for its timestamp alone.
        if (same(types.Provider, withoutTimestamp(prior.record), withoutTimestamp(next.record)) and sameModels(prior.models.items, next.models.items)) return .unchanged;
        prior.* = next;
        return .changed;
    }

    /// Place a whole provider above every layer.
    pub fn inject(self: *Builder, source: *const types.Provider) !Outcome {
        var next = try self.work(source.*);
        stamp(&next, .injected);
        sortModels(next.models.items);
        const prior = self.find(source.id) orelse {
            try self.providers.append(self.arena, next);
            return .changed;
        };
        if (same(types.Provider, prior.record, next.record) and sameModels(prior.models.items, next.models.items)) return .unchanged;
        prior.* = next;
        return .changed;
    }

    /// Copy the live records into one exact-size allocation from `gpa`.
    pub fn materialize(self: *Builder, gpa: Allocator) !Catalog {
        std.mem.sort(Work, self.providers.items, {}, struct {
            fn lessThan(_: void, left: Work, right: Work) bool {
                return std.mem.order(u8, left.record.id, right.record.id) == .lt;
            }
        }.lessThan);
        var count: Packer = .{};
        var model_count: usize = 0;
        for (self.providers.items) |provider| {
            sortModels(provider.models.items);
            _ = count.provider(provider.record, &.{});
            for (provider.models.items) |model| _ = count.model(model);
            model_count += provider.models.items.len;
        }
        const provider_bytes = self.providers.items.len * @sizeOf(types.Provider);
        const model_bytes = model_count * @sizeOf(types.Model);
        const token_bytes = count.token_len * @sizeOf([]const u8);
        const memory = try gpa.alignedAlloc(u8, alignment, provider_bytes + model_bytes + token_bytes + count.text_len);
        const base = memory.ptr;
        const providers = @as([*]types.Provider, @ptrCast(@alignCast(base)))[0..self.providers.items.len];
        const models = @as([*]types.Model, @ptrCast(@alignCast(base + provider_bytes)))[0..model_count];
        var fill: Packer = .{
            .fill = true,
            .tokens = @as([*][]const u8, @ptrCast(@alignCast(base + provider_bytes + model_bytes)))[0..count.token_len],
            .text = memory[provider_bytes + model_bytes + token_bytes ..],
        };
        var cursor: usize = 0;
        for (self.providers.items, providers) |provider, *target| {
            const owned = models[cursor..][0..provider.models.items.len];
            for (provider.models.items, owned) |model, *out| out.* = fill.model(model);
            target.* = fill.provider(provider.record, owned);
            cursor += owned.len;
        }
        std.debug.assert(fill.text_len == count.text_len and fill.token_len == count.token_len);
        return .{ .memory = memory, .providers = providers };
    }

    fn work(self: *Builder, provider: types.Provider) !Work {
        var result: Work = .{ .record = provider };
        result.record.models = &.{};
        try result.models.appendSlice(self.arena, provider.models);
        return result;
    }

    fn put(self: *Builder, list: *std.ArrayListUnmanaged(types.Model), model: types.Model) !void {
        if (findModel(list.items, model.id)) |slot| slot.* = model else try list.append(self.arena, model);
    }
};

/// Counts, then fills, the strings and name lists of the records it packs.
const Packer = struct {
    fill: bool = false,
    text: []u8 = &.{},
    tokens: [][]const u8 = &.{},
    text_len: usize = 0,
    token_len: usize = 0,

    fn str(self: *Packer, bytes: []const u8) []const u8 {
        defer self.text_len += bytes.len;
        if (!self.fill) return bytes;
        const out = self.text[self.text_len..][0..bytes.len];
        @memcpy(out, bytes);
        return out;
    }

    fn optional(self: *Packer, bytes: ?[]const u8) ?[]const u8 {
        return if (bytes) |value| self.str(value) else null;
    }

    fn names(self: *Packer, items: []const []const u8) []const []const u8 {
        defer self.token_len += items.len;
        if (!self.fill) {
            for (items) |item| _ = self.str(item);
            return items;
        }
        const out = self.tokens[self.token_len..][0..items.len];
        for (items, out) |item, *target| target.* = self.str(item);
        return out;
    }

    fn model(self: *Packer, source: types.Model) types.Model {
        var out = source;
        out.id = self.str(source.id);
        out.name = self.str(source.name);
        out.source_url = self.optional(source.source_url);
        out.transports = self.names(source.transports);
        out.reasoning_efforts = self.names(source.reasoning_efforts);
        return out;
    }

    fn provider(self: *Packer, source: types.Provider, models: []const types.Model) types.Provider {
        var out = source;
        inline for (.{ "id", "name", "base_url", "api_key_env" }) |field| @field(out, field) = self.str(@field(source, field));
        out.source_url = self.optional(source.source_url);
        out.retrieved_at = self.optional(source.retrieved_at);
        out.models = models;
        return out;
    }
};

fn stamp(record: *Work, origin: types.Origin) void {
    record.record.origin = origin;
    for (record.models.items) |*model| model.origin = origin;
}

fn sortModels(items: []types.Model) void {
    std.mem.sort(types.Model, items, {}, struct {
        fn lessThan(_: void, left: types.Model, right: types.Model) bool {
            return std.mem.order(u8, left.id, right.id) == .lt;
        }
    }.lessThan);
}

fn findModel(items: []types.Model, id: []const u8) ?*types.Model {
    for (items) |*model| if (std.mem.eql(u8, model.id, id)) return model;
    return null;
}

/// Fill fields the listing left empty with the metadata the catalog already
/// knows. Membership still comes from the listing alone.
fn fillMissing(model: *types.Model, prior: *const types.Model) void {
    if (model.name.len == 0 or std.mem.eql(u8, model.name, model.id)) model.name = prior.name;
    if (model.transports.len == 0) model.transports = prior.transports;
    if (model.reasoning_efforts.len == 0) model.reasoning_efforts = prior.reasoning_efforts;
    inline for (.{ "context_window", "max_output_tokens", "image_resize", "source_url" }) |field| {
        if (@field(model, field) == null) @field(model, field) = @field(prior, field);
    }
    inline for (@typeInfo(types.Pricing).@"struct".field_names) |field| {
        if (@field(model.pricing, field) == null) @field(model.pricing, field) = @field(prior.pricing, field);
    }
}

fn withoutTimestamp(provider: types.Provider) types.Provider {
    var result = provider;
    result.retrieved_at = null;
    result.models = &.{};
    return result;
}

fn sameModels(left: []const types.Model, right: []const types.Model) bool {
    if (left.len != right.len) return false;
    for (left, right) |one, two| if (!same(types.Model, one, two)) return false;
    return true;
}

/// Structural equality over record fields, comparing slices by content.
fn same(comptime T: type, left: T, right: T) bool {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, field_type| {
                if (!same(field_type, @field(left, name), @field(right, name))) return false;
            }
            return true;
        },
        .optional => |info| {
            if (left == null or right == null) return left == null and right == null;
            return same(info.child, left.?, right.?);
        },
        .pointer => |info| {
            if (info.size != .slice) @compileError("unsupported field");
            if (left.len != right.len) return false;
            for (left, right) |one, two| if (!same(info.child, one, two)) return false;
            return true;
        },
        else => return left == right,
    }
}

// Bounds from the catalog contract.
const max_json_integer: u64 = 9007199254740991;

const Decoder = struct {
    builder: *Builder,
    input: []const u8,
    tok: Tokenizer,
    window: Tokenizer.Window,

    fn failure(self: *Decoder) Tokenizer.Error {
        return self.tok.unexpected();
    }

    fn skip(self: *Decoder, comptime byte: u8) Tokenizer.Error!void {
        if (!self.tok.skipIf(byte)) return self.failure();
    }

    /// A string value. Unescaped strings borrow the input.
    fn string(self: *Decoder) ![]const u8 {
        const token = try self.tok.expectString();
        const content = token.text(self.input);
        if (token.tag == .string) return content;
        const buffer = try self.builder.arena.alloc(u8, content.len);
        return try Tokenizer.unescape(content, buffer);
    }

    fn integer(self: *Decoder, comptime T: type) !T {
        const token = (try self.tok.next()) orelse return self.failure();
        if (token.tag != .number) return self.failure();
        const text = token.text(self.input);
        if (text.len == 0 or text[0] == '-') return error.InvalidModelLimits;
        const value = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidModelLimits;
        if (value > std.math.maxInt(T)) return error.InvalidModelLimits;
        return @intCast(value);
    }

    /// The first field or element of an object or array, or false when it is
    /// empty. A closing delimiter is only legal here, never right after a
    /// comma, so `{"a":1,}` and `[1,]` are rejected.
    fn first(self: *Decoder, comptime close: u8) !bool {
        return !self.tok.skipIf(close);
    }

    /// The next field name, which must follow a comma consumed by `next`.
    fn key(self: *Decoder) ![]const u8 {
        if (self.tok.peekByte() == '}') return self.failure();
        const name = try self.string();
        try self.skip(':');
        return name;
    }

    /// Returns whether another field or element follows.
    fn next(self: *Decoder, comptime close: u8) !bool {
        if (self.tok.skipIf(close)) return false;
        try self.skip(',');
        return true;
    }

    fn document(self: *Decoder) !types.OverrideScope {
        try self.skip('{');
        var version: ?u32 = null;
        var scope: ?types.OverrideScope = null;
        var seen: u32 = 0;
        if (try self.first('}')) while (true) {
            const name = try self.key();
            if (std.mem.eql(u8, name, "version")) {
                try mark(&seen, 0);
                version = try self.integer(u32);
            } else if (std.mem.eql(u8, name, "override_scope")) {
                try mark(&seen, 1);
                scope = std.meta.stringToEnum(types.OverrideScope, try self.string()) orelse return error.InvalidOverrideScope;
            } else if (std.mem.eql(u8, name, "providers")) {
                try mark(&seen, 2);
                try self.skip('[');
                if (try self.first(']')) while (true) {
                    try self.provider();
                    if (!try self.next(']')) break;
                };
            } else return error.UnknownField;
            if (!try self.next('}')) break;
        };
        if (seen & 0b001 == 0 or seen & 0b100 == 0) return error.MissingField;
        if (version.? != 2) return error.UnsupportedRegistryVersion;
        if (!try self.tok.isEnd()) return self.failure();
        return scope orelse .model;
    }

    fn provider(self: *Decoder) !void {
        const arena = self.builder.arena;
        try self.skip('{');
        var record: Work = .{ .record = .{ .id = "", .name = "", .base_url = "", .api_key_env = "", .models = &.{} } };
        var seen: u32 = 0;
        if (try self.first('}')) while (true) {
            const name = try self.key();
            if (std.mem.eql(u8, name, "id")) {
                try mark(&seen, 0);
                record.record.id = try self.string();
            } else if (std.mem.eql(u8, name, "name")) {
                try mark(&seen, 1);
                record.record.name = try self.string();
            } else if (std.mem.eql(u8, name, "base_url")) {
                try mark(&seen, 2);
                record.record.base_url = try self.string();
            } else if (std.mem.eql(u8, name, "api_key_env")) {
                try mark(&seen, 3);
                record.record.api_key_env = try self.string();
            } else if (std.mem.eql(u8, name, "source_url")) {
                try mark(&seen, 4);
                record.record.source_url = try self.optionalString();
            } else if (std.mem.eql(u8, name, "retrieved_at")) {
                try mark(&seen, 5);
                record.record.retrieved_at = try self.optionalString();
            } else if (std.mem.eql(u8, name, "models")) {
                try mark(&seen, 6);
                try self.skip('[');
                if (try self.first(']')) while (true) {
                    const entry = try self.model();
                    if (findModel(record.models.items, entry.id) != null) return error.DuplicateModel;
                    try record.models.append(arena, entry);
                    if (!try self.next(']')) break;
                };
            } else return error.UnknownField;
            if (!try self.next('}')) break;
        };
        if ((seen & 0b1001111) != 0b1001111) return error.MissingField;
        const id = record.record.id;
        if (!types.token(id) or record.record.name.len == 0) return error.InvalidProvider;
        self.builder.warnings.report("provider ID bytes", id.len, 128);
        for (self.builder.layer.items) |prior| {
            if (std.mem.eql(u8, prior.record.id, id)) return error.DuplicateProvider;
        }
        try self.builder.layer.append(arena, record);
    }

    fn model(self: *Decoder) !types.Model {
        try self.skip('{');
        var record: types.Model = .{ .id = "", .name = "" };
        var seen: u32 = 0;
        if (try self.first('}')) while (true) {
            const name = try self.key();
            if (std.mem.eql(u8, name, "id")) {
                try mark(&seen, 0);
                record.id = try self.string();
            } else if (std.mem.eql(u8, name, "name")) {
                try mark(&seen, 1);
                record.name = try self.string();
            } else if (std.mem.eql(u8, name, "transports")) {
                try mark(&seen, 2);
                record.transports = try self.names("transport name bytes");
            } else if (std.mem.eql(u8, name, "reasoning_efforts")) {
                try mark(&seen, 3);
                record.reasoning_efforts = try self.names("reasoning effort name bytes");
            } else if (std.mem.eql(u8, name, "context_window")) {
                try mark(&seen, 4);
                record.context_window = try self.limit(u64);
            } else if (std.mem.eql(u8, name, "max_output_tokens")) {
                try mark(&seen, 5);
                record.max_output_tokens = try self.limit(u32);
            } else if (std.mem.eql(u8, name, "image_resize")) {
                try mark(&seen, 6);
                record.image_resize = try self.imageResize();
            } else if (std.mem.eql(u8, name, "pricing")) {
                try mark(&seen, 7);
                record.pricing = try self.pricing();
            } else if (std.mem.eql(u8, name, "source_url")) {
                try mark(&seen, 8);
                record.source_url = try self.optionalString();
            } else return error.UnknownField;
            if (!try self.next('}')) break;
        };
        if ((seen & 0b11) != 0b11) return error.MissingField;
        if (!types.token(record.id) or record.name.len == 0) return error.InvalidModel;
        self.builder.warnings.report("model ID bytes", record.id.len, 512);
        return record;
    }

    fn optionalString(self: *Decoder) !?[]const u8 {
        if (try self.nullLiteral()) return null;
        return try self.string();
    }

    fn nullLiteral(self: *Decoder) !bool {
        if (self.tok.peekByte() != 'n') return false;
        const token = (try self.tok.next()) orelse return self.failure();
        if (token.tag != .null) return self.failure();
        return true;
    }

    fn names(self: *Decoder, measurement: []const u8) ![]const []const u8 {
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        try self.skip('[');
        if (try self.first(']')) while (true) {
            const text = try self.string();
            if (!types.token(text)) return error.InvalidModelApi;
            self.builder.warnings.report(measurement, text.len, 128);
            for (list.items) |prior| if (std.mem.eql(u8, prior, text)) return error.InvalidModelApi;
            try list.append(self.builder.arena, text);
            if (!try self.next(']')) break;
        };
        return list.items;
    }

    fn pricing(self: *Decoder) !types.Pricing {
        try self.skip('{');
        var result: types.Pricing = .{};
        var seen: u32 = 0;
        if (try self.first('}')) while (true) {
            const name = try self.key();
            inline for (@typeInfo(types.Pricing).@"struct".field_names, 0..) |field, index| {
                if (std.mem.eql(u8, name, field)) {
                    try mark(&seen, index);
                    @field(result, field) = try self.price();
                    break;
                }
            } else return error.UnknownField;
            if (!try self.next('}')) break;
        };
        return result;
    }

    fn price(self: *Decoder) !?f64 {
        if (try self.nullLiteral()) return null;
        const value = try self.tok.expectFloat();
        if (!std.math.isFinite(value) or value < 0) return error.InvalidPrice;
        return value;
    }

    fn imageResize(self: *Decoder) !?types.ImageResize {
        if (try self.nullLiteral()) return null;
        try self.skip('{');
        var result: types.ImageResize = .{};
        var seen: u32 = 0;
        if (try self.first('}')) while (true) {
            const name = try self.key();
            inline for (@typeInfo(types.ImageResize).@"struct".field_names, @typeInfo(types.ImageResize).@"struct".field_types, 0..) |field_name, field_type, index| {
                if (std.mem.eql(u8, name, field_name)) {
                    try mark(&seen, index);
                    @field(result, field_name) = try self.limit(@typeInfo(field_type).optional.child);
                    break;
                }
            } else return error.UnknownField;
            if (!try self.next('}')) break;
        };
        if (result.jpeg_quality) |quality| if (quality > 100) return error.InvalidModelLimits;
        return result;
    }

    /// A positive JSON integer limit, or null.
    fn limit(self: *Decoder, comptime T: type) !?T {
        if (try self.nullLiteral()) return null;
        const value = try self.integer(u64);
        if (value == 0 or value > max_json_integer or value > std.math.maxInt(T)) return error.InvalidModelLimits;
        return @intCast(value);
    }

    fn mark(seen: *u32, index: u5) !void {
        const bit = @as(u32, 1) << index;
        if (seen.* & bit != 0) return error.DuplicateField;
        seen.* |= bit;
    }
};
