//! Owns the workspace-bound Controller and retires its leases on a switch.
const std = @import("std");
const registry = @import("model_registry");
const Controller = @import("Controller.zig");
const Auth = @import("../providers.zig").Auth;
const UiWake = @import("../tui/UiWake.zig");
pub const TaskScope = @import("TaskScope.zig");
const Self = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

current: *Controller,
launch: Controller.Settings,
environment: *const std.process.Environ.Map,
arena: ?*std.heap.ArenaAllocator = null,

scope: ?Scope = null,

pub const WarningQueue = struct {
    const Item = struct { measurement: []const u8, actual: usize, threshold: usize };
    io: Io,
    a: Allocator,
    mutex: Io.Mutex = .init,
    items: std.ArrayList(Item) = .empty,

    fn report(context: ?*anyopaque, measurement: []const u8, actual: usize, threshold: usize) void {
        const self: *WarningQueue = @ptrCast(@alignCast(context.?));
        const copy = self.a.dupe(u8, measurement) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.items.append(self.a, .{ .measurement = copy, .actual = actual, .threshold = threshold }) catch self.a.free(copy);
    }

    pub fn sink(self: *WarningQueue) Auth.SizeSink {
        return .{ .context = self, .notify = report };
    }

    pub fn drain(self: *WarningQueue, target: Auth.SizeSink) void {
        self.mutex.lockUncancelable(self.io);
        var items = self.items;
        self.items = .empty;
        self.mutex.unlock(self.io);
        for (items.items) |item| {
            target.report(item.measurement, item.actual, item.threshold);
            self.a.free(item.measurement);
        }
        items.deinit(self.a);
    }
};

/// Registry and authorization own their futures internally. Keep those owners
/// alongside the individual UI jobs, under the same retirement barrier.
pub const Scope = struct {
    tasks: TaskScope,
    discovery: registry.Refresh,
    catalog_refresh: registry.CatalogRefresh,
    auth_job: ?*Auth.DeviceJob = null,
    warnings: Auth.SizeSink,
    warning_queue: WarningQueue,
    ui_wake: *UiWake,

    pub fn startLogin(scope: *Scope, store: *const Auth.Store, notify: UiWake.Notification) !void {
        if (scope.tasks.closed) return error.ScopeClosed;
        if (scope.auth_job != null) return error.LoginInProgress;
        scope.auth_job = try Auth.DeviceJob.start(scope.discovery.a, scope.tasks.io, store, scope.warnings, notify);
    }

    pub fn cancelLogin(scope: *Scope) void {
        if (scope.auth_job) |job| job.destroy(scope.discovery.a);
        scope.auth_job = null;
    }

    fn close(scope: *Scope) void {
        scope.tasks.close();
        scope.cancelLogin();
        scope.discovery.deinit();
        scope.catalog_refresh.deinit();
    }

    /// Rebind the same scope-owned callback context to a freshly installed
    /// Controller. Every old async owner was joined by close() above.
    fn reset(scope: *Scope, io: Io) void {
        const a = scope.discovery.a;
        const fresh_for = scope.discovery.policy.fresh_for;
        const retry_after = scope.discovery.policy.retry_after;
        const parallelism = scope.discovery.policy.parallelism;
        const ui_wake = scope.ui_wake;
        scope.* = .{
            .tasks = .{ .io = io },
            .warnings = undefined,
            .warning_queue = .{ .io = io, .a = a },
            .ui_wake = ui_wake,
            .discovery = .{
                .a = a,
                .io = io,
                .wake = .{ .context = ui_wake, .notify = UiWake.notifyContext },
                .policy = .{ .fresh_for = fresh_for, .retry_after = retry_after, .parallelism = parallelism },
            },
            .catalog_refresh = .{
                .a = a,
                .io = io,
                .wake = .{ .context = ui_wake, .notify = UiWake.notifyContext },
                .policy = .{ .fresh_for = fresh_for, .retry_after = retry_after, .parallelism = parallelism },
            },
        };
        scope.warnings = scope.warning_queue.sink();
    }

    pub fn drainWarnings(scope: *Scope, target: Auth.SizeSink) void {
        scope.warning_queue.drain(target);
    }
};

pub fn attach(self: *Self, a: Allocator, wake: *UiWake) *Scope {
    std.debug.assert(self.scope == null);
    const io = self.current.io;
    self.scope = .{
        .tasks = .{ .io = io },
        .warnings = undefined,
        .warning_queue = .{ .io = io, .a = a },
        .ui_wake = wake,
        .discovery = .{
            .a = a,
            .io = io,
            .wake = .{ .context = wake, .notify = UiWake.notifyContext },
            .policy = .{ .fresh_for = .fromSeconds(300), .retry_after = .fromSeconds(30), .parallelism = 4 },
        },
        .catalog_refresh = .{
            .a = a,
            .io = io,
            .wake = .{ .context = wake, .notify = UiWake.notifyContext },
            .policy = .{ .fresh_for = .fromSeconds(300), .retry_after = .fromSeconds(30), .parallelism = 4 },
        },
    };
    self.scope.?.warnings = self.scope.?.warning_queue.sink();
    return &self.scope.?;
}

pub fn detach(self: *Self) void {
    if (self.scope) |*scope| scope.close();
    self.scope = null;
}

pub const Candidate = struct {
    controller: *Controller,
    arena: ?*std.heap.ArenaAllocator,

    pub fn deinit(self: *Candidate) void {
        if (self.arena) |arena| release(self.controller, arena);
        self.arena = null;
    }
};

fn release(controller: *Controller, arena: ?*std.heap.ArenaAllocator) void {
    const gpa = controller.gpa;
    controller.close();
    if (arena) |owner| {
        owner.deinit();
        gpa.destroy(owner);
    }
}

fn retire(self: *Self) void {
    if (self.scope) |*scope| {
        scope.close();
        scope.drainWarnings(self.current.authSizeSink());
    }
    release(self.current, self.arena);
}

pub fn deinit(self: *Self) void {
    self.retire();
}

pub fn defaultDirectory(a: Allocator, root: []const u8, workspace: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{x}", .{ root, std.hash.Wyhash.hash(0, workspace) });
}

pub fn build(self: *const Self, replacement: *Controller.SessionReplacement) !Candidate {
    const old = self.current;
    const workspace = replacement.workspace orelse return error.InvalidSessionWorkspace;
    const prepared = if (replacement.recovered) |*journal| journal else return error.InvalidSession;
    const path = replacement.path orelse return error.InvalidSession;
    const gpa = old.gpa;
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var settings = self.launch;
    settings.run_policy = old.runPolicy();
    settings.workspace = try a.dupe(u8, workspace);
    settings.saved_workspace = if (replacement.missing_workspace) |saved| try a.dupe(u8, saved) else null;
    settings.session_directory = if (settings.session_root) |root| try defaultDirectory(a, root, settings.workspace) else settings.session_directory;
    settings.session_path = try a.dupe(u8, path);
    settings.startup_size_warnings = &.{};
    const previous = try Controller.decodeSelection(a, try prepared.contextDocument(a, "model_selection"));
    const provider = try copyRoute(a, &settings, old, previous);
    return .{
        .controller = try Controller.create(a, gpa, old.io, settings, provider, self.environment, .{ .previous = previous, .prepared = prepared }),
        .arena = arena,
    };
}

fn copyRoute(a: Allocator, settings: *Controller.Settings, old: *Controller, previous: ?Controller.ModelSelection) !*Controller.Provider {
    if (try Controller.resolveSavedSessionRoute(a, settings, previous)) |provider| return provider;
    settings.context_window = old.settings.context_window;
    settings.max_output_tokens = old.settings.max_output_tokens;
    settings.registry_provider = old.settings.registry_provider;
    settings.strict_registry = old.settings.strict_registry;
    settings.saved_profile = old.settings.saved_profile;
    settings.selected_metadata = if (old.settings.selected_metadata) |metadata| try registry.cloneModel(a, metadata) else null;
    settings.selected_metadata_live = old.settings.selected_metadata_live;
    settings.reasoning_effort = if (old.settings.reasoning_effort) |wire| try a.dupe(u8, wire) else null;
    const provider = try a.create(Controller.Provider);
    provider.* = try old.providerSnapshot(a);
    return provider;
}

/// The caller settles durable foreground effects before transferring ownership.
pub fn install(self: *Self, candidate: *Candidate) void {
    self.retire();
    self.current = candidate.controller;
    if (self.scope) |*scope| scope.reset(self.current.io);
    self.arena = candidate.arena;
    candidate.arena = null;
}
