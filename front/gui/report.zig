const std = @import("std");

const tabl = @import("tabl");

const ErrorDiagnostic = tabl.diagnostic.ErrorDiagnostic;

/// Le message d'un diagnostic et de ses causes, une par ligne.
pub fn message(
    allocator: std.mem.Allocator,
    diagnostic: *const ErrorDiagnostic,
) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    write(&out.writer, diagnostic) catch return error.OutOfMemory;
    return out.written();
}

fn write(writer: *std.Io.Writer, diagnostic: *const ErrorDiagnostic) std.Io.Writer.Error!void {
    try writeLine(writer, "", diagnostic);

    var current: ?*const ErrorDiagnostic = diagnostic.cause;
    while (current) |cause| : (current = cause.cause) {
        try writeLine(writer, "\ncause : ", cause);
    }
}

fn writeLine(
    writer: *std.Io.Writer,
    prefix: []const u8,
    diagnostic: *const ErrorDiagnostic,
) std.Io.Writer.Error!void {
    try writer.print("{s}{s}", .{ prefix, diagnostic.message });

    if (diagnostic.location) |location| {
        try writer.print(" ({s}", .{location.path});
        if (location.line) |line| try writer.print(", ligne {d}", .{line});
        try writer.writeAll(")");
    }
}
