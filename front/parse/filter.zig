const std = @import("std");
const tabl = @import("tabl");
const ParseError = @import("errors.zig").ParseError;

/// Reads a filter written `column operator integer`, such as `age > 30`.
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
        .value = std.fmt.parseInt(i64, value, 10) catch
            return ParseError.InvalidFilter,
    };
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
                .value = 30,
            },
        },
        .{
            .name = "ok_no_spaces",
            .text = "age>30",
            .expected = .{
                .column = "age",
                .operator = .greater,
                .value = 30,
            },
        },
        .{
            .name = "ok_many_spaces",
            .text = "  age   >=  30 ",
            .expected = .{
                .column = "age",
                .operator = .greater_or_equal,
                .value = 30,
            },
        },
        .{
            .name = "ok_less",
            .text = "age < 30",
            .expected = .{
                .column = "age",
                .operator = .less,
                .value = 30,
            },
        },
        .{
            .name = "ok_less_or_equal",
            .text = "age <= 30",
            .expected = .{
                .column = "age",
                .operator = .less_or_equal,
                .value = 30,
            },
        },
        .{
            .name = "ok_equal",
            .text = "age = 30",
            .expected = .{
                .column = "age",
                .operator = .equal,
                .value = 30,
            },
        },
        .{
            .name = "ok_double_equal",
            .text = "age == 30",
            .expected = .{
                .column = "age",
                .operator = .equal,
                .value = 30,
            },
        },
        .{
            .name = "ok_not_equal",
            .text = "age != 30",
            .expected = .{
                .column = "age",
                .operator = .not_equal,
                .value = 30,
            },
        },
        .{
            .name = "ok_negative",
            .text = "balance < -5",
            .expected = .{
                .column = "balance",
                .operator = .less,
                .value = -5,
            },
        },
        .{
            .name = "ok_column_with_spaces",
            .text = "zip code = 75001",
            .expected = .{
                .column = "zip code",
                .operator = .equal,
                .value = 75001,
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
