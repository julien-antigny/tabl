const std = @import("std");
const Row = @import("../../core/table/row.zig").Row;
const Value = @import("../../core/table/value.zig").Value;
const Reader = @import("../../core/table/reader.zig").Reader;
const MockReader = @import("../../core/table/reader_mock.zig").MockReader;
const Diagnostics = @import("../../core/diagnostic.zig").Diagnostics;
const PreviewError = @import("errors.zig").PreviewError;

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    names: []const []const u8,
    rows: []const Row,

    pub fn deinit(self: Result) void {
        self.arena.deinit();
    }
};

pub const Preview = struct {
    reader: Reader,

    pub fn new(reader: Reader) Preview {
        return .{ .reader = reader };
    }

    pub fn run(
        self: Preview,
        size: usize,
        gpa: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) PreviewError!Result {
        const header = self.reader.header(diagnostics) catch |err| {
            return fail(err, diagnostics);
        };

        const row_readers = self.reader.rowReaders(1, diagnostics) catch |err| {
            return fail(err, diagnostics);
        };

        const columns = header.names.len;

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const allocator = arena.allocator();

        const names = try allocator.alloc([]const u8, columns);
        for (names, header.names) |*name, source| {
            name.* = try allocator.dupe(u8, source);
        }

        const rows = try allocator.alloc(Row, size);
        const cells = try allocator.alloc(Value, size * columns);

        var count: usize = 0;
        while (count < size) : (count += 1) {
            const next = row_readers[0].next(diagnostics) catch |err| {
                return fail(err, diagnostics);
            };
            const row = next orelse break;

            const row_values = cells[count * columns ..][0..columns];

            for (row_values, row.values) |*cell, value| {
                cell.* = switch (value) {
                    .text => |text| .{ .text = try allocator.dupe(u8, text) },
                    else => value,
                };
            }
            rows[count] = .{ .values = row_values };
        }

        return .{
            .arena = arena,
            .names = names,
            .rows = rows[0..count],
        };
    }
};

fn fail(err: PreviewError, diagnostics: *Diagnostics) PreviewError {
    diagnostics.push(.{
        .layer = .app,
        .kind = err,
        .message = "cannot preview the table",
        .cause = diagnostics.last(),
    });
    return err;
}

test "run" {
    const all_rows = [_]Row{
        .{ .values = &.{ .{ .text = "Alice" }, .{ .text = "Paris" } } },
        .{ .values = &.{ .{ .text = "Bob" }, .empty } },
        .{ .values = &.{ .{ .text = "Carol" }, .{ .text = "Nantes" } } },
        .{ .values = &.{ .{ .text = "Dan" }, .{ .text = "Lille" } } },
        .{ .values = &.{ .{ .text = "Eve" }, .{ .text = "Lyon" } } },
    };

    const Case = struct {
        name: []const u8,
        rows: []const Row,
        size: usize,
        expected: []const Row,
    };

    const cases = [_]Case{
        .{
            .name = "ok_fewer_rows_than_size",
            .rows = all_rows[0..3],
            .size = 10,
            .expected = all_rows[0..3],
        },
        .{
            .name = "ok_more_rows_than_size",
            .rows = &all_rows,
            .size = 2,
            .expected = all_rows[0..2],
        },
        .{
            .name = "ok_exact_size",
            .rows = all_rows[0..3],
            .size = 3,
            .expected = all_rows[0..3],
        },
        .{
            .name = "ok_size_zero",
            .rows = all_rows[0..3],
            .size = 0,
            .expected = &.{},
        },
        .{
            .name = "ok_header_only",
            .rows = &.{},
            .size = 5,
            .expected = &.{},
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var mock: MockReader = .{
            .names = &.{ "name", "city" },
            .rows = case.rows,
        };
        var diagnostics: Diagnostics = .{};

        const result = try Preview.new(mock.reader()).run(
            case.size,
            std.testing.allocator,
            &diagnostics,
        );
        defer result.deinit();

        try std.testing.expectEqualDeep(
            @as([]const []const u8, &.{ "name", "city" }),
            result.names,
        );
        try std.testing.expectEqualDeep(case.expected, result.rows);
        try std.testing.expectEqual(0, diagnostics.size);
    }
}

test "run keeps every kind of value" {
    const rows = [_]Row{.{ .values = &.{
        .{ .text = "Paris" },
        .empty,
        .{ .integer = -31 },
        .{ .decimal = 1.5 },
        .{ .boolean = true },
        .{ .date = 19797 },
    } }};
    var mock: MockReader = .{
        .names = &.{ "text", "empty", "integer", "decimal", "boolean", "date" },
        .rows = &rows,
    };
    var diagnostics: Diagnostics = .{};

    const result = try Preview.new(mock.reader()).run(
        10,
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expectEqualDeep(@as([]const Row, &rows), result.rows);
    try std.testing.expectEqual(0, diagnostics.size);
}

test "run copies the names and texts into its arena" {
    const names = [_][]const u8{ "name", "city" };
    const rows = [_]Row{
        .{ .values = &.{ .{ .text = "Alice" }, .{ .text = "Paris" } } },
    };
    var mock: MockReader = .{ .names = &names, .rows = &rows };
    var diagnostics: Diagnostics = .{};

    const result = try Preview.new(mock.reader()).run(
        10,
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expect(
        result.names.ptr != @as([]const []const u8, &names).ptr,
    );
    for (names, result.names) |source, name| {
        try std.testing.expectEqualStrings(source, name);
        try std.testing.expect(source.ptr != name.ptr);
    }
    for (rows[0].values, result.rows[0].values) |source, value| {
        try std.testing.expectEqualStrings(source.text, value.text);
        try std.testing.expect(source.text.ptr != value.text.ptr);
    }
}

test "run translates a reader failure and stacks its diagnostic" {
    var mock: MockReader = .{
        .names = &.{"name"},
        .rows = &.{.{ .values = &.{.{ .text = "Alice" }} }},
        .failure = error.Malformed,
    };
    var diagnostics: Diagnostics = .{};

    try std.testing.expectError(
        error.Malformed,
        Preview.new(mock.reader()).run(10, std.testing.allocator, &diagnostics),
    );

    try std.testing.expectEqual(2, diagnostics.size);
    const latest = diagnostics.last().?;
    try std.testing.expectEqual(.app, latest.layer);
    try std.testing.expectEqual(error.Malformed, latest.kind);
    try std.testing.expectEqual(.infra, latest.cause.?.layer);
}

test "run stops before a failure beyond size" {
    var mock: MockReader = .{
        .names = &.{"name"},
        .rows = &.{
            .{ .values = &.{.{ .text = "Alice" }} },
            .{ .values = &.{.{ .text = "Bob" }} },
            .{ .values = &.{.{ .text = "Carol" }} },
        },
        .failure = error.Malformed,
    };
    var diagnostics: Diagnostics = .{};

    const result = try Preview.new(mock.reader()).run(
        2,
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expectEqual(2, result.rows.len);
    try std.testing.expectEqual(0, diagnostics.size);
}
