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

    /// The caches, sorted by source: the order of a folder is not fixed.
    /// Free them with `free`.
    fn list(self: *Fixture) ![]Cache {
        var diagnostics: Diagnostics = .{};
        const caches = try self.repository.repository().list(testing.allocator, &diagnostics);
        std.mem.sort(Cache, caches, {}, sourceBefore);
        try testing.expectEqual(0, diagnostics.size);
        return caches;
    }

    fn free(caches: []Cache) void {
        for (caches) |cache| {
            testing.allocator.free(cache.id);
            testing.allocator.free(cache.source_path);
        }
        testing.allocator.free(caches);
    }

    fn sourceBefore(_: void, a: Cache, b: Cache) bool {
        return std.mem.lessThan(u8, a.source_path, b.source_path);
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
    try testing.expectEqualStrings("/data/paris.csv", caches[0].source_path);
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
    try testing.expectEqualStrings("/data/lyon.csv", caches[0].source_path);
    try testing.expectEqual(3, caches[0].nb_rows);
    try testing.expectEqualStrings("paris", caches[1].id);
    try testing.expectEqualStrings("/data/paris.csv", caches[1].source_path);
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

test "list ignores a cache that cannot be read" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeCache("lyon", "/data/lyon.csv", 3);
    // An import that did not finish: files, but no meta.
    try fixture.caches.createDirPath(testing.io, "unfinished");
    try fixture.writeIn("unfinished", "0.bytes", "Paris");
    // A damaged meta.
    try fixture.caches.createDirPath(testing.io, "damaged");
    try fixture.writeIn("damaged", meta.file_name, "{");

    const caches = try fixture.list();
    defer Fixture.free(caches);

    try testing.expectEqual(1, caches.len);
    try testing.expectEqualStrings("/data/lyon.csv", caches[0].source_path);
}
