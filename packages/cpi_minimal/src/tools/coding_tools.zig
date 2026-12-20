const std = @import("std");
const agent = @import("agent");
const j = @import("../json.zig");
pub const grants: []const []const u8 = &.{ "model.request", "harness.wait", "files.read", "files.write", "text.normalize_nfkc", "process.exec", "mcp.tools", "mcp.call", "mcp.resources.list", "mcp.resources.read", "script.output", "workspace.grep", "workspace.find", "workspace.ls" };
pub const authorize = @embedFile("controller_policy.luau");

pub fn configure(controller: *agent.Controller, a: std.mem.Allocator, io: std.Io, workspace: []const u8) !void {
    const request = try controller.program("minimal-policy", @embedFile("configure.luau"), try j.value(a, .{ .workspace = workspace, .operations = grants }));
    defer request.deinit();
    var outcome = try request.wait(io);
    defer outcome.deinit();
    if (outcome.status != .completed) return error.InvalidControllerPolicy;
}

const edit_plan = @embedFile("builtins/edit_diff.luau") ++ "\n" ++ @embedFile("builtins/edit.luau");
pub const edit_preview_source = "local WORKSPACE, HOME = input.workspace, input.home\n" ++
    @embedFile("builtins/common.luau") ++ "\n" ++ edit_plan ++ "\n" ++ @embedFile("builtins/edit_preview.luau");

fn envWithFallback(env: *const std.process.Environ.Map, primary: []const u8, fallback: []const u8) []const u8 {
    if (env.get(primary)) |value| if (value.len != 0) return value;
    return env.get(fallback) orelse "";
}

// Zig binds host data and source files. Each module owns its descriptor and implementation.
pub fn definitions(a: std.mem.Allocator, workspace: []const u8, env: *const std.process.Environ.Map) ![]const agent.Capability {
    const sources = .{
        .read = @embedFile("builtins/read.luau"),
        .bash = @embedFile("builtins/bash_output.luau") ++ "\n" ++ @embedFile("builtins/bash.luau"),
        .edit = edit_plan ++ "\n" ++ @embedFile("builtins/edit_execute.luau"),
        .write = @embedFile("builtins/write.luau"),
        .grep = @embedFile("builtins/search.luau") ++ "\n" ++ @embedFile("builtins/grep.luau"),
        .find = @embedFile("builtins/search.luau") ++ "\n" ++ @embedFile("builtins/find.luau"),
        .ls = @embedFile("builtins/search.luau") ++ "\n" ++ @embedFile("builtins/ls.luau"),
        .script_output = @embedFile("builtins/script_output.luau"),
        .mcp_discover = @embedFile("builtins/mcp_discover.luau"),
        .mcp_call = @embedFile("builtins/mcp_call.luau"),
        .mcp_list_resources = @embedFile("builtins/mcp_list_resources.luau"),
        .mcp_read_resource = @embedFile("builtins/mcp_read_resource.luau"),
    };
    const names = @typeInfo(@TypeOf(sources)).@"struct".field_names;
    const tools = try a.alloc(agent.Capability, names.len);
    const paths = try std.fmt.allocPrint(a, "local WORKSPACE, HOME = {s}, {s}\n", .{
        try j.encode(a, workspace), try j.encode(a, env.get("HOME") orelse ""),
    });
    const shell = try std.fmt.allocPrint(a, "local timeoutSetting, outputSetting = {s}, {s}\n", .{
        try j.encode(a, envWithFallback(env, "CPI_BASH_TIMEOUT", "OPPI_BASH_TIMEOUT")),
        try j.encode(a, envWithFallback(env, "CPI_MAX_OUTPUT_CHARS", "OPPI_MAX_OUTPUT_CHARS")),
    });
    inline for (names, 0..) |name, i| {
        tools[i] = .{ .source_name = name, .source = try std.mem.concat(a, u8, &.{
            paths,                              if (comptime std.mem.eql(u8, name, "bash")) shell else "",
            @embedFile("builtins/common.luau"), "\n",
            @field(sources, name),
        }) };
    }
    return tools;
}
