const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const Row = @import("row.zig").Row;
const RowWriter = @import("row_writer.zig").RowWriter;
const TableError = @import("errors.zig").TableError;
const Value = @import("value.zig").Value;
const MockWriter = @import("writer_mock.zig").MockWriter;

/// Keeps the rows of its current block, then gives the block to its writer.
/// Several can run at the same time: they share the arena of the writer.
pub const MockRowWriter = struct {
    writer: *MockWriter,
    rows: std.ArrayList([]const Value) = .empty,

    pub fn rowWriter(self: *MockRowWriter) RowWriter {
        return .{
            .ptr = self,
            .vtable = &.{ .row = row, .endBlock = endBlock },
        };
    }

    fn row(ptr: *anyopaque, value: Row, diagnostics: *Diagnostics) TableError!void {
        const self: *MockRowWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(value.values.len == self.writer.names.len);

        try self.writer.failOn(.row, diagnostics);
        self.writer.mutex.lockUncancelable(std.testing.io);
        defer self.writer.mutex.unlock(std.testing.io);
        const values = try self.writer.copyValues(value.values);
        try self.rows.append(self.writer.arena.allocator(), values);
    }

    fn endBlock(ptr: *anyopaque, part: usize, diagnostics: *Diagnostics) TableError!void {
        const self: *MockRowWriter = @ptrCast(@alignCast(ptr));

        try self.writer.failOn(.end_block, diagnostics);
        self.writer.mutex.lockUncancelable(std.testing.io);
        defer self.writer.mutex.unlock(std.testing.io);
        const rows = try self.rows.toOwnedSlice(self.writer.arena.allocator());
        try self.writer.blocks.append(self.writer.arena.allocator(), .{
            .part = part,
            .rows = rows,
        });
    }
};
