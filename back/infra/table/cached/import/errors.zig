const std = @import("std");
const core = @import("../../../../core.zig");

pub const ImportError = core.TableError || std.Io.Cancelable || error{
    TypeMismatch,
};

/// Stacks the diagnostic of a failed import on the one of its cause.
pub fn fail(err: ImportError, diagnostics: *core.Diagnostics) ImportError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        .message = "cannot import the table",
        .cause = diagnostics.last(),
    });
    return err;
}
