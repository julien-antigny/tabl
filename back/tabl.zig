const std = @import("std");

pub const core = @import("core.zig");
pub const app = @import("app.zig");
pub const infra = @import("infra.zig");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(core);
    std.testing.refAllDecls(app);
    std.testing.refAllDecls(infra);
}
