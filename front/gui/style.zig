const dvui = @import("dvui");

const theme = @import("theme.zig");

// Column size
const min_col_width = 60;
const max_col_width = 500;

// Labels
pub const label_padding: dvui.Rect = .{ .x = 14, .y = 9, .w = 14, .h = 9 };

pub const header_label: dvui.Options = .{
    .padding = label_padding,
    .color_text = .{ .color = theme.text_header },
};

pub const value_label: dvui.Options = .{ .padding = label_padding };

pub const number_label: dvui.Options = .{
    .padding = label_padding,
    .gravity_x = 1.0,
};

// Functions
pub fn gridOptions() dvui.Options {
    return .{
        .expand = .both,
        .margin = .all(16),
        .border = .all(1),
        .color_border = .{ .color = theme.line },
    };
}

pub fn cellOptions() dvui.Options {
    const row_height = dvui.themeGet().font_body.lineHeight() +
        label_padding.y +
        label_padding.h;

    return .{
        .min_size_content = .{ .w = min_col_width, .h = row_height },
        .max_size_content = .{ .w = max_col_width, .h = row_height },
        .border = .{ .w = 1, .h = 1 },
        .color_border = .{ .color = theme.line },
    };
}
