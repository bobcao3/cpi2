//! The owning thread starts and joins tasks. Each job keeps its future at a
//! stable address until joined, even when a worker finishes before registration.
const std = @import("std");
const Io = std.Io;
const Self = @This();

io: Io,
active: std.DoublyLinkedList = .{},
closed: bool = false,

const Task = struct {
    node: std.DoublyLinkedList.Node = .{},
    owner: ?*Self,
    stop: *const fn (*Task, Io) void,

    fn detach(task: *Task) void {
        const owner = task.owner orelse return;
        owner.active.remove(&task.node);
        task.owner = null;
    }
};

pub fn Future(comptime Result: type) type {
    return struct {
        task: Task,
        inner: Io.Future(Result),

        fn stop(task: *Task, io: Io) void {
            const future: *@This() = @fieldParentPtr("task", task);
            // Io.Future retains the result for the job's normal disposal path.
            if (@typeInfo(Result) == .error_union) {
                _ = future.cancel(io) catch return;
            } else _ = future.cancel(io);
        }

        pub fn cancel(future: *@This(), io: Io) Result {
            defer future.task.detach();
            return future.inner.cancel(io);
        }

        pub fn await(future: *@This(), io: Io) Result {
            defer future.task.detach();
            return future.inner.await(io);
        }
    };
}

pub fn spawn(self: *Self, future: anytype, comptime work: anytype, args: anytype) !void {
    if (self.closed) return error.ScopeClosed;
    future.* = .{
        .task = .{ .owner = self, .stop = @TypeOf(future.*).stop },
        .inner = try self.io.concurrent(work, args),
    };
    self.active.append(&future.task.node);
}

pub fn close(self: *Self) void {
    self.closed = true;
    while (self.active.first) |node| {
        const task: *Task = @fieldParentPtr("node", node);
        task.stop(task, self.io);
    }
}
