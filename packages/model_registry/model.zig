//! The two persistent catalog record types and their JSON projection.
//!
//! `Provider` and `Model` are the only records a `Catalog` stores. Every
//! `[]const u8` and slice they hold points into the owning `Catalog`'s `text`,
//! `tokens`, or `models` blocks, so a record is never individually allocated and
//! releasing a catalog releases every string it owns at once.
//!
//! `Pricing` and `ImageResize` are plain value groups, not records: the version
//! 2 document nests them, so keeping them nested keeps the on-disk schema
//! unchanged without adding an allocation.

const std = @import("std");

/// Where the effective value of a provider or model came from.
pub const Origin = enum {
    /// Public catalog data: the bundled document or `data/providers/`.
    base,
    /// A user document or user override.
    user,
    /// A harness injection through `Registry.putProvider`.
    injected,
};

pub const Pricing = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
};

pub const ImageResize = struct {
    max_width: ?u32 = null,
    max_height: ?u32 = null,
    max_bytes: ?u64 = null,
    jpeg_quality: ?u8 = null,
};

pub const Model = struct {
    id: []const u8,
    name: []const u8,
    transports: []const []const u8 = &.{},
    reasoning_efforts: []const []const u8 = &.{},
    context_window: ?u64 = null,
    max_output_tokens: ?u32 = null,
    image_resize: ?ImageResize = null,
    pricing: Pricing = .{},
    source_url: ?[]const u8 = null,
    origin: Origin = .base,

    pub fn supports(self: Model, transport: []const u8) bool {
        for (self.transports) |item| if (std.mem.eql(u8, item, transport)) return true;
        return false;
    }

    pub fn thinkingProfile(self: Model) !?@import("agent").thinking.Profile {
        if (self.reasoning_efforts.len == 0) return null;
        var profile: @import("agent").thinking.Profile = .{};
        var known: usize = 0;
        for (self.reasoning_efforts) |effort| {
            const level = @import("agent").thinking.parse(effort) catch continue;
            known += 1;
            if (profile.supports(level)) return error.DuplicateThinkingLevel;
            profile.entries[@backingInt(level)] = if (std.mem.eql(u8, effort, "off")) .omitted else .{ .effort = if (level == .off) "none" else @tagName(level) };
        }
        return if (known == 0) null else profile;
    }

    /// The version 2 model shape. `origin` is in-memory only, and the optional
    /// fields follow `emit_null_optional_fields = false`: they are omitted when
    /// null, while `transports`, `reasoning_efforts` and `pricing` always appear.
    pub fn jsonStringify(self: Model, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("transports");
        try jw.write(self.transports);
        try jw.objectField("reasoning_efforts");
        try jw.write(self.reasoning_efforts);
        if (self.context_window) |value| {
            try jw.objectField("context_window");
            try jw.write(value);
        }
        if (self.max_output_tokens) |value| {
            try jw.objectField("max_output_tokens");
            try jw.write(value);
        }
        if (self.image_resize) |value| {
            try jw.objectField("image_resize");
            try jw.write(value);
        }
        try jw.objectField("pricing");
        try jw.write(self.pricing);
        if (self.source_url) |value| {
            try jw.objectField("source_url");
            try jw.write(value);
        }
        try jw.endObject();
    }
};

pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    api_key_env: []const u8,
    source_url: ?[]const u8 = null,
    retrieved_at: ?[]const u8 = null,
    models: []const Model,
    origin: Origin = .base,

    pub fn find(self: *const Provider, id: []const u8) ?*const Model {
        for (self.models) |*model| if (std.mem.eql(u8, model.id, id)) return model;
        return null;
    }

    pub fn jsonStringify(self: Provider, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("name");
        try jw.write(self.name);
        try jw.objectField("base_url");
        try jw.write(self.base_url);
        try jw.objectField("api_key_env");
        try jw.write(self.api_key_env);
        if (self.source_url) |value| {
            try jw.objectField("source_url");
            try jw.write(value);
        }
        if (self.retrieved_at) |value| {
            try jw.objectField("retrieved_at");
            try jw.write(value);
        }
        try jw.objectField("models");
        try jw.write(self.models);
        try jw.endObject();
    }
};

pub const OverrideScope = enum { model, provider };

/// A version 2 document. Loading decodes this shape and then discards it; only
/// serialization still names it, so it holds no ownership.
pub const Config = struct {
    version: u32 = 2,
    /// How this document overrides lower-priority documents. `model` replaces
    /// matching models by ID while preserving unmentioned models; `provider`
    /// replaces each matching provider record and its complete model list.
    override_scope: []const u8 = "model",
    providers: []const Provider,

    pub fn scope(self: Config) !OverrideScope {
        return std.meta.stringToEnum(OverrideScope, self.override_scope) orelse error.InvalidOverrideScope;
    }
};

/// A catalog token: an identifier, transport, effort name, or credential
/// variable. It is non-empty and free of control characters and spaces.
pub fn token(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    return true;
}
