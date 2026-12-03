const dvui = @import("dvui");

const tabl = @import("tabl");
const style = @import("style.zig");

/// `version` change à chaque nouveau fichier : dvui voit alors une nouvelle
/// grille, sans les largeurs ni le défilement de l'ancienne.
pub fn draw(result: tabl.PreviewResult, version: usize) void {
    const cell_opts = style.cellOptions();

    var grid = dvui.grid(@src(), .{
        .rows = result.rows.len,
        .scroll_opts = .{ .horizontal = .auto },
    }, style.gridOptions().override(.{ .id_extra = version }));
    defer grid.deinit();

    for (result.names, 0..) |name, col| {
        var header = grid.colHeader(.{ .col = col }, cell_opts);
        defer header.deinit();
        dvui.label(@src(), "{s}", .{name}, style.header_label);
    }

    const first, const end = grid.rowsVisible();
    for (first..@min(end, result.rows.len)) |row| {
        for (result.rows[row].values, 0..) |value, col| {
            var cell = grid.cell(.{ .col = col, .row = row }, cell_opts);
            defer cell.deinit();
            valueLabel(value);
        }
    }
}

fn valueLabel(value: tabl.Value) void {
    switch (value) {
        .empty => {},
        .text => |text| dvui.label(@src(), "{s}", .{text}, style.value_label),
        .integer => |n| dvui.label(@src(), "{d}", .{n}, style.number_label),
        .decimal => |n| dvui.label(@src(), "{d}", .{n}, style.number_label),
        .boolean => |b| dvui.label(@src(), "{}", .{b}, style.value_label),
        .date => |days| {
            const date = tabl.CalendarDate.fromDays(days);
            dvui.label(
                @src(),
                "{d}-{d:0>2}-{d:0>2}",
                .{ date.year, date.month, date.day },
                style.value_label,
            );
        },
    }
}
