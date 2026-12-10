const std = @import("std");
const Diagnostics = @import("../diagnostic.zig").Diagnostics;
const cache_port = @import("repository.zig");
const Cache = cache_port.Cache;
const CacheRepository = cache_port.CacheRepository;
const CacheError = @import("errors.zig").CacheError;

pub const MockCacheRepository = struct {
    caches: []const Cache = &.{},
    failure: ?CacheError = null,
    /// The id given to the last `delete` that succeeded: a test checks
    /// that the right cache was asked for.
    deleted: ?[]const u8 = null,
    /// How many `delete` succeeded: a test of a loop counts them, since
    /// `deleted` may point to memory the caller has already freed.
    nb_deleted: usize = 0,

    pub fn repository(self: *MockCacheRepository) CacheRepository {
        return .{
            .ptr = self,
            .vtable = &.{
                .list = list,
                .delete = delete,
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
        try self.fail(diagnostics);

        const copies = try allocator.alloc(Cache, self.caches.len);
        for (copies, self.caches) |*copy, cache| {
            copy.* = cache;
            copy.id = try allocator.dupe(u8, cache.id);
            if (cache.source_path) |path| copy.source_path = try allocator.dupe(u8, path);
        }
        return copies;
    }

    /// Only an id of `caches` can be deleted, like on the disk. The list is
    /// not changed: `deleted` tells what was asked.
    fn delete(
        ptr: *anyopaque,
        id: []const u8,
        diagnostics: *Diagnostics,
    ) CacheError!void {
        const self: *MockCacheRepository = @ptrCast(@alignCast(ptr));
        try self.fail(diagnostics);

        for (self.caches) |cache| {
            if (!std.mem.eql(u8, cache.id, id)) continue;
            self.deleted = id;
            self.nb_deleted += 1;
            return;
        }
        diagnostics.push(.{
            .layer = .infra,
            .kind = error.NotFound,
            .message = "mock: no cache with this id",
        });
        return error.NotFound;
    }

    fn fail(self: *MockCacheRepository, diagnostics: *Diagnostics) CacheError!void {
        const failure = self.failure orelse return;
        diagnostics.push(.{
            .layer = .infra,
            .kind = failure,
            .message = "mock failure",
        });
        return failure;
    }
};
