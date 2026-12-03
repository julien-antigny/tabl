const dvui = @import("dvui");

const Color = dvui.Color;
const Font = dvui.Font;

// Structure
pub const background = Color.fromHex("#0f1115");
pub const line = Color.fromHex("#1b1f27");
pub const line_strong = Color.fromHex("#2e3440");

// Text
pub const text = Color.fromHex("#b9bfca");
pub const text_header = Color.fromHex("#7d8594");
pub const accent = Color.fromHex("#4cc2d1");

const sans = "Vera Sans";
const mono = "Vera Sans Mono";

pub const tabl: dvui.Theme = .{
    .name = "tabl",
    .dark = true,

    .embedded_fonts = dvui.Theme.builtin.adwaita_dark.embedded_fonts,
    .font_body = .find(.{ .family = sans }),
    .font_heading = .find(
        .{ .family = mono, .size = Font.DefaultSize - 1 },
    ),
    .font_title = .find(
        .{ .family = mono, .weight = .bold, .size = Font.DefaultSize + 2 },
    ),
    .font_mono = .find(.{ .family = mono }),

    .focus = accent,
    .text_select = accent.opacity(0.35),

    .fill = background,
    .text = text,
    .border = line,

    .window = .{ .fill = background },
    .control = .{ .fill = background, .border = line_strong },
    .highlight = .{ .fill = accent, .text = background, .border = accent },

    .corner = .square,
};
