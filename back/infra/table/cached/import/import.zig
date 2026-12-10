const std = @import("std");
const core = @import("../../../../core.zig");
const ImportError = @import("errors.zig").ImportError;
const fail = @import("errors.zig").fail;
const inferTypes = @import("infer.zig").inferTypes;
const copyRows = @import("copy.zig").copyRows;

pub const Summary = struct {
    rows: u64,
    columns: usize,
};

pub const ImportOptions = struct {
    /// The one used by the decimals of the whole source.
    decimal_mark: core.DecimalMark = .point,
    /// How many rows the types are inferred from: null reads every row.
    /// A value after the sample that does not fit its type stops the import.
    sample_rows: ?u64 = null,
    /// How many threads read the rows, each on its own parts.
    /// With a sample, a single thread infers the types from it.
    threads: usize = 1,
    /// About how many bytes of the source make one block of the table.
    block_size: u64 = 8 * 1024 * 1024,
};

pub const Import = struct {
    reader: core.Reader,
    writer: core.Writer,
    options: ImportOptions,

    pub fn new(
        reader: core.Reader,
        writer: core.Writer,
        options: ImportOptions,
    ) Import {
        return .{ .reader = reader, .writer = writer, .options = options };
    }

    /// Reads the source twice: once to infer the type of each column,
    /// then again to write every row with its values converted,
    /// one block for each part of about `block_size` bytes.
    /// `io` runs the threads of both reads: `allocator` must be thread-safe.
    pub fn run(
        self: Import,
        io: std.Io,
        allocator: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) ImportError!Summary {
        return self.importTable(io, allocator, diagnostics) catch |err|
            fail(err, diagnostics);
    }

    fn importTable(
        self: Import,
        io: std.Io,
        allocator: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) ImportError!Summary {
        const header = try self.reader.header(diagnostics);

        const types = try allocator.alloc(core.ColumnType, header.names.len);
        defer allocator.free(types);
        try inferTypes(
            io,
            allocator,
            self.reader,
            self.options,
            types,
            diagnostics,
        );

        try self.writer.header(header, types, diagnostics);
        const rows = try copyRows(
            io,
            allocator,
            self.reader,
            self.writer,
            self.options,
            header,
            types,
            diagnostics,
        );
        try self.writer.finish(diagnostics);

        return .{ .rows = rows, .columns = header.names.len };
    }
};

test "run copies every row" {
    var reader: core.MockReader = .{
        .names = &.{ "name", "city" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "Alice" }, .{ .text = "Paris" } } },
            .{ .values = &.{ .{ .text = "Bob" }, .empty } },
        },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    const summary = try Import.new(reader.reader(), writer.writer(), .{}).run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqual(Summary{ .rows = 2, .columns = 2 }, summary);
    try std.testing.expectEqual(0, diagnostics.size);
    try std.testing.expectEqualStrings("city", writer.names[1]);
    try std.testing.expectEqual(2, (try writer.rows()).len);
    try std.testing.expectEqualDeep(core.Value{ .text = "Bob" }, (try writer.rows())[1][0]);
    try std.testing.expectEqualDeep(core.Value.empty, (try writer.rows())[1][1]);
    try std.testing.expect(writer.finished);
}

test "run converts the values to the inferred types" {
    var reader: core.MockReader = .{
        .names = &.{ "id", "city", "day" },
        .rows = &.{
            .{
                .values = &.{
                    .{ .text = "1" },
                    .{ .text = "Paris" },
                    .{ .text = "02/01/1970" },
                },
            },
            .{ .values = &.{ .{ .text = "2" }, .empty, .empty } },
        },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    _ = try Import.new(reader.reader(), writer.writer(), .{}).run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqualDeep(
        &[_]core.ColumnType{ .integer, .text, .{ .date = .day_month_year_slash } },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]core.Value{ .{ .integer = 1 }, .{ .text = "Paris" }, .{ .date = 1 } },
        (try writer.rows())[0],
    );
    try std.testing.expectEqualDeep(
        &[_]core.Value{ .{ .integer = 2 }, .empty, .empty },
        (try writer.rows())[1],
    );
}

test "run reads decimals with a comma" {
    var reader: core.MockReader = .{
        .names = &.{ "price", "code" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "1,5" }, .{ .text = "1.5" } } },
            .{ .values = &.{ .{ .text = "2" }, .{ .text = "2" } } },
        },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    _ = try Import.new(
        reader.reader(),
        writer.writer(),
        .{ .decimal_mark = .comma },
    ).run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqualDeep(
        &[_]core.ColumnType{ .decimal, .text },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]core.Value{ .{ .decimal = 1.5 }, .{ .text = "1.5" } },
        (try writer.rows())[0],
    );
    try std.testing.expectEqualDeep(
        &[_]core.Value{ .{ .decimal = 2 }, .{ .text = "2" } },
        (try writer.rows())[1],
    );
}

test "run infers the types from the sample only" {
    var reader: core.MockReader = .{
        .names = &.{ "id", "note" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "1" }, .empty } },
            .{ .values = &.{ .{ .text = "2" }, .{ .text = "3" } } },
        },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    const summary = try Import.new(
        reader.reader(),
        writer.writer(),
        .{ .sample_rows = 1 },
    )
        .run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqual(2, summary.rows);
    try std.testing.expectEqualDeep(
        &[_]core.ColumnType{ .integer, .text },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]core.Value{ .{ .integer = 2 }, .{ .text = "3" } },
        (try writer.rows())[1],
    );
}

test "run stops on a value that does not fit the sample" {
    var reader: core.MockReader = .{
        .names = &.{"age"},
        .rows = &.{
            .{ .values = &.{.{ .text = "31" }} },
            .{ .values = &.{.{ .text = "N/A" }} },
        },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    try std.testing.expectError(
        error.TypeMismatch,
        Import.new(reader.reader(), writer.writer(), .{ .sample_rows = 1 })
            .run(std.testing.io, std.testing.allocator, &diagnostics),
    );

    try std.testing.expect(!writer.finished);
    try std.testing.expectEqual(0, (try writer.rows()).len);
    try std.testing.expectEqual(2, diagnostics.size);
    const cause = diagnostics.last().?.cause.?;
    try std.testing.expectEqual(.infra, cause.layer);
    try std.testing.expectEqualStrings(
        "row 2, column \"age\": \"N/A\" is not of type integer, inferred from the sample",
        cause.message,
    );
}

test "run infers the types on every part" {
    const rows = [_]core.Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2.5" }} },
        .{ .values = &.{.{ .text = "3" }} },
    };
    var reader: core.MockReader = .{
        .names = &.{"price"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    _ = try Import.new(reader.reader(), writer.writer(), .{ .threads = 2 })
        .run(std.testing.io, std.testing.allocator, &diagnostics);

    try std.testing.expectEqualDeep(&[_]core.ColumnType{.decimal}, writer.types);
    try std.testing.expectEqual(3, (try writer.rows()).len);
    try std.testing.expectEqualDeep(
        &[_]core.Value{.{ .decimal = 1 }},
        (try writer.rows())[0],
    );
}

test "run writes one block for each part of block_size bytes" {
    const rows = [_]core.Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
    };
    var reader: core.MockReader = .{
        .names = &.{"id"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
        .bytes = 20,
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    const summary = try Import.new(
        reader.reader(),
        writer.writer(),
        .{ .block_size = 10 },
    )
        .run(std.testing.io, std.testing.allocator, &diagnostics);

    try std.testing.expectEqual(3, summary.rows);
    try std.testing.expectEqual(2, writer.blocks.items.len);
    try std.testing.expectEqual(0, writer.blocks.items[0].part);
    try std.testing.expectEqual(1, writer.blocks.items[0].rows.len);
    try std.testing.expectEqual(1, writer.blocks.items[1].part);
    try std.testing.expectEqual(2, writer.blocks.items[1].rows.len);
    try std.testing.expectEqualDeep(
        &[_]core.Value{.{ .integer = 3 }},
        (try writer.rows())[2],
    );
}

test "run reports the failure of a part" {
    const rows = [_]core.Row{
        .{ .values = &.{.{ .text = "a" }} },
        .{ .values = &.{.{ .text = "b" }} },
    };
    var reader: core.MockReader = .{
        .names = &.{"name"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
        .failure = error.Malformed,
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    try std.testing.expectError(
        error.Malformed,
        Import.new(reader.reader(), writer.writer(), .{ .threads = 2 })
            .run(std.testing.io, std.testing.allocator, &diagnostics),
    );

    try std.testing.expectEqual(0, (try writer.rows()).len);
    try std.testing.expectEqual(2, diagnostics.size);
    const latest = diagnostics.last().?;
    try std.testing.expectEqual(.infra, latest.layer);
    try std.testing.expectEqualStrings("mock failure", latest.cause.?.message);
}

test "run stops on a failure and does not finish" {
    const Case = struct {
        name: []const u8,
        reader_failure: ?core.TableError,
        writer_failure: ?core.MockWriter.Failure,
        expected: core.TableError,
        written_rows: usize,
    };

    const cases = [_]Case{
        .{
            .name = "error_reader",
            .reader_failure = error.Malformed,
            .writer_failure = null,
            .expected = error.Malformed,
            .written_rows = 0,
        },
        .{
            .name = "error_writer_header",
            .reader_failure = null,
            .writer_failure = .{ .call = .header, .err = error.Unwritable },
            .expected = error.Unwritable,
            .written_rows = 0,
        },
        .{
            .name = "error_writer_row_writers",
            .reader_failure = null,
            .writer_failure = .{ .call = .row_writers, .err = error.Unwritable },
            .expected = error.Unwritable,
            .written_rows = 0,
        },
        .{
            .name = "error_writer_end_block",
            .reader_failure = null,
            .writer_failure = .{ .call = .end_block, .err = error.Unwritable },
            .expected = error.Unwritable,
            .written_rows = 0,
        },
        .{
            .name = "error_writer_row",
            .reader_failure = null,
            .writer_failure = .{ .call = .row, .err = error.Unwritable },
            .expected = error.Unwritable,
            .written_rows = 0,
        },
        .{
            .name = "error_writer_finish",
            .reader_failure = null,
            .writer_failure = .{ .call = .finish, .err = error.Unwritable },
            .expected = error.Unwritable,
            .written_rows = 1,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var reader: core.MockReader = .{
            .names = &.{"name"},
            .rows = &.{.{ .values = &.{.{ .text = "Alice" }} }},
            .failure = case.reader_failure,
        };
        var writer: core.MockWriter = .new(std.testing.allocator);
        defer writer.deinit();
        writer.failure = case.writer_failure;
        var diagnostics: core.Diagnostics = .{};

        try std.testing.expectError(
            case.expected,
            Import.new(reader.reader(), writer.writer(), .{}).run(
                std.testing.io,
                std.testing.allocator,
                &diagnostics,
            ),
        );

        try std.testing.expect(!writer.finished);
        try std.testing.expectEqual(case.written_rows, (try writer.rows()).len);
        try std.testing.expectEqual(2, diagnostics.size);
        const latest = diagnostics.last().?;
        try std.testing.expectEqual(.infra, latest.layer);
        try std.testing.expectEqual(.infra, latest.cause.?.layer);
    }
}

test "run copies the parts on several threads" {
    const rows = [_]core.Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
        .{ .values = &.{.{ .text = "4" }} },
        .{ .values = &.{.{ .text = "5" }} },
        .{ .values = &.{.{ .text = "6" }} },
    };
    var reader: core.MockReader = .{
        .names = &.{"id"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..3], rows[3..3], rows[3..5], rows[5..] },
        .bytes = 50,
    };
    var writer: core.MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: core.Diagnostics = .{};

    const summary = try Import.new(
        reader.reader(),
        writer.writer(),
        .{ .threads = 3, .block_size = 10 },
    )
        .run(std.testing.io, std.testing.allocator, &diagnostics);

    try std.testing.expectEqual(6, summary.rows);
    try std.testing.expectEqual(5, writer.blocks.items.len);
    const written = try writer.rows();
    try std.testing.expectEqual(6, written.len);
    for (written, 1..) |values, id| {
        errdefer std.debug.print("id: {d}\n", .{id});
        try std.testing.expectEqualDeep(
            &[_]core.Value{.{ .integer = @intCast(id) }},
            values,
        );
    }
    try std.testing.expect(writer.finished);
}

test "run reports the first mismatch of the source, with its row" {
    const Case = struct {
        name: []const u8,
        rows: []const core.Row,
        parts: []const []const core.Row,
        expected: []const u8,
    };

    const one = [_]core.Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
        .{ .values = &.{.{ .text = "4" }} },
        .{ .values = &.{.{ .text = "x" }} },
    };
    const two = [_]core.Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "x" }} },
        .{ .values = &.{.{ .text = "3" }} },
        .{ .values = &.{.{ .text = "y" }} },
    };

    const cases = [_]Case{
        .{
            .name = "error_in_last_part",
            .rows = &one,
            .parts = &.{ one[0..2], one[2..3], one[3..] },
            .expected = "row 5, column \"id\": \"x\" is not of type integer, inferred from the sample",
        },
        .{
            .name = "error_in_two_parts_first_reported",
            .rows = &two,
            .parts = &.{ two[0..1], two[1..3], two[3..4], two[4..] },
            .expected = "row 3, column \"id\": \"x\" is not of type integer, inferred from the sample",
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var reader: core.MockReader = .{
            .names = &.{"id"},
            .rows = case.rows,
            .parts = case.parts,
            .bytes = 10 * case.parts.len,
        };
        var writer: core.MockWriter = .new(std.testing.allocator);
        defer writer.deinit();
        var diagnostics: core.Diagnostics = .{};

        try std.testing.expectError(
            error.TypeMismatch,
            Import.new(
                reader.reader(),
                writer.writer(),
                .{ .sample_rows = 1, .threads = 4, .block_size = 10 },
            )
                .run(std.testing.io, std.testing.allocator, &diagnostics),
        );

        try std.testing.expect(!writer.finished);
        try std.testing.expectEqual(2, diagnostics.size);
        try std.testing.expectEqualStrings(
            case.expected,
            diagnostics.last().?.cause.?.message,
        );
    }
}
