//! `wraith sdk`: writes what a plugin builds against into its `.wraith` folder, from the SDK of the Wraith it names.
//! `wraith build` does that, builds it, and makes its `dist` the plugin as it's installed.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const lang = @import("skry_lang");
const build_info = @import("build_info");
const core = @import("shared_core");
const installing = @import("shared_install");
const plugins = @import("shared_plugins");
const lib_files = @import("lib_files");

const Sdk = @This();

a: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
wrong: *std.Io.Writer,

/// The Skry libraries in each SDK's `skry` folder, each given to every library generated.
const libraries = [_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Ui", "Wraith" };

/// Does each plugin in the folder given, or the current one: itself, or each folder in it. False if any failed, having said why.
pub fn run(s: Sdk, args: []const []const u8, building: bool) !bool {
    var debug = false;
    var given: ?[]const u8 = null;
    for (args) |arg| {
        if (building and std.mem.eql(u8, arg, "--debug")) debug = true else if (given == null) given = arg else return error.Usage;
    }
    const folder = std.Io.Dir.cwd().realPathFileAlloc(s.io, given orelse ".", s.a) catch |err| {
        try s.wrong.print("{s} can't be read: {t}\n", .{ given orelse ".", err });
        return false;
    };
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(s.a, s.io, folder, false, &found);
    if (found.items.len == 0) {
        try s.wrong.print("{s} has no " ++ plugins.file_name ++ ", nor any folder in it\n", .{folder});
        return false;
    }
    var good = true;
    for (found.items) |f| switch (f.read) {
        .ok => |d| {
            if (!try s.generate(f.folder, d) or (building and !try s.build(f.folder, d, debug))) good = false;
        },
        .bad => |p| {
            try s.wrong.print("{s}: {f}\n", .{ f.folder, p });
            good = false;
        },
    };
    return good;
}

/// Writes `.wraith/zig` in `folder`, plugin `d`'s.
pub fn generate(s: Sdk, folder: []const u8, d: plugins.Definition) !bool {
    const version = d.plugin.wraith.slice();
    const sdk = (if (version.len == 0 or std.mem.eql(u8, version, build_info.version)) try s.installed() else try s.downloaded(version)) orelse return false;

    const to = try std.fs.path.join(s.a, &.{ folder, ".wraith", "zig" });
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.createDirPathOpen(s.io, to, .{}) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ to, err });
        return false;
    };
    defer dir.close(s.io);
    // Made, so nobody commits it
    try write(s.io, cwd, try std.fs.path.join(s.a, &.{ folder, ".wraith", ".gitignore" }), "*\n");

    var given: [libraries.len]lang.library.Given = undefined;
    for (libraries, &given) |name, *g| g.* = .{ .name = name, .dir = try std.fs.path.join(s.a, &.{ sdk, "skry", name }) };
    const module = try s.a.dupe(u8, d.id);
    std.mem.replaceScalar(u8, module, '.', '_');
    const made = [_]struct { ?[]const u8, []const u8, lang.As }{
        .{ null, "skry.zig", .{ .zig = .{ .skry = true } } },
        .{ given[0].dir, "skryrt.zig", .{ .zig = .{} } },
        .{ given[1].dir, "wraith_math.zig", .{ .zig = .{ .types = &.{.{ .name = "Wraith.Math", .is = "lib_math" }} } } },
        .{ given[2].dir, "wraith_ui.zig", .{ .zig = .{} } },
        .{ given[3].dir, "wraith.zig", .{ .zig = .{} } },
        .{ folder, try std.fmt.allocPrint(s.a, "{s}.zig", .{module}), .{ .zig = .{} } },
    };
    for (made) |m| {
        var problems: std.ArrayList(lang.Problem) = .empty;
        lang.run(s.a, s.io, .{ .library = m[0], .libraries = &given, .outputs = &.{.{ .path = m[1], .as = m[2] }}, .dir = dir }, &problems) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (problems.items.len == 0) try s.wrong.print("can't write {s}: {t}\n", .{ m[1], err });
                for (problems.items) |p| if (p.path) |file|
                    try s.wrong.print("{s}:{d}:{d}: {s}\n", .{ file, p.line, p.column, p.message })
                else
                    try s.wrong.print("{s}\n", .{p.message});
                return false;
            },
        };
    }
    for ([_][]const u8{ "lib_math.zig", "skry_rt_zig.zig" }) |name| {
        const copy = cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ sdk, "zig", name }), s.a, .unlimited) catch |err| {
            try s.wrong.print("{s} has no zig/{s}: {t}\n", .{ sdk, name, err });
            return false;
        };
        try write(s.io, dir, name, copy);
    }
    const native = d.plugin.native.get();
    try write(s.io, dir, "build.zig", try std.fmt.allocPrint(s.a, build_zig, .{
        module,
        try nativeName(s.a, if (native) |n| n.x64.optional() else null),
        try nativeName(s.a, if (native) |n| n.x86.optional() else null),
        module,
    }));
    try write(s.io, dir, "build.zig.zon", try std.fmt.allocPrint(s.a, build_zig_zon, .{ fingerprint, builtin.zig_version_string }));
    try s.out.print("{s}\n", .{to});
    return true;
}

/// Runs `zig build` into `.wraith/out`, then makes `dist` what was built and the plugin's other files.
fn build(s: Sdk, folder: []const u8, d: plugins.Definition, debug: bool) !bool {
    const cwd = std.Io.Dir.cwd();
    cwd.access(s.io, try std.fs.path.join(s.a, &.{ folder, "build.zig" }), .{}) catch {
        try s.out.print("{s} has no build.zig, so nothing to build\n", .{folder});
        return true;
    };
    try s.sameZig(folder);
    const out = try std.fs.path.join(s.a, &.{ folder, ".wraith", "out" });
    // Zig cleans nothing out of it
    cwd.deleteTree(s.io, out) catch {};
    try s.out.flush();
    var child = std.process.spawn(s.io, .{
        .argv = &.{ "zig", "build", "--prefix", out, if (debug) "-Doptimize=debug" else "-Doptimize=fast" },
        .cwd = .{ .path = folder },
    }) catch |err| {
        try s.wrong.print("can't run zig: {t}. It has to be on PATH\n", .{err});
        return false;
    };
    const term = child.wait(s.io) catch |err| {
        try s.wrong.print("zig build in {s} failed: {t}\n", .{ folder, err });
        return false;
    };
    if (term != .exited or term.exited != 0) {
        try s.wrong.print("zig build in {s} failed\n", .{folder});
        return false;
    }

    var files: std.ArrayList(lib_files.File) = .empty;
    if (d.plugin.native.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }) |named| {
        const dll = named orelse continue;
        const bin = try std.fs.path.join(s.a, &.{ out, "bin" });
        try files.append(s.a, .{ .path = dll, .data = cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ bin, dll }), s.a, .unlimited) catch |err| {
            try s.wrong.print("{s}: zig build made no {s}, which " ++ plugins.file_name ++ "'s native names: {t}\n", .{ folder, dll, err });
            return false;
        } });
        // Its symbols, for crash reports. `wraith pack` puts them in a zip of their own
        const pdb = try std.fmt.allocPrint(s.a, "{s}.pdb", .{std.mem.cutSuffix(u8, dll, ".dll") orelse dll});
        if (cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ bin, pdb }), s.a, .unlimited)) |data| try files.append(s.a, .{ .path = pdb, .data = data }) else |_| {}
    };
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(s.a, "skry.json");
    for (d.plugin.scripts.slice()) |script| try names.append(s.a, script.slice());
    var dir = try cwd.openDir(s.io, folder, .{ .iterate = true });
    defer dir.close(s.io);
    var it = dir.iterate();
    // Only its own: a folder's `.skry` belongs to something else
    while (try it.next(s.io)) |e| if (e.kind == .file and plugins.isSkry(e.name)) try names.append(s.a, try s.a.dupe(u8, e.name));
    const optional = [_][]const u8{ "README.md", "CHANGELOG.md", "LICENSE" };
    for (names.items) |name| try files.append(s.a, .{ .path = name, .data = dir.readFileAlloc(s.io, name, s.a, .unlimited) catch |err| {
        try s.wrong.print("{s}: can't read {s}: {t}\n", .{ folder, name, err });
        return false;
    } });
    for (optional) |name| try files.append(s.a, .{ .path = name, .data = dir.readFileAlloc(s.io, name, s.a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => continue,
        else => |e| return e,
    } });
    const dist = try std.fs.path.join(s.a, &.{ folder, "dist" });
    lib_files.write(s.a, s.io, dist, files.items) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ dist, err });
        return false;
    };
    try s.out.print("{s}\n", .{dist});
    return true;
}

/// Says if the Zig `folder` builds with isn't the one Wraith was built with, as a plugin's should be.
fn sameZig(s: Sdk, folder: []const u8) !void {
    // In the folder, as some pick a version by the project
    const r = std.process.run(s.a, s.io, .{ .argv = &.{ "zig", "version" }, .cwd = .{ .path = folder } }) catch return;
    const version = std.mem.trim(u8, r.stdout, " \r\n");
    if (r.term != .exited or r.term.exited != 0 or version.len == 0) return;
    if (!std.mem.eql(u8, version, builtin.zig_version_string)) try s.wrong.print("Zig {s} is on PATH, but Wraith {s} was built with Zig {s}\n", .{ version, build_info.version, builtin.zig_version_string });
}

/// This Wraith's SDK, beside its `bin`.
fn installed(s: Sdk) !?[]const u8 {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, s.a)) orelse ".";
    const sdk = try std.fs.path.join(s.a, &.{ std.fs.path.dirname(bin) orelse bin, "sdk" });
    if (isSdk(s.io, sdk)) return sdk;
    try s.wrong.print("Wraith {s} has no SDK in {s}\n", .{ build_info.version, sdk });
    return null;
}

/// `version`'s SDK, downloaded once and checked against its signed release.
fn downloaded(s: Sdk, version: []const u8) !?[]const u8 {
    if (!plugins.isVersion(version)) {
        try s.wrong.print("\"{s}\" isn't a version of Wraith. Use one like 1.2.0\n", .{version});
        return null;
    }
    const roots = try core.Roots.ofUser(s.a);
    const cache = try roots.sdks(s.a);
    const sdk = try std.fs.path.join(s.a, &.{ cache, version });
    if (isSdk(s.io, sdk)) return sdk;

    var why: installing.Why = .{ .a = s.a };
    const source: installing.releases.Source = .{};
    const r = installing.releases.release(s.a, s.io, source, version, &why) catch |err| return s.failed(err, why);
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(s.io, cache) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ cache, err });
        return null;
    };
    try s.out.print("Downloading Wraith {s}'s SDK\n", .{version});
    try s.out.flush();
    const zip = try std.fs.path.join(s.a, &.{ cache, r.sdk.name });
    installing.releases.download(s.a, s.io, source, version, r.sdk, zip, .{}, &why) catch |err| return s.failed(err, why);
    defer cwd.deleteFile(s.io, zip) catch {};
    // Unpacked beside it first, so a stopped one isn't taken for whole
    const partial = try std.fmt.allocPrint(s.a, "{s}.partial", .{sdk});
    cwd.deleteTree(s.io, partial) catch {};
    installing.Install.unzip(s.io, cwd, zip, partial) catch |err| {
        try s.wrong.print("can't unpack {s}: {t}\n", .{ zip, err });
        return null;
    };
    cwd.rename(partial, cwd, sdk, s.io) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ sdk, err });
        return null;
    };
    return sdk;
}

fn failed(s: Sdk, err: installing.Why.Error, why: installing.Why) !?[]const u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    try s.wrong.print("{s}\n", .{why.text});
    return null;
}

fn isSdk(io: std.Io, dir: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "skry" ++ std.fs.path.sep_str ++ "Wraith" ++ std.fs.path.sep_str ++ "skry.json", .{dir}) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A library's name in `native`, without `.dll`, as Zig, or `null`.
fn nativeName(a: std.mem.Allocator, dll: ?[]const u8) ![]const u8 {
    const name = dll orelse return "null";
    return std.fmt.allocPrint(a, "\"{f}\"", .{std.zig.fmtString(std.mem.cutSuffix(u8, name, ".dll") orelse name)});
}

fn write(io: std.Io, dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

/// The package's, for `.wraith` as `.wraith`, the same each time.
const fingerprint = (@as(u64, std.hash.Crc32.hash("wraith")) << 32) | 0x5d4b1a01;

const build_zig_zon =
    \\// Made by `wraith sdk`, each time it runs
    \\.{{
    \\    .name = .wraith,
    \\    .version = "0.0.0",
    \\    .fingerprint = 0x{x},
    \\    .minimum_zig_version = "{s}",
    \\    .paths = .{{""}},
    \\}}
    \\
;

const build_zig =
    \\//! Made by `wraith sdk`, each time it runs. A plugin's `build.zig` calls `addPlugin`, with `const wraith = @import("wraith")`.
    \\
    \\const std = @import("std");
    \\
    \\/// What its code imports.
    \\const modules = [_][]const u8{{ "skry", "skryrt", "skry_rt_zig", "wraith_math", "wraith_ui", "wraith", "{s}" }};
    \\
    \\/// The libraries `plugin.skry`'s `native` names, without `.dll`.
    \\const native: struct {{ x64: ?[]const u8, x86: ?[]const u8 }} = .{{ .x64 = {s}, .x86 = {s} }};
    \\
    \\pub const Options = struct {{
    \\    root_source_file: std.Build.LazyPath,
    \\}};
    \\
    \\/// Each architecture's library, if `native` names one.
    \\pub const Plugin = struct {{ x64: ?*std.Build.Step.Compile, x86: ?*std.Build.Step.Compile }};
    \\
    \\/// Builds and installs a library for each architecture `native` names.
    \\pub fn addPlugin(b: *std.Build, options: Options) Plugin {{
    \\    const sdk = b.dependency("wraith", .{{}});
    \\    const optimize = b.standardOptimizeOption(.{{}});
    \\    return .{{ .x64 = library(b, sdk, options, optimize, native.x64, .x86_64), .x86 = library(b, sdk, options, optimize, native.x86, .x86) }};
    \\}}
    \\
    \\fn library(b: *std.Build, sdk: *std.Build.Dependency, options: Options, optimize: std.builtin.OptimizeMode, name: ?[]const u8, arch: std.Target.Cpu.Arch) ?*std.Build.Step.Compile {{
    \\    const root = b.createModule(.{{ .root_source_file = options.root_source_file, .target = b.resolveTargetQuery(.{{ .cpu_arch = arch, .os_tag = .windows }}), .optimize = optimize }});
    \\    for (modules) |module| root.addImport(module, sdk.module(module));
    \\    const lib = b.addLibrary(.{{ .name = name orelse return null, .linkage = .dynamic, .root_module = root }});
    \\    b.installArtifact(lib);
    \\    return lib;
    \\}}
    \\
    \\pub fn build(b: *std.Build) void {{
    \\    const skry = b.addModule("skry", .{{ .root_source_file = b.path("skry.zig") }});
    \\    const lib_math = b.addModule("lib_math", .{{ .root_source_file = b.path("lib_math.zig") }});
    \\    const skryrt = generated(b, "skryrt", &.{{.{{ .name = "skry", .module = skry }}}});
    \\    _ = generated(b, "skry_rt_zig", &.{{.{{ .name = "api", .module = skryrt }}}});
    \\    const math = generated(b, "wraith_math", &.{{ .{{ .name = "skry", .module = skry }}, .{{ .name = "lib_math", .module = lib_math }} }});
    \\    const ui = generated(b, "wraith_ui", &.{{ .{{ .name = "skry", .module = skry }}, .{{ .name = "wraith_math", .module = math }} }});
    \\    const uses = [_]std.Build.Module.Import{{ .{{ .name = "skry", .module = skry }}, .{{ .name = "skryrt", .module = skryrt }}, .{{ .name = "wraith_math", .module = math }}, .{{ .name = "wraith_ui", .module = ui }} }};
    \\    const wraith = generated(b, "wraith", &uses);
    \\    _ = generated(b, "{s}", &(uses ++ [_]std.Build.Module.Import{{.{{ .name = "wraith", .module = wraith }}}}));
    \\}}
    \\
    \\fn generated(b: *std.Build, name: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {{
    \\    return b.addModule(name, .{{ .root_source_file = b.path(b.fmt("{{s}}.zig", .{{name}})), .imports = imports }});
    \\}}
    \\
;
