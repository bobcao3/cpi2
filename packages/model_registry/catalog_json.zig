//! Catalog JSON serialization and atomic file replacement.
const std = @import("std");
const types = @import("model.zig");
const Allocator = std.mem.Allocator;

pub fn config(a: Allocator, value: types.Config) ![]u8 {
    const Root = struct {
        version: u32,
        override_scope: ?[]const u8 = null,
        providers: []const types.Provider,
    };
    const root: Root = .{
        .version = value.version,
        .override_scope = if (std.mem.eql(u8, value.override_scope, "model")) null else value.override_scope,
        .providers = value.providers,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn provider(a: Allocator, value: types.Provider, override_scope: []const u8) ![]u8 {
    var providers = [_]types.Provider{value};
    return config(a, .{ .version = 2, .override_scope = override_scope, .providers = &providers });
}

pub fn writeAtomic(a: Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    const parent = std.fs.path.dirname(path);
    if (parent) |directory| if (directory.len != 0) {
        try std.Io.Dir.cwd().createDirPath(io, directory);
    };
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const temporary = try std.fmt.allocPrint(a, "{s}.{s}.tmp", .{ path, std.fmt.bytesToHex(nonce, .lower) });
    defer a.free(temporary);
    defer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
    const file = try std.Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o644) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try std.Io.Dir.cwd().rename(temporary, .cwd(), path, io);
}
