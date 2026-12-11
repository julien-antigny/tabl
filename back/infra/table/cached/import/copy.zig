const std = @import("std");
const core = @import("../../../../core.zig");
const ImportError = @import("errors.zig").ImportError;
const ImportOptions = @import("import.zig").ImportOptions;
const sum = @import("utils.zig").sum;
const Slots = @import("../../parallel.zig").Slots;
const runAll = @import("../../parallel.zig").runAll;

/// What the copy tasks share. Each part is taken by a single task.
const Parts = struct {
    row_readers: []const core.RowReader,
    types: []const core.ColumnType,
    decimal_mark: core.DecimalMark,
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
    row_writer: core.RowWriter,
    values: []core.Value,
    diagnostics: core.Diagnostics = .{},
    failure: ?Failure = null,
    /// Set when the failure is `TypeMismatch`.
    mismatch: Mismatch = undefined,

    const CopyError = core.TableError || error{TypeMismatch};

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

    pub fn run(self: *CopyTask) void {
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
                converted.* = core.convert(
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

/// Runs one task per row writer: each takes the parts one by one.
/// On failure, the error reported is the one of the first part,
/// whatever the order in which the tasks failed.
pub fn copyRows(
    io: std.Io,
    allocator: std.mem.Allocator,
    reader: core.Reader,
    writer: core.Writer,
    options: ImportOptions,
    header: core.Header,
    types: []const core.ColumnType,
    diagnostics: *core.Diagnostics,
) ImportError!u64 {
    const size = try reader.size(diagnostics);
    const count = @max(
        1,
        std.math.divCeil(u64, size, options.block_size) catch unreachable,
    );
    const row_readers = try reader.rowReaders(
        @intCast(count),
        diagnostics,
    );
    const threads = std.math.clamp(
        options.threads,
        1,
        row_readers.len,
    );
    const row_writers = try writer.rowWriters(
        threads,
        diagnostics,
    );

    const part_rows = try allocator.alloc(u64, row_readers.len);
    defer allocator.free(part_rows);
    @memset(part_rows, 0);
    var parts: Parts = .{
        .row_readers = row_readers,
        .types = types,
        .decimal_mark = options.decimal_mark,
        .part_rows = part_rows,
    };

    // Each task writes its values on every row.
    const values: Slots(core.Value) = try .new(allocator, threads, types.len);
    defer values.deinit(allocator);

    const tasks = try allocator.alloc(CopyTask, threads);
    defer allocator.free(tasks);
    for (tasks, row_writers, 0..) |*task, row_writer, index| {
        task.* = .{
            .parts = &parts,
            .row_writer = row_writer,
            .values = values.at(index),
        };
    }

    try runAll(io, tasks);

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

/// Reports a value that does not fit the type inferred from the sample.
/// `row` counts from 1, without the header.
fn mismatch(
    row: u64,
    name: []const u8,
    text: []const u8,
    column_type: core.ColumnType,
    diagnostics: *core.Diagnostics,
) ImportError {
    var buffer: [core.diagnostic.max_message_len]u8 = undefined;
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
