const std = @import("std");

pub const Deps = struct {
    agent: *std.Build.Module,
    session_protocol: *std.Build.Module,
    services: *std.Build.Module,
    ghostmux: *std.Build.Step.Compile,
};

pub const Output = struct {
    context_journal: *std.Build.Module,
    cli: *std.Build.Step.Compile,
    boundary_probe: *std.Build.Step.Compile,
    test_context_journal: *std.Build.Step,
    test_boundary: *std.Build.Step,
    test_cli: *std.Build.Step,
    test_worker: *std.Build.Step,
    test_metadata: *std.Build.Step,
    test_cancellation: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) Output {
    const context_journal = b.createModule(.{
        .root_source_file = root.path(b, "src/ContextJournal.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "session_protocol", .module = deps.session_protocol }},
    });
    const context_tests = b.addTest(.{ .root_module = context_journal });
    const run_context_tests = b.addRunArtifact(context_tests);
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "session_protocol", .module = deps.session_protocol },
        .{ .name = "agent", .module = deps.agent },
        .{ .name = "services", .module = deps.services },
    };

    const cli = b.addExecutable(.{
        .name = "cpi-terminus",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });

    const worker_driver = b.addExecutable(.{
        .name = "terminus-worker-driver",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/worker_driver.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const boundary_probe = b.addExecutable(.{
        .name = "terminus-boundary-probe",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "tests/worker_boundary_probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const probe_test = b.addRunArtifact(boundary_probe);
    probe_test.addDirectoryArg(b.path(".zig-cache"));
    const cli_tests = b.addSystemCommand(&.{ "python3", "-B" });
    cli_tests.addFileArg(root.path(b, "tests/test_cli.py"));
    cli_tests.addFileInput(root.path(b, "tests/test_support.py"));
    cli_tests.addArtifactArg(cli);
    cli_tests.addArtifactArg(deps.ghostmux);

    const worker_tests = b.addSystemCommand(&.{ "python3", "-B" });
    const metadata_tests = b.addSystemCommand(&.{ "python3", "-B" });
    const cancellation_tests = b.addSystemCommand(&.{ "python3", "-B" });
    cancellation_tests.addFileArg(root.path(b, "tests/test_worker.py"));
    cancellation_tests.addFileInput(root.path(b, "tests/test_support.py"));
    metadata_tests.addFileArg(root.path(b, "tests/test_worker.py"));
    metadata_tests.addFileInput(root.path(b, "tests/test_support.py"));
    metadata_tests.addFileInput(root.path(b, "tests/parser_expected.json"));
    worker_tests.addFileArg(root.path(b, "tests/test_worker.py"));
    worker_tests.addFileInput(root.path(b, "tests/test_support.py"));
    worker_tests.addFileInput(root.path(b, "tests/parser_expected.json"));
    for ([_][]const u8{
        "access.luau",
        "common.luau",
        "echo.luau",
        "ghostmux-router.sh",
        "once.luau",
        "parser.luau",
        "parser_driver.luau",
        "probe.luau",
        "probe_child.luau",
        "prompts.luau",
        "terminus.luau",
    }) |file| {
        const guest = root.path(b, b.fmt("src/guest/{s}", .{file}));
        worker_tests.addFileInput(guest);
        metadata_tests.addFileInput(guest);
        cancellation_tests.addFileInput(guest);
    }
    worker_tests.addArtifactArg(worker_driver);
    worker_tests.addArtifactArg(deps.ghostmux);
    metadata_tests.addArtifactArg(worker_driver);
    metadata_tests.addArtifactArg(deps.ghostmux);
    metadata_tests.addArg("--metadata-only");
    cancellation_tests.addArtifactArg(worker_driver);
    cancellation_tests.addArtifactArg(deps.ghostmux);
    cancellation_tests.addArg("--cancellation-only");
    return .{
        .context_journal = context_journal,
        .cli = cli,
        .boundary_probe = boundary_probe,
        .test_context_journal = &run_context_tests.step,
        .test_boundary = &probe_test.step,
        .test_cli = &cli_tests.step,
        .test_worker = &worker_tests.step,
        .test_metadata = &metadata_tests.step,
        .test_cancellation = &cancellation_tests.step,
    };
}
