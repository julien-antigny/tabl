const std = @import("std");
const Diagnostics = @import("../../../core/diagnostic.zig").Diagnostics;
const Header = @import("../../../core/table/header.zig").Header;
const Type = @import("../../../core/table/type/type.zig").Type;
const ColumnType = @import("../../../core/table/type/type.zig").ColumnType;
const Row = @import("../../../core/table/row.zig").Row;
const Value = @import("../../../core/table/value.zig").Value;
const Writer = @import("../../../core/table/writer.zig").Writer;
const RowWriter = @import("../../../core/table/row_writer.zig").RowWriter;
const TableError = @import("../../../core/table/errors.zig").TableError;
const meta = @import("meta.zig");
const BlockDraft = @import("block_draft.zig").BlockDraft;
const ColumnDraft = @import("block_draft.zig").ColumnDraft;

/// A column file that only grows: each block is written at its end.
const AppendFile = struct {
    file: std.Io.File,
    size: u64 = 0,

    fn create(
        io: std.Io,
        dir: std.Io.Dir,
        index: usize,
        extension: []const u8,
    ) !AppendFile {
        var buffer: [32]u8 = undefined;
        const name = std.fmt.bufPrint(
            &buffer,
            "{d}.{s}",
            .{ index, extension },
        ) catch unreachable;
        return .{ .file = try dir.createFile(io, name, .{}) };
    }

    fn close(self: AppendFile, io: std.Io) void {
        self.file.close(io);
    }

    /// Takes the next `len` bytes of the file and returns where they start.
    fn reserve(self: *AppendFile, len: usize) u64 {
        const offset = self.size;
        self.size += len;
        return offset;
    }

    fn write(self: AppendFile, io: std.Io, bytes: []const u8, offset: u64) !void {
        try self.file.writePositionalAll(io, bytes, offset);
    }
};

/// Where one column of a block starts in each of its files:
/// `data` is in `N.values` or `N.ends`, `bytes` in `N.bytes`.
const ColumnOffsets = struct {
    empty: u64 = 0,
    data: u64 = 0,
    bytes: u64 = 0,
};

/// The files of one column: `N.empty`, then `N.values` or `N.ends` and `N.bytes`.
const ColumnFiles = struct {
    empty: AppendFile,
    data: Data,

    const Data = union(enum) {
        values: AppendFile,
        text: struct { ends: AppendFile, bytes: AppendFile },
    };

    fn create(
        io: std.Io,
        dir: std.Io.Dir,
        index: usize,
        column_type: Type,
    ) !ColumnFiles {
        const empty: AppendFile = try .create(io, dir, index, "empty");
        errdefer empty.close(io);
        if (column_type != .text) {
            return .{
                .empty = empty,
                .data = .{ .values = try .create(io, dir, index, "values") },
            };
        }
        const ends: AppendFile = try .create(io, dir, index, "ends");
        errdefer ends.close(io);
        const bytes: AppendFile = try .create(io, dir, index, "bytes");
        return .{
            .empty = empty,
            .data = .{ .text = .{ .ends = ends, .bytes = bytes } },
        };
    }

    fn close(self: ColumnFiles, io: std.Io) void {
        self.empty.close(io);
        switch (self.data) {
            .values => |values| values.close(io),
            .text => |text| {
                text.ends.close(io);
                text.bytes.close(io);
            },
        }
    }

    /// Takes the place of one column of a block at the end of the files.
    fn reserve(self: *ColumnFiles, draft: ColumnDraft) ColumnOffsets {
        const empty = self.empty.reserve(draft.empty.items.len);
        return switch (self.data) {
            .values => |*values| .{
                .empty = empty,
                .data = values.reserve(draft.data.values.bytes.items.len),
            },
            .text => |*text| .{
                .empty = empty,
                .data = text.ends.reserve(draft.data.text.ends.items.len),
                .bytes = text.bytes.reserve(draft.data.text.bytes.items.len),
            },
        };
    }

    /// Writes one column of a block at the place taken by `reserve`.
    fn write(
        self: ColumnFiles,
        io: std.Io,
        draft: ColumnDraft,
        offsets: ColumnOffsets,
    ) !void {
        try self.empty.write(io, draft.empty.items, offsets.empty);
        switch (self.data) {
            .values => |values| try values.write(
                io,
                draft.data.values.bytes.items,
                offsets.data,
            ),
            .text => |text| {
                try text.ends.write(io, draft.data.text.ends.items, offsets.data);
                try text.bytes.write(io, draft.data.text.bytes.items, offsets.bytes);
            },
        }
    }
};

/// A block written in the files, before its first row is known.
const WrittenBlock = struct {
    part: usize,
    block: meta.Block,
};

pub const CacheWriter = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    path: []const u8,
    source_path: []const u8,
    /// Written in `meta.json`, to tell a cache imported with other options.
    options: meta.Options,
    narrow_limit: u64 = std.math.maxInt(u32),
    arena: std.heap.ArenaAllocator,
    cache_dir: ?std.Io.Dir = null,
    columns: []ColumnFiles = &.{},
    opened_columns: usize = 0,
    names: []const []const u8 = &.{},
    types: []Type = &.{},
    source: meta.Source = .{ .path = "", .size = 0, .modified_ns = 0 },
    cache_row_writers: []CacheRowWriter = &.{},
    row_writers: []RowWriter = &.{},
    /// Guards what the row writers share: the file sizes, `blocks` and `arena`.
    mutex: std.Io.Mutex = .init,
    /// In the order of the files.
    blocks: std.ArrayList(WrittenBlock) = .empty,
    finished: bool = false,

    pub fn new(
        io: std.Io,
        allocator: std.mem.Allocator,
        dir: std.Io.Dir,
        path: []const u8,
        source_path: []const u8,
        options: meta.Options,
    ) CacheWriter {
        return .{
            .io = io,
            .allocator = allocator,
            .dir = dir,
            .path = path,
            .source_path = source_path,
            .options = options,
            .arena = .init(allocator),
        };
    }

    pub fn close(self: *CacheWriter) void {
        for (self.columns[0..self.opened_columns]) |column| {
            column.close(self.io);
        }
        if (self.cache_dir) |cache_dir| {
            cache_dir.close(self.io);
        }
        for (self.cache_row_writers) |*cache_row_writer| {
            cache_row_writer.draft.deinit();
        }
        self.arena.deinit();
        self.* = .new(
            self.io,
            self.allocator,
            self.dir,
            self.path,
            self.source_path,
            self.options,
        );
    }

    pub fn writer(self: *CacheWriter) Writer {
        return .{
            .ptr = self,
            .vtable = &.{
                .header = header,
                .rowWriters = rowWriters,
                .finish = finish,
            },
        };
    }

    fn header(
        ptr: *anyopaque,
        value: Header,
        types: []const ColumnType,
        diagnostics: *Diagnostics,
    ) TableError!void {
        const self: *CacheWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.cache_dir == null);
        std.debug.assert(types.len == value.names.len);
        self.prepare(value.names, types) catch |err| return self.fail(err, diagnostics);
    }

    fn rowWriters(
        ptr: *anyopaque,
        count: usize,
        diagnostics: *Diagnostics,
    ) TableError![]const RowWriter {
        const self: *CacheWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.cache_dir != null and self.cache_row_writers.len == 0);
        self.createRowWriters(count) catch |err| return self.fail(err, diagnostics);
        return self.row_writers;
    }

    fn finish(ptr: *anyopaque, diagnostics: *Diagnostics) TableError!void {
        const self: *CacheWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.cache_dir != null and !self.finished);
        self.writeMeta() catch |err| return self.fail(err, diagnostics);
        self.finished = true;
    }

    fn prepare(
        self: *CacheWriter,
        names: []const []const u8,
        types: []const ColumnType,
    ) !void {
        const arena = self.arena.allocator();
        const stat = try self.dir.statFile(self.io, self.source_path, .{});
        self.source = .{
            .path = try self.dir.realPathFileAlloc(self.io, self.source_path, arena),
            .size = stat.size,
            .modified_ns = std.math.cast(i64, stat.mtime.nanoseconds) orelse return error.Overflow,
        };
        self.names = try copyTexts(arena, names);
        self.types = try arena.alloc(Type, types.len);
        for (types, self.types) |column_type, *copied| {
            copied.* = std.meta.activeTag(column_type);
        }

        const cache_dir = try self.dir.createDirPathOpen(self.io, self.path, .{});
        self.cache_dir = cache_dir;
        cache_dir.deleteFile(self.io, meta.file_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        self.columns = try arena.alloc(ColumnFiles, names.len);
        for (self.columns, self.types, 0..) |*column, column_type, index| {
            column.* = try .create(self.io, cache_dir, index, column_type);
            self.opened_columns += 1;
        }
    }

    fn createRowWriters(self: *CacheWriter, count: usize) !void {
        const arena = self.arena.allocator();
        const cache_row_writers = try arena.alloc(CacheRowWriter, count);
        self.row_writers = try arena.alloc(RowWriter, count);
        for (cache_row_writers, self.row_writers, 0..) |*cache_row_writer, *row_writer, created| {
            errdefer for (cache_row_writers[0..created]) |*done| done.draft.deinit();
            cache_row_writer.* = .{
                .cache = self,
                .draft = try .new(self.allocator, self.types),
                .offsets = try arena.alloc(ColumnOffsets, self.columns.len),
            };
            cache_row_writer.draft.narrow_limit = self.narrow_limit;
            row_writer.* = cache_row_writer.rowWriter();
        }
        self.cache_row_writers = cache_row_writers;
    }

    /// Takes the place of the block at the end of the files, then writes it
    /// there: only the first part holds the lock, so the row writers write
    /// their blocks at the same time.
    fn writeBlock(
        self: *CacheWriter,
        part: usize,
        draft: *const BlockDraft,
        offsets: []ColumnOffsets,
    ) !void {
        try self.reserveBlock(part, draft, offsets);
        for (self.columns, draft.columns, offsets) |files, column_draft, column_offsets| {
            try files.write(self.io, column_draft, column_offsets);
        }
    }

    /// Fills `offsets` with the place of each column, then notes the block.
    fn reserveBlock(
        self: *CacheWriter,
        part: usize,
        draft: *const BlockDraft,
        offsets: []ColumnOffsets,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const arena = self.arena.allocator();
        const block_columns = try arena.alloc(meta.BlockColumn, self.columns.len);
        for (
            self.columns,
            draft.columns,
            block_columns,
            offsets,
            0..,
        ) |*files, column_draft, *block_column, *column_offsets, index| {
            column_offsets.* = files.reserve(column_draft);
            block_column.* = draft.blockColumn(index);
        }
        try self.blocks.append(arena, .{
            .part = part,
            .block = .{ .first_row = 0, .rows = draft.rows, .columns = block_columns },
        });
    }

    /// Orders the blocks by part to give each its first row,
    /// then writes `meta.json`.
    fn writeMeta(self: *CacheWriter) !void {
        const arena = self.arena.allocator();
        const by_part = try arena.alloc(*WrittenBlock, self.blocks.items.len);
        for (by_part, self.blocks.items) |*pointer, *written| {
            pointer.* = written;
        }
        std.mem.sort(*WrittenBlock, by_part, {}, partBefore);

        var rows: u64 = 0;
        for (by_part) |written| {
            written.block.first_row = std.math.cast(u32, rows) orelse return error.TooManyRows;
            rows += written.block.rows;
        }

        const blocks = try arena.alloc(meta.Block, self.blocks.items.len);
        for (blocks, self.blocks.items) |*block, written| {
            block.* = written.block;
        }
        const columns = try arena.alloc(meta.Column, self.columns.len);
        for (columns, self.names, self.types) |*column, name, column_type| {
            column.* = .{ .name = name, .type = column_type };
        }

        const file = try self.cache_dir.?.createFile(
            self.io,
            meta.file_name,
            .{},
        );
        defer file.close(self.io);

        var buffer: [4096]u8 = undefined;
        var file_writer: std.Io.File.Writer = .init(file, self.io, &buffer);
        meta.write(.{
            .format = meta.format_name,
            .version = meta.current_version,
            .rows = std.math.cast(u32, rows) orelse return error.TooManyRows,
            .source = self.source,
            .options = self.options,
            .columns = columns,
            .blocks = blocks,
        }, &file_writer.interface) catch return file_writer.err orelse error.WriteFailed;
        try file_writer.flush();
    }

    /// Several row writers can fail at the same time: the message is built
    /// on the stack, and `push` copies it.
    fn fail(
        self: *CacheWriter,
        err: anyerror,
        diagnostics: *Diagnostics,
    ) TableError {
        var buffer: [128]u8 = undefined;
        diagnostics.push(.{
            .layer = .infra,
            .kind = err,
            .message = messageOf(err, &buffer),
            .location = .{
                .path = if (err == error.FileNotFound) self.source_path else self.path,
            },
        });
        return translate(err);
    }

    fn messageOf(err: anyerror, buffer: []u8) []const u8 {
        return switch (err) {
            error.FileNotFound => "source file not found",
            error.OutOfMemory => "out of memory",
            error.NoSpaceLeft => "no space left on device",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            error.TooManyRows => "too many rows (at most 4294967295)",
            else => std.fmt.bufPrint(
                buffer,
                "cannot write cache ({t})",
                .{err},
            ) catch "cannot write cache",
        };
    }
};

fn partBefore(_: void, a: *WrittenBlock, b: *WrittenBlock) bool {
    return a.part < b.part;
}

/// One row writer: it fills its own draft, written as a block by `endBlock`.
/// Each thread has its own, so only `writeBlock` touches what they share.
/// It starts on its own cache line: its draft changes on every row.
const CacheRowWriter = struct {
    cache: *CacheWriter align(std.atomic.cache_line),
    draft: BlockDraft,
    offsets: []ColumnOffsets,

    fn rowWriter(self: *CacheRowWriter) RowWriter {
        return .{
            .ptr = self,
            .vtable = &.{ .row = row, .endBlock = endBlock },
        };
    }

    fn row(
        ptr: *anyopaque,
        value: Row,
        diagnostics: *Diagnostics,
    ) TableError!void {
        const self: *CacheRowWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(!self.cache.finished);
        std.debug.assert(value.values.len == self.draft.columns.len);
        self.draft.append(value.values) catch |err| return self.cache.fail(err, diagnostics);
    }

    fn endBlock(
        ptr: *anyopaque,
        part: usize,
        diagnostics: *Diagnostics,
    ) TableError!void {
        const self: *CacheRowWriter = @ptrCast(@alignCast(ptr));
        std.debug.assert(!self.cache.finished);
        self.cache.writeBlock(
            part,
            &self.draft,
            self.offsets,
        ) catch |err| return self.cache.fail(
            err,
            diagnostics,
        );
        self.draft.clear();
    }
};

fn translate(err: anyerror) TableError {
    return switch (err) {
        error.FileNotFound => TableError.NotFound,
        error.OutOfMemory => TableError.OutOfMemory,
        else => TableError.Unwritable,
    };
}

fn copyTexts(
    allocator: std.mem.Allocator,
    texts: []const []const u8,
) ![]const []const u8 {
    const copies = try allocator.alloc([]const u8, texts.len);
    for (texts, copies) |text, *copied| {
        copied.* = try allocator.dupe(u8, text);
    }
    return copies;
}

const testing = std.testing;

fn writeTable(
    cache: *CacheWriter,
    names: []const []const u8,
    types: []const ColumnType,
    rows: []const []const Value,
) !void {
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

fn expectFile(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

test "writes the files described in FORMAT.md" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "sales.csv",
        .data = "city,age\nParis,31\nLyon,45\n,\n",
    });

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .comma, .sample_rows = 100 },
    );
    defer cache.close();
    try writeTable(
        &cache,
        &.{ "city", "age" },
        &.{ .text, .integer },
        &.{
            &.{ .{ .text = "Paris" }, .{ .integer = 31 } },
            &.{ .{ .text = "Lyon" }, .{ .integer = 45 } },
            &.{ .empty, .empty },
        },
    );

    try expectFile(tmp.dir, "sales.tabl/0.bytes", "ParisLyon");
    try expectFile(tmp.dir, "sales.tabl/0.ends", &.{ 5, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0 });
    try expectFile(tmp.dir, "sales.tabl/0.empty", &.{0x04});
    try expectFile(tmp.dir, "sales.tabl/1.values", &.{
        0x1F, 0, 0, 0, 0, 0, 0, 0,
        0x2D, 0, 0, 0, 0, 0, 0, 0,
        0,    0, 0, 0, 0, 0, 0, 0,
    });
    try expectFile(tmp.dir, "sales.tabl/1.empty", &.{0x04});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(testing.io, "sales.tabl/1.ends", .{}),
    );

    const bytes = try tmp.dir.readFileAlloc(
        testing.io,
        "sales.tabl/meta.json",
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(bytes);
    const parsed = try meta.parse(testing.allocator, bytes);
    defer parsed.deinit();

    try testing.expectEqual(3, parsed.value.rows);
    try testing.expectEqual(28, parsed.value.source.size);
    try testing.expectEqual(.comma, parsed.value.options.decimal_mark);
    try testing.expectEqual(100, parsed.value.options.sample_rows);
    try testing.expect(
        std.mem.endsWith(u8, parsed.value.source.path, "/sales.csv"),
    );
    try testing.expectEqual(.text, parsed.value.columns[0].type);
    try testing.expectEqualStrings("age", parsed.value.columns[1].name);
    try testing.expectEqual(.integer, parsed.value.columns[1].type);
    try testing.expectEqual(1, parsed.value.blocks.len);
    try testing.expectEqual(3, parsed.value.blocks[0].rows);
    try testing.expectEqual(32, parsed.value.blocks[0].columns[0].offset_width);
    try testing.expectEqual(null, parsed.value.blocks[0].columns[1].offset_width);
}

test "writes every fixed-width type" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();
    try writeTable(
        &cache,
        &.{ "price", "day", "paid" },
        &.{ .decimal, .{ .date = .year_month_day_dash }, .boolean },
        &.{
            &.{ .{ .decimal = 1.5 }, .{ .date = -1 }, .{ .boolean = true } },
            &.{ .empty, .empty, .empty },
        },
    );

    try expectFile(tmp.dir, "sales.tabl/0.values", &.{
        0, 0, 0, 0, 0, 0, 0xF8, 0x3F,
        0, 0, 0, 0, 0, 0, 0,    0,
    });
    try expectFile(
        tmp.dir,
        "sales.tabl/1.values",
        &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 },
    );
    try expectFile(tmp.dir, "sales.tabl/2.values", &.{ 1, 0 });
    try expectFile(tmp.dir, "sales.tabl/0.empty", &.{0x02});
    try expectFile(tmp.dir, "sales.tabl/1.empty", &.{0x02});
    try expectFile(tmp.dir, "sales.tabl/2.empty", &.{0x02});
}

test "writes no meta.json until finish" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.csv", .data = "city\nParis\n" },
    );
    try tmp.dir.createDirPath(testing.io, "sales.tabl");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "sales.tabl/meta.json", .data = "{}" },
    );

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();
    var diagnostics: Diagnostics = .{};
    const table_writer = cache.writer();
    try table_writer.header(.{ .names = &.{"city"} }, &.{.text}, &diagnostics);
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    try row_writer.row(.{ .values = &.{.{ .text = "Paris" }} }, &diagnostics);
    try row_writer.endBlock(0, &diagnostics);

    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(testing.io, "sales.tabl/meta.json", .{}),
    );
}

test "widens a column past the narrow limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();
    cache.narrow_limit = 6;
    try writeTable(
        &cache,
        &.{ "city", "age" },
        &.{ .text, .text },
        &.{
            &.{ .{ .text = "Paris" }, .{ .text = "31" } },
            &.{ .{ .text = "Lyon" }, .{ .text = "45" } },
        },
    );

    try expectFile(
        tmp.dir,
        "sales.tabl/0.ends",
        &.{ 5, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0 },
    );
    try expectFile(tmp.dir, "sales.tabl/1.ends", &.{ 2, 0, 0, 0, 4, 0, 0, 0 });

    const bytes = try tmp.dir.readFileAlloc(
        testing.io,
        "sales.tabl/meta.json",
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(bytes);
    const parsed = try meta.parse(testing.allocator, bytes);
    defer parsed.deinit();

    try testing.expectEqual(64, parsed.value.blocks[0].columns[0].offset_width);
    try testing.expectEqual(32, parsed.value.blocks[0].columns[1].offset_width);
}

test "writes a mask spanning several bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();

    const paris: []const Value = &.{.{ .text = "Paris" }};
    const empty: []const Value = &.{.empty};
    try writeTable(
        &cache,
        &.{"city"},
        &.{.text},
        &.{
            empty,
            paris,
            paris,
            paris,
            paris,
            paris,
            paris,
            paris,
            empty,
            empty,
        },
    );

    try expectFile(tmp.dir, "sales.tabl/0.empty", &.{ 0x01, 0x03 });
}

test "writes the blocks one after another and orders them by part" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sales.csv", .data = "" });

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "sales.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();
    var diagnostics: Diagnostics = .{};
    const table_writer = cache.writer();
    try table_writer.header(.{ .names = &.{"city"} }, &.{.text}, &diagnostics);
    const row_writer = (try table_writer.rowWriters(1, &diagnostics))[0];
    try row_writer.row(.{ .values = &.{.{ .text = "Lille" }} }, &diagnostics);
    try row_writer.row(.{ .values = &.{.{ .text = "Brest" }} }, &diagnostics);
    try row_writer.endBlock(1, &diagnostics);
    try row_writer.row(.{ .values = &.{.{ .text = "Paris" }} }, &diagnostics);
    try row_writer.row(.{ .values = &.{.empty} }, &diagnostics);
    try row_writer.endBlock(0, &diagnostics);
    try table_writer.finish(&diagnostics);

    try expectFile(tmp.dir, "sales.tabl/0.bytes", "LilleBrestParis");
    try expectFile(tmp.dir, "sales.tabl/0.ends", &.{ 5, 0, 0, 0, 10, 0, 0, 0, 5, 0, 0, 0, 5, 0, 0, 0 });
    try expectFile(tmp.dir, "sales.tabl/0.empty", &.{ 0x00, 0x02 });

    const bytes = try tmp.dir.readFileAlloc(
        testing.io,
        "sales.tabl/meta.json",
        testing.allocator,
        .unlimited,
    );
    defer testing.allocator.free(bytes);
    const parsed = try meta.parse(testing.allocator, bytes);
    defer parsed.deinit();

    try testing.expectEqual(4, parsed.value.rows);
    try testing.expectEqualDeep(&[_]meta.Block{
        .{ .first_row = 2, .rows = 2, .columns = &.{.{ .offset_width = 32, .bytes = 10 }} },
        .{ .first_row = 0, .rows = 2, .columns = &.{.{ .offset_width = 32, .bytes = 5 }} },
    }, parsed.value.blocks);
}

test "fails when the source is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var cache: CacheWriter = .new(
        testing.io,
        testing.allocator,
        tmp.dir,
        "sales.tabl",
        "missing.csv",
        .{ .decimal_mark = .point },
    );
    defer cache.close();
    var diagnostics: Diagnostics = .{};

    try testing.expectError(
        error.NotFound,
        cache.writer().header(.{ .names = &.{"city"} }, &.{.text}, &diagnostics),
    );
    try testing.expectEqual(1, diagnostics.size);
    try testing.expectEqualStrings(
        "source file not found",
        diagnostics.last().?.message,
    );
    try testing.expectEqualStrings(
        "missing.csv",
        diagnostics.last().?.location.?.path,
    );
}
