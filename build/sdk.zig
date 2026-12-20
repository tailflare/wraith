//! The SDK: what a plugin builds against, in `sdk/` in each install and zipped on its own as `sdk-<version>.zip`.
//! `wraith sdk` makes a project's bindings from it.
//!
//! - `skry/<library>/`: the Skry libraries plugins use, Wraith's API among them.
//! - `zig/`: what Zig plugins need besides: `lib/math`, which they get `Wraith.Math` as, `skry_rt_zig` to await with, and
//!   `sdk/zig`: `wraith_sdk/`, the `build.zig` their bindings build with, and `new/`, the project `wraith new` makes.

const std = @import("std");
const common = @import("common.zig");
const Skry = @import("skry.zig").Skry;

const LazyPath = std.Build.LazyPath;

/// Each library by its name, and its folder.
pub fn add(b: *std.Build, v: Skry) void {
    for ([_]struct { []const u8, LazyPath }{
        .{ "Wraith", b.path("api") },
        .{ "Wraith.Math", v.math_folder },
        .{ "Wraith.Gpu", v.gpu_folder },
        .{ "Wraith.Ui", b.path(Skry.ui_dir) },
        .{ "SkryRt", v.rt },
    }) |library| folder(b, library[1], b.fmt("skry/{s}", .{library[0]}), &.{ ".skry", ".json" });
    file(b, b.path("lib/math/root.zig"), "zig", "lib_math.zig");
    file(b, v.rt.path(b, "zig/root.zig"), "zig", "skry_rt_zig.zig");
    for ([_][]const u8{ ".zig", ".tmpl" }) |ext| for (common.filesIn(b, "sdk/zig", ext)) |path| {
        if (hidden(path)) continue;
        file(b, b.path(b.pathJoin(&.{ "sdk/zig", path })), b.pathJoin(&.{ "zig", std.fs.path.dirname(path) orelse "" }), std.fs.path.basename(path));
    };
}

/// In a folder like `.zig-cache`, which an editor may have made.
fn hidden(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (part[0] == '.') return true;
    return false;
}

/// Into the install's `sdk/`, the framework's, and `dist/sdk`.
fn folder(b: *std.Build, from: LazyPath, to: []const u8, only: []const []const u8) void {
    for ([_][]const u8{ b.fmt("sdk/{s}", .{to}), b.fmt("dist/framework/sdk/{s}", .{to}), b.fmt("dist/sdk/{s}", .{to}) }, 0..) |at, i| {
        const step = &b.addInstallDirectory(.{ .source_dir = from, .install_dir = .{ .custom = at }, .install_subdir = "", .include_extensions = only }).step;
        if (i == 0) b.getInstallStep().dependOn(step) else common.distStep(b).dependOn(step);
    }
}

fn file(b: *std.Build, from: LazyPath, to: []const u8, name: []const u8) void {
    for ([_][]const u8{ b.fmt("sdk/{s}", .{to}), b.fmt("dist/framework/sdk/{s}", .{to}), b.fmt("dist/sdk/{s}", .{to}) }, 0..) |at, i| {
        const step = &b.addInstallFileWithDir(from, .{ .custom = at }, name).step;
        if (i == 0) b.getInstallStep().dependOn(step) else common.distStep(b).dependOn(step);
    }
}
