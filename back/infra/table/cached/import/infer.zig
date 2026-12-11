const std = @import("std");
const core = @import("../../../../core.zig");
const ImportError = @import("errors.zig").ImportError;
const ImportOptions = @import("import.zig").ImportOptions;
const Slots = @import("../../parallel.zig").Slots;
const runAll = @import("../../parallel.zig").runAll;

/// One part of the inference, run on its own thread:
/// it only touches its own fields.
const InferTask = struct {
    row_reader: core.RowReader align(std.atomic.cache_line),
    inference: core.TypeInference,
    sample_rows: u64,
    diagnostics: core.Diagnostics = .{},
    failure: ?core.TableError = null,

    pub fn run(self: *InferTask) void {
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

/// Runs one task per row reader, then merges what each has observed.
pub fn inferTypes(
    io: std.Io,
    allocator: std.mem.Allocator,
    reader: core.Reader,
    options: ImportOptions,
    types: []core.ColumnType,
    diagnostics: *core.Diagnostics,
) ImportError!void {
    const count = if (options.sample_rows == null)
        options.threads
    else
        1;

    const row_readers = try reader.rowReaders(count, diagnostics);

    // Each task writes its candidates on every row.
    const candidates: Slots(core.Candidates) = try .new(
        allocator,
        row_readers.len,
        types.len,
    );
    defer candidates.deinit(allocator);
    @memset(candidates.items, .{});

    const tasks = try allocator.alloc(InferTask, row_readers.len);
    defer allocator.free(tasks);
    for (tasks, row_readers, 0..) |*task, row_reader, index| {
        task.* = .{
            .row_reader = row_reader,
            .inference = .new(
                candidates.at(index),
                options.decimal_mark,
            ),
            .sample_rows = options.sample_rows orelse std.math.maxInt(u64),
        };
    }

    try runAll(io, tasks);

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
