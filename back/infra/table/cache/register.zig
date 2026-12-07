const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const CacheID = [32]u8;

pub const CacheRegister = struct {
    io: std.Io,
    caches: std.Io.Dir,

    pub fn new(io: std.Io, caches: std.Io.Dir) CacheRegister {
        return .{ .io = io, .caches = caches };
    }

    pub fn getID(source_path: []const u8) CacheID {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(source_path, &digest, .{});
        return std.fmt.bytesToHex(digest[0..16].*, .lower);
    }

    pub fn deleteCache(self: CacheRegister, source_path: []const u8) !void {
        const folder = getID(source_path);
        try self.caches.deleteTree(self.io, &folder);
    }
};
