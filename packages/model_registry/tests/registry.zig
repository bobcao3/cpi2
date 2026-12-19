const std = @import("std");
const registry = @import("model_registry");

const sample =
    \\{"version":2,"providers":[{"id":"p","name":"P","base_url":"https://example.test","api_key_env":"","models":[{"id":"m","name":"Café","pricing":{"input":2.5}}]}]}
;

fn open(a: std.mem.Allocator) registry.Registry {
    return registry.Registry.init(a, std.testing.io);
}

test "JSON registry owns source strings and supplies model defaults" {
    const a = std.testing.allocator;
    var loaded = open(a);
    defer loaded.deinit();
    const source = try a.dupe(u8, sample);
    defer a.free(source);
    try loaded.parse(source);
    @memset(source, 'x');
    const model = loaded.matchEndpoint("https://example.test/", "m").?.find("m").?;
    try std.testing.expectEqualStrings("Café", model.name);
    try std.testing.expectEqual(@as(?f64, 2.5), model.pricing.input);
    try std.testing.expectEqual(@as(?u64, null), model.context_window);
}

test "scanner reads escaped keys and strings independent of field order" {
    const a = std.testing.allocator;
    var loaded = open(a);
    defer loaded.deinit();
    try loaded.parse(
        \\{"providers":[{"models":[],"id":"p","name":"caf\u00e9","api_key_env":"","base_url":""}],"vers\u0069on":2}
    );
    try std.testing.expectEqualStrings("café", loaded.find("p").?.name);
}

fn parse(source: []const u8) !std.json.Parsed(std.json.Value) {
    return registry.parseLuaValue(std.testing.allocator, source);
}

test "sandbox excludes effect capabilities and stops an infinite loop even inside pcall" {
    var loaded = try parse(
        \\for _,name in ipairs({'io','os','debug','require','loadstring','load','dofile','loadfile','getfenv','setfenv','print','collectgarbage','newproxy','coroutine'}) do
        \\ assert(_G[name]==nil,name)
        \\end
        \\assert(math.floor(3.5)==3 and string.upper('abc')=='ABC')
        \\return {version=1,providers={}}
    );
    defer loaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(workspace);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "denied", .data = "observer-control" });
    const observed = try tmp.dir.readFileAlloc(std.testing.io, "denied", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(observed);
    try std.testing.expectEqualStrings("observer-control", observed);
    try tmp.dir.deleteFile(std.testing.io, "denied");
    const attempts = .{
        "return io.open([=[{s}/denied]=],'w')",
        "return os.execute([=[touch '{s}/denied']=])",
    };
    inline for (attempts) |attempt| {
        const source = try std.fmt.allocPrint(std.testing.allocator, attempt, .{workspace});
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.RegistryRuntime, parse(source));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "denied", .{}));
    }
    try std.testing.expectError(error.RegistryExecutionLimit, parse("while true do pcall(function() while true do end end) end"));
}

fn allocationCase(a: std.mem.Allocator) !void {
    var loaded = open(a);
    defer loaded.deinit();
    try loaded.parse(sample);
    try std.testing.expectEqual(@as(?f64, 2.5), loaded.find("p").?.find("m").?.pricing.input);
}

test "parse releases typed arena on allocation failure" {
    // Force reallocations through alloc/free so arena growth cannot change the
    // number of injectable allocations according to backing page placement.
    const NoResize = struct {
        fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
    };
    const deterministic: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = NoResize.alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = NoResize.free } };
    try std.testing.checkAllAllocationFailures(deterministic, allocationCase, .{});
}

test "future source effort levels remain data without blocking known picker choices" {
    const model: registry.Model = .{ .id = "future", .name = "Future", .reasoning_efforts = &.{ "low", "future-native-effort" } };
    try std.testing.expect((try model.thinkingProfile()).?.supports(.low));
    const unknown: registry.Model = .{ .id = "future-only", .name = "Future", .reasoning_efforts = &.{"future-native-effort"} };
    try std.testing.expect((try unknown.thinkingProfile()) == null);
}

test "runtime providers cannot carry transport defaults" {
    const a = std.testing.allocator;
    try std.testing.expect(!@hasField(registry.Provider, "api"));
    var loaded = open(a);
    defer loaded.deinit();
    try std.testing.expectError(error.UnknownField, loaded.parse(
        \\{"version":2,"providers":[{"id":"p","name":"P","base_url":"","api_key_env":"","api":"openai-responses","models":[]}]}
    ));
}

test "harness injection survives caller teardown and registry growth" {
    const a = std.testing.allocator;
    var catalog = open(a);
    defer catalog.deinit();
    {
        var job: std.heap.ArenaAllocator = .init(a);
        defer job.deinit();
        const j = job.allocator();
        const provider: registry.Provider = .{ .id = try j.dupe(u8, "fixture"), .name = "Fixture", .base_url = "https://fixture.test", .api_key_env = "FIXTURE_KEY", .models = &.{.{ .id = "model", .name = "Model", .transports = &.{"openai-responses"}, .context_window = 4000 }} };
        _ = try catalog.putProvider(provider);
    }
    for (0..40) |i| {
        const id = try std.fmt.allocPrint(a, "injected-{d}", .{i});
        defer a.free(id);
        _ = try catalog.putProvider(.{ .id = id, .name = id, .base_url = "", .api_key_env = "", .models = &.{} });
    }
    try std.testing.expectError(error.InvalidModelLimits, catalog.putProvider(.{
        .id = "fixture",
        .name = "Invalid replacement",
        .base_url = "",
        .api_key_env = "",
        .models = &.{.{ .id = "model", .name = "Model", .context_window = 9007199254740992 }},
    }));
    const model = catalog.find("fixture").?.find("model").?;
    try std.testing.expectEqual(@as(?u64, 4000), model.context_window);
    try std.testing.expect(model.supports("openai-responses"));
}

test "direct DeepSeek environment selection uses framework service and model settings" {
    const a = std.testing.allocator;
    var catalog = open(a);
    defer catalog.deinit();
    try catalog.bundled();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("DEEPSEEK_API_KEY", "synthetic-only");
    const provider = (try registry.selection.environmentProvider(&catalog, &env, null)).?;
    try std.testing.expectEqualStrings("deepseek", provider.id);
    const selected_model = registry.selection.providerModel(provider, &env, null, null).?;
    try std.testing.expectEqualStrings("deepseek-flash", selected_model);
    try std.testing.expect(env.get("OPENAI_MODEL") == null);
    try std.testing.expect(env.get("DEEPSEEK_MODEL") == null);
    const model = provider.find(selected_model).?;
    try std.testing.expect(model.supports("openai-responses"));
    try std.testing.expectEqual(@as(u64, 1048576), registry.selection.limits(model, .{}, .{}).context_window);
    try env.put("OPENAI_MODEL", "unrelated-openai-model");
    try std.testing.expectEqualStrings("deepseek-flash", registry.selection.providerModel(provider, &env, null, null).?);
    try std.testing.expectEqualStrings("remembered-model", registry.selection.providerModel(provider, &env, null, "remembered-model").?);
    try env.put("DEEPSEEK_MODEL", "deepseek-v4-pro");
    try std.testing.expectEqualStrings("deepseek-v4-pro", registry.selection.providerModel(provider, &env, null, null).?);
    try std.testing.expectEqualStrings("explicit-model", registry.selection.providerModel(provider, &env, "explicit-model", null).?);
    try env.put("OPENAI_API_KEY", "another-synthetic-key");
    try std.testing.expect((try registry.selection.environmentProvider(&catalog, &env, null)) == null);
}

test "bundled JSON catalog loads through public API" {
    const a = std.testing.allocator;
    var loaded = open(a);
    defer loaded.deinit();
    try loaded.bundled();
    try std.testing.expect(loaded.providers().len > 1);
}
