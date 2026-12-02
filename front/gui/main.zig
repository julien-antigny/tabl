const std = @import("std");
const dvui = @import("dvui");

pub const dvui_app: dvui.App = .{
    .config = .{
        .options = .{
            .size = .{ .w = 1000.0, .h = 700.0 },
            .title = "tabl",
            .app = "tabl",
            .org = "tabl",
        },
    },
    .frameFn = frame,
};

pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
pub const std_options: std.Options = .{
    .logFn = dvui.App.logFn,
};

fn frame() !dvui.App.Result {
    dvui.label(@src(), "hello world", .{}, .{ .font = .theme(.title) });
    return .ok;
}
