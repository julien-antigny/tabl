const std = @import("std");
const CacheError = @import("errors.zig").CacheError;
const type_module = @import("../../../core/table/type/type.zig");
const Type = type_module.Type;
const DecimalMark = type_module.DecimalMark;

pub const file_name = "meta.json";
pub const format_name = "tabl-cache";
pub const current_version: u32 = 1;
/// A bigger meta is not read: it cannot come from an import.
pub const max_size = 1024 * 1024;

pub const Source = struct {
    path: []const u8,
    size: u64,
    modified_ns: i64,
};

pub const Options = struct {
    decimal_mark: DecimalMark,
    sample_rows: ?u64 = null,
};

pub const Column = struct {
    name: []const u8,
    type: Type,
};

/// A group of rows written one after another in every column file.
/// Blocks are listed in the order of the files, which is not always
/// the order of the rows: `first_row` says where the block starts.
pub const Block = struct {
    first_row: u32,
    rows: u32,
    columns: []const BlockColumn,
};

/// What a block says about one column: only a text column has something.
pub const BlockColumn = struct {
    /// 32 or 64: the size of each end position in `N.ends`.
    offset_width: ?u32 = null,
    /// The size of the texts of the block in `N.bytes`.
    bytes: ?u64 = null,
};

pub const Meta = struct {
    format: []const u8,
    version: u32,
    rows: u32,
    source: Source,
    options: Options,
    columns: []const Column,
    blocks: []const Block,
};

pub fn read(
    io: std.Io,
    cache_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
) !std.json.Parsed(Meta) {
    const bytes = cache_dir.readFileAlloc(
        io,
        file_name,
        allocator,
        .limited(max_size),
    ) catch |err| switch (err) {
        error.FileNotFound => return CacheError.Incomplete,
        else => return err,
    };
    defer allocator.free(bytes);

    return parse(allocator, bytes);
}

pub fn parse(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) CacheError!std.json.Parsed(Meta) {
    try identify(allocator, bytes);

    const parsed = std.json.parseFromSlice(Meta, allocator, bytes, .{
        .allocate = .alloc_always,
    }) catch |err| return fromJson(err);
    errdefer parsed.deinit();

    try check(allocator, parsed.value);
    return parsed;
}

pub fn write(meta: Meta, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try std.json.Stringify.value(meta, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    }, writer);
    try writer.writeByte('\n');
}

fn identify(allocator: std.mem.Allocator, bytes: []const u8) CacheError!void {
    const Envelope = struct {
        format: []const u8 = "",
        version: ?u32 = null,
    };

    const envelope = std.json.parseFromSlice(Envelope, allocator, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| return fromJson(err);
    defer envelope.deinit();

    if (!std.mem.eql(u8, envelope.value.format, format_name)) {
        return CacheError.NotACache;
    }

    const version = envelope.value.version orelse return CacheError.InvalidMeta;
    if (version != current_version) {
        return CacheError.UnsupportedVersion;
    }
}

fn check(allocator: std.mem.Allocator, meta: Meta) CacheError!void {
    for (meta.blocks) |block| {
        if (block.columns.len != meta.columns.len) return CacheError.InvalidBlocks;
        for (meta.columns, block.columns) |column, block_column| {
            try checkBlockColumn(column.type, block_column);
        }
    }
    try checkRowsCovered(allocator, meta.blocks, meta.rows);

    if (!std.fs.path.isAbsolute(meta.source.path)) {
        return CacheError.PathIsNotAbsolute;
    }
}

fn checkBlockColumn(
    column_type: Type,
    block_column: BlockColumn,
) CacheError!void {
    if (column_type != .text) {
        if (block_column.offset_width != null) {
            return CacheError.InvalidOffsetWidth;
        }
        if (block_column.bytes != null) {
            return CacheError.InvalidBlocks;
        }

        return;
    }
    const width = block_column.offset_width orelse return CacheError
        .InvalidOffsetWidth;

    if (width != 32 and width != 64) return CacheError.InvalidOffsetWidth;
    if (block_column.bytes == null) return CacheError.InvalidBlocks;
}

/// Sorted by first row, the blocks follow each other from row 0 to `rows`,
/// without a gap or an overlap.
fn checkRowsCovered(
    allocator: std.mem.Allocator,
    blocks: []const Block,
    rows: u32,
) CacheError!void {
    const sorted = try allocator.dupe(Block, blocks);
    defer allocator.free(sorted);
    std.mem.sort(Block, sorted, {}, startsBefore);

    var next_row: u64 = 0;
    for (sorted) |block| {
        if (block.first_row != next_row) return CacheError.InvalidBlocks;
        next_row += block.rows;
    }
    if (next_row != rows) return CacheError.InvalidBlocks;
}

/// An empty block comes first among blocks starting on the same row.
fn startsBefore(_: void, a: Block, b: Block) bool {
    if (a.first_row != b.first_row) return a.first_row < b.first_row;
    return a.rows < b.rows;
}

fn fromJson(err: std.json.ParseError(std.json.Scanner)) CacheError {
    return switch (err) {
        error.OutOfMemory => CacheError.OutOfMemory,
        else => CacheError.InvalidMeta,
    };
}

test "check" {
    const columns: []const Column = &.{
        .{ .name = "city", .type = .text },
        .{ .name = "age", .type = .integer },
    };
    const city: BlockColumn = .{ .offset_width = 32, .bytes = 10 };
    const valid: Meta = .{
        .format = format_name,
        .version = current_version,
        .rows = 5,
        .source = .{
            .path = "/data/sales.csv",
            .size = 42,
            .modified_ns = 0,
        },
        .options = .{ .decimal_mark = .point },
        .columns = columns,
        .blocks = &.{
            .{ .first_row = 3, .rows = 2, .columns = &.{ city, .{} } },
            .{
                .first_row = 0,
                .rows = 3,
                .columns = &.{ .{ .offset_width = 64, .bytes = 13 }, .{} },
            },
        },
    };

    const Case = struct {
        name: []const u8,
        meta: Meta,
        expected: ?CacheError,
    };

    var no_rows = valid;
    no_rows.rows = 0;
    no_rows.blocks = &.{};

    var empty_blocks = valid;
    empty_blocks.blocks = &.{
        .{ .first_row = 0, .rows = 5, .columns = &.{ city, .{} } },
        .{ .first_row = 0, .rows = 0, .columns = &.{ city, .{} } },
        .{ .first_row = 5, .rows = 0, .columns = &.{ city, .{} } },
    };

    var typed_columns = valid;
    typed_columns.columns = &.{
        .{ .name = "age", .type = .integer },
        .{ .name = "price", .type = .decimal },
        .{ .name = "paid", .type = .boolean },
        .{ .name = "day", .type = .date },
    };
    typed_columns.blocks = &.{
        .{ .first_row = 0, .rows = 5, .columns = &.{ .{}, .{}, .{}, .{} } },
    };

    var gap = valid;
    gap.blocks = &.{
        .{ .first_row = 0, .rows = 2, .columns = &.{ city, .{} } },
        .{ .first_row = 3, .rows = 2, .columns = &.{ city, .{} } },
    };

    var overlap = valid;
    overlap.blocks = &.{
        .{ .first_row = 0, .rows = 3, .columns = &.{ city, .{} } },
        .{ .first_row = 2, .rows = 3, .columns = &.{ city, .{} } },
    };

    var too_few_rows = valid;
    too_few_rows.rows = 6;

    var too_many_rows = valid;
    too_many_rows.rows = 4;

    var missing_column = valid;
    missing_column.blocks = &.{
        .{ .first_row = 0, .rows = 5, .columns = &.{city} },
    };

    var text_without_width = valid;
    text_without_width.blocks = &.{
        .{ .first_row = 0, .rows = 5, .columns = &.{ .{ .bytes = 10 }, .{} } },
    };

    var text_without_bytes = valid;
    text_without_bytes.blocks = &.{
        .{
            .first_row = 0,
            .rows = 5,
            .columns = &.{ .{ .offset_width = 32 }, .{} },
        },
    };

    var bad_width = valid;
    bad_width.blocks = &.{
        .{
            .first_row = 0,
            .rows = 5,
            .columns = &.{ .{ .offset_width = 16, .bytes = 10 }, .{} },
        },
    };

    var integer_with_width = valid;
    integer_with_width.blocks = &.{
        .{
            .first_row = 0,
            .rows = 5,
            .columns = &.{ city, .{ .offset_width = 32 } },
        },
    };

    var integer_with_bytes = valid;
    integer_with_bytes.blocks = &.{
        .{ .first_row = 0, .rows = 5, .columns = &.{ city, .{ .bytes = 10 } } },
    };

    var invalid_path = valid;
    invalid_path.source.path = "sales.csv";

    const cases = [_]Case{
        .{
            .name = "ok_blocks_out_of_order",
            .meta = valid,
            .expected = null,
        },
        .{
            .name = "ok_no_rows",
            .meta = no_rows,
            .expected = null,
        },
        .{
            .name = "ok_empty_blocks",
            .meta = empty_blocks,
            .expected = null,
        },
        .{
            .name = "ok_typed_columns_without_width",
            .meta = typed_columns,
            .expected = null,
        },
        .{
            .name = "error_gap",
            .meta = gap,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_overlap",
            .meta = overlap,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_blocks_miss_rows",
            .meta = too_few_rows,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_blocks_past_rows",
            .meta = too_many_rows,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_block_missing_column",
            .meta = missing_column,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_text_without_offset_width",
            .meta = text_without_width,
            .expected = CacheError.InvalidOffsetWidth,
        },
        .{
            .name = "error_text_without_bytes",
            .meta = text_without_bytes,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_invalid_offset_width",
            .meta = bad_width,
            .expected = CacheError.InvalidOffsetWidth,
        },
        .{
            .name = "error_integer_with_offset_width",
            .meta = integer_with_width,
            .expected = CacheError.InvalidOffsetWidth,
        },
        .{
            .name = "error_integer_with_bytes",
            .meta = integer_with_bytes,
            .expected = CacheError.InvalidBlocks,
        },
        .{
            .name = "error_path_is_not_absolute",
            .meta = invalid_path,
            .expected = CacheError.PathIsNotAbsolute,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        if (case.expected) |expected| {
            try std.testing.expectError(
                expected,
                check(std.testing.allocator, case.meta),
            );
        } else {
            try check(std.testing.allocator, case.meta);
        }
    }
}

test "parse reads a valid meta" {
    const bytes =
        \\{
        \\  "format": "tabl-cache",
        \\  "version": 1,
        \\  "rows": 2,
        \\  "source": { "path": "/data/sales.csv", "size": 42, "modified_ns": -5 },
        \\  "options": { "decimal_mark": "comma", "sample_rows": 100 },
        \\  "columns": [
        \\    { "name": "city", "type": "text" },
        \\    { "name": "age", "type": "integer" }
        \\  ],
        \\  "blocks": [
        \\    { "first_row": 1, "rows": 1, "columns": [{ "offset_width": 64, "bytes": 5 }, {}] },
        \\    { "first_row": 0, "rows": 1, "columns": [{ "offset_width": 32, "bytes": 3 }, {}] }
        \\  ]
        \\}
    ;

    const parsed = try parse(std.testing.allocator, bytes);
    defer parsed.deinit();
    const meta = parsed.value;

    try std.testing.expectEqual(2, meta.rows);
    try std.testing.expectEqualStrings("/data/sales.csv", meta.source.path);
    try std.testing.expectEqual(42, meta.source.size);
    try std.testing.expectEqual(-5, meta.source.modified_ns);
    try std.testing.expectEqual(.comma, meta.options.decimal_mark);
    try std.testing.expectEqual(100, meta.options.sample_rows);
    try std.testing.expectEqual(2, meta.columns.len);
    try std.testing.expectEqualStrings("age", meta.columns[1].name);
    try std.testing.expectEqual(.integer, meta.columns[1].type);
    try std.testing.expectEqual(2, meta.blocks.len);
    try std.testing.expectEqual(1, meta.blocks[0].first_row);
    try std.testing.expectEqual(64, meta.blocks[0].columns[0].offset_width);
    try std.testing.expectEqual(5, meta.blocks[0].columns[0].bytes);
    try std.testing.expectEqual(null, meta.blocks[0].columns[1].offset_width);
    try std.testing.expectEqual(null, meta.blocks[0].columns[1].bytes);
}

test "parse fails" {
    const Case = struct {
        name: []const u8,
        bytes: []const u8,
        expected: CacheError,
    };

    const cases = [_]Case{
        .{
            .name = "error_not_json",
            .bytes = "hello",
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_truncated",
            .bytes = "{ \"format\": \"tabl-cache\", \"version\": 1, \"rows\": 2",
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_format_checked_before_version",
            .bytes = "{ \"format\": \"other\", \"version\": 7 }",
            .expected = CacheError.NotACache,
        },
        .{
            .name = "error_no_format",
            .bytes = "{ \"name\": \"package\", \"version\": 1 }",
            .expected = CacheError.NotACache,
        },
        .{
            .name = "error_no_version",
            .bytes = "{ \"format\": \"tabl-cache\" }",
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_newer_version_with_new_fields",
            .bytes = "{ \"format\": \"tabl-cache\", \"version\": 2, \"blocks\": 8 }",
            .expected = CacheError.UnsupportedVersion,
        },
        .{
            .name = "error_missing_source",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [] }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_source_without_size",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_size_is_text",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": "abc", "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_columns_not_a_list",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": 3,
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_missing_blocks",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_column_without_name",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "blocks": [],
            \\  "columns": [ { "type": "text" } ],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_unknown_type",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "blocks": [],
            \\  "columns": [ { "name": "city", "type": "color" } ],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_unknown_field",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [], "blocks": [], "extra": true,
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_missing_options",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [], "blocks": [],
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_unknown_decimal_mark",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 0, "columns": [], "blocks": [],
            \\  "options": { "decimal_mark": "dot" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_too_many_rows",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 4294967296, "columns": [],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidMeta,
        },
        .{
            .name = "error_check_after_parse",
            .bytes =
            \\{ "format": "tabl-cache", "version": 1, "rows": 1,
            \\  "columns": [ { "name": "city", "type": "text" } ],
            \\  "blocks": [ { "first_row": 0, "rows": 1, "columns": [{ "offset_width": 16, "bytes": 0 }] } ],
            \\  "options": { "decimal_mark": "point" },
            \\  "source": { "path": "/a.csv", "size": 0, "modified_ns": 0 } }
            ,
            .expected = CacheError.InvalidOffsetWidth,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectError(
            case.expected,
            parse(std.testing.allocator, case.bytes),
        );
    }
}

test "write then parse gives the same meta" {
    const meta: Meta = .{
        .format = format_name,
        .version = current_version,
        .rows = 3,
        .source = .{
            .path = "/data/sales.csv",
            .size = 1234,
            .modified_ns = 1764001234123456789,
        },
        .options = .{ .decimal_mark = .comma },
        .columns = &.{
            .{ .name = "say \"hi\"", .type = .text },
            .{ .name = "age", .type = .integer },
        },
        .blocks = &.{
            .{
                .first_row = 2,
                .rows = 1,
                .columns = &.{ .{ .offset_width = 64, .bytes = 7 }, .{} },
            },
            .{
                .first_row = 0,
                .rows = 2,
                .columns = &.{ .{ .offset_width = 32, .bytes = 9 }, .{} },
            },
        },
    };

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(meta, &writer);

    const parsed = try parse(std.testing.allocator, writer.buffered());
    defer parsed.deinit();

    try std.testing.expectEqualDeep(meta, parsed.value);
    try std.testing.expect(
        std.mem.indexOf(u8, writer.buffered(), "null") == null,
    );
}
