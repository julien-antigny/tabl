const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const Header = @import("header.zig").Header;
const Row = @import("row.zig").Row;
const table_port = @import("table.zig");
const Table = table_port.Table;
const Freshness = table_port.Freshness;
const Preparation = table_port.Preparation;
const TableError = @import("errors.zig").TableError;
const Value = @import("value.zig").Value;
const Filter = @import("filter.zig").Filter;
const Type = @import("type/type.zig").Type;

pub const MockTable = struct {
    names: []const []const u8,
    rows: []const Row,
    status: Freshness = .fresh,
    preparation: Preparation = .ready,
    failure: ?TableError = null,
    opened: bool = false,

    pub fn table(self: *MockTable) Table {
        return .{
            .ptr = self,
            .vtable = &.{
                .prepare = prepare,
                .header = header,
                .rowCount = rowCount,
                .value = value,
                .freshness = freshness,
                .getIndexesWithFilter = getIndexesWithFilter,
            },
        };
    }

    fn prepare(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Preparation {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.preparation;
    }

    fn header(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Header {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return .{ .names = self.names };
    }

    fn rowCount(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!u32 {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return @intCast(self.rows.len);
    }

    fn value(ptr: *anyopaque, row: u32, column: usize) Value {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.opened);
        std.debug.assert(row < self.rows.len);
        std.debug.assert(column < self.names.len);
        return self.rows[row].values[column];
    }

    fn freshness(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Freshness {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.status;
    }

    /// Reads the rows one by one: the simplest way, for the tests of the
    /// callers. The mock knows no column types: it asks the filter about
    /// the type of each cell that is not empty.
    fn getIndexesWithFilter(
        ptr: *anyopaque,
        filter: Filter,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) TableError![]u32 {
        const self: *MockTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);

        const column = for (self.names, 0..) |name, index| {
            if (std.mem.eql(u8, name, filter.column)) break index;
        } else {
            return fail(error.ColumnNotFound, diagnostics);
        };

        var indexes: std.ArrayList(u32) = .empty;
        errdefer indexes.deinit(allocator);
        for (self.rows, 0..) |row, index| {
            const cell = row.values[column];
            if (typeOf(cell)) |cell_type| {
                if (!filter.canFilter(cell_type)) {
                    return fail(error.ColumnNotFilterable, diagnostics);
                }
            }
            if (filter.matches(cell)) {
                try indexes.append(allocator, @intCast(index));
            }
        }
        return indexes.toOwnedSlice(allocator);
    }

    fn open(self: *MockTable, diagnostics: *Diagnostics) TableError!void {
        if (self.failure) |failure| {
            diagnostics.push(.{
                .layer = .infra,
                .kind = failure,
                .message = "mock failure",
            });
            return failure;
        }
        self.opened = true;
    }
};

fn fail(err: TableError, diagnostics: *Diagnostics) TableError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        .message = "mock: cannot filter",
    });
    return err;
}

/// The type of a cell; an empty cell has none.
fn typeOf(cell: Value) ?Type {
    return switch (cell) {
        .empty => null,
        .integer => .integer,
        .decimal => .decimal,
        .boolean => .boolean,
        .date => .date,
        .text => .text,
    };
}
