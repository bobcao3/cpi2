const std = @import("std");
pub const MemoryBudget = @import("agent").MemoryBudget;
pub const default_memory_bytes = @import("agent").default_memory_bytes;
const tracing = @import("kit").tracing;
const fixed = @import("json_tree").fixed;
const GenericRuntime = @import("runtime/Generic.zig").GenericRuntime;
const types = @import("model.zig");
const catalog_json = @import("catalog_json.zig");
pub const selection = @import("selection.zig");
pub const discovery = @import("discovery.zig");
pub const Refresh = @import("Refresh.zig");
pub const providers = @import("providers.zig");
pub const CatalogRefresh = @import("CatalogRefresh.zig");

test {
    _ = @import("runtime.zig");
    _ = selection;
    _ = discovery;
}

pub const Pricing = types.Pricing;
pub const ImageResize = types.ImageResize;
pub const Model = types.Model;
pub const Provider = types.Provider;
pub const Config = types.Config;
pub const OverrideScope = types.OverrideScope;
pub const writeAtomic = catalog_json.writeAtomic;
pub const cloneModel = @import("ownership.zig").model;
pub const SizeSink = @import("agent").session_protocol.Transaction.SizeSink;

pub const expected_config_bytes = 32 * 1024 * 1024;
/// Compatibility name for the advisory threshold.
pub const max_config_bytes = expected_config_bytes;

/// The caller owns the returned document.
pub fn parseLuaValue(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return parseLuaValueObserved(a, bytes, .{});
}

pub fn parseLuaValueObserved(a: std.mem.Allocator, bytes: []const u8, size_warnings: SizeSink) !std.json.Parsed(std.json.Value) {
    size_warnings.report("Lua configuration bytes", bytes.len, expected_config_bytes);
    var runtime = GenericRuntime.init(a);
    defer runtime.deinit();
    defer size_warnings.report("Lua configuration nesting depth", runtime.depth, 16);
    _ = try runtime.evaluateGeneric(bytes);
    return runtime.takeResult();
}

pub fn loadLuaValue(a: std.mem.Allocator, io: std.Io, path: []const u8) !std.json.Parsed(std.json.Value) {
    return loadLuaValueObserved(a, io, path, .{});
}

pub fn loadLuaValueObserved(a: std.mem.Allocator, io: std.Io, path: []const u8, size_warnings: SizeSink) !std.json.Parsed(std.json.Value) {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    defer a.free(bytes);
    return parseLuaValueObserved(a, bytes, size_warnings);
}

const ProviderView = struct { items: []Provider };

/// Lookup results borrow this registry until deinit.
pub const Registry = struct {
    parsed: std.json.Parsed(Config),
    base: []Provider,
    overlays: []const Config = &.{},
    injected: []Provider = &.{},
    current: std.atomic.Value(?*const ProviderView) = .init(null),

    fn publish(self: *Registry, providers_slice: []Provider) !void {
        const view = try self.parsed.arena.allocator().create(ProviderView);
        view.* = .{ .items = providers_slice };
        self.parsed.value.providers = providers_slice;
        self.current.store(view, .release);
    }

    /// The parsed catalog owns its strings independently of the input buffer.
    pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Registry {
        return parseObserved(a, bytes, .{});
    }

    pub fn parseObserved(a: std.mem.Allocator, bytes: []const u8, size_warnings: SizeSink) !Registry {
        return fromInput(a, .{ .caller = bytes }, size_warnings);
    }

    pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) !Registry {
        return loadObserved(a, io, path, .{});
    }

    pub fn loadObserved(a: std.mem.Allocator, io: std.Io, path: []const u8, size_warnings: SizeSink) !Registry {
        return fromInput(a, .{ .file = .{ .io = io, .path = path } }, size_warnings);
    }

    pub fn bundled(a: std.mem.Allocator) !Registry {
        return fromInput(a, .embedded, .{});
    }

    /// Deserialize several catalog documents in priority order, lowest first.
    /// Each document's `override_scope` controls whether it replaces providers
    /// wholly or only matching models by ID.
    pub fn parseMany(a: std.mem.Allocator, documents: []const []const u8) !Registry {
        return parseManyObserved(a, documents, .{});
    }

    pub fn parseManyObserved(a: std.mem.Allocator, documents: []const []const u8, size_warnings: SizeSink) !Registry {
        var builder = try Builder.init(a, size_warnings);
        errdefer builder.deinit();
        for (documents) |document| try builder.addDocument(try builder.owned.dupe(u8, document));
        return try builder.finish();
    }

    /// Load JSON files in priority order, lowest first.
    pub fn loadMany(a: std.mem.Allocator, io: std.Io, paths: []const []const u8) !Registry {
        return loadManyObserved(a, io, paths, .{});
    }

    pub fn loadManyObserved(a: std.mem.Allocator, io: std.Io, paths: []const []const u8, size_warnings: SizeSink) !Registry {
        return loadLayersObserved(a, io, paths, false, size_warnings);
    }

    /// Load the embedded fallback first when requested, followed by file layers.
    pub fn loadLayersObserved(a: std.mem.Allocator, io: std.Io, paths: []const []const u8, include_embedded: bool, size_warnings: SizeSink) !Registry {
        var builder = try Builder.init(a, size_warnings);
        errdefer builder.deinit();
        if (include_embedded) try builder.addDocument(@as([]const u8, @embedFile("data/models.json")));
        for (paths) |path| {
            const bytes = read: {
                const span = tracing.beginEvent("cpi.registry.read_file");
                defer tracing.endEvent(span);
                break :read try std.Io.Dir.cwd().readFileAlloc(io, path, builder.owned, .unlimited);
            };
            try builder.addDocument(bytes);
        }
        return try builder.finish();
    }

    const Input = union(enum) {
        embedded,
        caller: []const u8,
        file: struct { io: std.Io, path: []const u8 },
    };

    fn fromInput(a: std.mem.Allocator, input: Input, size_warnings: SizeSink) !Registry {
        const arena = try a.create(std.heap.ArenaAllocator);
        errdefer a.destroy(arena);
        arena.* = .init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const config = switch (input) {
            .embedded => try decode(owned, @as([]const u8, @embedFile("data/models.json")), size_warnings),
            .caller => |source| try decode(owned, try owned.dupe(u8, source), size_warnings),
            .file => |file| blk: {
                const bytes = read: {
                    const span = tracing.beginEvent("cpi.registry.read_file");
                    defer tracing.endEvent(span);
                    break :read try std.Io.Dir.cwd().readFileAlloc(file.io, file.path, owned, .unlimited);
                };
                break :blk try decode(owned, bytes, size_warnings);
            },
        };
        {
            const span = tracing.beginEvent("cpi.registry.validate");
            defer tracing.endEvent(span);
            try validate(a, config, size_warnings);
        }
        const view = try owned.create(ProviderView);
        view.* = .{ .items = config.providers };
        const provider_override = std.mem.eql(u8, config.override_scope, "provider");
        const overlays = if (provider_override) blk: {
            const list = try owned.alloc(Config, 1);
            list[0] = config;
            break :blk list[0..1];
        } else &.{};
        return .{ .parsed = .{ .arena = arena, .value = config }, .base = if (provider_override) &.{} else config.providers, .overlays = overlays, .current = .init(view) };
    }

    const Builder = struct {
        a: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        owned: std.mem.Allocator,
        providers: std.ArrayList(Provider) = .empty,
        base: ?[]Provider = null,
        overlays: std.ArrayList(Config) = .empty,
        warnings: SizeSink,

        fn init(a: std.mem.Allocator, warnings: SizeSink) !Builder {
            const arena = try a.create(std.heap.ArenaAllocator);
            errdefer a.destroy(arena);
            arena.* = .init(a);
            return .{ .a = a, .arena = arena, .owned = arena.allocator(), .warnings = warnings };
        }
        fn addDocument(self: *Builder, bytes: anytype) !void {
            const config = try decode(self.owned, bytes, self.warnings);
            try validate(self.a, config, self.warnings);
            if (self.base == null) self.base = config.providers else try self.overlays.append(self.owned, config);
            const scope = try config.scope();
            for (config.providers) |incoming| {
                var found: ?usize = null;
                for (self.providers.items, 0..) |existing, index| {
                    if (std.mem.eql(u8, existing.id, incoming.id)) {
                        found = index;
                        break;
                    }
                }
                if (found) |index| {
                    self.providers.items[index] = switch (scope) {
                        .provider => incoming,
                        .model => try mergeProvider(self.owned, self.providers.items[index], incoming),
                    };
                } else try self.providers.append(self.owned, incoming);
            }
        }
        fn finish(self: *Builder) !Registry {
            const owned_providers = self.providers.items;
            const arena = self.arena;
            const config = Config{ .version = 2, .override_scope = "model", .providers = owned_providers };
            const view = try arena.allocator().create(ProviderView);
            view.* = .{ .items = owned_providers };
            return .{ .parsed = .{ .arena = arena, .value = config }, .base = self.base orelse &.{}, .overlays = self.overlays.items, .current = .init(view) };
        }
        fn deinit(self: *Builder) void {
            self.arena.deinit();
            self.a.destroy(self.arena);
        }
    };

    fn decode(owned: std.mem.Allocator, bytes: anytype, warnings: SizeSink) !Config {
        warnings.report("model registry bytes", bytes.len, expected_config_bytes);
        const span = tracing.beginEvent("cpi.registry.decode");
        defer tracing.endEvent(span);
        return if (@TypeOf(bytes) == []const u8) fixed.parse(Config, owned, bytes) else fixed.parseInPlace(Config, owned, bytes);
    }

    fn mergeProvider(owned: std.mem.Allocator, lower: Provider, incoming: Provider) !Provider {
        inline for (.{ "base_url", "api_key_env" }) |field| {
            const value = @field(incoming, field);
            if (value.len != 0 and !std.mem.eql(u8, value, @field(lower, field))) return error.ConflictingProviderRoute;
        }
        var models: std.ArrayList(Model) = .empty;
        for (lower.models) |model| {
            if (incoming.find(model.id)) |replacement| try models.append(owned, replacement.*) else try models.append(owned, model);
        }
        for (incoming.models) |model| {
            if (lower.find(model.id) == null) try models.append(owned, model);
        }
        var merged = lower;
        merged.models = try models.toOwnedSlice(owned);
        return merged;
    }

    pub fn deinit(self: *Registry) void {
        self.parsed.deinit();
        self.* = undefined;
    }

    /// An injection replaces the entire provider above all document layers.
    /// Publication is single-writer. Old snapshots remain valid until deinit.
    pub fn putProvider(self: *Registry, provider: Provider) !void {
        return self.putProviderObserved(provider, .{});
    }

    pub fn putProviderObserved(self: *Registry, provider: Provider, size_warnings: SizeSink) !void {
        if (lookup(self.injected, provider.id)) |prior| if (same(prior.*, provider)) return;
        const owned = try self.checkedCopy(provider, size_warnings);
        const injected = try self.replacing(self.injected, owned);
        const effective = try self.replacing(self.providers(), owned);
        const view = try self.parsed.arena.allocator().create(ProviderView);
        view.* = .{ .items = effective };
        self.injected = injected;
        self.parsed.value.providers = effective;
        self.current.store(view, .release);
    }

    pub fn findBase(self: *const Registry, id: []const u8) ?*const Provider {
        return lookup(self.base, id);
    }

    pub fn replaceBaseProvider(self: *Registry, provider: Provider) !bool {
        return self.replaceBaseProviderObserved(provider, .{});
    }

    /// Replay only layers for this ID. Return whether the effective snapshot changed.
    pub fn replaceBaseProviderObserved(self: *Registry, provider: Provider, warnings: SizeSink) !bool {
        if (self.findBase(provider.id)) |prior| if (same(prior.*, provider)) return false;
        const owned = try self.checkedCopy(provider, warnings);
        var effective = owned;
        for (self.overlays) |layer| {
            const incoming = lookup(layer.providers, provider.id) orelse continue;
            effective = switch (try layer.scope()) {
                .provider => incoming.*,
                .model => try mergeProvider(self.parsed.arena.allocator(), effective, incoming.*),
            };
        }
        if (lookup(self.injected, provider.id)) |injection| effective = injection.*;
        const base = try self.replacing(self.base, owned);
        const changed = if (self.find(provider.id)) |prior| !same(prior.*, effective) else true;
        if (changed) try self.publish(try self.replacing(self.providers(), effective));
        self.base = base;
        return changed;
    }

    fn checkedCopy(self: *Registry, provider: Provider, warnings: SizeSink) !Provider {
        var single = [_]Provider{provider};
        try validate(self.parsed.arena.child_allocator, .{ .version = 2, .providers = &single }, warnings);
        return @import("ownership.zig").provider(self.parsed.arena.allocator(), provider);
    }

    fn replacing(self: *Registry, old: []const Provider, provider: Provider) ![]Provider {
        var index = old.len;
        for (old, 0..) |item, i| if (std.mem.eql(u8, item.id, provider.id)) {
            index = i;
            break;
        };
        const next = try self.parsed.arena.allocator().alloc(Provider, @max(old.len, index + 1));
        @memcpy(next[0..old.len], old);
        next[index] = provider;
        return next;
    }

    fn lookup(items: []const Provider, id: []const u8) ?*const Provider {
        for (items) |*provider| if (std.mem.eql(u8, provider.id, id)) return provider;
        return null;
    }

    fn same(left: anytype, right: @TypeOf(left)) bool {
        if (@TypeOf(left) == []const u8) return std.mem.eql(u8, left, right);
        switch (@typeInfo(@TypeOf(left))) {
            .@"struct" => |info| inline for (info.field_names) |field| {
                if (!same(@field(left, field), @field(right, field))) return false;
            },
            .pointer => {
                if (left.len != right.len) return false;
                for (left, right) |x, y| if (!same(x, y)) return false;
            },
            .optional => return if (left) |x| same(x, right orelse return false) else right == null,
            else => return left == right,
        }
        return true;
    }

    pub fn providers(self: *const Registry) []const Provider {
        if (self.current.load(.acquire)) |view| return view.items;
        return self.parsed.value.providers;
    }

    pub fn find(self: *const Registry, id: []const u8) ?*const Provider {
        return lookup(self.providers(), id);
    }

    pub fn endpoint(self: *const Registry, base_url: []const u8) ?*const Provider {
        var found: ?*const Provider = null;
        for (self.providers()) |*provider| {
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, base_url, "/"), std.mem.trimEnd(u8, provider.base_url, "/"))) continue;
            if (found != null) return null;
            found = provider;
        }
        return found;
    }

    /// The caller must select a provider explicitly when multiple providers match.
    pub fn matchEndpoint(self: *const Registry, base_url: []const u8, model_id: []const u8) ?*const Provider {
        const base = std.mem.trimEnd(u8, base_url, "/");
        var found: ?*const Provider = null;
        for (self.providers()) |*provider| {
            if (!std.mem.eql(u8, base, std.mem.trimEnd(u8, provider.base_url, "/"))) continue;
            if (provider.find(model_id) == null) continue;
            if (found != null) return null;
            found = provider;
        }
        return found;
    }

    /// Serialize the complete in-memory catalog as version 2 JSON.
    pub fn serialize(self: *const Registry, a: std.mem.Allocator) ![]u8 {
        const source = self.providers();
        const ordered = try a.dupe(Provider, source);
        defer a.free(ordered);
        std.mem.sort(Provider, ordered, {}, struct {
            fn lessThan(_: void, left: Provider, right: Provider) bool {
                return std.mem.order(u8, left.id, right.id) == .lt;
            }
        }.lessThan);
        return catalog_json.config(a, .{
            .version = 2,
            .override_scope = self.parsed.value.override_scope,
            .providers = ordered,
        });
    }

    /// Serialize one provider as a version 2 catalog document with an explicit
    /// override scope. The caller owns the returned bytes.
    pub fn serializeProvider(a: std.mem.Allocator, provider: Provider, scope: OverrideScope) ![]u8 {
        return catalog_json.provider(a, provider, @tagName(scope));
    }

    pub fn providerJson(a: std.mem.Allocator, provider: Provider) ![]u8 {
        return serializeProvider(a, provider, .provider);
    }
};

pub fn token(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    return true;
}

fn validate(a: std.mem.Allocator, config: Config, size_warnings: SizeSink) !void {
    if (config.version != 2) return error.UnsupportedRegistryVersion;
    _ = try config.scope();
    var provider_ids: std.StringHashMapUnmanaged(void) = .empty;
    defer provider_ids.deinit(a);
    for (config.providers) |provider| {
        if (!token(provider.id) or provider.name.len == 0) return error.InvalidProvider;
        size_warnings.report("provider ID bytes", provider.id.len, 128);
        const entry = try provider_ids.getOrPut(a, provider.id);
        if (entry.found_existing) return error.DuplicateProvider;
        var model_ids: std.StringHashMapUnmanaged(void) = .empty;
        defer model_ids.deinit(a);
        for (provider.models) |model| {
            if (!token(model.id) or model.name.len == 0) return error.InvalidModel;
            size_warnings.report("model ID bytes", model.id.len, 512);
            inline for (.{ .{ model.transports, "transport name bytes" }, .{ model.reasoning_efforts, "reasoning effort name bytes" } }) |group| {
                const items = group[0];
                for (items, 0..) |item, index| {
                    if (!token(item)) return error.InvalidModelApi;
                    size_warnings.report(group[1], item.len, 128);
                    for (items[0..index]) |prior| if (std.mem.eql(u8, prior, item)) return error.InvalidModelApi;
                }
            }
            if (model.context_window == 0 or model.max_output_tokens == 0) return error.InvalidModelLimits;
            if (model.context_window) |limit| if (limit > 9007199254740991) return error.InvalidModelLimits;
            if (model.image_resize) |limits| {
                if (limits.max_width == 0 or limits.max_height == 0 or limits.max_bytes == 0 or limits.jpeg_quality == 0)
                    return error.InvalidModelLimits;
                if (limits.max_bytes) |bytes| if (bytes > 9007199254740991) return error.InvalidModelLimits;
                if (limits.jpeg_quality) |quality| if (quality > 100) return error.InvalidModelLimits;
            }
            const model_entry = try model_ids.getOrPut(a, model.id);
            if (model_entry.found_existing) return error.DuplicateModel;
            inline for (@typeInfo(Pricing).@"struct".field_names) |name| {
                if (@field(model.pricing, name)) |price| {
                    if (!std.math.isFinite(price) or price < 0) return error.InvalidPrice;
                }
            }
        }
    }
}
