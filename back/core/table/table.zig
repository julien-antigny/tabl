const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const Header = @import("header.zig").Header;
const TableError = @import("errors.zig").TableError;
const Value = @import("value.zig").Value;
const Filter = @import("filter.zig").Filter;

/// How a table compares with the source it was imported from.
pub const Freshness = enum {
    /// The source has not changed since the import.
    fresh,
    /// The source has changed since the import: the table is outdated.
    stale,
    /// The source no longer exists: the table is all that is left.
    source_missing,
};

/// What `prepare` had to do to make a table readable.
pub const Preparation = enum {
    /// The table was ready already: nothing was done (a warm read).
    ready,
    /// The table had to be prepared from its source first (a cold read).
    prepared,
};

/// A table already imported, where any cell can be read directly.
///
/// The table does not own its lifecycle: whoever created the adapter
/// behind it opens and closes the underlying resources.
///
/// `prepare` makes the table ready to be read: see its documentation.
pub const Table = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        prepare: *const fn (
            ptr: *anyopaque,
            diagnostics: *Diagnostics,
        ) TableError!Preparation,
        header: *const fn (
            ptr: *anyopaque,
            diagnostics: *Diagnostics,
        ) TableError!Header,
        rowCount: *const fn (
            ptr: *anyopaque,
            diagnostics: *Diagnostics,
        ) TableError!u32,
        value: *const fn (
            ptr: *anyopaque,
            row: u32,
            column: usize,
        ) Value,
        freshness: *const fn (
            ptr: *anyopaque,
            diagnostics: *Diagnostics,
        ) TableError!Freshness,
        getIndexesWithFilter: *const fn (
            ptr: *anyopaque,
            filter: Filter,
            allocator: std.mem.Allocator,
            diagnostics: *Diagnostics,
        ) TableError![]u32,
    };

    /// Makes the table ready to be read. This is where the slow work happens
    /// (mapping files, importing a source) and where most errors come from:
    /// calling it first decides when, and on which thread, that work is done.
    ///
    /// Returns whether something had to be done: `.prepared` for a cold read,
    /// `.ready` for a warm one.
    ///
    /// A table not prepared yet is prepared by the first call to `header`,
    /// `rowCount` or `freshness`. Either way, the first answer, success or
    /// error, is kept for the next calls.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn prepare(self: Table, diagnostics: *Diagnostics) TableError!Preparation {
        return self.vtable.prepare(self.ptr, diagnostics);
    }

    /// Returns the column names, in order.
    ///
    /// The names stay valid as long as the table exists.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn header(self: Table, diagnostics: *Diagnostics) TableError!Header {
        return self.vtable.header(self.ptr, diagnostics);
    }

    /// Returns the number of rows. Rows are numbered from 0 to `rowCount() - 1`.
    ///
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn rowCount(self: Table, diagnostics: *Diagnostics) TableError!u32 {
        return self.vtable.rowCount(self.ptr, diagnostics);
    }

    /// Returns the value of one cell: `.empty` when the cell has no value.
    /// A text stays valid as long as the table exists.
    ///
    /// `prepare`, `header` or `rowCount` must have succeeded before:
    /// `value` cannot fail.
    /// `row` must be below `rowCount()` and `column` below the number of
    /// names in the header: any other call is a programming error.
    pub fn value(self: Table, row: u32, column: usize) Value {
        return self.vtable.value(self.ptr, row, column);
    }

    /// Tells whether the source has changed since the import.
    ///
    /// An outdated table can still be read: deciding what to do is up to the caller.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn freshness(self: Table, diagnostics: *Diagnostics) TableError!Freshness {
        return self.vtable.freshness(self.ptr, diagnostics);
    }

    /// Returns the numbers of the rows that pass `filter`, in order: the
    /// rows themselves are read with `value`. The list is allocated with
    /// `allocator` and belongs to the caller.
    ///
    /// A table not prepared yet is prepared first, as by `header`.
    /// Fails with `ColumnNotFound` when no column has the name of the filter,
    /// and with `ColumnNotFilterable` when its type cannot be compared.
    /// On error, at least one entry is pushed onto `diagnostics`.
    pub fn getIndexesWithFilter(
        self: Table,
        filter: Filter,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) TableError![]u32 {
        return self.vtable.getIndexesWithFilter(
            self.ptr,
            filter,
            allocator,
            diagnostics,
        );
    }
};
