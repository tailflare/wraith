//! `zig build vscode`: the VS Code extension, `apps/vscode` with Skry's grammar, packed by vsce into `zig-out/vscode`.

const std = @import("std");
const common = @import("common.zig");

pub fn add(b: *std.Build) void {
    const step = b.step("vscode", "Build the VS Code extension into zig-out/vscode. Needs npx");
    const version = common.info.version;
    const skry = b.createNamespace().dependency("skry", .{ .target = b.graph.host, .optimize = .safe });
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("apps/vscode/package.json"), "package.json");
    _ = files.addCopyFile(b.path("apps/vscode/language-configuration.json"), "language-configuration.json");
    _ = files.addCopyFile(b.path("apps/vscode/README.md"), "README.md");
    _ = files.addCopyFile(b.path("LICENSE"), "LICENSE");
    _ = files.addCopyFile(b.path("shared/resources/logo.png"), "icon.png");
    _ = files.addCopyFile(skry.path("lang/syntax/skry.tmLanguage.json"), "syntaxes/skry.tmLanguage.json");

    const name = b.fmt("wraith-tools-{s}.vsix", .{version});
    // Its version is Wraith's, which package.json doesn't have
    const pack = b.addSystemCommand(&.{ "npx", "--yes", "@vscode/vsce", "package", version, "--no-git-tag-version", "--no-update-package-json", "--out" });
    pack.setCwd(files.getDirectory());
    const vsix = pack.addOutputFileArg(name);
    step.dependOn(&b.addInstallFileWithDir(vsix, .{ .custom = "vscode" }, name).step);
}
