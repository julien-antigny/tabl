const std = @import("std");
const core = @import("../../../../core.zig");
const runAll = @import("../../parallel.zig").runAll;
const CacheTable = @import("table.zig").CacheTable;
const Block = @import("block.zig").Block;

/// The filter of one block, run on its own thread. Its list grows on every
/// row that passes: the task starts on its own cache line, so that two
/// tasks side by side never share one.
const FilterTask = struct {
    block: Block align(std.atomic.cache_line),
    column: usize,
    filter: core.Filter,
    allocator: std.mem.Allocator,
    /// The rows that pass, numbered in the whole table.
    indexes: std.ArrayList(u32) = .empty,
    failure: ?std.mem.Allocator.Error = null,

    pub fn run(self: *FilterTask) void {
        const column = self.block.columns[self.column];
        for (0..self.block.rows) |row| {
            const cell = column.value(@intCast(row));
            if (!self.filter.matches(cell)) continue;
            const index = self.block.first_row + @as(u32, @intCast(row));
            self.indexes.append(self.allocator, index) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};

/// Runs one task per block, then puts their lists end to end: the blocks
/// are sorted by first row, so the rows come out in order.
/// `allocator` must be thread-safe: every task allocates its own list.
pub fn getIndexesWithFilter(
    table: *CacheTable,
    filter: core.Filter,
    allocator: std.mem.Allocator,
    diagnostics: *core.Diagnostics,
) core.TableError![]u32 {
    // A filter that cannot run fails before any row is read.
    const columns = table.parsed.?.value.columns;
    const column = for (columns, 0..) |column, index| {
        if (std.mem.eql(u8, column.name, filter.column)) break index;
    } else return failFilter(error.ColumnNotFound, filter, diagnostics);
    if (!filter.canFilter(columns[column].type)) {
        const err = error.ColumnNotFilterable;
        return failFilter(err, filter, diagnostics);
    }

    return filterBlocks(table, column, filter, allocator) catch |err|
        failFilter(err, filter, diagnostics);
}

fn filterBlocks(
    table: *CacheTable,
    column: usize,
    filter: core.Filter,
    allocator: std.mem.Allocator,
) ![]u32 {
    const tasks = try allocator.alloc(FilterTask, table.blocks.len);
    defer allocator.free(tasks);
    for (tasks, table.blocks) |*task, block| {
        task.* = .{
            .block = block,
            .column = column,
            .filter = filter,
            .allocator = allocator,
        };
    }
    defer for (tasks) |*task| task.indexes.deinit(allocator);

    try runAll(table.io, tasks);

    var total: usize = 0;
    for (tasks) |task| {
        if (task.failure) |failure| return failure;
        total += task.indexes.items.len;
    }
    const indexes = try allocator.alloc(u32, total);
    var next: usize = 0;
    for (tasks) |task| {
        @memcpy(indexes[next..][0..task.indexes.items.len], task.indexes.items);
        next += task.indexes.items.len;
    }
    return indexes;
}

fn failFilter(
    err: anyerror,
    filter: core.Filter,
    diagnostics: *core.Diagnostics,
) core.TableError {
    var buffer: [core.diagnostic.max_message_len]u8 = undefined;
    const message = switch (err) {
        error.ColumnNotFound => std.fmt.bufPrint(
            &buffer,
            "no column is named \"{s}\"",
            .{filter.column},
        ),
        error.ColumnNotFilterable => std.fmt.bufPrint(
            &buffer,
            "the column \"{s}\" cannot be compared with the value " ++
                "of the filter",
            .{filter.column},
        ),
        error.OutOfMemory => std.fmt.bufPrint(&buffer, "out of memory", .{}),
        else => std.fmt.bufPrint(&buffer, "the filter was stopped", .{}),
    } catch "cannot filter the table";
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        // The message names the column: the path of the cache would not
        // help to correct the filter.
        .message = message,
    });
    return switch (err) {
        error.ColumnNotFound => error.ColumnNotFound,
        error.ColumnNotFilterable => error.ColumnNotFilterable,
        error.OutOfMemory => error.OutOfMemory,
        // Canceled: the port has no error for it yet.
        else => error.Unreadable,
    };
}

// Tests

const testing = std.testing;
const CacheWriter = @import("../writer.zig").CacheWriter;

/// Writes a table `city, age` in blocks, the last block first: the cache
/// must sort them by first row. Rows 0 to 4: (Paris, 31), (Lyon, 25),
/// (Nice, empty), (Lille, 40), (Brest, 35).
fn importFilterTable(dir: std.Io.Dir) !void {
    try dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });
    var writer: CacheWriter = .new(
        testing.io,
        testing.allocator,
        dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer writer.close();

    const blocks = [_][]const [2]core.Value{
        &.{
            .{ .{ .text = "Paris" }, .{ .integer = 31 } },
            .{ .{ .text = "Lyon" }, .{ .integer = 25 } },
        },
        &.{
            .{ .{ .text = "Nice" }, .empty },
            .{ .{ .text = "Lille" }, .{ .integer = 40 } },
        },
        &.{
            .{ .{ .text = "Brest" }, .{ .integer = 35 } },
        },
    };
    var diagnostics: core.Diagnostics = .{};
    const table_writer = writer.writer();
    try table_writer.header(
        .{ .names = &.{ "city", "age" } },
        &.{ .text, .integer },
        &diagnostics,
    );
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    var part = blocks.len;
    while (part > 0) {
        part -= 1;
        for (blocks[part]) |*values| {
            try row_writer.row(.{ .values = values }, &diagnostics);
        }
        try row_writer.endBlock(part, &diagnostics);
    }
    try table_writer.finish(&diagnostics);
}

test "getIndexesWithFilter gives the rows that pass, in order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importFilterTable(tmp.dir);
    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();

    const Case = struct {
        name: []const u8,
        column: []const u8 = "age",
        operator: core.Operator,
        value: core.Value,
        expected: []const u32,
    };
    const cases = [_]Case{
        .{
            .name = "across_blocks",
            .operator = .greater,
            .value = .{ .integer = 30 },
            .expected = &.{ 0, 3, 4 },
        },
        .{
            .name = "empty_cell_never_passes",
            .operator = .not_equal,
            .value = .{ .integer = 25 },
            .expected = &.{ 0, 3, 4 },
        },
        .{
            .name = "one_row",
            .operator = .equal,
            .value = .{ .integer = 40 },
            .expected = &.{3},
        },
        .{
            .name = "on_the_bound",
            .operator = .less_or_equal,
            .value = .{ .integer = 31 },
            .expected = &.{ 0, 1 },
        },
        .{
            .name = "no_row",
            .operator = .greater,
            .value = .{ .integer = 100 },
            .expected = &.{},
        },
        .{
            .name = "text_equal",
            .column = "city",
            .operator = .equal,
            .value = .{ .text = "Lille" },
            .expected = &.{3},
        },
        .{
            // Nice has no age, but a city: it passes.
            .name = "text_not_equal",
            .column = "city",
            .operator = .not_equal,
            .value = .{ .text = "Paris" },
            .expected = &.{ 1, 2, 3, 4 },
        },
        .{
            .name = "text_other_case",
            .column = "city",
            .operator = .equal,
            .value = .{ .text = "paris" },
            .expected = &.{},
        },
        .{
            .name = "decimal_on_integer",
            .operator = .greater,
            .value = .{ .decimal = 30.5 },
            .expected = &.{ 0, 3, 4 },
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var diagnostics: core.Diagnostics = .{};
        const indexes = try cache.table().getIndexesWithFilter(
            .{
                .column = case.column,
                .operator = case.operator,
                .value = case.value,
            },
            testing.allocator,
            &diagnostics,
        );
        defer testing.allocator.free(indexes);
        try testing.expectEqualSlices(u32, case.expected, indexes);
        try testing.expectEqual(0, diagnostics.size);
    }
}

test "getIndexesWithFilter refuses a filter that cannot run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importFilterTable(tmp.dir);
    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();

    const Case = struct {
        name: []const u8,
        column: []const u8,
        operator: core.Operator = .equal,
        value: core.Value = .{ .integer = 1 },
        expected: core.TableError,
    };
    const cases = [_]Case{
        .{
            .name = "unknown_column",
            .column = "price",
            .expected = error.ColumnNotFound,
        },
        .{
            .name = "number_on_text_column",
            .column = "city",
            .expected = error.ColumnNotFilterable,
        },
        .{
            .name = "text_less",
            .column = "city",
            .operator = .less,
            .value = .{ .text = "Paris" },
            .expected = error.ColumnNotFilterable,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var diagnostics: core.Diagnostics = .{};
        try testing.expectError(
            case.expected,
            cache.table().getIndexesWithFilter(
                .{
                    .column = case.column,
                    .operator = case.operator,
                    .value = case.value,
                },
                testing.allocator,
                &diagnostics,
            ),
        );
        try testing.expectEqual(1, diagnostics.size);
    }
}
