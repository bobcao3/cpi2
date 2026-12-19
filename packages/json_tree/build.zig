const std = @import("std");

pub const Output = struct {
    module: *std.Build.Module,
    text_module: *std.Build.Module,
    test_step: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    kit: *std.Build.Module,
) Output {
    const module = b.createModule(.{
        .root_source_file = root.path(b, "root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kit", .module = kit }},
    });
    const text_module = b.createModule(.{
        .root_source_file = root.path(b, "text.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kit", .module = kit }},
    });
    return .{
        .module = module,
        .text_module = text_module,
        .test_step = &b.addRunArtifact(b.addTest(.{ .root_module = module })).step,
    };
}
