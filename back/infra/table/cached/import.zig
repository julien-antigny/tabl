const std = @import("std");
const Diagnostics = @import("../../../core/diagnostic.zig").Diagnostics;
const max_message_len = @import("../../../core/diagnostic.zig").max_message_len;
const Row = @import("../../../core/table/row.zig").Row;
const Value = @import("../../../core/table/value.zig").Value;
const Reader = @import("../../../core/table/reader.zig").Reader;
const RowReader = @import("../../../core/table/row_reader.zig").RowReader;
const RowWriter = @import("../../../core/table/row_writer.zig").RowWriter;
const Writer = @import("../../../core/table/writer.zig").Writer;
const MockReader = @import("../../../core/table/reader_mock.zig").MockReader;
const MockWriter = @import("../../../core/table/writer_mock.zig").MockWriter;
const TableError = @import("../../../core/table/errors.zig").TableError;
const ImportError = @import("errors.zig").ImportError;
const Header = @import("../../../core/table/header.zig").Header;
const ColumnType = @import("../../../core/table/type/type.zig").ColumnType;
const DecimalMark = @import("../../../core/table/type/type.zig").DecimalMark;
const Candidates = @import("../../../core/table/type/inference.zig").Candidates;
const TypeInference = @import("../../../core/table/type/inference.zig").TypeInference;
const convert = @import("../../../core/table/type/convert.zig").convert;

pub const Summary = struct {
    rows: u64,
    columns: usize,
};

pub const ImportOptions = struct {
    /// The one used by the decimals of the whole source.
    decimal_mark: DecimalMark = .point,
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
    reader: Reader,
    writer: Writer,
    options: ImportOptions,

    pub fn new(reader: Reader, writer: Writer, options: ImportOptions) Import {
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
        diagnostics: *Diagnostics,
    ) ImportError!Summary {
        return self.importTable(io, allocator, diagnostics) catch |err|
            fail(err, diagnostics);
    }

    fn importTable(
        self: Import,
        io: std.Io,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) ImportError!Summary {
        const header = try self.reader.header(diagnostics);

        const types = try allocator.alloc(ColumnType, header.names.len);
        defer allocator.free(types);
        try self.inferTypes(io, allocator, types, diagnostics);

        try self.writer.header(header, types, diagnostics);
        const rows = try self.copyRows(
            io,
            allocator,
            header,
            types,
            diagnostics,
        );
        try self.writer.finish(diagnostics);

        return .{ .rows = rows, .columns = header.names.len };
    }

    /// Runs one task per row reader, then merges what each has observed.
    fn inferTypes(
        self: Import,
        io: std.Io,
        allocator: std.mem.Allocator,
        types: []ColumnType,
        diagnostics: *Diagnostics,
    ) ImportError!void {
        const count = if (self.options.sample_rows == null)
            self.options.threads
        else
            1;

        const row_readers = try self.reader.rowReaders(count, diagnostics);

        // Each task writes its candidates on every row: they start on their
        // own cache line, so that two cores never write to the same one.
        const columns = types.len;
        const stride = std.mem.alignForward(
            usize,
            columns,
            std.atomic.cache_line,
        );
        const candidates = try allocator.alignedAlloc(
            Candidates,
            .fromByteUnits(std.atomic.cache_line),
            row_readers.len * stride,
        );
        defer allocator.free(candidates);
        @memset(candidates, .{});

        const tasks = try allocator.alloc(InferTask, row_readers.len);
        defer allocator.free(tasks);
        for (tasks, row_readers, 0..) |*task, row_reader, index| {
            task.* = .{
                .row_reader = row_reader,
                .inference = .new(
                    candidates[index * stride ..][0..columns],
                    self.options.decimal_mark,
                ),
                .sample_rows = self.options.sample_rows orelse std.math.maxInt(u64),
            };
        }

        var group: std.Io.Group = .init;
        for (tasks) |*task| {
            group.async(io, InferTask.run, .{task});
        }
        try group.await(io);

        for (tasks) |*task| {
            if (task.failure) |failure| {
                diagnostics.append(&task.diagnostics);
                return failure;
            }
        }

        for (tasks[1..]) |task| {
            tasks[0].inference.merge(task.inference);
        }
        tasks[0].inference.result(types);
    }

    /// Runs one task per row writer: each takes the parts one by one.
    /// On failure, the error reported is the one of the first part,
    /// whatever the order in which the tasks failed.
    fn copyRows(
        self: Import,
        io: std.Io,
        allocator: std.mem.Allocator,
        header: Header,
        types: []const ColumnType,
        diagnostics: *Diagnostics,
    ) ImportError!u64 {
        const size = try self.reader.size(diagnostics);
        const count = @max(
            1,
            std.math.divCeil(u64, size, self.options.block_size) catch unreachable,
        );
        const row_readers = try self.reader.rowReaders(
            @intCast(count),
            diagnostics,
        );
        const threads = std.math.clamp(
            self.options.threads,
            1,
            row_readers.len,
        );
        const row_writers = try self.writer.rowWriters(
            threads,
            diagnostics,
        );

        const part_rows = try allocator.alloc(u64, row_readers.len);
        defer allocator.free(part_rows);
        @memset(part_rows, 0);
        var parts: Parts = .{
            .row_readers = row_readers,
            .types = types,
            .decimal_mark = self.options.decimal_mark,
            .part_rows = part_rows,
        };

        // Each task writes its values on every row: they start on their
        // own cache line, so that two cores never write to the same one.
        const stride = std.mem.alignForward(
            usize,
            types.len,
            std.atomic.cache_line,
        );
        const values = try allocator.alignedAlloc(
            Value,
            .fromByteUnits(std.atomic.cache_line),
            threads * stride,
        );
        defer allocator.free(values);

        const tasks = try allocator.alloc(CopyTask, threads);
        defer allocator.free(tasks);
        for (tasks, row_writers, 0..) |*task, row_writer, index| {
            task.* = .{
                .parts = &parts,
                .row_writer = row_writer,
                .values = values[index * stride ..][0..types.len],
            };
        }

        var group: std.Io.Group = .init;
        for (tasks) |*task| {
            group.async(io, CopyTask.run, .{task});
        }
        try group.await(io);

        const failed_part = parts.failed_part.load(.monotonic);
        for (tasks) |*task| {
            const failure = task.failure orelse continue;
            if (failure.part != failed_part) continue;
            if (failure.err == error.TypeMismatch) {
                const at = task.mismatch;
                const rows_before = sum(part_rows[0..failed_part]);
                return mismatch(
                    rows_before + at.row + 1,
                    header.names[at.column],
                    at.text,
                    types[at.column],
                    diagnostics,
                );
            }
            diagnostics.append(&task.diagnostics);
            return failure.err;
        }
        return sum(part_rows);
    }
};

fn sum(values: []const u64) u64 {
    var total: u64 = 0;
    for (values) |value| {
        total += value;
    }
    return total;
}

/// What the copy tasks share. Each part is taken by a single task.
const Parts = struct {
    row_readers: []const RowReader,
    types: []const ColumnType,
    decimal_mark: DecimalMark,
    /// The next part to take.
    next: std.atomic.Value(usize) = .init(0),
    /// The first part that failed: the parts after it are not taken anymore,
    /// the parts before it are still copied to the end.
    failed_part: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    /// The rows of each part, written by the task of the part:
    /// read once every task has ended.
    part_rows: []u64,
};

/// One thread of the copy: it converts the rows of the parts it takes,
/// then writes them with its own row writer.
const CopyTask = struct {
    parts: *Parts,
    row_writer: RowWriter,
    values: []Value,
    diagnostics: Diagnostics = .{},
    failure: ?Failure = null,
    /// Set when the failure is `TypeMismatch`.
    mismatch: Mismatch = undefined,

    const CopyError = TableError || error{TypeMismatch};

    const Failure = struct {
        part: usize,
        err: CopyError,
    };

    /// A value that does not fit the sample, found in the failed part.
    /// `text` stays valid: the row reader of the part is not read anymore.
    const Mismatch = struct {
        row: u64,
        column: usize,
        text: []const u8,
    };

    fn run(self: *CopyTask) void {
        const parts = self.parts;
        while (true) {
            const part = parts.next.fetchAdd(1, .monotonic);
            if (part >= parts.row_readers.len) return;
            if (part > parts.failed_part.load(.monotonic)) return;

            self.copyPart(part) catch |err| {
                self.failure = .{ .part = part, .err = err };
                _ = parts.failed_part.fetchMin(part, .monotonic);
                return;
            };
        }
    }

    fn copyPart(self: *CopyTask, part: usize) CopyError!void {
        const parts = self.parts;
        const row_reader = parts.row_readers[part];
        var rows: u64 = 0;
        while (try row_reader.next(&self.diagnostics)) |row| {
            for (
                row.values,
                parts.types,
                self.values,
                0..,
            ) |value, column_type, *converted, column| {
                converted.* = convert(
                    value,
                    column_type,
                    parts.decimal_mark,
                ) orelse {
                    self.mismatch = .{
                        .row = rows,
                        .column = column,
                        .text = value.text,
                    };
                    return error.TypeMismatch;
                };
            }
            try self.row_writer.row(
                .{ .values = self.values },
                &self.diagnostics,
            );
            rows += 1;
        }
        try self.row_writer.endBlock(part, &self.diagnostics);
        parts.part_rows[part] = rows;
    }
};

/// One part of the inference, run on its own thread:
/// it only touches its own fields.
const InferTask = struct {
    row_reader: RowReader align(std.atomic.cache_line),
    inference: TypeInference,
    sample_rows: u64,
    diagnostics: Diagnostics = .{},
    failure: ?TableError = null,

    fn run(self: *InferTask) void {
        var rows: u64 = 0;
        while (rows < self.sample_rows) : (rows += 1) {
            const row = self.row_reader.next(&self.diagnostics) catch |err| {
                self.failure = err;
                return;
            } orelse return;
            self.inference.observe(row.values);
        }
    }
};

/// Reports a value that does not fit the type inferred from the sample.
/// `row` counts from 1, without the header.
fn mismatch(
    row: u64,
    name: []const u8,
    text: []const u8,
    column_type: ColumnType,
    diagnostics: *Diagnostics,
) ImportError {
    var buffer: [max_message_len]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buffer,
        "row {d}, column \"{s}\": \"{s}\" is not of type {t}, inferred from the sample",
        .{ row, name, text, std.meta.activeTag(column_type) },
    ) catch "a value is not of the type inferred from the sample";
    diagnostics.push(.{
        .layer = .infra,
        .kind = error.TypeMismatch,
        .message = message,
    });
    return error.TypeMismatch;
}

fn fail(err: ImportError, diagnostics: *Diagnostics) ImportError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        .message = "cannot import the table",
        .cause = diagnostics.last(),
    });
    return err;
}

test "run copies every row" {
    var reader: MockReader = .{
        .names = &.{ "name", "city" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "Alice" }, .{ .text = "Paris" } } },
            .{ .values = &.{ .{ .text = "Bob" }, .empty } },
        },
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

    const summary = try Import.new(reader.reader(), writer.writer(), .{}).run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqual(Summary{ .rows = 2, .columns = 2 }, summary);
    try std.testing.expectEqual(0, diagnostics.size);
    try std.testing.expectEqualStrings("city", writer.names[1]);
    try std.testing.expectEqual(2, (try writer.rows()).len);
    try std.testing.expectEqualDeep(Value{ .text = "Bob" }, (try writer.rows())[1][0]);
    try std.testing.expectEqualDeep(Value.empty, (try writer.rows())[1][1]);
    try std.testing.expect(writer.finished);
}

test "run converts the values to the inferred types" {
    var reader: MockReader = .{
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
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

    _ = try Import.new(reader.reader(), writer.writer(), .{}).run(
        std.testing.io,
        std.testing.allocator,
        &diagnostics,
    );

    try std.testing.expectEqualDeep(
        &[_]ColumnType{ .integer, .text, .{ .date = .day_month_year_slash } },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]Value{ .{ .integer = 1 }, .{ .text = "Paris" }, .{ .date = 1 } },
        (try writer.rows())[0],
    );
    try std.testing.expectEqualDeep(
        &[_]Value{ .{ .integer = 2 }, .empty, .empty },
        (try writer.rows())[1],
    );
}

test "run reads decimals with a comma" {
    var reader: MockReader = .{
        .names = &.{ "price", "code" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "1,5" }, .{ .text = "1.5" } } },
            .{ .values = &.{ .{ .text = "2" }, .{ .text = "2" } } },
        },
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
        &[_]ColumnType{ .decimal, .text },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]Value{ .{ .decimal = 1.5 }, .{ .text = "1.5" } },
        (try writer.rows())[0],
    );
    try std.testing.expectEqualDeep(
        &[_]Value{ .{ .decimal = 2 }, .{ .text = "2" } },
        (try writer.rows())[1],
    );
}

test "run infers the types from the sample only" {
    var reader: MockReader = .{
        .names = &.{ "id", "note" },
        .rows = &.{
            .{ .values = &.{ .{ .text = "1" }, .empty } },
            .{ .values = &.{ .{ .text = "2" }, .{ .text = "3" } } },
        },
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
        &[_]ColumnType{ .integer, .text },
        writer.types,
    );
    try std.testing.expectEqualDeep(
        &[_]Value{ .{ .integer = 2 }, .{ .text = "3" } },
        (try writer.rows())[1],
    );
}

test "run stops on a value that does not fit the sample" {
    var reader: MockReader = .{
        .names = &.{"age"},
        .rows = &.{
            .{ .values = &.{.{ .text = "31" }} },
            .{ .values = &.{.{ .text = "N/A" }} },
        },
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
    const rows = [_]Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2.5" }} },
        .{ .values = &.{.{ .text = "3" }} },
    };
    var reader: MockReader = .{
        .names = &.{"price"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

    _ = try Import.new(reader.reader(), writer.writer(), .{ .threads = 2 })
        .run(std.testing.io, std.testing.allocator, &diagnostics);

    try std.testing.expectEqualDeep(&[_]ColumnType{.decimal}, writer.types);
    try std.testing.expectEqual(3, (try writer.rows()).len);
    try std.testing.expectEqualDeep(
        &[_]Value{.{ .decimal = 1 }},
        (try writer.rows())[0],
    );
}

test "run writes one block for each part of block_size bytes" {
    const rows = [_]Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
    };
    var reader: MockReader = .{
        .names = &.{"id"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
        .bytes = 20,
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
        &[_]Value{.{ .integer = 3 }},
        (try writer.rows())[2],
    );
}

test "run reports the failure of a part" {
    const rows = [_]Row{
        .{ .values = &.{.{ .text = "a" }} },
        .{ .values = &.{.{ .text = "b" }} },
    };
    var reader: MockReader = .{
        .names = &.{"name"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..] },
        .failure = error.Malformed,
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
        reader_failure: ?TableError,
        writer_failure: ?MockWriter.Failure,
        expected: TableError,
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

        var reader: MockReader = .{
            .names = &.{"name"},
            .rows = &.{.{ .values = &.{.{ .text = "Alice" }} }},
            .failure = case.reader_failure,
        };
        var writer: MockWriter = .new(std.testing.allocator);
        defer writer.deinit();
        writer.failure = case.writer_failure;
        var diagnostics: Diagnostics = .{};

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
    const rows = [_]Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
        .{ .values = &.{.{ .text = "4" }} },
        .{ .values = &.{.{ .text = "5" }} },
        .{ .values = &.{.{ .text = "6" }} },
    };
    var reader: MockReader = .{
        .names = &.{"id"},
        .rows = &rows,
        .parts = &.{ rows[0..1], rows[1..3], rows[3..3], rows[3..5], rows[5..] },
        .bytes = 50,
    };
    var writer: MockWriter = .new(std.testing.allocator);
    defer writer.deinit();
    var diagnostics: Diagnostics = .{};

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
            &[_]Value{.{ .integer = @intCast(id) }},
            values,
        );
    }
    try std.testing.expect(writer.finished);
}

test "run reports the first mismatch of the source, with its row" {
    const Case = struct {
        name: []const u8,
        rows: []const Row,
        parts: []const []const Row,
        expected: []const u8,
    };

    const one = [_]Row{
        .{ .values = &.{.{ .text = "1" }} },
        .{ .values = &.{.{ .text = "2" }} },
        .{ .values = &.{.{ .text = "3" }} },
        .{ .values = &.{.{ .text = "4" }} },
        .{ .values = &.{.{ .text = "x" }} },
    };
    const two = [_]Row{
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

        var reader: MockReader = .{
            .names = &.{"id"},
            .rows = case.rows,
            .parts = case.parts,
            .bytes = 10 * case.parts.len,
        };
        var writer: MockWriter = .new(std.testing.allocator);
        defer writer.deinit();
        var diagnostics: Diagnostics = .{};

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
