const std = @import("std");
const testing = std.testing;
const Diagnostics = @import("../../../core/diagnostic.zig").Diagnostics;
const Cache = @import("../../../core/cache/repository.zig").Cache;
const TablCacheRepository = @import("repository.zig").TablCacheRepository;
const getID = @import("repository.zig").getID;

const meta = @import("meta.zig");

/// A temporary folder of caches, and the repository on it.
const Fixture = struct {
    tmp: testing.TmpDir,
    caches: std.Io.Dir,
    repository: TablCacheRepository,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const caches = try tmp.dir.createDirPathOpen(testing.io, "caches", .{
            .open_options = .{ .iterate = true },
        });
        return .{
            .tmp = tmp,
            .caches = caches,
            .repository = .new(testing.io, testing.allocator, caches),
        };
    }

    fn deinit(self: *Fixture) void {
        self.caches.close(testing.io);
        self.tmp.cleanup();
    }

    /// A cache as `list` sees it: a folder with a meta, without columns.
    fn writeCache(
        self: *Fixture,
        folder: []const u8,
        source_path: []const u8,
        nb_rows: u32,
    ) !void {
        var buffer: [1024]u8 = undefined;
        var json: std.Io.Writer = .fixed(&buffer);
        try meta.write(.{
            .format = meta.format_name,
            .version = meta.current_version,
            .rows = nb_rows,
            .source = .{ .path = source_path, .size = 0, .modified_ns = 0 },
            .options = .{ .decimal_mark = .point },
            .columns = &.{},
            .blocks = &.{.{ .first_row = 0, .rows = nb_rows, .columns = &.{} }},
        }, &json);

        try self.caches.createDirPath(testing.io, folder);
        try self.writeIn(folder, meta.file_name, json.buffered());
    }

    fn writeIn(self: *Fixture, folder: []const u8, name: []const u8, data: []const u8) !void {
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ folder, name });
        try self.caches.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// The caches, sorted by id: the order of a folder is not fixed.
    /// Free them with `free`.
    fn list(self: *Fixture) ![]Cache {
        var diagnostics: Diagnostics = .{};
        const caches = try self.repository.repository().list(testing.allocator, &diagnostics);
        std.mem.sort(Cache, caches, {}, idBefore);
        try testing.expectEqual(0, diagnostics.size);
        return caches;
    }

    fn free(caches: []Cache) void {
        for (caches) |cache| {
            testing.allocator.free(cache.id);
            if (cache.source_path) |path| testing.allocator.free(path);
        }
        testing.allocator.free(caches);
    }

    fn idBefore(_: void, a: Cache, b: Cache) bool {
        return std.mem.lessThan(u8, a.id, b.id);
    }
};

test "getID gives the same id for the same path only" {
    const id = getID("/data/lyon.csv");

    try testing.expectEqualStrings(&id, &getID("/data/lyon.csv"));
    try testing.expect(!std.mem.eql(u8, &id, &getID("/data/paris.csv")));
    for (id) |char| try testing.expect(std.ascii.isHex(char));
}

test "deleteCache removes the cache of a source only" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache(&getID("/data/lyon.csv"), "/data/lyon.csv", 3);
    try fixture.writeCache(&getID("/data/paris.csv"), "/data/paris.csv", 5);

    try fixture.repository.deleteCache("/data/lyon.csv");

    const caches = try fixture.list();
    defer Fixture.free(caches);
    try testing.expectEqual(1, caches.len);
    try testing.expectEqualStrings("/data/paris.csv", caches[0].source_path.?);
}

test "delete removes the cache with this id only" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache(&getID("/data/lyon.csv"), "/data/lyon.csv", 3);
    try fixture.writeCache(&getID("/data/paris.csv"), "/data/paris.csv", 5);
    var diagnostics: Diagnostics = .{};

    try fixture.repository.repository().delete(&getID("/data/lyon.csv"), &diagnostics);

    const caches = try fixture.list();
    defer Fixture.free(caches);
    try testing.expectEqual(1, caches.len);
    try testing.expectEqualStrings("/data/paris.csv", caches[0].source_path.?);
    try testing.expectEqual(0, diagnostics.size);
}

test "delete gives NotFound for an id that names no cache" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache(&getID("/data/lyon.csv"), "/data/lyon.csv", 3);
    var diagnostics: Diagnostics = .{};

    try testing.expectError(
        error.NotFound,
        fixture.repository.repository().delete(&getID("/data/paris.csv"), &diagnostics),
    );

    try testing.expectEqual(1, diagnostics.size);
    const caches = try fixture.list();
    defer Fixture.free(caches);
    try testing.expectEqual(1, caches.len);
}

test "delete refuses an id that is not one, without touching the disk" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // A folder next to the caches, that a path could reach.
    try fixture.tmp.dir.createDirPath(testing.io, "victim");
    try fixture.caches.createDirPath(testing.io, "notes");

    const ids = [_][]const u8{
        "",
        "..",
        "../victim",
        "notes",
        // The length of an id, but a path.
        "../victim/aaaaaaaaaaaaaaaaaaaaaa",
        // The length of an id, but not in hexadecimal.
        "0123456789abcdef0123456789abcdeg",
    };
    for (ids) |id| {
        var diagnostics: Diagnostics = .{};
        try testing.expectError(
            error.NotFound,
            fixture.repository.repository().delete(id, &diagnostics),
        );
        try testing.expectEqual(1, diagnostics.size);
    }

    try fixture.tmp.dir.access(testing.io, "victim", .{});
    try fixture.caches.access(testing.io, "notes", .{});
}

test "list is empty when there is no cache" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(0, caches.len);
}

test "list gives the source and the rows of each cache" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache("lyon", "/data/lyon.csv", 3);
    try fixture.writeCache("paris", "/data/paris.csv", 5);

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(2, caches.len);
    try testing.expectEqualStrings("lyon", caches[0].id);
    try testing.expectEqual(.ok, caches[0].state);
    try testing.expectEqualStrings("/data/lyon.csv", caches[0].source_path.?);
    try testing.expectEqual(3, caches[0].nb_rows);
    try testing.expectEqualStrings("paris", caches[1].id);
    try testing.expectEqual(.ok, caches[1].state);
    try testing.expectEqualStrings("/data/paris.csv", caches[1].source_path.?);
    try testing.expectEqual(5, caches[1].nb_rows);
}

test "list counts every file of a cache in its size" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache("lyon", "/data/lyon.csv", 3);

    const before = try fixture.list();
    defer Fixture.free(before);
    try fixture.writeIn("lyon", "0.bytes", "0123456789");
    const after = try fixture.list();
    defer Fixture.free(after);

    try testing.expect(before[0].size_bytes > 0);
    try testing.expectEqual(before[0].size_bytes + 10, after[0].size_bytes);
}

test "list ignores the files next to the caches" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache("lyon", "/data/lyon.csv", 3);
    try fixture.caches.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "hello" });

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(1, caches.len);
}

test "list marks a cache that cannot be read as corrupted" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // An import that did not finish: files, but no meta.
    try fixture.caches.createDirPath(testing.io, "a_unfinished");
    try fixture.writeIn("a_unfinished", "0.bytes", "Paris");
    // A damaged meta.
    try fixture.caches.createDirPath(testing.io, "b_damaged");
    try fixture.writeIn("b_damaged", meta.file_name, "{");

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(2, caches.len);
    for (caches) |cache| {
        try testing.expectEqual(.corrupted, cache.state);
        try testing.expectEqual(null, cache.source_path);
        try testing.expectEqual(null, cache.nb_rows);
        // Its room is what the user gets back by deleting it.
        try testing.expect(cache.size_bytes > 0);
    }
}

test "list marks a cache of another version as invalid_version" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.caches.createDirPath(testing.io, "lyon");
    try fixture.writeIn("lyon", meta.file_name,
        \\{"format": "tabl-cache", "version": 0}
    );

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(1, caches.len);
    try testing.expectEqual(.invalid_version, caches[0].state);
    try testing.expectEqual(null, caches[0].source_path);
    try testing.expectEqual(null, caches[0].nb_rows);
}
