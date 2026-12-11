const std = @import("std");
const core = @import("../../../../core.zig");
const EmptyMask = @import("../empty_mask.zig").EmptyMask;
const TextColumn = @import("../text_column.zig").TextColumn;
const ValuesColumn = @import("../values_column.zig").ValuesColumn;

pub const Block = struct {
    first_row: u32,
    rows: u32,
    columns: []Column,
};

pub const Column = struct {
    empty: EmptyMask,
    data: union(enum) {
        text: TextColumn,
        values: ValuesColumn,
    },

    pub fn value(self: Column, row: u32) core.Value {
        if (self.empty.isEmpty(row)) return .empty;
        return switch (self.data) {
            .text => |text| .{ .text = text.text(row) },
            .values => |values| values.value(row),
        };
    }
};

/// Orders the blocks by their first row.
pub fn startsBefore(_: void, a: Block, b: Block) bool {
    if (a.first_row != b.first_row) return a.first_row < b.first_row;
    return a.rows < b.rows;
}

/// Whether `block` starts at `row` or before it: finds the block of a row.
pub fn startsAtOrBefore(row: u32, block: Block) bool {
    return block.first_row <= row;
}
