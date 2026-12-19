const std = @import("std");

pub const Deps = struct {
    json_text: *std.Build.Module,
    test_filter: ?[]const u8,
};

pub const InstallFile = struct {
    src: std.Build.LazyPath,
    dest: []const u8,
};

pub const Output = struct {
    exe: *std.Build.Step.Compile,
    install_files: [8]InstallFile,
    run_step: *std.Build.Step,
    test_step: *std.Build.Step,
};

fn configure(
    module: *std.Build.Module,
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    kb: *std.Build.Dependency,
    stb: *std.Build.Dependency,
) void {
    module.addAnonymousImport("fonts", .{ .root_source_file = root.path(b, "fonts/assets.zig") });
    module.addIncludePath(root.path(b, "src"));
    if (target.result.os.tag == .linux or target.result.os.tag == .freebsd or target.result.os.tag == .netbsd or target.result.os.tag == .openbsd or target.result.os.tag == .dragonfly) module.linkSystemLibrary("util", .{});
    if (target.result.os.tag == .windows) {
        module.linkSystemLibrary("kernel32", .{});
        module.linkSystemLibrary("advapi32", .{});
    }
    module.addIncludePath(kb.path(""));
    module.addIncludePath(stb.path(""));
    const bindings = b.addTranslateC(.{
        .root_source_file = root.path(b, "src/font_engine.h"),
        .target = target,
        .optimize = module.optimize.?,
    });
    bindings.addIncludePath(kb.path(""));
    bindings.addIncludePath(stb.path(""));
    module.addImport("font_bindings", bindings.createModule());
    module.addCSourceFile(.{ .file = root.path(b, "src/font_engine.c"), .flags = &.{"-std=c23"} });
}

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    base_target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) Output {
    var target = base_target;
    if (target.result.os.tag == .windows) {
        if (target.query.os_version_min == null) {
            var query = target.query;
            query.os_version_min = .{ .windows = .win10_rs5 };
            target = b.resolveTargetQuery(query);
        } else if (@backingInt(target.result.os.version_range.windows.min) < @backingInt(std.Target.Os.WindowsVersion.win10_rs5)) {
            std.debug.panic("ghostmux requires Windows 10 RS5 or newer", .{});
        }
    }
    // Debug Ghostty performs exhaustive page validation during ingestion.
    // Keep ordinary runtime safety without those repeated diagnostic scans.
    const terminal_optimize: std.builtin.Optimize = if (optimize == .debug) .safe else optimize;
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = terminal_optimize, .simd = false, .@"emit-lib-vt" = true, .@"vt-features" = "-all,+render-state" });
    const kb = b.dependency("kb", .{});
    const stb = b.dependency("ghostmux_stb", .{});
    const executable = b.addExecutable(.{
        .name = "ghostmux",
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") }},
        }),
    });
    configure(executable.root_module, b, root, target, kb, stb);
    executable.root_module.addImport("json_text", deps.json_text);
    const tests = b.addTest(.{
        .filters = if (deps.test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = root.path(b, "src/native_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") }},
        }),
    });
    configure(tests.root_module, b, root, target, kb, stb);
    tests.root_module.addImport("json_text", deps.json_text);
    const test_options = b.addOptions();
    const Program = @import("src/test_child.zig").Program;
    inline for (comptime std.meta.tags(Program)) |program| {
        const posix = switch (program) {
            .signals, .family, .family_exit, .echo, .queries => true,
            else => false,
        };
        if (target.result.os.tag == .windows and posix) {
            test_options.addOption([]const u8, @tagName(program), "");
        } else {
            const child_options = b.addOptions();
            child_options.addOption(Program, "program", program);
            const test_child = b.addExecutable(.{
                .name = "ghostmux-test-" ++ @tagName(program),
                .root_module = b.createModule(.{
                    .root_source_file = root.path(b, "src/test_child.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            test_child.root_module.addOptions("child_options", child_options);
            test_options.addOptionPath(@tagName(program), test_child.getEmittedBin());
        }
    }
    test_options.addOptionPath("binary", executable.getEmittedBin());
    test_options.addOption([]const u8, "project", b.root.root_dir.handle.realPathFileAlloc(b.graph.io, ".", b.allocator) catch @panic("cannot resolve build root directory"));
    tests.root_module.addImport("test_options", test_options.createModule());
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(.cache_root);
    var install_files: [8]InstallFile = undefined;
    const package_files = [_][]const u8{
        "THIRD_PARTY_NOTICES.md",
        "fonts/OFL.txt",
        "fonts/LICENSE-nerd-fonts.txt",
        "fonts/ATTRIBUTIONS-nerd-fonts.md",
        "fonts/MANIFEST.sha256",
    };
    for (package_files, 0..) |path, index| {
        install_files[index] = .{
            .src = root.path(b, path),
            .dest = b.fmt("share/ghostmux/{s}", .{path}),
        };
    }
    install_files[5] = .{ .src = ghostty.path("LICENSE"), .dest = "share/ghostmux/LICENSE-ghostty" };
    install_files[6] = .{ .src = kb.path("LICENSE"), .dest = "share/ghostmux/LICENSE-kb" };
    install_files[7] = .{ .src = stb.path("LICENSE"), .dest = "share/ghostmux/LICENSE-stb" };
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    return .{
        .exe = executable,
        .install_files = install_files,
        .run_step = &run.step,
        .test_step = &run_tests.step,
    };
}
