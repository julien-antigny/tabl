const std = @import("std");
const tabl = @import("tabl");
const ParseError = @import("errors.zig").ParseError;

/// Reads a filter written `column operator number`, such as `age > 30`
/// or `price <= 9.5`.
/// The operator is the first `<`, `>`, `=` or `!` of the text: a column
/// whose name holds one of them cannot be filtered yet. Spaces around the
/// column and the value do not count. The column points into `text`.
pub fn parseFilter(text: []const u8) ParseError!tabl.core.Filter {
    const at = std.mem.indexOfAny(u8, text, "<>=!") orelse
        return ParseError.InvalidFilter;
    const doubled = at + 1 < text.len and text[at + 1] == '=';
    const operator: tabl.core.Operator = switch (text[at]) {
        '<' => if (doubled) .less_or_equal else .less,
        '>' => if (doubled) .greater_or_equal else .greater,
        '!' => if (doubled) .not_equal else return ParseError.InvalidFilter,
        // `==` is read as `=`, as many languages write it.
        '=' => .equal,
        else => unreachable,
    };
    const end = at + @as(usize, if (doubled) 2 else 1);

    const column = std.mem.trim(u8, text[0..at], " ");
    if (column.len == 0) return ParseError.InvalidFilter;
    const value = std.mem.trim(u8, text[end..], " ");
    return .{
        .column = column,
        .operator = operator,
        .value = try parseNumber(value),
    };
}

/// Reads an integer, or else a decimal written with a point or a comma,
/// like the CSV files themselves. The text keeps to digits, a sign, one
/// mark and an exponent: `nan`, `inf` or `0x10` are not values to filter
/// with.
fn parseNumber(text: []const u8) ParseError!tabl.core.Value {
    if (std.fmt.parseInt(i64, text, 10)) |integer| {
        return .{ .integer = integer };
    } else |_| {}

    // A longer text is no number anyone types; the buffer stays small.
    var buffer: [64]u8 = undefined;
    if (text.len == 0 or text.len > buffer.len) {
        return ParseError.InvalidFilter;
    }
    for (text, 0..) |char, i| {
        buffer[i] = switch (char) {
            '0'...'9', '+', '-', '.', 'e', 'E' => char,
            ',' => '.',
            else => return ParseError.InvalidFilter,
        };
    }
    const decimal = std.fmt.parseFloat(f64, buffer[0..text.len]) catch
        return ParseError.InvalidFilter;

    return .{ .decimal = decimal };
}

// Tests

test "parseFilter" {
    const Case = struct {
        name: []const u8,
        text: []const u8,
        expected: ParseError!tabl.core.Filter,
    };

    const cases = [_]Case{
        .{
            .name = "ok_greater",
            .text = "age > 30",
            .expected = .{
                .column = "age",
                .operator = .greater,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_no_spaces",
            .text = "age>30",
            .expected = .{
                .column = "age",
                .operator = .greater,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_many_spaces",
            .text = "  age   >=  30 ",
            .expected = .{
                .column = "age",
                .operator = .greater_or_equal,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_less",
            .text = "age < 30",
            .expected = .{
                .column = "age",
                .operator = .less,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_less_or_equal",
            .text = "age <= 30",
            .expected = .{
                .column = "age",
                .operator = .less_or_equal,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_equal",
            .text = "age = 30",
            .expected = .{
                .column = "age",
                .operator = .equal,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_double_equal",
            .text = "age == 30",
            .expected = .{
                .column = "age",
                .operator = .equal,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_not_equal",
            .text = "age != 30",
            .expected = .{
                .column = "age",
                .operator = .not_equal,
                .value = .{ .integer = 30 },
            },
        },
        .{
            .name = "ok_negative",
            .text = "balance < -5",
            .expected = .{
                .column = "balance",
                .operator = .less,
                .value = .{ .integer = -5 },
            },
        },
        .{
            .name = "ok_column_with_spaces",
            .text = "zip code = 75001",
            .expected = .{
                .column = "zip code",
                .operator = .equal,
                .value = .{ .integer = 75001 },
            },
        },
        .{
            .name = "ok_decimal_point",
            .text = "price > 9.5",
            .expected = .{
                .column = "price",
                .operator = .greater,
                .value = .{ .decimal = 9.5 },
            },
        },
        .{
            .name = "ok_decimal_comma",
            .text = "price > 9,5",
            .expected = .{
                .column = "price",
                .operator = .greater,
                .value = .{ .decimal = 9.5 },
            },
        },
        .{
            .name = "ok_negative_decimal",
            .text = "balance < -0.5",
            .expected = .{
                .column = "balance",
                .operator = .less,
                .value = .{ .decimal = -0.5 },
            },
        },
        .{
            .name = "ok_exponent",
            .text = "price < 1e3",
            .expected = .{
                .column = "price",
                .operator = .less,
                .value = .{ .decimal = 1000 },
            },
        },
        .{
            .name = "error_no_operator",
            .text = "age 30",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_lone_exclamation",
            .text = "age ! 30",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_no_column",
            .text = "> 30",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_no_value",
            .text = "age >",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_not_an_integer",
            .text = "age > thirty",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_two_marks",
            .text = "price > 9.5.1",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_nan",
            .text = "price > nan",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_inf",
            .text = "price > inf",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_hexadecimal",
            .text = "price > 0x10",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_empty",
            .text = "",
            .expected = ParseError.InvalidFilter,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.expected, parseFilter(case.text));
    }
}
