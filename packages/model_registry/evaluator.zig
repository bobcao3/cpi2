const std = @import("std");
const registry = @import("model_registry");

pub fn main(init: std.process.Init) void {
    evaluate(init) catch |err| {
        std.debug.print("cpi-model-registry: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn evaluate(init: std.process.Init) !void {
    const budget = try registry.MemoryBudget.create(init.gpa, registry.default_memory_bytes);
    defer budget.release();
    const a = budget.allocator();
    const args = try init.minimal.args.toSlice(a);
    defer a.free(args);
    if (args.len < 2) return error.ExpectedRegistryPath;
    if (std.mem.eql(u8, args[1], "--refresh")) return refresh(init, a, args);
    if (std.mem.eql(u8, args[1], "--fetch")) return fetch(init, a, args);
    if (std.mem.eql(u8, args[1], "--combine")) return combine(init, a, args);
    if (args.len != 2) return error.ExpectedRegistryPath;
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .unlimited);
    defer a.free(source);
    const scope = try registry.documentScope(a, source);
    var loaded = registry.Registry.init(a, init.io);
    defer loaded.deinit();
    try loaded.parse(source);
    const bytes = try loaded.serializeScoped(a, scope);
    defer a.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
}

fn env(init: std.process.Init, a: std.mem.Allocator, key: []const u8) ?[]const u8 {
    _ = a;
    return init.environ_map.get(key);
}

fn fetchOptions(init: std.process.Init, a: std.mem.Allocator, id: []const u8) registry.providers.FetchOptions {
    const definition = registry.providers.find(id);
    const key = if (definition) |entry| env(init, a, entry.api_key_env) else null;
    const account = if (std.mem.eql(u8, id, "openai-codex"))
        env(init, a, "CHATGPT_ACCOUNT_ID")
    else if (std.mem.eql(u8, id, "fireworks"))
        env(init, a, "FIREWORKS_ACCOUNT_ID")
    else
        null;
    return .{ .api_key = key, .account_id = account };
}

fn checkId(id: []const u8) !void {
    if (id.len == 0 or !std.ascii.isAlphanumeric(id[0]) or id[id.len - 1] == '.') return error.InvalidProviderId;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidProviderId;
}

fn writeProvider(a: std.mem.Allocator, io: std.Io, directory: []const u8, provider: registry.Provider) !void {
    try checkId(provider.id);
    if (provider.models.len == 0) return error.InvalidModelList;
    if (std.mem.eql(u8, provider.id, "fireworks")) {
        if (provider.source_url) |source| if (std.mem.find(u8, source, "/v1/accounts/") != null) return error.CredentialScopedCatalog;
    }
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ directory, provider.id });
    defer a.free(path);
    const bytes = try registry.Registry.serializeProvider(a, provider, .provider);
    defer a.free(bytes);
    var checked = registry.Registry.init(a, io);
    defer checked.deinit();
    try checked.parse(bytes);
    try registry.writeAtomic(a, io, path, bytes);
}

fn refresh(init: std.process.Init, a: std.mem.Allocator, args: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var directory: ?[]const u8 = null;
    var requested: std.StringHashMapUnmanaged(void) = .empty;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--output")) {
            if (index + 1 >= args.len) return error.MissingArgument;
            index += 1;
            directory = args[index];
        } else if (std.mem.eql(u8, args[index], "--provider")) {
            if (index + 1 >= args.len) return error.MissingArgument;
            index += 1;
            try checkId(args[index]);
            if (!registry.providers.hasPublicCatalog(args[index])) return error.NoPublicCatalog;
            try requested.put(temp, args[index], {});
        } else return error.UnknownArgument;
    }
    const dir = directory orelse return error.MissingOutput;
    if (dir.len == 0) return error.MissingOutput;
    const explicit = requested.count() != 0;
    var written: usize = 0;
    for (registry.providers.definitions) |definition| {
        if (explicit and !requested.remove(definition.id)) continue;
        if (!registry.providers.hasPublicCatalog(definition.id)) {
            std.debug.print("cpi-model-registry: skipping {s} (requires credentials)\n", .{definition.id});
            continue;
        }
        var scratch: std.heap.ArenaAllocator = .init(a);
        defer scratch.deinit();
        const provider = try registry.providers.fetch(scratch.allocator(), init.io, definition.id, .{}, .{});
        try writeProvider(a, init.io, dir, provider);
        written += 1;
    }
    if (!explicit or requested.count() != 0) {
        const all = try registry.providers.fetchModelsDevAll(temp, init.io, .{});
        if (all.len == 0) return error.InvalidRegistryShape;
        for (all) |provider| {
            if (registry.providers.find(provider.id) != null) continue;
            if (explicit and !requested.remove(provider.id)) continue;
            try writeProvider(a, init.io, dir, provider);
            written += 1;
        }
    }
    if (requested.count() != 0) return error.UnknownProvider;
    var buffer: [256]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try output.interface.print("{{\"providers\":{d}}}\n", .{written});
    try output.interface.flush();
}

fn validateProviderFile(a: std.mem.Allocator, io: std.Io, path: []const u8, id: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    defer a.free(bytes);
    if (try registry.documentScope(a, bytes) != .provider) return error.InvalidOverrideScope;
    var parsed = registry.Registry.init(a, io);
    defer parsed.deinit();
    try parsed.parse(bytes);
    if (parsed.providers().len != 1) return error.InvalidProviderDocument;
    const provider = parsed.providers()[0];
    if (!std.mem.eql(u8, provider.id, id)) return error.ProviderIdMismatch;
    if (provider.retrieved_at == null) return error.MissingRetrievedAt;
    if (provider.models.len == 0) return error.InvalidModelList;
    if (std.mem.eql(u8, provider.id, "fireworks")) {
        if (provider.source_url) |source| if (std.mem.find(u8, source, "/v1/accounts/") != null) return error.CredentialScopedCatalog;
    }
}

fn combine(init: std.process.Init, a: std.mem.Allocator, args: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var directory: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--input")) {
            if (index + 1 >= args.len) return error.MissingArgument;
            index += 1;
            directory = args[index];
        } else if (std.mem.eql(u8, args[index], "--output")) {
            if (index + 1 >= args.len) return error.MissingArgument;
            index += 1;
            output_path = args[index];
        } else return error.UnknownArgument;
    }
    if (directory == null or output_path == null) return error.MissingOutput;
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(init.io, directory.?, .{ .iterate = true });
    defer dir.close(init.io);
    var iterator = dir.iterate();
    while (try iterator.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (std.mem.eql(u8, entry.name, "fireworks-ai.json")) continue;
        try checkId(entry.name[0 .. entry.name.len - ".json".len]);
        try names.append(temp, try temp.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    if (names.items.len == 0) return error.EmptyRegistry;
    const paths = try temp.alloc([]const u8, names.items.len);
    for (names.items, paths) |name, *path| {
        path.* = try std.fmt.allocPrint(temp, "{s}/{s}", .{ directory.?, name });
        try validateProviderFile(temp, init.io, path.*, name[0 .. name.len - ".json".len]);
    }
    var combined = registry.Registry.init(temp, init.io);
    defer combined.deinit();
    try combined.loadLayersObserved(paths, false, .{});
    const bytes = try combined.serialize(temp);
    try registry.writeAtomic(a, init.io, output_path.?, bytes);
}

fn fetch(init: std.process.Init, a: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 3) return error.ExpectedProviderId;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const id = args[2];
    try checkId(id);
    var output_path: ?[]const u8 = null;
    var index: usize = 3;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--output")) {
            if (index + 1 >= args.len) return error.MissingArgument;
            index += 1;
            output_path = args[index];
        } else return error.UnknownArgument;
    }
    const options = fetchOptions(init, temp, id);
    const bytes = try registry.providers.fetchDocument(temp, init.io, id, options, .{});
    var checked = registry.Registry.init(a, init.io);
    defer checked.deinit();
    try checked.parse(bytes);
    if (output_path) |path| {
        try registry.writeAtomic(a, init.io, path, bytes);
    } else {
        try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
    }
}
