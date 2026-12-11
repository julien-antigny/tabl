const std = @import("std");
const tabl = @import("tabl");

const Value = tabl.core.Value;
const Row = tabl.core.Row;

/// The number shown in front of each row.
pub const RowNumbers = union(enum) {
    /// The rows follow each other in the table, from this number.
    consecutive: u64,
    /// The number of each row in the table, in order: the rows of a
    /// filtered table do not follow each other.
    listed: []const u32,

    fn at(self: RowNumbers, index: usize) u64 {
        return switch (self) {
            .consecutive => |first| first + index,
            .listed => |numbers| numbers[index],
        };
    }

    /// The number of the last of `count` rows: the widest, as the numbers
    /// grow. Without rows, the first number of consecutive ones.
    fn last(self: RowNumbers, count: usize) u64 {
        if (count > 0) return self.at(count - 1);
        return switch (self) {
            .consecutive => |first| first,
            .listed => 0,
        };
    }
};

/// A longer value is cut and ends with `…`: one long text would otherwise
/// push every other column out of the screen.
pub const max_width = 30;

/// Draws the names and the rows, numbered by `numbers`, within
/// `terminal_width` characters. Returns the number of hidden columns.
pub fn print(
    out: *std.Io.Writer,
    allocator: std.mem.Allocator,
    names: []const []const u8,
    rows: []const Row,
    numbers: RowNumbers,
    terminal_width: usize,
) !usize {
    const layout = try Layout.new(
        allocator,
        names,
        rows,
        numbers,
        terminal_width,
    );
    defer allocator.free(layout.widths);

    try layout.drawLine(out, "┌", "┬", "┐");
    try layout.drawNames(out, names);
    try layout.drawLine(out, "├", "┼", "┤");
    for (rows, 0..) |row, index| {
        try layout.drawRow(out, row, numbers.at(index));
    }
    try layout.drawLine(out, "└", "┴", "┘");

    return layout.hidden();
}

/// Writes a value as plain text. An empty value writes nothing.
pub fn writeValue(out: *std.Io.Writer, value: Value) std.Io.Writer.Error!void {
    switch (value) {
        .empty => {},
        .text => |text| try out.writeAll(text),
        .integer => |integer| try out.print("{d}", .{integer}),
        .decimal => |decimal| try out.print("{d}", .{decimal}),
        .boolean => |boolean| try out.print("{}", .{boolean}),
        .date => |days| try writeDate(out, tabl.core.CalendarDate.fromDays(days)),
    }
}

/// Writes a date as YYYY-MM-DD. A year before 1 or after 9999, only found
/// in a damaged cache, is written as is.
fn writeDate(
    out: *std.Io.Writer,
    date: tabl.core.CalendarDate,
) std.Io.Writer.Error!void {
    if (std.math.cast(u16, date.year)) |year| {
        if (year >= 1 and year <= 9999) {
            return out.print(
                "{d:0>4}-{d:0>2}-{d:0>2}",
                .{ year, date.month, date.day },
            );
        }
    }
    try out.print(
        "{d}-{d:0>2}-{d:0>2}",
        .{ date.year, date.month, date.day },
    );
}

const Alignment = enum { left, right };

/// Which columns are drawn, and how wide: the first `head` ones and the
/// last `tail` ones, with a `…` column between them if some are hidden.
const Layout = struct {
    /// The width of each column of the table, drawn or not.
    widths: []usize,
    /// The width of the row numbers.
    number_width: usize,
    head: usize,
    tail: usize,

    fn new(
        allocator: std.mem.Allocator,
        names: []const []const u8,
        rows: []const Row,
        numbers: RowNumbers,
        terminal_width: usize,
    ) !Layout {
        const widths = try allocator.alloc(usize, names.len);

        var buffer: [64]u8 = undefined;
        for (widths, names, 0..) |*width, name, column| {
            width.* = textWidth(name);
            for (rows) |row| {
                width.* = @max(
                    width.*,
                    textWidth(cellText(row.values[column], &buffer)),
                );
            }
            width.* = std.math.clamp(width.*, 1, max_width);
        }

        const last_row = numbers.last(rows.len);
        const number_width = @max(
            textWidth("#"),
            std.fmt.count("{d}", .{last_row}),
        );

        // Left border, row numbers and right border: `│ 12 │`.
        const budget = terminal_width -| (number_width + 4);
        const columns = names.len;

        // Takes a column at the start, then one at the end, while they fit.
        // Each one costs its width and `│ ` + ` `; the `…` column costs 4,
        // only while some columns are left out.
        var head: usize = 0;
        var tail: usize = 0;
        var used: usize = 0;
        while (head + tail < columns) {
            const from_head = head <= tail;
            const column = if (from_head) head else columns - 1 - tail;
            const ellipsis: usize = if (head + tail + 1 < columns) 4 else 0;
            if (used + widths[column] + 3 + ellipsis > budget) break;

            used += widths[column] + 3;
            if (from_head) head += 1 else tail += 1;
        }

        // Too narrow even for the first column: it is drawn cut rather
        // than drawing no column at all.
        if (head == 0 and columns > 0) {
            const ellipsis: usize = if (columns > 1) 4 else 0;
            widths[0] = @max(1, budget -| ellipsis -| 3);
            head = 1;
        }

        return .{
            .widths = widths,
            .number_width = number_width,
            .head = head,
            .tail = tail,
        };
    }

    fn hidden(self: Layout) usize {
        return self.widths.len - self.head - self.tail;
    }

    /// The number of columns drawn, the `…` one included.
    fn slotCount(self: Layout) usize {
        return self.head + self.tail + @intFromBool(self.hidden() > 0);
    }

    /// The column drawn at `index`, or null for the `…` column.
    fn slot(self: Layout, index: usize) ?usize {
        if (index < self.head) return index;
        if (self.hidden() > 0 and index == self.head) return null;
        return self.widths.len - (self.slotCount() - index);
    }

    fn slotWidth(self: Layout, index: usize) usize {
        return if (self.slot(index)) |column| self.widths[column] else 1;
    }

    fn drawLine(
        self: Layout,
        out: *std.Io.Writer,
        left: []const u8,
        middle: []const u8,
        right: []const u8,
    ) !void {
        try out.writeAll(left);
        try out.splatBytesAll("─", self.number_width + 2);
        for (0..self.slotCount()) |index| {
            try out.writeAll(middle);
            try out.splatBytesAll("─", self.slotWidth(index) + 2);
        }
        try out.writeAll(right);
        try out.writeByte('\n');
    }

    fn drawNames(
        self: Layout,
        out: *std.Io.Writer,
        names: []const []const u8,
    ) !void {
        try out.writeAll("│ ");
        try writeCell(out, "#", self.number_width, .right);
        for (0..self.slotCount()) |index| {
            try out.writeAll(" │ ");
            const name = if (self.slot(index)) |column| names[column] else "…";
            try writeCell(out, name, self.slotWidth(index), .left);
        }
        try out.writeAll(" │\n");
    }

    fn drawRow(self: Layout, out: *std.Io.Writer, row: Row, number: u64) !void {
        var buffer: [64]u8 = undefined;

        try out.writeAll("│ ");
        try writeCell(
            out,
            std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable,
            self.number_width,
            .right,
        );
        for (0..self.slotCount()) |index| {
            try out.writeAll(" │ ");
            if (self.slot(index)) |column| {
                const value = row.values[column];
                try writeCell(
                    out,
                    cellText(value, &buffer),
                    self.widths[column],
                    alignmentOf(value),
                );
            } else {
                try writeCell(out, "…", 1, .left);
            }
        }
        try out.writeAll(" │\n");
    }
};

/// The text of a value in a cell. An empty value is drawn `·`, so it is
/// not taken for a text of spaces. Only a text is not copied in `buffer`:
/// a longer number is cut, as it is wider than a cell anyway.
fn cellText(value: Value, buffer: []u8) []const u8 {
    switch (value) {
        .empty => return "·",
        .text => |text| return text,
        else => {
            var writer: std.Io.Writer = .fixed(buffer);
            writeValue(&writer, value) catch {};
            return writer.buffered();
        },
    }
}

/// Numbers are aligned on the right, so their digits line up.
fn alignmentOf(value: Value) Alignment {
    return switch (value) {
        .integer, .decimal => .right,
        else => .left,
    };
}

/// Writes a text in `width` characters: padded if shorter,
/// cut with `…` if longer.
fn writeCell(
    out: *std.Io.Writer,
    text: []const u8,
    width: usize,
    alignment: Alignment,
) !void {
    const text_width = textWidth(text);
    if (text_width > width) {
        try writeText(out, firstChars(text, width - 1));
        return out.writeAll("…");
    }

    const padding = width - text_width;
    if (alignment == .right) try out.splatByteAll(' ', padding);
    try writeText(out, text);
    if (alignment == .left) try out.splatByteAll(' ', padding);
}

/// Writes a text, with its control characters replaced:
/// they would break the frame.
fn writeText(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '\n' => try out.writeAll("↵"),
        '\t' => try out.writeAll("→"),
        0...8, 11...0x1f, 0x7f => try out.writeAll("·"),
        else => try out.writeByte(byte),
    };
}

/// The number of characters of a text, counted up to one more than
/// `max_width`: enough to know it must be cut, without reading a long text.
/// Each character takes one column: wide ones, like emoji or CJK,
/// will shift the frame on their line.
fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    for (text) |byte| {
        if (!startsChar(byte)) continue;
        width += 1;
        if (width > max_width) break;
    }
    return width;
}

/// The first `count` characters of a text.
fn firstChars(text: []const u8, count: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, index| {
        if (!startsChar(byte)) continue;
        if (seen == count) return text[0..index];
        seen += 1;
    }
    return text;
}

/// In UTF-8, every byte but a continuation one (`10xxxxxx`) starts a character.
fn startsChar(byte: u8) bool {
    return byte & 0xC0 != 0x80;
}

fn expectGrid(
    expected: []const u8,
    names: []const []const u8,
    rows: []const Row,
    first_row: u64,
    terminal_width: usize,
    hidden_columns: usize,
) !void {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    const hidden = try print(
        &out,
        std.testing.allocator,
        names,
        rows,
        .{ .consecutive = first_row },
        terminal_width,
    );

    try std.testing.expectEqualStrings(expected, out.buffered());
    try std.testing.expectEqual(hidden_columns, hidden);
}

test "print draws every column when they fit" {
    try expectGrid(
        \\┌────┬───────┬────┐
        \\│  # │ city  │ n  │
        \\├────┼───────┼────┤
        \\│  9 │ Paris │  3 │
        \\│ 10 │ ·     │ 12 │
        \\└────┴───────┴────┘
        \\
    , &.{ "city", "n" }, &.{
        .{ .values = &.{ .{ .text = "Paris" }, .{ .integer = 3 } } },
        .{ .values = &.{ .empty, .{ .integer = 12 } } },
    }, 9, 80, 0);
}

test "print hides the middle columns when they do not fit" {
    const x: Value = .{ .text = "x" };
    try expectGrid(
        \\┌───┬───┬───┬───┐
        \\│ # │ a │ … │ e │
        \\├───┼───┼───┼───┤
        \\│ 0 │ x │ … │ x │
        \\└───┴───┴───┴───┘
        \\
    , &.{ "a", "b", "c", "d", "e" }, &.{
        .{ .values = &.{ x, x, x, x, x } },
    }, 0, 20, 3);
}

test "print cuts the first column when even it does not fit" {
    try expectGrid(
        \\┌───┬──────┐
        \\│ # │ name │
        \\├───┼──────┤
        \\│ 0 │ Ale… │
        \\└───┴──────┘
        \\
    , &.{"name"}, &.{
        .{ .values = &.{.{ .text = "Alexandra" }} },
    }, 0, 12, 0);
}

test "print draws the names when there are no rows" {
    try expectGrid(
        \\┌───┬──────┐
        \\│ # │ name │
        \\├───┼──────┤
        \\└───┴──────┘
        \\
    , &.{"name"}, &.{}, 0, 80, 0);
}

test "writeCell pads, aligns and cuts" {
    const Case = struct {
        text: []const u8,
        width: usize,
        alignment: Alignment,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .text = "ab", .width = 4, .alignment = .left, .expected = "ab  " },
        .{ .text = "ab", .width = 4, .alignment = .right, .expected = "  ab" },
        .{ .text = "abcdef", .width = 4, .alignment = .left, .expected = "abc…" },
        .{ .text = "çàé’x", .width = 4, .alignment = .left, .expected = "çàé…" },
        .{ .text = "çà", .width = 3, .alignment = .right, .expected = " çà" },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.text});

        var buffer: [64]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try writeCell(&out, case.text, case.width, case.alignment);
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
}

test "writeCell keeps the frame from control characters" {
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try writeCell(&out, "a\nb\tc\rd", 7, .left);

    try std.testing.expectEqualStrings("a↵b→c·d", out.buffered());
}

test "textWidth stops counting after the maximum width" {
    try std.testing.expectEqual(0, textWidth(""));
    try std.testing.expectEqual(3, textWidth("çà’"));
    const long: [100]u8 = @splat('x');
    try std.testing.expectEqual(max_width + 1, textWidth(&long));
}

test "print numbers the rows of a filtered table as in the table" {
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const rows = [_]Row{
        .{ .values = &.{.{ .text = "Paris" }} },
        .{ .values = &.{.{ .text = "Lille" }} },
    };

    _ = try print(
        &out,
        std.testing.allocator,
        &.{"city"},
        &rows,
        .{ .listed = &.{ 3, 120 } },
        80,
    );

    try std.testing.expectEqualStrings(
        \\┌─────┬───────┐
        \\│   # │ city  │
        \\├─────┼───────┤
        \\│   3 │ Paris │
        \\│ 120 │ Lille │
        \\└─────┴───────┘
        \\
    , out.buffered());
}
