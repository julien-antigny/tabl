const std = @import("std");
const tabl = @import("tabl");
const CliError = @import("errors.zig").CliError;
const parseFilter = @import("parse").parseFilter;

pub const Command = union(enum) {
    scan: ScanCommand,
    page: PageCommand,
    preview: PreviewCommand,
    cache: CacheCommand,
};

pub const ScanCommand = struct {
    csv_path: []const u8,
};

pub const PageCommand = struct {
    csv_path: []const u8,
    first_row: u64,
    limit: u32,
    options: tabl.infra.ImportOptions = .{},
    /// Only the rows that pass are shown; `first_row` counts among them.
    filter: ?tabl.core.Filter = null,
};

/// What follows the arguments of `page`, in any order.
const PageOptions = struct {
    import: tabl.infra.ImportOptions = .{},
    filter: ?tabl.core.Filter = null,
};

pub const PreviewCommand = struct {
    csv_path: []const u8,
    size: usize,
};

pub const CacheCommand = union(enum) {
    list: CacheListCommand,
    delete: CacheDeleteCommand,
    clear: CacheClearCommand,
};

pub const CacheListCommand = struct {};

/// No arguments: every cache is deleted, whatever its state.
pub const CacheClearCommand = struct {};

pub const CacheDeleteCommand = struct {
    /// As `tabl cache list` shows it.
    id: []const u8,
};

pub fn parse(args: []const [:0]const u8) CliError!Command {
    if (args.len < 2) return CliError.MissingArguments;
    const name = args[1];

    if (std.mem.eql(u8, name, "scan")) {
        if (args.len < 3) return CliError.MissingArguments;
        return .{ .scan = .{ .csv_path = args[2] } };
    }

    if (std.mem.eql(u8, name, "page")) {
        if (args.len < 5) return CliError.MissingArguments;
        const options = try parsePageOptions(args[5..]);
        return .{ .page = .{
            .csv_path = args[2],
            .first_row = try parseNumber(u64, args[3]),
            .limit = try parseNumber(u32, args[4]),
            .options = options.import,
            .filter = options.filter,
        } };
    }

    if (std.mem.eql(u8, name, "preview")) {
        if (args.len < 4) return CliError.MissingArguments;
        return .{ .preview = .{
            .csv_path = args[2],
            .size = try parseNumber(usize, args[3]),
        } };
    }

    if (std.mem.eql(u8, name, "cache")) {
        if (args.len < 3) return CliError.MissingArguments;
        const action = args[2];
        if (std.mem.eql(u8, action, "list")) {
            return .{ .cache = .{ .list = .{} } };
        }
        if (std.mem.eql(u8, action, "delete")) {
            if (args.len < 4) return CliError.MissingArguments;
            return .{ .cache = .{ .delete = .{ .id = args[3] } } };
        }
        if (std.mem.eql(u8, action, "clear")) {
            return .{ .cache = .{ .clear = .{} } };
        }
        return CliError.UnknownCommand;
    }

    return CliError.UnknownCommand;
}

pub fn messageOf(err: CliError) []const u8 {
    return switch (err) {
        CliError.UnknownCommand => "unknown command",
        CliError.MissingArguments => "missing arguments",
        CliError.InvalidNumber => "invalid number",
        CliError.UnknownOption => "unknown option",
        CliError.InvalidFilter => "invalid filter (expected: column " ++
            "operator value, such as \"age > 30\" or \"city = Paris\")",
    };
}

/// Reads the options that follow the arguments of `page`, in any order.
fn parsePageOptions(args: []const [:0]const u8) CliError!PageOptions {
    var options: PageOptions = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const option = args[index];
        if (std.mem.eql(u8, option, "--decimal-comma")) {
            options.import.decimal_mark = .comma;
        } else if (std.mem.eql(u8, option, "--sample")) {
            index += 1;
            if (index == args.len) return CliError.MissingArguments;
            options.import.sample_rows = try parseNumber(u64, args[index]);
        } else if (std.mem.eql(u8, option, "--filter")) {
            index += 1;
            if (index == args.len) return CliError.MissingArguments;
            options.filter = parseFilter(args[index]) catch |err|
                switch (err) {
                    error.InvalidFilter => return CliError.InvalidFilter,
                };
        } else {
            return CliError.UnknownOption;
        }
    }
    return options;
}

fn parseNumber(comptime T: type, text: []const u8) CliError!T {
    return std.fmt.parseInt(T, text, 10) catch CliError.InvalidNumber;
}

test "parse" {
    const Case = struct {
        name: []const u8,
        args: []const [:0]const u8,
        expected: CliError!Command,
    };

    const cases = [_]Case{
        .{
            .name = "ok_scan",
            .args = &.{ "tabl", "scan", "sales.csv" },
            .expected = .{
                .scan = .{ .csv_path = "sales.csv" },
            },
        },
        .{
            .name = "ok_page",
            .args = &.{ "tabl", "page", "sales.csv", "40", "20" },
            .expected = .{
                .page = .{
                    .csv_path = "sales.csv",
                    .first_row = 40,
                    .limit = 20,
                },
            },
        },
        .{
            .name = "ok_page_decimal_comma",
            .args = &.{ "tabl", "page", "sales.csv", "0", "20", "--decimal-comma" },
            .expected = .{
                .page = .{
                    .csv_path = "sales.csv",
                    .first_row = 0,
                    .limit = 20,
                    .options = .{ .decimal_mark = .comma },
                },
            },
        },
        .{
            .name = "ok_page_sample_and_decimal_comma",
            .args = &.{
                "tabl",
                "page",
                "sales.csv",
                "0",
                "20",
                "--sample",
                "1000",
                "--decimal-comma",
            },
            .expected = .{
                .page = .{
                    .csv_path = "sales.csv",
                    .first_row = 0,
                    .limit = 20,
                    .options = .{ .decimal_mark = .comma, .sample_rows = 1000 },
                },
            },
        },
        .{
            .name = "error_page_sample_without_rows",
            .args = &.{ "tabl", "page", "sales.csv", "0", "20", "--sample" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_page_sample_not_a_number",
            .args = &.{ "tabl", "page", "sales.csv", "0", "20", "--sample", "all" },
            .expected = CliError.InvalidNumber,
        },
        .{
            .name = "ok_page_filter",
            .args = &.{
                "tabl",
                "page",
                "sales.csv",
                "0",
                "20",
                "--filter",
                "age > 30",
                "--decimal-comma",
            },
            .expected = .{
                .page = .{
                    .csv_path = "sales.csv",
                    .first_row = 0,
                    .limit = 20,
                    .options = .{ .decimal_mark = .comma },
                    .filter = .{
                        .column = "age",
                        .operator = .greater,
                        .value = .{ .integer = 30 },
                    },
                },
            },
        },
        .{
            .name = "error_page_filter_without_text",
            .args = &.{ "tabl", "page", "sales.csv", "0", "20", "--filter" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_page_invalid_filter",
            .args = &.{
                "tabl",
                "page",
                "sales.csv",
                "0",
                "20",
                "--filter",
                "age is 30",
            },
            .expected = CliError.InvalidFilter,
        },
        .{
            .name = "error_page_unknown_option",
            .args = &.{ "tabl", "page", "sales.csv", "0", "20", "--comma" },
            .expected = CliError.UnknownOption,
        },
        .{
            .name = "ok_preview",
            .args = &.{ "tabl", "preview", "sales.csv", "20" },
            .expected = .{
                .preview = .{
                    .csv_path = "sales.csv",
                    .size = 20,
                },
            },
        },
        .{
            .name = "error_preview_without_rows",
            .args = &.{ "tabl", "preview", "sales.csv" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_preview_without_file",
            .args = &.{ "tabl", "preview" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_preview_rows_not_a_number",
            .args = &.{ "tabl", "preview", "sales.csv", "many" },
            .expected = CliError.InvalidNumber,
        },
        .{
            .name = "ok_cache_list",
            .args = &.{ "tabl", "cache", "list" },
            .expected = .{ .cache = .{ .list = .{} } },
        },
        .{
            .name = "ok_cache_delete",
            .args = &.{
                "tabl",
                "cache",
                "delete",
                "16998be61ab9953a70dc6528fc34673d",
            },
            .expected = .{
                .cache = .{
                    .delete = .{ .id = "16998be61ab9953a70dc6528fc34673d" },
                },
            },
        },
        .{
            .name = "error_cache_delete_without_id",
            .args = &.{ "tabl", "cache", "delete" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "ok_cache_clear",
            .args = &.{ "tabl", "cache", "clear" },
            .expected = .{ .cache = .{ .clear = .{} } },
        },
        .{
            .name = "error_cache_without_action",
            .args = &.{ "tabl", "cache" },
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_cache_unknown_action",
            .args = &.{ "tabl", "cache", "purge" },
            .expected = CliError.UnknownCommand,
        },
        .{
            .name = "error_no_command",
            .args = &.{"tabl"},
            .expected = CliError.MissingArguments,
        },
        .{
            .name = "error_unknown_command",
            .args = &.{ "tabl", "sort", "sales.csv" },
            .expected = CliError.UnknownCommand,
        },
        .{
            .name = "error_page_not_a_number",
            .args = &.{ "tabl", "page", "sales.csv", "abc", "20" },
            .expected = CliError.InvalidNumber,
        },
        .{
            .name = "error_page_negative",
            .args = &.{ "tabl", "page", "sales.csv", "0", "-5" },
            .expected = CliError.InvalidNumber,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.expected, parse(case.args));
    }
}
