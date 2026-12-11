const std = @import("std");
const core = @import("../../../../core.zig");
const CacheError = @import("../errors.zig").CacheError;
const meta = @import("../meta.zig");
const EmptyMask = @import("../empty_mask.zig").EmptyMask;
const TextColumn = @import("../text_column.zig").TextColumn;
const widthOf = @import("../block_draft.zig").widthOf;
const CacheTable = @import("table.zig").CacheTable;
const Block = @import("block.zig").Block;
const Column = @import("block.zig").Column;
const startsBefore = @import("block.zig").startsBefore;

const page_align = std.heap.page_size_min;
const Bytes = []align(page_align) const u8;
const no_bytes: [0]u8 align(page_align) = .{};

pub const MappedFile = struct {
    file: std.Io.File,
    map: ?std.Io.File.MemoryMap,

    fn bytes(self: MappedFile) Bytes {
        return if (self.map) |map| map.memory else &no_bytes;
    }
};

pub const FileName = [32]u8;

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

pub fn load(table: *CacheTable) !void {
    const arena = table.arena.allocator();

    const cache_dir = try table.dir.openDir(table.io, table.path, .{});
    table.cache_dir = cache_dir;

    table.current_file = meta.file_name;
    table.parsed = try meta.read(table.io, cache_dir, table.allocator);
    const description = table.parsed.?.value;

    const names = try arena.alloc([]const u8, description.columns.len);
    for (description.columns, names) |column, *name| {
        name.* = column.name;
    }
    table.names = names;

    table.files = try arena.alloc(MappedFile, description.columns.len * 3);
    const files = try arena.alloc(ColumnFiles, description.columns.len);
    for (description.columns, files, 0..) |column, *column_files, index| {
        column_files.* = try mapColumnFiles(
            table,
            cache_dir,
            index,
            column.type,
        );
        try checkSizes(
            table,
            index,
            column.type,
            description.blocks,
            column_files.*,
        );
    }

    const positions = try arena.alloc(Positions, description.columns.len);
    @memset(positions, .{});
    table.blocks = try arena.alloc(Block, description.blocks.len);
    for (description.blocks, table.blocks) |block, *loaded| {
        loaded.* = .{
            .first_row = block.first_row,
            .rows = block.rows,
            .columns = try arena.alloc(Column, description.columns.len),
        };
        for (
            description.columns,
            block.columns,
            files,
            positions,
            loaded.columns,
            0..,
        ) |
            column,
            block_column,
            column_files,
            *position,
            *loaded_column,
            index,
        | {
            loaded_column.* = try loadColumn(
                table,
                index,
                column.type,
                block_column,
                block.rows,
                column_files,
                position,
            );
        }
    }
    std.mem.sort(Block, table.blocks, {}, startsBefore);
}

fn mapColumnFiles(
    table: *CacheTable,
    cache_dir: std.Io.Dir,
    index: usize,
    column_type: core.Type,
) !ColumnFiles {
    const empty = try mapColumnFile(table, cache_dir, index, "empty");
    if (column_type != .text) {
        return .{
            .empty = empty,
            .values = try mapColumnFile(table, cache_dir, index, "values"),
        };
    }
    return .{
        .empty = empty,
        .ends = try mapColumnFile(table, cache_dir, index, "ends"),
        .bytes = try mapColumnFile(table, cache_dir, index, "bytes"),
    };
}

/// Each file must hold exactly its blocks: they are cut from it next.
/// On error, `current_file` names the file at fault.
fn checkSizes(
    table: *CacheTable,
    index: usize,
    column_type: core.Type,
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

    setCurrentFile(table, index, "empty");
    if (files.empty.len != expected.empty) return CacheError.MaskSizeMismatch;
    if (column_type != .text) {
        setCurrentFile(table, index, "values");
        if (files.values.len != expected.values) return CacheError.SizeMismatch;
        return;
    }
    setCurrentFile(table, index, "ends");
    if (files.ends.len != expected.ends) return CacheError.SizeMismatch;
    setCurrentFile(table, index, "bytes");
    if (files.bytes.len != expected.bytes) return CacheError.SizeMismatch;
}

/// Cuts one column of a block from its files, then moves `position`
/// past it. On error, `current_file` names the file at fault.
fn loadColumn(
    table: *CacheTable,
    index: usize,
    column_type: core.Type,
    block_column: meta.BlockColumn,
    rows: u32,
    files: ColumnFiles,
    position: *Positions,
) !Column {
    const size = blockSize(column_type, rows, block_column);
    const empty: EmptyMask = try .new(
        files.empty[position.empty..][0..size.empty],
        rows,
    );
    position.empty += size.empty;

    if (column_type != .text) {
        const values = files.values[position.values..][0..size.values];
        position.values += size.values;
        return .{
            .empty = empty,
            .data = .{ .values = try .new(values, column_type, rows) },
        };
    }

    const ends = files.ends[position.ends..][0..size.ends];
    const bytes = files.bytes[position.bytes..][0..size.bytes];
    position.ends += size.ends;
    position.bytes += size.bytes;
    const text = TextColumn.new(
        ends,
        bytes,
        block_column.offset_width.?,
        rows,
    ) catch |err| {
        setCurrentFile(table, index, "ends");
        return err;
    };
    return .{ .empty = empty, .data = .{ .text = text } };
}

fn setCurrentFile(
    table: *CacheTable,
    index: usize,
    extension: []const u8,
) void {
    table.current_file = std.fmt.bufPrint(
        &table.current_file_buffer,
        "{d}.{s}",
        .{ index, extension },
    ) catch unreachable;
}

fn mapColumnFile(
    table: *CacheTable,
    cache_dir: std.Io.Dir,
    index: usize,
    extension: []const u8,
) !Bytes {
    setCurrentFile(table, index, extension);

    const file = cache_dir.openFile(
        table.io,
        table.current_file,
        .{},
    ) catch |err| switch (err) {
        error.FileNotFound => return CacheError.MissingColumnFile,
        else => return err,
    };
    errdefer file.close(table.io);

    const length = try file.length(table.io);
    const map: ?std.Io.File.MemoryMap = if (length == 0)
        null
    else
        try file.createMemoryMap(table.io, .{
            .len = length,
            .protection = .{ .read = true },
            .populate = false,
        });

    table.files[table.mapped_files] = .{ .file = file, .map = map };
    table.mapped_files += 1;
    return table.files[table.mapped_files - 1].bytes();
}

/// The size of one column of a block in each of its files.
fn blockSize(
    column_type: core.Type,
    rows: u32,
    block_column: meta.BlockColumn,
) Positions {
    const empty = (@as(usize, rows) + 7) / 8;
    if (column_type != .text) {
        const width = widthOf(column_type).?;
        return .{ .empty = empty, .values = @as(usize, rows) * width };
    }
    return .{
        .empty = empty,
        .ends = @as(usize, rows) * block_column.offset_width.? / 8,
        .bytes = @intCast(block_column.bytes.?),
    };
}

// Tests

const testing = std.testing;
const importTable = @import("table.zig").importTable;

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
        .{
            .sub_path = "sales.tabl/1.values",
            .data = &.{ 31, 0, 0, 0, 0, 0, 0, 0 },
        },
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
        .{
            .sub_path = "sales.tabl/0.ends",
            .data = &.{ 5, 0, 0, 0, 8, 0, 0, 0 },
        },
    );
}

test "refuses a damaged cache" {
    const Case = struct {
        name: []const u8,
        damage: *const fn (std.Io.Dir) anyerror!void,
        expected: core.TableError,
        message: []const u8,
        path: []const u8,
    };

    const cases = [_]Case{
        .{
            .name = "error_no_cache",
            .damage = removeCache,
            .expected = core.TableError.NotFound,
            .message = "cache not found",
            .path = "sales.tabl",
        },
        .{
            .name = "error_no_meta",
            .damage = removeMeta,
            .expected = core.TableError.Malformed,
            .message = "incomplete cache (meta.json is missing)",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_not_a_cache",
            .damage = replaceFormat,
            .expected = core.TableError.Unsupported,
            .message = "not a tabl cache",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_newer_version",
            .damage = replaceVersion,
            .expected = core.TableError.Unsupported,
            .message = "unsupported cache version (expected 1)",
            .path = "sales.tabl/meta.json",
        },
        .{
            .name = "error_missing_column_file",
            .damage = removeColumnFile,
            .expected = core.TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/0.bytes",
        },
        .{
            .name = "error_missing_values",
            .damage = removeValues,
            .expected = core.TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/1.values",
        },
        .{
            .name = "error_truncated_values",
            .damage = truncateValues,
            .expected = core.TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/1.values",
        },
        .{
            .name = "error_missing_empty_mask",
            .damage = removeEmptyMask,
            .expected = core.TableError.Malformed,
            .message = "missing column file",
            .path = "sales.tabl/0.empty",
        },
        .{
            .name = "error_empty_mask_too_long",
            .damage = extendEmptyMask,
            .expected = core.TableError.Malformed,
            .message = "empty mask size does not match meta.json",
            .path = "sales.tabl/1.empty",
        },
        .{
            .name = "error_truncated_ends",
            .damage = truncateEnds,
            .expected = core.TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/0.ends",
        },
        .{
            .name = "error_bytes_longer_than_meta",
            .damage = extendBytes,
            .expected = core.TableError.Malformed,
            .message = "file size does not match meta.json",
            .path = "sales.tabl/0.bytes",
        },
        .{
            .name = "error_last_end_before_bytes_end",
            .damage = shortenLastEnd,
            .expected = core.TableError.Malformed,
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
        var diagnostics: core.Diagnostics = .{};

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
