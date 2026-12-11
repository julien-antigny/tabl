const std = @import("std");
const builtin = @import("builtin");
const tabl = @import("tabl");
const grid = @import("grid.zig");
const ScanCommand = @import("command.zig").ScanCommand;
const PageCommand = @import("command.zig").PageCommand;
const PreviewCommand = @import("command.zig").PreviewCommand;
const CacheListCommand = @import("command.zig").CacheListCommand;
const CacheDeleteCommand = @import("command.zig").CacheDeleteCommand;
const CacheClearCommand = @import("command.zig").CacheClearCommand;

const Diagnostics = tabl.core.diagnostic.Diagnostics;

pub fn scan(
    init: std.process.Init,
    command: ScanCommand,
    out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var csv = tabl.infra.CsvReader.new(
        init.io,
        init.gpa,
        std.Io.Dir.cwd(),
        command.csv_path,
    );
    defer csv.close();

    const summary = try tabl.app.Scan.new(csv.reader()).run(diagnostics);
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
    var folder = try openCaches(init);
    defer folder.close(init.io);

    // The number of threads only changes the speed: it is not an option.
    var options = command.options;
    options.threads = std.Thread.getCpuCount() catch 1;

    var cached = tabl.infra.CachedTable.new(
        init.io,
        init.gpa,
        folder,
        std.Io.Dir.cwd(),
        command.csv_path,
        options,
    );
    defer cached.close();

    // Imports the file on the first call, or after it has changed.
    const start: std.Io.Timestamp = .now(init.io, .awake);

    // With a filter, the page reads the rows that pass: the filter runs
    // once, then the page is a jump into their list.
    var filtered: ?tabl.core.FilteredTable = null;
    defer if (filtered) |*filtered_table| filtered_table.deinit();
    if (command.filter) |filter| {
        filtered = try .new(cached.table(), filter, init.gpa, diagnostics);
    }
    const table = if (filtered) |*filtered_table|
        filtered_table.table()
    else
        cached.table();

    const result = try tabl.app.Page.new(table).run(
        command.first_row,
        command.limit,
        init.gpa,
        diagnostics,
    );
    defer result.deinit(init.gpa);
    const duration = start.untilNow(init.io, .awake);

    const hidden = try printRows(
        init,
        out,
        result.names,
        result.rows,
        rowNumbers(filtered, result.first_row, result.rows.len),
    );

    // With a filter, `total_rows` counts the rows that pass.
    const nb_rows_in_file: ?u32 = if (filtered != null)
        try cached.table().rowCount(diagnostics)
    else
        null;
    if (result.rows.len == 0) {
        if (nb_rows_in_file) |nb_rows| {
            try err_out.print(
                "no rows ({d} of {d} pass the filter)",
                .{ result.total_rows, nb_rows },
            );
        } else {
            try err_out.print(
                "no rows (the table has {d} rows)",
                .{result.total_rows},
            );
        }
    } else {
        try err_out.print("rows {d} to {d} of {d}", .{
            result.first_row,
            result.first_row + result.rows.len - 1,
            result.total_rows,
        });
        if (nb_rows_in_file) |nb_rows| {
            try err_out.print(" (filtered from {d})", .{nb_rows});
        }
    }
    try err_out.print(" · {d} columns", .{result.names.len});
    if (hidden > 0) try err_out.print(" ({d} hidden)", .{hidden});

    try err_out.writeAll(switch (result.preparation) {
        .prepared => " · cold read: imported into the cache in ",
        .ready => " · warm read: from the cache in ",
    });
    try printDuration(err_out, duration);
    try err_out.writeAll("\n");
}

/// The number of each row of a page in the file: with a filter, the rows
/// of the page do not follow each other.
fn rowNumbers(
    filtered: ?tabl.core.FilteredTable,
    first_row: u64,
    nb_rows: usize,
) grid.RowNumbers {
    const table = filtered orelse return .{ .consecutive = first_row };
    // Past the last row, the page is empty and `first_row` points nowhere.
    if (nb_rows == 0) return .{ .listed = &.{} };
    const first: usize = @intCast(first_row);
    return .{ .listed = table.indexes[first..][0..nb_rows] };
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
/// It can be iterated, to list the caches.
fn openCaches(init: std.process.Init) !std.Io.Dir {
    const arena = init.arena.allocator();
    const path = if (init.environ_map.get("XDG_CACHE_HOME")) |root|
        try std.fs.path.join(arena, &.{ root, "tabl", "caches" })
    else if (init.environ_map.get("HOME")) |home|
        try std.fs.path.join(arena, &.{ home, ".cache", "tabl", "caches" })
    else
        return error.CacheFolderUnknown;

    return std.Io.Dir.cwd().createDirPathOpen(init.io, path, .{
        .open_options = .{ .iterate = true },
    });
}

pub fn listCaches(
    init: std.process.Init,
    command: CacheListCommand,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    _ = command;
    var folder = try openCaches(init);
    defer folder.close(init.io);

    var repository = tabl.infra.TablCacheRepository.new(init.io, init.gpa, folder);
    const result = try tabl.app.Caches.new(repository.repository()).list(
        init.gpa,
        diagnostics,
    );
    defer result.deinit();

    // Every cache is shown, so that any of them can be deleted by its id:
    // the usable ones first, then the ones that will never be.
    const states = [_]struct { tabl.core.CacheState, []const u8 }{
        .{ .ok, "ok" },
        .{ .invalid_version, "invalid version" },
        .{ .corrupted, "corrupted" },
    };

    // One row per cache: its id, its state, its source, its size, then its
    // rows. A cache that cannot be read tells neither its source nor its rows.
    const arena = init.arena.allocator();
    var rows: std.ArrayList([5][]const u8) = .empty;
    for (states) |state| {
        for (result.caches) |cache| {
            if (cache.state != state[0]) continue;
            try rows.append(arena, .{
                cache.id,
                state[1],
                cache.source_path orelse "",
                try std.fmt.allocPrint(arena, "{Bi:.1}", .{cache.size_bytes}),
                if (cache.nb_rows) |nb_rows|
                    try std.fmt.allocPrint(arena, "{d}", .{nb_rows})
                else
                    "",
            });
        }
    }

    if (try std.Io.File.stdout().isTty(init.io)) {
        // An empty table says nothing: the line below says it better.
        if (rows.items.len > 0) {
            try printColumns(
                out,
                5,
                .{ "CACHE", "STATE", "SOURCE", "SIZE", "ROWS" },
                .{ false, false, false, true, true },
                rows.items,
            );
            try out.writeByte('\n');
        }
    } else {
        try printNames(out, &.{ "cache", "state", "source", "size", "rows" });
        for (rows.items) |row| try printNames(out, &row);
    }

    if (result.caches.len == 0) {
        try err_out.writeAll("no cache\n");
        return;
    }

    // All the caches, then the number and the room of the unusable ones.
    try err_out.print("{d} caches ({Bi:.1})", .{ result.caches.len, result.total_bytes });
    for (states[1..]) |state| {
        var count: usize = 0;
        var bytes: u64 = 0;
        for (result.caches) |cache| {
            if (cache.state != state[0]) continue;
            count += 1;
            bytes += cache.size_bytes;
        }
        if (count == 0) continue;
        try err_out.print(" · {d} {s} ({Bi:.1})", .{ count, state[1], bytes });
    }
    try err_out.writeByte('\n');
}

pub fn deleteCache(
    init: std.process.Init,
    command: CacheDeleteCommand,
    err_out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var folder = try openCaches(init);
    defer folder.close(init.io);

    var repository = tabl.infra.TablCacheRepository.new(init.io, init.gpa, folder);
    try tabl.app.Caches.new(repository.repository()).delete(command.id, diagnostics);
    try err_out.print("deleted {s}\n", .{command.id});
}

pub fn clearCaches(
    init: std.process.Init,
    command: CacheClearCommand,
    err_out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    _ = command;
    var folder = try openCaches(init);
    defer folder.close(init.io);

    var repository = tabl.infra.TablCacheRepository.new(init.io, init.gpa, folder);
    try tabl.app.Caches.new(repository.repository()).clear(init.gpa, diagnostics);
    try err_out.writeAll("deleted every cache\n");
}

pub fn preview(
    init: std.process.Init,
    command: PreviewCommand,
    out: *std.Io.Writer,
    diagnostics: *Diagnostics,
) !void {
    var reader = tabl.infra.CsvReader.new(
        init.io,
        init.gpa,
        std.Io.Dir.cwd(),
        command.csv_path,
    );
    defer reader.close();

    const result = try tabl.app.Preview.new(reader.reader()).run(
        command.size,
        init.gpa,
        diagnostics,
    );
    defer result.deinit();

    _ = try printRows(
        init,
        out,
        result.names,
        result.rows,
        .{ .consecutive = 0 },
    );
}

/// Draws a grid in a terminal. Elsewhere, as in a pipe or a file,
/// writes tab-separated values, whole, for other programs to read.
/// Returns the number of columns left out of the grid.
fn printRows(
    init: std.process.Init,
    out: *std.Io.Writer,
    names: []const []const u8,
    rows: []const tabl.core.Row,
    numbers: grid.RowNumbers,
) !usize {
    const stdout: std.Io.File = .stdout();
    if (try stdout.isTty(init.io)) {
        const width = terminalWidth(init.io, stdout) orelse 80;
        return grid.print(out, init.gpa, names, rows, numbers, width);
    }

    try printNames(out, names);
    for (rows) |row| {
        try printValues(out, row.values);
    }
    return 0;
}

/// Columns aligned with spaces, for a terminal: no frame, and nothing is
/// cut, so that an id can be copied whole.
fn printColumns(
    out: *std.Io.Writer,
    comptime count: usize,
    names: [count][]const u8,
    right_aligned: [count]bool,
    rows: []const [count][]const u8,
) !void {
    var widths: [count]usize = undefined;
    for (&widths, names) |*width, name| width.* = getNbChars(name);
    for (rows) |row| {
        for (&widths, row) |*width, text| width.* = @max(width.*, getNbChars(text));
    }

    try printLine(out, count, widths, right_aligned, names);
    for (rows) |row| try printLine(out, count, widths, right_aligned, row);
}

fn printLine(
    out: *std.Io.Writer,
    comptime count: usize,
    widths: [count]usize,
    right_aligned: [count]bool,
    texts: [count][]const u8,
) !void {
    // No spaces at the end of the line, even when its last texts are empty.
    var end: usize = count;
    while (end > 0 and texts[end - 1].len == 0) end -= 1;

    for (texts[0..end], widths[0..end], right_aligned[0..end], 0..) |text, width, right, index| {
        if (index > 0) try out.writeAll("  ");
        const padding = width - getNbChars(text);
        if (right) try out.splatByteAll(' ', padding);
        try out.writeAll(text);
        if (!right and index + 1 < end) try out.splatByteAll(' ', padding);
    }
    try out.writeByte('\n');
}

/// The characters of a UTF-8 text: its bytes, but the ones that continue
/// a character.
fn getNbChars(text: []const u8) usize {
    var total: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) total += 1;
    }
    return total;
}

/// The number of characters on a line of the terminal,
/// or null when it cannot be known.
fn terminalWidth(io: std.Io, terminal: std.Io.File) ?usize {
    if (builtin.os.tag == .windows) return null;

    var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const result = io.operate(.{ .device_io_control = .{
        .file = terminal,
        .code = std.posix.T.IOCGWINSZ,
        .arg = &size,
    } }) catch return null;

    if (result.device_io_control < 0 or size.col == 0) return null;
    return size.col;
}

fn printNames(out: *std.Io.Writer, names: []const []const u8) !void {
    for (names, 0..) |name, index| {
        if (index > 0) try out.writeByte('\t');
        try out.writeAll(name);
    }
    try out.writeByte('\n');
}

fn printValues(out: *std.Io.Writer, values: []const tabl.core.Value) !void {
    for (values, 0..) |value, index| {
        if (index > 0) try out.writeByte('\t');
        try grid.writeValue(out, value);
    }
    try out.writeByte('\n');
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
