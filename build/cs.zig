//! C# builds, if dotnet is installed: plugins, NativeAOT libraries and the helper for games' .NET.

const std = @import("std");
const common = @import("common.zig");
const Skry = @import("skry.zig").Skry;
const T = common.T;

const LazyPath = std.Build.LazyPath;

/// .NET's runtime id for `t`, if dotnet publishes NativeAOT for it here.
pub fn runtimeId(t: T) ?[]const u8 {
    const b = t.b;
    if (!isHere(t)) return null;
    var code: u8 = 0;
    // NativeAOT links with Visual Studio's linker, which vswhere finds
    const programs = b.graph.environ_map.get("ProgramFiles(x86)") orelse return null;
    const vswhere = b.pathJoin(&.{ programs, "Microsoft Visual Studio", "Installer", "vswhere.exe" });
    const found = b.runAllowFail(&.{ vswhere, "-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath" }, &code, .ignore) catch return null;
    if (std.mem.trim(u8, found, " \r\n").len == 0) return null;
    return switch (t.target.result.cpu.arch) {
        .x86_64 => "win-x64",
        .x86 => "win-x86",
        .aarch64 => "win-arm64",
        else => null,
    };
}

fn isHere(t: T) bool {
    if (t.target.result.os.tag != .windows) return false;
    var code: u8 = 0;
    _ = t.b.runAllowFail(&.{ "dotnet", "--version" }, &code, .ignore) catch return false;
    return true;
}

fn archOf(t: T) []const u8 {
    return switch (t.target.result.cpu.arch) {
        .x86 => "X86",
        .aarch64 => "ARM64",
        else => "X64",
    };
}

/// What .NET ships: one with long support, as the game's has to be it or newer.
const dotnet_version = "10.0.16";

/// The .NET runtime for `t`, downloaded with Microsoft's script into `dotnet/<arch>`. Null where that can't run.
pub fn runtime(t: T) ?LazyPath {
    const b = t.b;
    if (b.graph.host.result.os.tag != .windows or t.target.result.os.tag != .windows) return null;
    const run = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File" });
    run.addFileArg(b.path("build/dotnet-install.ps1"));
    run.addArgs(&.{ "-Runtime", "dotnet", "-Version", dotnet_version, "-Architecture", t.arch(), "-NoPath", "-InstallDir" });
    const out = run.addOutputDirectoryArg(b.fmt("dotnet/{s}", .{t.arch()}));
    run.setName(b.fmt("get .NET {s} {s}", .{ dotnet_version, t.arch() }));
    return out;
}

pub const File = struct { []const u8, LazyPath };

/// The DLL `plugins/managed` loads into a game's .NET, as a module with `dll`. Empty without dotnet.
pub fn helper(t: T, v: Skry) *std.Build.Module {
    return dll(t, "plugins/managed/clr", "Helper", "wraith-clr", &.{ .{ "Skry.cs", v.skry_cs }, .{ "reflector.g.cs", v.clr.cs } });
}

/// Builds the project in `dir` for any recent .NET, as a module with `dll`. Empty without dotnet.
pub fn dll(t: T, dir: []const u8, project: []const u8, name: []const u8, files: []const File) *std.Build.Module {
    const b = t.b;
    const root = b.addWriteFiles();
    if (!isHere(t)) return b.createModule(.{ .root_source_file = root.add("dll.zig", "pub const dll: []const u8 = \"\";\n") });
    const copied = b.addWriteFiles();
    for (common.filesIn(b, dir, "")) |f| if (std.fs.path.dirname(f) == null) {
        _ = copied.addCopyFile(b.path(b.pathJoin(&.{ dir, f })), f);
    };
    for (files) |f| _ = copied.addCopyFile(f[1], f[0]);
    const run = b.addSystemCommand(&.{ "dotnet", "build" });
    run.addFileArg(copied.getDirectory().path(b, b.fmt("{s}.csproj", .{project})));
    run.addArgs(&.{ "-v:q", "-tl:off", "-clp:NoSummary", "-nodeReuse:false", b.fmt("-p:AssemblyName={s}", .{name}), b.fmt("-p:DefineConstants=SKRY_WINDOWS%3BSKRY_{s}", .{archOf(t)}), "-c", "Release" });
    _ = run.addPrefixedOutputDirectoryArg("--artifacts-path=", "artifacts");
    run.addArg("-o");
    const out = run.addOutputDirectoryArg("out");
    run.setName(b.fmt("dotnet build {s} {s}", .{ name, archOf(t) }));
    quiet(run);
    _ = root.addCopyFile(out.path(b, b.fmt("{s}.dll", .{name})), "built.dll");
    return b.createModule(.{ .root_source_file = root.add("dll.zig", "pub const dll: []const u8 = @embedFile(\"built.dll\");\n") });
}

fn quiet(run: *std.Build.Step.Run) void {
    run.setEnvironmentVariable("DOTNET_NOLOGO", "1");
    run.setEnvironmentVariable("DOTNET_CLI_TELEMETRY_OPTOUT", "1");
    // Its output shown, as dotnet's errors go there
    run.stdio = .inherit;
}

/// Publishes the project in `dir` as a native library for `rid`, with `files` added to its folder.
pub fn library(t: T, rid: []const u8, dir: []const u8, project: []const u8, files: []const File) LazyPath {
    const b = t.b;
    const copied = b.addWriteFiles();
    _ = copied.addCopyDirectory(b.path(dir), "", .{});
    for (files) |f| _ = copied.addCopyFile(f[1], f[0]);
    const run = b.addSystemCommand(&.{ "dotnet", "publish" });
    run.addFileArg(copied.getDirectory().path(b, b.fmt("{s}.csproj", .{project})));
    run.addArgs(&.{ "-r", rid, "-v:q", "-tl:off", "-clp:NoSummary", "-nodeReuse:false", b.fmt("-p:DefineConstants=SKRY_WINDOWS%3BSKRY_{s}", .{archOf(t)}) });
    if (t.optimize != .debug) run.addArgs(&.{ "-c", "Release" });
    _ = run.addPrefixedOutputDirectoryArg("--artifacts-path=", "artifacts");
    run.addArg("-o");
    const out = run.addOutputDirectoryArg("out");
    run.setName(b.fmt("dotnet publish {s} {s}", .{ project, rid }));
    quiet(run);
    return out.path(b, b.fmt("{s}.dll", .{project}));
}
