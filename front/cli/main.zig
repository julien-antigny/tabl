const std = @import("std");
const tabl = @import("tabl");

const command = @import("command.zig");
const report = @import("report.zig");
const run = @import("run.zig");

const usage =
    \\usage: tabl <command> [arguments]
    \\
    \\commands:
    \\  scan <file.csv>                          count the rows and columns of a CSV file
    \\  page <file.csv> <first row> <row count> [options]
    \\                                           print rows of a file, from its cache
    \\  preview <file.csv> <rows>                print the first rows of a file
    \\  cache list                               list the caches and the room they take
    \\  cache delete <id>                        delete a cache, by the id that list shows
    \\  cache clear                              delete every cache
    \\
    \\options of page:
    \\  --decimal-comma   decimals use a comma: 1,5
    \\  --sample <rows>   infer the types from the first rows only
    \\  --filter <filter> only the rows that pass, such as "age > 30":
    \\                    an integer column, then <, <=, >, >=, = or !=
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &out_buffer);
    var err_buffer: [1024]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &err_buffer);
    const out = &stdout.interface;
    const err_out = &stderr.interface;

    const current = command.parse(args) catch |err| {
        if (args.len >= 2) {
            try err_out.print("error: {s}\n\n", .{command.messageOf(err)});
        }
        try err_out.writeAll(usage);
        try err_out.flush();
        std.process.exit(2);
    };

    var diagnostics: tabl.core.diagnostic.Diagnostics = .{};
    const result = switch (current) {
        .scan => |scan| run.scan(init, scan, out, &diagnostics),
        .page => |page| run.page(init, page, out, err_out, &diagnostics),
        .preview => |preview| run.preview(init, preview, out, &diagnostics),
        .cache => |cache| switch (cache) {
            .list => |list| run.listCaches(init, list, out, err_out, &diagnostics),
            .delete => |delete| run.deleteCache(init, delete, err_out, &diagnostics),
            .clear => |clear| run.clearCaches(init, clear, err_out, &diagnostics),
        },
    };

    result catch |err| {
        try out.flush();
        if (diagnostics.last()) |diagnostic| {
            try report.print(err_out, diagnostic);
        } else {
            try err_out.print("error: {t}\n", .{err});
        }
        try err_out.flush();
        std.process.exit(1);
    };

    try out.flush();
    try err_out.flush();
}

test {
    _ = command;
    _ = report;
    _ = run;
    _ = @import("grid.zig");
}

test "usage names the program" {
    try std.testing.expect(std.mem.startsWith(u8, usage, "usage: tabl"));
}
