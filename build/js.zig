//! What TypeScript makes of the types JS plugins get. Without npm it isn't tested.

const std = @import("std");
const common = @import("common.zig");

const dir = "tests/plugins/js/types";

/// Checks `wraith-js-sdk`'s types on a test script, with the API from `skbs`.
pub fn addTests(b: *std.Build, tests: common.Tests, sdk: *std.Build.Step.Compile, skbs: std.Build.LazyPath) void {
    const npm = b.findProgram(.{ .names = &.{"npm"} }) orelse return;

    // Installs TypeScript. Runs `npm ci` again when package-lock.json changes
    const install = b.addSystemCommand(&.{ npm, "ci", "--no-audit", "--no-fund" });
    install.setCwd(b.path(dir));
    install.addFileInput(b.path(dir ++ "/package-lock.json"));
    install.expectExitCode(0);
    install.has_side_effects = if (b.package.root.access(b.graph.io, dir ++ "/node_modules", .{})) |_| false else |_| true;

    const types = b.addRunArtifact(sdk);
    types.addArg("--out");
    const out = types.addOutputDirectoryArg("types");
    for ([_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Gpu", "Wraith.Ui", "Wraith" }) |name| {
        types.addArg("--library");
        types.addPrefixedFileArg(b.fmt("{s}=", .{name}), skbs.path(b, b.fmt("{s}.skb", .{name})));
    }
    types.addDirectoryArg(b.path("tests/plugins/skry"));
    for (common.filesIn(b, "tests/plugins/skry", ".skry")) |f| types.addFileInput(b.path(b.fmt("tests/plugins/skry/{s}", .{f})));

    const script = b.addWriteFiles();
    for ([_][]const u8{ "typed.ts", "tsconfig.json" }) |f| _ = script.addCopyFile(b.path(b.fmt("{s}/{s}", .{ dir, f })), f);
    _ = script.addCopyDirectory(out, "types", .{});
    const check = b.addSystemCommand(&.{ "node", dir ++ "/node_modules/typescript/bin/tsc", "-p" });
    check.addDirectoryArg(script.getDirectory());
    // Shows its errors and fails the step
    check.stdio = .inherit;
    check.step.dependOn(&install.step);
    tests.dependOn(&check.step);
}
