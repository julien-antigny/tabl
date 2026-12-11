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
const MockTable = @import("table_mock.zig").MockTable;

/// A table seen through a filter: only the rows that pass are shown.
/// The filter runs once, in `new`; then each row of the view is a jump
/// into the list of the rows that passed, so reading a page is as fast as
/// without a filter. Whoever shows the table keeps it while the filter is
/// on, and makes a new one when the filter changes.
pub const FilteredTable = struct {
    inner: Table,
    allocator: std.mem.Allocator,
    /// The rows of `inner` that passed, in order: row `i` of the view is
    /// row `indexes[i]` of `inner`.
    indexes: []u32,

    /// Runs `filter` on `inner`. On error, `inner` has pushed at least one
    /// entry onto `diagnostics`.
    pub fn new(
        inner: Table,
        filter: Filter,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) TableError!FilteredTable {
        const indexes = try inner.getIndexesWithFilter(
            filter,
            allocator,
            diagnostics,
        );
        return .{ .inner = inner, .allocator = allocator, .indexes = indexes };
    }

    pub fn deinit(self: *FilteredTable) void {
        self.allocator.free(self.indexes);
        self.* = undefined;
    }

    pub fn table(self: *FilteredTable) Table {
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

    fn prepare(
        ptr: *anyopaque,
        diagnostics: *Diagnostics,
    ) TableError!Preparation {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        return self.inner.prepare(diagnostics);
    }

    fn header(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Header {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        return self.inner.header(diagnostics);
    }

    fn rowCount(ptr: *anyopaque, _: *Diagnostics) TableError!u32 {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        return @intCast(self.indexes.len);
    }

    fn value(ptr: *anyopaque, row: u32, column: usize) Value {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        std.debug.assert(row < self.indexes.len);
        return self.inner.value(self.indexes[row], column);
    }

    fn freshness(
        ptr: *anyopaque,
        diagnostics: *Diagnostics,
    ) TableError!Freshness {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        return self.inner.freshness(diagnostics);
    }

    /// Filters the rows of the view, numbered in the view: a filter on a
    /// filtered table keeps the rows that pass both. `inner` filters all
    /// its rows, then both lists, sorted, are walked side by side.
    fn getIndexesWithFilter(
        ptr: *anyopaque,
        filter: Filter,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) TableError![]u32 {
        const self: *FilteredTable = @ptrCast(@alignCast(ptr));
        const passed = try self.inner.getIndexesWithFilter(
            filter,
            allocator,
            diagnostics,
        );
        defer allocator.free(passed);

        var positions: std.ArrayList(u32) = .empty;
        errdefer positions.deinit(allocator);
        var next: usize = 0;
        for (self.indexes, 0..) |index, position| {
            while (next < passed.len and passed[next] < index) next += 1;
            if (next == passed.len) break;
            if (passed[next] == index) {
                try positions.append(allocator, @intCast(position));
            }
        }
        return positions.toOwnedSlice(allocator);
    }
};

// Tests

const testing = std.testing;

/// Rows 0 to 4: (Paris, 31), (Lyon, 25), (Nice, empty), (Lille, 40),
/// (Brest, 35).
const rows = [_]Row{
    .{ .values = &.{ .{ .text = "Paris" }, .{ .integer = 31 } } },
    .{ .values = &.{ .{ .text = "Lyon" }, .{ .integer = 25 } } },
    .{ .values = &.{ .{ .text = "Nice" }, .empty } },
    .{ .values = &.{ .{ .text = "Lille" }, .{ .integer = 40 } } },
    .{ .values = &.{ .{ .text = "Brest" }, .{ .integer = 35 } } },
};

fn mock() MockTable {
    return .{ .names = &.{ "city", "age" }, .rows = &rows };
}

test "shows only the rows that pass, in order" {
    var inner = mock();
    var diagnostics: Diagnostics = .{};
    var filtered: FilteredTable = try .new(
        inner.table(),
        .{ .column = "age", .operator = .greater, .value = .{ .integer = 30 } },
        testing.allocator,
        &diagnostics,
    );
    defer filtered.deinit();
    const view = filtered.table();

    try testing.expectEqual(3, try view.rowCount(&diagnostics));
    const cities = [_][]const u8{ "Paris", "Lille", "Brest" };
    for (cities, 0..) |city, row| {
        errdefer std.debug.print("row: {d}\n", .{row});
        try testing.expectEqualStrings(city, view.value(@intCast(row), 0).text);
    }
    try testing.expectEqual(0, diagnostics.size);
}

test "keeps the header and the state of the table" {
    var inner = mock();
    inner.status = .stale;
    inner.preparation = .prepared;
    var diagnostics: Diagnostics = .{};
    var filtered: FilteredTable = try .new(
        inner.table(),
        .{ .column = "age", .operator = .equal, .value = .{ .integer = 40 } },
        testing.allocator,
        &diagnostics,
    );
    defer filtered.deinit();
    const view = filtered.table();

    const names = (try view.header(&diagnostics)).names;
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("age", names[1]);
    try testing.expectEqual(.stale, try view.freshness(&diagnostics));
    try testing.expectEqual(.prepared, try view.prepare(&diagnostics));
}

test "a filter that keeps no row gives an empty table" {
    var inner = mock();
    var diagnostics: Diagnostics = .{};
    var filtered: FilteredTable = try .new(
        inner.table(),
        .{
            .column = "age",
            .operator = .greater,
            .value = .{ .integer = 100 },
        },
        testing.allocator,
        &diagnostics,
    );
    defer filtered.deinit();

    try testing.expectEqual(0, try filtered.table().rowCount(&diagnostics));
}

test "new fails like the table" {
    var inner = mock();
    var diagnostics: Diagnostics = .{};
    try testing.expectError(error.ColumnNotFound, FilteredTable.new(
        inner.table(),
        .{ .column = "price", .operator = .equal, .value = .{ .integer = 1 } },
        testing.allocator,
        &diagnostics,
    ));
    try testing.expectEqual(1, diagnostics.size);
}

test "a filter on a filtered table keeps the rows that pass both" {
    var inner = mock();
    var diagnostics: Diagnostics = .{};
    // Rows 0, 3 and 4 of the table: Paris, Lille, Brest.
    var filtered: FilteredTable = try .new(
        inner.table(),
        .{ .column = "age", .operator = .greater, .value = .{ .integer = 30 } },
        testing.allocator,
        &diagnostics,
    );
    defer filtered.deinit();

    // Below 40: Paris (31) and Brest (35), rows 0 and 2 of the view.
    const positions = try filtered.table().getIndexesWithFilter(
        .{ .column = "age", .operator = .less, .value = .{ .integer = 40 } },
        testing.allocator,
        &diagnostics,
    );
    defer testing.allocator.free(positions);
    try testing.expectEqualSlices(u32, &.{ 0, 2 }, positions);
}
