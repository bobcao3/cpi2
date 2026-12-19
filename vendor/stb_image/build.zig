const std = @import("std");

pub const Output = struct {
    lib: *std.Build.Step.Compile,
};

pub fn add(
    b: *std.Build,
    root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    licenses: *std.Build.Step.WriteFile,
) Output {
    const upstream = b.dependency("stb_image_upstream", .{}).path("");
    const library = b.addLibrary(.{
        .name = "stb_image",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = true,
        }),
    });
    const mod = library.root_module;
    mod.addIncludePath(upstream);
    mod.addCMacro("STBI_ONLY_GIF", "1");
    mod.addCMacro("STBI_ONLY_BMP", "1");
    mod.addCMacro("STBI_NO_STDIO", "1");
    mod.addCSourceFile(.{ .file = root.path(b, "src/implementation.c"), .flags = &.{"-std=c99"} });
    library.installHeader(root.path(b, "src/stb_image_gif_bmp.h"), "stb_image_gif_bmp.h");
    _ = licenses.addCopyFile(upstream.path(b, "LICENSE"), "stb_image/LICENSE");
    return .{ .lib = library };
}
