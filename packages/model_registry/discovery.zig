const std = @import("std");
const json_text = @import("agent").session_protocol.json.text;
const registry = @import("root.zig");
const Value = std.json.Value;
pub const Kind = enum { standard, codex, fireworks };
// This is the upstream model-discovery compatibility version, not CPI's version.
// OpenAI filters this endpoint's results by client version, including at 0.0.0.
pub const codex_client_version = std.mem.trim(u8, @embedFile("data/codex_client_version.txt"), "\r\n");

pub fn url(a: std.mem.Allocator, base_url: []const u8, kind: Kind) ![]const u8 {
    for (base_url) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\') return error.InvalidDiscoveryUrl;
    const uri = try std.Uri.parse(base_url);
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidDiscoveryUrl;
    const base = std.mem.trimEnd(u8, base_url, "/");
    const root = if (std.mem.endsWith(u8, base, "/responses")) base[0 .. base.len - "/responses".len] else base;
    if (kind == .codex) return std.fmt.allocPrint(a, "{s}/models?client_version={s}", .{ root, codex_client_version });
    return std.fmt.allocPrint(a, "{s}/models", .{root});
}

/// On success, models use the caller allocator. A fallback borrows the reference provider.
pub const Listing = struct {
    models: []const registry.Model,
    fallback_reason: ?anyerror = null,
};
pub const Route = struct {
    base_url: []const u8,
    kind: Kind,
    token: []const u8,
    account_id: ?[]const u8 = null,
};
pub const Target = struct { route: Route, reference: ?*const registry.Provider = null };

/// The route must already be authorized for its endpoint.
pub fn discover(a: std.mem.Allocator, io: std.Io, route: Route, reference: ?*const registry.Provider, warnings: registry.SizeSink) !Listing {
    return list(a, io, route, reference, warnings, @import("discovery_http.zig").get);
}

/// A successful (even empty) list owns membership. Reference metadata only
/// fills absent fields. Failed discovery leaves the reference list available.
pub fn list(a: std.mem.Allocator, io: std.Io, route: Route, reference: ?*const registry.Provider, warnings: registry.SizeSink, comptime get: anytype) !Listing {
    const models = fetch(a, io, route.base_url, route.kind, route.token, route.account_id, reference, warnings, get) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return .{ .models = if (reference) |p| p.models else &.{}, .fallback_reason = err },
    };
    @import("ownership.zig").checkRetainedModels(models, warnings);
    return .{ .models = models };
}

fn fetch(a: std.mem.Allocator, io: std.Io, base_url: []const u8, kind: Kind, token: []const u8, account_id: ?[]const u8, reference: ?*const registry.Provider, warnings: registry.SizeSink, comptime get: anytype) ![]const registry.Model {
    if (kind == .fireworks) return fetchFireworks(a, io, base_url, token, account_id, reference, warnings, get);
    const target = try url(a, base_url, kind);
    if (!registry.token(token)) return error.InvalidCredential;
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    defer std.crypto.secureZero(u8, bearer);
    var headers: [2]std.http.Header = undefined;
    headers[0] = .{ .name = "Authorization", .value = bearer };
    var count: usize = 1;
    if (kind == .codex) {
        const account = account_id orelse return error.MissingAccountId;
        if (!registry.token(account)) return error.InvalidCredential;
        headers[1] = .{ .name = "ChatGPT-Account-Id", .value = account };
        count = 2;
    }
    const response = try get(a, io, target, headers[0..count], warnings);
    if (response.status == 401 or response.status == 403) return error.LoginRequired;
    if (response.status != 200) return error.ModelDiscoveryFailed;
    return if (@TypeOf(response.body) == Value)
        parseObserved(a, response.body, kind, reference, target, warnings)
    else
        parseBytes(a, response.body, kind, reference, target, warnings);
}

fn fireworksAccountUrl(a: std.mem.Allocator, base: []const u8, account: []const u8, resource: []const u8) ![]const u8 {
    if (account.len == 0 or account.len > 63 or !std.ascii.isLower(account[0]) or account[account.len - 1] == '-') return error.InvalidAccountId;
    for (account) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return error.InvalidAccountId;
    const uri = try std.Uri.parse(base);
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidDiscoveryUrl;
    const authority = std.mem.find(u8, base, "://") orelse return error.InvalidDiscoveryUrl;
    const end = std.mem.findScalarPos(u8, base, authority + 3, '/') orelse base.len;
    return std.fmt.allocPrint(a, "{s}/v1/accounts/{s}/{s}", .{ base[0..end], account, resource });
}

pub fn fireworksModelsUrl(a: std.mem.Allocator, base: []const u8, account: []const u8) ![]const u8 {
    return fireworksAccountUrl(a, base, account, "models");
}

pub fn fireworksRoutersUrl(a: std.mem.Allocator, base: []const u8, account: []const u8) ![]const u8 {
    return fireworksAccountUrl(a, base, account, "routers");
}

fn lookupModel(id: []const u8, fetched: []const registry.Model, reference: ?*const registry.Provider) ?*const registry.Model {
    for (fetched) |*entry| if (std.mem.eql(u8, entry.id, id)) return entry;
    if (reference) |provider| if (provider.find(id)) |entry| return entry;
    return null;
}

fn findRouterBase(a: std.mem.Allocator, item: Value, router_id: []const u8, fetched: []const registry.Model, reference: ?*const registry.Provider) ?*const registry.Model {
    const explicit = field(item, "model");
    if (explicit == .string and explicit.string.len != 0) {
        if (lookupModel(explicit.string, fetched, reference)) |entry| return entry;
    }
    if (std.mem.startsWith(u8, router_id, "accounts/")) {
        if (std.mem.find(u8, router_id, "/routers/")) |pos| {
            const prefix = router_id[0..pos];
            const slug = router_id[pos + "/routers/".len ..];
            const suffixes = [_][]const u8{ "-ultrafast", "-flex-spot", "-flex", "-fast", "-us-spot", "-spot", "-us" };
            for (suffixes) |suffix| {
                if (!std.mem.endsWith(u8, slug, suffix) or slug.len <= suffix.len) continue;
                const base_slug = slug[0 .. slug.len - suffix.len];
                const candidate = std.fmt.allocPrint(a, "{s}/models/{s}", .{ prefix, base_slug }) catch return null;
                if (lookupModel(candidate, fetched, reference)) |entry| return entry;
            }
        }
    }
    return null;
}

fn servingTextModel(item: Value) bool {
    const kind = field(item, "kind");
    if (kind != .string) return false;
    const text = for ([_][]const u8{ "HF_BASE_MODEL", "HF_PEFT_ADDON", "HF_TEFT_ADDON" }) |name| {
        if (std.mem.eql(u8, kind.string, name)) break true;
    } else false;
    if (!text) return false;
    const serverless = field(item, "supportsServerless");
    if (serverless == .bool and serverless.bool) return true;
    const refs = field(item, "deployedModelRefs");
    if (refs == .array) for (refs.array.items) |ref| {
        const state = field(ref, "state");
        const default = field(ref, "default");
        if (default == .bool and default.bool and state == .string and std.mem.eql(u8, state.string, "DEPLOYED")) return true;
    };
    return false;
}

fn encodeComponent(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~", byte) != null) {
            try out.append(a, byte);
        } else {
            try out.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
    return out.toOwnedSlice(a);
}

fn fetchFireworks(a: std.mem.Allocator, io: std.Io, base_url: []const u8, token: []const u8, account_id: ?[]const u8, reference: ?*const registry.Provider, warnings: registry.SizeSink, comptime get: anytype) ![]const registry.Model {
    if (!registry.token(token)) return error.InvalidCredential;
    const account = account_id orelse "fireworks";
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    defer std.crypto.secureZero(u8, bearer);
    const headers = [_]std.http.Header{.{ .name = "Authorization", .value = bearer }};
    var models: std.ArrayList(registry.Model) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var inference_ok = false;
    if (url(a, base_url, .standard)) |inference_endpoint| {
        const response = get(a, io, inference_endpoint, &headers, warnings) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => null,
        };
        if (response) |res| {
            if (res.status == 401 or res.status == 403) return error.LoginRequired;
            if (res.status == 200) {
                const value = switch (@TypeOf(res.body)) {
                    Value => res.body,
                    else => json_text.parseFromSliceLeaky(Value, a, res.body, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => Value.null,
                    },
                };
                const rows = field(value, "data");
                if (rows == .array) {
                    inference_ok = true;
                    for (rows.array.items) |item| {
                        const id = field(item, "id");
                        if (id != .string or !registry.token(id.string)) continue;
                        if ((try seen.getOrPut(a, id.string)).found_existing) continue;
                        const kind = field(item, "kind");
                        if (kind == .string) {
                            const skip = for ([_][]const u8{ "EMBEDDING", "FLUMINA", "RERANK", "IMAGE", "AUDIO", "SPEECH" }) |tag| {
                                if (std.mem.find(u8, kind.string, tag) != null) break true;
                            } else false;
                            if (skip) continue;
                        }
                        const known = if (reference) |provider| provider.find(id.string) else null;
                        const meta = known orelse findRouterBase(a, item, id.string, models.items, reference);
                        var model: registry.Model = if (known) |entry| entry.* else .{ .id = id.string, .name = id.string };
                        if (meta) |entry| {
                            if (model.context_window == null) model.context_window = entry.context_window;
                            if (model.max_output_tokens == null) model.max_output_tokens = entry.max_output_tokens;
                            if (model.reasoning_efforts.len == 0) model.reasoning_efforts = entry.reasoning_efforts;
                            if (model.transports.len == 0) model.transports = entry.transports;
                        }
                        const context = field(item, "context_length");
                        if (model.context_window == null and context == .integer and context.integer > 0) {
                            model.context_window = @intCast(context.integer);
                        }
                        if (model.transports.len == 0) model.transports = &.{ "openai-responses", "openai-chat" };
                        try models.append(a, try registry.cloneModel(a, model));
                    }
                }
            }
        }
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    const custom_account = !std.mem.eql(u8, account, "fireworks");
    if (inference_ok and !custom_account) return models.items;
    const endpoint = try fireworksModelsUrl(a, base_url, account);
    var page_token: ?[]const u8 = null;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        if (pages == 1024) return error.TooManyModelPages;
        const target = if (page_token) |next|
            try std.fmt.allocPrint(a, "{s}?pageSize=200&pageToken={s}", .{ endpoint, try encodeComponent(a, next) })
        else
            try std.fmt.allocPrint(a, "{s}?pageSize=200", .{endpoint});
        const response = try get(a, io, target, &headers, warnings);
        if (response.status == 401 or response.status == 403) return error.LoginRequired;
        if (response.status != 200) return error.ModelDiscoveryFailed;
        const value = switch (@TypeOf(response.body)) {
            Value => response.body,
            else => try json_text.parseFromSliceLeaky(Value, a, response.body, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }),
        };
        const rows = field(value, "models");
        if (rows != .array) return error.InvalidModelList;
        for (rows.array.items) |item| {
            const id = field(item, "name");
            if (id != .string or !registry.token(id.string)) return error.InvalidModelList;
            if ((try seen.getOrPut(a, id.string)).found_existing) continue;
            const kind = field(item, "kind");
            if (kind == .string and (std.mem.find(u8, kind.string, "EMBEDDING") != null or std.mem.find(u8, kind.string, "FLUMINA") != null)) continue;
            const known = if (reference) |provider| provider.find(id.string) else null;
            const serving = servingTextModel(item);
            if (!serving and (known == null or known.?.transports.len == 0)) continue;
            var model: registry.Model = if (known) |entry| entry.* else .{ .id = id.string, .name = id.string };
            if (model.transports.len == 0 and serving) model.transports = &.{ "openai-responses", "openai-chat" };
            const display = field(item, "displayName");
            if ((model.name.len == 0 or std.mem.eql(u8, model.name, model.id)) and display == .string and display.string.len != 0) model.name = display.string;
            const context = field(item, "contextLength");
            if (model.context_window == null and context == .integer and context.integer > 0) {
                model.context_window = @intCast(context.integer);
            }
            try models.append(a, try registry.cloneModel(a, model));
        }
        const next = field(value, "nextPageToken");
        if (next == .null) break;
        if (next != .string) return error.InvalidModelList;
        if (next.string.len == 0) break;
        if (page_token) |previous| if (std.mem.eql(u8, previous, next.string)) return error.RepeatedPageToken;
        page_token = next.string;
    }
    const routers_endpoint = try fireworksRoutersUrl(a, base_url, account);
    var router_page_token: ?[]const u8 = null;
    var router_pages: usize = 0;
    while (router_pages < 1024) : (router_pages += 1) {
        const target = if (router_page_token) |next|
            try std.fmt.allocPrint(a, "{s}?pageSize=200&pageToken={s}", .{ routers_endpoint, try encodeComponent(a, next) })
        else
            try std.fmt.allocPrint(a, "{s}?pageSize=200", .{routers_endpoint});
        const response = get(a, io, target, &headers, warnings) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return models.items,
        };
        if (response.status != 200) return models.items;
        const value = switch (@TypeOf(response.body)) {
            Value => response.body,
            else => json_text.parseFromSliceLeaky(Value, a, response.body, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return models.items,
            },
        };
        const rows = field(value, "routers");
        if (rows != .array) return models.items;
        for (rows.array.items) |item| {
            const id = field(item, "name");
            if (id != .string or !registry.token(id.string)) continue;
            if ((try seen.getOrPut(a, id.string)).found_existing) continue;
            const state = field(item, "state");
            if (state == .string and (std.mem.eql(u8, state.string, "DELETING") or std.mem.eql(u8, state.string, "FAILED"))) continue;
            const known = if (reference) |provider| provider.find(id.string) else null;
            const meta = known orelse findRouterBase(a, item, id.string, models.items, reference);
            const display = field(item, "displayName");
            const name = if (display == .string and display.string.len != 0)
                display.string
            else if (known) |entry|
                (if (entry.name.len != 0) entry.name else id.string)
            else
                id.string;
            var model: registry.Model = .{
                .id = id.string,
                .name = name,
            };
            if (meta) |entry| {
                model.context_window = entry.context_window;
                model.max_output_tokens = entry.max_output_tokens;
                model.reasoning_efforts = entry.reasoning_efforts;
                model.transports = entry.transports;
            }
            if (known) |entry| {
                model.pricing = entry.pricing;
                model.image_resize = entry.image_resize;
                model.source_url = entry.source_url;
            }
            if (model.transports.len == 0) model.transports = &.{ "openai-responses", "openai-chat" };
            try models.append(a, try registry.cloneModel(a, model));
        }
        const next = field(value, "nextPageToken");
        if (next != .string or next.string.len == 0) break;
        if (router_page_token) |previous| if (std.mem.eql(u8, previous, next.string)) break;
        router_page_token = next.string;
    }
    return models.items;
}

const Cursor = json_text.Cursor;
const WireModel = struct {
    id: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    name: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    visibility: ?[]const u8 = null,
    // Retain scalar tags for limit validation; integer coercion is not allowed.
    context_window: Value = .null,
    max_output_tokens: Value = .null,
    effort: ?struct { supported_levels: ?[]const []const u8 = null } = null,
    supported_reasoning_levels: ?[]const struct { effort: []const u8 } = null,
    transports: ?[]const []const u8 = null,
};

fn parseBytes(a: std.mem.Allocator, bytes: []const u8, kind: Kind, reference: ?*const registry.Provider, source_url: ?[]const u8, warnings: registry.SizeSink) ![]const registry.Model {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const fields = try Cursor.selectFromSlice(enum { models, data }, temp, bytes);
    const data = fields.get(if (kind == .codex) .models else .data) orelse return error.InvalidModelList;
    if (data.kind != .array_begin) return error.InvalidModelList;
    var window: Cursor.Window = undefined;
    var cursor = Cursor.init(data.bytes, &window, temp);
    defer cursor.deinit();
    try cursor.beginArray();
    var models: std.ArrayList(registry.Model) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    while (try cursor.nextElement()) {
        const row = try cursor.read(WireModel, temp, .{ .ignore_unknown_fields = true });
        if (kind == .codex and std.mem.eql(u8, row.visibility orelse "", "hide")) continue;
        const id = (if (kind == .codex) row.slug else row.id) orelse return error.InvalidModelList;
        if (!registry.token(id)) return error.InvalidModelList;
        if ((try seen.getOrPut(a, id)).found_existing) continue;
        warnings.report("model ID bytes", id.len, 512);
        const known = if (reference) |provider| provider.find(id) else null;
        var model: registry.Model = if (known) |entry| entry.* else .{ .id = id, .name = id };
        model.id = try a.dupe(u8, id);
        const name = (if (kind == .codex) row.display_name else row.name) orelse "";
        if (model.name.len == 0 or std.mem.eql(u8, model.name, model.id)) model.name = try a.dupe(u8, if (name.len != 0) name else model.name) else model.name = try a.dupe(u8, model.name);
        if (known == null) model.context_window = try limit(u64, row.context_window, model.context_window);
        if (known == null) model.max_output_tokens = try limit(u32, row.max_output_tokens, model.max_output_tokens);
        if (model.reasoning_efforts.len != 0) {
            model.reasoning_efforts = try copyStrings(a, model.reasoning_efforts);
        } else if (kind == .codex and row.supported_reasoning_levels != null) {
            const levels = row.supported_reasoning_levels.?;
            const values = try a.alloc([]const u8, levels.len);
            for (levels, values) |entry, *value| {
                warnings.report("reasoning effort name bytes", entry.effort.len, 128);
                value.* = try a.dupe(u8, entry.effort);
            }
            model.reasoning_efforts = values;
        } else if (if (row.effort) |effort| effort.supported_levels else null) |levels| {
            const values = try a.alloc([]const u8, levels.len + 1);
            values[0] = "none";
            try copyWireStrings(a, levels, values[1..], warnings, "reasoning effort name bytes");
            model.reasoning_efforts = values;
        } else model.reasoning_efforts = try copyStrings(a, model.reasoning_efforts);
        if (model.transports.len != 0) {
            model.transports = try copyStrings(a, model.transports);
        } else if (row.transports) |transports| {
            const values = try a.alloc([]const u8, transports.len);
            try copyWireStrings(a, transports, values, warnings, "transport name bytes");
            model.transports = values;
        } else model.transports = if (kind == .codex) &.{"openai-codex-responses"} else try copyStrings(a, model.transports);
        if (model.source_url) |existing| model.source_url = try a.dupe(u8, existing) else if (source_url) |source| model.source_url = try a.dupe(u8, source);
        try models.append(a, model);
    }
    try cursor.finish();
    return models.items;
}

fn copyWireStrings(a: std.mem.Allocator, items: []const []const u8, out: [][]const u8, warnings: registry.SizeSink, measurement: []const u8) !void {
    for (items, out) |item, *value| {
        if (!registry.token(item)) return error.InvalidModelList;
        warnings.report(measurement, item.len, 128);
        value.* = try a.dupe(u8, item);
    }
}

pub fn parse(a: std.mem.Allocator, body: Value, kind: Kind, reference: ?*const registry.Provider, source_url: ?[]const u8) ![]const registry.Model {
    return parseObserved(a, body, kind, reference, source_url, .{});
}

pub fn parseObserved(a: std.mem.Allocator, body: Value, kind: Kind, reference: ?*const registry.Provider, source_url: ?[]const u8, warnings: registry.SizeSink) ![]const registry.Model {
    const data = field(body, if (kind == .codex) "models" else "data");
    if (data != .array) return error.InvalidModelList;
    var models: std.ArrayList(registry.Model) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    for (data.array.items) |item| {
        const visibility = field(item, "visibility");
        if (kind == .codex and visibility == .string and std.mem.eql(u8, visibility.string, "hide")) continue;
        const identity = field(item, if (kind == .codex) "slug" else "id");
        if (identity != .string or !registry.token(identity.string)) return error.InvalidModelList;
        if ((try seen.getOrPut(a, identity.string)).found_existing) continue;
        warnings.report("model ID bytes", identity.string.len, 512);
        const known = if (reference) |provider| provider.find(identity.string) else null;
        var model: registry.Model = if (known) |entry| entry.* else .{ .id = identity.string, .name = identity.string };
        model.id = try a.dupe(u8, identity.string);
        const name = field(item, if (kind == .codex) "display_name" else "name");
        if (model.name.len == 0 or std.mem.eql(u8, model.name, model.id)) model.name = try a.dupe(u8, if (name == .string and name.string.len > 0) name.string else model.name) else model.name = try a.dupe(u8, model.name);
        if (known == null) model.context_window = try limit(u64, field(item, "context_window"), model.context_window);
        if (known == null) model.max_output_tokens = try limit(u32, field(item, "max_output_tokens"), model.max_output_tokens);
        const effort = field(field(item, "effort"), "supported_levels");
        const codex_efforts = field(item, "supported_reasoning_levels");
        if (model.reasoning_efforts.len != 0) {
            model.reasoning_efforts = try copyStrings(a, model.reasoning_efforts);
        } else if (kind == .codex and codex_efforts != .null) {
            if (codex_efforts != .array) return error.InvalidModelList;
            const values = try a.alloc([]const u8, codex_efforts.array.items.len);
            for (codex_efforts.array.items, values) |entry, *value| {
                const level = field(entry, "effort");
                if (level != .string) return error.InvalidModelList;
                warnings.report("reasoning effort name bytes", level.string.len, 128);
                value.* = try a.dupe(u8, level.string);
            }
            model.reasoning_efforts = values;
        } else if (effort != .null) {
            const values = try strings(a, effort, warnings, "reasoning effort name bytes");
            const all = try a.alloc([]const u8, values.len + 1);
            all[0] = "none";
            @memcpy(all[1..], values);
            model.reasoning_efforts = all;
        } else model.reasoning_efforts = try copyStrings(a, model.reasoning_efforts);
        const transports = field(item, "transports");
        model.transports = if (model.transports.len != 0) try copyStrings(a, model.transports) else if (transports != .null) try strings(a, transports, warnings, "transport name bytes") else if (kind == .codex) &.{"openai-codex-responses"} else try copyStrings(a, model.transports);
        if (source_url orelse model.source_url) |source| model.source_url = try a.dupe(u8, source);
        try models.append(a, model);
    }
    return models.items;
}
fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn limit(comptime T: type, value: Value, fallback: ?T) !?T {
    if (value == .null) return fallback;
    if (value != .integer or value.integer <= 0 or value.integer > @as(u64, std.math.maxInt(T)) or value.integer > 9007199254740991) return error.InvalidModelLimits;
    return @intCast(value.integer);
}
fn strings(a: std.mem.Allocator, value: Value, warnings: registry.SizeSink, measurement: []const u8) ![]const []const u8 {
    if (value != .array) return error.InvalidModelList;
    const result = try a.alloc([]const u8, value.array.items.len);
    for (value.array.items, result) |item, *out| {
        if (item != .string or !registry.token(item.string)) return error.InvalidModelList;
        warnings.report(measurement, item.string.len, 128);
        out.* = try a.dupe(u8, item.string);
    }
    return result;
}
fn copyStrings(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, items.len);
    for (items, result) |item, *out| out.* = try a.dupe(u8, item);
    return result;
}

test "Codex discovery uses a pinned non-placeholder upstream compatibility version" {
    const a = std.testing.allocator;
    const request_url = try url(a, "https://chatgpt.com/backend-api/codex", .codex);
    defer a.free(request_url);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/models?client_version=0.172.0", request_url);
}

test "first-party discovery retains limits efforts and per-model transports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try json_text.parseFromSliceLeaky(Value, a,
        \\{"data":[{"id":"novel","name":"Novel","context_window":1048576,"max_output_tokens":393216,"effort":{"supported_levels":["low","high","max"]},"transports":["openai-responses","openai-chat"]}]}
    , .{});
    const models = try parse(a, body, .standard, null, null);
    try std.testing.expectEqual(@as(?u64, 1048576), models[0].context_window);
    try std.testing.expectEqual(@as(?u32, 393216), models[0].max_output_tokens);
    try std.testing.expect(models[0].supports("openai-responses"));
    try std.testing.expect((try models[0].thinkingProfile()).?.supports(.max));
}
