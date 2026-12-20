const std = @import("std");
const kit = @import("kit");
const tui = kit.tui;
const Editor = @import("kit").tui.Editor;
const Skills = @import("../../skills.zig");
const Syntax = @import("../style.zig").Syntax;
const Theme = @import("../style.zig").Theme;

// Targeted SGR reset: clears bold/faint (22), italic (23), underline (24),
// strikethrough (29), and foreground (39) without clearing box backgrounds (49).
const reset = "\x1b[22;23;24;29;39m";
const max_prose_width: u16 = 108;
const max_inline_depth: u8 = 16;

pub const RenderOptions = struct {
    hyperlinks: bool = false,
};

pub const BlockKind = enum { prose, reasoning, placeholder };

const InlineStyle = struct {
    base: tui.Style = .{},
    has_base: bool = false,
    strike: bool = false,

    fn fromOptional(style: ?tui.Style) InlineStyle {
        return if (style) |s| .{ .base = s, .has_base = true } else .{};
    }

    fn append(self: InlineStyle, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.has_base) try appendStyle(a, out, self.base);
        if (self.strike) try out.appendSlice(a, "\x1b[9m");
    }

    fn appendResetAndSelf(self: InlineStyle, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(a, reset);
        try self.append(a, out);
    }

    fn withBold(self: InlineStyle) InlineStyle {
        var next = self;
        next.base.bold = true;
        next.has_base = true;
        return next;
    }

    fn withItalic(self: InlineStyle) InlineStyle {
        var next = self;
        next.base.italic = true;
        next.has_base = true;
        return next;
    }

    fn withStrike(self: InlineStyle) InlineStyle {
        var next = self;
        next.strike = true;
        return next;
    }
};

pub fn clean(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    return Editor.normalize(a, bytes);
}

fn render(
    a: std.mem.Allocator,
    syntax: *Syntax.Engine,
    palette: *const Theme.Palette,
    bytes: []const u8,
    width: u16,
    style: ?tui.Style,
    options: RenderOptions,
) !tui.Node {
    const safe = try clean(a, bytes);
    const prose_width: u16 = @max(1, @min(width, max_prose_width));
    var out: std.ArrayList(u8) = .empty;
    var blocks: std.ArrayList(tui.Node) = .empty;
    var lines = std.mem.splitScalar(u8, safe, '\n');
    const base_inline = InlineStyle.fromOptional(style);

    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        const indent = line.len - trimmed.len;
        const fence = Fence.parse(line);
        if (fence == null) {
            if (try tableBlock(a, palette, line, &lines, width, base_inline, options)) |table| {
                if (out.items.len != 0) {
                    try blocks.append(a, .{ .text = .{ .bytes = out.items, .style = style } });
                    out = .empty;
                }
                try blocks.append(a, table);
                continue;
            }
        }
        if (out.items.len > 0) try out.append(a, '\n');
        if (fence) |opening| {
            try appendFence(a, syntax, palette, &out, opening, &lines);
            try out.appendSlice(a, reset);
            continue;
        }
        if (indent <= 3 and isThematicBreak(trimmed)) {
            try appendStyle(a, &out, palette.style(.mdHr));
            try out.appendSlice(a, try horizontalRule(a, prose_width));
            try out.appendSlice(a, reset);
            continue;
        }

        try appendProseLine(a, palette, &out, line, prose_width, width, style, options);
    }

    if (blocks.items.len == 0) return .{ .text = .{ .bytes = out.items, .style = style } };
    if (out.items.len != 0) try blocks.append(a, .{ .text = .{ .bytes = out.items, .style = style } });
    return .{ .stack = .{ .children = blocks.items } };
}

fn appendProseLine(
    a: std.mem.Allocator,
    palette: *const Theme.Palette,
    out: *std.ArrayList(u8),
    line: []const u8,
    prose_width: u16,
    full_width: u16,
    outer_style: ?tui.Style,
    options: RenderOptions,
) !void {
    const trimmed = std.mem.trimStart(u8, line, " ");
    const indent = line.len - trimmed.len;

    var prefix_buf: std.ArrayList(u8) = .empty;
    var body_buf: std.ArrayList(u8) = .empty;
    var rest = trimmed;
    var line_style = outer_style;
    var is_quote = false;
    var leading_spaces: []const u8 = line[0..indent];

    // Blockquote prefix(es): `> ` rendered as `│ ` in mdQuoteBorder.
    var quote_depth: usize = 0;
    if (indent <= 3 and rest.len > 0 and rest[0] == '>') {
        is_quote = true;
        var quote_style = palette.style(.mdQuote);
        if (outer_style) |s| quote_style.italic = quote_style.italic or s.italic;
        line_style = quote_style;
        const border_style = palette.style(.mdQuoteBorder);
        while (rest.len > 0 and rest[0] == '>') {
            quote_depth += 1;
            rest = rest[1..];
            if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        }
        try appendStyle(a, &prefix_buf, border_style);
        for (0..quote_depth) |_| try prefix_buf.appendSlice(a, "│ ");
        try prefix_buf.appendSlice(a, reset);
        leading_spaces = "";
    }

    // Check thematic break inside blockquote.
    if (is_quote and isThematicBreak(rest)) {
        const rule_width = @max(1, prose_width -| @as(u16, @intCast(@min(prose_width, quote_depth * 2))));
        try out.appendSlice(a, prefix_buf.items);
        try appendStyle(a, out, palette.style(.mdHr));
        try out.appendSlice(a, try horizontalRule(a, rule_width));
        try out.appendSlice(a, reset);
        return;
    }

    // Heading hierarchy (`#` bold + underline, `##` bold, `###`+ bold with dim prefix).
    if (parseHeading(rest)) |heading| {
        var h_style = palette.style(.mdHeading);
        h_style.bold = true;
        if (heading.level == 1) h_style.underline = true;
        if (outer_style) |s| h_style.italic = h_style.italic or s.italic;
        line_style = h_style;
        const h_inline = InlineStyle.fromOptional(h_style);
        if (heading.level >= 3) {
            try appendStyle(a, &body_buf, palette.style(.dim));
            try body_buf.appendSlice(a, heading.hashes);
            try body_buf.append(a, ' ');
            try h_inline.appendResetAndSelf(a, &body_buf);
        } else {
            try h_inline.append(a, &body_buf);
        }
        try inlineText(a, palette, &body_buf, heading.text, h_inline, options, 0);
    } else if (parseListPrefix(rest)) |list| {
        const active_inline = InlineStyle.fromOptional(line_style);
        try prefix_buf.appendSlice(a, leading_spaces);
        try appendStyle(a, &prefix_buf, palette.style(.mdListBullet));
        try prefix_buf.appendSlice(a, list.marker);
        try active_inline.appendResetAndSelf(a, &prefix_buf);
        try inlineText(a, palette, &body_buf, list.rest, active_inline, options, 0);
    } else {
        const active_inline = InlineStyle.fromOptional(line_style);
        if (leading_spaces.len > 0) try prefix_buf.appendSlice(a, leading_spaces);
        if (line_style) |s| try appendStyle(a, &body_buf, s);
        try inlineText(a, palette, &body_buf, if (is_quote) rest else trimmed, active_inline, options, 0);
    }

    // Cap prose width to min(width, 108) on wide displays.
    if (full_width > max_prose_width and body_buf.items.len > 0) {
        const prefix_w = kit.terminal.span_display_width.measure(prefix_buf.items);
        const body_w = kit.terminal.span_display_width.measure(body_buf.items);
        if (prefix_w + body_w > prose_width) {
            const avail: u16 = @max(1, prose_width -| @as(u16, @intCast(@min(prose_width, prefix_w))));
            const rows = try tui.layout.visualLines(a, body_buf.items, avail);
            if (rows.len > 1) {
                var cont_prefix_buf: std.ArrayList(u8) = .empty;
                if (is_quote) {
                    try appendStyle(a, &cont_prefix_buf, palette.style(.mdQuoteBorder));
                    for (0..quote_depth) |_| try cont_prefix_buf.appendSlice(a, "│ ");
                    try cont_prefix_buf.appendSlice(a, reset);
                } else if (prefix_w > 0) {
                    const spaces = try a.alloc(u8, @min(prefix_w, prose_width -| 1));
                    @memset(spaces, ' ');
                    try cont_prefix_buf.appendSlice(a, spaces);
                }
                var active: WrapState = .{};
                for (rows, 0..) |row, idx| {
                    if (idx == 0) {
                        try out.appendSlice(a, prefix_buf.items);
                    } else {
                        try out.append(a, '\n');
                        try out.appendSlice(a, cont_prefix_buf.items);
                        if (line_style) |s| try appendStyle(a, out, s);
                        try active.replay(a, out);
                    }
                    const slice = body_buf.items[row.start..row.end];
                    try out.appendSlice(a, slice);
                    active.scan(slice);
                    if (active.osc8 != null) try out.appendSlice(a, active.osc8_close);
                    try out.appendSlice(a, reset);
                }
                return;
            }
        }
    }

    try out.appendSlice(a, prefix_buf.items);
    try out.appendSlice(a, body_buf.items);
    try out.appendSlice(a, reset);
}

const WrapState = struct {
    sgr: ?[]const u8 = null,
    strike: bool = false,
    osc8: ?[]const u8 = null,
    osc8_close: []const u8 = "\x1b]8;;\x1b\\",

    fn scan(self: *WrapState, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (kit.terminal.vt_escape.escapeLength(bytes[i..], .{ .end_of_input = true })) |len| {
                const seq = bytes[i .. i + len];
                if (seq.len >= 3 and seq[0] == 0x1b and seq[1] == '[' and seq[len - 1] == 'm') {
                    if (std.mem.eql(u8, seq, reset) or std.mem.eql(u8, seq, "\x1b[0m")) {
                        self.sgr = null;
                        self.strike = false;
                    } else if (std.mem.eql(u8, seq, "\x1b[9m")) {
                        self.strike = true;
                    } else if (std.mem.eql(u8, seq, "\x1b[29m")) {
                        self.strike = false;
                    } else {
                        self.sgr = seq;
                    }
                } else if (std.mem.startsWith(u8, seq, "\x1b]8;")) {
                    const is_bel = seq[seq.len - 1] == 0x07;
                    const close_seq: []const u8 = if (is_bel) "\x1b]8;;\x07" else "\x1b]8;;\x1b\\";
                    if (std.mem.eql(u8, seq, "\x1b]8;;\x07") or std.mem.eql(u8, seq, "\x1b]8;;\x1b\\")) {
                        self.osc8 = null;
                    } else {
                        self.osc8 = seq;
                        self.osc8_close = close_seq;
                    }
                }
                i += len;
                continue;
            }
            i += 1;
        }
    }

    fn replay(self: WrapState, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.sgr) |seq| try out.appendSlice(a, seq);
        if (self.strike) try out.appendSlice(a, "\x1b[9m");
        if (self.osc8) |seq| try out.appendSlice(a, seq);
    }
};

const Heading = struct {
    level: usize,
    hashes: []const u8,
    text: []const u8,
};

fn parseHeading(trimmed: []const u8) ?Heading {
    if (trimmed.len < 2 or trimmed[0] != '#') return null;
    var at: usize = 0;
    while (at < trimmed.len and at < 7 and trimmed[at] == '#') at += 1;
    if (at >= 1 and at <= 6 and at < trimmed.len and trimmed[at] == ' ') {
        return .{ .level = at, .hashes = trimmed[0..at], .text = trimmed[at + 1 ..] };
    }
    return null;
}

fn isThematicBreak(line: []const u8) bool {
    if (line.len < 3) return false;
    const marker = line[0];
    if (marker != '-' and marker != '*' and marker != '_') return false;
    var count: usize = 0;
    for (line) |byte| {
        if (byte == marker) {
            count += 1;
        } else if (byte != ' ' and byte != '\t') {
            return false;
        }
    }
    return count >= 3;
}

const ListPrefix = struct {
    marker: []const u8,
    rest: []const u8,
};

fn parseListPrefix(text: []const u8) ?ListPrefix {
    if (text.len >= 2 and (text[0] == '-' or text[0] == '*' or text[0] == '+') and text[1] == ' ') {
        return .{ .marker = text[0..2], .rest = text[2..] };
    }
    var i: usize = 0;
    while (i < text.len and i < 9 and std.ascii.isDigit(text[i])) i += 1;
    if (i > 0 and i + 1 < text.len and text[i] == '.' and text[i + 1] == ' ') {
        return .{ .marker = text[0 .. i + 2], .rest = text[i + 2 ..] };
    }
    return null;
}

const LineIter = std.mem.SplitIterator(u8, .scalar);
const Fence = struct {
    marker: u8,
    count: usize,
    indent: usize,
    language: []const u8,

    fn parse(line: []const u8) ?Fence {
        const text = std.mem.trimStart(u8, line, " ");
        const indent = line.len - text.len;
        if (indent > 3 or text.len < 3 or (text[0] != '`' and text[0] != '~')) return null;
        var end: usize = 1;
        while (end < text.len and text[end] == text[0]) end += 1;
        if (end < 3) return null;
        const info = std.mem.trim(u8, text[end..], " \t");
        if (text[0] == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
        return .{ .marker = text[0], .count = end, .indent = indent, .language = info };
    }
};

fn appendFence(a: std.mem.Allocator, syntax: *Syntax.Engine, palette: *const Theme.Palette, out: *std.ArrayList(u8), opening: Fence, lines: *LineIter) !void {
    var source: std.ArrayList(u8) = .empty;
    var first = true;
    while (lines.next()) |line| {
        if (Fence.parse(line)) |closing| {
            if (closing.marker == opening.marker and closing.count >= opening.count and closing.language.len == 0) break;
        }
        if (lines.index == null) {
            if (line.len == 0) break;
            if (opening.indent == 0 and line.len < opening.count and std.mem.allEqual(u8, line, opening.marker)) break;
        }
        if (!first) try source.append(a, '\n');
        first = false;
        const leading = line.len - std.mem.trimStart(u8, line, " ").len;
        try source.appendSlice(a, line[if (leading >= opening.indent) opening.indent else 0..]);
    }
    const code = try syntax.paint(a, source.items, if (opening.language.len == 0) null else opening.language);
    try appendStyle(a, out, palette.style(.mdCodeBlockBorder));
    try out.appendSlice(a, "```");
    try out.appendSlice(a, opening.language);
    try out.appendSlice(a, reset);
    var rendered = std.mem.splitScalar(u8, code, '\n');
    while (rendered.next()) |line| {
        try out.appendSlice(a, "\n  ");
        try appendSanitizedResets(a, out, line);
    }
    try out.append(a, '\n');
    try out.appendSlice(a, reset);
    try appendStyle(a, out, palette.style(.mdCodeBlockBorder));
    try out.appendSlice(a, "```");
}

fn appendSanitizedResets(a: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    var rest = line;
    while (std.mem.indexOf(u8, rest, "\x1b[0m")) |at| {
        try out.appendSlice(a, rest[0..at]);
        try out.appendSlice(a, reset);
        rest = rest[at + "\x1b[0m".len ..];
    }
    try out.appendSlice(a, rest);
}

// Bound the number of measured tracks in a frame. Oversized rows stay readable as text.
const max_columns = 32;
const Row = struct {
    cells: [max_columns][]const u8 = undefined,
    len: usize = 0,

    fn add(row: *Row, cell: []const u8) bool {
        if (row.len == row.cells.len) return false;
        row.cells[row.len] = std.mem.trim(u8, cell, " \t");
        row.len += 1;
        return true;
    }

    fn parse(line: []const u8) ?Row {
        const s = std.mem.trim(u8, line, " \t");
        if (std.mem.indexOfScalar(u8, s, '|') == null or Fence.parse(s) != null) return null;
        var row: Row = .{};
        var start: usize = @intFromBool(s[0] == '|');
        var i = start;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
            } else if (s[i] == '|') {
                if (!row.add(s[start..i])) return null;
                start = i + 1;
            }
        }
        if (start == 0) return null;
        if (start < s.len and !row.add(s[start..])) return null;
        return if (row.len != 0) row else null;
    }
};

fn styledCell(a: std.mem.Allocator, palette: *const Theme.Palette, cell: []const u8, outer: InlineStyle, options: RenderOptions) ![]const u8 {
    const text = if (std.mem.indexOf(u8, cell, "\\|") != null) try std.mem.replaceOwned(u8, a, cell, "\\|", "|") else cell;
    if (std.mem.indexOfAny(u8, text, "*_`~[\\") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    try inlineText(a, palette, &out, text, outer, options, 0);
    return out.items;
}

fn tableBlock(
    a: std.mem.Allocator,
    palette: *const Theme.Palette,
    line: []const u8,
    lines: *std.mem.SplitIterator(u8, .scalar),
    width: u16,
    outer: InlineStyle,
    options: RenderOptions,
) !?tui.Node {
    const header = Row.parse(line) orelse return null;
    var probe = lines.*;
    const rule = Row.parse(probe.next() orelse return null) orelse return null;
    if (header.len != rule.len) return null;
    var tracks: [max_columns]tui.Column = undefined;
    for (rule.cells[0..rule.len], 0..) |marker, i| {
        if (marker.len < 3) return null;
        const left = marker[0] == ':';
        const right = marker[marker.len - 1] == ':';
        const dashes = marker[@intFromBool(left) .. marker.len - @intFromBool(right)];
        if (dashes.len < 3 or !std.mem.allEqual(u8, dashes, '-')) return null;
        tracks[i] = .{ .title = header.cells[i], .alignment = if (left and right) .center else if (right) .right else .left };
    }
    const columns = try a.dupe(tui.Column, tracks[0..header.len]);
    for (columns) |*column| column.title = try styledCell(a, palette, column.title, outer, options);
    lines.* = probe;
    var rows: std.ArrayList([]const []const u8) = .empty;
    while (probe.next()) |body| {
        const row = Row.parse(body) orelse break;
        if (row.len > columns.len) break;
        const cells = try a.alloc([]const u8, columns.len);
        for (cells, 0..) |*cell, i| cell.* = if (i < row.len) try styledCell(a, palette, row.cells[i], outer, options) else "";
        try rows.append(a, cells);
        lines.* = probe;
    }
    const gap = 2; // Kit separates adjacent table columns by two cells.
    var needed: usize = (columns.len - 1) * gap;
    for (columns, 0..) |column, i| {
        var widest = @max(1, kit.terminal.span_display_width.measure(column.title));
        for (rows.items) |row| widest = @max(widest, kit.terminal.span_display_width.measure(row[i]));
        needed += widest;
        if (needed > width) return try fieldList(a, palette, columns, rows.items, width);
    }
    return .{ .table = .{ .columns = columns, .rows = rows.items } };
}

pub fn horizontalRule(a: std.mem.Allocator, width: u16) ![]const u8 {
    const rule = try a.alloc(u8, @as(usize, width) * "─".len);
    for (0..width) |i| @memcpy(rule[i * "─".len ..][0.."─".len], "─");
    return rule;
}

fn fieldList(a: std.mem.Allocator, palette: *const Theme.Palette, columns: []const tui.Column, rows: []const []const []const u8, width: u16) !tui.Node {
    var fields: std.ArrayList(tui.Node) = .empty;
    const rule: tui.Node = .{ .text = .{ .bytes = try horizontalRule(a, width), .style = palette.style(.mdHr) } };
    var key_style = palette.style(.mdHeading);
    key_style.bold = true;
    const text_style = palette.style(.text);
    // While only the header has arrived, keep the field names visible.
    for (0..@max(rows.len, 1)) |r| {
        if (r != 0) try fields.append(a, rule);
        for (columns, 0..) |column, i| {
            const title = if (column.title.len != 0) column.title else try std.fmt.allocPrint(a, "Column {d}", .{i + 1});
            const value = if (rows.len == 0) "" else rows[r][i];
            var line_buf: std.ArrayList(u8) = .empty;
            try appendStyle(a, &line_buf, key_style);
            try line_buf.appendSlice(a, title);
            try line_buf.appendSlice(a, reset);
            try appendStyle(a, &line_buf, text_style);
            try line_buf.appendSlice(a, " : ");
            try line_buf.appendSlice(a, value);
            try line_buf.appendSlice(a, reset);
            try fields.append(a, .{ .text = .{ .bytes = line_buf.items, .style = text_style } });
        }
    }
    return .{ .stack = .{ .children = fields.items } };
}

fn appendStyle(a: std.mem.Allocator, out: *std.ArrayList(u8), style: tui.Style) !void {
    var bytes: [96]u8 = undefined;
    try out.appendSlice(a, style.sgr(&bytes));
}

fn countRun(text: []const u8, ch: u8) usize {
    var n: usize = 0;
    while (n < text.len and text[n] == ch) n += 1;
    return n;
}

fn prevScalar(text: []const u8, pos: usize) ?u21 {
    if (pos == 0) return null;
    var start = pos - 1;
    while (start > 0 and text[start] & 0xc0 == 0x80) start -= 1;
    return if (kit.unicode.decodeUtf8Lossy(text[start..pos])) |s| s.codepoint else null;
}

fn nextScalar(text: []const u8, pos: usize) ?u21 {
    if (pos >= text.len) return null;
    return if (kit.unicode.decodeUtf8Lossy(text[pos..])) |s| s.codepoint else null;
}

fn isSpaceScalar(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or kit.unicode.isEcmaWhitespace(cp);
}

fn isPunctScalar(cp: u21) bool {
    if (cp < 128) return std.ascii.isPrint(@intCast(cp)) and !std.ascii.isAlphanumeric(@intCast(cp)) and !isSpaceScalar(cp);
    if (isSpaceScalar(cp)) return false;
    return switch (kit.unicode.generalCategory(cp)) {
        .letter_lowercase,
        .letter_uppercase,
        .letter_titlecase,
        .letter_modifier,
        .letter_other,
        .number_decimal_digit,
        .number_letter,
        .number_other,
        => false,
        else => true,
    };
}

fn isLeftFlanking(text: []const u8, start: usize, len: usize) bool {
    const after = nextScalar(text, start + len) orelse return false;
    if (isSpaceScalar(after)) return false;
    if (!isPunctScalar(after)) return true;
    const before = prevScalar(text, start) orelse return true;
    return isSpaceScalar(before) or isPunctScalar(before);
}

fn isRightFlanking(text: []const u8, start: usize, len: usize) bool {
    const before = prevScalar(text, start) orelse return false;
    if (isSpaceScalar(before)) return false;
    if (!isPunctScalar(before)) return true;
    const after = nextScalar(text, start + len) orelse return true;
    return isSpaceScalar(after) or isPunctScalar(after);
}

fn canOpenRun(text: []const u8, start: usize, len: usize, is_underscore: bool) bool {
    const left = isLeftFlanking(text, start, len);
    if (!left) return false;
    if (!is_underscore) return true;
    if (!isRightFlanking(text, start, len)) return true;
    const before = prevScalar(text, start) orelse return true;
    return isSpaceScalar(before) or isPunctScalar(before);
}

fn canCloseRun(text: []const u8, start: usize, len: usize, is_underscore: bool) bool {
    const right = isRightFlanking(text, start, len);
    if (!right) return false;
    if (!is_underscore) return true;
    if (!isLeftFlanking(text, start, len)) return true;
    const after = nextScalar(text, start + len) orelse return true;
    return isSpaceScalar(after) or isPunctScalar(after);
}

fn findBacktickClose(text: []const u8, start: usize, tick_len: usize) ?usize {
    var i = start;
    while (i < text.len) {
        if (text[i] == '`') {
            const run = countRun(text[i..], '`');
            if (run == tick_len) return i;
            i += run;
            continue;
        }
        i += 1;
    }
    return null;
}

fn findClosingDelimiter(text: []const u8, start: usize, ch: u8, len: usize) ?usize {
    const is_underscore = ch == '_';
    var i = start;
    while (i < text.len) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (text[i] == '`') {
            const ticks = countRun(text[i..], '`');
            if (findBacktickClose(text, i + ticks, ticks)) |close| {
                i = close + ticks;
                continue;
            }
            i += ticks;
            continue;
        }
        if (text[i] == ch) {
            const run = countRun(text[i..], ch);
            const length_ok = if (len == 1)
                (run == 1 or (run >= 3 and run % 2 == 1))
            else
                run >= len;
            if (length_ok and canCloseRun(text, i, run, is_underscore)) {
                return i + run - len;
            }
            i += run;
            continue;
        }
        i += 1;
    }
    return null;
}

fn isEscapablePunct(byte: u8) bool {
    return std.mem.indexOfScalar(u8, "\\`*[]_~()#+-.!|>", byte) != null;
}

fn isSafeLinkUrl(url: []const u8) bool {
    const prefix_len: usize = if (std.mem.startsWith(u8, url, "https://"))
        8
    else if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "file://"))
        7
    else
        return false;
    if (url.len <= prefix_len) return false;
    for (url) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    return true;
}

const Link = struct {
    label: []const u8,
    url: []const u8,
    len: usize,
};

fn parseLink(text: []const u8) ?Link {
    if (text.len < 5 or text[0] != '[') return null;
    var i: usize = 1;
    var bracket_depth: usize = 1;
    var label_end: ?usize = null;
    while (i < text.len) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (text[i] == '`') {
            const ticks = countRun(text[i..], '`');
            if (findBacktickClose(text, i + ticks, ticks)) |close| {
                i = close + ticks;
                continue;
            }
            i += ticks;
            continue;
        }
        if (text[i] == '[') {
            bracket_depth += 1;
        } else if (text[i] == ']') {
            bracket_depth -= 1;
            if (bracket_depth == 0) {
                label_end = i;
                break;
            }
        }
        i += 1;
    }
    const end_bracket = label_end orelse return null;
    if (end_bracket == 1) return null;
    if (end_bracket + 1 >= text.len or text[end_bracket + 1] != '(') return null;
    const url_start = end_bracket + 2;
    var j = url_start;
    var paren_depth: usize = 0;
    while (j < text.len) : (j += 1) {
        const c = text[j];
        if (c <= ' ' or c == 0x7f) return null;
        if (c == '(') {
            paren_depth += 1;
        } else if (c == ')') {
            if (paren_depth == 0) {
                const url = text[url_start..j];
                if (!isSafeLinkUrl(url)) return null;
                return .{ .label = text[1..end_bracket], .url = url, .len = j + 1 };
            }
            paren_depth -= 1;
        }
    }
    return null;
}

fn inlineText(
    a: std.mem.Allocator,
    palette: *const Theme.Palette,
    out: *std.ArrayList(u8),
    text: []const u8,
    outer: InlineStyle,
    options: RenderOptions,
    depth: u8,
) !void {
    if (depth >= max_inline_depth) {
        try out.appendSlice(a, text);
        return;
    }
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];

        // Backslash escapes (`\*`, `` \` ``, `\[`, etc.).
        if (ch == '\\' and i + 1 < text.len and isEscapablePunct(text[i + 1])) {
            try out.append(a, text[i + 1]);
            i += 2;
            continue;
        }

        // Inline code spans (supports single and multi-backtick fences).
        if (ch == '`') {
            const ticks = countRun(text[i..], '`');
            if (findBacktickClose(text, i + ticks, ticks)) |end| {
                var code = text[i + ticks .. end];
                if (ticks > 1 and code.len >= 2 and code[0] == ' ' and code[code.len - 1] == ' ' and !std.mem.allEqual(u8, code, ' ')) {
                    code = code[1 .. code.len - 1];
                }
                var code_style = palette.style(.mdCode);
                if (outer.has_base) {
                    code_style.bold = code_style.bold or outer.base.bold;
                    code_style.underline = code_style.underline or outer.base.underline;
                }
                const active_code: InlineStyle = .{ .base = code_style, .has_base = true, .strike = outer.strike };
                try active_code.append(a, out);
                try out.appendSlice(a, code);
                try outer.appendResetAndSelf(a, out);
                i = end + ticks;
                continue;
            }
            try out.appendSlice(a, text[i .. i + ticks]);
            i += ticks;
            continue;
        }

        // Inline links `[label](url)` for http://, https://, file://.
        if (ch == '[') {
            if (parseLink(text[i..])) |link| {
                var link_style = palette.style(.mdLink);
                if (outer.has_base) {
                    link_style.bold = link_style.bold or outer.base.bold;
                    link_style.italic = link_style.italic or outer.base.italic;
                }
                if (options.hyperlinks) {
                    link_style.underline = true;
                    const active_link: InlineStyle = .{ .base = link_style, .has_base = true, .strike = outer.strike };
                    var label_buf: std.ArrayList(u8) = .empty;
                    try inlineText(a, palette, &label_buf, link.label, active_link, options, depth + 1);
                    try active_link.append(a, out);
                    try out.appendSlice(a, try kit.terminal.hyperlink.wrap(a, label_buf.items, link.url));
                    try outer.appendResetAndSelf(a, out);
                } else {
                    const active_link: InlineStyle = .{ .base = link_style, .has_base = true, .strike = outer.strike };
                    try active_link.append(a, out);
                    try inlineText(a, palette, out, link.label, active_link, options, depth + 1);
                    try outer.appendResetAndSelf(a, out);
                    try out.appendSlice(a, " (");
                    var url_style = palette.style(.mdLinkUrl);
                    if (outer.has_base) url_style.italic = url_style.italic or outer.base.italic;
                    try appendStyle(a, out, url_style);
                    try out.appendSlice(a, link.url);
                    try outer.appendResetAndSelf(a, out);
                    try out.append(a, ')');
                }
                i += link.len;
                continue;
            }
        }

        // Strikethrough `~~...~~`.
        if (ch == '~') {
            const run = countRun(text[i..], '~');
            if (run >= 2 and canOpenRun(text, i, 2, false)) {
                if (findClosingDelimiter(text, i + 2, '~', 2)) |end| {
                    const inner = text[i + 2 .. end];
                    const next = outer.withStrike();
                    try next.append(a, out);
                    try inlineText(a, palette, out, inner, next, options, depth + 1);
                    try outer.appendResetAndSelf(a, out);
                    i = end + 2;
                    continue;
                }
            }
            try out.appendSlice(a, text[i .. i + run]);
            i += run;
            continue;
        }

        // Emphasis / strong (`***`, `**`, `*`, `__`, `_`) with flanking rules.
        if (ch == '*' or ch == '_') {
            const is_underscore = ch == '_';
            const run = countRun(text[i..], ch);
            const candidates: []const usize = if (run >= 3)
                &.{ 3, 2, 1 }
            else if (run == 2)
                &.{ 2, 1 }
            else
                &.{1};
            var matched = false;
            if (canOpenRun(text, i, run, is_underscore)) {
                for (candidates) |mlen| {
                    if (findClosingDelimiter(text, i + mlen, ch, mlen)) |end| {
                        const next = switch (mlen) {
                            3 => outer.withBold().withItalic(),
                            2 => outer.withBold(),
                            else => outer.withItalic(),
                        };
                        try next.append(a, out);
                        try inlineText(a, palette, out, text[i + mlen .. end], next, options, depth + 1);
                        try outer.appendResetAndSelf(a, out);
                        i = end + mlen;
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched) {
                try out.appendSlice(a, text[i .. i + run]);
                i += run;
            }
            continue;
        }

        try out.append(a, ch);
        i += 1;
    }
}

pub fn event(a: std.mem.Allocator, syntax: *Syntax.Engine, kind: anytype, text: []const u8, expanded: bool, columns: u16, padding: u16, palette: *const Theme.Palette, expand_key: []const u8) !tui.Node {
    return eventWithOptions(a, syntax, kind, text, expanded, columns, padding, palette, expand_key, .{});
}

pub fn eventWithOptions(
    a: std.mem.Allocator,
    syntax: *Syntax.Engine,
    kind: anytype,
    text: []const u8,
    expanded: bool,
    columns: u16,
    padding: u16,
    palette: *const Theme.Palette,
    expand_key: []const u8,
    options: RenderOptions,
) !tui.Node {
    const width = @max(1, columns -| (2 * padding));
    const user_background = palette.color(.userMessageBg);
    switch (kind) {
        .user => {
            if (Skills.parseBlock(text)) |skill| {
                const background = palette.color(.customMessageBg);
                var children: std.ArrayList(tui.Node) = .empty;
                const title = if (expanded)
                    "[skill]"
                else
                    try std.fmt.allocPrint(a, "[skill] {s} ({s} to expand)", .{ try clean(a, skill.name), expand_key });
                try children.append(a, .{ .text = .{ .bytes = title, .style = .{ .bold = true } } });
                if (expanded) {
                    try children.append(a, .{ .text = .{ .bytes = try clean(a, skill.name), .style = .{ .bold = true } } });
                    try children.append(a, .{ .spacer = 1 });
                    try children.append(a, try render(a, syntax, palette, skill.content, width, null, options));
                }
                const invocation = tui.Node{ .box = .{
                    .background = background,
                    .padding = .{ .top = 1, .bottom = 1, .left = padding, .right = padding },
                    .children = children.items,
                } };
                const prompt = skill.user_message orelse return invocation;
                return .{ .stack = .{ .gap = 1, .children = try a.dupe(tui.Node, &.{
                    invocation,
                    try userMessage(a, syntax, palette, prompt, width, padding, user_background, options),
                }) } };
            }
            return userMessage(a, syntax, palette, text, width, padding, user_background, options);
        },
        .compacting => return palette.text(.muted, "Compacting context…"),
        else => return palette.text(.muted, try clean(a, text)),
    }
}

pub fn mouseRegion(a: std.mem.Allocator, key: u64, node: tui.Node) !tui.Node {
    const child = try a.create(tui.Node);
    child.* = node;
    return .{ .mouse_region = .{ .key = key, .child = child } };
}

pub fn assistantBlock(a: std.mem.Allocator, syntax: *Syntax.Engine, palette: *const Theme.Palette, text: []const u8, width: u16, kind: BlockKind) !tui.Node {
    return assistantBlockWithOptions(a, syntax, palette, text, width, kind, .{});
}

pub fn assistantBlockWithOptions(
    a: std.mem.Allocator,
    syntax: *Syntax.Engine,
    palette: *const Theme.Palette,
    text: []const u8,
    width: u16,
    kind: BlockKind,
    options: RenderOptions,
) !tui.Node {
    if (kind == .prose) return render(a, syntax, palette, text, width, null, options);
    var style = palette.style(.thinkingText);
    style.italic = true;
    return if (kind == .placeholder)
        .{ .text = .{ .bytes = text, .style = style } }
    else
        render(a, syntax, palette, text, width, style, options);
}

pub const Summary = union(enum) {
    compacted: ?u64,
    branch,
};

fn tokenCount(a: std.mem.Allocator, tokens: u64) ![]const u8 {
    var buffer: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{tokens}) catch unreachable;
    var result: std.Io.Writer.Allocating = .init(a);
    for (digits, 0..) |digit, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try result.writer.writeByte(',');
        try result.writer.writeByte(digit);
    }
    return result.toOwnedSlice();
}

pub fn summary(a: std.mem.Allocator, syntax: *Syntax.Engine, palette: *const Theme.Palette, kind: Summary, text: []const u8, columns: u16, padding: u16, expanded: bool, expand_key: []const u8) !tui.Node {
    return summaryWithOptions(a, syntax, palette, kind, text, columns, padding, expanded, expand_key, .{});
}

pub fn summaryWithOptions(
    a: std.mem.Allocator,
    syntax: *Syntax.Engine,
    palette: *const Theme.Palette,
    kind: Summary,
    text: []const u8,
    columns: u16,
    padding: u16,
    expanded: bool,
    expand_key: []const u8,
    options: RenderOptions,
) !tui.Node {
    const heading = switch (kind) {
        .branch => if (expanded) "Branch Summary" else "Branch summary",
        .compacted => |tokens| if (tokens) |count| try std.fmt.allocPrint(a, "Compacted from {s} tokens", .{try tokenCount(a, count)}) else "Context compacted",
    };
    const color = palette.style(.customMessageText);
    const body = if (expanded)
        try render(a, syntax, palette, try std.fmt.allocPrint(a, "**{s}**\n\n{s}", .{ heading, text }), @max(1, columns -| (2 * padding)), color, options)
    else collapsed: {
        var dim_buffer: [96]u8 = undefined;
        var body_buffer: [96]u8 = undefined;
        const bytes = try std.fmt.allocPrint(a, "{s} (\x1b[22;39m{s}{s}\x1b[22;39m{s} to expand)", .{
            heading, palette.style(.dim).sgr(&dim_buffer), expand_key, color.sgr(&body_buffer),
        });
        break :collapsed tui.Node{ .text = .{ .bytes = bytes, .style = color } };
    };
    return .{ .box = .{
        .background = palette.color(.customMessageBg),
        .padding = .{ .top = 1, .bottom = 1, .left = padding, .right = padding },
        .children = try a.dupe(tui.Node, &.{
            .{ .text = .{
                .bytes = if (kind == .branch) "[branch]" else "[compaction]",
                .style = .{ .bold = true, .foreground = palette.color(.customMessageLabel) },
            } },
            .{ .spacer = 1 },
            body,
        }),
    } };
}

fn userMessage(
    a: std.mem.Allocator,
    syntax: *Syntax.Engine,
    palette: *const Theme.Palette,
    text: []const u8,
    width: u16,
    padding: u16,
    color: ?tui.Color,
    options: RenderOptions,
) !tui.Node {
    return .{ .box = .{
        .background = color,
        .padding = .{ .top = 1, .bottom = 1, .left = padding, .right = padding },
        .children = try a.dupe(tui.Node, &.{try render(a, syntax, palette, text, width, null, options)}),
    } };
}
