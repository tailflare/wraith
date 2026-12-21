//! The SDK: what a plugin builds against, in `sdk/` in each install and zipped on its own as `sdk-<version>.zip`.
//! `wraith sdk` makes a project's bindings from it.
//!
//! - `skb/`: the `.skb` of each library plugins use, the API's among them.
//! - `zig/`: what Zig plugins need besides: `lib/math`, which they get `Wraith.Math` as, `skry_rt_zig` to await with,
//!   `wraith_sdk/` and the `build.zig` their bindings build with.
//! - `c/` and `cpp/`: `wraith_sdk`, C and C++ plugins' heap and locks, and Skry's `skry_rt.hpp`, to make and await
//!   promises with.
//! - `rust/`: `wraith_sdk`, Rust plugins' heap, locks and export.
//! - `cs/`: `wraith_sdk`, C# plugins' context, scheduler and lock, `Wraith.props` and Skry's `skry_rt.cs`.
//! - `native/`: `wraith.cmake`, what C and C++ plugins built with CMake include.
//! - `new/`, and each language's and build's `new/`: the projects `wraith new` makes.

const std = @import("std");
const common = @import("common.zig");
const Skry = @import("skry.zig").Skry;

const LazyPath = std.Build.LazyPath;

pub fn add(b: *std.Build, v: Skry) void {
    folder(b, v.example.skb.path(b, "deps"), "skb", &.{".skb"});
    file(b, b.path("lib/math/root.zig"), "zig", "lib_math.zig");
    file(b, v.rt.path(b, "zig/root.zig"), "zig", "skry_rt_zig.zig");
    file(b, v.rt.path(b, "cpp/skry_rt.hpp"), "cpp", "skry_rt.hpp");
    file(b, v.await_cs, "cs", "skry_rt.cs");
    for ([_][]const u8{ ".zig", ".tmpl", ".cmake", ".c", ".h", ".cpp", ".rs", ".toml", ".cs", ".props" }) |ext| for (common.filesIn(b, "sdk", ext)) |path| {
        if (hidden(path)) continue;
        file(b, b.path(b.pathJoin(&.{ "sdk", path })), std.fs.path.dirname(path) orelse "", std.fs.path.basename(path));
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
