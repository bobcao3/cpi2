const std = @import("std");
const json_text = @import("json_tree").text;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const openai = @import("openai.zig");
const services = @import("services");
pub const Call = openai.Call;
pub const Response = openai.Response;
pub const Status = openai.Status;
pub const Invocation = openai.Invocation;
pub const Result = openai.Result;
pub const Preview = openai.Preview;
const field = openai.field;
const stringField = openai.stringField;
const present = openai.present;
const appendCall = openai.appendCall;
const freeCalls = openai.freeCalls;

pub const Dialect = enum { responses, codex };

pub const Config = struct {
    model: []const u8 = "deepseek-flash",
    base_url: []const u8 = "https://api.deepseek.com",
    reasoning_effort: ?[]const u8 = null,
    max_output_tokens: u32 = 4096,
    instructions: []const u8 = "",
};

pub fn url(allocator: Allocator, config: Config) ![]u8 {
    const base = std.mem.trimEnd(u8, config.base_url, "/");
    const uri = std.Uri.parse(base) catch return error.InvalidBaseUrl;
    if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or
        uri.host == null or uri.user != null or uri.password != null or
        uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    for (base) |byte| {
        if (byte <= 0x20 or byte == 0x7f or byte == '\\') return error.InvalidBaseUrl;
    }
    if (std.mem.endsWith(u8, base, "/responses")) return allocator.dupe(u8, base);
    return std.fmt.allocPrint(allocator, "{s}/responses", .{base});
}

const lua_tool = .{
    .type = "function",
    .name = "execute_lua",
    .description = "Run a safe Luau program using registered tools and persistent ctx.",
    .strict = true,
    .parameters = .{
        .type = "object",
        .properties = .{ .source = .{ .type = "string" } },
        .required = .{"source"},
        .additionalProperties = false,
    },
};
const RequestBody = struct {
    model: []const u8,
    instructions: []const u8,
    input: Value,
    reasoning: ?struct { effort: []const u8 },
    max_output_tokens: u32,
    stream: bool = false,
    store: bool = false,
    parallel_tool_calls: bool = false,
    include: struct { []const u8 } = .{"reasoning.encrypted_content"},
    tool_choice: []const u8 = "auto",
    tools: struct { @TypeOf(lua_tool) } = .{lua_tool},
};

fn makeRequest(a: Allocator, config: Config, input: Value, descriptors: Value) !RequestBody {
    if (config.model.len == 0 or (config.reasoning_effort != null and config.reasoning_effort.?.len == 0) or config.max_output_tokens == 0)
        return error.InvalidConfig;
    if (input != .array) return error.InvalidInput;
    return .{
        .model = config.model,
        .instructions = try openai.instructions(a, config.instructions, descriptors),
        .input = input,
        .reasoning = if (config.reasoning_effort) |effort| .{ .effort = effort } else null,
        .max_output_tokens = config.max_output_tokens,
    };
}

pub fn request(a: Allocator, config: Config, input: Value, descriptors: Value) ![]u8 {
    const body = try makeRequest(a, config, input, descriptors);
    defer a.free(body.instructions);
    return std.json.Stringify.valueAlloc(a, body, .{ .emit_null_optional_fields = false });
}

/// The worker journal consumes the same body as a mutable value, not as wire text.
pub fn requestValue(a: Allocator, config: Config, input: Value, descriptors: Value) !Value {
    const body = try makeRequest(a, config, input, descriptors);
    var projected = try @import("json.zig").project(a, body);
    if (body.reasoning == null) _ = projected.object.orderedRemove("reasoning");
    return projected;
}

fn checkStatus(status: []const u8) !void {
    if (std.mem.eql(u8, status, "completed")) return;
    if (std.mem.eql(u8, status, "incomplete")) return error.ResponseIncomplete;
    if (std.mem.eql(u8, status, "failed")) return error.ResponseFailed;
    if (std.mem.eql(u8, status, "cancelled")) return error.ResponseCancelled;
    if (std.mem.eql(u8, status, "queued") or std.mem.eql(u8, status, "in_progress"))
        return error.ResponseNotCompleted;
    return error.InvalidResponseStatus;
}

fn appendText(allocator: Allocator, text: *std.ArrayList(u8), item: Value) !void {
    const role = stringField(item, "role") orelse return error.InvalidMessage;
    if (!std.mem.eql(u8, role, "assistant")) return error.InvalidMessage;
    const content = field(item, "content") orelse return error.InvalidMessage;
    if (content != .array) return error.InvalidMessage;
    for (content.array.items) |part| {
        const kind = stringField(part, "type") orelse return error.InvalidMessage;
        if (std.mem.eql(u8, kind, "output_text")) {
            try text.appendSlice(allocator, stringField(part, "text") orelse return error.InvalidMessage);
        } else if (std.mem.eql(u8, kind, "refusal")) {
            return error.ResponseRefused;
        }
    }
}

fn usageCount(value: Value, key: []const u8) !?u64 {
    const count = field(value, key) orelse return null;
    if (count != .integer or count.integer < 0) return error.InvalidUsage;
    return @intCast(count.integer);
}

fn usageDetails(usage: Value, key: []const u8) !Value {
    const details = field(usage, key) orelse return .null;
    if (details != .null and details != .object) return error.InvalidUsage;
    return details;
}

fn parseUsage(raw: Value) !?openai.Usage {
    if (raw == .null) return null;
    if (raw != .object) return error.InvalidUsage;
    const input = try usageDetails(raw, "input_tokens_details");
    const output = try usageDetails(raw, "output_tokens_details");
    return .{
        .input_tokens = try usageCount(raw, "input_tokens"),
        .output_tokens = try usageCount(raw, "output_tokens"),
        .total_tokens = try usageCount(raw, "total_tokens"),
        .cache_read_tokens = try usageCount(input, "cached_tokens"),
        .cache_write_tokens = try usageCount(input, "cache_write_tokens"),
        .reasoning_tokens = try usageCount(output, "reasoning_tokens"),
    };
}

pub fn parse(allocator: Allocator, body: Value) !Response {
    if (body != .object) return error.InvalidResponse;
    if (present(body, "error")) return error.ResponseFailed;
    const status = stringField(body, "status") orelse return error.InvalidResponse;
    try checkStatus(status);
    if (present(body, "incomplete_details")) return error.ResponseIncomplete;
    const object = stringField(body, "object") orelse return error.InvalidResponse;
    if (!std.mem.eql(u8, object, "response")) return error.InvalidResponse;
    const model = stringField(body, "model") orelse return error.InvalidResponse;
    if (model.len == 0) return error.InvalidResponse;
    const output = field(body, "output") orelse return error.InvalidOutput;
    if (output != .array) return error.InvalidOutput;
    const usage = field(body, "usage") orelse Value.null;
    const counts = try parseUsage(usage);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var calls: std.ArrayList(Call) = .empty;
    defer calls.deinit(allocator);
    errdefer freeCalls(allocator, calls.items);
    var call_ids: std.StringHashMap(void) = .init(allocator);
    defer call_ids.deinit();
    for (output.array.items) |item| {
        const kind = stringField(item, "type") orelse return error.InvalidOutput;
        if (kind.len == 0) return error.InvalidOutput;
        if (field(item, "status")) |item_status| {
            if (item_status != .null) {
                if (item_status != .string) return error.InvalidResponseStatus;
                try checkStatus(item_status.string);
            }
        }
        if (std.mem.eql(u8, kind, "function_call")) {
            const call_id = stringField(item, "call_id") orelse return error.InvalidFunctionCall;
            const entry = try call_ids.getOrPut(call_id);
            if (entry.found_existing) return error.DuplicateCallId;
            try appendCall(allocator, &calls, item);
        } else if (std.mem.eql(u8, kind, "message")) {
            try appendText(allocator, &text, item);
        }
    }
    const output_json = try std.json.Stringify.valueAlloc(allocator, output, .{});
    errdefer allocator.free(output_json);
    const usage_json = try std.json.Stringify.valueAlloc(allocator, usage, .{});
    errdefer allocator.free(usage_json);
    const owned_model = try allocator.dupe(u8, model);
    errdefer allocator.free(owned_model);
    const owned_text = try text.toOwnedSlice(allocator);
    errdefer allocator.free(owned_text);
    const owned_calls = try calls.toOwnedSlice(allocator);
    return .{
        .output_json = output_json,
        .text = owned_text,
        .calls = owned_calls,
        .usage_json = usage_json,
        .usage = counts,
        .model = owned_model,
    };
}

/// The result borrows the envelope; projection allocations belong to the caller's arena.
pub fn interpret(a: Allocator, envelope: Value, transport_failed: bool) !Result {
    const j = @import("json.zig");
    var result: Result = .{ .status = .@"error", .output = j.array(a) };
    if (transport_failed) {
        const code = j.text(j.get(envelope, "code"));
        if (std.mem.eql(u8, code, "cancelled") or std.mem.eql(u8, code, "Canceled")) result.status = .cancelled;
        result.@"error" = envelope;
        return result;
    }
    const wake = j.get(envelope, "next_poll_ms");
    if (wake == .integer and wake.integer > 0) {
        result.status = .poll_pending;
        result.next_poll_ms = @intCast(wake.integer);
        return result;
    }
    const body = j.get(envelope, "body");
    result.raw = body;
    result.retryable = j.flag(j.get(envelope, "retryable"));
    result.retry_after_ms = @intCast(@min(j.number(j.get(envelope, "retry_after_ms")), 300000));
    const status = j.get(envelope, "status");
    if (body != .object or status != .integer or status.integer < 100 or status.integer > 599) {
        result.status = .invalid_response;
        result.@"error" = try diagnostic(a, "InvalidResponse", "Expected an HTTP status and a response object.");
        return result;
    }
    result.model = j.text(j.get(body, "model"));
    result.usage = parseUsage(j.get(body, "usage")) catch null;
    const provider_error = j.get(body, "error");
    if (isOverflow(body)) {
        result.status = .overflow;
        result.@"error" = provider_error;
        return result;
    }
    if (status.integer < 200 or status.integer >= 300 or provider_error != .null) {
        const terminal = j.text(j.get(body, "status"));
        result.status = if (std.mem.eql(u8, terminal, "cancelled")) .cancelled else if (std.mem.eql(u8, terminal, "failed")) .failed else .@"error";
        if (rejection(status.integer, body)) |reason| {
            result.retryable = false;
            result.@"error" = if (stringField(provider_error, "message")) |message| blk: {
                if (message.len != 0) break :blk provider_error;
                break :blk try diagnostic(a, @tagName(reason), reason.message());
            } else try diagnostic(a, @tagName(reason), reason.message());
            return result;
        }
        result.@"error" = if (provider_error != .null) provider_error else try diagnostic(a, "http_error", "The provider returned an unsuccessful HTTP status.");
        return result;
    }
    var response = parse(a, body) catch |err| {
        if (err == error.OutOfMemory) return err;
        result.status = switch (err) {
            error.ResponseIncomplete => .incomplete,
            error.ResponseCancelled => .cancelled,
            error.ResponseFailed => .failed,
            error.ResponseRefused => .refusal,
            else => .invalid_response,
        };
        result.@"error" = try diagnostic(a, @errorName(err), "The provider response could not complete this run.");
        if (j.get(body, "incomplete_details") != .null) try j.put(a, &result.@"error", "details", j.get(body, "incomplete_details"));
        if (err == error.ResponseIncomplete) try projectLength(a, body, &result);
        return result;
    };
    defer response.deinit(a);
    result.output = j.get(body, "output");
    result.text = try a.dupe(u8, response.text);
    result.usage = response.usage;
    result.thinking = try collectThinking(a, result.output);
    var calls: std.ArrayList(Invocation) = .empty;
    for (result.output.array.items) |item| {
        if (!std.mem.eql(u8, j.text(j.get(item, "type")), "function_call")) continue;
        try calls.append(a, .{
            .call_id = j.text(j.get(item, "call_id")),
            .name = j.text(j.get(item, "name")),
            .arguments = try j.parse(a, j.text(j.get(item, "arguments"))),
        });
    }
    result.calls = try calls.toOwnedSlice(a);
    result.status = .completed;
    return result;
}

fn projectLength(a: Allocator, body: Value, result: *Result) !void {
    const j = @import("json.zig");
    const details = j.get(body, "incomplete_details");
    if (!std.mem.eql(u8, j.text(j.get(body, "status")), "incomplete") or
        !std.mem.eql(u8, j.text(j.get(details, "reason")), "max_output_tokens") or
        !std.mem.eql(u8, j.text(j.get(body, "object")), "response") or result.model.len == 0) return;
    const raw_output = j.get(body, "output");
    if (raw_output != .array) return;

    var text: std.ArrayList(u8) = .empty;
    for (raw_output.array.items) |item| {
        if (item != .object) return;
        if (std.mem.eql(u8, j.text(j.get(item, "type")), "message")) {
            if (present(item, "status")) {
                const status = stringField(item, "status") orelse return;
                if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "incomplete")) return;
            }
            appendText(a, &text, item) catch |err| {
                if (err == error.OutOfMemory) return err;
                return;
            };
        }
    }
    result.retryable = false;
    result.stop_reason = .length;
    result.text = try text.toOwnedSlice(a);
    result.thinking = try collectThinking(a, raw_output);
    if (result.text.len != 0) try result.output.array.append(try j.project(a, .{
        .type = "message",
        .role = "assistant",
        .status = "completed",
        .content = .{.{ .type = "output_text", .text = result.text, .annotations = [_]Value{} }},
    }));
}

fn collectThinking(a: Allocator, output: Value) ![]const u8 {
    const j = @import("json.zig");
    var thinking: std.ArrayList(u8) = .empty;
    for (output.array.items) |item| {
        if (!std.mem.eql(u8, j.text(j.get(item, "type")), "reasoning")) continue;
        const summary = j.get(item, "summary");
        if (summary != .array) continue;
        for (summary.array.items) |part| {
            if (!std.mem.eql(u8, j.text(j.get(part, "type")), "summary_text")) continue;
            try thinking.appendSlice(a, j.text(j.get(part, "text")));
        }
    }
    return thinking.toOwnedSlice(a);
}
fn diagnostic(a: Allocator, code: []const u8, message: []const u8) !Value {
    const j = @import("json.zig");
    var value = j.object();
    try j.put(a, &value, "code", j.string(code));
    try j.put(a, &value, "message", j.string(message));
    return value;
}

pub fn isOverflow(body: Value) bool {
    const problem = field(body, "error") orelse return false;
    const code = stringField(problem, "code") orelse "";
    const message = stringField(problem, "message") orelse "";
    return std.mem.eql(u8, code, "context_length_exceeded") or std.mem.eql(u8, code, "context_window_exceeded") or
        std.mem.indexOf(u8, message, "maximum context length") != null or std.mem.indexOf(u8, message, "context window") != null;
}

pub fn retryableStatus(status: i64) bool {
    return status == 408 or status == 409 or status == 425 or status == 429 or
        (status >= 500 and status <= 599 and status != 501 and status != 505);
}

pub fn retryableFailureCode(code: []const u8) bool {
    const transient = [_][]const u8{
        "timeout",               "http_error",          "provider_error", "connection_error",        "network_error",       "rate_limit_exceeded",
        "server_error",          "overloaded",          "unavailable",    "temporarily_unavailable", "stream_disconnected", "websocket_disconnected",
        "internal_server_error", "service_unavailable",
    };
    for (transient) |candidate| if (std.mem.eql(u8, code, candidate)) return true;
    return false;
}

pub const Rejection = enum {
    authentication,
    credits,

    pub fn message(self: Rejection) []const u8 {
        return switch (self) {
            .authentication => "Provider rejected the credential. Check or renew it before retrying.",
            .credits => "Provider reports insufficient credits or a billing limit. Check the account balance before retrying.",
        };
    }
};

pub fn rejection(status: i64, body: Value) ?Rejection {
    const detail = field(body, "error") orelse Value.null;
    for ([_][]const u8{ "code", "type" }) |key| {
        const value = stringField(detail, key) orelse continue;
        for ([_][]const u8{ "insufficient_quota", "insufficient_credits", "insufficient_balance", "billing_hard_limit_reached", "credit_balance_too_low" }) |code| {
            if (std.ascii.eqlIgnoreCase(value, code)) return .credits;
        }
        for ([_][]const u8{ "invalid_api_key", "authentication_error", "invalid_token", "token_expired", "expired_token" }) |code| {
            if (std.ascii.eqlIgnoreCase(value, code)) return .authentication;
        }
    }
    return switch (status) {
        401 => .authentication,
        402 => .credits,
        else => null,
    };
}

pub fn retryableResponse(status: i64, body: Value) bool {
    return rejection(status, body) == null and (retryableStatus(status) or (status >= 200 and status < 300 and retryableBody(body)));
}

pub fn retryableBody(body: Value) bool {
    if (rejection(200, body) != null) return false;
    const status = stringField(body, "status") orelse "";
    if (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "incomplete") or std.mem.eql(u8, status, "cancelled") or isOverflow(body)) return false;
    return retryableFailureCode(stringField(field(body, "error") orelse return false, "code") orelse "");
}

pub const EventField = enum { type, delta, output_index, arguments, item, response, sequence_number, code, @"error" };
pub const EventFields = std.EnumArray(EventField, ?json_text.Cursor.Raw);

pub fn eventFields(a: Allocator, data: []const u8) !EventFields {
    return json_text.Cursor.selectFromSlice(EventField, a, data) catch |err| switch (err) {
        error.UnexpectedToken => error.InvalidStreamEvent,
        else => err,
    };
}

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    preview: ?Preview,
    request_id: []const u8,
    dialect: Dialect = .responses,
    start_on_event: bool = false,
    size_context: ?services.Context = null,
    previous_response_missing: bool = false,
    result: ?[]u8 = null,
    /// The function calls of this response, in the order the provider added
    /// them. The decoder owns the copies, because an argument delta may arrive
    /// long after the event that named the call.
    calls: std.ArrayList(Decoder.Call) = .empty,
    reasoning_slots: std.AutoHashMapUnmanaged(u32, void) = .empty,

    const expected_calls = 32;
    const Call = struct {
        /// The provider's output index, when the stream event carried one.
        output_index: ?u32 = null,
        call_id: []u8,
        name: []u8,
        ended: bool = false,
    };

    pub fn deinit(self: *Decoder) void {
        if (self.result) |result| self.allocator.free(result);
        for (self.calls.items) |call| {
            self.allocator.free(call.call_id);
            self.allocator.free(call.name);
        }
        self.calls.deinit(self.allocator);
        self.reasoning_slots.deinit(self.allocator);
    }

    pub fn finish(self: *Decoder) ![]const u8 {
        return self.result orelse error.MissingCompletedResponse;
    }

    pub fn event(self: *Decoder, data: []const u8) !void {
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (self.result == null) return error.MissingCompletedResponse;
            return;
        }
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        return self.eventSelected(a, data, try eventFields(a, data), false);
    }

    pub fn eventSelected(self: *Decoder, a: Allocator, data: []const u8, fields: EventFields, keys_checked: bool) !void {
        const Cursor = json_text.Cursor;
        const tag = (try wireText(fields.get(.type), a)) orelse return error.InvalidStreamEvent;
        if (self.result != null) return error.EventAfterCompletedResponse;
        const slot = if (fields.get(.output_index)) |raw| if (raw.integer()) |n| std.math.cast(u32, n) else null else null;
        if (self.start_on_event and !std.mem.eql(u8, tag, "error") and !std.mem.eql(u8, tag, "response.failed") and
            !(self.dialect == .codex and std.mem.eql(u8, tag, "codex.rate_limits")))
        {
            self.start_on_event = false;
            try self.notify(.started);
        }
        const Event = enum { @"response.output_text.delta", @"response.reasoning_summary_text.delta", @"response.reasoning_text.delta", @"response.reasoning_summary_part.done", @"response.output_item.added", @"response.output_item.done", @"response.function_call_arguments.delta", @"response.function_call_arguments.done", @"response.completed", @"response.incomplete", @"response.failed", @"response.cancelled", @"response.done", @"error" };
        switch (std.meta.stringToEnum(Event, tag) orelse return) {
            .@"response.output_text.delta" => try self.notify(.{ .delta = (try wireText(fields.get(.delta), a)) orelse return error.InvalidStreamEvent }),
            .@"response.reasoning_summary_text.delta", .@"response.reasoning_text.delta" => {
                if (self.reasoning_slots.contains(slot orelse return)) try self.notify(.{ .reasoning_delta = (try wireText(fields.get(.delta), a)) orelse return error.InvalidStreamEvent });
            },
            .@"response.reasoning_summary_part.done" => {
                if (self.reasoning_slots.contains(slot orelse return)) try self.notify(.{ .reasoning_delta = "\n\n" });
            },
            .@"response.output_item.added", .@"response.output_item.done" => |action| {
                const raw = fields.get(.item) orelse return error.InvalidStreamEvent;
                if (raw.kind != .object_begin) return error.InvalidStreamEvent;
                const item = try Cursor.selectFromSlice(enum { type, call_id, name, arguments }, a, raw.bytes);
                const kind = (try wireText(item.get(.type), a)) orelse return;
                const added = action == .@"response.output_item.added";
                if (std.mem.eql(u8, kind, "reasoning")) {
                    if (slot) |index| {
                        if (!added) _ = self.reasoning_slots.remove(index) else if (self.preview != null) try self.reasoning_slots.put(self.allocator, index, {});
                    }
                } else if (std.mem.eql(u8, kind, "function_call")) {
                    if (added) {
                        const id = (try wireText(item.get(.call_id), a)) orelse return error.InvalidStreamEvent;
                        const name = (try wireText(item.get(.name), a)) orelse return error.InvalidStreamEvent;
                        try self.addCall(slot, id, name, (try wireText(item.get(.arguments), a)) orelse "");
                    } else if (self.openCall(slot)) |call| {
                        try self.endCall(call, (try wireText(item.get(.arguments), a)) orelse "");
                    }
                }
            },
            .@"response.function_call_arguments.delta" => {
                const delta = (try wireText(fields.get(.delta), a)) orelse return error.InvalidStreamEvent;
                if (self.openCall(slot)) |call| try self.appendArguments(call, delta);
            },
            .@"response.function_call_arguments.done" => {
                const arguments = (try wireText(fields.get(.arguments), a)) orelse return error.InvalidStreamEvent;
                if (self.openCall(slot)) |call| try self.endCall(call, arguments);
            },
            else => |terminal| try self.terminalEvent(a, data, fields, @tagName(terminal), keys_checked),
        }
    }

    pub fn wireText(raw: ?json_text.Cursor.Raw, a: Allocator) !?[]const u8 {
        return if (raw) |value| value.string(a) else null;
    }

    fn terminalEvent(self: *Decoder, a: Allocator, data: []const u8, event_fields: EventFields, tag: []const u8, keys_checked: bool) !void {
        const is_error = std.mem.eql(u8, tag, "error");
        const done = std.mem.eql(u8, tag, "response.done");
        if (done and self.dialect != .codex) return;
        // This boundary exposes the whole response, including fields we don't
        // inspect. Check decoded-key uniqueness without building the body.
        if (!keys_checked) try json_text.validate(a, data);
        const Cursor = json_text.Cursor;
        if (is_error) {
            const detail = event_fields.get(.@"error");
            if (self.dialect == .codex) self.previous_response_missing = missingPrevious(
                (try wireText(event_fields.get(.code), a)) orelse try errorCode(a, detail),
            );
            for (self.calls.items) |*call| if (!call.ended) try self.endCall(call, "");
            self.result = try std.fmt.allocPrint(self.allocator, "{{\"status\":\"failed\",\"error\":{s}}}", .{if (detail) |raw| raw.bytes else data});
            return;
        }
        const body = event_fields.get(.response) orelse return error.InvalidStreamEvent;
        if (body.kind != .object_begin) return error.InvalidStreamEvent;
        const fields = try Cursor.selectFromSlice(enum { status, output, @"error" }, a, body.bytes);
        const status = (try wireText(fields.get(.status), a)) orelse return error.InvalidStreamEvent;
        if (done) {
            if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "incomplete") and
                !std.mem.eql(u8, status, "failed") and !std.mem.eql(u8, status, "cancelled")) return error.InvalidStreamEvent;
        } else if (!std.mem.eql(u8, status, tag["response.".len..])) return error.InvalidStreamEvent;
        if (self.dialect == .codex) self.previous_response_missing = missingPrevious(try errorCode(a, fields.get(.@"error")));
        // Some providers report the final arguments only in the response.
        if (self.calls.items.len != 0) if (fields.get(.output)) |output| {
            if (output.kind == .array_begin) {
                var window: Cursor.Window = undefined;
                var cursor = Cursor.init(output.bytes, &window, a);
                defer cursor.deinit();
                try cursor.beginArray();
                while (try cursor.nextElement()) {
                    const raw = try cursor.capture();
                    if (raw.kind != .object_begin) continue;
                    const item = try Cursor.selectFromSlice(enum { type, call_id, arguments }, a, raw.bytes);
                    if (!std.mem.eql(u8, (try wireText(item.get(.type), a)) orelse continue, "function_call")) continue;
                    const call_id = (try wireText(item.get(.call_id), a)) orelse continue;
                    for (self.calls.items) |*call| {
                        if (call.ended or !std.mem.eql(u8, call.call_id, call_id)) continue;
                        try self.endCall(call, (try wireText(item.get(.arguments), a)) orelse "");
                    }
                }
            }
        };
        for (self.calls.items) |*call| if (!call.ended) try self.endCall(call, "");
        self.result = try self.allocator.dupe(u8, body.bytes);
    }

    fn errorCode(a: Allocator, raw: ?json_text.Cursor.Raw) !?[]const u8 {
        const detail = raw orelse return null;
        if (detail.kind != .object_begin) return null;
        const fields = try json_text.Cursor.selectFromSlice(enum { code }, a, detail.bytes);
        return wireText(fields.get(.code), a);
    }

    fn missingPrevious(code: ?[]const u8) bool {
        return if (code) |value| std.mem.eql(u8, value, "previous_response_not_found") else false;
    }

    fn notify(self: *Decoder, update: Preview.Update) !void {
        const preview = self.preview orelse return;
        try preview.notify(preview.context, self.request_id, update);
    }

    fn addCall(self: *Decoder, output_index: ?u32, call_id: []const u8, name: []const u8, initial: []const u8) !void {
        if (self.calls.items.len == expected_calls) {
            if (self.size_context) |context| {
                context.warnSize("model.request", "streamed function calls", expected_calls + 1, expected_calls);
            } else {
                services.logSizeWarning(.{ .operation = "model.request", .measurement = "streamed function calls", .actual = expected_calls + 1, .threshold = expected_calls, .request_id = self.request_id, .principal = 0 });
            }
        }
        const owned_id = try self.allocator.dupe(u8, call_id);
        errdefer self.allocator.free(owned_id);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.calls.append(self.allocator, .{ .output_index = output_index, .call_id = owned_id, .name = owned_name });
        const call = &self.calls.items[self.calls.items.len - 1];
        try self.notify(.{ .tool_start = .{ .call_id = call.call_id, .name = call.name } });
        try self.appendArguments(call, initial);
    }

    fn openCall(self: *Decoder, output_index: ?u32) ?*Decoder.Call {
        if (output_index) |wanted| {
            for (self.calls.items) |*call| {
                if (call.ended) continue;
                if (call.output_index) |candidate| {
                    if (candidate == wanted) return call;
                }
            }
            return null;
        }
        var single: ?*Decoder.Call = null;
        for (self.calls.items) |*call| {
            if (call.ended) continue;
            if (single != null) return null;
            single = call;
        }
        return single;
    }

    fn appendArguments(self: *Decoder, call: *Decoder.Call, delta: []const u8) !void {
        if (delta.len == 0) return;
        try self.notify(.{ .tool_delta = .{ .call_id = call.call_id, .delta = delta } });
    }

    fn endCall(self: *Decoder, call: *Decoder.Call, arguments: []const u8) !void {
        if (call.ended) return;
        call.ended = true;
        try self.notify(.{ .tool_end = .{ .call_id = call.call_id, .arguments = arguments } });
    }
};

pub fn createEvent(a: Allocator, body: Value, dialect: Dialect) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    return std.json.Stringify.valueAlloc(a, try createEventValue(scratch.allocator(), body, dialect), .{});
}

/// Allocates the event in the caller's arena and borrows request children.
pub fn createEventValue(a: Allocator, body: Value, dialect: Dialect) !Value {
    return wireValue(a, body, dialect, true);
}

/// The SSE request shares the Codex projection and has no WebSocket event tag.
pub fn codexHttpValue(a: Allocator, body: Value) !Value {
    return wireValue(a, body, .codex, false);
}

fn wireValue(a: Allocator, body: Value, dialect: Dialect, websocket: bool) !Value {
    const codex = dialect == .codex;
    if (body != .object) return error.InvalidRequest;
    var object: std.json.ObjectMap = .empty;
    var iterator = body.object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "stream") or
            std.mem.eql(u8, key, "background")) continue;
        if (codex and std.mem.eql(u8, key, "max_output_tokens")) continue;
        if (codex and std.mem.eql(u8, key, "input")) {
            // Response items are durable history, not request DTOs. Codex
            // rejects response-only status fields when that history is replayed.
            const input = entry.value_ptr.*;
            if (input != .array) return error.InvalidRequest;
            var projected = std.array_list.Managed(Value).init(a);
            for (input.array.items) |item| {
                try projected.append(try codexInputItem(a, item));
            }
            try object.put(a, key, .{ .array = projected });
        } else try object.put(a, key, entry.value_ptr.*);
    }
    if (websocket) try object.put(a, "type", .{ .string = "response.create" });
    try object.put(a, "store", .{ .bool = false });
    if (codex) {
        try object.put(a, "stream", .{ .bool = true });
        var include = std.array_list.Managed(Value).init(a);
        if (body.object.get("include")) |value| {
            if (value != .array) return error.InvalidRequest;
            try include.appendSlice(value.array.items);
        }
        var encrypted = false;
        for (include.items) |value| {
            if (value == .string and std.mem.eql(u8, value.string, "reasoning.encrypted_content")) encrypted = true;
        }
        if (!encrypted) try include.append(.{ .string = "reasoning.encrypted_content" });
        try object.put(a, "include", .{ .array = include });
    }
    return .{ .object = object };
}

pub fn codexInputItem(a: Allocator, item: Value) !Value {
    if (item != .object) return error.InvalidRequest;
    var fields: std.json.ObjectMap = .empty;
    var entries = item.object.iterator();
    while (entries.next()) |field_entry| {
        if (std.mem.eql(u8, field_entry.key_ptr.*, "status")) continue;
        try fields.put(a, field_entry.key_ptr.*, field_entry.value_ptr.*);
    }
    return .{ .object = fields };
}

pub const Continuation = @import("provider_continuation.zig").Capsule;
pub const captureContinuation = @import("provider_continuation.zig").capture;
