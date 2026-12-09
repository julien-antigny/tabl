const std = @import("std");
const Diagnostics = @import("../../../core/diagnostic.zig").Diagnostics;
const cache_port = @import("../../../core/cache/repository.zig");
const Cache = cache_port.Cache;
const CacheRepository = cache_port.CacheRepository;
const CacheError = @import("../../../core/cache/errors.zig").CacheError;
const meta = @import("meta.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const CacheID = [32]u8;

pub const TablCacheRepository = struct {
    io: std.Io,
    /// For the work of the repository, freed before it returns. What it
    /// returns is allocated with the allocator of the call instead.
    allocator: std.mem.Allocator,
    /// Must be opened with `.iterate = true` for `list`.
    caches: std.Io.Dir,

    pub fn new(
        io: std.Io,
        allocator: std.mem.Allocator,
        caches: std.Io.Dir,
    ) TablCacheRepository {
        return .{ .io = io, .allocator = allocator, .caches = caches };
    }

    pub fn repository(self: *TablCacheRepository) CacheRepository {
        return .{
            .ptr = self,
            .vtable = &.{
                .list = list,
                .delete = delete,
            },
        };
    }

    pub fn deleteCache(
        self: TablCacheRepository,
        source_path: []const u8,
    ) !void {
        const folder = getID(source_path);
        try self.caches.deleteTree(self.io, &folder);
    }

    fn list(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        diagnostics: *Diagnostics,
    ) CacheError![]Cache {
        const self: *TablCacheRepository = @ptrCast(@alignCast(ptr));

        return self.listCaches(allocator) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {
                diagnostics.push(.{
                    .layer = .infra,
                    .kind = err,
                    .message = "cannot read the folder of the caches",
                });
                return error.Unreadable;
            },
        };
    }

    fn delete(
        ptr: *anyopaque,
        id: []const u8,
        diagnostics: *Diagnostics,
    ) CacheError!void {
        const self: *TablCacheRepository = @ptrCast(@alignCast(ptr));

        if (!isID(id)) return notFound(diagnostics);
        self.caches.access(self.io, id, .{}) catch |err| switch (err) {
            error.FileNotFound => return notFound(diagnostics),
            else => return undeletable(err, diagnostics),
        };
        self.caches.deleteTree(self.io, id) catch |err| {
            return undeletable(err, diagnostics);
        };
    }

    fn listCaches(
        self: *TablCacheRepository,
        allocator: std.mem.Allocator,
    ) ![]Cache {
        var caches: std.ArrayList(Cache) = .empty;
        errdefer {
            for (caches.items) |cache| free(allocator, cache);
            caches.deinit(allocator);
        }

        var entries = self.caches.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            // A cache whose files cannot be read has not even a size to show:
            // it must not hide the others.
            const cache = self.readCache(
                allocator,
                entry.name,
            ) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            errdefer free(allocator, cache);
            try caches.append(allocator, cache);
        }
        return caches.toOwnedSlice(allocator);
    }

    /// The cache in the folder `name`: its name is its id. A meta that
    /// cannot be used gives its state rather than an error: the user must
    /// see the cache to delete it.
    fn readCache(
        self: *TablCacheRepository,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) !Cache {
        var dir = try self.caches.openDir(self.io, name, .{ .iterate = true });
        defer dir.close(self.io);
        const size = try sizeOf(self.io, dir);

        const id = try allocator.dupe(u8, name);
        errdefer allocator.free(id);

        const parsed = meta.read(self.io, dir, self.allocator) catch |err| {
            return .{
                .id = id,
                .state = switch (err) {
                    error.OutOfMemory => return err,
                    error.UnsupportedVersion => .invalid_version,
                    else => .corrupted,
                },
                .source_path = null,
                .size_bytes = size,
                .nb_rows = null,
            };
        };
        defer parsed.deinit();

        return .{
            .id = id,
            .state = .ok,
            .source_path = try allocator.dupe(u8, parsed.value.source.path),
            .size_bytes = size,
            .nb_rows = parsed.value.rows,
        };
    }
};

/// Whether `id` could have been made by `getID`.
fn isID(id: []const u8) bool {
    if (id.len != @sizeOf(CacheID)) return false;
    for (id) |char| {
        if (!std.ascii.isHex(char)) return false;
    }
    return true;
}

fn notFound(diagnostics: *Diagnostics) CacheError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = error.NotFound,
        .message = "no cache with this id",
    });
    return error.NotFound;
}

fn undeletable(err: anyerror, diagnostics: *Diagnostics) CacheError {
    diagnostics.push(.{
        .layer = .infra,
        .kind = err,
        .message = "cannot delete the cache",
    });
    return error.Undeletable;
}

fn free(allocator: std.mem.Allocator, cache: Cache) void {
    allocator.free(cache.id);
    if (cache.source_path) |path| allocator.free(path);
}

fn sizeOf(io: std.Io, dir: std.Io.Dir) !u64 {
    var total: u64 = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        total += stat.size;
    }
    return total;
}

pub fn getID(source_path: []const u8) CacheID {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(source_path, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

test {
    _ = @import("repository_test.zig");
}
