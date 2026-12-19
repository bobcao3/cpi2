const std = @import("std");

pub const Deps = struct {
    kit: *std.Build.Module,
    json_tree: *std.Build.Module,
    services: *std.Build.Module,
    agent: *std.Build.Module,
    luau_module: *std.Build.Module,
    luau_vm: *std.Build.Step.Compile,
    luau_compiler: *std.Build.Step.Compile,
};

pub const Output = struct {
    module: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    models_json: std.Build.LazyPath,
    test_steps: [3]*std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) Output {
    const models_json = root.path(b, "data/models.json");
    const bridge = b.addTranslateC(.{
        .root_source_file = root.path(b, "runtime/bridge.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
    const module = b.createModule(.{
        .root_source_file = root.path(b, "root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "kit", .module = deps.kit },
            .{ .name = "json_tree", .module = deps.json_tree },
            .{ .name = "luau", .module = deps.luau_module },
            .{ .name = "registry_bridge", .module = bridge },
            .{ .name = "agent", .module = deps.agent },
            .{ .name = "services", .module = deps.services },
        },
    });
    module.linkLibrary(deps.luau_vm);
    module.linkLibrary(deps.luau_compiler);
    module.addCSourceFile(.{ .file = root.path(b, "runtime/bridge.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const evaluator = b.addExecutable(.{
        .name = "cpi-model-registry",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "evaluator.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "model_registry", .module = module }},
        }),
    });
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "tests/registry.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model_registry", .module = module }, .{ .name = "agent", .module = deps.agent } },
    }) });
    const scripts = b.addSystemCommand(&.{ "python3", "-B" });
    scripts.addFileArg(root.path(b, "scripts/test_model_registry.py"));
    scripts.addFileInput(root.path(b, "scripts/model_registry.py"));
    scripts.addFileInput(root.path(b, "scripts/first_party.py"));
    scripts.addFileInput(root.path(b, "data/first_party_sources.json"));
    scripts.addFileInput(root.path(b, "data/codex_client_version.txt"));
    scripts.addFileInput(root.path(b, "data/models.json"));
    scripts.addFileInput(root.path(b, "data/api_overrides.json"));
    return .{
        .module = module,
        .exe = evaluator,
        .models_json = models_json,
        .test_steps = .{ &b.addRunArtifact(tests).step, &b.addRunArtifact(b.addTest(.{ .root_module = module })).step, &scripts.step },
    };
}
