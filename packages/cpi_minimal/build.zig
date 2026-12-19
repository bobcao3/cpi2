const std = @import("std");

pub const Deps = struct {
    version: []const u8,
    kit: *std.Build.Module,
    json_tree: *std.Build.Module,
    services: *std.Build.Module,
    agent: *std.Build.Module,
    session_protocol: *std.Build.Module,
    dotenv: *std.Build.Module,
    model_registry: *std.Build.Module,
    mcp: *std.Build.Module,
    models_json: std.Build.LazyPath,
    tree_sitter: *std.Build.Module,
    libspng: *std.Build.Step.Compile,
    jpegli: *std.Build.Step.Compile,
    stb_image: *std.Build.Step.Compile,
    libwebp: *std.Build.Step.Compile,
    licenses: *std.Build.Step.WriteFile,
};

pub const Output = struct {
    context_journal: *std.Build.Module,
    cli: *std.Build.Step.Compile,
    runtime_cli: std.Build.LazyPath,
    run_step: *std.Build.Step,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) Output {
    const context_journal = b.createModule(.{
        .root_source_file = root.path(b, "src/session/ContextJournal.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "session_protocol", .module = deps.session_protocol }},
    });
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "session_protocol", .module = deps.session_protocol },
        .{ .name = "json_tree", .module = deps.json_tree },
        .{ .name = "services", .module = deps.services },
        .{ .name = "agent", .module = deps.agent },
        .{ .name = "kit", .module = deps.kit },
        .{ .name = "dotenv", .module = deps.dotenv },
        .{ .name = "model_registry", .module = deps.model_registry },
        .{ .name = "mcp", .module = deps.mcp },
    };
    const cli = b.addExecutable(.{ .name = "cpi-minimal", .root_module = b.createModule(.{
        .root_source_file = root.path(b, "src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports,
    }) });
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", deps.version);
    cli.root_module.addOptions("build_options", build_options);
    addYaml(b, root, cli.root_module);
    addThemes(b, cli.root_module);
    cli.root_module.addImport("tree_sitter", deps.tree_sitter);
    addImageCodecs(b, root, cli.root_module, target, optimize, deps);
    for ([_][]const u8{ "LICENSE-FZF.txt", "THIRD_PARTY_NOTICES.md" }) |name| {
        _ = deps.licenses.addCopyFile(root.path(b, name), name);
    }
    const runtime = b.addWriteFiles();
    const runtime_cli = runtime.addCopyFile(cli.getEmittedBin(), "bin/cpi-minimal");
    _ = runtime.addCopyFile(deps.models_json, "share/cpi/models.json");
    const run = std.Build.Step.Run.create(b, "run cpi-minimal");
    run.addFileArg(runtime_cli);
    run.addPassthruArgs();
    return .{
        .context_journal = context_journal,
        .cli = cli,
        .runtime_cli = runtime_cli,
        .run_step = &run.step,
    };
}

fn addImageCodecs(
    b: *std.Build,
    root: std.Build.LazyPath,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    deps: Deps,
) void {
    const translate = b.addTranslateC(.{
        .root_source_file = root.path(b, "src/images/image_codecs.h"),
        .target = target,
        .optimize = optimize,
    });
    for ([_]*std.Build.Step.Compile{ deps.libspng, deps.jpegli, deps.stb_image, deps.libwebp }) |library| {
        module.linkLibrary(library);
        translate.addIncludePath(library.getEmittedIncludeTree());
    }
    module.addImport("image_codecs", translate.createModule());
    module.addCSourceFile(.{ .file = root.path(b, "src/images/image_jpeg.cpp"), .flags = &.{"-std=c++17"} });
}

fn addThemes(b: *std.Build, module: *std.Build.Module) void {
    const themes = b.dependency("pi_coding_agent", .{}).path("dist/modes/interactive/theme");
    module.addAnonymousImport("pi_dark_theme", .{ .root_source_file = themes.path(b, "dark.json") });
    module.addAnonymousImport("pi_light_theme", .{ .root_source_file = themes.path(b, "light.json") });
}

fn addYaml(b: *std.Build, root: std.Build.LazyPath, module: *std.Build.Module) void {
    module.addIncludePath(root.path(b, "vendor/libyaml/include"));
    module.addCSourceFiles(.{
        .root = root.path(b, "vendor/libyaml"),
        .files = &.{ "src/api.c", "src/reader.c", "src/scanner.c", "src/parser.c", "src/cpi_bridge.c" },
        .flags = &.{ "-DYAML_VERSION_MAJOR=0", "-DYAML_VERSION_MINOR=2", "-DYAML_VERSION_PATCH=5", "-DYAML_VERSION_STRING=\"0.2.5\"" },
    });
}
