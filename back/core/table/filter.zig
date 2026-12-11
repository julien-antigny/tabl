const std = @import("std");
const Value = @import("value.zig").Value;
const Type = @import("type/type.zig").Type;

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
    value: Value,

    /// Whether a cell of the column passes the filter.
    /// An empty cell never passes, whatever the operator: like a null
    /// in SQL, it is neither equal nor different from a value.
    pub fn matches(self: Filter, cell: Value) bool {
        if (cell == .text and self.value == .text) {
            return matchesText(self.operator, cell.text, self.value.text);
        }

        if (cell == .boolean and self.value == .boolean) {
            return matchesBoolean(
                self.operator,
                cell.boolean,
                self.value.boolean,
            );
        }

        // Two integers stay integers: a decimal keeps only about 16 digits
        // and would make two large ids equal.
        if (cell == .integer and self.value == .integer) {
            return holds(i64, self.operator, cell.integer, self.value.integer);
        }

        const decimal = asDecimal(cell) orelse return false;
        const expected = asDecimal(self.value) orelse return false;

        // A NaN must not pass `!=`: it is not a number to compare with.
        if (std.math.isNan(decimal) or std.math.isNan(expected)) return false;

        return holds(f64, self.operator, decimal, expected);
    }

    /// Whether the filter makes sense on a column of this type: its value
    /// must be comparable with the cells. The same rule as `matches`.
    pub fn canFilter(self: Filter, column_type: Type) bool {
        // Number
        const is_number = switch (self.value) {
            .integer, .decimal => true,
            .empty, .boolean, .date, .text => false,
        };

        const column_is_number = switch (column_type) {
            .integer, .decimal => true,
            .boolean, .date, .text => false,
        };

        if (is_number and column_is_number) {
            return true;
        }

        // Text and boolean: only equal or different.
        const is_equality = switch (self.operator) {
            .equal, .not_equal => true,
            .less, .less_or_equal, .greater, .greater_or_equal => false,
        };

        const is_text = self.value == .text;
        if (is_text and column_type == .text and is_equality) {
            return true;
        }

        const is_boolean = self.value == .boolean;
        return is_boolean and column_type == .boolean and is_equality;
    }
};

/// A text is only equal or different, and exactly, case included: an
/// alphabetical order would depend on the case and the accents.
fn matchesText(
    operator: Operator,
    cell: []const u8,
    expected: []const u8,
) bool {
    return switch (operator) {
        .equal => std.mem.eql(u8, cell, expected),
        .not_equal => !std.mem.eql(u8, cell, expected),
        .less, .less_or_equal, .greater, .greater_or_equal => false,
    };
}

/// A boolean is only equal or different: `false < true` would mean nothing
/// to whom reads the filter.
fn matchesBoolean(operator: Operator, cell: bool, expected: bool) bool {
    return switch (operator) {
        .equal => cell == expected,
        .not_equal => cell != expected,
        .less, .less_or_equal, .greater, .greater_or_equal => false,
    };
}

/// Whether `cell operator expected` is true, with the language operators.
fn holds(comptime T: type, operator: Operator, cell: T, expected: T) bool {
    return switch (operator) {
        .equal => cell == expected,
        .not_equal => cell != expected,
        .less => cell < expected,
        .less_or_equal => cell <= expected,
        .greater => cell > expected,
        .greater_or_equal => cell >= expected,
    };
}

/// The value as a decimal, or null when it is not a number.
fn asDecimal(value: Value) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .decimal => |decimal| decimal,
        .empty, .boolean, .date, .text => null,
    };
}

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
            .value = .{ .integer = 30 },
        };
        try std.testing.expectEqual(case.expected, filter.matches(case.cell));
    }
}

test "matches compares integers and decimals" {
    const Case = struct {
        name: []const u8,
        operator: Operator,
        cell: Value,
        value: Value,
        expected: bool,
    };

    const nan = std.math.nan(f64);
    const cases = [_]Case{
        .{
            .name = "decimal_above_decimal",
            .operator = .greater,
            .cell = .{ .decimal = 9.6 },
            .value = .{ .decimal = 9.5 },
            .expected = true,
        },
        .{
            .name = "decimal_on_decimal_bound",
            .operator = .less,
            .cell = .{ .decimal = 9.5 },
            .value = .{ .decimal = 9.5 },
            .expected = false,
        },
        .{
            .name = "negative_decimals",
            .operator = .less,
            .cell = .{ .decimal = -0.5 },
            .value = .{ .decimal = -0.25 },
            .expected = true,
        },
        .{
            .name = "integer_cell_above_decimal",
            .operator = .greater,
            .cell = .{ .integer = 31 },
            .value = .{ .decimal = 30.5 },
            .expected = true,
        },
        .{
            .name = "integer_cell_below_decimal",
            .operator = .greater,
            .cell = .{ .integer = 30 },
            .value = .{ .decimal = 30.5 },
            .expected = false,
        },
        .{
            .name = "decimal_cell_equal_integer",
            .operator = .equal,
            .cell = .{ .decimal = 30.0 },
            .value = .{ .integer = 30 },
            .expected = true,
        },
        .{
            .name = "decimal_cell_above_integer",
            .operator = .greater_or_equal,
            .cell = .{ .decimal = 30.1 },
            .value = .{ .integer = 30 },
            .expected = true,
        },
        .{
            .name = "nan_cell_not_equal",
            .operator = .not_equal,
            .cell = .{ .decimal = nan },
            .value = .{ .decimal = 1 },
            .expected = false,
        },
        .{
            .name = "nan_cell_less",
            .operator = .less,
            .cell = .{ .decimal = nan },
            .value = .{ .integer = 1 },
            .expected = false,
        },
        .{
            .name = "empty_cell",
            .operator = .not_equal,
            .cell = .empty,
            .value = .{ .decimal = 1 },
            .expected = false,
        },
        .{
            .name = "text_value",
            .operator = .not_equal,
            .cell = .{ .integer = 1 },
            .value = .{ .text = "1" },
            .expected = false,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const filter: Filter = .{
            .column = "price",
            .operator = case.operator,
            .value = case.value,
        };
        try std.testing.expectEqual(case.expected, filter.matches(case.cell));
    }
}

test "matches compares texts" {
    const Case = struct {
        name: []const u8,
        operator: Operator,
        cell: Value,
        expected: bool,
    };

    // The filter value is always "Paris".
    const cases = [_]Case{
        .{
            .name = "equal_same",
            .operator = .equal,
            .cell = .{ .text = "Paris" },
            .expected = true,
        },
        .{
            .name = "equal_other",
            .operator = .equal,
            .cell = .{ .text = "Lyon" },
            .expected = false,
        },
        .{
            .name = "equal_other_case",
            .operator = .equal,
            .cell = .{ .text = "paris" },
            .expected = false,
        },
        .{
            .name = "equal_longer",
            .operator = .equal,
            .cell = .{ .text = "Paris 15" },
            .expected = false,
        },
        .{
            .name = "not_equal_same",
            .operator = .not_equal,
            .cell = .{ .text = "Paris" },
            .expected = false,
        },
        .{
            .name = "not_equal_other",
            .operator = .not_equal,
            .cell = .{ .text = "Lyon" },
            .expected = true,
        },
        .{
            .name = "less_never",
            .operator = .less,
            .cell = .{ .text = "Lyon" },
            .expected = false,
        },
        .{
            .name = "empty_not_equal",
            .operator = .not_equal,
            .cell = .empty,
            .expected = false,
        },
        .{
            .name = "integer_cell",
            .operator = .not_equal,
            .cell = .{ .integer = 75 },
            .expected = false,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const filter: Filter = .{
            .column = "city",
            .operator = case.operator,
            .value = .{ .text = "Paris" },
        };
        try std.testing.expectEqual(case.expected, filter.matches(case.cell));
    }
}

test "matches compares booleans" {
    const Case = struct {
        name: []const u8,
        operator: Operator,
        cell: Value,
        expected: bool,
    };

    // The filter value is always true.
    const cases = [_]Case{
        .{
            .name = "equal_same",
            .operator = .equal,
            .cell = .{ .boolean = true },
            .expected = true,
        },
        .{
            .name = "equal_other",
            .operator = .equal,
            .cell = .{ .boolean = false },
            .expected = false,
        },
        .{
            .name = "not_equal_same",
            .operator = .not_equal,
            .cell = .{ .boolean = true },
            .expected = false,
        },
        .{
            .name = "not_equal_other",
            .operator = .not_equal,
            .cell = .{ .boolean = false },
            .expected = true,
        },
        .{
            .name = "less_never",
            .operator = .less,
            .cell = .{ .boolean = false },
            .expected = false,
        },
        .{
            .name = "empty_not_equal",
            .operator = .not_equal,
            .cell = .empty,
            .expected = false,
        },
        .{
            .name = "text_cell",
            .operator = .equal,
            .cell = .{ .text = "true" },
            .expected = false,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const filter: Filter = .{
            .column = "active",
            .operator = case.operator,
            .value = .{ .boolean = true },
        };
        try std.testing.expectEqual(case.expected, filter.matches(case.cell));
    }
}

test "canFilter" {
    const Case = struct {
        name: []const u8,
        value: Value,
        operator: Operator = .equal,
        column_type: Type,
        expected: bool,
    };

    const cases = [_]Case{
        .{
            .name = "integer_on_integer",
            .value = .{ .integer = 30 },
            .column_type = .integer,
            .expected = true,
        },
        .{
            .name = "integer_on_text",
            .value = .{ .integer = 30 },
            .column_type = .text,
            .expected = false,
        },
        .{
            .name = "integer_on_date",
            .value = .{ .integer = 30 },
            .column_type = .date,
            .expected = false,
        },
        .{
            .name = "integer_on_decimal",
            .value = .{ .integer = 30 },
            .column_type = .decimal,
            .expected = true,
        },
        .{
            .name = "decimal_on_decimal",
            .value = .{ .decimal = 9.5 },
            .column_type = .decimal,
            .expected = true,
        },
        .{
            .name = "decimal_on_integer",
            .value = .{ .decimal = 30.5 },
            .column_type = .integer,
            .expected = true,
        },
        .{
            .name = "decimal_on_text",
            .value = .{ .decimal = 9.5 },
            .column_type = .text,
            .expected = false,
        },
        .{
            .name = "text_on_text_equal",
            .value = .{ .text = "Paris" },
            .column_type = .text,
            .expected = true,
        },
        .{
            .name = "text_on_text_not_equal",
            .value = .{ .text = "Paris" },
            .operator = .not_equal,
            .column_type = .text,
            .expected = true,
        },
        .{
            .name = "text_on_text_less",
            .value = .{ .text = "Paris" },
            .operator = .less,
            .column_type = .text,
            .expected = false,
        },
        .{
            .name = "text_on_integer",
            .value = .{ .text = "75" },
            .column_type = .integer,
            .expected = false,
        },
        .{
            .name = "number_on_integer_less",
            .value = .{ .integer = 30 },
            .operator = .less,
            .column_type = .integer,
            .expected = true,
        },
        .{
            .name = "boolean_on_boolean_equal",
            .value = .{ .boolean = true },
            .column_type = .boolean,
            .expected = true,
        },
        .{
            .name = "boolean_on_boolean_not_equal",
            .value = .{ .boolean = false },
            .operator = .not_equal,
            .column_type = .boolean,
            .expected = true,
        },
        .{
            .name = "boolean_on_boolean_less",
            .value = .{ .boolean = true },
            .operator = .less,
            .column_type = .boolean,
            .expected = false,
        },
        .{
            .name = "boolean_on_text",
            .value = .{ .boolean = true },
            .column_type = .text,
            .expected = false,
        },
        .{
            .name = "text_on_boolean",
            .value = .{ .text = "true" },
            .column_type = .boolean,
            .expected = false,
        },
        .{
            .name = "empty_value",
            .value = .empty,
            .column_type = .integer,
            .expected = false,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const filter: Filter = .{
            .column = "age",
            .operator = case.operator,
            .value = case.value,
        };
        try std.testing.expectEqual(
            case.expected,
            filter.canFilter(case.column_type),
        );
    }
}
