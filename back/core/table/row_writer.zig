const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const Row = @import("row.zig").Row;
const TableError = @import("errors.zig").TableError;

/// Writes rows of a table, block by block. It is given by `Writer.rowWriters`.
///
/// Each row writer has its own block: several can be written at the same
/// time, one per thread.
pub const RowWriter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        row: *const fn (
            ptr: *anyopaque,
            row: Row,
            diagnostics: *Diagnostics,
        ) TableError!void,
        endBlock: *const fn (
            ptr: *anyopaque,
            part: usize,
            diagnostics: *Diagnostics,
        ) TableError!void,
    };

    /// Adds one row to the current block.
    ///
    /// The row only needs to stay valid during the call, so a row returned
    /// by `RowReader.next` can be passed as is.
    /// It must have as many values as the header has names:
    /// passing any other row is a programming error.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn row(self: RowWriter, value: Row, diagnostics: *Diagnostics) TableError!void {
        return self.vtable.row(self.ptr, value, diagnostics);
    }

    /// Ends the block of the rows added since the last call: they are
    /// written, and the next rows start a new block.
    ///
    /// `part` is the place of these rows in the table: blocks are ordered
    /// by it, whatever the order in which they end. Each block has its own.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn endBlock(self: RowWriter, part: usize, diagnostics: *Diagnostics) TableError!void {
        return self.vtable.endBlock(self.ptr, part, diagnostics);
    }
};
