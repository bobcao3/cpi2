const std = @import("std");

pub const Output = struct {
    module: *std.Build.Module,
    test_steps: [2]*std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    json_tree: *std.Build.Module,
    services: *std.Build.Module,
) Output {
    const module = b.createModule(.{
        .root_source_file = root.path(b, "src/root.zig"),
        .imports = &.{
            .{ .name = "json_tree", .module = json_tree },
            .{ .name = "services", .module = services },
        },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const unit = b.addTest(.{ .root_module = module });
    const fixture = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "tests/mcp.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "mcp", .module = module }},
    }) });
    return .{
        .module = module,
        .test_steps = .{ &b.addRunArtifact(unit).step, &b.addRunArtifact(fixture).step },
    };
}
