const std = @import("std");
const kit = @import("kit");
const ComposerView = @import("../composer.zig").ComposerView;
const Theme = @import("../style.zig").Theme;
const tui = kit.tui;
const Self = @This();
const Allocator = std.mem.Allocator;
const Direction = tui.TranscriptSearch.Direction;
const measure = kit.terminal.span_display_width.measure;

input: tui.Editor,
index: tui.TranscriptSearch,
bounds: ?tui.Buffer.Rect = null,
hovered: ?Direction = null,
hardware_cursor: bool = false,

pub fn init(a: Allocator) Self {
    return .{ .input = .initWithEditingHistory(a), .index = .init(a) };
}

pub fn deinit(self: *Self) void {
    self.input.deinit();
    self.index.deinit();
}

pub fn key(self: *Self, event: kit.terminal.keys.Key, top: u32) !void {
    if (event.mods.super or event.mods.meta or event.mods.hyper) return;
    const before = self.input.revision;
    if (!try self.input.editKey(event) and event.code == .char and !event.mods.alt and !event.mods.ctrl) {
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(event.code.char, &bytes) catch return;
        try self.input.typeText(bytes[0..len]);
    }
    if (before != self.input.revision) try self.index.setQuery(self.input.text(), top);
}

pub fn paste(self: *Self, a: Allocator, text: []const u8, top: u32) !void {
    var line: std.ArrayList(u8) = .empty;
    for (text) |byte| switch (byte) {
        '\r', '\n' => {},
        '\t' => try line.appendSlice(a, "    "),
        else => try line.append(a, byte),
    };
    const before = self.input.revision;
    try self.input.insert(line.items);
    if (before != self.input.revision) try self.index.setQuery(self.input.text(), top);
}

pub fn overlay(self: *Self, a: Allocator, columns: u16, rows: u16, hardware: bool, palette: *const Theme.Palette) tui.layout.Error!?tui.layout.Overlay {
    self.bounds = null;
    self.hardware_cursor = hardware;
    if (columns <= 1 or rows <= 1) return null;
    const width: u16 = @min(@max(1, columns -| 2), @max(32, @as(u16, @intCast(@as(u32, columns) * 40 / 100))));
    const column = @max(1, columns -| width -| 1);
    const height = @min(rows - 1, 3);
    self.bounds = .{ .x = column, .y = 1, .width = width, .height = height };
    return .{ .node = try self.build(a, width, palette), .column = column, .row = 1, .width = width, .height = height };
}

pub fn mouse(self: *Self, event: kit.terminal.keys.Mouse) bool {
    const bounds = self.bounds orelse return false;
    const hit = bounds.contains(event.column, event.row);
    self.hovered = if (hit and event.row - bounds.y == 2)
        controls(bounds.width).directionAt(event.column - bounds.x)
    else
        null;
    if (event.kind == .scroll) return false;
    if (self.hovered) |direction| {
        if (event.kind == .press and event.button == .left) self.index.navigate(direction);
    }
    return hit;
}

pub fn build(self: *const Self, a: Allocator, width: u16, palette: *const Theme.Palette) tui.layout.Error!tui.Node {
    const border_style = palette.style(.border);
    const text_style = palette.style(.text);
    const muted_style = palette.style(.muted);
    const rows = try a.alloc(tui.Node, 3);
    if (width == 1) {
        rows[0] = styledLineNode("┌", border_style);
        rows[1] = styledLineNode("│", border_style);
        rows[2] = styledLineNode("└", border_style);
        return .{ .box = .{ .background = palette.color(.toolPendingBg), .children = rows } };
    }
    const inner = width - 2;
    const rule = try repeat(a, "─", inner);
    rows[0] = styledLineNode(try std.fmt.allocPrint(a, "┌{s}┐", .{rule}), border_style);
    const result = if (self.input.text().len == 0)
        ""
    else if (self.index.selected) |index|
        try std.fmt.allocPrint(a, "{d}/{d}", .{ index + 1, self.index.count() })
    else
        "No matches";
    const visible_result = tui.layout.clipColumns(result, inner -| 3);
    const input_width = inner - @as(u16, @intCast(if (visible_result.len == 0) 0 else visible_result.len + 2));
    const input_line = try self.inputLine(a, input_width, palette);
    const padding = try repeat(a, " ", input_width -| measure(input_line.bytes));
    var border_buf: [96]u8 = undefined;
    var text_buf: [96]u8 = undefined;
    var muted_buf: [96]u8 = undefined;
    const border_sgr = border_style.sgr(&border_buf);
    const text_sgr = text_style.sgr(&text_buf);
    const muted_sgr = muted_style.sgr(&muted_buf);
    const counter = if (visible_result.len == 0) "" else try std.fmt.allocPrint(a, "{s} {s} \x1b[22;39m", .{ muted_sgr, visible_result });
    rows[1] = styledLineNode(try std.fmt.allocPrint(a, "{s}│\x1b[22;39m{s}{s}{s}{s}{s}│\x1b[22;39m", .{ border_sgr, text_sgr, input_line.bytes, padding, counter, border_sgr }), text_style);
    if (input_line.cursor_column) |column| rows[1].text.cursor_column = column + 1;

    const buttons = controls(width);
    rows[2] = if (buttons.show) styledLineNode(try std.fmt.allocPrint(a, "└{s} {s}{s}{s} {s}┘", .{
        rule[0 .. buttons.left_rule * "─".len],
        try self.button(a, buttons.previous, .previous, palette),
        buttons.separator,
        try self.button(a, buttons.next, .next, palette),
        rule[0 .. buttons.right_rule * "─".len],
    }), border_style) else styledLineNode(try std.fmt.allocPrint(a, "└{s}┘", .{rule}), border_style);
    return .{ .box = .{ .background = palette.color(.toolPendingBg), .children = rows } };
}

fn button(self: *const Self, a: Allocator, text: []const u8, direction: Direction, palette: *const Theme.Palette) ![]const u8 {
    var style_buf: [96]u8 = undefined;
    var border_buf: [96]u8 = undefined;
    const border_sgr = palette.style(.border).sgr(&border_buf);
    if (self.hovered == direction) {
        var hover = palette.style(.accent);
        hover.underline = true;
        return std.fmt.allocPrint(a, "{s}{s}\x1b[22;24;39m{s}", .{ hover.sgr(&style_buf), text, border_sgr });
    }
    return std.fmt.allocPrint(a, "{s}{s}\x1b[22;39m{s}", .{ palette.style(.text).sgr(&style_buf), text, border_sgr });
}

fn inputLine(self: *const Self, a: Allocator, width: u16, palette: *const Theme.Palette) !tui.Text {
    if (width <= 1) return .{ .bytes = if (width == 0) "" else " " };
    const available = width - 1;
    const text = self.input.text();
    if (text.len == 0) {
        const placeholder = tui.layout.clipColumns("Find in transcript", available);
        var muted_buf: [96]u8 = undefined;
        const muted_sgr = palette.style(.muted).sgr(&muted_buf);
        return .{
            .bytes = if (self.hardware_cursor)
                try std.fmt.allocPrint(a, " {s}{s}\x1b[22;39m", .{ muted_sgr, placeholder })
            else
                try std.fmt.allocPrint(a, " {s}\x1b[7m{s}\x1b[27m{s}\x1b[22;39m", .{ muted_sgr, placeholder[0..1], placeholder[1..] }),
            .cursor_column = 1,
        };
    }
    return (try ComposerView.inputLine(a, &self.input, " ", width, self.hardware_cursor)).text;
}

const Controls = struct {
    previous: []const u8,
    separator: []const u8,
    next: []const u8,
    left_rule: usize,
    right_rule: usize,
    show: bool,

    fn directionAt(self: Controls, column: u32) ?Direction {
        if (!self.show) return null;
        const start = self.left_rule + 2;
        const end = start + measure(self.previous);
        const next = end + measure(self.separator);
        if (column >= start and column < end) return .previous;
        if (column >= next and column < next + measure(self.next)) return .next;
        return null;
    }
};

fn controls(width: u16) Controls {
    const inner = width -| 2;
    const available = inner -| 3;
    const labeled = available >= measure("↑ Shift+Enter · ↓ Enter");
    const previous = if (labeled) "↑ Shift+Enter" else "↑";
    const next = if (labeled) "↓ Enter" else "↓";
    const separator = if (labeled) " · " else " ";
    const size = measure(previous) + measure(separator) + measure(next);
    const show = size <= available;
    const right: usize = @intFromBool(show and inner > size + 2);
    return .{
        .previous = previous,
        .separator = separator,
        .next = next,
        .left_rule = if (show) inner - size - 2 - right else inner,
        .right_rule = right,
        .show = show,
    };
}

fn repeat(a: Allocator, glyph: []const u8, count: usize) ![]const u8 {
    const out = try a.alloc(u8, glyph.len * count);
    var i: usize = 0;
    while (i < out.len) : (i += glyph.len) @memcpy(out[i..][0..glyph.len], glyph);
    return out;
}

fn styledLineNode(bytes: []const u8, style: tui.Style) tui.Node {
    return .{ .text = .{ .bytes = bytes, .style = style, .overflow = .clip } };
}
