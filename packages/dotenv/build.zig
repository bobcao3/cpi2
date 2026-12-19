const std = @import("std");

pub const Output = struct {
    module: *std.Build.Module,
    test_step: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) Output {
    const module = b.createModule(.{
        .root_source_file = root.path(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "tests/dotenv_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "dotenv", .module = module }},
    }) });
    const run = b.addRunArtifact(tests);
    return .{
        .module = module,
        .test_step = &run.step,
    };
}
