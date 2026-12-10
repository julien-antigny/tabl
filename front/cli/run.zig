const std = @import("std");
const builtin = @import("builtin");
const tabl = @import("tabl");
const grid = @import("grid.zig");
const ScanCommand = @import("command.zig").ScanCommand;
const PageCommand = @import("command.zig").PageCommand;
const PreviewCommand = @import("command.zig").PreviewCommand;
const CacheListCommand = @import("command.zig").CacheListCommand;
const CacheDeleteCommand = @import("command.zig").CacheDeleteCommand;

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
    var folder = try openCaches(init);
    defer folder.close(init.io);

    // The number of threads only changes the speed: it is not an option.
    var options = command.options;
    options.threads = std.Thread.getCpuCount() catch 1;

    var cached = tabl.CachedTable.new(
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
    const result = try tabl.Page.new(cached.table()).run(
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
        result.first_row,
    );

    if (result.rows.len == 0) {
        try err_out.print(
            "no rows (the table has {d} rows)",
            .{result.total_rows},
        );
    } else {
        try err_out.print("rows {d} to {d} of {d}", .{
            result.first_row,
            result.first_row + result.rows.len - 1,
            result.total_rows,
        });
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

    var repository = tabl.TablCacheRepository.new(init.io, init.gpa, folder);
    const result = try tabl.ListCaches.new(repository.repository()).run(
        init.gpa,
        diagnostics,
    );
    defer result.deinit();

    // The caches that cannot be used have nothing to show but their room:
    // they are only counted, by state, below the table.
    const Tally = struct { count: usize = 0, bytes: u64 = 0 };
    var tallies: std.EnumArray(tabl.CacheState, Tally) = .initFill(.{});
    for (result.caches) |cache| {
        const tally = tallies.getPtr(cache.state);
        tally.count += 1;
        tally.bytes += cache.size_bytes;
    }

    // One row per usable cache: its id, its source, its size, then its rows.
    const arena = init.arena.allocator();
    var rows: std.ArrayList([4][]const u8) = .empty;
    for (result.caches) |cache| {
        if (cache.state != .ok) continue;
        try rows.append(arena, .{
            cache.id,
            cache.source_path.?,
            try std.fmt.allocPrint(arena, "{Bi:.1}", .{cache.size_bytes}),
            try std.fmt.allocPrint(arena, "{d}", .{cache.nb_rows.?}),
        });
    }

    if (try std.Io.File.stdout().isTty(init.io)) {
        // An empty table says nothing: the line below says it better.
        if (rows.items.len > 0) {
            try printColumns(
                out,
                4,
                .{ "CACHE", "SOURCE", "SIZE", "ROWS" },
                .{ false, false, true, true },
                rows.items,
            );
            try out.writeByte('\n');
        }
    } else {
        try printNames(out, &.{ "cache", "source", "size", "rows" });
        for (rows.items) |row| try printNames(out, &row);
    }

    if (result.caches.len == 0) {
        try err_out.writeAll("no cache\n");
        return;
    }
    const ok = tallies.get(.ok);
    try err_out.print("{d} caches ({Bi:.1})", .{ ok.count, ok.bytes });
    const unusable = [_]struct { tabl.CacheState, []const u8 }{
        .{ .corrupted, "corrupted" },
        .{ .invalid_version, "of another version" },
    };
    for (unusable) |entry| {
        const tally = tallies.get(entry[0]);
        if (tally.count == 0) continue;
        try err_out.print(
            " · {d} {s} ({Bi:.1})",
            .{ tally.count, entry[1], tally.bytes },
        );
    }
    // With only usable caches, the total would repeat their size.
    if (ok.count != result.caches.len) {
        try err_out.print(" · {Bi:.1} in total", .{result.total_bytes});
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

    var repository = tabl.TablCacheRepository.new(init.io, init.gpa, folder);
    try tabl.DeleteCache.new(repository.repository()).run(command.id, diagnostics);
    try err_out.print("deleted {s}\n", .{command.id});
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

    _ = try printRows(init, out, result.names, result.rows, 0);
}

/// Draws a grid in a terminal. Elsewhere, as in a pipe or a file,
/// writes tab-separated values, whole, for other programs to read.
/// Returns the number of columns left out of the grid.
fn printRows(
    init: std.process.Init,
    out: *std.Io.Writer,
    names: []const []const u8,
    rows: []const tabl.Row,
    first_row: u64,
) !usize {
    const stdout: std.Io.File = .stdout();
    if (try stdout.isTty(init.io)) {
        const width = terminalWidth(init.io, stdout) orelse 80;
        return grid.print(out, init.gpa, names, rows, first_row, width);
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
    for (texts, widths, right_aligned, 0..) |text, width, right, index| {
        if (index > 0) try out.writeAll("  ");
        const padding = width - getNbChars(text);
        if (right) try out.splatByteAll(' ', padding);
        try out.writeAll(text);
        // No spaces at the end of the line.
        if (!right and index + 1 < count) try out.splatByteAll(' ', padding);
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

fn printValues(out: *std.Io.Writer, values: []const tabl.Value) !void {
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
