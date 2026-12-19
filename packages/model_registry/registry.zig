//! The catalog registry: the latest effective providers and models.
//!
//! A `Registry` is a plain single-threaded value owned by the host loop. It
//! holds exactly one catalog, allocated as one block sized from exact totals,
//! so memory is linear in the current catalog's size. Every mutation builds the
//! next catalog in a transient arena, materializes it, and frees the previous
//! block. There is no stored history of the documents that produced the current
//! state; each record carries an `Origin` instead, which is what lets a public
//! refresh replace public data while retaining user and harness overrides.
//!
//! Slices returned by the accessors are valid until the next mutation. Code
//! that keeps catalog data longer stores IDs or owned copies, and worker
//! threads receive copies rather than reading the registry.

const std = @import("std");
const types = @import("model.zig");
const ingest = @import("ingest.zig");
const catalog_json = @import("catalog_json.zig");
const tracing = @import("kit").tracing;
const SizeSink = @import("agent").session_protocol.Transaction.SizeSink;
const Allocator = std.mem.Allocator;

pub const Origin = types.Origin;
pub const Outcome = ingest.Outcome;

pub const Registry = struct {
    gpa: Allocator,
    io: std.Io,
    catalog: ingest.Catalog = .{},

    pub fn init(gpa: Allocator, io: std.Io) Registry {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Registry) void {
        self.catalog.deinit(self.gpa);
        self.* = undefined;
    }

    // -- loading -----------------------------------------------------------

    pub const Source = struct {
        bytes: ?[]const u8 = null,
        path: ?[]const u8 = null,
        origin: Origin = .base,
    };

    pub fn parse(self: *Registry, bytes: []const u8) !void {
        return self.loadSourcesObserved(&.{.{ .bytes = bytes }}, false, .{});
    }

    pub fn parseObserved(self: *Registry, bytes: []const u8, warnings: SizeSink) !void {
        return self.loadSourcesObserved(&.{.{ .bytes = bytes }}, false, warnings);
    }

    pub fn parseUser(self: *Registry, bytes: []const u8) !void {
        return self.loadSourcesObserved(&.{.{ .bytes = bytes, .origin = .user }}, false, .{});
    }

    pub fn load(self: *Registry, path: []const u8) !void {
        return self.loadSourcesObserved(&.{.{ .path = path }}, false, .{});
    }

    pub fn loadObserved(self: *Registry, path: []const u8, warnings: SizeSink) !void {
        return self.loadSourcesObserved(&.{.{ .path = path }}, false, warnings);
    }

    pub fn bundled(self: *Registry) !void {
        return self.loadSourcesObserved(&.{}, true, .{});
    }

    /// Replace the catalog with documents merged in priority order, lowest
    /// first. Each source states whether its records are public data or user
    /// overrides; where the bytes come from does not matter.
    pub fn loadSources(self: *Registry, sources: []const Source, include_embedded: bool) !void {
        return self.loadSourcesObserved(sources, include_embedded, .{});
    }

    pub fn loadSourcesObserved(self: *Registry, sources: []const Source, include_embedded: bool, warnings: SizeSink) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var build: ingest.Builder = .{ .arena = arena.allocator(), .warnings = warnings };
        if (include_embedded) {
            const span = tracing.beginEvent("cpi.registry.decode");
            defer tracing.endEvent(span);
            try build.apply(try build.decode(@embedFile("data/models.json")), .base);
        }
        for (sources) |source| {
            const bytes = source.bytes orelse blk: {
                const span = tracing.beginEvent("cpi.registry.read_file");
                defer tracing.endEvent(span);
                break :blk try std.Io.Dir.cwd().readFileAlloc(self.io, source.path orelse return error.MissingSource, arena.allocator(), .unlimited);
            };
            try build.apply(try build.decode(bytes), source.origin);
        }
        try self.commit(&build);
    }

    /// Load paths in priority order as public catalog data, with the embedded
    /// document lowest when requested.
    pub fn loadLayersObserved(self: *Registry, paths: []const []const u8, include_embedded: bool, warnings: SizeSink) !void {
        const sources = try self.gpa.alloc(Source, paths.len);
        defer self.gpa.free(sources);
        for (paths, sources) |path, *source| source.* = .{ .path = path };
        return self.loadSourcesObserved(sources, include_embedded, warnings);
    }

    // -- mutation ----------------------------------------------------------

    /// Replace one provider with freshly fetched public data. The provider is
    /// skipped when a user document or an injection owns it, and the models a
    /// user or harness owns are retained when it is replaced.
    pub fn refreshProvider(self: *Registry, fetched: *const types.Provider, warnings: SizeSink) !Outcome {
        return self.refreshProviders(&.{fetched.*}, warnings);
    }

    pub fn refreshProviders(self: *Registry, fetched: []const types.Provider, warnings: SizeSink) !Outcome {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var build: ingest.Builder = .{ .arena = arena.allocator(), .warnings = warnings };
        try build.seed(self.catalog.providers);
        // Validate only the providers this layer may replace: malformed public
        // data for a provider a user owns must not reject the batch.
        var eligible: std.ArrayListUnmanaged(types.Provider) = .empty;
        for (fetched) |provider| {
            if (build.find(provider.id)) |prior| if (prior.record.origin != .base) continue;
            try eligible.append(build.arena, provider);
        }
        if (eligible.items.len == 0) return .retained_override;
        try validateValue(build.arena, eligible.items, warnings);
        var outcome: Outcome = .unchanged;
        for (eligible.items) |*provider| {
            if (try build.refresh(provider) == .changed) outcome = .changed;
        }
        if (outcome == .changed) try self.commit(&build);
        return outcome;
    }

    /// Place a whole provider above every document layer.
    pub fn putProvider(self: *Registry, provider: types.Provider) !Outcome {
        return self.putProviderObserved(provider, .{});
    }

    pub fn putProviderObserved(self: *Registry, provider: types.Provider, warnings: SizeSink) !Outcome {
        try validateValue(self.gpa, &.{provider}, warnings);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var build: ingest.Builder = .{ .arena = arena.allocator(), .warnings = warnings };
        try build.seed(self.catalog.providers);
        const outcome = try build.inject(&provider);
        if (outcome == .changed) try self.commit(&build);
        return outcome;
    }

    fn commit(self: *Registry, build: *ingest.Builder) !void {
        const next = try build.materialize(self.gpa);
        self.catalog.deinit(self.gpa);
        self.catalog = next;
    }

    // -- queries -----------------------------------------------------------

    /// Sorted by provider ID; each provider's models are sorted by model ID.
    pub fn providers(self: *const Registry) []const types.Provider {
        return self.catalog.providers;
    }

    pub fn find(self: *const Registry, id: []const u8) ?*const types.Provider {
        const list = self.catalog.providers;
        var low: usize = 0;
        var high: usize = list.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, list[middle].id, id)) {
                .lt => low = middle + 1,
                .gt => high = middle,
                .eq => return &list[middle],
            }
        }
        return null;
    }

    pub fn findModel(self: *const Registry, provider_id: []const u8, model_id: []const u8) ?*const types.Model {
        const entry = self.find(provider_id) orelse return null;
        return entry.find(model_id);
    }

    /// The single provider serving `base_url`, or null when none or several do.
    /// A caller that needs to disambiguate must state the provider.
    pub fn endpoint(self: *const Registry, base_url: []const u8) ?*const types.Provider {
        return self.matchEndpoint(base_url, null);
    }

    /// The single provider at `base_url` that offers `model_id`.
    pub fn matchEndpoint(self: *const Registry, base_url: []const u8, model_id: ?[]const u8) ?*const types.Provider {
        const base = std.mem.trimEnd(u8, base_url, "/");
        var found: ?*const types.Provider = null;
        for (self.catalog.providers) |*entry| {
            if (!std.mem.eql(u8, base, std.mem.trimEnd(u8, entry.base_url, "/"))) continue;
            if (model_id) |id| if (entry.find(id) == null) continue;
            if (found != null) return null;
            found = entry;
        }
        return found;
    }

    // -- serialization -----------------------------------------------------

    /// Serialize the complete effective catalog as a version 2 document. The
    /// caller owns the returned bytes.
    pub fn serialize(self: *const Registry, a: Allocator) ![]u8 {
        return self.serializeScoped(a, .model);
    }

    pub fn serializeScoped(self: *const Registry, a: Allocator, scope: types.OverrideScope) ![]u8 {
        return catalog_json.config(a, .{ .override_scope = @tagName(scope), .providers = self.catalog.providers });
    }

    pub fn serializeProvider(a: Allocator, provider: types.Provider, scope: types.OverrideScope) ![]u8 {
        return catalog_json.provider(a, provider, @tagName(scope));
    }

    pub fn providerJson(a: Allocator, provider: types.Provider) ![]u8 {
        return serializeProvider(a, provider, .provider);
    }
};

/// Decode one document only to learn its `override_scope`.
pub fn documentScope(a: Allocator, bytes: []const u8) !types.OverrideScope {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var build: ingest.Builder = .{ .arena = arena.allocator() };
    return (try build.decode(bytes)).scope;
}

/// A provider a caller supplies is untrusted input: check the same invariants a
/// document must satisfy before it can become effective state.
pub fn validateValue(a: Allocator, providers: []const types.Provider, warnings: SizeSink) !void {
    var provider_ids: std.StringHashMapUnmanaged(void) = .empty;
    defer provider_ids.deinit(a);
    for (providers) |provider| {
        if (!types.token(provider.id) or provider.name.len == 0) return error.InvalidProvider;
        warnings.report("provider ID bytes", provider.id.len, 128);
        const entry = try provider_ids.getOrPut(a, provider.id);
        if (entry.found_existing) return error.DuplicateProvider;
        for (provider.models, 0..) |model, index| {
            if (!types.token(model.id) or model.name.len == 0) return error.InvalidModel;
            warnings.report("model ID bytes", model.id.len, 512);
            inline for (.{ .{ model.transports, "transport name bytes" }, .{ model.reasoning_efforts, "reasoning effort name bytes" } }) |group| {
                const items = group[0];
                for (items, 0..) |item, position| {
                    if (!types.token(item)) return error.InvalidModelApi;
                    warnings.report(group[1], item.len, 128);
                    for (items[0..position]) |prior| if (std.mem.eql(u8, prior, item)) return error.InvalidModelApi;
                }
            }
            for (provider.models[0..index]) |prior| if (std.mem.eql(u8, prior.id, model.id)) return error.DuplicateModel;
            if (model.context_window == 0 or model.max_output_tokens == 0) return error.InvalidModelLimits;
            if (model.context_window) |limit| if (limit > 9007199254740991) return error.InvalidModelLimits;
            if (model.image_resize) |limits| {
                if (limits.max_width == 0 or limits.max_height == 0 or limits.max_bytes == 0 or limits.jpeg_quality == 0)
                    return error.InvalidModelLimits;
                if (limits.max_bytes) |bytes| if (bytes > 9007199254740991) return error.InvalidModelLimits;
                if (limits.jpeg_quality) |quality| if (quality > 100) return error.InvalidModelLimits;
            }
            inline for (@typeInfo(types.Pricing).@"struct".field_names) |name| {
                if (@field(model.pricing, name)) |price| {
                    if (!std.math.isFinite(price) or price < 0) return error.InvalidPrice;
                }
            }
        }
    }
}
