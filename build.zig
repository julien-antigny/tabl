const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("tabl", .{
        .root_source_file = b.path("back/tabl.zig"),
        .target = target,
    });

    // What the user types, read the same way by the CLI and the GUI.
    const parse = b.createModule(.{
        .root_source_file = b.path("front/parse/parse.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "tabl", .module = mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "tabl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("front/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tabl", .module = mod },
                .{ .name = "parse", .module = parse },
            },
        }),
    });

    b.installArtifact(exe);

    const gui_step = b.step("gui", "Build the graphical interface");
    if (b.lazyDependency(
        "dvui",
        .{ .target = target, .optimize = optimize, .backend = .sdl3 },
    )) |dvui_dep| {
        const gui = b.addExecutable(.{
            .name = "tabl-gui",
            .root_module = b.createModule(.{
                .root_source_file = b.path("front/gui/main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "tabl", .module = mod },
                    .{ .name = "parse", .module = parse },
                    .{ .name = "dvui", .module = dvui_dep.module("dvui_sdl3") },
                },
            }),
        });
        gui_step.dependOn(&b.addInstallArtifact(gui, .{}).step);
    }

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const parse_tests = b.addTest(.{
        .root_module = parse,
    });

    const run_parse_tests = b.addRunArtifact(parse_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_parse_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}
