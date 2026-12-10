const std = @import("std");
const core = @import("../../../core.zig");

pub const ImportError = core.TableError || std.Io.Cancelable || error{
    TypeMismatch,
};
