const std = @import("std");

pub const Deps = struct {
    kit: *std.Build.Module,
    json_tree: *std.Build.Module,
    services: *std.Build.Module,
    luau_module: *std.Build.Module,
    luau_vm: *std.Build.Step.Compile,
    luau_compiler: *std.Build.Step.Compile,
    zstd: *std.Build.Module,
};

pub const Output = struct {
    module: *std.Build.Module,
    session_protocol: *std.Build.Module,
    lib: *std.Build.Step.Compile,
    exe: *std.Build.Step.Compile,
    check_steps: [2]*std.Build.Step,
    test_provider: *std.Build.Step,
    test_contracts: *std.Build.Step,
    test_native: [3]*std.Build.Step,
    test_session_journal: *std.Build.Step,
    test_session_frames: [2]*std.Build.Step,
    test_domain: *std.Build.Step,
    test_controller: *std.Build.Step,
    test_abi: *std.Build.Step,
    test_vm: [2]*std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) Output {
    const session_protocol = b.createModule(.{
        .root_source_file = root.path(b, "src/session_protocol.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "json_tree", .module = deps.json_tree },
            .{ .name = "kit", .module = deps.kit },
        },
    });
    const memory_budget = b.createModule(.{
        .root_source_file = root.path(b, "src/MemoryBudget.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bindings = b.addTranslateC(.{
        .root_source_file = root.path(b, "include/cpi/agent.h"),
        .target = target,
        .optimize = optimize,
    });
    const vm = b.createModule(.{
        .root_source_file = root.path(b, "src/vm.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .pic = true,
        .imports = &.{ .{ .name = "luau", .module = deps.luau_module }, .{ .name = "memory_budget", .module = memory_budget } },
    });
    vm.linkLibrary(deps.luau_vm);
    vm.linkLibrary(deps.luau_compiler);
    vm.addIncludePath(root.path(b, "src/vm"));
    vm.addCSourceFile(.{ .file = root.path(b, "src/vm/bridge.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    vm.addCSourceFile(.{ .file = root.path(b, "src/vm/compile.cpp"), .flags = &.{"-std=c++17"} });
    const agent_root = b.createModule(.{
        .root_source_file = root.path(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .pic = true,
        .imports = &.{
            .{ .name = "vm", .module = vm },
            .{ .name = "kit", .module = deps.kit },
            .{ .name = "services", .module = deps.services },
        },
    });
    agent_root.addImport("session_protocol", session_protocol);
    const library = b.addLibrary(.{
        .name = "cpi_agent",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .pic = true,
            .imports = &.{ .{ .name = "abi", .module = bindings.createModule() }, .{ .name = "vm", .module = vm }, .{ .name = "kit", .module = deps.kit }, .{ .name = "services", .module = deps.services } },
        }),
    });
    library.installHeader(root.path(b, "include/cpi/agent.h"), "cpi/agent.h");
    const executable = b.addExecutable(.{ .name = "cpi-agent", .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "agent", .module = agent_root }},
    }) });
    const adapter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/provider_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "agent", .module = agent_root }, .{ .name = "services", .module = deps.services } },
    }) });
    const check_adapters = b.addRunArtifact(adapter_tests);
    const engine_api = b.createModule(.{
        .root_source_file = root.path(b, "src/engine_tests_api.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "vm", .module = vm }, .{ .name = "kit", .module = deps.kit }, .{ .name = "services", .module = deps.services } },
    });
    const contract_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/contract_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "agent", .module = engine_api }},
    }) });
    const check_contracts = b.addRunArtifact(contract_tests);
    const native_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/native_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "agent", .module = engine_api }},
    }) });
    native_tests.root_module.addImport("json_tree", deps.json_tree);
    const check_native = b.addRunArtifact(native_tests);
    const check_executable = b.addSystemCommand(&.{"python3"});
    check_executable.addFileArg(root.path(b, "scripts/test_native.py"));
    check_executable.addFileInput(root.path(b, "scripts/session_reference.py"));
    check_executable.addArtifactArg(executable);
    const check_framing = b.addSystemCommand(&.{"python3"});
    check_framing.addFileArg(root.path(b, "scripts/test_framing.py"));
    check_framing.addFileInput(root.path(b, "scripts/session_reference.py"));
    check_framing.addArtifactArg(executable);

    const frame_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/session_frame_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "session_protocol", .module = session_protocol }},
    }) });
    frame_tests.root_module.addAnonymousImport("session_frame_examples", .{ .root_source_file = root.path(b, "docs/session-frame-examples.md") });
    const check_frames = b.addRunArtifact(frame_tests);
    const semantic_journal_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/SessionJournal.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "session_protocol", .module = session_protocol }, .{ .name = "kit", .module = deps.kit }, .{ .name = "zstd", .module = deps.zstd } },
    }) });
    const run_semantic_journal = b.addRunArtifact(semantic_journal_tests);
    const protocol_tests = b.addTest(.{ .root_module = session_protocol });
    const check_protocol = b.addRunArtifact(protocol_tests);
    const domain_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/domain_ops_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "vm", .module = vm }, .{ .name = "kit", .module = deps.kit } },
    }) });
    const run_domain = b.addRunArtifact(domain_tests);
    const controller_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/controller_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{ .{ .name = "vm", .module = vm }, .{ .name = "kit", .module = deps.kit }, .{ .name = "services", .module = deps.services } },
    }) });
    const check_controller = b.addRunArtifact(controller_tests);
    const semantic_domain = b.addTest(.{ .name = "agent-domain-check", .root_module = domain_tests.root_module });
    const semantic_controller = b.addTest(.{ .name = "agent-controller-check", .root_module = controller_tests.root_module });
    const check_abi = b.addSystemCommand(&.{"python3"});
    check_abi.addFileArg(root.path(b, "scripts/test_abi.py"));
    check_abi.addFileInput(root.path(b, "scripts/session_reference.py"));
    check_abi.addArtifactArg(library);
    for ([_]*std.Build.Module{ agent_root, library.root_module, engine_api, domain_tests.root_module, controller_tests.root_module }) |module| {
        module.addImport("session_protocol", session_protocol);
        module.addImport("memory_budget", memory_budget);
        module.addImport("json_tree", deps.json_tree);
        module.addImport("zstd", deps.zstd);
    }
    const smoke = b.createModule(.{
        .root_source_file = root.path(b, "src/vm/smoke.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "vm", .module = vm }, .{ .name = "json_tree", .module = deps.json_tree } },
    });
    smoke.addAnonymousImport("read_source", .{ .root_source_file = root.path(b, "extensions/read.lua") });
    smoke.addAnonymousImport("bash_source", .{ .root_source_file = root.path(b, "extensions/bash.lua") });
    const vm_tests = b.addTest(.{ .root_module = smoke });
    const memory_tests = b.addTest(.{ .root_module = memory_budget });
    return .{
        .module = agent_root,
        .session_protocol = session_protocol,
        .lib = library,
        .exe = executable,
        .check_steps = .{ &semantic_domain.step, &semantic_controller.step },
        .test_provider = &check_adapters.step,
        .test_contracts = &check_contracts.step,
        .test_native = .{ &check_native.step, &check_executable.step, &check_framing.step },
        .test_session_journal = &run_semantic_journal.step,
        .test_session_frames = .{ &check_frames.step, &check_protocol.step },
        .test_domain = &run_domain.step,
        .test_controller = &check_controller.step,
        .test_abi = &check_abi.step,
        .test_vm = .{ &b.addRunArtifact(vm_tests).step, &b.addRunArtifact(memory_tests).step },
    };
}
