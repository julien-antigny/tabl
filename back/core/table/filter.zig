const std = @import("std");
const Value = @import("value.zig").Value;

pub const Operator = enum {
    equal,
    not_equal,
    less,
    less_or_equal,
    greater,
    greater_or_equal,
};

pub const Filter = struct {
    /// The name of the column, as the header gives it.
    column: []const u8,
    operator: Operator,
    value: i64,

    /// Whether a cell of the column passes the filter.
    /// An empty cell never passes, whatever the operator: like a null
    /// in SQL, it is neither equal nor different from a value.
    pub fn matches(self: Filter, value: Value) bool {
        const integer = switch (value) {
            .integer => |integer| integer,
            else => return false,
        };
        return switch (self.operator) {
            .equal => integer == self.value,
            .not_equal => integer != self.value,
            .less => integer < self.value,
            .less_or_equal => integer <= self.value,
            .greater => integer > self.value,
            .greater_or_equal => integer >= self.value,
        };
    }
};

// Tests

test "matches" {
    const Case = struct {
        name: []const u8,
        operator: Operator,
        cell: Value,
        expected: bool,
    };

    // The filter value is always 30.
    const cases = [_]Case{
        .{
            .name = "equal_same",
            .operator = .equal,
            .cell = .{ .integer = 30 },
            .expected = true,
        },
        .{
            .name = "equal_other",
            .operator = .equal,
            .cell = .{ .integer = 31 },
            .expected = false,
        },
        .{
            .name = "not_equal_same",
            .operator = .not_equal,
            .cell = .{ .integer = 30 },
            .expected = false,
        },
        .{
            .name = "not_equal_other",
            .operator = .not_equal,
            .cell = .{ .integer = 31 },
            .expected = true,
        },
        .{
            .name = "less_below",
            .operator = .less,
            .cell = .{ .integer = 29 },
            .expected = true,
        },
        .{
            .name = "less_on_bound",
            .operator = .less,
            .cell = .{ .integer = 30 },
            .expected = false,
        },
        .{
            .name = "less_negative",
            .operator = .less,
            .cell = .{ .integer = -5 },
            .expected = true,
        },
        .{
            .name = "less_or_equal_on_bound",
            .operator = .less_or_equal,
            .cell = .{ .integer = 30 },
            .expected = true,
        },
        .{
            .name = "less_or_equal_above",
            .operator = .less_or_equal,
            .cell = .{ .integer = 31 },
            .expected = false,
        },
        .{
            .name = "greater_above",
            .operator = .greater,
            .cell = .{ .integer = 31 },
            .expected = true,
        },
        .{
            .name = "greater_on_bound",
            .operator = .greater,
            .cell = .{ .integer = 30 },
            .expected = false,
        },
        .{
            .name = "greater_or_equal_on_bound",
            .operator = .greater_or_equal,
            .cell = .{ .integer = 30 },
            .expected = true,
        },
        .{
            .name = "greater_or_equal_below",
            .operator = .greater_or_equal,
            .cell = .{ .integer = 29 },
            .expected = false,
        },
        .{
            .name = "empty_equal",
            .operator = .equal,
            .cell = .empty,
            .expected = false,
        },
        .{
            .name = "empty_not_equal",
            .operator = .not_equal,
            .cell = .empty,
            .expected = false,
        },
        .{
            .name = "text_never",
            .operator = .not_equal,
            .cell = .{ .text = "30" },
            .expected = false,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const filter: Filter = .{
            .column = "age",
            .operator = case.operator,
            .value = 30,
        };
        try std.testing.expectEqual(case.expected, filter.matches(case.cell));
    }
}
