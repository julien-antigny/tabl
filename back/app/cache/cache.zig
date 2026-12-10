const std = @import("std");
const core = @import("../../core.zig");
const CachesError = @import("errors.zig").CachesError;

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    /// From the biggest to the smallest: the first ones are worth deleting.
    caches: []const core.Cache,
    /// The room all the caches take on the disk.
    total_bytes: u64,

    pub fn deinit(self: Result) void {
        self.arena.deinit();
    }
};

/// The caches kept on the disk, as the user manages them: they see what
/// they weigh, then delete the ones they choose.
pub const Caches = struct {
    repository: core.CacheRepository,

    pub fn new(repository: core.CacheRepository) Caches {
        return .{ .repository = repository };
    }

    pub fn list(
        self: Caches,
        gpa: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) CachesError!Result {
        // The list and its paths are many small allocations: freed at once.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const caches = self.repository.list(
            arena.allocator(),
            diagnostics,
        ) catch |err| {
            return fail(err, "cannot list the caches", diagnostics);
        };
        std.mem.sort(core.Cache, caches, {}, biggerFirst);

        var total_bytes: u64 = 0;
        for (caches) |cache| total_bytes += cache.size_bytes;

        return .{
            .arena = arena,
            .caches = caches,
            .total_bytes = total_bytes,
        };
    }

    /// Deletes a cache the user chose by its id, as `list` gives it.
    pub fn delete(
        self: Caches,
        id: []const u8,
        diagnostics: *core.Diagnostics,
    ) CachesError!void {
        self.repository.delete(id, diagnostics) catch |err| {
            return fail(err, "cannot delete the cache", diagnostics);
        };
    }

    pub fn clear(
        self: Caches,
        gpa: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) CachesError!void {
        const res = try self.list(gpa, diagnostics);
        defer res.deinit();

        for (res.caches) |cache| {
            try self.delete(cache.id, diagnostics);
        }
    }
};

/// The same size is ordered by id, so that the list does not change from
/// one call to the next: unlike the source, every cache has one.
fn biggerFirst(_: void, a: core.Cache, b: core.Cache) bool {
    if (a.size_bytes != b.size_bytes) return a.size_bytes > b.size_bytes;
    return std.mem.lessThan(u8, a.id, b.id);
}

fn fail(
    err: CachesError,
    message: []const u8,
    diagnostics: *core.Diagnostics,
) CachesError {
    diagnostics.push(.{
        .layer = .app,
        .kind = err,
        .message = message,
        .cause = diagnostics.last(),
    });
    return err;
}

test "list sorts the caches from the biggest and sums their sizes" {
    var repository: core.MockCacheRepository = .{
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
    var diagnostics: core.Diagnostics = .{};

    const result = try Caches.new(repository.repository()).list(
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

test "list gives an empty list when there is no cache" {
    var repository: core.MockCacheRepository = .{};
    var diagnostics: core.Diagnostics = .{};

    const result = try Caches.new(repository.repository()).list(
        std.testing.allocator,
        &diagnostics,
    );
    defer result.deinit();

    try std.testing.expectEqual(0, result.caches.len);
    try std.testing.expectEqual(0, result.total_bytes);
}

test "list translates a repository failure and stacks its diagnostic" {
    var repository: core.MockCacheRepository = .{ .failure = error.Unreadable };
    var diagnostics: core.Diagnostics = .{};

    try std.testing.expectError(
        error.Unreadable,
        Caches.new(repository.repository()).list(
            std.testing.allocator,
            &diagnostics,
        ),
    );

    try std.testing.expectEqual(2, diagnostics.size);
    try std.testing.expectEqual(.app, diagnostics.last().?.layer);
    try std.testing.expectEqual(.infra, diagnostics.last().?.cause.?.layer);
}

test "delete deletes the cache with the given id" {
    var repository: core.MockCacheRepository = .{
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
    var diagnostics: core.Diagnostics = .{};

    try Caches.new(repository.repository()).delete("lyon", &diagnostics);

    try std.testing.expectEqualStrings("lyon", repository.deleted.?);
    try std.testing.expectEqual(0, diagnostics.size);
}

test "delete translates an unknown id and stacks its diagnostic" {
    var repository: core.MockCacheRepository = .{};
    var diagnostics: core.Diagnostics = .{};

    try std.testing.expectError(
        error.NotFound,
        Caches.new(repository.repository()).delete("lyon", &diagnostics),
    );

    try std.testing.expectEqual(null, repository.deleted);
    try std.testing.expectEqual(2, diagnostics.size);
    try std.testing.expectEqual(.app, diagnostics.last().?.layer);
    try std.testing.expectEqual(.infra, diagnostics.last().?.cause.?.layer);
}

test "clear deletes every cache, whatever its state" {
    var repository: core.MockCacheRepository = .{
        .caches = &.{
            .{ .id = "lyon", .state = .ok, .source_path = "/data/lyon.csv", .size_bytes = 10, .nb_rows = 1 },
            .{ .id = "old", .state = .invalid_version, .source_path = null, .size_bytes = 20, .nb_rows = null },
            .{ .id = "broken", .state = .corrupted, .source_path = null, .size_bytes = 30, .nb_rows = null },
        },
    };
    var diagnostics: core.Diagnostics = .{};

    try Caches.new(repository.repository()).clear(std.testing.allocator, &diagnostics);

    try std.testing.expectEqual(3, repository.nb_deleted);
    try std.testing.expectEqual(0, diagnostics.size);
}

test "clear does nothing when there is no cache" {
    var repository: core.MockCacheRepository = .{};
    var diagnostics: core.Diagnostics = .{};

    try Caches.new(repository.repository()).clear(std.testing.allocator, &diagnostics);

    try std.testing.expectEqual(0, repository.nb_deleted);
    try std.testing.expectEqual(0, diagnostics.size);
}

test "clear deletes nothing when the caches cannot be listed" {
    var repository: core.MockCacheRepository = .{
        .caches = &.{
            .{ .id = "lyon", .state = .ok, .source_path = "/data/lyon.csv", .size_bytes = 10, .nb_rows = 1 },
        },
        .failure = error.Unreadable,
    };
    var diagnostics: core.Diagnostics = .{};

    try std.testing.expectError(
        error.Unreadable,
        Caches.new(repository.repository()).clear(std.testing.allocator, &diagnostics),
    );

    try std.testing.expectEqual(0, repository.nb_deleted);
    try std.testing.expectEqual(2, diagnostics.size);
    try std.testing.expectEqual(.app, diagnostics.last().?.layer);
}
