const std = @import("std");
pub const MemoryBudget = @import("agent").MemoryBudget;
pub const default_memory_bytes = @import("agent").default_memory_bytes;
const tracing = @import("kit").tracing;
const GenericRuntime = @import("runtime/Generic.zig").GenericRuntime;
const types = @import("model.zig");
const catalog_json = @import("catalog_json.zig");
const ingest = @import("ingest.zig");
const registry_mod = @import("registry.zig");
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
pub const Origin = types.Origin;
pub const OverrideScope = types.OverrideScope;
pub const Registry = registry_mod.Registry;
pub const Outcome = registry_mod.Outcome;
pub const documentScope = registry_mod.documentScope;
pub const token = types.token;
pub const writeAtomic = catalog_json.writeAtomic;
pub const cloneModel = @import("ownership.zig").model;
pub const cloneProvider = @import("ownership.zig").provider;
pub const SizeSink = @import("agent").session_protocol.Transaction.SizeSink;

pub const expected_config_bytes = ingest.expected_config_bytes;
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
