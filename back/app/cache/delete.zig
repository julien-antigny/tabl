const std = @import("std");
const Diagnostics = @import("../../core/diagnostic.zig").Diagnostics;
const CacheRepository = @import("../../core/cache/repository.zig").CacheRepository;
const MockCacheRepository = @import("../../core/cache/mock.zig").MockCacheRepository;
const DeleteCacheError = @import("errors.zig").DeleteCacheError;

/// Deletes a cache the user chose by its id, as ListCaches shows it.
pub const DeleteCache = struct {
    repository: CacheRepository,

    pub fn new(repository: CacheRepository) DeleteCache {
        return .{ .repository = repository };
    }

    pub fn run(
        self: DeleteCache,
        id: []const u8,
        diagnostics: *Diagnostics,
    ) DeleteCacheError!void {
        self.repository.delete(id, diagnostics) catch |err| {
            diagnostics.push(.{
                .layer = .app,
                .kind = err,
                .message = "cannot delete the cache",
                .cause = diagnostics.last(),
            });
            return err;
        };
    }
};

test "run deletes the cache with the given id" {
    var repository: MockCacheRepository = .{
        .caches = &.{
            .{
                .id = "lyon",
                .state = .ok,
                .source_path = "/data/lyon.csv",
                .size_bytes = 10,
                .nb_rows = 1,
            },
        },
    };
    var diagnostics: Diagnostics = .{};

    try DeleteCache.new(repository.repository()).run("lyon", &diagnostics);

    try std.testing.expectEqualStrings("lyon", repository.deleted.?);
    try std.testing.expectEqual(0, diagnostics.size);
}

test "run translates an unknown id and stacks its diagnostic" {
    var repository: MockCacheRepository = .{};
    var diagnostics: Diagnostics = .{};

    try std.testing.expectError(
        error.NotFound,
        DeleteCache.new(repository.repository()).run("lyon", &diagnostics),
    );

    try std.testing.expectEqual(null, repository.deleted);
    try std.testing.expectEqual(2, diagnostics.size);
    try std.testing.expectEqual(.app, diagnostics.last().?.layer);
    try std.testing.expectEqual(.infra, diagnostics.last().?.cause.?.layer);
}
