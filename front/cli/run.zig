const std = @import("std");
const tabl = @import("tabl");
const ScanCommand = @import("command.zig").ScanCommand;
const PageCommand = @import("command.zig").PageCommand;
const PreviewCommand = @import("command.zig").PreviewCommand;

const Diagnostics = tabl.diagnostic.Diagnostics;

pub fn scan(
    init: std.process.Init,
    command: ScanCommand,
    out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var csv = tabl.CsvReader.new(
        init.io,
        init.gpa,
        std.Io.Dir.cwd(),
        command.csv_path,
    );
    defer csv.close();

    const summary = try tabl.Scan.new(csv.reader()).run(diagnostics);
    try out.print(
        "{d} rows, {d} columns\n",
        .{ summary.rows, summary.columns },
    );
}

pub fn page(
    init: std.process.Init,
    command: PageCommand,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var caches = try openCaches(init);
    defer caches.close(init.io);

    var cached = tabl.CachedTable.new(
        init.io,
        init.gpa,
        caches,
        std.Io.Dir.cwd(),
        command.csv_path,
        .{ .threads = std.Thread.getCpuCount() catch 1 },
    );
    defer cached.close();

    // Imports the file on the first call, or after it has changed.
    const start: std.Io.Timestamp = .now(init.io, .awake);
    const result = try tabl.Page.new(cached.table()).run(
        command.first_row,
        command.limit,
        init.gpa,
        diagnostics,
    );
    defer result.deinit(init.gpa);
    const duration = start.untilNow(init.io, .awake);

    try printNames(out, result.names);
    for (result.rows) |row| {
        try printValues(out, row.values);
    }

    if (result.rows.len == 0) {
        try err_out.print(
            "no rows (the table has {d} rows)\n",
            .{result.total_rows},
        );
    } else {
        try err_out.print("rows {d} to {d} of {d}\n", .{
            result.first_row,
            result.first_row + result.rows.len - 1,
            result.total_rows,
        });
    }

    try err_out.writeAll(switch (result.preparation) {
        .prepared => "cold read: imported into the cache in ",
        .ready => "warm read: from the cache in ",
    });
    try printDuration(err_out, duration);
    try err_out.writeAll("\n");
}

/// Milliseconds below a second, seconds with three decimals above.
fn printDuration(out: *std.Io.Writer, duration: std.Io.Duration) !void {
    const ms: u64 = @intCast(@max(0, duration.toMilliseconds()));
    if (ms < std.time.ms_per_s) {
        try out.print("{d} ms", .{ms});
    } else {
        try out.print("{d}.{d:0>3} s", .{ ms / std.time.ms_per_s, ms % std.time.ms_per_s });
    }
}

/// Opens the folder of the caches, created if needed:
/// `$XDG_CACHE_HOME/tabl/caches`, or `~/.cache/tabl/caches` by default.
fn openCaches(init: std.process.Init) !std.Io.Dir {
    const arena = init.arena.allocator();
    const path = if (init.environ_map.get("XDG_CACHE_HOME")) |root|
        try std.fs.path.join(arena, &.{ root, "tabl", "caches" })
    else if (init.environ_map.get("HOME")) |home|
        try std.fs.path.join(arena, &.{ home, ".cache", "tabl", "caches" })
    else
        return error.CacheFolderUnknown;

    return std.Io.Dir.cwd().createDirPathOpen(init.io, path, .{});
}

pub fn preview(
    init: std.process.Init,
    command: PreviewCommand,
    out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var reader = tabl.CsvReader.new(
        init.io,
        init.gpa,
        std.Io.Dir.cwd(),
        command.csv_path,
    );
    defer reader.close();

    const result = try tabl.Preview.new(reader.reader()).run(
        command.size,
        init.gpa,
        diagnostics,
    );
    defer result.deinit();

    try printNames(out, result.names);
    for (result.rows) |row| {
        try printValues(out, row.values);
    }
}

fn printNames(out: *std.Io.Writer, names: []const []const u8) !void {
    for (names, 0..) |name, index| {
        if (index > 0) try out.writeByte('\t');
        try out.writeAll(name);
    }
    try out.writeByte('\n');
}

fn printValues(out: *std.Io.Writer, values: []const tabl.Value) !void {
    for (values, 0..) |value, index| {
        if (index > 0) try out.writeByte('\t');
        switch (value) {
            .empty => {},
            .text => |text| try out.writeAll(text),
            .integer => |integer| try out.print("{d}", .{integer}),
            .decimal => |decimal| try out.print("{d}", .{decimal}),
            .boolean => |boolean| try out.print("{}", .{boolean}),
            .date => |days| try printDate(out, tabl.CalendarDate.fromDays(days)),
        }
    }
    try out.writeByte('\n');
}

/// Prints a date as YYYY-MM-DD. A year before 1 or after 9999, only found
/// in a damaged cache, is printed as is.
fn printDate(out: *std.Io.Writer, date: tabl.CalendarDate) !void {
    if (std.math.cast(u16, date.year)) |year| {
        if (year >= 1 and year <= 9999) {
            return out.print(
                "{d:0>4}-{d:0>2}-{d:0>2}",
                .{ year, date.month, date.day },
            );
        }
    }
    try out.print(
        "{d}-{d:0>2}-{d:0>2}",
        .{ date.year, date.month, date.day },
    );
}

test "printValues" {
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try printValues(&out, &.{
        .{ .text = "Paris" },
        .empty,
        .{ .integer = -31 },
        .{ .decimal = 1.5 },
        .{ .boolean = true },
        .{ .date = 19797 },
        .{ .date = -719162 },
    });

    try std.testing.expectEqualStrings(
        "Paris\t\t-31\t1.5\ttrue\t2024-03-15\t0001-01-01\n",
        out.buffered(),
    );
}
