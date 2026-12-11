const std = @import("std");
const core = @import("../../../../core.zig");
const meta = @import("../meta.zig");
const Block = @import("block.zig").Block;
const startsAtOrBefore = @import("block.zig").startsAtOrBefore;
const MappedFile = @import("load.zig").MappedFile;
const FileName = @import("load.zig").FileName;
const load = @import("load.zig").load;
const fail = @import("errors.zig").fail;
const filterRows = @import("filter.zig").getIndexesWithFilter;

pub const CacheTable = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    path: []const u8,
    arena: std.heap.ArenaAllocator,
    opened: bool = false,
    open_error: ?anyerror = null,
    cache_dir: ?std.Io.Dir = null,
    parsed: ?std.json.Parsed(meta.Meta) = null,
    names: []const []const u8 = &.{},
    files: []MappedFile = &.{},
    mapped_files: usize = 0,
    /// Sorted by first row.
    blocks: []Block = &.{},
    current_file: []const u8 = "",
    current_file_buffer: FileName = undefined,
    location_buffer: [512]u8 = undefined,
    message_buffer: [128]u8 = undefined,

    pub fn new(
        io: std.Io,
        allocator: std.mem.Allocator,
        dir: std.Io.Dir,
        path: []const u8,
    ) CacheTable {
        return .{
            .io = io,
            .allocator = allocator,
            .dir = dir,
            .path = path,
            .arena = .init(allocator),
        };
    }

    pub fn close(self: *CacheTable) void {
        for (self.files[0..self.mapped_files]) |*mapped| {
            if (mapped.map) |*map| map.destroy(self.io);
            mapped.file.close(self.io);
        }
        if (self.cache_dir) |cache_dir| cache_dir.close(self.io);
        if (self.parsed) |parsed| parsed.deinit();
        self.arena.deinit();
        self.* = .new(self.io, self.allocator, self.dir, self.path);
    }

    pub fn table(self: *CacheTable) core.Table {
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

    /// Maps the files of the cache and checks them against its meta.
    /// The cache is already built: there is nothing to prepare from a source.
    fn prepare(
        ptr: *anyopaque,
        diagnostics: *core.Diagnostics,
    ) core.TableError!core.Preparation {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        self.open() catch |err| return fail(self, err, diagnostics);
        return .ready;
    }

    fn header(
        ptr: *anyopaque,
        diagnostics: *core.Diagnostics,
    ) core.TableError!core.Header {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return .{ .names = self.names };
    }

    fn rowCount(
        ptr: *anyopaque,
        diagnostics: *core.Diagnostics,
    ) core.TableError!u32 {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return self.parsed.?.value.rows;
    }

    fn value(ptr: *anyopaque, row: u32, column: usize) core.Value {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.opened);
        std.debug.assert(column < self.names.len);
        std.debug.assert(row < self.parsed.?.value.rows);

        const block = self.blocks[
            std.sort.partitionPoint(
                Block,
                self.blocks,
                row,
                startsAtOrBefore,
            ) - 1
        ];
        return block.columns[column].value(row - block.first_row);
    }

    /// Runs one task per block, then puts their lists end to end: the blocks
    /// are sorted by first row, so the rows come out in order.
    /// `allocator` must be thread-safe: every task allocates its own list.
    fn getIndexesWithFilter(
        ptr: *anyopaque,
        filter: core.Filter,
        allocator: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) core.TableError![]u32 {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return filterRows(self, filter, allocator, diagnostics);
    }

    /// The import options the cache was built with, as its meta records them.
    /// Not part of the port: only the adapter that imports compares them.
    pub fn options(
        self: *CacheTable,
        diagnostics: *core.Diagnostics,
    ) core.TableError!meta.Options {
        _ = try prepare(self, diagnostics);
        return self.parsed.?.value.options;
    }

    fn freshness(
        ptr: *anyopaque,
        diagnostics: *core.Diagnostics,
    ) core.TableError!core.Freshness {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return self.compareWithSource() catch |err|
            fail(self, err, diagnostics);
    }

    fn open(self: *CacheTable) !void {
        if (self.opened) return;
        if (self.open_error) |err| return err;

        load(self) catch |err| {
            self.open_error = err;
            return err;
        };
        self.opened = true;
    }

    fn compareWithSource(self: *CacheTable) !core.Freshness {
        const source = self.parsed.?.value.source;
        const stat = self.dir.statFile(
            self.io,
            source.path,
            .{},
        ) catch |err| switch (err) {
            error.FileNotFound => return .source_missing,
            else => return err,
        };

        if (stat.size != source.size or
            stat.mtime.nanoseconds != source.modified_ns)
        {
            return .stale;
        }

        return .fresh;
    }
};

// Tests

test {
    _ = @import("block.zig");
    _ = @import("load.zig");
    _ = @import("errors.zig");
    _ = @import("filter.zig");
}

const testing = std.testing;
const CacheWriter = @import("../writer.zig").CacheWriter;

/// Test helper, also used by the tests of `load.zig`.
pub fn importTable(
    dir: std.Io.Dir,
    names: []const []const u8,
    types: []const core.ColumnType,
    rows: []const []const core.Value,
) !void {
    try importTableWith(dir, .{ .decimal_mark = .point }, names, types, rows);
}

fn importTableWith(
    dir: std.Io.Dir,
    options: meta.Options,
    names: []const []const u8,
    types: []const core.ColumnType,
    rows: []const []const core.Value,
) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.csv", .data = "city,age\nParis,31\n" },
    );

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        dir,
        "sales.tabl",
        "sales.csv",
        options,
    );
    defer cache.close();

    var diagnostics: core.Diagnostics = .{};
    const table_writer = cache.writer();
    try table_writer.header(.{ .names = names }, types, &diagnostics);
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    for (rows) |values| {
        try row_writer.row(.{ .values = values }, &diagnostics);
    }
    try row_writer.endBlock(0, &diagnostics);
    try table_writer.finish(&diagnostics);
}

test "reads back every value" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importTable(tmp.dir, &.{ "city", "age" }, &.{ .text, .text }, &.{
        &.{ .{ .text = "Paris" }, .{ .text = "31" } },
        &.{ .empty, .{ .text = "45" } },
        &.{ .{ .text = "Lyon" }, .{ .text = "" } },
    });

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    const table = cache.table();
    var diagnostics: core.Diagnostics = .{};

    const names = (try table.header(&diagnostics)).names;
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("age", names[1]);
    try testing.expectEqual(3, try table.rowCount(&diagnostics));

    try testing.expectEqualDeep(
        core.Value{ .text = "Paris" },
        table.value(0, 0),
    );
    try testing.expectEqualDeep(core.Value{ .text = "31" }, table.value(0, 1));
    try testing.expectEqualDeep(core.Value.empty, table.value(1, 0));
    try testing.expectEqualDeep(
        core.Value{ .text = "Lyon" },
        table.value(2, 0),
    );
    try testing.expectEqualDeep(core.Value{ .text = "" }, table.value(2, 1));
    try testing.expectEqual(.fresh, try table.freshness(&diagnostics));
}

test "options reads the import options of the cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importTableWith(
        tmp.dir,
        .{ .decimal_mark = .comma, .sample_rows = 100 },
        &.{"city"},
        &.{.text},
        &.{&.{.{ .text = "Paris" }}},
    );

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectEqual(
        meta.Options{ .decimal_mark = .comma, .sample_rows = 100 },
        try cache.options(&diagnostics),
    );
}

test "options fails like the table when the cache cannot be opened" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "missing.tabl",
    );
    defer cache.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectError(
        error.NotFound,
        cache.options(&diagnostics),
    );
    try testing.expect(diagnostics.last() != null);
}

test "reads back typed values" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importTable(
        tmp.dir,
        &.{ "age", "price", "paid", "day" },
        &.{ .integer, .decimal, .boolean, .{ .date = .year_month_day_dash } },
        &.{
            &.{
                .{ .integer = -31 },
                .{ .decimal = 1.5 },
                .{ .boolean = true },
                .{ .date = 19797 },
            },
            &.{ .empty, .empty, .empty, .empty },
            &.{
                .{ .integer = 0 },
                .{ .decimal = 0 },
                .{ .boolean = false },
                .{ .date = -1 },
            },
        },
    );

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    const table = cache.table();
    var diagnostics: core.Diagnostics = .{};
    try testing.expectEqual(3, try table.rowCount(&diagnostics));

    const expected = [_][4]core.Value{
        .{
            .{ .integer = -31 },
            .{ .decimal = 1.5 },
            .{ .boolean = true },
            .{ .date = 19797 },
        },
        .{ .empty, .empty, .empty, .empty },
        .{
            .{ .integer = 0 },
            .{ .decimal = 0 },
            .{ .boolean = false },
            .{ .date = -1 },
        },
    };
    for (expected, 0..) |values, row| {
        for (values, 0..) |expected_value, column| {
            try testing.expectEqualDeep(
                expected_value,
                table.value(@intCast(row), column),
            );
        }
    }
}

test "reads a table without rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try importTable(tmp.dir, &.{ "city", "age" }, &.{ .text, .integer }, &.{});

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectEqual(0, try cache.table().rowCount(&diagnostics));
    try testing.expectEqual(
        2,
        (try cache.table().header(&diagnostics)).names.len,
    );
}

test "reads back rows from blocks written out of order, ends unaligned" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var writer: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer writer.close();
    writer.narrow_limit = 6;
    var diagnostics: core.Diagnostics = .{};
    const table_writer = writer.writer();
    try table_writer.header(
        .{ .names = &.{ "city", "age" } },
        &.{ .text, .integer },
        &diagnostics,
    );
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    try row_writer.row(
        .{ .values = &.{ .{ .text = "ab" }, .{ .integer = 4 } } },
        &diagnostics,
    );
    try row_writer.endBlock(1, &diagnostics);
    try row_writer.row(
        .{ .values = &.{ .{ .text = "Paris" }, .{ .integer = 1 } } },
        &diagnostics,
    );
    try row_writer.row(
        .{ .values = &.{ .{ .text = "Lyon" }, .empty } },
        &diagnostics,
    );
    try row_writer.row(
        .{ .values = &.{ .empty, .{ .integer = 3 } } },
        &diagnostics,
    );
    try row_writer.endBlock(0, &diagnostics);
    try table_writer.finish(&diagnostics);

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    const table = cache.table();
    try testing.expectEqual(4, try table.rowCount(&diagnostics));

    const expected = [_][2]core.Value{
        .{ .{ .text = "Paris" }, .{ .integer = 1 } },
        .{ .{ .text = "Lyon" }, .empty },
        .{ .empty, .{ .integer = 3 } },
        .{ .{ .text = "ab" }, .{ .integer = 4 } },
    };
    for (expected, 0..) |values, row| {
        errdefer std.debug.print("row: {d}\n", .{row});
        for (values, 0..) |expected_value, column| {
            try testing.expectEqualDeep(
                expected_value,
                table.value(@intCast(row), column),
            );
        }
    }
}

/// Writes the parts `first_part`, `first_part + step`, … with its own
/// row writer: part `p` holds the rows `3p` to `3p + 2`.
const WritePartsTask = struct {
    row_writer: core.RowWriter,
    first_part: usize,
    step: usize,
    parts: usize,
    diagnostics: core.Diagnostics = .{},
    result: core.TableError!void = {},

    fn run(self: *WritePartsTask) void {
        self.result = self.writeParts();
    }

    fn writeParts(self: *WritePartsTask) core.TableError!void {
        var part = self.first_part;
        while (part < self.parts) : (part += self.step) {
            for (0..3) |index| {
                const row: i64 = @intCast(part * 3 + index);
                const city: core.Value = switch (index) {
                    0 => .{ .text = "Paris" },
                    1 => .{ .text = "Lyon" },
                    else => .empty,
                };
                try self.row_writer.row(
                    .{ .values = &.{ city, .{ .integer = row } } },
                    &self.diagnostics,
                );
            }
            try self.row_writer.endBlock(part, &self.diagnostics);
        }
    }
};

test "reads back rows written by row writers at the same time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var writer: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer writer.close();
    var diagnostics: core.Diagnostics = .{};
    const table_writer = writer.writer();
    try table_writer.header(
        .{ .names = &.{ "city", "row" } },
        &.{ .text, .integer },
        &diagnostics,
    );
    const row_writers = try table_writer.rowWriters(4, &diagnostics);

    var tasks: [4]WritePartsTask = undefined;
    for (&tasks, row_writers, 0..) |*task, row_writer, index| {
        task.* = .{
            .row_writer = row_writer,
            .first_part = index,
            .step = tasks.len,
            .parts = 10,
        };
    }
    var group: std.Io.Group = .init;
    for (&tasks) |*task| {
        group.async(testing.io, WritePartsTask.run, .{task});
    }
    try group.await(testing.io);
    for (tasks) |task| {
        try task.result;
    }
    try table_writer.finish(&diagnostics);

    var cache: CacheTable = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
    );
    defer cache.close();
    const table = cache.table();
    try testing.expectEqual(30, try table.rowCount(&diagnostics));

    for (0..30) |row| {
        errdefer std.debug.print("row: {d}\n", .{row});
        const city: core.Value = switch (row % 3) {
            0 => .{ .text = "Paris" },
            1 => .{ .text = "Lyon" },
            else => .empty,
        };
        try testing.expectEqualDeep(city, table.value(@intCast(row), 0));
        try testing.expectEqualDeep(
            core.Value{ .integer = @intCast(row) },
            table.value(@intCast(row), 1),
        );
    }
}

test "freshness" {
    const Case = struct {
        name: []const u8,
        change: ?[]const u8,
        expected: core.Freshness,
    };

    const cases = [_]Case{
        .{
            .name = "ok_fresh",
            .change = null,
            .expected = .fresh,
        },
        .{
            .name = "ok_stale",
            .change = "city,age\nParis,31\nLyon,45\n",
            .expected = .stale,
        },
        .{
            .name = "ok_source_missing",
            .change = "",
            .expected = .source_missing,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try importTable(
            tmp.dir,
            &.{"city"},
            &.{.text},
            &.{&.{.{ .text = "Paris" }}},
        );

        if (case.change) |data| {
            if (data.len == 0) {
                try tmp.dir.deleteFile(testing.io, "sales.csv");
            } else {
                try tmp.dir.writeFile(
                    testing.io,
                    .{ .sub_path = "sales.csv", .data = data },
                );
            }
        }

        var cache: CacheTable = .new(
            testing.io,
            testing.allocator,
            tmp.dir,
            "sales.tabl",
        );
        defer cache.close();
        var diagnostics: core.Diagnostics = .{};

        try testing.expectEqual(
            case.expected,
            try cache.table().freshness(&diagnostics),
        );
    }
}
