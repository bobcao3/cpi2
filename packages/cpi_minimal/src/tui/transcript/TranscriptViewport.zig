//! Visible-bounded transcript viewport with O(log N) Fenwick height index
//! and a bounded LRU cache of prepared per-card widget subtrees.
const std = @import("std");
const kit = @import("kit");
const tui = kit.tui;
const Controller = @import("../../session.zig").Controller;
const QuietStartup = @import("../../config.zig").QuietStartup;
const ToolImages = @import("ToolImages.zig");
const TranscriptSelection = @import("TranscriptSelection.zig");
const FindInTranscript = @import("FindInTranscript.zig");
const Theme = @import("../style.zig").Theme;

const Self = @This();
const Allocator = std.mem.Allocator;
const Event = Controller.Event;

pub const cache_capacity = 64;

pub const LayoutKey = struct {
    columns: u16 = 0,
    output_padding: u16 = 0,
    expanded: bool = false,
    thinking: bool = true,
    hyperlinks: bool = false,
    images: ?ToolImages.Protocol = null,
    image_width: u16 = 0,
    cell_width: u16 = 0,
    cell_height: u16 = 0,
    theme_epoch: u64 = 0,
    quiet_startup: QuietStartup = .full,
    theme_initialized: bool = false,
};

pub const RowLocation = struct {
    slot: usize,
    offset: u64,
};

pub const Window = struct {
    nodes: []const tui.Node,
    local_top: usize,
    first_row: usize,
    row_count: usize,
};

pub const CardBuilder = struct {
    context: *anyopaque,
    isCacheable: *const fn (context: *anyopaque, slot: usize, event: Event) bool,
    buildHeader: *const fn (context: *anyopaque, a: Allocator) anyerror!?tui.Node,
    buildCard: *const fn (context: *anyopaque, a: Allocator, slot: usize, event: Event) anyerror!?tui.Node,
};

pub const HeightIndex = struct {
    heights: std.ArrayList(u32) = .empty,
    measured_epoch: std.ArrayList(u32) = .empty,
    bit: std.ArrayList(u64) = .empty,
    total_rows: u64 = 0,
    layout_epoch: u32 = 1,

    pub fn deinit(self: *HeightIndex, a: Allocator) void {
        self.heights.deinit(a);
        self.measured_epoch.deinit(a);
        self.bit.deinit(a);
        self.* = .{};
    }

    pub fn len(self: *const HeightIndex) usize {
        return self.heights.items.len;
    }

    pub fn estimateHeight(event: Event, columns: u16) u32 {
        const bytes = if (event.kind == .assistant) event.reply.bytes.len else event.text.len;
        const w: usize = @max(20, columns);
        return @intCast(std.math.clamp(2 + bytes / w, 2, 40));
    }

    pub fn ensureUnusedCapacity(self: *HeightIndex, a: Allocator, additional: usize) !void {
        try self.heights.ensureUnusedCapacity(a, additional);
        try self.measured_epoch.ensureUnusedCapacity(a, additional);
        const bit_needed = if (self.bit.items.len == 0 and additional > 0) additional + 1 else additional;
        try self.bit.ensureUnusedCapacity(a, bit_needed);
    }

    pub fn pushAssumeCapacity(self: *HeightIndex, height: u32, measured: bool) void {
        const n = self.heights.items.len;
        const pos = n + 1;
        if (self.bit.items.len == 0) self.bit.appendAssumeCapacity(0);
        var bucket: u64 = height;
        var child: usize = 1;
        const lowbit = pos & (~pos +% 1);
        while (child < lowbit) : (child <<= 1) {
            bucket += self.bit.items[pos - child];
        }
        self.heights.appendAssumeCapacity(height);
        self.measured_epoch.appendAssumeCapacity(if (measured) self.layout_epoch else 0);
        self.bit.appendAssumeCapacity(bucket);
        self.total_rows += height;
    }

    pub fn push(self: *HeightIndex, a: Allocator, height: u32, measured: bool) !void {
        try self.ensureUnusedCapacity(a, 1);
        self.pushAssumeCapacity(height, measured);
    }

    pub fn update(self: *HeightIndex, slot: usize, new_height: u32, mark_measured: bool) i64 {
        const old = self.heights.items[slot];
        if (mark_measured) self.measured_epoch.items[slot] = self.layout_epoch;
        if (old == new_height) return 0;
        self.heights.items[slot] = new_height;
        const delta: i64 = @as(i64, new_height) - @as(i64, old);
        self.total_rows = @intCast(@as(i64, @intCast(self.total_rows)) + delta);
        const n = self.heights.items.len;
        var i: usize = slot + 1;
        while (i <= n) : (i += i & (~i +% 1)) {
            self.bit.items[i] = @intCast(@as(i64, @intCast(self.bit.items[i])) + delta);
        }
        return delta;
    }

    pub fn prefixSum(self: *const HeightIndex, count: usize) u64 {
        var sum: u64 = 0;
        var i: usize = @min(count, self.heights.items.len);
        while (i > 0) : (i -= i & (~i +% 1)) {
            sum += self.bit.items[i];
        }
        return sum;
    }

    pub fn findAtRow(self: *const HeightIndex, row: u64) ?RowLocation {
        const n = self.heights.items.len;
        if (n == 0 or row >= self.total_rows) return null;
        var idx: usize = 0;
        var sum: u64 = 0;
        var step: usize = @as(usize, 1) << @intCast(std.math.log2_int(usize, n));
        while (step != 0) : (step >>= 1) {
            const next = idx + step;
            if (next <= n and sum + self.bit.items[next] <= row) {
                idx = next;
                sum += self.bit.items[next];
            }
        }
        if (idx >= n) return null;
        return .{ .slot = idx, .offset = row - sum };
    }

    pub fn removeAt(self: *HeightIndex, slot: usize) void {
        const n = self.heights.items.len;
        std.debug.assert(slot < n);
        if (slot == n - 1) {
            const removed = self.heights.pop().?;
            _ = self.measured_epoch.pop();
            _ = self.bit.pop();
            self.total_rows -= removed;
            if (self.heights.items.len == 0) self.bit.clearRetainingCapacity();
            return;
        }
        _ = self.heights.orderedRemove(slot);
        _ = self.measured_epoch.orderedRemove(slot);
        self.rebuildBit();
    }

    pub fn reset(self: *HeightIndex, a: Allocator, events: []const Event, columns: u16) !void {
        self.heights.clearRetainingCapacity();
        self.measured_epoch.clearRetainingCapacity();
        self.bit.clearRetainingCapacity();
        self.total_rows = 0;
        const n = events.len;
        if (n == 0) return;
        try self.heights.ensureTotalCapacity(a, n);
        try self.measured_epoch.ensureTotalCapacity(a, n);
        try self.bit.ensureTotalCapacity(a, n + 1);
        self.bit.appendAssumeCapacity(0);
        for (events) |event| {
            const est = estimateHeight(event, columns);
            self.heights.appendAssumeCapacity(est);
            self.measured_epoch.appendAssumeCapacity(0);
            self.bit.appendAssumeCapacity(0);
            self.total_rows += est;
        }
        self.rebuildBit();
    }

    fn rebuildBit(self: *HeightIndex) void {
        const n = self.heights.items.len;
        self.total_rows = 0;
        if (n == 0) {
            self.bit.clearRetainingCapacity();
            return;
        }
        self.bit.items.len = n + 1;
        @memset(self.bit.items, 0);
        for (1..n + 1) |i| {
            const h = self.heights.items[i - 1];
            self.total_rows += h;
            self.bit.items[i] += h;
            const parent = i + (i & (~i +% 1));
            if (parent <= n) self.bit.items[parent] += self.bit.items[i];
        }
    }

    pub fn invalidateSlot(self: *HeightIndex, slot: usize) void {
        if (slot < self.measured_epoch.items.len) self.measured_epoch.items[slot] = 0;
    }

    pub fn invalidateAll(self: *HeightIndex) void {
        self.layout_epoch +%= 1;
        if (self.layout_epoch == 0) {
            @memset(self.measured_epoch.items, 0);
            self.layout_epoch = 1;
        }
    }

    pub fn isMeasured(self: *const HeightIndex, slot: usize) bool {
        return slot < self.measured_epoch.items.len and self.measured_epoch.items[slot] == self.layout_epoch;
    }
};

const CacheEntry = struct {
    slot: ?usize = null,
    layout_epoch: u32 = 0,
    last_used: u64 = 0,
    arena: std.heap.ArenaAllocator = undefined,
    node: ?tui.Node = null,
    height: u32 = 0,
};

const CardCache = struct {
    entries: [cache_capacity]CacheEntry = @splat(.{}),
    initialized: bool = false,
    clock: u64 = 0,

    fn ensureInit(self: *CardCache, a: Allocator) void {
        if (self.initialized) return;
        for (&self.entries) |*entry| entry.arena = .init(a);
        self.initialized = true;
    }

    fn deinit(self: *CardCache) void {
        if (!self.initialized) return;
        for (&self.entries) |*entry| {
            entry.arena.deinit();
            entry.* = .{};
        }
        self.initialized = false;
        self.clock = 0;
    }

    fn get(self: *CardCache, slot: usize, layout_epoch: u32) ?*CacheEntry {
        if (!self.initialized) return null;
        for (&self.entries) |*entry| {
            if (entry.slot == slot and entry.layout_epoch == layout_epoch) {
                self.clock +%= 1;
                entry.last_used = self.clock;
                return entry;
            }
        }
        return null;
    }

    fn reserveSlot(self: *CardCache, a: Allocator, slot: usize) *CacheEntry {
        self.ensureInit(a);
        var victim: *CacheEntry = &self.entries[0];
        for (&self.entries) |*entry| {
            if (entry.slot == slot) {
                victim = entry;
                break;
            }
            if (entry.slot == null) {
                victim = entry;
                break;
            }
            if (entry.last_used < victim.last_used) victim = entry;
        }
        _ = victim.arena.reset(.free_all);
        victim.slot = null;
        victim.node = null;
        victim.height = 0;
        victim.layout_epoch = 0;
        return victim;
    }

    fn commit(self: *CardCache, entry: *CacheEntry, slot: usize, layout_epoch: u32, node: ?tui.Node, height: u32) void {
        self.clock +%= 1;
        entry.slot = slot;
        entry.layout_epoch = layout_epoch;
        entry.last_used = self.clock;
        entry.node = node;
        entry.height = height;
    }

    fn invalidateSlot(self: *CardCache, slot: usize) void {
        if (!self.initialized) return;
        for (&self.entries) |*entry| {
            if (entry.slot == slot) {
                _ = entry.arena.reset(.free_all);
                entry.slot = null;
                entry.node = null;
                entry.height = 0;
                entry.layout_epoch = 0;
            }
        }
    }

    fn invalidateFrom(self: *CardCache, min_slot: usize) void {
        if (!self.initialized) return;
        for (&self.entries) |*entry| {
            if (entry.slot) |slot| {
                if (slot >= min_slot) {
                    _ = entry.arena.reset(.free_all);
                    entry.slot = null;
                    entry.node = null;
                    entry.height = 0;
                    entry.layout_epoch = 0;
                }
            }
        }
    }

    fn clear(self: *CardCache) void {
        if (!self.initialized) return;
        for (&self.entries) |*entry| {
            _ = entry.arena.reset(.free_all);
            entry.slot = null;
            entry.node = null;
            entry.height = 0;
            entry.layout_epoch = 0;
        }
    }
};

layout_key: LayoutKey = .{},
index: HeightIndex = .{},
cache: CardCache = .{},
header_height: u32 = 0,
header_measured_epoch: u32 = 0,

follow_end: bool = true,
suppress_follow_at_end: bool = false,
anchor_in_header: bool = true,
anchor_slot: usize = 0,
anchor_offset: u32 = 0,
pending_delta: i64 = 0,
pending_jump_row: ?u64 = null,
pending_jump_slot: ?usize = null,

top: usize = 0,
content_rows: usize = 0,
viewport_rows: u32 = 0,
window_first_row: usize = 0,
window_row_count: usize = 0,

pub fn deinit(self: *Self, a: Allocator) void {
    self.cache.deinit();
    self.index.deinit(a);
    self.* = .{};
}

pub fn resetScroll(self: *Self) void {
    self.follow_end = true;
    self.suppress_follow_at_end = false;
    self.anchor_in_header = true;
    self.anchor_slot = 0;
    self.anchor_offset = 0;
    self.pending_delta = 0;
    self.pending_jump_row = null;
    self.pending_jump_slot = null;
    self.top = 0;
    self.content_rows = 0;
    self.viewport_rows = 0;
    self.window_first_row = 0;
    self.window_row_count = 0;
}

pub fn reset(self: *Self, a: Allocator, events: []const Event, columns: u16) !void {
    self.cache.clear();
    self.header_measured_epoch = 0;
    self.header_height = 0;
    self.resetScroll();
    try self.index.reset(a, events, columns);
}

pub fn setLayoutKey(self: *Self, key: LayoutKey) void {
    if (std.meta.eql(self.layout_key, key)) return;
    self.layout_key = key;
    self.invalidateAll();
}

pub fn invalidateAll(self: *Self) void {
    self.cache.clear();
    self.index.invalidateAll();
    self.header_measured_epoch = 0;
}

pub fn invalidateSlot(self: *Self, slot: usize) void {
    self.cache.invalidateSlot(slot);
    self.index.invalidateSlot(slot);
}

pub fn ensureUnusedCapacity(self: *Self, a: Allocator, additional: usize) !void {
    try self.index.ensureUnusedCapacity(a, additional);
}

pub fn onAppendAssumeCapacity(self: *Self, event: Event) void {
    const est = HeightIndex.estimateHeight(event, self.layout_key.columns);
    self.index.pushAssumeCapacity(est, false);
}

pub fn onRemove(self: *Self, slot: usize) void {
    self.index.removeAt(slot);
    self.cache.invalidateFrom(slot);
    if (!self.anchor_in_header) {
        if (self.anchor_slot > slot) {
            self.anchor_slot -= 1;
        } else if (self.anchor_slot == slot) {
            self.anchor_offset = 0;
            if (self.index.len() == 0) {
                self.anchor_in_header = true;
                self.anchor_slot = 0;
            } else if (self.anchor_slot >= self.index.len()) {
                self.anchor_slot = self.index.len() - 1;
            }
        }
    }
    if (self.pending_jump_slot) |target| {
        if (target > slot) {
            self.pending_jump_slot = target - 1;
        } else if (target == slot) {
            self.pending_jump_slot = if (self.index.len() == 0) null else @min(target, self.index.len() - 1);
        }
    }
}

pub fn updateEstimate(self: *Self, slot: usize, event: Event) void {
    if (slot >= self.index.len()) return;
    if (self.index.isMeasured(slot)) return;
    const est = HeightIndex.estimateHeight(event, self.layout_key.columns);
    _ = self.index.update(slot, est, false);
}

pub fn totalRows(self: *const Self) u64 {
    return self.header_height + self.index.total_rows;
}

pub fn slotStartRow(self: *const Self, slot: usize) u64 {
    return self.header_height + self.index.prefixSum(slot);
}

pub fn scrollBy(self: *Self, rows: i64) void {
    self.pending_jump_row = null;
    self.pending_jump_slot = null;
    self.pending_delta += rows;
}

pub fn jumpToRow(self: *Self, row: u64) void {
    self.follow_end = false;
    self.suppress_follow_at_end = false;
    self.pending_delta = 0;
    self.pending_jump_slot = null;
    self.pending_jump_row = row;
}

pub fn jumpToSlot(self: *Self, slot: usize) void {
    self.follow_end = false;
    self.suppress_follow_at_end = false;
    self.pending_delta = 0;
    self.pending_jump_row = null;
    self.pending_jump_slot = slot;
}

pub fn scrollHome(self: *Self) void {
    self.follow_end = false;
    self.suppress_follow_at_end = false;
    self.anchor_in_header = true;
    self.anchor_slot = 0;
    self.anchor_offset = 0;
    self.pending_delta = 0;
    self.pending_jump_row = null;
    self.pending_jump_slot = null;
}

pub fn followEnd(self: *Self) void {
    self.follow_end = true;
    self.suppress_follow_at_end = false;
    self.pending_delta = 0;
    self.pending_jump_row = null;
    self.pending_jump_slot = null;
}

pub fn previousPromptSlot(self: *const Self, events: []const Event) ?usize {
    if (events.len == 0 or self.top <= self.header_height) return null;
    const row_in_events = self.top - self.header_height;
    const loc = self.index.findAtRow(row_in_events) orelse {
        var i = events.len;
        while (i > 0) {
            i -= 1;
            if (events[i].kind == .user) return i;
        }
        return null;
    };
    var i = loc.slot;
    while (i > 0) {
        i -= 1;
        if (events[i].kind == .user) return i;
    }
    return null;
}

pub fn nextPromptSlot(self: *const Self, events: []const Event) ?usize {
    if (events.len == 0) return null;
    const start: usize = if (self.top < self.header_height)
        0
    else if (self.index.findAtRow(self.top - self.header_height)) |loc|
        loc.slot + 1
    else
        return null;
    var i = start;
    while (i < events.len) : (i += 1) {
        if (events[i].kind == .user) return i;
    }
    return null;
}

fn measureNodeHeight(measure_arena: *std.heap.ArenaAllocator, node: tui.Node, columns: u16, options: tui.layout.Options) !u32 {
    _ = measure_arena.reset(.retain_capacity);
    const lay: tui.layout.Layout = .{ .arena = measure_arena.allocator(), .options = options };
    const prepared = try lay.prepare(node, columns, null);
    return prepared.height;
}

fn shiftSelection(selection: *TranscriptSelection, boundary: u64, delta: i64) void {
    if (delta == 0) return;
    if (selection.anchor) |*pt| shiftPoint(pt, boundary, delta);
    if (selection.focus) |*pt| shiftPoint(pt, boundary, delta);
    if (selection.initial) |*range| {
        shiftPoint(&range.start, boundary, delta);
        shiftPoint(&range.end, boundary, delta);
    }
    if (selection.last_click) |*click| {
        if (click.row >= boundary) {
            click.row = @intCast(@max(0, @as(i64, click.row) + delta));
        }
    }
}

fn shiftPoint(pt: *tui.Selection.Point, boundary: u64, delta: i64) void {
    if (pt.row >= boundary) {
        pt.row = @intCast(@max(0, @as(i64, pt.row) + delta));
    }
}

pub fn resolve(
    self: *Self,
    gpa: Allocator,
    frame_arena: Allocator,
    builder: CardBuilder,
    events: []const Event,
    columns: u16,
    viewport_rows: u32,
    layout_options: tui.layout.Options,
    selection: ?*TranscriptSelection,
) !Window {
    std.debug.assert(self.index.len() == events.len);
    const safe_columns = @max(1, columns);
    const safe_viewport = @max(1, viewport_rows);

    var measure_arena = std.heap.ArenaAllocator.init(gpa);
    defer measure_arena.deinit();

    // Measure startup header once per layout epoch.
    const header_node = try builder.buildHeader(builder.context, frame_arena);
    if (self.header_measured_epoch != self.index.layout_epoch) {
        const old_header = self.header_height;
        const new_header: u32 = if (header_node) |node|
            try measureNodeHeight(&measure_arena, node, safe_columns, layout_options)
        else
            0;
        self.header_height = new_header;
        self.header_measured_epoch = self.index.layout_epoch;
        if (new_header != old_header) {
            if (selection) |sel| shiftSelection(sel, old_header, @as(i64, new_header) - @as(i64, old_header));
        }
    }

    const CardResult = struct { node: ?tui.Node, height: u32 };
    const Helper = struct {
        vp: *Self,
        gpa: Allocator,
        frame_arena: Allocator,
        builder: CardBuilder,
        events: []const Event,
        columns: u16,
        layout_options: tui.layout.Options,
        measure_arena: *std.heap.ArenaAllocator,
        selection: ?*TranscriptSelection,

        fn ensureCard(h: @This(), slot: usize) !CardResult {
            const event = h.events[slot];
            const cacheable = h.builder.isCacheable(h.builder.context, slot, event);
            if (cacheable) {
                if (h.vp.cache.get(slot, h.vp.index.layout_epoch)) |cached| {
                    if (!h.vp.index.isMeasured(slot)) {
                        const old = h.vp.index.heights.items[slot];
                        const card_end = h.vp.slotStartRow(slot) + old;
                        const delta = h.vp.index.update(slot, cached.height, true);
                        if (h.selection) |sel| shiftSelection(sel, card_end, delta);
                    }
                    return .{ .node = cached.node, .height = cached.height };
                }
                const entry = h.vp.cache.reserveSlot(h.gpa, slot);
                const node = try h.builder.buildCard(h.builder.context, entry.arena.allocator(), slot, event);
                const height: u32 = if (node) |n|
                    try measureNodeHeight(h.measure_arena, n, h.columns, h.layout_options)
                else
                    0;
                h.vp.cache.commit(entry, slot, h.vp.index.layout_epoch, node, height);
                const old = h.vp.index.heights.items[slot];
                const card_end = h.vp.slotStartRow(slot) + old;
                const delta = h.vp.index.update(slot, height, true);
                if (h.selection) |sel| shiftSelection(sel, card_end, delta);
                return .{ .node = node, .height = height };
            }
            const node = try h.builder.buildCard(h.builder.context, h.frame_arena, slot, event);
            const height: u32 = if (node) |n|
                try measureNodeHeight(h.measure_arena, n, h.columns, h.layout_options)
            else
                0;
            const old = h.vp.index.heights.items[slot];
            const card_end = h.vp.slotStartRow(slot) + old;
            const delta = h.vp.index.update(slot, height, true);
            if (h.selection) |sel| shiftSelection(sel, card_end, delta);
            return .{ .node = node, .height = height };
        }
    };

    const helper: Helper = .{
        .vp = self,
        .gpa = gpa,
        .frame_arena = frame_arena,
        .builder = builder,
        .events = events,
        .columns = safe_columns,
        .layout_options = layout_options,
        .measure_arena = &measure_arena,
        .selection = selection,
    };

    // Apply pending explicit jumps first.
    if (self.pending_jump_slot) |raw_target| {
        self.pending_jump_slot = null;
        if (events.len == 0) {
            self.anchor_in_header = true;
            self.anchor_slot = 0;
            self.anchor_offset = 0;
        } else {
            self.anchor_in_header = false;
            self.anchor_slot = @min(raw_target, events.len - 1);
            self.anchor_offset = 0;
        }
    } else if (self.pending_jump_row) |target_row| {
        self.pending_jump_row = null;
        const est_last = self.totalRows() -| safe_viewport;
        if (target_row >= est_last and !self.suppress_follow_at_end) {
            self.follow_end = true;
        } else {
            self.setAnchorFromRow(target_row, events.len);
        }
    }

    // Apply pending relative scroll delta using exact measured heights.
    if (self.pending_delta != 0) {
        const delta = self.pending_delta;
        self.pending_delta = 0;
        self.suppress_follow_at_end = false;
        if (self.follow_end) {
            if (delta < 0) {
                const cur_top = self.totalRows() -| safe_viewport;
                self.setAnchorFromRow(cur_top, events.len);
                self.follow_end = false;
                try self.stepAnchor(&helper, delta, events.len);
            }
        } else {
            try self.stepAnchor(&helper, delta, events.len);
        }
    }

    // Build window nodes.
    var nodes: std.ArrayList(tui.Node) = .empty;
    var first_row: usize = 0;
    var row_count: usize = 0;

    if (self.follow_end) {
        var accumulated: u64 = 0;
        var slot = events.len;
        while (slot > 0 and accumulated < safe_viewport) {
            slot -= 1;
            const card = try helper.ensureCard(slot);
            if (card.node) |n| try nodes.append(frame_arena, n);
            accumulated += card.height;
        }
        var include_header = false;
        if (accumulated < safe_viewport and header_node != null and self.header_height > 0) {
            include_header = true;
            accumulated += self.header_height;
        }
        if (include_header) try nodes.append(frame_arena, header_node.?);
        std.mem.reverse(tui.Node, nodes.items);
        const total = self.totalRows();
        const last_top = total -| safe_viewport;
        self.content_rows = @intCast(total);
        self.viewport_rows = safe_viewport;
        self.top = @intCast(last_top);
        first_row = @intCast(total -| accumulated);
        row_count = @intCast(accumulated);
        self.setAnchorFromRow(last_top, events.len);
    } else {
        // Clamp anchor against current transcript bounds.
        if (!self.anchor_in_header and events.len == 0) {
            self.anchor_in_header = true;
            self.anchor_slot = 0;
            self.anchor_offset = 0;
        } else if (!self.anchor_in_header and self.anchor_slot >= events.len) {
            self.anchor_slot = events.len - 1;
            self.anchor_offset = 0;
        }

        var anchor_height: u32 = self.header_height;
        if (!self.anchor_in_header) {
            anchor_height = (try helper.ensureCard(self.anchor_slot)).height;
        }
        if (anchor_height == 0) {
            self.anchor_offset = 0;
        } else if (self.anchor_offset >= anchor_height) {
            self.anchor_offset = anchor_height - 1;
        }

        const anchor_start: u64 = if (self.anchor_in_header) 0 else self.slotStartRow(self.anchor_slot);
        var covered: u64 = 0;
        const needed: u64 = @as(u64, self.anchor_offset) + safe_viewport;

        if (self.anchor_in_header) {
            if (header_node) |n| try nodes.append(frame_arena, n);
            covered += self.header_height;
        }
        var next_slot: usize = if (self.anchor_in_header) 0 else self.anchor_slot;
        while (next_slot < events.len and covered < needed) : (next_slot += 1) {
            const card = try helper.ensureCard(next_slot);
            if (card.node) |n| try nodes.append(frame_arena, n);
            covered += card.height;
        }

        var desired_top: u64 = anchor_start + self.anchor_offset;
        var win_start: u64 = anchor_start;
        // Pull earlier cards in if we reached the bottom with slack below.
        if (covered < needed) {
            const total = self.totalRows();
            const last_top = total -| safe_viewport;
            if (desired_top > last_top) desired_top = last_top;
            var back_nodes: std.ArrayList(tui.Node) = .empty;
            if (!self.anchor_in_header) {
                var back = self.anchor_slot;
                while (back > 0 and win_start > desired_top) {
                    back -= 1;
                    const card = try helper.ensureCard(back);
                    if (card.node) |n| try back_nodes.append(frame_arena, n);
                    win_start -|= card.height;
                    covered += card.height;
                }
                if (win_start > desired_top and header_node != null and self.header_height > 0) {
                    try back_nodes.append(frame_arena, header_node.?);
                    win_start = 0;
                    covered += self.header_height;
                }
            }
            if (back_nodes.items.len != 0) {
                std.mem.reverse(tui.Node, back_nodes.items);
                var combined: std.ArrayList(tui.Node) = .empty;
                try combined.ensureTotalCapacity(frame_arena, back_nodes.items.len + nodes.items.len);
                combined.appendSliceAssumeCapacity(back_nodes.items);
                combined.appendSliceAssumeCapacity(nodes.items);
                nodes = combined;
            }
        }

        const total = self.totalRows();
        const last_top = total -| safe_viewport;
        if (desired_top > last_top) desired_top = last_top;
        if (desired_top < win_start) desired_top = win_start;
        if (desired_top < last_top) self.suppress_follow_at_end = false;
        self.follow_end = desired_top >= last_top and !self.suppress_follow_at_end;
        self.content_rows = @intCast(total);
        self.viewport_rows = safe_viewport;
        self.top = @intCast(desired_top);
        first_row = @intCast(win_start);
        row_count = @intCast(covered);
        self.setAnchorFromRow(desired_top, events.len);
    }

    self.window_first_row = first_row;
    self.window_row_count = row_count;
    return .{
        .nodes = nodes.items,
        .local_top = self.top -| first_row,
        .first_row = first_row,
        .row_count = row_count,
    };
}

fn setAnchorFromRow(self: *Self, row: u64, event_count: usize) void {
    if (event_count == 0 or row < self.header_height) {
        self.anchor_in_header = true;
        self.anchor_slot = 0;
        self.anchor_offset = @intCast(@min(row, self.header_height));
        return;
    }
    const event_row = row - self.header_height;
    if (self.index.findAtRow(event_row)) |loc| {
        self.anchor_in_header = false;
        self.anchor_slot = loc.slot;
        self.anchor_offset = @intCast(loc.offset);
    } else {
        self.anchor_in_header = false;
        self.anchor_slot = event_count - 1;
        const last_h = self.index.heights.items[event_count - 1];
        self.anchor_offset = last_h -| 1;
    }
}

fn stepAnchor(self: *Self, helper: anytype, delta: i64, event_count: usize) !void {
    if (delta == 0) return;
    if (delta < 0) {
        var remaining: u64 = @intCast(-delta);
        if (self.anchor_offset >= remaining) {
            self.anchor_offset -= @intCast(remaining);
            return;
        }
        remaining -= self.anchor_offset;
        self.anchor_offset = 0;
        while (remaining > 0) {
            if (self.anchor_in_header) return;
            if (self.anchor_slot == 0) {
                if (self.header_height == 0) return;
                self.anchor_in_header = true;
                if (self.header_height >= remaining) {
                    self.anchor_offset = self.header_height - @as(u32, @intCast(remaining));
                    return;
                }
                self.anchor_offset = 0;
                return;
            }
            self.anchor_slot -= 1;
            const h = (try helper.ensureCard(self.anchor_slot)).height;
            if (h >= remaining) {
                self.anchor_offset = h - @as(u32, @intCast(remaining));
                return;
            }
            remaining -= h;
        }
    } else {
        var remaining: u64 = @intCast(delta);
        while (remaining > 0) {
            if (self.anchor_in_header) {
                const avail = self.header_height -| self.anchor_offset;
                if (avail > remaining) {
                    self.anchor_offset += @intCast(remaining);
                    return;
                }
                if (event_count == 0) {
                    self.anchor_offset = self.header_height -| 1;
                    return;
                }
                remaining -= avail;
                self.anchor_in_header = false;
                self.anchor_slot = 0;
                self.anchor_offset = 0;
                continue;
            }
            if (self.anchor_slot >= event_count) return;
            const h = (try helper.ensureCard(self.anchor_slot)).height;
            const avail = h -| self.anchor_offset;
            if (avail > remaining) {
                self.anchor_offset += @intCast(remaining);
                return;
            }
            if (self.anchor_slot + 1 >= event_count) {
                self.anchor_offset = h -| 1;
                return;
            }
            remaining -= avail;
            self.anchor_slot += 1;
            self.anchor_offset = 0;
        }
    }
}

/// Overlay component that paints search match highlights, the jump-to-latest
/// button, and the auto-hiding scrollbar directly onto the viewport buffer.
pub const Decorations = struct {
    width: u16,
    height: u32,
    top: usize,
    content_rows: usize,
    follow_end: bool,
    show_scrollbar: bool,
    scrollbar_active: bool,
    track_color: ?tui.Color,
    thumb_color: ?tui.Color,
    follow_label: []const u8,
    follow_style: tui.Style,
    follow_bounds: *?tui.Buffer.Rect,
    search: ?*FindInTranscript,
    search_matching: tui.Style,
    search_current: tui.Style,

    pub fn measure(self: *const Decorations, _: u16) u32 {
        return self.height;
    }

    pub fn paint(self: *const Decorations, surface: *tui.Component.Surface) tui.layout.Error!void {
        const buffer = surface.buffer;
        const clip = surface.clip;
        const has_rail = self.show_scrollbar and self.content_rows > self.height;
        const right_edge: u32 = if (has_rail)
            @min(@as(u32, clip.x) + clip.width, @as(u32, surface.x) + self.width -| 1)
        else
            @as(u32, clip.x) + clip.width;

        // 1. Search match highlights for visible rows only.
        if (self.search) |search| {
            if (search.index.selected) |current| {
                const top_u32: u32 = @intCast(@min(self.top, std.math.maxInt(u32)));
                const bottom: i64 = @as(i64, clip.y) + clip.height;
                var ordinary: [96]u8 = undefined;
                var selected_buf: [96]u8 = undefined;
                const match_sgr = self.search_matching.sgr(&ordinary);
                const current_sgr = self.search_current.sgr(&selected_buf);
                var idx = search.index.lowerBound(top_u32, true);
                while (idx < search.index.count()) : (idx += 1) {
                    const segments = search.index.match(idx);
                    const base_y = surface.y - @as(i64, @intCast(self.top));
                    if (base_y + segments[0].row >= bottom) break;
                    for (segments) |seg| {
                        const screen_row = base_y + seg.row;
                        if (screen_row < clip.y or screen_row >= bottom) continue;
                        const row: u32 = @intCast(screen_row);
                        if (buffer.imageRow(row)) continue;
                        const first = @max(clip.x, surface.x + seg.first);
                        const end = @min(right_edge, surface.x + seg.end);
                        if (first < end) {
                            try buffer.highlightSearch(row, first, end, if (idx == current) current_sgr else match_sgr);
                        }
                    }
                }
            }
        }

        // 2. Jump-to-latest button.
        self.follow_bounds.* = null;
        if (!self.follow_end and clip.height > 0 and clip.width > 0) {
            const row = clip.y + clip.height - 1;
            if (!buffer.imageRow(row)) {
                const label = tui.layout.clipColumns(self.follow_label, clip.width);
                const label_w: u16 = @intCast(kit.terminal.span_display_width.measure(label));
                const col: u16 = clip.x + (clip.width - label_w) / 2;
                const text = tui.layout.clipColumns(label, @intCast(right_edge -| col));
                const text_w: u16 = @intCast(kit.terminal.span_display_width.measure(text));
                if (text_w != 0) {
                    var sgr_buf: [96]u8 = undefined;
                    const style_idx = try buffer.style(self.follow_style.sgr(&sgr_buf));
                    var x: u16 = col;
                    var offset: usize = 0;
                    while (offset < text.len) {
                        var iter = kit.unicode.grapheme.Iterator.init(text[offset..]) catch break;
                        const g = iter.next() orelse break;
                        offset += g.bytes.len;
                        if (g.width == 0) continue;
                        if (x + g.width > right_edge) break;
                        try buffer.put(x, row, g.bytes, @intCast(g.width), style_idx, 0);
                        x +|= g.width;
                    }
                    self.follow_bounds.* = .{ .x = col, .y = row, .width = text_w, .height = 1 };
                }
            }
        }

        // 3. Auto-hiding scrollbar.
        if (has_rail and self.width > 0) {
            if (tui.ScrollBar.Geometry.init(self.height, @intCast(self.content_rows), @intCast(self.top))) |geometry| {
                const bar_x = surface.x + self.width - 1;
                const Rendition = kit.terminal.vt_escape.Rendition;
                for (0..self.height) |r| {
                    const cell_y = surface.y + @as(i64, @intCast(r));
                    if (cell_y < 0 or !clip.contains(bar_x, @intCast(cell_y))) continue;
                    const dst: u32 = @intCast(cell_y);
                    const thumb = geometry.containsThumb(@intCast(r));
                    const glyph = if (thumb) (if (self.scrollbar_active) "█" else "┃") else "│";
                    var rendition: Rendition = .{};
                    var sgr_buf: [96]u8 = undefined;
                    const fg_style: tui.Style = .{ .foreground = if (thumb) self.thumb_color else self.track_color };
                    const sgr = fg_style.sgr(&sgr_buf);
                    if (sgr.len != 0) rendition.apply(sgr, .{});
                    buffer.inheritBackground(&rendition, buffer.cell(bar_x, dst).style);
                    try buffer.put(bar_x, dst, glyph, 1, try buffer.styleOf(rendition), 0);
                }
            }
        }
    }
};
