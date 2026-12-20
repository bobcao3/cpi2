const std = @import("std");
const registry = @import("root.zig");
const discovery = registry.discovery;
const Self = @This();
const Io = std.Io;
const Allocator = std.mem.Allocator;

a: Allocator,
io: Io,
wake: Notification,
policy: Policy,
loader: Loader = .{},
targets: []const discovery.Target = &.{},
entries: []Entry = &.{},
/// Owns a copy of every reference provider the entries point at, so a catalog
/// publication cannot invalidate a busy or completed listing. Replaced whole
/// on reconcile, so a failed reconcile leaves the previous one usable.
references: ?*std.heap.ArenaAllocator = null,

pub const Policy = struct {
    retry_after: Io.Duration,
    parallelism: usize,
};

/// Optional harness adapter for additional provider protocols. Runs off-thread;
/// returned models must remain valid until the supplied scratch arena is reset.
pub const Loader = struct {
    context: ?*anyopaque = null,
    list: *const fn (?*anyopaque, Allocator, Io, discovery.Target, registry.SizeSink) anyerror!discovery.Listing = defaultList,

    fn defaultList(_: ?*anyopaque, a: Allocator, io: Io, target: discovery.Target, warnings: registry.SizeSink) !discovery.Listing {
        return discovery.discover(a, io, target.route, target.reference, warnings);
    }
};

pub const Notification = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque) void,
};

const Key = [32]u8;
fn key(target: discovery.Target) Key {
    const record = target.route;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(&.{@backingInt(record.kind)});
    for ([_][]const u8{ std.mem.trimEnd(u8, record.base_url, "/"), record.account_id orelse "", record.token }) |part| {
        hash.update(std.mem.asBytes(&part.len));
        hash.update(part);
    }
    return hash.finalResult();
}

const Entry = struct {
    key: ?Key,
    // No deadline after success; trigger or a new target schedules another fetch.
    due: ?Io.Timestamp = null,
    start_failure: ?anyerror = null,
    pending: ?*Job = null,
    result: ?*Job = null,
    /// Owned by `Refresh.references`.
    reference: ?*const registry.Provider = null,
    /// Identity of `reference`, so a listing derived from different reference
    /// metadata is not reused.
    reference_key: ?[32]u8 = null,

    fn deinit(self: Entry, a: Allocator, io: Io) void {
        if (self.pending) |job| job.destroy(a, io);
        if (self.result) |job| job.destroy(a, io);
    }
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    warnings: @import("JobWarnings.zig") = undefined,
    future: Io.Future(void) = undefined,
    done: Io.Event = .unset,
    listing: registry.discovery.Listing = .{ .models = &.{} },

    fn start(self: *Self, target: discovery.Target, reference: ?*const registry.Provider) !*Job {
        const job = try self.a.create(Job);
        errdefer self.a.destroy(job);
        job.* = .{ .arena = .init(self.a) };
        const a = job.arena.allocator();
        errdefer job.arena.deinit();
        const record = target.route;
        job.warnings = .{ .a = a };
        const owned: discovery.Route = .{
            .kind = record.kind,
            .base_url = try a.dupe(u8, record.base_url),
            .token = try a.dupe(u8, record.token),
            .account_id = if (record.account_id) |id| try a.dupe(u8, id) else null,
        };
        errdefer std.crypto.secureZero(u8, @constCast(owned.token));
        const copied = if (reference) |source| blk: {
            const copy = try a.create(registry.Provider);
            copy.* = try @import("ownership.zig").provider(a, source.*);
            break :blk copy;
        } else null;
        job.future = try self.io.concurrent(run, .{ job, self.io, discovery.Target{ .route = owned, .reference = copied }, self.wake, self.loader });
        return job;
    }

    fn run(self: *Job, io: Io, target: discovery.Target, wake: Notification, loader: Loader) void {
        defer wake.notify(wake.context);
        defer self.done.set(io);
        defer std.crypto.secureZero(u8, @constCast(target.route.token));
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const listing = loader.list(loader.context, scratch.allocator(), io, target, self.warnings.sink()) catch |err| {
            self.listing.fallback_reason = err;
            return;
        };
        if (listing.fallback_reason) |err| {
            self.listing.fallback_reason = err;
            return;
        }
        self.listing.models = self.ownModels(listing.models) catch |err| {
            self.listing.fallback_reason = err;
            return;
        };
        const retained_models = self.listing.models.len + (if (target.reference) |ref| ref.models.len else 0);
        @import("ownership.zig").checkRetainedArena("retained model discovery arena bytes", self.arena.queryCapacity(), retained_models, self.warnings.sink());
    }

    fn ownModels(self: *Job, models: []const registry.Model) ![]const registry.Model {
        const a = self.arena.allocator();
        const owned = try a.alloc(registry.Model, models.len);
        for (models, owned) |model, *out| out.* = try registry.cloneModel(a, model);
        return owned;
    }

    fn destroy(self: *Job, a: Allocator, io: Io) void {
        self.future.cancel(io);
        self.arena.deinit();
        a.destroy(self);
    }
};

/// Joins workers; callback contexts must remain valid until this returns.
/// Join every worker and release the cache, keeping the reference arena for
/// reuse.
fn clear(self: *Self) void {
    for (self.entries) |entry| entry.deinit(self.a, self.io);
    self.a.free(self.entries);
    self.entries = &.{};
    self.targets = &.{};
}

pub fn deinit(self: *Self) void {
    self.clear();
    if (self.references) |arena| {
        arena.deinit();
        self.a.destroy(arena);
        self.references = null;
    }
}

/// Transfer in-flight work and cache entries only for unchanged credentials and
/// reference data. Borrow the immutable target array and providers until the
/// next successful reconciliation or deinit. Workers own independent copies.
pub fn reconcile(self: *Self, targets: []const discovery.Target) !void {
    // Build the replacement before touching the installed one, so a failure
    // leaves every current entry and its reference copy intact.
    const arena_state = try self.a.create(std.heap.ArenaAllocator);
    errdefer self.a.destroy(arena_state);
    arena_state.* = .init(self.a);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const next = try self.a.alloc(Entry, targets.len);
    errdefer self.a.free(next);
    const now = Io.Timestamp.now(self.io, .awake);
    for (targets, next) |target, *entry| {
        const identity = key(target);
        entry.* = .{ .key = identity, .due = now };
        if (target.reference) |source| {
            const copy = try arena.create(registry.Provider);
            copy.* = try @import("ownership.zig").provider(arena, source.*);
            entry.reference = copy;
            entry.reference_key = referenceKey(copy);
        }
        for (self.entries) |*old| {
            const previous_key = old.key orelse continue;
            if (old.reference_key != null and entry.reference_key != null) {
                if (!std.mem.eql(u8, &old.reference_key.?, &entry.reference_key.?)) continue;
            } else if ((old.reference_key == null) != (entry.reference_key == null)) continue;
            if (!std.mem.eql(u8, &previous_key, &identity)) continue;
            entry.pending = old.pending;
            entry.result = old.result;
            entry.due = old.due;
            entry.start_failure = old.start_failure;
            old.* = .{ .key = null };
            break;
        }
    }
    const previous = self.references;
    self.clear();
    self.targets = targets;
    self.entries = next;
    self.references = arena_state;
    if (previous) |old| {
        old.deinit();
        self.a.destroy(old);
    }
}

/// A hash of the reference data a listing was derived from. Reference pointers
/// change on every catalog generation, so identity has to come from content.
fn referenceKey(provider: *const registry.Provider) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ provider.id, provider.name, provider.base_url, provider.api_key_env, provider.source_url orelse "" }) |part| {
        hash.update(std.mem.asBytes(&part.len));
        hash.update(part);
    }
    for (provider.models) |model| {
        for ([_][]const u8{ model.id, model.name, model.source_url orelse "" }) |part| {
            hash.update(std.mem.asBytes(&part.len));
            hash.update(part);
        }
        for ([_]u64{ model.context_window orelse 0, model.max_output_tokens orelse 0 }) |number| {
            hash.update(std.mem.asBytes(&number));
        }
        for (model.transports) |transport| {
            hash.update(std.mem.asBytes(&transport.len));
            hash.update(transport);
        }
        for (model.reasoning_efforts) |effort| {
            hash.update(std.mem.asBytes(&effort.len));
            hash.update(effort);
        }
    }
    return hash.finalResult();
}

/// Request an immediate fetch and discard cached listings for the next advance.
pub fn trigger(self: *Self) void {
    const now = Io.Timestamp.now(self.io, .awake);
    for (self.entries) |*entry| {
        if (entry.pending) |job| {
            job.destroy(self.a, self.io);
            entry.pending = null;
        }
        if (entry.result) |job| {
            job.destroy(self.a, self.io);
            entry.result = null;
        }
        entry.due = now;
        entry.start_failure = null;
    }
}

pub const Update = struct { changed: bool = false, deadline: ?Io.Timestamp = null };

/// A successful list, even if empty, needs no timed refresh.
pub fn advance(self: *Self, warnings: registry.SizeSink) Update {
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
        if (entry.result) |previous| previous.destroy(self.a, self.io);
        entry.result = job;
        entry.pending = null;
        entry.start_failure = null;
        entry.due = if (job.listing.fallback_reason == null) null else now.addDuration(self.policy.retry_after);
        update.changed = true;
    }
    while (running < @max(1, self.policy.parallelism)) {
        const index = self.nextDue() orelse break;
        const entry = &self.entries[index];
        const due = entry.due.?;
        if (now.compare(.lt, due)) {
            update.deadline = due;
            break;
        }
        entry.pending = Job.start(self, self.targets[index], entry.reference) catch |err| {
            if (entry.result) |previous| previous.destroy(self.a, self.io);
            entry.result = null;
            entry.start_failure = err;
            entry.due = now.addDuration(self.policy.retry_after);
            update.changed = true;
            // Wait for capacity rather than spinning on a failed launch.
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

/// A listing borrows data until the next advance, reconcile, or deinit.
/// Null means no result yet; a successful empty list is not null.
pub fn offer(self: *const Self, index: usize) ?discovery.Listing {
    const entry = self.entries[index];
    const listing: discovery.Listing = if (entry.result) |job| job.listing else .{ .models = &.{}, .fallback_reason = entry.start_failure };
    if (listing.fallback_reason) |err| {
        return .{ .models = if (entry.reference) |p| p.models else &.{}, .fallback_reason = err };
    }
    return if (entry.result != null) listing else null;
}
