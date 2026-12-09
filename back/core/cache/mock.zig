const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const cache_port = @import("repository.zig");
const Cache = cache_port.Cache;
const CacheRepository = cache_port.CacheRepository;
const CacheError = @import("errors.zig").CacheError;

pub const MockCacheRepository = struct {
    caches: []const Cache = &.{},
    failure: ?CacheError = null,

    pub fn repository(self: *MockCacheRepository) CacheRepository {
        return .{
            .ptr = self,
            .vtable = &.{
                .list = list,
            },
        };
    }

    /// Copies the caches with `allocator`, as an adapter would: a caller
    /// that does not free them, or frees them too soon, is caught by the
    /// testing allocator.
    fn list(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) CacheError![]Cache {
        const self: *MockCacheRepository = @ptrCast(@alignCast(ptr));
        if (self.failure) |failure| {
            diagnostics.push(.{
                .layer = .infra,
                .kind = failure,
                .message = "mock failure",
            });
            return failure;
        }

        const copies = try allocator.alloc(Cache, self.caches.len);
        for (copies, self.caches) |*copy, cache| {
            copy.* = cache;
            copy.id = try allocator.dupe(u8, cache.id);
            if (cache.source_path) |path| copy.source_path = try allocator.dupe(u8, path);
        }
        return copies;
    }
};
