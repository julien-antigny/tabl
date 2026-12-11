pub const TableError = error{
    NotFound,
    Unreadable,
    Malformed,
    OutOfMemory,
    Unwritable,
    Unsupported,
    ColumnNotFound,
    /// A filter on a column whose type it cannot compare.
    ColumnNotFilterable,
    RowNotValid,
};
