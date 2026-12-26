//! Rust plugins, built by rustc for Windows' MSVC triple, as plugin authors build them there.

const std = @import("std");
const T = @import("common.zig").T;

const LazyPath = std.Build.LazyPath;

pub const Target = struct {
    triple: []const u8,

    /// `rustc`'s own, as crates only go with those of the same one.
    version: []const u8,
};

/// The Rust target for `t`, if its standard library is installed and it can link here.
pub fn targetOf(t: T) ?Target {
    const b = t.b;
    const arch = switch (t.target.result.cpu.arch) {
        .x86_64 => "x86_64",
        .x86 => "i686",
        .aarch64 => "aarch64",
        else => return null,
    };
    if (t.target.result.os.tag != .windows) return null;
    var code: u8 = 0;
    const version = b.runAllowFail(&.{ "rustc", "-vV" }, &code, .ignore) catch return null;
    if (std.mem.indexOf(u8, version, "-pc-windows-msvc") == null) return null;
    const out = b.fmt("{s}-pc-windows-msvc", .{arch});
    const dir = b.runAllowFail(&.{ "rustc", "--print", "target-libdir", "--target", out }, &code, .ignore) catch return null;
    std.Io.Dir.cwd().access(b.graph.io, std.mem.trim(u8, dir, " \r\n"), .{}) catch return null;
    return .{ .triple = out, .version = std.mem.trim(u8, version, " \r\n") };
}

pub const Crate = struct {
    name: []const u8,
    root: LazyPath,

    /// `rlib`, or `cdylib` for a plugin.
    kind: []const u8 = "rlib",

    /// Crates it uses, by name, each an rlib.
    deps: []const struct { []const u8, LazyPath } = &.{},
};

/// `c` built for `target`: its rlib or DLL.
pub fn crate(t: T, target: Target, c: Crate) LazyPath {
    const b = t.b;
    const run = b.addSystemCommand(&.{ "rustc", "--edition", "2024", "--crate-type", c.kind, "--crate-name", c.name, "--target", target.triple, "-D", "warnings" });
    run.addArgs(if (t.optimize == .debug) &.{ "-C", "debuginfo=2" } else &.{ "-C", "opt-level=3" });
    for (c.deps) |dep| {
        run.addArg("--extern");
        run.addPrefixedFileArg(b.fmt("{s}=", .{dep[0]}), dep[1]);
        run.addPrefixedDirectoryArg("-Ldependency=", dep[1].dirname());
    }
    // So it's built again by a new one
    run.addArgs(&.{ "-C", b.fmt("metadata={x}", .{std.hash.Wyhash.hash(0, target.version)}) });
    run.addFileArg(c.root);
    run.addArg("-o");
    const file = if (std.mem.eql(u8, c.kind, "cdylib")) b.fmt("{s}.dll", .{c.name}) else b.fmt("lib{s}.rlib", .{c.name});
    return run.addOutputFileArg(file);
}
