const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build with liburing
    const options_liburing = b.addOptions();
    options_liburing.addOption(bool, "use_liburing", true);

    const exe_liburing = b.addExecutable(.{
        .name = "test-liburing",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "build_options", .module = options_liburing.createModule() },
            },
        }),
    });
    exe_liburing.root_module.linkSystemLibrary("uring", .{});
    exe_liburing.root_module.addCSourceFile(.{
        .file = b.path("src/liburing_wrapper.c"),
        .flags = &.{"-std=c11"},
    });
    b.installArtifact(exe_liburing);

    // Build with std.os.linux.IoUring
    const options_std = b.addOptions();
    options_std.addOption(bool, "use_liburing", false);

    const exe_std = b.addExecutable(.{
        .name = "test-std",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = options_std.createModule() },
            },
        }),
    });
    b.installArtifact(exe_std);

    // Run commands
    const run_liburing = b.addRunArtifact(exe_liburing);
    const run_std = b.addRunArtifact(exe_std);

    if (b.args) |args| {
        run_liburing.addArgs(args);
        run_std.addArgs(args);
    }

    const run_liburing_step = b.step("run-liburing", "Run test with liburing");
    run_liburing_step.dependOn(&run_liburing.step);

    const run_std_step = b.step("run-std", "Run test with std.os.linux.IoUring");
    run_std_step.dependOn(&run_std.step);
}
