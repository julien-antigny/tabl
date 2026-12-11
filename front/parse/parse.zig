//! Reads what a user types, in the CLI or in the GUI, into the structures
//! of the core: both fronts speak the same language.

pub const ParseError = @import("errors.zig").ParseError;
pub const parseFilter = @import("filter.zig").parseFilter;

test {
    _ = @import("filter.zig");
}
