const std = @import("std");
const registry = @import("root.zig");
const Allocator = std.mem.Allocator;

/// Deep copy into `a`; no references to the source survive. Used where a record
/// must outlive the generation it was read from.
pub fn provider(a: Allocator, input: registry.Provider) !registry.Provider {
    var result = input;
    inline for (.{ "id", "name", "base_url", "api_key_env" }) |field| @field(result, field) = try a.dupe(u8, @field(input, field));
    inline for (.{ "source_url", "retrieved_at" }) |field| @field(result, field) = try optional(a, @field(input, field));
    const models = try a.alloc(registry.Model, input.models.len);
    for (input.models, models) |source, *target| target.* = try model(a, source);
    result.models = models;
    return result;
}

/// Deep copy into `a`; no references to the source survive.
pub fn model(a: Allocator, source: registry.Model) !registry.Model {
    var result = source;
    result.id = try a.dupe(u8, source.id);
    result.name = try a.dupe(u8, source.name);
    result.source_url = try optional(a, source.source_url);
    result.transports = try strings(a, source.transports);
    result.reasoning_efforts = try strings(a, source.reasoning_efforts);
    return result;
}

fn optional(a: Allocator, input: ?[]const u8) !?[]const u8 {
    return if (input) |bytes| try a.dupe(u8, bytes) else null;
}

fn strings(a: Allocator, input: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, input.len);
    for (input, result) |source, *target| target.* = try a.dupe(u8, source);
    return result;
}

pub const expected_provider_overhead_bytes: usize = 4096;
pub const expected_bytes_per_model: usize = 4096;
pub const expected_arena_overhead_bytes: usize = 64 * 1024;
pub const expected_arena_bytes_per_model: usize = 8 * 1024;

pub fn modelBytes(source: registry.Model) usize {
    var total: usize = @sizeOf(registry.Model);
    total +|= source.id.len;
    total +|= source.name.len;
    if (source.source_url) |url| total +|= url.len;
    total +|= source.transports.len *| @sizeOf([]const u8);
    for (source.transports) |item| total +|= item.len;
    total +|= source.reasoning_efforts.len *| @sizeOf([]const u8);
    for (source.reasoning_efforts) |item| total +|= item.len;
    return total;
}

pub fn modelsBytes(models: []const registry.Model) usize {
    var total: usize = models.len *| @sizeOf(registry.Model);
    for (models) |source| total +|= modelBytes(source) -| @sizeOf(registry.Model);
    return total;
}

pub fn providerBytes(input: registry.Provider) usize {
    var total: usize = @sizeOf(registry.Provider);
    total +|= input.id.len;
    total +|= input.name.len;
    total +|= input.base_url.len;
    total +|= input.api_key_env.len;
    if (input.source_url) |url| total +|= url.len;
    if (input.retrieved_at) |ts| total +|= ts.len;
    total +|= modelsBytes(input.models);
    return total;
}

pub fn checkRetainedModels(models: []const registry.Model, warnings: registry.SizeSink) void {
    warnings.report("retained model discovery bytes", modelsBytes(models), expected_provider_overhead_bytes +| (models.len *| expected_bytes_per_model));
}

pub fn checkRetainedProvider(input: registry.Provider, warnings: registry.SizeSink) void {
    warnings.report("retained provider catalog bytes", providerBytes(input), expected_provider_overhead_bytes +| (input.models.len *| expected_bytes_per_model));
}

pub fn checkRetainedArena(measurement: []const u8, capacity: usize, model_count: usize, warnings: registry.SizeSink) void {
    warnings.report(measurement, capacity, expected_arena_overhead_bytes +| (model_count *| expected_arena_bytes_per_model));
}
