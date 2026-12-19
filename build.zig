const std = @import("std");

const manifest = @import("build.zig.zon");

const luau_build = @import("vendor/luau/build.zig");
const zstd_build = @import("vendor/zstd/build.zig");
const tree_sitter_build = @import("vendor/tree_sitter/build.zig");
const libspng_build = @import("vendor/libspng/build.zig");
const jpegli_build = @import("vendor/jpegli/build.zig");
const stb_image_build = @import("vendor/stb_image/build.zig");
const libwebp_build = @import("vendor/libwebp/build.zig");

const json_tree_build = @import("packages/json_tree/build.zig");
const dotenv_build = @import("packages/dotenv/build.zig");
const services_build = @import("packages/services/build.zig");
const mcp_build = @import("packages/mcp/build.zig");
const agent_build = @import("packages/agent/build.zig");
const model_registry_build = @import("packages/model_registry/build.zig");
const ghostmux_build = @import("packages/ghostmux/build.zig");
const terminus_build = @import("packages/cpi_example_terminus/build.zig");
const minimal_build = @import("packages/cpi_minimal/build.zig");
const ownership_build = @import("tools/ownership/build.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    if (b.pkg_hash.len == 0 and (b.graph.release_mode == .off or b.graph.release_mode == .any)) b.graph.release_mode = .safe;
    const optimize = b.standardOptimizeOption(.{});
    const vendor_optimize = b.option(
        std.builtin.Optimize,
        "vendor-optimize",
        "Optimize mode for vendored C/C++ libraries (defaults to safe when building Zig in debug)",
    ) orelse if (optimize == .debug) .safe else optimize;
    const test_filter = b.option([]const u8, "test-filter", "Run matching tests");

    const kit = b.dependency("kit", .{ .target = target, .optimize = optimize }).module("kit");

    // Vendored native libraries (shared licenses staged for cpi-minimal)
    const minimal_licenses = b.addWriteFiles();
    const luau = luau_build.add(b, b.path("vendor/luau"), target, vendor_optimize);
    const zstd = zstd_build.add(b, b.path("vendor/zstd"), target, vendor_optimize);
    const tree_sitter = tree_sitter_build.add(b, b.path("vendor/tree_sitter"), target, vendor_optimize, minimal_licenses);
    const libspng = libspng_build.add(b, target, vendor_optimize, minimal_licenses);
    const jpegli = jpegli_build.add(b, target, vendor_optimize, minimal_licenses);
    const stb_image = stb_image_build.add(b, b.path("vendor/stb_image"), target, vendor_optimize, minimal_licenses);
    const libwebp = libwebp_build.add(b, target, vendor_optimize, minimal_licenses);

    // First-party packages (wired in topological order)
    const json_tree = json_tree_build.add(b, b.path("packages/json_tree"), target, optimize, kit);
    const dotenv = dotenv_build.add(b, b.path("packages/dotenv"), target, optimize);
    const services = services_build.add(b, b.path("packages/services"), target, optimize, json_tree.module);
    const mcp = mcp_build.add(b, b.path("packages/mcp"), target, optimize, json_tree.module, services.module);
    const agent = agent_build.add(b, b.path("packages/agent"), target, optimize, .{
        .kit = kit,
        .json_tree = json_tree.module,
        .services = services.module,
        .luau_module = luau.module,
        .luau_vm = luau.vm,
        .luau_compiler = luau.compiler,
        .zstd = zstd.module,
    });
    const registry = model_registry_build.add(b, b.path("packages/model_registry"), target, optimize, .{
        .kit = kit,
        .json_tree = json_tree.module,
        .services = services.module,
        .agent = agent.module,
        .luau_module = luau.module,
        .luau_vm = luau.vm,
        .luau_compiler = luau.compiler,
    });
    const ghostmux = ghostmux_build.add(b, b.path("packages/ghostmux"), target, optimize, .{
        .json_text = json_tree.text_module,
        .test_filter = test_filter,
    });
    const terminus = terminus_build.add(b, b.path("packages/cpi_example_terminus"), target, optimize, .{
        .agent = agent.module,
        .session_protocol = agent.session_protocol,
        .services = services.module,
        .ghostmux = ghostmux.exe,
    });
    const minimal = minimal_build.add(b, b.path("packages/cpi_minimal"), target, optimize, .{
        .version = manifest.version,
        .kit = kit,
        .json_tree = json_tree.module,
        .services = services.module,
        .agent = agent.module,
        .session_protocol = agent.session_protocol,
        .dotenv = dotenv.module,
        .model_registry = registry.module,
        .mcp = mcp.module,
        .models_json = registry.models_json,
        .tree_sitter = tree_sitter.module,
        .libspng = libspng.lib,
        .jpegli = jpegli.lib,
        .stb_image = stb_image.lib,
        .libwebp = libwebp.lib,
        .licenses = minimal_licenses,
    });
    const ownership = ownership_build.add(b, "tools/ownership");

    // Ownership & semantic checks
    b.step("lint-ownership", "Check JSON ownership and run-slot boundaries").dependOn(ownership.lint);
    b.step("ownership-lint", "Run ownership lint with optional paths and --json").dependOn(ownership.cli);
    const ownership_tests = b.step("test-ownership", "Verify ownership rules against safe cases and prior defects");
    ownership_tests.dependOn(ownership.lint);
    ownership_tests.dependOn(ownership.tests);

    const check = b.step("check", "Check ownership rules and agent semantics without running tools");
    check.dependOn(ownership.lint);
    for (agent.check_steps) |step| check.dependOn(step);

    // Default install tree
    for (luau.libs) |library| b.installArtifact(library);
    b.installArtifact(luau.repl);
    if (luau.repl_posix) |posix| b.installArtifact(posix);
    for (luau.licenses) |license| {
        const install = b.addInstallFile(license.src, license.dest);
        b.getInstallStep().dependOn(&install.step);
    }

    b.installArtifact(agent.lib);
    b.installArtifact(agent.exe);

    const install_ghostmux = b.addInstallArtifact(ghostmux.exe, .{});
    b.getInstallStep().dependOn(&install_ghostmux.step);
    const build_ghostmux = b.step("build-ghostmux", "Build the ghostmux executable and bundled assets");
    build_ghostmux.dependOn(&install_ghostmux.step);
    for (ghostmux.install_files) |file| {
        const install = b.addInstallFile(file.src, file.dest);
        b.getInstallStep().dependOn(&install.step);
        build_ghostmux.dependOn(&install.step);
    }

    b.installArtifact(services.exe);
    b.installArtifact(terminus.cli);

    const install_minimal = b.addInstallArtifact(minimal.cli, .{});
    b.getInstallStep().dependOn(&install_minimal.step);
    const build_minimal = b.step("build-minimal", "Build the Minimal executable");
    build_minimal.dependOn(&install_minimal.step);
    const install_licenses = b.addInstallDirectory(.{
        .source_dir = minimal_licenses.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "share/cpi/licenses",
    });
    b.getInstallStep().dependOn(&install_licenses.step);
    build_minimal.dependOn(&install_licenses.step);

    b.installArtifact(registry.exe);
    const install_models = b.addInstallFile(registry.models_json, "share/cpi/models.json");
    b.getInstallStep().dependOn(&install_models.step);
    build_minimal.dependOn(&install_models.step);

    // Run helpers
    b.step("run-minimal", "Run cpi-minimal").dependOn(minimal.run_step);
    b.step("run-ghostmux", "Run ghostmux").dependOn(ghostmux.run_step);
    b.step("repl", "Run the embedded Luau REPL").dependOn(luau.run_repl);

    // Test suite wiring
    const tests = b.step("test", "Test Luau and all cpi2 packages");
    tests.dependOn(json_tree.test_step);
    b.step("test-json-tree", "Test structural JSON conversion").dependOn(json_tree.test_step);

    const session_prototype = b.step("test-session-prototype", "Exercise Worker application isolation, cancellation, and Terminus persistence");
    const terminus_prototype = b.addSystemCommand(&.{ "python3", "-B" });
    terminus_prototype.addFileArg(b.path("packages/cpi_example_terminus/tests/prove-session-terminus.py"));
    terminus_prototype.addArtifactArg(terminus.cli);
    terminus_prototype.addArtifactArg(ghostmux.exe);
    terminus_prototype.has_side_effects = true;
    session_prototype.dependOn(&terminus_prototype.step);
    session_prototype.dependOn(agent.test_controller);

    tests.dependOn(ownership_tests);
    for (luau.test_steps) |step| tests.dependOn(step);
    tests.dependOn(dotenv.test_step);
    b.step("test-dotenv", "Test the reusable dotenv package").dependOn(dotenv.test_step);

    const test_model_registry = b.step("test-model-registry", "Test the reusable model registry and catalog scripts");
    for (registry.test_steps) |step| test_model_registry.dependOn(step);
    tests.dependOn(test_model_registry);

    const test_mcp = b.step("test-mcp", "Test the reusable MCP protocol package");
    for (mcp.test_steps) |step| test_mcp.dependOn(step);
    tests.dependOn(test_mcp);

    b.step("test-ghostmux", "Test the native ghostmux package").dependOn(ghostmux.test_step);
    tests.dependOn(ghostmux.test_step);

    const integration = b.addSystemCommand(&.{"python3"});
    integration.addFileArg(b.path("packages/services/scripts/test.py"));
    integration.addArtifactArg(services.exe);
    integration.addArtifactArg(ghostmux.exe);
    integration.addArtifactArg(agent.lib);

    const process_owner = b.addExecutable(.{
        .name = "controller-process-owner-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/agent/src/process_owner_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "agent", .module = agent.module },
                .{ .name = "services", .module = services.module },
            },
        }),
    });
    const check_process_owner = b.addSystemCommand(&.{ "python3", "-B" });
    check_process_owner.addFileArg(b.path("packages/agent/scripts/test_process_owner.py"));
    check_process_owner.addArtifactArg(process_owner);
    check_process_owner.addArtifactArg(ghostmux.exe);

    const service_tests = b.step("test-services", "Test native services through RPC and agent tools");
    service_tests.dependOn(&integration.step);
    service_tests.dependOn(services.test_step);
    service_tests.dependOn(&check_process_owner.step);
    tests.dependOn(services.test_step);
    tests.dependOn(&integration.step);
    tests.dependOn(&check_process_owner.step);

    const test_terminus = b.step("test-terminus", "Test the Terminus agent example");
    test_terminus.dependOn(terminus.test_context_journal);
    test_terminus.dependOn(terminus.test_worker);
    test_terminus.dependOn(terminus.test_cancellation);
    test_terminus.dependOn(terminus.test_cli);
    test_terminus.dependOn(terminus.test_boundary);
    tests.dependOn(test_terminus);

    b.step("test-terminus-metadata", "Test Terminus context authority and provider denial").dependOn(terminus.test_metadata);
    b.step("test-terminus-cancellation", "Test joined Terminus cancellation").dependOn(terminus.test_cancellation);
    b.step("test-terminus-large-output", "Test large Terminus terminal output").dependOn(terminus.test_cli);

    const test_session_frames = b.step("test-session-frames", "Test the semantic session action model");
    for (agent.test_session_frames) |step| test_session_frames.dependOn(step);

    const test_session_journal = b.step("test-session-journal", "Test semantic session journal storage");
    test_session_journal.dependOn(agent.test_session_journal);

    b.step("test-journal", "Test journal boundaries").dependOn(agent.test_session_journal);

    const test_vm = b.step("test-vm", "Test vm boundaries");
    for (agent.test_vm) |step| test_vm.dependOn(step);

    const test_native = b.step("test-native", "Test native worker persistence");
    for (agent.test_native) |step| test_native.dependOn(step);

    const test_controller = b.step("test-controller", "Test controller policy and service scheduling");
    test_controller.dependOn(agent.test_controller);
    test_controller.dependOn(&check_process_owner.step);

    b.step("test-agent-domain", "Test execution context growth, suspension, and ownership").dependOn(agent.test_domain);
    b.step("test-abi", "Test the native C ABI and crash recovery").dependOn(agent.test_abi);
    b.step("test-provider", "Test provider configuration and service routing").dependOn(agent.test_provider);

    const test_agent = b.step("test-agent", "Test native agent, C ABI, and provider");
    test_agent.dependOn(agent.test_session_journal);
    test_agent.dependOn(test_session_frames);
    test_agent.dependOn(agent.test_domain);
    test_agent.dependOn(agent.test_controller);
    test_agent.dependOn(agent.test_abi);
    test_agent.dependOn(agent.test_provider);
    test_agent.dependOn(agent.test_contracts);
    test_agent.dependOn(test_native);
    test_agent.dependOn(test_vm);
    test_agent.dependOn(ownership_tests);
    tests.dependOn(test_agent);

    const context_journals = b.step("test-session-contexts", "Test harness-owned context journal formats");
    context_journals.dependOn(terminus.test_context_journal);
    const context_contract_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/agent/src/context_journal_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "session_protocol", .module = agent.session_protocol },
                .{ .name = "terminus_context_journal", .module = terminus.context_journal },
            },
        }),
    });
    context_journals.dependOn(&b.addRunArtifact(context_contract_tests).step);
    tests.dependOn(context_journals);
}
