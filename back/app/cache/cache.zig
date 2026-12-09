const std = @import("std");
const Diagnostics = @import("../../core/diagnostic.zig").Diagnostics;
const cache_port = @import("../../core/cache/repository.zig");
const Cache = cache_port.Cache;
const CacheRepository = cache_port.CacheRepository;
const MockCacheRepository = @import("../../core/cache/mock.zig").MockCacheRepository;
const ListCachesError = @import("errors.zig").ListCachesError;

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    /// From the biggest to the smallest: the first ones are worth deleting.
    caches: []const Cache,
    /// The room all the caches take on the disk.
    total_bytes: u64,

    pub fn deinit(self: Result) void {
        self.arena.deinit();
    }
};

/// Lists the caches kept on the disk, for the user to see what they weigh.
pub const ListCaches = struct {
    repository: CacheRepository,

    pub fn new(repository: CacheRepository) ListCaches {
        return .{ .repository = repository };
    }

    pub fn run(
        self: ListCaches,
        gpa: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) ListCachesError!Result {
        // The list and its paths are many small allocations: freed at once.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const caches = self.repository.list(
            arena.allocator(),
            diagnostics,
        ) catch |err| {
            return fail(err, diagnostics);
        };
        std.mem.sort(Cache, caches, {}, biggerFirst);

        var total_bytes: u64 = 0;
        for (caches) |cache| total_bytes += cache.size_bytes;

        return .{
            .arena = arena,
            .caches = caches,
            .total_bytes = total_bytes,
        };
    }
};

/// The same size is ordered by id, so that the list does not change from
/// one call to the next: unlike the source, every cache has one.
fn biggerFirst(_: void, a: Cache, b: Cache) bool {
    if (a.size_bytes != b.size_bytes) return a.size_bytes > b.size_bytes;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn fail(err: ListCachesError, diagnostics: *Diagnostics) ListCachesError {
    diagnostics.push(.{
        .layer = .app,
        .kind = err,
        .message = "cannot list the caches",
        .cause = diagnostics.last(),
    });
    return err;
}

test "run sorts the caches from the biggest and sums their sizes" {
    var repository: MockCacheRepository = .{
        .caches = &.{
            .{
                .id = "small",
                .state = .corrupted,
                .source_path = null,
                .size_bytes = 10,
                .nb_rows = null,
            },
            .{
                .id = "big",
                .state = .ok,
                .source_path = "/data/big.csv",
                .size_bytes = 300,
                .nb_rows = 30,
            },
            .{
                .id = "b",
                .state = .invalid_version,
                .source_path = null,
                .size_bytes = 50,
                .nb_rows = null,
            },
            .{
                .id = "a",
                .state = .ok,
                .source_path = "/data/a.csv",
                .size_bytes = 50,
                .nb_rows = 5,
            },
        },
    };
    var diagnostics: Diagnostics = .{};

    const result = try ListCaches.new(repository.repository()).run(
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expectEqual(410, result.total_bytes);
    try std.testing.expectEqual(4, result.caches.len);
    const expected = [_][]const u8{ "big", "a", "b", "small" };
    for (expected, result.caches) |id, cache| {
        try std.testing.expectEqualStrings(id, cache.id);
    }
}

test "run gives an empty list when there is no cache" {
    var repository: MockCacheRepository = .{};
    var diagnostics: Diagnostics = .{};

    const result = try ListCaches.new(repository.repository()).run(
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expectEqual(0, result.caches.len);
    try std.testing.expectEqual(0, result.total_bytes);
}

test "run translates a repository failure and stacks its diagnostic" {
    var repository: MockCacheRepository = .{ .failure = error.Unreadable };
    var diagnostics: Diagnostics = .{};

    try std.testing.expectError(
        error.Unreadable,
        ListCaches.new(repository.repository()).run(
            std.testing.allocator,
            &diagnostics,
        ),
    );

    try std.testing.expectEqual(2, diagnostics.size);
    try std.testing.expectEqual(.app, diagnostics.last().?.layer);
    try std.testing.expectEqual(.infra, diagnostics.last().?.cause.?.layer);
}
