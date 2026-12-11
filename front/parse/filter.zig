const std = @import("std");
const tabl = @import("tabl");
const ParseError = @import("errors.zig").ParseError;

/// Reads a filter written `column operator value`, such as `age > 30`,
/// `price <= 9.5` or `city = Paris`.
/// The operator is the first `<`, `>`, `=` or `!` of the text: a column
/// whose name holds one of them cannot be filtered yet. Spaces around the
/// column and the value do not count. The column and a text value point
/// into `text`.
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
        .value = try parseValue(value),
    };
}

/// Reads the value of a filter. Between double quotes it is a text, kept
/// as written: `"Le Mans"`, or `"75001"` to compare with a text column.
/// Without quotes it is a boolean (`true` or `false`, in any case), a
/// number when it reads as one, else a text.
/// A quote anywhere else is refused: there is no escape for it yet.
fn parseValue(text: []const u8) ParseError!tabl.core.Value {
    if (text.len == 0) return ParseError.InvalidFilter;

    if (text[0] == '"') {
        // An empty text would pass no cell: an empty cell has no value.
        if (text.len < 3 or text[text.len - 1] != '"') {
            return ParseError.InvalidFilter;
        }
        const quoted = text[1 .. text.len - 1];
        if (std.mem.indexOfScalar(u8, quoted, '"') != null) {
            return ParseError.InvalidFilter;
        }
        return .{ .text = quoted };
    }

    if (std.mem.indexOfScalar(u8, text, '"') != null) {
        return ParseError.InvalidFilter;
    }
    // The same words as in the CSV files, so that `TRUE` finds what the
    // import read as a boolean.
    if (tabl.core.parseBoolean(text)) |boolean| {
        return .{ .boolean = boolean };
    }
    return parseNumber(text) orelse .{ .text = text };
}

/// Reads an integer, or else a decimal written with a point or a comma,
/// like the CSV files themselves. The text keeps to digits, a sign, one
/// mark and an exponent: `nan`, `inf` or `0x10` are no numbers, and are
/// read as texts.
fn parseNumber(text: []const u8) ?tabl.core.Value {
    if (std.fmt.parseInt(i64, text, 10)) |integer| {
        return .{ .integer = integer };
    } else |_| {}

    // A longer text is no number anyone types; the buffer stays small.
    var buffer: [64]u8 = undefined;
    if (text.len > buffer.len) return null;
    for (text, 0..) |char, i| {
        buffer[i] = switch (char) {
            '0'...'9', '+', '-', '.', 'e', 'E' => char,
            ',' => '.',
            else => return null,
        };
    }
    const decimal = std.fmt.parseFloat(f64, buffer[0..text.len]) catch
        return null;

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
            .name = "ok_text",
            .text = "city = Paris",
            .expected = .{
                .column = "city",
                .operator = .equal,
                .value = .{ .text = "Paris" },
            },
        },
        .{
            .name = "ok_text_not_equal",
            .text = "city != Paris",
            .expected = .{
                .column = "city",
                .operator = .not_equal,
                .value = .{ .text = "Paris" },
            },
        },
        .{
            .name = "ok_text_with_spaces",
            .text = "city = Le Mans",
            .expected = .{
                .column = "city",
                .operator = .equal,
                .value = .{ .text = "Le Mans" },
            },
        },
        .{
            .name = "ok_quoted_text",
            .text = "city = \"Le Mans\"",
            .expected = .{
                .column = "city",
                .operator = .equal,
                .value = .{ .text = "Le Mans" },
            },
        },
        .{
            .name = "ok_quoted_keeps_spaces",
            .text = "city = \" Paris \"",
            .expected = .{
                .column = "city",
                .operator = .equal,
                .value = .{ .text = " Paris " },
            },
        },
        .{
            .name = "ok_quoted_number",
            .text = "zip = \"75001\"",
            .expected = .{
                .column = "zip",
                .operator = .equal,
                .value = .{ .text = "75001" },
            },
        },
        .{
            .name = "ok_quoted_operator",
            .text = "note = \"a>b\"",
            .expected = .{
                .column = "note",
                .operator = .equal,
                .value = .{ .text = "a>b" },
            },
        },
        .{
            .name = "ok_nan_is_text",
            .text = "price > nan",
            .expected = .{
                .column = "price",
                .operator = .greater,
                .value = .{ .text = "nan" },
            },
        },
        .{
            .name = "ok_hexadecimal_is_text",
            .text = "price > 0x10",
            .expected = .{
                .column = "price",
                .operator = .greater,
                .value = .{ .text = "0x10" },
            },
        },
        .{
            .name = "ok_boolean_true",
            .text = "active = true",
            .expected = .{
                .column = "active",
                .operator = .equal,
                .value = .{ .boolean = true },
            },
        },
        .{
            .name = "ok_boolean_any_case",
            .text = "active != FALSE",
            .expected = .{
                .column = "active",
                .operator = .not_equal,
                .value = .{ .boolean = false },
            },
        },
        .{
            .name = "ok_quoted_boolean_is_text",
            .text = "word = \"true\"",
            .expected = .{
                .column = "word",
                .operator = .equal,
                .value = .{ .text = "true" },
            },
        },
        .{
            .name = "ok_longer_word_is_text",
            .text = "word = truer",
            .expected = .{
                .column = "word",
                .operator = .equal,
                .value = .{ .text = "truer" },
            },
        },
        .{
            .name = "error_unclosed_quote",
            .text = "city = \"Paris",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_empty_quotes",
            .text = "city = \"\"",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_lone_quote",
            .text = "city = \"",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_quote_inside_quotes",
            .text = "city = \"Pa\"ris\"",
            .expected = ParseError.InvalidFilter,
        },
        .{
            .name = "error_quote_without_quotes",
            .text = "city = Pa\"ris",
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
