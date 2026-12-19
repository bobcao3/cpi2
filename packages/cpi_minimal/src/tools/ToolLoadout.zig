//! Parse CLI tool selection. Luau resolves names, defaults and restoration.
const std = @import("std");
const Allocator = std.mem.Allocator;

selection: ?[]const []const u8 = null,
excluded: []const []const u8 = &.{},
disabled: enum { none, builtin, all } = .none,

pub fn split(a: Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\r\n");
        if (name.len != 0) try list.append(a, name);
    }
    return list.toOwnedSlice(a);
}

fn modifier(name: []const u8) bool {
    return name.len > 0 and (name[0] == '+' or name[0] == '-');
}

pub fn validateSelection(entries: []const []const u8) !void {
    if (entries.len == 0) return;
    const modifies = modifier(entries[0]);
    for (entries) |entry| {
        if (modifier(entry) != modifies or (modifies and std.mem.indexOfScalar(u8, entry, '*') != null))
            return error.InvalidToolSelection;
    }
}
