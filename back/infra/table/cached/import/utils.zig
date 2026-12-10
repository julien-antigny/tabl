const std = @import("std");

/// One slice of `len` items per task, each starting on its own cache line,
/// so that two cores writing to their own slice never share a line.
pub fn Slots(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []align(std.atomic.cache_line) T,
        stride: usize,
        len: usize,

        pub fn new(
            allocator: std.mem.Allocator,
            count: usize,
            len: usize,
        ) std.mem.Allocator.Error!Self {
            const stride = std.mem.alignForward(
                usize,
                len,
                std.atomic.cache_line,
            );
            const items = try allocator.alignedAlloc(
                T,
                .fromByteUnits(std.atomic.cache_line),
                count * stride,
            );
            return .{ .items = items, .stride = stride, .len = len };
        }

        pub fn deinit(self: Self, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
        }

        /// The slice of the task `index`.
        pub fn at(self: Self, index: usize) []T {
            return self.items[index * self.stride ..][0..self.len];
        }
    };
}

/// Runs `run` of every task on `io`, then waits for all of them.
pub fn runAll(io: std.Io, tasks: anytype) std.Io.Cancelable!void {
    const Task = @typeInfo(@TypeOf(tasks)).pointer.child;
    var group: std.Io.Group = .init;
    for (tasks) |*task| {
        group.async(io, Task.run, .{task});
    }
    try group.await(io);
}

pub fn sum(values: []const u64) u64 {
    var total: u64 = 0;
    for (values) |value| {
        total += value;
    }
    return total;
}
