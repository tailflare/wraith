//! The SDK that plugins build against: `sdk/` in each install, and zipped as `sdk-<version>.zip`.
//! `wraith sdk` uses it to make a project's bindings.
//!
//! - `skb/`: the `.skb` of each library plugins use, including the API.
//! - `zig/`: what else Zig plugins need: `lib/math`, used as `Wraith.Math`, `skry_rt_zig` for awaiting,
//!   `wraith_sdk/` and the `build.zig` for their bindings.
//! - `c/` and `cpp/`: `wraith_sdk`, with the heap and locks for C and C++ plugins, and Skry's `skry_rt.hpp`, for making
//!   and awaiting promises.
//! - `rust/`: `wraith_sdk`, with the heap, locks and export for Rust plugins.
//! - `cs/`: `wraith_sdk`, with the context, scheduler and lock for C# plugins, `Wraith.props` and Skry's `skry_rt.cs`.
//! - `native/`: `wraith.cmake`, included by C and C++ plugins that build with CMake.
//! - `new/`, and `new/` for each language and build: the projects `wraith new` makes.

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
    }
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
