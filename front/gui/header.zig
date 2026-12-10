const std = @import("std");
const dvui = @import("dvui");
const tabl = @import("tabl");
const Data = @import("data.zig").Data;
const report = @import("report.zig");

pub fn header(data: *Data, preview_rows: usize) void {
    var toolbar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .margin = .{ .x = 16, .y = 16, .w = 16 },
    });
    defer toolbar.deinit();

    dvui.label(@src(), "tabl", .{}, .{
        .font = .theme(.title),
        .gravity_y = 0.5,
    });

    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    if (dvui.button(@src(), "Ouvrir…", .{}, .{})) {
        open(data, preview_rows);
    }
}

fn open(data: *Data, preview_rows: usize) void {
    const window = dvui.currentWindow();
    const arena = window.arena();

    const chosen = dvui.dialogNativeFileOpen(arena, .{
        .title = "Ouvrir un fichier CSV",
        .filters = &.{"*.csv"},
        .filter_description = "Fichiers CSV",
    }) catch |err| {
        std.log.err("sélecteur de fichier indisponible : {t}", .{err});
        return;
    };
    const path = chosen orelse return;

    var diagnostics: tabl.core.diagnostic.Diagnostics = .{};
    data.load(dvui.io, window.gpa, path, preview_rows, &diagnostics) catch |err| {
        const text = if (diagnostics.last()) |diagnostic|
            report.message(arena, diagnostic) catch "mémoire insuffisante"
        else
            @errorName(err);

        dvui.dialog(@src(), .{}, .{
            .title = "Impossible d'ouvrir le fichier",
            .message = text,
        });
    };
}
