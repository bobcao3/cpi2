//! Journal representation of a Luau model effect's arguments. The live packet
//! still carries the full body; only the durable effect uses this reference.
const std = @import("std");
const j = @import("json.zig");
const Journal = @import("SessionJournal.zig");
const p = @import("session_protocol");
const F = p.frames;
const Allocator = std.mem.Allocator;
const Value = j.Value;

const format = "agent.luau.model_arguments.v1";
const endpoint = "model.request";
pub const BodySource = enum { projection, initial_effect };

pub fn record(a: Allocator, arguments: Value, request_id: []const u8, source: BodySource) !Value {
    const body = j.get(arguments, "body");
    if (body != .object) return error.InvalidModelRequest;
    var extra = j.object();
    for (arguments.object.keys(), arguments.object.values()) |key, value| {
        if (!eql(key, "body")) try j.put(a, &extra, key, value);
    }
    var reference = try j.project(a, .{ .format = format, .request_id = request_id });
    try j.put(a, &reference, "extra", extra);
    if (source == .projection) {
        // Store the original field membership (including absent fields) and
        // only values that prepareModel normalizes in the pinned selection.
        var fields = j.array(a);
        var overrides = j.object();
        for (body.object.keys(), body.object.values()) |key, value| {
            try fields.array.append(j.string(key));
            if (eql(key, "journal_tool_order") or
                (eql(key, "instructions") and value == .null) or
                (eql(key, "model") and value != .string) or
                (eql(key, "tools") and value != .array))
                try j.put(a, &overrides, key, value);
        }
        try j.put(a, &reference, "fields", fields);
        if (overrides.object.count() != 0) try j.put(a, &reference, "overrides", overrides);
    }
    return reference;
}

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn projectedBody(journal: *const Journal, a: Allocator, issued: @FieldType(F.Action, "control.model.request"), reference: Value) !Value {
    const fields = j.get(reference, "fields");
    const overrides = j.get(reference, "overrides");
    if (fields != .array or (overrides != .null and overrides != .object)) return error.InvalidModelEffect;
    const model_frame = try journal.frame(a, issued.model_frame);
    if (model_frame.action != .@"control.set_model") return error.InvalidModelEffect;
    const model = model_frame.action.@"control.set_model";
    // SessionState validates the recorded projection hashes on commit and on
    // replay. Rebuild from that same cut, not from today's context or tools.
    const projection = try journal.state.project(a, journal.source(), issued.input_at, issued.context, issued.renderer, issued.kwargs, journal.options.contracts, journal.options.renderers);
    var body = j.object();
    for (fields.array.items) |field| {
        if (field != .string or body.object.contains(field.string)) return error.InvalidModelEffect;
        const key = field.string;
        const value = if (eql(key, "input"))
            projection.messages
        else if (overrides == .object and overrides.object.contains(key))
            overrides.object.get(key).?
        else if (eql(key, "model"))
            j.string(model.model)
        else if (eql(key, "tools"))
            projection.tools
        else if (eql(key, "journal_tool_order"))
            return error.InvalidModelEffect
        else
            model.kwargs.object.get(key) orelse return error.InvalidModelEffect;
        try j.put(a, &body, key, value);
    }
    if (!body.object.contains("input")) return error.InvalidModelEffect;
    return body;
}

pub fn initialBody(journal: *const Journal, a: Allocator, request: *const F.Frame) !Value {
    if (request.action != .@"control.model.request" or request.tx.index + 1 >= request.tx.count)
        return error.MissingModelEffect;
    const next = try journal.frame(a, request.seq + 1);
    if (next.action != .@"control.effect.intent") return error.MissingModelEffect;
    const intent = next.action.@"control.effect.intent";
    if (!eql(intent.endpoint.name, endpoint)) return error.MissingModelEffect;
    const args = intent.arguments;
    const issued = request.action.@"control.model.request";
    if (eql(j.text(j.get(args, "format")), format)) {
        if (!eql(j.text(j.get(args, "request_id")), issued.request_id)) return error.InvalidModelEffect;
        return projectedBody(journal, a, issued, args);
    }
    // Journals written before the reference format contain the original body.
    const original = try j.parse(a, j.text(j.get(args, "json")));
    return j.get(original, "body");
}

pub fn readArguments(journal: *const Journal, a: Allocator, frame: *const F.Frame) !Value {
    const intent = frame.action.@"control.effect.intent";
    const args = intent.arguments;
    if (!eql(intent.endpoint.name, endpoint) or !eql(j.text(j.get(args, "format")), format))
        return j.parse(a, j.text(j.get(args, "json")));

    const id = j.text(j.get(args, "request_id"));
    const saved = journal.state.requests.get(id) orelse return error.UnknownRequest;
    if (saved.intent >= frame.seq) return error.InvalidModelEffect;
    const request = try journal.frame(a, saved.intent);
    if (request.action != .@"control.model.request") return error.InvalidModelEffect;
    if (j.get(args, "fields") != .null and request.seq + 1 != frame.seq) return error.InvalidModelEffect;
    if (j.get(args, "fields") == .null and request.seq + 1 >= frame.seq) return error.InvalidModelEffect;
    const extra = j.get(args, "extra");
    if (extra != .object or extra.object.contains("body")) return error.InvalidModelEffect;
    const body = if (j.get(args, "fields") != .null)
        try projectedBody(journal, a, request.action.@"control.model.request", args)
    else
        try initialBody(journal, a, request);
    var result = j.object();
    for (extra.object.keys(), extra.object.values()) |key, value| try j.put(a, &result, key, value);
    try j.put(a, &result, "body", body);
    return result;
}
