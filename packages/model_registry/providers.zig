//! Built-in provider catalog acquisition.
//!
//! Provider code fetches a provider's public or account-scoped model catalog
//! into the same in-memory `Provider`/`Model` structures used by the registry,
//! and can serialize the result as a version 2 catalog JSON document. The
//! committed files under `data/providers/` are produced from this interface.
const std = @import("std");
const types = @import("model.zig");
const ownership = @import("ownership.zig");
const catalog_json = @import("catalog_json.zig");
const json_text = @import("agent").session_protocol.json.text;
const discovery_http = @import("discovery_http.zig");
const SizeSink = @import("agent").session_protocol.Transaction.SizeSink;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Definition = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    api_key_env: []const u8,
    model_env: []const u8 = "OPENAI_MODEL",
    default_model: ?[]const u8 = null,
    source_url: []const u8,
};

pub const openai: Definition = .{
    .id = "openai",
    .name = "OpenAI",
    .base_url = "https://api.openai.com/v1",
    .api_key_env = "OPENAI_API_KEY",
    .source_url = "https://api.openai.com/v1/models",
};
pub const deepseek: Definition = .{
    .id = "deepseek",
    .name = "DeepSeek",
    .base_url = "https://api.deepseek.com",
    .api_key_env = "DEEPSEEK_API_KEY",
    .model_env = "DEEPSEEK_MODEL",
    .default_model = "deepseek-flash",
    .source_url = "https://api.deepseek.com/models",
};
pub const openai_codex: Definition = .{
    .id = "openai-codex",
    .name = "OpenAI subscription",
    .base_url = "https://chatgpt.com/backend-api/codex",
    .api_key_env = "OPENAI_ACCESS_TOKEN",
    .source_url = "https://chatgpt.com/backend-api/codex/models",
};
pub const fireworks: Definition = .{
    .id = "fireworks",
    .name = "Fireworks",
    .base_url = "https://api.fireworks.ai/inference/v1",
    .api_key_env = "FIREWORKS_API_KEY",
    .model_env = "FIREWORKS_MODEL",
    .default_model = "accounts/fireworks/models/glm-5p3-flash",
    .source_url = "https://app.fireworks.ai/api/models",
};
pub const openrouter: Definition = .{
    .id = "openrouter",
    .name = "OpenRouter",
    .base_url = "https://openrouter.ai/api/v1",
    .api_key_env = "OPENROUTER_API_KEY",
    .source_url = "https://openrouter.ai/api/v1/models",
};

pub const definitions = [_]Definition{ openai, deepseek, openai_codex, fireworks, openrouter };

pub fn find(id: []const u8) ?Definition {
    for (definitions) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
    return null;
}

pub const FetchOptions = struct {
    base_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    reference: ?*const types.Provider = null,
};

pub const Source = enum { listing, public_catalog, account_catalog, models_dev };

pub fn hasPublicCatalog(id: []const u8) bool {
    return !std.mem.eql(u8, id, "openai") and !std.mem.eql(u8, id, "openai-codex") and
        !std.mem.eql(u8, id, "deepseek") and !std.mem.eql(u8, id, "fireworks-ai");
}

fn timestamp(a: Allocator, io: std.Io) ![]const u8 {
    const stamp: std.time.epoch.EpochSeconds = .{ .secs = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()) };
    const year = stamp.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const clock = stamp.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year.year, day.month.numeric(), day.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
}

/// Returned data belongs to the request arena or static storage.
pub fn fetch(a: Allocator, io: std.Io, id: []const u8, options: FetchOptions, warnings: SizeSink) !types.Provider {
    var result = try fetchSource(a, io, id, options, warnings);
    if (result.models.len == 0) return error.InvalidModelList;
    result.retrieved_at = try timestamp(a, io);
    return result;
}

fn fetchSource(a: Allocator, io: std.Io, id: []const u8, options: FetchOptions, warnings: SizeSink) !types.Provider {
    if (std.mem.eql(u8, id, "openai")) return fetchListing(a, io, openai, .standard, options, warnings);
    if (std.mem.eql(u8, id, "deepseek")) return fetchListing(a, io, deepseek, .standard, options, warnings);
    if (std.mem.eql(u8, id, "openai-codex")) return fetchListing(a, io, openai_codex, .codex, options, warnings);
    if (std.mem.eql(u8, id, "fireworks")) return fetchFireworks(a, io, options, warnings);
    if (std.mem.eql(u8, id, "openrouter")) return fetchOpenRouter(a, io, warnings);
    return fetchModelsDev(a, io, id, warnings);
}

pub fn fetchDocument(a: Allocator, io: std.Io, id: []const u8, options: FetchOptions, warnings: SizeSink) ![]u8 {
    const provider = try fetch(a, io, id, options, warnings);
    return catalog_json.provider(a, provider, "provider");
}

const ListingKind = enum { standard, codex };

fn fetchListing(a: Allocator, io: std.Io, definition: Definition, kind: ListingKind, options: FetchOptions, warnings: SizeSink) !types.Provider {
    const base = options.base_url orelse definition.base_url;
    const token = options.api_key orelse return error.MissingCredential;
    if (base.len == 0 or !validCredential(token)) return error.InvalidCredential;
    const target = if (kind == .codex)
        try std.fmt.allocPrint(a, "{s}/models?client_version={s}", .{ std.mem.trimEnd(u8, base, "/"), @import("discovery.zig").codex_client_version })
    else
        try std.fmt.allocPrint(a, "{s}/models", .{std.mem.trimEnd(u8, base, "/")});
    var headers: [2]std.http.Header = undefined;
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    headers[0] = .{ .name = "Authorization", .value = bearer };
    var count: usize = 1;
    if (kind == .codex) {
        const account = options.account_id orelse return error.MissingAccountId;
        if (!validCredential(account)) return error.InvalidAccountId;
        headers[1] = .{ .name = "ChatGPT-Account-Id", .value = account };
        count = 2;
    }
    const body = try request(a, io, target, headers[0..count], warnings);
    const models = try parseListing(a, body, kind, options.reference, target);
    return .{
        .id = try a.dupe(u8, definition.id),
        .name = try a.dupe(u8, definition.name),
        .base_url = try a.dupe(u8, std.mem.trimEnd(u8, base, "/")),
        .api_key_env = try a.dupe(u8, definition.api_key_env),
        .source_url = try a.dupe(u8, target),
        .models = models,
    };
}

fn parseListing(a: Allocator, body: []const u8, kind: ListingKind, reference: ?*const types.Provider, source_url: []const u8) ![]const types.Model {
    const value = try parseJson(a, body);
    const key = if (kind == .codex) "models" else if (field(value, "data") != .null) "data" else "models";
    const rows = field(value, key);
    if (rows != .array) return error.InvalidModelList;
    var models: std.ArrayList(types.Model) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (rows.array.items) |row| {
        if (kind == .codex and std.mem.eql(u8, stringField(row, "visibility") orelse "", "hide")) continue;
        const id = (if (kind == .codex) stringField(row, "slug") else stringField(row, "id")) orelse return error.InvalidModelList;
        if (!validModelId(id)) return error.InvalidModelList;
        if ((try seen.getOrPut(a, id)).found_existing) continue;
        const known = if (reference) |provider| provider.find(id) else null;
        var model: types.Model = if (known) |entry| try ownership.model(a, entry.*) else .{
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, if ((if (kind == .codex) stringField(row, "display_name") else stringField(row, "name"))) |name| if (name.len != 0) name else id else id),
        };
        if (integerField(row, if (kind == .codex) "context_window" else "context_window")) |limit| if (limit > 0) {
            model.context_window = @intCast(limit);
        };
        if (integerField(row, "max_output_tokens")) |limit| if (limit > 0) {
            model.max_output_tokens = @intCast(@min(limit, std.math.maxInt(u32)));
        };
        if (kind == .codex) {
            const levels = field(row, "supported_reasoning_levels");
            if (levels == .array) {
                var list: std.ArrayList([]const u8) = .empty;
                for (levels.array.items) |level| if (stringField(level, "effort")) |effort| if (validModelId(effort)) try list.append(a, try a.dupe(u8, effort));
                model.reasoning_efforts = try list.toOwnedSlice(a);
            }
            model.transports = &.{"openai-codex-responses"};
        } else {
            const transports = field(row, "transports");
            if (transports == .array) {
                var list: std.ArrayList([]const u8) = .empty;
                for (transports.array.items) |item| if (item == .string and validModelId(item.string)) try list.append(a, try a.dupe(u8, item.string));
                if (list.items.len != 0) model.transports = try list.toOwnedSlice(a);
            }
        }
        if (model.source_url == null) model.source_url = try a.dupe(u8, source_url);
        try models.append(a, model);
    }
    // A listing endpoint can be incomplete (for example OpenAI's /v1/models
    // omits documentation-only aliases and limit metadata). When a reference
    // catalog is available, retain unlisted reference offers alongside the
    // listed membership; live route discovery still uses the successful list
    // as its own membership boundary.
    if (kind == .standard) if (reference) |provider| {
        for (provider.models) |entry| {
            if (seen.contains(entry.id)) continue;
            try models.append(a, try ownership.model(a, entry));
        }
    };
    return models.toOwnedSlice(a);
}

fn fetchFireworks(a: Allocator, io: std.Io, options: FetchOptions, warnings: SizeSink) !types.Provider {
    const base = options.base_url orelse fireworks.base_url;
    if (options.account_id != null) return fetchFireworksAccount(a, io, base, options, warnings);
    // Public serverless catalog exposed by the Fireworks model library. This
    // contains metadata that the inference account listing does not expose.
    const body = try request(a, io, "https://app.fireworks.ai/api/models", &.{}, warnings);
    const value = try parseJson(a, body);
    if (value != .array) return error.InvalidModelList;
    var models: std.ArrayList(types.Model) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (value.array.items) |row| {
        const serverless = field(row, "serverless");
        if (serverless != .bool or !serverless.bool) continue;
        const kind = stringField(row, "type") orelse "";
        if (!std.mem.eql(u8, kind, "text")) continue;
        const name = stringField(row, "name") orelse continue;
        const identifier = stringField(row, "id") orelse name;
        if (!validModelId(name)) continue;
        const context = integerField(row, "contextLength");
        const price = field(row, "cost");
        var model: types.Model = .{
            .id = try a.dupe(u8, name),
            .name = try a.dupe(u8, stringField(row, "title") orelse identifier),
            .transports = &.{ "openai-responses", "openai-chat" },
            .context_window = if (context) |limit| if (limit > 0) @intCast(limit) else null else null,
            .pricing = .{
                .input = numberField(price, "inputTokenPrice"),
                .output = numberField(price, "outputTokenPrice"),
                .cache_read = numberField(price, "inputTokenCachedPrice"),
            },
            .source_url = try a.dupe(u8, "https://app.fireworks.ai/api/models"),
        };
        if (stringField(row, "link")) |link| model.source_url = try std.fmt.allocPrint(a, "https://app.fireworks.ai{s}", .{link});
        if ((try seen.getOrPut(a, model.id)).found_existing) continue;
        try models.append(a, model);
    }
    if (models.items.len == 0) return error.InvalidModelList;
    mergeFireworksModelsDev(a, io, &models, &seen, warnings) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {},
    };
    sortModels(models.items);
    return .{
        .id = try a.dupe(u8, fireworks.id),
        .name = try a.dupe(u8, fireworks.name),
        .base_url = try a.dupe(u8, std.mem.trimEnd(u8, base, "/")),
        .api_key_env = try a.dupe(u8, fireworks.api_key_env),
        .source_url = try a.dupe(u8, "https://app.fireworks.ai/api/models"),
        .models = try models.toOwnedSlice(a),
    };
}

fn mergeFireworksModelsDev(a: Allocator, io: std.Io, models: *std.ArrayList(types.Model), seen: *std.StringHashMapUnmanaged(void), warnings: SizeSink) !void {
    const dev = try fetchModelsDevValue(a, io, warnings);
    if (dev != .object) return;
    const raw = dev.object.get("fireworks-ai") orelse return;
    const provider = try parseModelsDevProvider(a, "fireworks-ai", raw, "https://models.dev/api.json");
    for (provider.models) |entry| {
        if (seen.contains(entry.id)) {
            for (models.items) |*existing| {
                if (!std.mem.eql(u8, existing.id, entry.id)) continue;
                if (existing.reasoning_efforts.len == 0 and entry.reasoning_efforts.len != 0) existing.reasoning_efforts = entry.reasoning_efforts;
                if (existing.max_output_tokens == null and entry.max_output_tokens != null) existing.max_output_tokens = entry.max_output_tokens;
                break;
            }
            continue;
        }
        if (!std.mem.startsWith(u8, entry.id, "accounts/fireworks/routers/")) continue;
        try seen.put(a, entry.id, {});
        var router = entry;
        router.transports = &.{ "openai-responses", "openai-chat" };
        try models.append(a, router);
    }
}

fn fetchFireworksAccount(a: Allocator, io: std.Io, base: []const u8, options: FetchOptions, warnings: SizeSink) !types.Provider {
    const discovery = @import("discovery.zig");
    const account = options.account_id orelse return error.MissingAccountId;
    const listing = try discovery.discover(a, io, .{
        .base_url = base,
        .kind = .fireworks,
        .token = options.api_key orelse return error.MissingCredential,
        .account_id = account,
    }, options.reference, warnings);
    if (listing.fallback_reason) |err| return err;
    return .{
        .id = fireworks.id,
        .name = fireworks.name,
        .base_url = try a.dupe(u8, std.mem.trimEnd(u8, base, "/")),
        .api_key_env = fireworks.api_key_env,
        .source_url = try discovery.fireworksModelsUrl(a, base, account),
        .models = listing.models,
    };
}

fn fetchOpenRouter(a: Allocator, io: std.Io, warnings: SizeSink) !types.Provider {
    const url = "https://openrouter.ai/api/v1/models";
    const body = try request(a, io, url, &.{}, warnings);
    const value = try parseJson(a, body);
    const rows = field(value, "data");
    if (rows != .array) return error.InvalidModelList;
    var models: std.ArrayList(types.Model) = .empty;
    for (rows.array.items) |row| {
        const id = stringField(row, "id") orelse return error.InvalidModelList;
        if (!validModelId(id)) return error.InvalidModelList;
        const pricing = field(row, "pricing");
        const top = field(row, "top_provider");
        var transports: std.ArrayList([]const u8) = .empty;
        const endpoints = field(row, "endpoints");
        if (endpoints == .array) {
            for (endpoints.array.items) |endpoint| {
                if (endpoint != .string) continue;
                const protocol: ?[]const u8 = if (std.mem.eql(u8, endpoint.string, "/api/v1/responses"))
                    "openai-responses"
                else if (std.mem.eql(u8, endpoint.string, "/api/v1/chat/completions"))
                    "openai-chat"
                else if (std.mem.eql(u8, endpoint.string, "/api/v1/messages"))
                    "anthropic-messages"
                else
                    null;
                if (protocol) |p| {
                    if (!containsString(transports.items, p)) try transports.append(a, p);
                }
            }
        }
        const context = integerField(row, "context_length");
        const output = integerField(top, "max_completion_tokens");
        try models.append(a, .{
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, stringField(row, "name") orelse id),
            .transports = try transports.toOwnedSlice(a),
            .context_window = if (context) |limit| if (limit > 0) @intCast(limit) else null else null,
            .max_output_tokens = if (output) |limit| if (limit > 0) @intCast(@min(limit, std.math.maxInt(u32))) else null else null,
            .pricing = .{
                .input = try perMillion(field(pricing, "prompt")),
                .output = try perMillion(field(pricing, "completion")),
                .cache_read = try perMillion(field(pricing, "input_cache_read")),
                .cache_write = try perMillion(field(pricing, "input_cache_write")),
            },
            .source_url = try a.dupe(u8, url),
        });
    }
    sortModels(models.items);
    return .{
        .id = try a.dupe(u8, openrouter.id),
        .name = try a.dupe(u8, openrouter.name),
        .base_url = try a.dupe(u8, openrouter.base_url),
        .api_key_env = try a.dupe(u8, openrouter.api_key_env),
        .source_url = try a.dupe(u8, url),
        .models = try models.toOwnedSlice(a),
    };
}

fn fetchModelsDev(a: Allocator, io: std.Io, id: []const u8, warnings: SizeSink) !types.Provider {
    const value = try fetchModelsDevValue(a, io, warnings);
    if (value != .object) return error.InvalidRegistryShape;
    const raw = value.object.get(id) orelse return error.UnknownProvider;
    return parseModelsDevProvider(a, id, raw, "https://models.dev/api.json");
}

fn fetchModelsDevValue(a: Allocator, io: std.Io, warnings: SizeSink) !Value {
    const body = try request(a, io, "https://models.dev/api.json", &.{}, warnings);
    return parseJson(a, body);
}

/// Fetch the models.dev catalog once and convert every provider offered there.
/// Providers without a native listing endpoint are maintained through this
/// fallback; callers decide which provider files to replace.
pub fn fetchModelsDevAll(a: Allocator, io: std.Io, warnings: SizeSink) ![]types.Provider {
    const value = try fetchModelsDevValue(a, io, warnings);
    if (value != .object) return error.InvalidRegistryShape;
    const retrieved_at = try timestamp(a, io);
    var providers: std.ArrayList(types.Provider) = .empty;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "fireworks-ai")) continue;
        var provider = parseModelsDevProvider(a, entry.key_ptr.*, entry.value_ptr.*, "https://models.dev/api.json") catch |err| switch (err) {
            error.InvalidProvider => continue,
            else => return err,
        };
        provider.retrieved_at = retrieved_at;
        try providers.append(a, provider);
    }
    sortProviders(providers.items);
    return providers.toOwnedSlice(a);
}

fn parseModelsDevReasoningEfforts(a: Allocator, row: Value) ![]const []const u8 {
    const options = field(row, "reasoning_options");
    if (options != .array) return &.{};
    var has_toggle = false;
    var has_none = false;
    var list: std.ArrayList([]const u8) = .empty;
    for (options.array.items) |opt| {
        const kind = stringField(opt, "type") orelse continue;
        if (std.mem.eql(u8, kind, "toggle")) {
            has_toggle = true;
            continue;
        }
        if (!std.mem.eql(u8, kind, "effort")) continue;
        const values = field(opt, "values");
        if (values != .array) continue;
        for (values.array.items) |item| {
            if (item != .string) continue;
            const raw_level = item.string;
            const level = @import("agent").thinking.parse(raw_level) catch continue;
            const normalized = if (level == .off) "none" else @tagName(level);
            var duplicate = false;
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, normalized)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            if (level == .off) has_none = true;
            try list.append(a, try a.dupe(u8, normalized));
        }
    }
    if (has_toggle) {
        if (list.items.len == 0) {
            try list.append(a, try a.dupe(u8, "none"));
            try list.append(a, try a.dupe(u8, "high"));
        } else if (!has_none) {
            try list.insert(a, 0, try a.dupe(u8, "none"));
        }
    }
    return list.toOwnedSlice(a);
}

fn parseModelsDevProvider(a: Allocator, id: []const u8, raw: Value, source_url: []const u8) !types.Provider {
    if (raw != .object) return error.InvalidRegistryShape;
    const provider_id = stringField(raw, "id") orelse return error.InvalidProvider;
    if (!std.mem.eql(u8, provider_id, id)) return error.InvalidProvider;
    const env = field(raw, "env");
    const api_key_env = if (env == .array and env.array.items.len > 0 and env.array.items[0] == .string)
        env.array.items[0].string
    else if (std.mem.eql(u8, id, "anthropic"))
        "ANTHROPIC_API_KEY"
    else if (std.mem.eql(u8, id, "google"))
        "GOOGLE_API_KEY"
    else
        "";
    const rows = field(raw, "models");
    if (rows != .object) return error.InvalidModelList;
    var models: std.ArrayList(types.Model) = .empty;
    var it = rows.object.iterator();
    while (it.next()) |entry| {
        const row = entry.value_ptr.*;
        if (row != .object) return error.InvalidModelList;
        const model_id = stringField(row, "id") orelse entry.key_ptr.*;
        if (!validModelId(model_id)) return error.InvalidModelList;
        const limits = field(row, "limit");
        const cost = field(row, "cost");
        const context = integerField(limits, "context");
        const output = integerField(limits, "output");
        try models.append(a, .{
            .id = try a.dupe(u8, model_id),
            .name = try a.dupe(u8, stringField(row, "name") orelse model_id),
            .reasoning_efforts = try parseModelsDevReasoningEfforts(a, row),
            .context_window = if (context) |limit| if (limit > 0) @intCast(limit) else null else null,
            .max_output_tokens = if (output) |limit| if (limit > 0) @intCast(@min(limit, std.math.maxInt(u32))) else null else null,
            .pricing = .{
                .input = numberField(cost, "input"),
                .output = numberField(cost, "output"),
                .cache_read = numberField(cost, "cache_read"),
                .cache_write = numberField(cost, "cache_write"),
            },
            .source_url = try a.dupe(u8, source_url),
        });
    }
    sortModels(models.items);
    const base_default: []const u8 = if (std.mem.eql(u8, id, "anthropic"))
        "https://api.anthropic.com/v1"
    else if (std.mem.eql(u8, id, "google"))
        "https://generativelanguage.googleapis.com/v1beta"
    else if (std.mem.eql(u8, id, "openrouter"))
        openrouter.base_url
    else
        "";
    return .{
        .id = try a.dupe(u8, id),
        .name = try a.dupe(u8, stringField(raw, "name") orelse id),
        .base_url = try a.dupe(u8, stringField(raw, "api") orelse base_default),
        .api_key_env = try a.dupe(u8, api_key_env),
        .source_url = try a.dupe(u8, source_url),
        .models = try models.toOwnedSlice(a),
    };
}

fn sortProviders(items: []types.Provider) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        var cursor = index;
        while (cursor > 0 and std.mem.order(u8, items[cursor].id, items[cursor - 1].id) == .lt) : (cursor -= 1) {
            const temporary = items[cursor];
            items[cursor] = items[cursor - 1];
            items[cursor - 1] = temporary;
        }
    }
}

fn request(a: Allocator, io: std.Io, url: []const u8, headers: []const std.http.Header, warnings: SizeSink) ![]const u8 {
    const response = try discovery_http.get(a, io, url, headers, warnings);
    if (response.status == 401 or response.status == 403) return error.LoginRequired;
    if (response.status != 200) return error.ModelDiscoveryFailed;
    return response.body;
}

fn parseJson(a: Allocator, bytes: []const u8) !Value {
    return json_text.parseFromSliceLeaky(Value, a, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    });
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn stringField(value: Value, key: []const u8) ?[]const u8 {
    const item = field(value, key);
    return if (item == .string) item.string else null;
}

fn integerField(value: Value, key: []const u8) ?u64 {
    const item = field(value, key);
    return switch (item) {
        .integer => |number| if (number > 0) @intCast(number) else null,
        else => null,
    };
}

fn numberField(value: Value, key: []const u8) ?f64 {
    return switch (field(value, key)) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn perMillion(value: Value) !?f64 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidPrice,
        .string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidPrice,
        else => return null,
    };
    if (!std.math.isFinite(number) or number == -1) return null;
    if (number < 0) return error.InvalidPrice;
    const scaled = number * 1_000_000;
    if (!std.math.isFinite(scaled)) return error.InvalidPrice;
    return scaled;
}

fn validCredential(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    return true;
}

fn validModelId(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    return true;
}

fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn sortModels(items: []types.Model) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        var cursor = index;
        while (cursor > 0 and std.mem.order(u8, items[cursor].id, items[cursor - 1].id) == .lt) : (cursor -= 1) {
            const temporary = items[cursor];
            items[cursor] = items[cursor - 1];
            items[cursor - 1] = temporary;
        }
    }
}
