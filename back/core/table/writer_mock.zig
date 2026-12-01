const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const Header = @import("header.zig").Header;
const Writer = @import("writer.zig").Writer;
const RowWriter = @import("row_writer.zig").RowWriter;
const MockRowWriter = @import("row_writer_mock.zig").MockRowWriter;
const TableError = @import("errors.zig").TableError;
const Value = @import("value.zig").Value;
const ColumnType = @import("type/type.zig").ColumnType;

pub const MockWriter = struct {
    arena: std.heap.ArenaAllocator,
    failure: ?Failure = null,
    names: []const []const u8 = &.{},
    types: []const ColumnType = &.{},
    /// The ended blocks, in the order they ended.
    blocks: std.ArrayList(Block) = .empty,
<<<<<<< HEAD
    /// Guards `arena` and `blocks`: the row writers run on several threads.
    mutex: std.Io.Mutex = .init,
=======
>>>>>>> ba935b9e289bf707a12794d48f3d74eb938b73db
    mock_row_writers: []MockRowWriter = &.{},
    row_writers: []RowWriter = &.{},
    started: bool = false,
    finished: bool = false,

    pub const Call = enum { header, row_writers, row, end_block, finish };

    pub const Block = struct {
        part: usize,
        rows: []const []const Value,
    };

    pub const Failure = struct {
        call: Call,
        err: TableError,
    };

    pub fn new(allocator: std.mem.Allocator) MockWriter {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *MockWriter) void {
        self.arena.deinit();
    }

    pub fn writer(self: *MockWriter) Writer {
        return .{
            .ptr = self,
            .vtable = &.{ .header = header, .rowWriters = rowWriters, .finish = finish },
        };
    }

    /// The rows of the ended blocks, ordered by part.
    pub fn rows(self: *MockWriter) error{OutOfMemory}![]const []const Value {
        const allocator = self.arena.allocator();
        const blocks = try allocator.dupe(Block, self.blocks.items);
        std.mem.sort(Block, blocks, {}, partBefore);

        var all: std.ArrayList([]const Value) = .empty;
        for (blocks) |block| {
            try all.appendSlice(allocator, block.rows);
        }
        return all.items;
    }

    fn partBefore(_: void, a: Block, b: Block) bool {
        return a.part < b.part;
    }

    fn header(
        ptr: *anyopaque,
        value: Header,
        types: []const ColumnType,
        diagnostics: *Diagnostics,
    ) TableError!void {
        const self: *MockWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(!self.started);
        std.debug.assert(types.len == value.names.len);

        try self.failOn(.header, diagnostics);
        self.names = try self.copyTexts(value.names);
        self.types = try self.arena.allocator().dupe(ColumnType, types);
        self.started = true;
    }

    fn rowWriters(
        ptr: *anyopaque,
        count: usize,
        diagnostics: *Diagnostics,
    ) TableError![]const RowWriter {
        const self: *MockWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.started and !self.finished);

        try self.failOn(.row_writers, diagnostics);
        const allocator = self.arena.allocator();
        self.mock_row_writers = try allocator.alloc(MockRowWriter, count);
        self.row_writers = try allocator.alloc(RowWriter, count);
        for (self.mock_row_writers, self.row_writers) |*mock_row_writer, *row_writer| {
            mock_row_writer.* = .{ .writer = self };
            row_writer.* = mock_row_writer.rowWriter();
        }
        return self.row_writers;
    }

    fn finish(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!void {
        const self: *MockWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.started and !self.finished);

        try self.failOn(.finish, diagnostics);
        self.finished = true;
    }

    pub fn failOn(
        self: *MockWriter,
        call: Call,
        diagnostics: *Diagnostics,
    ) TableError!void {
        const failure = self.failure orelse return;
        if (failure.call != call) return;

        diagnostics.push(.{
            .layer = .infra,
            .kind = failure.err,
            .message = "mock failure",
        });
        return failure.err;
    }

    fn copyTexts(
        self: *MockWriter,
        texts: []const []const u8,
    ) error{OutOfMemory}![]const []const u8 {
        const allocator = self.arena.allocator();
        const copies = try allocator.alloc([]const u8, texts.len);

        for (texts, copies) |text, *copied| {
            copied.* = try allocator.dupe(u8, text);
        }

        return copies;
    }

    pub fn copyValues(
        self: *MockWriter,
        values: []const Value,
    ) error{OutOfMemory}![]const Value {
        const allocator = self.arena.allocator();
        const copies = try allocator.alloc(Value, values.len);

        for (values, copies) |value, *copied| {
            copied.* = switch (value) {
                .text => |text| .{ .text = try allocator.dupe(u8, text) },
                .empty, .integer, .decimal, .boolean, .date => value,
            };
        }

        return copies;
    }
};
