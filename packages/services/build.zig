const std = @import("std");

pub const Output = struct {
    module: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    json_tree: *std.Build.Module,
) Output {
    const module = b.createModule(.{
        .root_source_file = root.path(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "json_tree", .module = json_tree }},
    });
    const executable = b.addExecutable(.{
        .name = "cpi-services",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "services", .module = module }},
        }),
    });
    const tests = b.addTest(.{ .root_module = module });
    return .{
        .module = module,
        .exe = executable,
        .test_step = &b.addRunArtifact(tests).step,
    };
}
