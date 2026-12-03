const std = @import("std");
const dvui = @import("dvui");

const tabl = @import("tabl");
const Data = @import("data.zig").Data;
const grid = @import("grid.zig");
const report = @import("report.zig");
const theme = @import("theme.zig");
const header = @import("header.zig").header;

pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
pub const std_options: std.Options = .{
    .logFn = dvui.App.logFn,
};

pub const dvui_app: dvui.App = .{
    .config = .{
        .options = .{
            .size = .{ .w = 1000.0, .h = 700.0 },
            .title = "tabl",
            .app = "tabl",
            .org = "tabl",
        },
    },
    .initFn = init,
    .deinitFn = deinit,
    .frameFn = frame,
};

const preview_rows = 1000;

var data: Data = .{};

fn init(window: *dvui.Window) !void {
    window.themeSet(theme.tabl);
}

fn deinit(_: *dvui.Window) void {
    data.deinit();
}

fn frame() !dvui.App.Result {
    header(&data, preview_rows);

    if (data.result) |result| {
        grid.draw(result, data.version);
    } else {
        dvui.label(@src(), "Ouvrez un fichier CSV pour commencer.", .{}, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.text_header },
        });
    }

    return .ok;
}
