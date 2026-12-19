//! Refresh public catalog snapshots without importing account membership.
const std = @import("std");
const registry = @import("root.zig");
const providers = @import("providers.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Self = @This();

pub const Policy = struct {
    fresh_for: Io.Duration,
    retry_after: Io.Duration,
    parallelism: usize,
};

pub const Notification = struct {
    context: *anyopaque = undefined,
    notify: *const fn (*anyopaque) void = undefined,
};

pub const Target = struct {
    provider_id: []const u8,
};

a: Allocator,
io: Io,
wake: Notification,
policy: Policy,
entries: []Entry = &.{},

const Entry = struct {
    id: []const u8,
    due: ?Io.Timestamp = null,
    pending: ?*Job = null,
    last_failure: ?anyerror = null,

    fn deinit(self: Entry, a: Allocator, io: Io) void {
        if (self.pending) |job| job.destroy(a, io);
        a.free(self.id);
    }
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    warnings: @import("JobWarnings.zig") = undefined,
    future: Io.Future(void) = undefined,
    done: Io.Event = .unset,
    provider: ?registry.Provider = null,
    failure: ?anyerror = null,

    fn start(self: *Self, id: []const u8) !*Job {
        const job = try self.a.create(Job);
        errdefer self.a.destroy(job);
        job.* = .{ .arena = .init(self.a) };
        const a = job.arena.allocator();
        errdefer job.arena.deinit();
        job.warnings = .{ .a = a };
        job.future = try self.io.concurrent(run, .{ job, self.io, try a.dupe(u8, id), self.wake });
        return job;
    }

    fn run(self: *Job, io: Io, id: []const u8, wake: Notification) void {
        defer wake.notify(wake.context);
        defer self.done.set(io);
        self.provider = providers.fetch(self.arena.allocator(), io, id, .{}, self.warnings.sink()) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn destroy(self: *Job, a: Allocator, io: Io) void {
        self.future.cancel(io);
        self.arena.deinit();
        a.destroy(self);
    }
};

pub fn deinit(self: *Self) void {
    for (self.entries) |entry| entry.deinit(self.a, self.io);
    self.a.free(self.entries);
    self.entries = &.{};
}

pub fn reconcile(self: *Self, targets: []const Target) !void {
    var next: std.ArrayList(Entry) = .empty;
    errdefer {
        for (next.items) |entry| self.a.free(entry.id);
        next.deinit(self.a);
    }
    outer: for (targets) |target| {
        const id = target.provider_id;
        if (!providers.hasPublicCatalog(id)) continue;
        for (next.items) |entry| if (std.mem.eql(u8, entry.id, id)) continue :outer;
        try next.ensureUnusedCapacity(self.a, 1);
        next.appendAssumeCapacity(.{ .id = try self.a.dupe(u8, id) });
    }
    const entries = try next.toOwnedSlice(self.a);
    for (entries) |*entry| {
        for (self.entries) |*old| {
            if (!std.mem.eql(u8, old.id, entry.id)) continue;
            entry.pending = old.pending;
            entry.due = old.due;
            entry.last_failure = old.last_failure;
            old.pending = null;
            break;
        }
    }
    self.deinit();
    self.entries = entries;
}

/// Request an immediate fetch on the next advance, including for targets that
/// are still fresh.
pub fn trigger(self: *Self) void {
    for (self.entries) |*entry| {
        if (entry.pending) |job| {
            job.destroy(self.a, self.io);
            entry.pending = null;
        }
        entry.due = null;
        entry.last_failure = null;
    }
}

pub const Update = struct { changed: bool = false, failures: usize = 0, deadline: ?Io.Timestamp = null };

/// Apply completed fetches to `catalog` and schedule due work. All registry
/// mutation happens on the caller's thread.
pub fn advance(self: *Self, catalog: *registry.Registry, warnings: registry.SizeSink) Update {
    const now = Io.Timestamp.now(self.io, .awake);
    var update: Update = .{};
    var running: usize = 0;
    for (self.entries) |*entry| {
        const job = entry.pending orelse continue;
        if (!job.done.isSet()) {
            running += 1;
            continue;
        }
        job.future.await(self.io);
        job.warnings.deliver(warnings);
        entry.pending = null;
        if (job.failure) |err| {
            entry.last_failure = err;
            update.failures += 1;
            entry.due = now.addDuration(self.policy.retry_after);
        } else if (job.provider) |fetched| {
            if (apply(self.a, catalog, fetched, warnings)) |changed| {
                entry.last_failure = null;
                update.changed = update.changed or changed;
                entry.due = now.addDuration(self.policy.fresh_for);
            } else |err| {
                entry.last_failure = err;
                update.failures += 1;
                entry.due = now.addDuration(self.policy.retry_after);
            }
        }
        job.destroy(self.a, self.io);
    }
    while (running < @max(1, self.policy.parallelism)) {
        const index = self.nextDue() orelse break;
        const entry = &self.entries[index];
        if (entry.due) |due| {
            if (now.compare(.lt, due)) {
                update.deadline = due;
                break;
            }
        }
        entry.pending = Job.start(self, entry.id) catch |err| {
            entry.last_failure = err;
            entry.due = now.addDuration(self.policy.retry_after);
            update.failures += 1;
            update.deadline = entry.due;
            break;
        };
        running += 1;
    }
    return update;
}

fn nextDue(self: *const Self) ?usize {
    var best: ?usize = null;
    for (self.entries, 0..) |entry, index| {
        if (entry.pending != null) continue;
        const due = entry.due orelse return index;
        if (best == null or due.compare(.lt, self.entries[best.?].due.?)) best = index;
    }
    return best;
}

fn apply(parent: Allocator, catalog: *registry.Registry, fetched: registry.Provider, warnings: registry.SizeSink) !bool {
    var scratch: std.heap.ArenaAllocator = .init(parent);
    defer scratch.deinit();
    const a = scratch.allocator();
    var merged = fetched;
    if (catalog.findBase(fetched.id)) |existing| {
        merged.name = existing.name;
        merged.base_url = existing.base_url;
        merged.api_key_env = existing.api_key_env;
        if (merged.source_url == null) merged.source_url = existing.source_url;
        // Polling the same content must not publish a new snapshot for its timestamp.
        merged.retrieved_at = existing.retrieved_at;
        const models = try a.alloc(registry.Model, fetched.models.len);
        for (fetched.models, models) |model, *out| {
            out.* = model;
            const prior = existing.find(model.id) orelse continue;
            if (out.name.len == 0 or std.mem.eql(u8, out.name, out.id)) out.name = prior.name;
            if (out.transports.len == 0) out.transports = prior.transports;
            if (out.reasoning_efforts.len == 0) out.reasoning_efforts = prior.reasoning_efforts;
            if (out.context_window == null) out.context_window = prior.context_window;
            if (out.max_output_tokens == null) out.max_output_tokens = prior.max_output_tokens;
            if (out.image_resize == null) out.image_resize = prior.image_resize;
            if (out.source_url == null) out.source_url = prior.source_url;
            if (out.pricing.input == null) out.pricing.input = prior.pricing.input;
            if (out.pricing.output == null) out.pricing.output = prior.pricing.output;
            if (out.pricing.cache_read == null) out.pricing.cache_read = prior.pricing.cache_read;
            if (out.pricing.cache_write == null) out.pricing.cache_write = prior.pricing.cache_write;
        }
        merged.models = models;
    }
    return catalog.replaceBaseProviderObserved(merged, warnings);
}
