const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const CacheError = @import("errors.zig").CacheError;

/// Whether a cache can be used, so the user knows which ones to delete.
pub const CacheState = enum {
    ok,
    corrupted,
    invalid_version,
};

/// What the user sees of a cache: the file it was built from,
/// and the room it takes on the disk.
pub const Cache = struct {
    id: []const u8,
    state: CacheState,
    source_path: ?[]const u8,
    size_bytes: u64,
    nb_rows: ?u32,
};

/// The caches kept on the disk, to show them to the user.
/// How and where they are stored is up to the adapter.
pub const CacheRepository = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        list: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            diagnostics: *Diagnostics,
        ) CacheError![]Cache,
    };

    /// Every cache, in no given order. The list and its texts are
    /// allocated with `allocator` and belong to the caller: an arena frees
    /// them at once. On error, at least one diagnostic is pushed.
    pub fn list(
        self: CacheRepository,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) CacheError![]Cache {
        return self.vtable.list(self.ptr, allocator, diagnostics);
    }
};
