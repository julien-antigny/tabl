const std = @import("std");
const Diagnostics = @import("../../../core/diagnostic.zig").Diagnostics;
const Header = @import("../../../core/table/header.zig").Header;
const table_port = @import("../../../core/table/table.zig");
const Table = table_port.Table;
const Freshness = table_port.Freshness;
const Preparation = table_port.Preparation;
const TableError = @import("../../../core/table/errors.zig").TableError;
const Value = @import("../../../core/table/value.zig").Value;
const CacheError = @import("errors.zig").CacheError;
const meta = @import("meta.zig");
const EmptyMask = @import("empty_mask.zig").EmptyMask;
const TextColumn = @import("text_column.zig").TextColumn;
const ValuesColumn = @import("values_column.zig").ValuesColumn;
const Type = @import("../../../core/table/type/type.zig").Type;
const widthOf = @import("block_draft.zig").widthOf;

const page_align = std.heap.page_size_min;
const Bytes = []align(page_align) const u8;
const no_bytes: [0]u8 align(page_align) = .{};
const max_meta_size = 1024 * 1024;

const MappedFile = struct {
    file: std.Io.File,
    map: ?std.Io.File.MemoryMap,

    fn bytes(self: MappedFile) Bytes {
        return if (self.map) |map| map.memory else &no_bytes;
    }
};

const FileName = [32]u8;

/// The files of one column, mapped whole: each block is a slice of them.
const ColumnFiles = struct {
    empty: Bytes,
    values: Bytes = &no_bytes,
    ends: Bytes = &no_bytes,
    bytes: Bytes = &no_bytes,
};

/// Where the next block starts in each file of a column.
const Positions = struct {
    empty: usize = 0,
    values: usize = 0,
    ends: usize = 0,
    bytes: usize = 0,
};

const Block = struct {
    first_row: u32,
    rows: u32,
    columns: []Column,
};

const Column = struct {
    empty: EmptyMask,
    data: union(enum) {
        text: TextColumn,
        values: ValuesColumn,
    },

    fn value(self: Column, row: u32) Value {
        if (self.empty.isEmpty(row)) return .empty;
        return switch (self.data) {
            .text => |text| .{ .text = text.text(row) },
            .values => |values| values.value(row),
        };
    }
};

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

    pub fn table(self: *CacheTable) Table {
        return .{
            .ptr = self,
            .vtable = &.{
                .prepare = prepare,
                .header = header,
                .rowCount = rowCount,
                .value = value,
                .freshness = freshness,
            },
        };
    }

    /// Maps the files of the cache and checks them against its meta.
    /// The cache is already built: there is nothing to prepare from a source.
    fn prepare(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Preparation {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        self.open() catch |err| return self.fail(err, diagnostics);
        return .ready;
    }

    fn header(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Header {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return .{ .names = self.names };
    }

    fn rowCount(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!u32 {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return self.parsed.?.value.rows;
    }

    fn value(ptr: *anyopaque, row: u32, column: usize) Value {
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

    /// The import options the cache was built with, as its meta records them.
    /// Not part of the port: only the adapter that imports compares them.
    pub fn options(
        self: *CacheTable,
        diagnostics: *Diagnostics,
    ) TableError!meta.Options {
        _ = try prepare(self, diagnostics);
        return self.parsed.?.value.options;
    }

    fn startsAtOrBefore(row: u32, block: Block) bool {
        return block.first_row <= row;
    }

    fn freshness(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!Freshness {
        const self: *CacheTable = @ptrCast(@alignCast(ptr));
        _ = try prepare(self, diagnostics);
        return self.compareWithSource() catch |err| self.fail(err, diagnostics);
    }

    fn open(self: *CacheTable) !void {
        if (self.opened) return;
        if (self.open_error) |err| return err;

        self.load() catch |err| {
            self.open_error = err;
            return err;
        };
        self.opened = true;
    }

    fn load(self: *CacheTable) !void {
        const arena = self.arena.allocator();

        const cache_dir = try self.dir.openDir(self.io, self.path, .{});
        self.cache_dir = cache_dir;

        self.current_file = meta.file_name;
        const meta_bytes = cache_dir.readFileAlloc(
            self.io,
            meta.file_name,
            self.allocator,
            .limited(max_meta_size),
        ) catch |err| switch (err) {
            error.FileNotFound => return CacheError.Incomplete,
            else => return err,
        };
        defer self.allocator.free(meta_bytes);

        self.parsed = try meta.parse(self.allocator, meta_bytes);
        const description = self.parsed.?.value;

        const names = try arena.alloc([]const u8, description.columns.len);
        for (description.columns, names) |column, *name| {
            name.* = column.name;
        }
        self.names = names;

        self.files = try arena.alloc(MappedFile, description.columns.len * 3);
        const files = try arena.alloc(ColumnFiles, description.columns.len);
        for (description.columns, files, 0..) |column, *column_files, index| {
            column_files.* = try self.mapColumnFiles(cache_dir, index, column.type);
            try self.checkSizes(index, column.type, description.blocks, column_files.*);
        }

        const positions = try arena.alloc(Positions, description.columns.len);
        @memset(positions, .{});
        self.blocks = try arena.alloc(Block, description.blocks.len);
        for (description.blocks, self.blocks) |block, *loaded| {
            loaded.* = .{
                .first_row = block.first_row,
                .rows = block.rows,
                .columns = try arena.alloc(Column, description.columns.len),
            };
            for (description.columns, block.columns, files, positions, loaded.columns, 0..) |
                column,
                block_column,
                column_files,
                *position,
                *loaded_column,
                index,
            | {
                loaded_column.* = try self.loadColumn(index, column.type, block_column, block.rows, column_files, position);
            }
        }
        std.mem.sort(Block, self.blocks, {}, startsBefore);
    }

    fn mapColumnFiles(self: *CacheTable, cache_dir: std.Io.Dir, index: usize, column_type: Type) !ColumnFiles {
        const empty = try self.mapColumnFile(cache_dir, index, "empty");
        if (column_type != .text) {
            return .{ .empty = empty, .values = try self.mapColumnFile(cache_dir, index, "values") };
        }
        return .{
            .empty = empty,
            .ends = try self.mapColumnFile(cache_dir, index, "ends"),
            .bytes = try self.mapColumnFile(cache_dir, index, "bytes"),
        };
    }

    /// Each file must hold exactly its blocks: they are cut from it next.
    /// On error, `current_file` names the file at fault.
    fn checkSizes(
        self: *CacheTable,
        index: usize,
        column_type: Type,
        blocks: []const meta.Block,
        files: ColumnFiles,
    ) !void {
        var expected: Positions = .{};
        for (blocks) |block| {
            const size = blockSize(column_type, block.rows, block.columns[index]);
            expected.empty += size.empty;
            expected.values += size.values;
            expected.ends += size.ends;
            expected.bytes += size.bytes;
        }

        self.setCurrentFile(index, "empty");
        if (files.empty.len != expected.empty) return CacheError.MaskSizeMismatch;
        if (column_type != .text) {
            self.setCurrentFile(index, "values");
            if (files.values.len != expected.values) return CacheError.SizeMismatch;
            return;
        }
        self.setCurrentFile(index, "ends");
        if (files.ends.len != expected.ends) return CacheError.SizeMismatch;
        self.setCurrentFile(index, "bytes");
        if (files.bytes.len != expected.bytes) return CacheError.SizeMismatch;
    }

    /// Cuts one column of a block from its files, then moves `position`
    /// past it. On error, `current_file` names the file at fault.
    fn loadColumn(
        self: *CacheTable,
        index: usize,
        column_type: Type,
        block_column: meta.BlockColumn,
        rows: u32,
        files: ColumnFiles,
        position: *Positions,
    ) !Column {
        const size = blockSize(column_type, rows, block_column);
        const empty: EmptyMask = try .new(files.empty[position.empty..][0..size.empty], rows);
        position.empty += size.empty;

        if (column_type != .text) {
            const values = files.values[position.values..][0..size.values];
            position.values += size.values;
            return .{ .empty = empty, .data = .{ .values = try .new(values, column_type, rows) } };
        }

        const ends = files.ends[position.ends..][0..size.ends];
        const bytes = files.bytes[position.bytes..][0..size.bytes];
        position.ends += size.ends;
        position.bytes += size.bytes;
        const text = TextColumn.new(ends, bytes, block_column.offset_width.?, rows) catch |err| {
            self.setCurrentFile(index, "ends");
            return err;
        };
        return .{ .empty = empty, .data = .{ .text = text } };
    }

    fn setCurrentFile(self: *CacheTable, index: usize, extension: []const u8) void {
        self.current_file = std.fmt.bufPrint(
            &self.current_file_buffer,
            "{d}.{s}",
            .{ index, extension },
        ) catch unreachable;
    }

    fn mapColumnFile(
        self: *CacheTable,
        cache_dir: std.Io.Dir,
        index: usize,
        extension: []const u8,
    ) !Bytes {
        self.setCurrentFile(index, extension);

        const file = cache_dir.openFile(
            self.io,
            self.current_file,
            .{},
        ) catch |err| switch (err) {
            error.FileNotFound => return CacheError.MissingColumnFile,
            else => return err,
        };
        errdefer file.close(self.io);

        const length = try file.length(self.io);
        const map: ?std.Io.File.MemoryMap = if (length == 0) null else try file.createMemoryMap(self.io, .{
            .len = length,
            .protection = .{ .read = true },
            .populate = false,
        });

        self.files[self.mapped_files] = .{ .file = file, .map = map };
        self.mapped_files += 1;
        return self.files[self.mapped_files - 1].bytes();
    }

    fn compareWithSource(self: *CacheTable) !Freshness {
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

    fn fail(
        self: *CacheTable,
        err: anyerror,
        diagnostics: *Diagnostics,
    ) TableError {
        diagnostics.push(.{
            .layer = .infra,
            .kind = err,
            .message = self.messageOf(err),
            .location = .{ .path = self.locationOf(err) },
        });
        return translate(err);
    }

    fn locationOf(self: *CacheTable, err: anyerror) []const u8 {
        if (err == error.FileNotFound or self.current_file.len == 0) return self.path;
        return std.fmt.bufPrint(
            &self.location_buffer,
            "{s}/{s}",
            .{ self.path, self.current_file },
        ) catch self.path;
    }

    fn messageOf(self: *CacheTable, err: anyerror) []const u8 {
        return switch (err) {
            error.FileNotFound => "cache not found",
            error.OutOfMemory => "out of memory",
            error.Incomplete => "incomplete cache (meta.json is missing)",
            error.NotACache => "not a tabl cache",
            error.UnsupportedVersion => std.fmt.bufPrint(
                &self.message_buffer,
                "unsupported cache version (expected {d})",
                .{meta.current_version},
            ) catch "unsupported cache version",
            error.InvalidMeta => "invalid meta.json",
            error.InvalidOffsetWidth => "invalid offset width",
            error.InvalidBlocks => "invalid blocks",
            error.PathIsNotAbsolute => "source path is not absolute",
            error.MissingColumnFile => "missing column file",
            error.SizeMismatch => "file size does not match meta.json",
            error.MaskSizeMismatch => "empty mask size does not match meta.json",
            error.LastEndMismatch => "value positions do not match the text size",
            else => std.fmt.bufPrint(
                &self.message_buffer,
                "cannot read cache ({t})",
                .{err},
            ) catch "cannot read cache",
        };
    }
};

/// The size of one column of a block in each of its files.
fn blockSize(column_type: Type, rows: u32, block_column: meta.BlockColumn) Positions {
    const empty = (@as(usize, rows) + 7) / 8;
    if (column_type != .text) {
        return .{ .empty = empty, .values = @as(usize, rows) * widthOf(column_type).? };
    }
    return .{
        .empty = empty,
        .ends = @as(usize, rows) * block_column.offset_width.? / 8,
        .bytes = @intCast(block_column.bytes.?),
    };
}

fn startsBefore(_: void, a: Block, b: Block) bool {
    if (a.first_row != b.first_row) return a.first_row < b.first_row;
    return a.rows < b.rows;
}

fn translate(err: anyerror) TableError {
    return switch (err) {
        error.FileNotFound => TableError.NotFound,
        error.OutOfMemory => TableError.OutOfMemory,
        error.NotACache, error.UnsupportedVersion => TableError.Unsupported,
        error.Incomplete,
        error.InvalidMeta,
        error.InvalidOffsetWidth,
        error.InvalidBlocks,
        error.PathIsNotAbsolute,
        error.MissingColumnFile,
        error.SizeMismatch,
        error.MaskSizeMismatch,
        error.LastEndMismatch,
        => TableError.Malformed,
        else => TableError.Unreadable,
    };
}

const testing = std.testing;
const CacheWriter = @import("writer.zig").CacheWriter;
const RowWriter = @import("../../../core/table/row_writer.zig").RowWriter;
const ColumnType = @import("../../../core/table/type/type.zig").ColumnType;

fn importTable(
    dir: std.Io.Dir,
    names: []const []const u8,
    types: []const ColumnType,
    rows: []const []const Value,
) !void {
    try importTableWith(dir, .{ .decimal_mark = .point }, names, types, rows);
}

fn importTableWith(
    dir: std.Io.Dir,
    options: meta.Options,
    names: []const []const u8,
    types: []const ColumnType,
    rows: []const []const Value,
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

    var diagnostics: Diagnostics = .{};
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
    var diagnostics: Diagnostics = .{};

    const names = (try table.header(&diagnostics)).names;
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("age", names[1]);
    try testing.expectEqual(3, try table.rowCount(&diagnostics));

    try testing.expectEqualDeep(Value{ .text = "Paris" }, table.value(0, 0));
    try testing.expectEqualDeep(Value{ .text = "31" }, table.value(0, 1));
    try testing.expectEqualDeep(Value.empty, table.value(1, 0));
    try testing.expectEqualDeep(Value{ .text = "Lyon" }, table.value(2, 0));
    try testing.expectEqualDeep(Value{ .text = "" }, table.value(2, 1));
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
    var diagnostics: Diagnostics = .{};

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
    var diagnostics: Diagnostics = .{};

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

    var cache: CacheTable = .new(testing.io, testing.allocator, tmp.dir, "sales.tabl");
    defer cache.close();
    const table = cache.table();
    var diagnostics: Diagnostics = .{};
    try testing.expectEqual(3, try table.rowCount(&diagnostics));

    const expected = [_][4]Value{
        .{ .{ .integer = -31 }, .{ .decimal = 1.5 }, .{ .boolean = true }, .{ .date = 19797 } },
        .{ .empty, .empty, .empty, .empty },
        .{ .{ .integer = 0 }, .{ .decimal = 0 }, .{ .boolean = false }, .{ .date = -1 } },
    };
    for (expected, 0..) |values, row| {
        for (values, 0..) |expected_value, column| {
            try testing.expectEqualDeep(expected_value, table.value(@intCast(row), column));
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
    var diagnostics: Diagnostics = .{};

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
    var diagnostics: Diagnostics = .{};
    const table_writer = writer.writer();
    try table_writer.header(.{ .names = &.{ "city", "age" } }, &.{ .text, .integer }, &diagnostics);
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    try row_writer.row(.{ .values = &.{ .{ .text = "ab" }, .{ .integer = 4 } } }, &diagnostics);
    try row_writer.endBlock(1, &diagnostics);
    try row_writer.row(.{ .values = &.{ .{ .text = "Paris" }, .{ .integer = 1 } } }, &diagnostics);
    try row_writer.row(.{ .values = &.{ .{ .text = "Lyon" }, .empty } }, &diagnostics);
    try row_writer.row(.{ .values = &.{ .empty, .{ .integer = 3 } } }, &diagnostics);
    try row_writer.endBlock(0, &diagnostics);
    try table_writer.finish(&diagnostics);

    var cache: CacheTable = .new(testing.io, testing.allocator, tmp.dir, "sales.tabl");
    defer cache.close();
    const table = cache.table();
    try testing.expectEqual(4, try table.rowCount(&diagnostics));

    const expected = [_][2]Value{
        .{ .{ .text = "Paris" }, .{ .integer = 1 } },
        .{ .{ .text = "Lyon" }, .empty },
        .{ .empty, .{ .integer = 3 } },
        .{ .{ .text = "ab" }, .{ .integer = 4 } },
    };
    for (expected, 0..) |values, row| {
        errdefer std.debug.print("row: {d}\n", .{row});
        for (values, 0..) |expected_value, column| {
            try testing.expectEqualDeep(expected_value, table.value(@intCast(row), column));
        }
    }
}

/// Writes the parts `first_part`, `first_part + step`, … with its own row writer:
/// part `p` holds the rows `3p` to `3p + 2`.
const WritePartsTask = struct {
    row_writer: RowWriter,
    first_part: usize,
    step: usize,
    parts: usize,
    diagnostics: Diagnostics = .{},
    result: TableError!void = {},

    fn run(self: *WritePartsTask) void {
        self.result = self.writeParts();
    }

    fn writeParts(self: *WritePartsTask) TableError!void {
        var part = self.first_part;
        while (part < self.parts) : (part += self.step) {
            for (0..3) |index| {
                const row: i64 = @intCast(part * 3 + index);
                const city: Value = switch (index) {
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
    var diagnostics: Diagnostics = .{};
    const table_writer = writer.writer();
    try table_writer.header(.{ .names = &.{ "city", "row" } }, &.{ .text, .integer }, &diagnostics);
    const row_writers = try table_writer.rowWriters(4, &diagnostics);

    var tasks: [4]WritePartsTask = undefined;
    for (&tasks, row_writers, 0..) |*task, row_writer, index| {
        task.* = .{ .row_writer = row_writer, .first_part = index, .step = tasks.len, .parts = 10 };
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

    var cache: CacheTable = .new(testing.io, testing.allocator, tmp.dir, "sales.tabl");
    defer cache.close();
    const table = cache.table();
    try testing.expectEqual(30, try table.rowCount(&diagnostics));

    for (0..30) |row| {
        errdefer std.debug.print("row: {d}\n", .{row});
        const city: Value = switch (row % 3) {
            0 => .{ .text = "Paris" },
            1 => .{ .text = "Lyon" },
            else => .empty,
        };
        try testing.expectEqualDeep(city, table.value(@intCast(row), 0));
        try testing.expectEqualDeep(Value{ .integer = @intCast(row) }, table.value(@intCast(row), 1));
    }
}

fn removeCache(dir: std.Io.Dir) !void {
    try dir.deleteTree(testing.io, "sales.tabl");
}

fn removeMeta(dir: std.Io.Dir) !void {
    try dir.deleteFile(testing.io, "sales.tabl/meta.json");
}

fn replaceFormat(dir: std.Io.Dir) !void {
    try dir.writeFile(testing.io, .{
        .sub_path = "sales.tabl/meta.json",
        .data = "{ \"format\": \"other\", \"version\": 1 }",
    });
}

fn replaceVersion(dir: std.Io.Dir) !void {
    try dir.writeFile(testing.io, .{
        .sub_path = "sales.tabl/meta.json",
        .data = "{ \"format\": \"tabl-cache\", \"version\": 2 }",
    });
}

fn removeColumnFile(dir: std.Io.Dir) !void {
    try dir.deleteFile(testing.io, "sales.tabl/0.bytes");
}

fn removeValues(dir: std.Io.Dir) !void {
    try dir.deleteFile(testing.io, "sales.tabl/1.values");
}

fn truncateValues(dir: std.Io.Dir) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/1.values", .data = &.{ 31, 0, 0, 0, 0, 0, 0, 0 } },
    );
}

fn truncateEnds(dir: std.Io.Dir) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/0.ends", .data = &.{ 5, 0, 0, 0 } },
    );
}

fn removeEmptyMask(dir: std.Io.Dir) !void {
    try dir.deleteFile(testing.io, "sales.tabl/0.empty");
}

fn extendEmptyMask(dir: std.Io.Dir) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/1.empty", .data = &.{ 0, 0 } },
    );
}

fn extendBytes(dir: std.Io.Dir) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/0.bytes", .data = "ParisLyonNice" },
    );
}

fn shortenLastEnd(dir: std.Io.Dir) !void {
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/0.ends", .data = &.{ 5, 0, 0, 0, 8, 0, 0, 0 } },
    );
}

test "refuses a damaged cache" {
    const Case = struct {
        name: []const u8,
        damage: *const fn (std.Io.Dir) anyerror!void,
        expected: TableError,
        message: []const u8,
        path: []const u8,
    };

    const cases = [_]Case{
        .{
            .name = "error_no_cache",
            .damage = removeCache,
            .expected = TableError.NotFound,
            .message = "cache not found",
            .path = "sales.tabl",
        },
        .{
            .name = "error_no_meta",
            .damage = removeMeta,
            .expected = TableError.Malformed,
            .message = "incomplete cache (meta.json is missing)",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_not_a_cache",
            .damage = replaceFormat,
            .expected = TableError.Unsupported,
            .message = "not a tabl cache",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_newer_version",
            .damage = replaceVersion,
            .expected = TableError.Unsupported,
            .message = "unsupported cache version (expected 1)",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_missing_column_file",
            .damage = removeColumnFile,
            .expected = TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/0.bytes",
        },
        .{
            .name = "error_missing_values",
            .damage = removeValues,
            .expected = TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/1.values",
        },
        .{
            .name = "error_truncated_values",
            .damage = truncateValues,
            .expected = TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/1.values",
        },
        .{
            .name = "error_missing_empty_mask",
            .damage = removeEmptyMask,
            .expected = TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/0.empty",
        },
        .{
            .name = "error_empty_mask_too_long",
            .damage = extendEmptyMask,
            .expected = TableError.Malformed,
            .message = "empty mask size does not match meta.json",
            .path = "sales.tabl/1.empty",
        },
        .{
            .name = "error_truncated_ends",
            .damage = truncateEnds,
            .expected = TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/0.ends",
        },
        .{
            .name = "error_bytes_longer_than_meta",
            .damage = extendBytes,
            .expected = TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/0.bytes",
        },
        .{
            .name = "error_last_end_before_bytes_end",
            .damage = shortenLastEnd,
            .expected = TableError.Malformed,
            .message = "value positions do not match the text size",
            .path = "sales.tabl/0.ends",
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try importTable(tmp.dir, &.{ "city", "age" }, &.{ .text, .integer }, &.{
            &.{ .{ .text = "Paris" }, .{ .integer = 31 } },
            &.{ .{ .text = "Lyon" }, .{ .integer = 45 } },
        });
        try case.damage(tmp.dir);

        var cache: CacheTable = .new(
            testing.io,
            testing.allocator,
            tmp.dir,
            "sales.tabl",
        );
        defer cache.close();
        var diagnostics: Diagnostics = .{};

        try testing.expectError(
            case.expected,
            cache.table().header(&diagnostics),
        );
        try testing.expectError(
            case.expected,
            cache.table().rowCount(&diagnostics),
        );
        try testing.expectEqual(2, diagnostics.size);
        try testing.expectEqualStrings(
            case.message,
            diagnostics.last().?.message,
        );
        try testing.expectEqualStrings(
            case.path,
            diagnostics.last().?.location.?.path,
        );
    }
}

test "freshness" {
    const Case = struct {
        name: []const u8,
        change: ?[]const u8,
        expected: Freshness,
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
        try importTable(tmp.dir, &.{"city"}, &.{.text}, &.{&.{.{ .text = "Paris" }}});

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
        var diagnostics: Diagnostics = .{};

        try testing.expectEqual(
            case.expected,
            try cache.table().freshness(&diagnostics),
        );
    }
}
