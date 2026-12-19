const std = @import("std");
const agent = @import("agent");
const transport = agent.provider;
const registry = @import("model_registry");
const services = @import("services");
const Auth = @import("Auth.zig");
const Selection = @import("ModelSelection.zig");
const Routes = @This();

pub const DeferredRoute = struct {
    base_url: []const u8,
    kind: @FieldType(transport.Provider, "kind"),
    adapter: transport.DeferredAdapter,
};

pub const ModelInfo = struct {
    context_window: ?u64 = null,
    max_output_tokens: ?u32 = null,
    image_resize: ?registry.ImageResize = null,
    thinking: ?agent.thinking.Profile = null,
};

pub const ModelEntry = struct {
    id: []const u8,
    info: ModelInfo,
};

pub const RouteEntry = struct {
    id: []const u8,
    base_url: []const u8,
    api_key_env: []const u8,
    models: []const ModelEntry = &.{},

    pub fn findModel(self: RouteEntry, id: []const u8) ?ModelInfo {
        for (self.models) |entry| if (std.mem.eql(u8, entry.id, id)) return entry.info;
        return null;
    }
};

/// Owned, host-side route and model-limit snapshot shared with worker threads
/// under `table_mutex`. `api_key_env` stays strictly here, never in VM state.
pub const RouteTable = struct {
    arena: ?*std.heap.ArenaAllocator = null,
    routes: []const RouteEntry = &.{},

    pub fn deinit(self: *RouteTable, gpa: std.mem.Allocator) void {
        if (self.arena) |arena| {
            arena.deinit();
            gpa.destroy(arena);
        }
        self.* = .{};
    }

    pub fn build(
        gpa: std.mem.Allocator,
        providers: []const registry.Provider,
        auth: ?*const Auth.Store,
        active_base_url: ?[]const u8,
        extra_provider_id: ?[]const u8,
    ) !RouteTable {
        if (providers.len == 0) return .{};
        const arena_state = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena_state);
        arena_state.* = .init(gpa);
        errdefer arena_state.deinit();
        const a = arena_state.allocator();
        var list: std.ArrayListUnmanaged(RouteEntry) = .empty;
        for (providers) |p| {
            if (!shouldInclude(p, auth, active_base_url, extra_provider_id)) continue;
            const models = try a.alloc(ModelEntry, p.models.len);
            for (p.models, models) |m, *out| {
                out.* = .{
                    .id = try a.dupe(u8, m.id),
                    .info = .{
                        .context_window = m.context_window,
                        .max_output_tokens = m.max_output_tokens,
                        .image_resize = m.image_resize,
                        .thinking = m.thinkingProfile() catch null,
                    },
                };
            }
            try list.append(a, .{
                .id = try a.dupe(u8, p.id),
                .base_url = try a.dupe(u8, p.base_url),
                .api_key_env = try a.dupe(u8, p.api_key_env),
                .models = models,
            });
        }
        if (list.items.len == 0) {
            arena_state.deinit();
            gpa.destroy(arena_state);
            return .{};
        }
        return .{ .arena = arena_state, .routes = list.items };
    }
};

fn shouldInclude(
    p: registry.Provider,
    auth: ?*const Auth.Store,
    active_base_url: ?[]const u8,
    extra_provider_id: ?[]const u8,
) bool {
    const auth_store = auth orelse return true;
    if (auth_store.environment) |env| {
        if (p.api_key_env.len != 0 and env.get(p.api_key_env) != null) return true;
    }
    if (auth_store.environment_provider_id) |id| {
        if (std.mem.eql(u8, id, p.id)) return true;
    }
    for (auth_store.document.profiles) |profile| {
        if (sameUrl(profile.base_url, p.base_url)) return true;
    }
    if (active_base_url) |base| {
        if (sameUrl(base, p.base_url)) return true;
    }
    if (extra_provider_id) |id| {
        if (std.mem.eql(u8, id, p.id)) return true;
    }
    return false;
}

gpa: std.mem.Allocator,
io: std.Io,
workspace: []const u8,
retry: transport.Retry,
auth_path: ?[]const u8,
legacy_path: ?[]const u8,
environment: ?*const std.process.Environ.Map,
environment_provider_id: ?[]const u8,
base_url_override: ?[]const u8,
size_warnings: Auth.SizeSink,
auth_revision: *std.atomic.Value(u64),
deferred_routes: []const DeferredRoute = &.{},
table_mutex: std.Io.Mutex = .init,
table: RouteTable = .{},

pub fn deinit(self: *Routes) void {
    self.table.deinit(self.gpa);
}

pub fn syncFromCatalog(
    self: *Routes,
    catalog: ?*const registry.Registry,
    auth: ?*const Auth.Store,
    active_base_url: ?[]const u8,
    extra_provider_id: ?[]const u8,
) !void {
    const providers = if (catalog) |c| c.providers() else &.{};
    const next = try RouteTable.build(self.gpa, providers, auth, active_base_url, extra_provider_id);
    self.table_mutex.lockUncancelable(self.io);
    var old = self.table;
    self.table = next;
    self.table_mutex.unlock(self.io);
    old.deinit(self.gpa);
}

pub fn environmentReference(
    self: *Routes,
    a: std.mem.Allocator,
    selection: Selection,
    provider: *const transport.Provider,
    auth: *const Auth.Store,
) !?[]const u8 {
    self.table_mutex.lockUncancelable(self.io);
    defer self.table_mutex.unlock(self.io);
    const id = selection.environmentReference(provider, auth, self.table.routes) orelse return null;
    return try a.dupe(u8, id);
}

pub fn modelInfo(self: *Routes, selection: Selection) ?ModelInfo {
    self.table_mutex.lockUncancelable(self.io);
    defer self.table_mutex.unlock(self.io);
    if (selection.provider_ref) |id| {
        for (self.table.routes) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry.findModel(selection.model);
        }
        return null;
    }
    var found: ?ModelInfo = null;
    for (self.table.routes) |entry| {
        if (!sameUrl(entry.base_url, selection.base_url)) continue;
        if (entry.findModel(selection.model)) |info| {
            if (found != null) return null;
            found = info;
        }
    }
    return found;
}

pub fn deferredFor(self: *const Routes, provider: *const transport.Provider) ?transport.DeferredAdapter {
    for (self.deferred_routes) |route| {
        if (route.kind == provider.kind and sameUrl(route.base_url, provider.base_url)) return route.adapter;
    }
    return null;
}

pub fn ownDeferredRoutes(a: std.mem.Allocator, routes: []const DeferredRoute) ![]const DeferredRoute {
    const owned = try a.dupe(DeferredRoute, routes);
    for (owned, 0..) |*route, index| {
        if (route.base_url.len == 0 or !transport.validDeferredAdapterId(route.adapter.id)) return error.InvalidDeferredRoute;
        for (owned[0..index]) |previous| {
            if (previous.kind == route.kind and sameUrl(previous.base_url, route.base_url)) return error.DuplicateDeferredRoute;
        }
        route.base_url = try a.dupe(u8, route.base_url);
        route.adapter.id = try a.dupe(u8, route.adapter.id);
    }
    return owned;
}

fn sameUrl(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, left, "/"), std.mem.trimEnd(u8, right, "/"));
}

pub fn resolver(self: *Routes) transport.ResolveRoute {
    return .{ .context = self, .call = resolveCallback };
}

fn store(self: *const Routes, a: std.mem.Allocator, io: std.Io) Auth.Store {
    return .{
        .a = a,
        .io = io,
        .path = self.auth_path orelse "",
        .legacy_path = self.legacy_path,
        .environment = self.environment,
        .environment_provider_id = self.environment_provider_id,
        .base_url_override = self.base_url_override,
        .size_warnings = self.size_warnings,
    };
}

fn resolveCallback(raw: ?*anyopaque, call: services.Context, value: std.json.Value) !?transport.Route {
    const self: *Routes = @ptrCast(@alignCast(raw.?));
    const selection = try std.json.parseFromValueLeaky(Selection, call.allocator, value, .{});
    return self.resolve(call.allocator, call.io, selection);
}

pub fn resolve(self: *Routes, a: std.mem.Allocator, io: std.Io, selection: Selection) !?transport.Route {
    var credentials = self.store(a, io);
    if (selection.source == .saved) {
        if (self.auth_path == null) return null;
        try credentials.reload();
    }
    const provider = blk: {
        self.table_mutex.lockUncancelable(self.io);
        defer self.table_mutex.unlock(self.io);
        break :blk (try selection.resolveProviders(a, &credentials, self.table.routes, null)) orelse return null;
    };
    const credential = try selection.credential(a);
    var effects = transport.Effects.initLive(self.workspace, provider);
    effects.credential_override = credential;
    effects.request_reasoning_summary = true;
    effects.codex_sse_fallback = true;
    const prepare: ?transport.Prepare = if (selection.source == .saved and provider.protocol == .codex) blk: {
        const scoped = try a.create(Refresh);
        scoped.* = .{ .routes = self, .selection = selection, .provider = provider };
        break :blk .{ .context = scoped, .call = Refresh.prepare, .can_refresh = Refresh.available };
    } else null;
    return .{
        .base_url = provider.base_url,
        .credential = credential,
        .transport = effects,
        .retry = self.retry,
        .retry_mode = .resume_only,
        .prepare = prepare,
        .deferred = self.deferredFor(provider),
    };
}

const Refresh = struct {
    routes: *const Routes,
    selection: Selection,
    provider: *transport.Provider,

    fn available(_: ?*anyopaque) bool {
        return true;
    }

    fn prepare(raw: ?*anyopaque, io: std.Io, force: bool) !void {
        const self: *Refresh = @ptrCast(@alignCast(raw.?));
        const provider = self.provider;
        const a = provider.allocator;
        var credentials = self.routes.store(a, io);
        try credentials.reload();
        var saved = credentials.find(.openai) orelse return error.CredentialRefreshUnavailable;
        if (!self.selection.matchesRecord(saved)) return error.CredentialRefreshUnavailable;
        const already_rotated = !std.mem.eql(u8, saved.token, provider.api_key);
        if (force and !already_rotated) saved.expires = 0;
        const renewed = Auth.refresh(a, io, saved, self.routes.size_warnings) catch |err| switch (err) {
            error.LoginRequired => return error.CredentialRefreshUnavailable,
            else => return err,
        };
        const changed = !std.mem.eql(u8, renewed.token, saved.token) or renewed.expires != saved.expires;
        if (!changed and !already_rotated) return;
        const replacement = try a.dupe(u8, renewed.token);
        errdefer a.free(replacement);
        if (changed) try credentials.remember(renewed);
        std.crypto.secureZero(u8, provider.api_key);
        a.free(provider.api_key);
        provider.api_key = replacement;
        _ = self.routes.auth_revision.fetchAdd(1, .release);
    }
};
