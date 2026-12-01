const std = @import("std");
const Type = @import("../../../core/table/type/type.zig").Type;
const Value = @import("../../../core/table/value.zig").Value;
const meta = @import("meta.zig");

/// The rows of one block, encoded in memory exactly as in the column files.
/// Everything starts from zero in each block: the empty bits and the text ends.
pub const BlockDraft = struct {
    allocator: std.mem.Allocator,
    /// They change on every row: they start on their own cache line,
    /// so that two drafts filled by two threads never share one.
    columns: []align(std.atomic.cache_line) ColumnDraft,
    rows: u32 = 0,
    /// Past this text size, the ends of a column switch to 64 bits.
    narrow_limit: u64 = std.math.maxInt(u32),

    pub fn new(allocator: std.mem.Allocator, types: []const Type) !BlockDraft {
        const columns = try allocator.alignedAlloc(
            ColumnDraft,
            .fromByteUnits(std.atomic.cache_line),
            types.len,
        );
        for (columns, types) |*column, column_type| {
            column.* = .{
                .data = if (widthOf(column_type)) |width|
                    .{ .values = .{ .width = width } }
                else
                    .{ .text = .{} },
            };
        }
        return .{ .allocator = allocator, .columns = columns };
    }

    pub fn deinit(self: *BlockDraft) void {
        for (self.columns) |*column| {
            column.deinit(self.allocator);
        }
        self.allocator.free(self.columns);
    }

    /// Appends one row: one value per column, of the column type or `.empty`.
    pub fn append(self: *BlockDraft, values: []const Value) !void {
        if (self.rows == std.math.maxInt(u32)) return error.TooManyRows;
        for (self.columns, values) |*column, value| {
            try column.append(
                self.allocator,
                self.rows,
                value,
                self.narrow_limit,
            );
        }
        self.rows += 1;
    }

    /// Empties the draft but keeps its memory, for the next block.
    pub fn clear(self: *BlockDraft) void {
        for (self.columns) |*column| {
            column.clear();
        }
        self.rows = 0;
    }

    /// What the meta says about one column of this block.
    pub fn blockColumn(self: BlockDraft, index: usize) meta.BlockColumn {
        return switch (self.columns[index].data) {
            .values => .{},
            .text => |text| .{
                .offset_width = text.offset_width,
                .bytes = text.bytes.items.len,
            },
        };
    }
};

/// The bytes of one column: `N.empty`, then `N.values` or `N.ends` and `N.bytes`.
pub const ColumnDraft = struct {
    empty: std.ArrayList(u8) = .empty,
    data: Data,

    pub const Data = union(enum) {
        values: ValuesDraft,
        text: TextDraft,
    };

    fn deinit(self: *ColumnDraft, allocator: std.mem.Allocator) void {
        self.empty.deinit(allocator);
        switch (self.data) {
            .values => |*values| values.bytes.deinit(allocator),
            .text => |*text| {
                text.ends.deinit(allocator);
                text.bytes.deinit(allocator);
            },
        }
    }

    fn append(
        self: *ColumnDraft,
        allocator: std.mem.Allocator,
        row: u32,
        value: Value,
        narrow_limit: u64,
    ) !void {
        try self.appendEmptyBit(allocator, row, value == .empty);
        switch (self.data) {
            .values => |*values| try values.append(allocator, value),
            .text => |*text| try text.append(allocator, value, narrow_limit),
        }
    }

    /// One bit per row, eight rows per byte: a new byte every eight rows.
    fn appendEmptyBit(
        self: *ColumnDraft,
        allocator: std.mem.Allocator,
        row: u32,
        is_empty: bool,
    ) !void {
        const bit: u3 = @intCast(row % 8);
        if (bit == 0) try self.empty.append(allocator, 0);
        if (is_empty) {
            self.empty.items[self.empty.items.len - 1] |= @as(u8, 1) << bit;
        }
    }

    fn clear(self: *ColumnDraft) void {
        self.empty.clearRetainingCapacity();
        switch (self.data) {
            .values => |*values| values.bytes.clearRetainingCapacity(),
            .text => |*text| {
                text.ends.clearRetainingCapacity();
                text.bytes.clearRetainingCapacity();
                text.offset_width = 32;
            },
        }
    }
};

/// `N.values` of a fixed-width column: one value per row, little-endian.
pub const ValuesDraft = struct {
    width: usize,
    bytes: std.ArrayList(u8) = .empty,

    /// Appends one value of the column type, or `width` zero bytes when empty.
    fn append(
        self: *ValuesDraft,
        allocator: std.mem.Allocator,
        value: Value,
    ) !void {
        const slot = try self.bytes.addManyAsSlice(allocator, self.width);
        switch (value) {
            .empty => @memset(slot, 0),
            .integer => |integer| std.mem.writeInt(
                i64,
                slot[0..8],
                integer,
                .little,
            ),
            .decimal => |decimal| std.mem.writeInt(
                u64,
                slot[0..8],
                @bitCast(decimal),
                .little,
            ),
            .date => |date| std.mem.writeInt(
                i32,
                slot[0..4],
                date,
                .little,
            ),
            .boolean => |boolean| slot[0] = @intFromBool(
                boolean,
            ),
            .text => unreachable,
        }
    }
};

/// `N.ends` and `N.bytes` of a text column.
pub const TextDraft = struct {
    ends: std.ArrayList(u8) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    offset_width: u32 = 32,

    /// Appends one text, or nothing for an empty value, then its end position.
    fn append(
        self: *TextDraft,
        allocator: std.mem.Allocator,
        value: Value,
        narrow_limit: u64,
    ) !void {
        const text = switch (value) {
            .empty => "",
            .text => |text| text,
            .integer, .decimal, .boolean, .date => unreachable,
        };
        try self.bytes.appendSlice(allocator, text);

        const end: u64 = self.bytes.items.len;
        if (self.offset_width == 32 and end > narrow_limit) {
            try self.widen(allocator);
        }
        switch (self.offset_width) {
            32 => std.mem.writeInt(
                u32,
                try self.ends.addManyAsArray(allocator, 4),
                @intCast(end),
                .little,
            ),
            64 => std.mem.writeInt(
                u64,
                try self.ends.addManyAsArray(allocator, 8),
                end,
                .little,
            ),
            else => unreachable,
        }
    }

    /// Rewrites the ends already written in 64 bits.
    fn widen(self: *TextDraft, allocator: std.mem.Allocator) !void {
        var wide: std.ArrayList(u8) = .empty;
        errdefer wide.deinit(allocator);
        try wide.ensureTotalCapacityPrecise(allocator, self.ends.items.len * 2);

        var position: usize = 0;
        while (position < self.ends.items.len) : (position += 4) {
            const end = std.mem.readInt(u32, self.ends.items[position..][0..4], .little);
            std.mem.writeInt(u64, wide.addManyAsArrayAssumeCapacity(8), end, .little);
        }

        self.ends.deinit(allocator);
        self.ends = wide;
        self.offset_width = 64;
    }
};

/// Width in bytes of one value in `N.values`, null for text.
pub fn widthOf(column_type: Type) ?usize {
    return switch (column_type) {
        .integer, .decimal => 8,
        .date => 4,
        .boolean => 1,
        .text => null,
    };
}

const testing = std.testing;

test "append encodes each column as its files" {
    var draft: BlockDraft = try .new(testing.allocator, &.{ .text, .integer });
    defer draft.deinit();

    try draft.append(&.{ .{ .text = "Paris" }, .{ .integer = 2100000 } });
    try draft.append(&.{ .{ .text = "Lyon" }, .{ .integer = 520000 } });
    try draft.append(&.{ .{ .text = "Nice" }, .empty });

    try testing.expectEqual(3, draft.rows);

    const city = draft.columns[0];
    try testing.expectEqualSlices(u8, &.{0b000}, city.empty.items);
    try testing.expectEqualSlices(u8, &.{ 5, 0, 0, 0, 9, 0, 0, 0, 13, 0, 0, 0 }, city.data.text.ends.items);
    try testing.expectEqualStrings("ParisLyonNice", city.data.text.bytes.items);

    const population = draft.columns[1];
    try testing.expectEqualSlices(u8, &.{0b100}, population.empty.items);
    try testing.expectEqualSlices(u8, &.{
        0x20, 0x0b, 0x20, 0, 0, 0, 0, 0,
        0x40, 0xef, 0x07, 0, 0, 0, 0, 0,
        0,    0,    0,    0, 0, 0, 0, 0,
    }, population.data.values.bytes.items);
}

test "append encodes every fixed-width type" {
    const Case = struct {
        name: []const u8,
        type: Type,
        value: Value,
        expected: []const u8,
    };

    const cases = [_]Case{
        .{
            .name = "integer",
            .type = .integer,
            .value = .{ .integer = -2 },
            .expected = &.{ 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        },
        .{
            .name = "decimal",
            .type = .decimal,
            .value = .{ .decimal = 1.5 },
            .expected = &.{ 0, 0, 0, 0, 0, 0, 0xf8, 0x3f },
        },
        .{
            .name = "date",
            .type = .date,
            .value = .{ .date = 1 },
            .expected = &.{ 1, 0, 0, 0 },
        },
        .{
            .name = "boolean",
            .type = .boolean,
            .value = .{ .boolean = true },
            .expected = &.{1},
        },
        .{
            .name = "empty_date",
            .type = .date,
            .value = .empty,
            .expected = &.{ 0, 0, 0, 0 },
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var draft: BlockDraft = try .new(testing.allocator, &.{case.type});
        defer draft.deinit();
        try draft.append(&.{case.value});

        try testing.expectEqualSlices(u8, case.expected, draft.columns[0].data.values.bytes.items);
    }
}

test "append starts a new empty byte every eight rows" {
    var draft: BlockDraft = try .new(testing.allocator, &.{.boolean});
    defer draft.deinit();

    const rows = [_]Value{ .empty, .{ .boolean = true }, .empty, .empty, .{ .boolean = false }, .empty, .empty, .empty, .empty };
    for (rows) |value| {
        try draft.append(&.{value});
    }

    try testing.expectEqualSlices(u8, &.{ 0b1110_1101, 0b1 }, draft.columns[0].empty.items);
}

test "append switches the ends to 64 bits past the narrow limit" {
    var draft: BlockDraft = try .new(testing.allocator, &.{.text});
    defer draft.deinit();
    draft.narrow_limit = 6;

    try draft.append(&.{.{ .text = "abc" }});
    try draft.append(&.{.{ .text = "de" }});
    try testing.expectEqual(32, draft.blockColumn(0).offset_width);

    try draft.append(&.{.{ .text = "fg" }});

    try testing.expectEqualDeep(meta.BlockColumn{ .offset_width = 64, .bytes = 7 }, draft.blockColumn(0));
    try testing.expectEqualSlices(u8, &.{
        3, 0, 0, 0, 0, 0, 0, 0,
        5, 0, 0, 0, 0, 0, 0, 0,
        7, 0, 0, 0, 0, 0, 0, 0,
    }, draft.columns[0].data.text.ends.items);
}

test "clear starts the next block from zero" {
    var draft: BlockDraft = try .new(testing.allocator, &.{ .text, .integer });
    defer draft.deinit();
    draft.narrow_limit = 2;

    try draft.append(&.{ .{ .text = "Paris" }, .empty });
    draft.clear();
    try draft.append(&.{ .empty, .{ .integer = 1 } });

    try testing.expectEqual(1, draft.rows);
    try testing.expectEqualSlices(u8, &.{0b1}, draft.columns[0].empty.items);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, draft.columns[0].data.text.ends.items);
    try testing.expectEqualDeep(meta.BlockColumn{ .offset_width = 32, .bytes = 0 }, draft.blockColumn(0));
    try testing.expectEqualSlices(u8, &.{0b0}, draft.columns[1].empty.items);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, draft.columns[1].data.values.bytes.items);
    try testing.expectEqualDeep(meta.BlockColumn{}, draft.blockColumn(1));
}
