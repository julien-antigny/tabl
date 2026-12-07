const std = @import("std");
const tabl = @import("tabl");

const Value = tabl.Value;
const Row = tabl.Row;

/// A longer value is cut and ends with `…`: one long text would otherwise
/// push every other column out of the screen.
pub const max_width = 30;

/// What the grid could not draw, for the summary under it.
pub const Drawn = struct {
    hidden_columns: usize,
};

/// Draws the names and the rows, numbered from `first_row`,
/// within `terminal_width` characters.
pub fn print(
    out: *std.Io.Writer,
    allocator: std.mem.Allocator,
    names: []const []const u8,
    rows: []const Row,
    first_row: u64,
    terminal_width: usize,
) !Drawn {
    const layout = try Layout.new(
        allocator,
        names,
        rows,
        first_row,
        terminal_width,
    );
    defer layout.deinit(allocator);

    try layout.drawLine(out, "┌", "┬", "┐");
    try layout.drawNames(out, names);
    try layout.drawLine(out, "├", "┼", "┤");
    for (rows, 0..) |row, index| {
        try layout.drawRow(out, row, first_row + index);
    }
    try layout.drawLine(out, "└", "┴", "┘");

    return .{ .hidden_columns = names.len - layout.columnCount() };
}

/// Writes a value as plain text. An empty value writes nothing.
pub fn writeValue(out: *std.Io.Writer, value: Value) std.Io.Writer.Error!void {
    switch (value) {
        .empty => {},
        .text => |text| try out.writeAll(text),
        .integer => |integer| try out.print("{d}", .{integer}),
        .decimal => |decimal| try out.print("{d}", .{decimal}),
        .boolean => |boolean| try out.print("{}", .{boolean}),
        .date => |days| try writeDate(out, tabl.CalendarDate.fromDays(days)),
    }
}

/// Writes a date as YYYY-MM-DD. A year before 1 or after 9999, only found
/// in a damaged cache, is written as is.
fn writeDate(
    out: *std.Io.Writer,
    date: tabl.CalendarDate,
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

/// Which columns are drawn, and how wide.
const Layout = struct {
    /// The width of each column of the table, drawn or not.
    widths: []usize,
    /// The columns drawn, in order; null is the `…` column.
    slots: []?usize,
    /// The width of the row numbers.
    number_width: usize,

    fn new(
        allocator: std.mem.Allocator,
        names: []const []const u8,
        rows: []const Row,
        first_row: u64,
        terminal_width: usize,
    ) !Layout {
        const widths = try allocator.alloc(usize, names.len);
        errdefer allocator.free(widths);

        var buffer: [cell_buffer_len]u8 = undefined;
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

        const last_row = first_row + rows.len -| 1;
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

        const hidden = columns - head - tail;
        const slots = try allocator.alloc(
            ?usize,
            head + tail + @intFromBool(hidden > 0),
        );
        for (slots[0..head], 0..) |*slot, column| slot.* = column;
        if (hidden > 0) slots[head] = null;
        for (slots[slots.len - tail ..], columns - tail..) |*slot, column| slot.* = column;

        return .{
            .widths = widths,
            .slots = slots,
            .number_width = number_width,
        };
    }

    fn deinit(self: Layout, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        allocator.free(self.widths);
    }

    /// The number of columns of the table drawn, without the `…` column.
    fn columnCount(self: Layout) usize {
        var count: usize = 0;
        for (self.slots) |slot| count += @intFromBool(slot != null);
        return count;
    }

    fn slotWidth(self: Layout, slot: ?usize) usize {
        return if (slot) |column| self.widths[column] else 1;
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
        for (self.slots) |slot| {
            try out.writeAll(middle);
            try out.splatBytesAll("─", self.slotWidth(slot) + 2);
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
        for (self.slots) |slot| {
            try out.writeAll(" │ ");
            const name = if (slot) |column| names[column] else "…";
            try writeCell(out, name, self.slotWidth(slot), .left);
        }
        try out.writeAll(" │\n");
    }

    fn drawRow(self: Layout, out: *std.Io.Writer, row: Row, number: u64) !void {
        var buffer: [cell_buffer_len]u8 = undefined;

        try out.writeAll("│ ");
        try writeCell(
            out,
            std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable,
            self.number_width,
            .right,
        );
        for (self.slots) |slot| {
            try out.writeAll(" │ ");
            if (slot) |column| {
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

/// Enough for any value but a text, which is not copied: a longer
/// number is cut by the grid anyway.
const cell_buffer_len = 64;

/// The text of a value in a cell. An empty value is drawn `·`, so it is
/// not taken for a text of spaces.
fn cellText(value: Value, buffer: *[cell_buffer_len]u8) []const u8 {
    switch (value) {
        .empty => return "·",
        .text => |text| return text,
        else => {
            var writer: std.Io.Writer = .fixed(buffer);
            // A number longer than the buffer is cut, as it is wider than a cell.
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
    var glyphs: Glyphs = .{ .text = text };

    const text_width = textWidth(text);
    if (text_width > width) {
        for (0..width - 1) |_| try out.writeAll(glyphs.next().?);
        return out.writeAll("…");
    }

    const padding = width - text_width;
    if (alignment == .right) try out.splatByteAll(' ', padding);
    while (glyphs.next()) |glyph| try out.writeAll(glyph);
    if (alignment == .left) try out.splatByteAll(' ', padding);
}

/// The number of characters of a text, counted up to one more than
/// `max_width`: enough to know it must be cut, without reading a long text.
fn textWidth(text: []const u8) usize {
    var glyphs: Glyphs = .{ .text = text };
    var width: usize = 0;
    while (width <= max_width) : (width += 1) {
        _ = glyphs.next() orelse break;
    }
    return width;
}

/// Walks a text one character at a time, as drawn in a cell.
/// Each character takes one column: wide ones, like emoji or CJK,
/// will shift the frame on their line.
const Glyphs = struct {
    text: []const u8,
    index: usize = 0,

    const replacement = "\u{FFFD}";

    fn next(self: *Glyphs) ?[]const u8 {
        if (self.index >= self.text.len) return null;

        const rest = self.text[self.index..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return self.skipByte();
        if (len > rest.len) return self.skipByte();
        const bytes = rest[0..len];
        _ = std.unicode.utf8Decode(bytes) catch return self.skipByte();
        self.index += len;

        // A control character would break the frame.
        if (len == 1) return switch (bytes[0]) {
            '\n' => "↵",
            '\t' => "→",
            0...8, 11...0x1f, 0x7f => "·",
            else => bytes,
        };
        return bytes;
    }

    /// A byte that is not UTF-8 is drawn as `�`.
    fn skipByte(self: *Glyphs) []const u8 {
        self.index += 1;
        return replacement;
    }
};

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

    const drawn = try print(
        &out,
        std.testing.allocator,
        names,
        rows,
        first_row,
        terminal_width,
    );

    try std.testing.expectEqualStrings(expected, out.buffered());
    try std.testing.expectEqual(hidden_columns, drawn.hidden_columns);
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

test "writeCell keeps the frame from control characters and bad bytes" {
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try writeCell(&out, "a\nb\tc\rd\xffe", 9, .left);

    try std.testing.expectEqualStrings("a↵b→c·d\u{FFFD}e", out.buffered());
}

test "textWidth stops counting after the maximum width" {
    try std.testing.expectEqual(0, textWidth(""));
    try std.testing.expectEqual(3, textWidth("çà’"));
    const long: [100]u8 = @splat('x');
    try std.testing.expectEqual(max_width + 1, textWidth(&long));
}
