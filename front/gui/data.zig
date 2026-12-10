const std = @import("std");

const tabl = @import("tabl");

pub const Data = struct {
    result: ?tabl.app.PreviewResult = null,
    version: usize = 0,

    pub fn load(
        self: *Data,
        io: std.Io,
        gpa: std.mem.Allocator,
        path: []const u8,
        size: usize,
        diagnostics: *tabl.core.diagnostic.Diagnostics,
    ) !void {
        var reader = tabl.infra.CsvReader.new(io, gpa, std.Io.Dir.cwd(), path);
        defer reader.close();

        const result = try tabl.app.Preview.new(reader.reader()).run(
            size,
            gpa,
            diagnostics,
        );

        self.free();
        self.result = result;
        self.version += 1;
    }

    pub fn deinit(self: *Data) void {
        self.free();
    }

    fn free(self: *Data) void {
        if (self.result) |result| result.deinit();
        self.result = null;
    }
};
