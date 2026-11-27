const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const agent = b.dependency("agent", .{ .target = target, .optimize = optimize });
    const luau = b.dependency("luau", .{ .target = target, .optimize = optimize });
    const services = b.dependency("services", .{ .target = target, .optimize = optimize });
    b.installFile("data/models.json", "share/cpi/models.json");
    const bridge = b.addTranslateC(.{
        .root_source_file = b.path("runtime/bridge.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
    const module = b.addModule("model_registry", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "kit", .module = b.dependency("kit", .{ .target = target, .optimize = optimize }).module("kit") },
            .{ .name = "json_tree", .module = b.dependency("json_tree", .{ .target = target, .optimize = optimize }).module("json_tree") },
            .{ .name = "luau", .module = luau.module("luau") },
            .{ .name = "registry_bridge", .module = bridge },
            .{ .name = "agent", .module = agent.module("agent") },
            .{ .name = "services", .module = services.module("services") },
        },
    });
    module.linkLibrary(luau.artifact("Luau.VM"));
    module.linkLibrary(luau.artifact("Luau.Compiler"));
    module.addCSourceFile(.{ .file = b.path("runtime/bridge.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const evaluator = b.addExecutable(.{
        .name = "cpi-model-registry",
        .root_module = b.createModule(.{
            .root_source_file = b.path("evaluator.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "model_registry", .module = module }},
        }),
    });
    const install_evaluator = b.addInstallArtifact(evaluator, .{});
    b.getInstallStep().dependOn(&install_evaluator.step);
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/registry.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model_registry", .module = module }, .{ .name = "agent", .module = agent.module("agent") } },
    }) });
    const check = b.step("test", "Test registry loading and public catalog tooling");
    check.dependOn(&b.addRunArtifact(tests).step);
    check.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    const scripts = b.addSystemCommand(&.{ "python3", "-B" });
    scripts.addFileArg(b.path("scripts/test_model_registry.py"));
    scripts.addFileInput(b.path("scripts/model_registry.py"));
    scripts.addFileInput(b.path("scripts/first_party.py"));
    scripts.addFileInput(b.path("data/first_party_sources.json"));
    scripts.addFileInput(b.path("data/codex_client_version.txt"));
    scripts.addFileInput(b.path("data/models.json"));
    scripts.addFileInput(b.path("data/api_overrides.json"));
    check.dependOn(&scripts.step);
}
