//! Refresh public catalog snapshots without importing account membership.
//!
//! The registry owns the merge: a fetched provider replaces public provider
//! route and listing data, and retains user documents or harness injections.
//! This module only schedules fetches and applies completed results on the
//! caller's thread.

const std = @import("std");
const registry = @import("root.zig");
const providers = @import("providers.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Self = @This();

pub const Policy = struct {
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
    // No deadline after success; trigger or a new target schedules another fetch.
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
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const fetched = providers.fetch(scratch.allocator(), io, id, .{}, self.warnings.sink()) catch |err| {
            self.failure = err;
            return;
        };
        const ownership = @import("ownership.zig");
        const owned = ownership.provider(self.arena.allocator(), fetched) catch |err| {
            self.failure = err;
            return;
        };
        ownership.checkRetainedProvider(owned, self.warnings.sink());
        ownership.checkRetainedArena("retained provider catalog arena bytes", self.arena.queryCapacity(), owned.models.len, self.warnings.sink());
        self.provider = owned;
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
    const now = Io.Timestamp.now(self.io, .awake);
    outer: for (targets) |target| {
        const id = target.provider_id;
        if (!providers.hasPublicCatalog(id)) continue;
        for (next.items) |entry| if (std.mem.eql(u8, entry.id, id)) continue :outer;
        try next.ensureUnusedCapacity(self.a, 1);
        next.appendAssumeCapacity(.{ .id = try self.a.dupe(u8, id), .due = now });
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

/// Request a fetch on the next advance, including for already loaded catalogs.
pub fn trigger(self: *Self) void {
    const now = Io.Timestamp.now(self.io, .awake);
    for (self.entries) |*entry| {
        if (entry.pending) |job| {
            job.destroy(self.a, self.io);
            entry.pending = null;
        }
        entry.due = now;
        entry.last_failure = null;
    }
}

pub const Update = struct { changed: bool = false, failures: usize = 0, deadline: ?Io.Timestamp = null };

/// Apply every completed fetch in one new generation, then schedule due work.
/// All registry mutation happens on the caller's thread.
pub fn advance(self: *Self, catalog: *registry.Registry, warnings: registry.SizeSink) Update {
    const now = Io.Timestamp.now(self.io, .awake);
    var update: Update = .{};
    var running: usize = 0;

    // A fetched provider borrows its job's arena, so the job outlives the merge
    // that copies it into the new generation.
    var completed: std.ArrayListUnmanaged(*Job) = .empty;
    defer completed.deinit(self.a);
    const Queued = struct { provider: registry.Provider, entry: *Entry };
    var queued: std.ArrayListUnmanaged(Queued) = .empty;
    defer queued.deinit(self.a);

    for (self.entries) |*entry| {
        const job = entry.pending orelse continue;
        if (!job.done.isSet()) {
            running += 1;
            continue;
        }
        job.future.await(self.io);
        job.warnings.deliver(warnings);
        entry.pending = null;
        completed.append(self.a, job) catch {
            // The provider a job fetched borrows its arena, so the job cannot be
            // destroyed until the merge has copied it.
            job.destroy(self.a, self.io);
            entry.last_failure = error.OutOfMemory;
            entry.due = now.addDuration(self.policy.retry_after);
            update.failures += 1;
            continue;
        };
        if (job.failure) |err| {
            entry.last_failure = err;
            update.failures += 1;
            entry.due = now.addDuration(self.policy.retry_after);
            continue;
        }
        const provider = job.provider orelse continue;
        queued.append(self.a, .{ .provider = provider, .entry = entry }) catch {
            entry.last_failure = error.OutOfMemory;
            entry.due = now.addDuration(self.policy.retry_after);
            update.failures += 1;
        };
    }

    if (queued.items.len != 0) if (self.a.alloc(registry.Provider, queued.items.len)) |batch| {
        defer self.a.free(batch);
        for (queued.items, batch) |item, *provider| provider.* = item.provider;
        if (catalog.refreshProviders(batch, warnings)) |outcome| {
            for (queued.items) |item| {
                item.entry.last_failure = null;
                item.entry.due = null;
            }
            if (outcome == .changed) update.changed = true;
        } else |err| {
            for (queued.items) |item| {
                item.entry.last_failure = err;
                item.entry.due = now.addDuration(self.policy.retry_after);
            }
            update.failures += 1;
        }
    } else |_| {
        for (queued.items) |item| {
            item.entry.last_failure = error.OutOfMemory;
            item.entry.due = now.addDuration(self.policy.retry_after);
        }
        update.failures += 1;
    };
    for (completed.items) |job| job.destroy(self.a, self.io);

    while (running < @max(1, self.policy.parallelism)) {
        const index = self.nextDue() orelse break;
        const entry = &self.entries[index];
        const due = entry.due.?;
        if (now.compare(.lt, due)) {
            update.deadline = due;
            break;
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
        const due = entry.due orelse continue;
        if (best == null or due.compare(.lt, self.entries[best.?].due.?)) best = index;
    }
    return best;
}
