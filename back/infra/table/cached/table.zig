const std = @import("std");
const core = @import("../../../core.zig");
const CsvReader = @import("../csv/reader.zig").CsvReader;
const CacheTable = @import("../cache/table/table.zig").CacheTable;
const CacheWriter = @import("../cache/writer.zig").CacheWriter;
const CacheOptions = @import("../cache/meta.zig").Options;
const TablCacheRepository = @import("../cache/repository.zig").TablCacheRepository;
const getID = @import("../cache/repository.zig").getID;
const CacheId = @import("../cache/repository.zig").CacheID;
const Import = @import("import/import.zig").Import;
const ImportOptions = @import("import/import.zig").ImportOptions;

pub const CachedTable = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    caches: std.Io.Dir,
    source_dir: std.Io.Dir,
    source_path: []const u8,
    options: ImportOptions,

    id: CacheId = undefined,
    /// Reads the cache once it is known: its path points to `id`,
    /// so the table must not move once opened.
    inner: ?CacheTable = null,
    opened: bool = false,
    /// `.prepared` when the source had to be imported, `.ready` when its
    /// cache was reused.
    preparation: core.Preparation = .ready,
    open_error: ?core.TableError = null,

    pub fn new(
        io: std.Io,
        allocator: std.mem.Allocator,
        caches: std.Io.Dir,
        source_dir: std.Io.Dir,
        source_path: []const u8,
        options: ImportOptions,
    ) CachedTable {
        return .{
            .io = io,
            .allocator = allocator,
            .caches = caches,
            .source_dir = source_dir,
            .source_path = source_path,
            .options = options,
        };
    }

    pub fn close(self: *CachedTable) void {
        if (self.inner) |*inner| inner.close();
        self.* = .new(
            self.io,
            self.allocator,
            self.caches,
            self.source_dir,
            self.source_path,
            self.options,
        );
    }

    pub fn table(self: *CachedTable) core.Table {
        return .{
            .ptr = self,
            .vtable = &.{
                .prepare = prepare,
                .header = header,
                .rowCount = rowCount,
                .value = value,
                .freshness = freshness,
                .getIndexesWithFilter = getIndexesWithFilter,
            },
        };
    }

    /// Opens the cache of the source if it is up to date, otherwise imports
    /// the source into a new cache first: this may take long.
    fn prepare(ptr: *anyopaque, diagnostics: *core.Diagnostics) core.TableError!core.Preparation {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.preparation;
    }

    fn header(ptr: *anyopaque, diagnostics: *core.Diagnostics) core.TableError!core.Header {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.inner.?.table().header(diagnostics);
    }

    fn rowCount(ptr: *anyopaque, diagnostics: *core.Diagnostics) core.TableError!u32 {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.inner.?.table().rowCount(diagnostics);
    }

    fn value(ptr: *anyopaque, row: u32, column: usize) core.Value {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.opened);
        return self.inner.?.table().value(row, column);
    }

    fn freshness(
        ptr: *anyopaque,
        diagnostics: *core.Diagnostics,
    ) core.TableError!core.Freshness {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.inner.?.table().freshness(diagnostics);
    }

    fn getIndexesWithFilter(
        ptr: *anyopaque,
        filter: core.Filter,
        allocator: std.mem.Allocator,
        diagnostics: *core.Diagnostics,
    ) core.TableError![]u32 {
        const self: *CachedTable = @ptrCast(@alignCast(ptr));
        try self.open(diagnostics);
        return self.inner.?.table().getIndexesWithFilter(
            filter,
            allocator,
            diagnostics,
        );
    }

    /// The first answer, success or error, is kept for the next calls.
    fn open(self: *CachedTable, diagnostics: *core.Diagnostics) core.TableError!void {
        if (self.opened) return;
        if (self.open_error) |err| return self.fail(
            err,
            err,
            "the table could not be opened",
            diagnostics,
        );

        self.load(diagnostics) catch |err| {
            self.open_error = err;
            return err;
        };

        self.opened = true;
    }

    fn load(self: *CachedTable, diagnostics: *core.Diagnostics) core.TableError!void {
        // The id comes from the canonical path, so that the same source
        // gives the same cache whatever the path it was opened with.
        const real_path = self.source_dir.realPathFileAlloc(
            self.io,
            self.source_path,
            self.allocator,
        ) catch |err| return self.fail(
            err,
            if (err == error.FileNotFound) error.NotFound else error.Unreadable,
            "cannot find the source",
            diagnostics,
        );
        defer self.allocator.free(real_path);

        self.id = getID(real_path);

        // `new` opens nothing: the cache is read and checked by `isFresh`.
        self.inner = CacheTable.new(
            self.io,
            self.allocator,
            self.caches,
            &self.id,
        );
        if (self.isFresh()) return;

        // Otherwise the cache is built again. `close` resets `inner` on the
        // same path: its next call reads the new cache, no need to create it.
        self.inner.?.close();
        const repository: TablCacheRepository = .new(
            self.io,
            self.allocator,
            self.caches,
        );
        repository.deleteCache(real_path) catch |err| return self.fail(
            err,
            error.Unwritable,
            "cannot delete the outdated cache",
            diagnostics,
        );
        try self.import(real_path, diagnostics);
        self.preparation = .prepared;

        // Prepare it now, so that `value` can be read right after `prepare`.
        _ = try self.inner.?.table().prepare(diagnostics);
    }

    /// Whether the cache exists, is complete, matches the source and was
    /// imported with the same options: other ones would give other values.
    /// A missing or damaged cache is not an error here: it is built again,
    /// so its diagnostics are left out.
    fn isFresh(self: *CachedTable) bool {
        var probe: core.Diagnostics = .{};
        const inner = &self.inner.?;
        const state = inner.table().freshness(&probe) catch return false;
        const options = inner.options(&probe) catch return false;
        return state == .fresh and std.meta.eql(options, self.cacheOptions());
    }

    /// The import options that the cache records.
    fn cacheOptions(self: *const CachedTable) CacheOptions {
        return .{
            .decimal_mark = self.options.decimal_mark,
            .sample_rows = self.options.sample_rows,
        };
    }

    fn import(
        self: *CachedTable,
        real_path: []const u8,
        diagnostics: *core.Diagnostics,
    ) core.TableError!void {
        var source: CsvReader = .new(
            self.io,
            self.allocator,
            self.source_dir,
            self.source_path,
        );
        defer source.close();

        // The writer reads the source from `caches`: a relative path would
        // point inside it, so it is given the absolute one.
        var writer: CacheWriter = .new(
            self.io,
            self.allocator,
            self.caches,
            &self.id,
            real_path,
            self.cacheOptions(),
        );
        defer writer.close();

        _ = Import.new(source.reader(), writer.writer(), self.options).run(
            self.io,
            self.allocator,
            diagnostics,
        ) catch |err| return switch (err) {
            // The diagnostic of the import says which value does not fit.
            error.TypeMismatch => error.Malformed,
            // TODO: TableError cannot say that the import was cancelled.
            error.Canceled => error.Unreadable,
            else => |table_error| table_error,
        };
    }

    fn fail(
        self: *CachedTable,
        cause: anyerror,
        err: core.TableError,
        message: []const u8,
        diagnostics: *core.Diagnostics,
    ) core.TableError {
        diagnostics.push(.{
            .layer = .infra,
            .kind = cause,
            .message = message,
            .location = .{ .path = self.source_path },
        });
        return err;
    }
};

const testing = std.testing;

/// A temporary folder with a source `sales.csv` and a `caches` folder.
const Fixture = struct {
    tmp: testing.TmpDir,
    caches: std.Io.Dir,

    const source = "sales.csv";
    const rows = "id,city\n1,Paris\n2,Lyon\n";

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const caches = try tmp.dir.createDirPathOpen(testing.io, "caches", .{
            .open_options = .{ .iterate = true },
        });
        return .{ .tmp = tmp, .caches = caches };
    }

    fn deinit(self: *Fixture) void {
        self.caches.close(testing.io);
        self.tmp.cleanup();
    }

    fn writeSource(self: *Fixture, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = source, .data = data });
    }

    fn table(self: *Fixture, path: []const u8, options: ImportOptions) CachedTable {
        return .new(
            testing.io,
            testing.allocator,
            self.caches,
            self.tmp.dir,
            path,
            options,
        );
    }

    /// Opens a first table on the source, so that its cache exists.
    fn importSource(self: *Fixture) !void {
        var cached = self.table(source, .{});
        defer cached.close();
        var diagnostics: core.Diagnostics = .{};
        _ = try cached.table().header(&diagnostics);
    }

    fn cacheId(self: *Fixture) !CacheId {
        const real_path = try self.tmp.dir.realPathFileAlloc(
            testing.io,
            source,
            testing.allocator,
        );
        defer testing.allocator.free(real_path);
        return getID(real_path);
    }

    /// Writes `name` in the cache of the source.
    fn writeInCache(self: *Fixture, name: []const u8, data: []const u8) !void {
        var buffer: [64]u8 = undefined;
        const id = try self.cacheId();
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ &id, name });
        try self.caches.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn deleteInCache(self: *Fixture, name: []const u8) !void {
        var buffer: [64]u8 = undefined;
        const id = try self.cacheId();
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ &id, name });
        try self.caches.deleteFile(testing.io, path);
    }

    fn existsInCache(self: *Fixture, name: []const u8) !bool {
        var buffer: [64]u8 = undefined;
        const id = try self.cacheId();
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ &id, name });
        _ = self.caches.statFile(testing.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// A file that no import writes: it stays only while the cache is reused.
    fn putMarker(self: *Fixture) !void {
        try self.writeInCache("marker", "");
    }

    fn hasMarker(self: *Fixture) !bool {
        return self.existsInCache("marker");
    }

    /// Opens a table on `path` and returns its row count.
    fn rowCount(self: *Fixture, path: []const u8) !u32 {
        var cached = self.table(path, .{});
        defer cached.close();
        var diagnostics: core.Diagnostics = .{};
        const count = try cached.table().rowCount(&diagnostics);
        try testing.expectEqual(0, diagnostics.size);
        return count;
    }
};

test "prepare keeps its first error for the next calls" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();

    var cached = fixture.table(Fixture.source, .{});
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectError(error.NotFound, cached.table().header(&diagnostics));
    try fixture.writeSource(Fixture.rows);
    try testing.expectError(error.NotFound, cached.table().header(&diagnostics));
}

test "prepare lets the values be read right after an import" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);

    var cached = fixture.table(Fixture.source, .{});
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};

    _ = try cached.table().prepare(&diagnostics);
    try testing.expectEqualStrings("Paris", cached.table().value(0, 1).text);
}

test "load imports the source when there is no cache" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);

    var cached = fixture.table(Fixture.source, .{});
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};
    const imported = cached.table();

    const header = try imported.header(&diagnostics);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "id", "city" }), header.names);
    try testing.expectEqual(2, try imported.rowCount(&diagnostics));
    try testing.expectEqual(2, imported.value(1, 0).integer);
    try testing.expectEqualStrings("Lyon", imported.value(1, 1).text);
    try testing.expectEqual(.fresh, try imported.freshness(&diagnostics));
    try testing.expect(try fixture.existsInCache("meta.json"));
    try testing.expectEqual(0, diagnostics.size);
}

test "prepare tells a cold read from a warm one" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    var diagnostics: core.Diagnostics = .{};

    var cold = fixture.table(Fixture.source, .{});
    defer cold.close();
    try testing.expectEqual(.prepared, try cold.table().prepare(&diagnostics));
    // The first answer is kept.
    try testing.expectEqual(.prepared, try cold.table().prepare(&diagnostics));

    var warm = fixture.table(Fixture.source, .{});
    defer warm.close();
    try testing.expectEqual(.ready, try warm.table().prepare(&diagnostics));
}

test "load reuses the cache of the same source" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    try testing.expectEqual(2, try fixture.rowCount(Fixture.source));
    try testing.expect(try fixture.hasMarker());
}

test "load finds the same cache through another path to the source" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    try testing.expectEqual(2, try fixture.rowCount("./" ++ Fixture.source));
    try testing.expect(try fixture.hasMarker());
}

test "load fails when the source does not exist" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();

    var cached = fixture.table("missing.csv", .{});
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectError(error.NotFound, cached.table().header(&diagnostics));

    const latest = diagnostics.last().?;
    try testing.expectEqual(.infra, latest.layer);
    try testing.expectEqual(error.FileNotFound, latest.kind);
    try testing.expectEqualStrings("missing.csv", latest.location.?.path);

    var entries = fixture.caches.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));
}

test "isFresh rebuilds the cache when the source has changed" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    // A new size: the change is seen even within the same nanosecond.
    try fixture.writeSource(Fixture.rows ++ "3,Lille\n");

    try testing.expectEqual(3, try fixture.rowCount(Fixture.source));
    try testing.expect(!try fixture.hasMarker());
}

test "isFresh rebuilds the cache when the import options have changed" {
    const Case = struct {
        name: []const u8,
        options: ImportOptions,
    };
    const cases = [_]Case{
        .{ .name = "decimal_mark", .options = .{ .decimal_mark = .comma } },
        .{ .name = "sample_rows", .options = .{ .sample_rows = 1 } },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});

        var fixture: Fixture = try .init();
        defer fixture.deinit();
        try fixture.writeSource(Fixture.rows);
        try fixture.importSource();
        try fixture.putMarker();

        var cached = fixture.table(Fixture.source, case.options);
        defer cached.close();
        var diagnostics: core.Diagnostics = .{};

        try testing.expectEqual(.prepared, try cached.table().prepare(&diagnostics));
        try testing.expect(!try fixture.hasMarker());
    }
}

test "isFresh keeps the cache when only the speed options change" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    var cached = fixture.table(Fixture.source, .{ .threads = 4, .block_size = 16 });
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectEqual(.ready, try cached.table().prepare(&diagnostics));
    try testing.expect(try fixture.hasMarker());
}

test "isFresh rebuilds the cache when it is incomplete" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    try fixture.deleteInCache("meta.json");

    try testing.expectEqual(2, try fixture.rowCount(Fixture.source));
    try testing.expect(!try fixture.hasMarker());
}

test "isFresh rebuilds the cache when its meta is damaged" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);
    try fixture.importSource();
    try fixture.putMarker();

    try fixture.writeInCache("meta.json", "not json");

    try testing.expectEqual(2, try fixture.rowCount(Fixture.source));
    try testing.expect(!try fixture.hasMarker());
}

test "import translates a type mismatch and stacks its diagnostic" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // The sample makes `id` an integer: "x" no longer fits it.
    try fixture.writeSource("id\n1\nx\n");

    var cached = fixture.table(Fixture.source, .{ .sample_rows = 1 });
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};

    try testing.expectError(error.Malformed, cached.table().header(&diagnostics));

    const latest = diagnostics.last().?;
    try testing.expectEqual(error.TypeMismatch, latest.kind);
    try testing.expect(latest.cause != null);
}

test "getIndexesWithFilter filters the rows of the imported source" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.writeSource(Fixture.rows);

    var cached = fixture.table(Fixture.source, .{});
    defer cached.close();
    var diagnostics: core.Diagnostics = .{};
    const indexes = try cached.table().getIndexesWithFilter(
        .{ .column = "id", .operator = .greater, .value = .{ .integer = 1 } },
        testing.allocator,
        &diagnostics,
    );
    defer testing.allocator.free(indexes);

    try testing.expectEqualSlices(u32, &.{1}, indexes);
    try testing.expectEqual(0, diagnostics.size);
}
