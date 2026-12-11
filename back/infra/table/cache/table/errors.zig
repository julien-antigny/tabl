const std = @import("std");
const core = @import("../../../../core.zig");
const meta = @import("../meta.zig");
const CacheTable = @import("table.zig").CacheTable;

/// Pushes the diagnostic of a failure, located in the file at fault,
/// then returns the error translated for the core.
pub fn fail(
    table: *CacheTable,
    err: anyerror,
    diagnostics: *core.Diagnostics,
) core.TableError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        .message = messageOf(table, err),
        .location = .{ .path = locationOf(table, err) },
    });
    return translate(err);
}

fn locationOf(table: *CacheTable, err: anyerror) []const u8 {
    if (err == error.FileNotFound or table.current_file.len == 0) {
        return table.path;
    }
    return std.fmt.bufPrint(
        &table.location_buffer,
        "{s}/{s}",
        .{ table.path, table.current_file },
    ) catch table.path;
}

fn messageOf(table: *CacheTable, err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "cache not found",
        error.OutOfMemory => "out of memory",
        error.Incomplete => "incomplete cache (meta.json is missing)",
        error.NotACache => "not a tabl cache",
        error.UnsupportedVersion => std.fmt.bufPrint(
            &table.message_buffer,
            "unsupported cache version (expected {d})",
            .{meta.current_version},
        ) catch "unsupported cache version",
        error.InvalidMeta => "invalid meta.json",
        error.InvalidOffsetWidth => "invalid offset width",
        error.InvalidBlocks => "invalid blocks",
        error.PathIsNotAbsolute => "source path is not absolute",
        error.MissingColumnFile => "missing column file",
        error.SizeMismatch => "file size does not match meta.json",
        error.MaskSizeMismatch => "empty mask size does not match meta.json",
        error.LastEndMismatch => "value positions do not match the text size",
        else => std.fmt.bufPrint(
            &table.message_buffer,
            "cannot read cache ({t})",
            .{err},
        ) catch "cannot read cache",
    };
}

fn translate(err: anyerror) core.TableError {
    return switch (err) {
        error.FileNotFound => core.TableError.NotFound,
        error.OutOfMemory => core.TableError.OutOfMemory,
        error.NotACache,
        error.UnsupportedVersion,
        => core.TableError.Unsupported,
        error.Incomplete,
        error.InvalidMeta,
        error.InvalidOffsetWidth,
        error.InvalidBlocks,
        error.PathIsNotAbsolute,
        error.MissingColumnFile,
        error.SizeMismatch,
        error.MaskSizeMismatch,
        error.LastEndMismatch,
        => core.TableError.Malformed,
        else => core.TableError.Unreadable,
    };
}
