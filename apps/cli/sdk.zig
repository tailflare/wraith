//! `wraith sdk`, `build` and `pack`: a plugin's `.wraith`, its `dist` and its `.wrp`.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const lang = @import("skry_lang");
const build_info = @import("build_info");
const core = @import("shared_core");
const installing = @import("shared_install");
const catalog = @import("shared_catalog");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");
const lib_files = @import("lib_files");
const publishing = @import("publish.zig");
const Repo = @import("repo.zig");
const W = @import("wraith").Wraith;

const Sdk = @This();

a: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
wrong: *std.Io.Writer,

/// What plugins are read with.
api: *const Api,

/// Plugins taken from a path by `--fork`.
forks: []const Fork = &.{},

/// A plugin by id, and its folder or `.skb`.
pub const Fork = struct { id: []const u8, path: []const u8 };

/// A plugin depended on, and its folder or `.skb`.
const Dependency = struct { definition: plugins.Definition, from: lang.library.From };

/// The libraries in each SDK's `skb` folder, given to every plugin.
const libraries = [_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Gpu", "Wraith.Ui", "Wraith" };

pub const Doing = enum { sdk, build, pack, publish };

/// Does each plugin in the folder given, or the current one. False if any failed.
pub fn run(sdk: Sdk, args: []const []const u8, doing: Doing) !bool {
    var s = sdk;
    var debug = false;
    var simulate = false;
    var oidc = false;
    var site: []const u8 = publishing.site;
    var repo_path: ?[]const u8 = null;
    var key_path: ?[]const u8 = null;
    var given: ?[]const u8 = null;
    var forks: std.ArrayList(Fork) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (doing == .build and std.mem.eql(u8, arg, "--debug")) {
            debug = true;
        } else if (doing == .publish and std.mem.eql(u8, arg, "--simulate")) {
            simulate = true;
        } else if (doing == .publish and std.mem.eql(u8, arg, "--oidc")) {
            oidc = true;
        } else if (doing == .publish and std.mem.eql(u8, arg, "--site")) {
            i += 1;
            if (i == args.len) return error.Usage;
            site = std.mem.trimEnd(u8, args[i], "/");
        } else if (doing == .publish and (std.mem.eql(u8, arg, "--repo") or std.mem.eql(u8, arg, "--key"))) {
            i += 1;
            if (i == args.len) return error.Usage;
            (if (std.mem.eql(u8, arg, "--repo")) &repo_path else &key_path).* = args[i];
        } else if (std.mem.eql(u8, arg, "--fork")) {
            i += 1;
            if (i == args.len) return error.Usage;
            const eq = std.mem.findScalar(u8, args[i], '=') orelse return error.Usage;
            try forks.append(s.a, .{ .id = args[i][0..eq], .path = args[i][eq + 1 ..] });
        } else if (given == null) given = arg else return error.Usage;
    }
    s.forks = forks.items;
    if (key_path != null and repo_path == null) return error.Usage;
    var repo: ?Repo.Folder = if (repo_path) |path| try Repo.Folder.open(s, path, key_path) orelse return false else null;
    var uploading: ?publishing.Uploads = if (doing == .publish and repo == null) try publishing.Uploads.init(s, site, if (simulate) .simulate else if (oidc) .oidc else .signed_in) orelse return false else null;
    defer if (uploading) |*u| u.deinit();
    const folder = std.Io.Dir.cwd().realPathFileAlloc(s.io, given orelse ".", s.a) catch |err| {
        try s.wrong.print("{s} can't be read: {t}\n", .{ given orelse ".", err });
        return false;
    };
    const found = try s.projectsIn(folder);
    if (found.len == 0) {
        try s.wrong.print("{s} has no " ++ plugins.file_name ++ ", nor any folder in it\n", .{folder});
        return false;
    }
    var good = true;
    for (found) |f| switch (f.read) {
        .ok => |d| {
            if (doing == .publish and !plugins.isPublic(d.id)) {
                try s.wrong.print("{s}: {s} is only for this PC. Set its id in " ++ plugins.file_name ++ " to one with your name on wraith.io, like example.tools\n", .{ f.folder, d.id });
                good = false;
                continue;
            }
            const done = try s.generate(f.folder, d) and switch (doing) {
                .sdk => true,
                .build => try s.build(f.folder, d, debug),
                .pack => try s.pack(f.folder, d, "") != null,
                // Asked first, so one the site has or won't take isn't built
                .publish => if (repo) |*r| try s.publishTo(r, f.folder, d) else switch (try uploading.?.check(.{ .id = d.id, .version = d.version, .apiLevel = W.api_level })) {
                    .refused => false,
                    .already => true,
                    .new => if (try s.pack(f.folder, d, "")) |p| try uploading.?.upload(p) else false,
                },
            };
            if (!done) good = false;
        },
        .bad => |p| {
            try s.wrong.print("{s}: {f}\n", .{ f.folder, p });
            good = false;
        },
    };
    if (uploading) |*u| try u.finish();
    return good;
}

/// Packs it into `repo`, unless it has this version.
fn publishTo(s: Sdk, repo: *Repo.Folder, folder: []const u8, d: plugins.Definition) !bool {
    if (repo.has(d.id, d.version)) {
        try s.out.print("{s} {s} is already published\n", .{ d.id, d.version });
        return true;
    }
    const p = try s.pack(folder, d, repo.path) orelse return false;
    return repo.add(p);
}

/// Writes `.wraith` in `folder`, plugin `d`'s: its `.skb` and its `deps`, and what its build needs.
pub fn generate(s: Sdk, folder: []const u8, d: plugins.Definition) !bool {
    const version = d.plugin.wraith.slice();
    const sdk = (if (version.len == 0 or std.mem.eql(u8, version, build_info.version)) try s.installed() else try s.downloaded(version)) orelse return false;

    const to = try std.fs.path.join(s.a, &.{ folder, ".wraith" });
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.createDirPathOpen(s.io, to, .{}) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ to, err });
        return false;
    };
    defer dir.close(s.io);
    // Made, so nobody commits it
    try write(s.io, dir, ".gitignore", "*\n");

    var given: std.ArrayList(lang.library.Given) = .empty;
    for (libraries) |name| try given.append(s.a, .{ .name = name, .from = .{ .skb = try std.fs.path.join(s.a, &.{ sdk, "skb", try std.fmt.allocPrint(s.a, "{s}.skb", .{name}) }) } });
    const sdk_count = given.items.len;
    var known: std.ArrayList(plugins.Definition) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    if (!try s.depend(folder, d, &given, &known, &seen)) return false;
    if (!try s.checkFeatures(folder, d, known.items)) return false;
    try given.append(s.a, try s.library(.{ .definition = d, .from = .{ .folder = folder } }, known.items));

    const built_with = buildOf(s.io, folder);
    const zig = built_with == .zig;
    const rust = built_with == .cargo;
    const cs = built_with == .dotnet;
    const native = built_with == .zig or built_with == .cmake;
    // Each library's outputs at once, each in its folder
    var made: std.ArrayList(Made) = .empty;
    try made.append(s.a, .{ .root = d.name, .path = skb_folder, .as = .skb });
    if (zig) try made.append(s.a, .{ .root = null, .path = "zig/skry.zig", .as = .{ .zig = .{ .skry = true } } });
    if (native) try made.append(s.a, .{ .root = null, .path = "include/skry.hpp", .as = .{ .cpp = .{ .skry = true } } });
    if (rust) try made.append(s.a, .{ .root = null, .path = "rust/skry/lib.rs", .as = .{ .rust = .{ .skry = true } } });
    if (cs) try made.append(s.a, .{ .root = null, .path = "cs/Skry.cs", .as = .{ .cs = .{ .skry = true } } });
    var modules: std.ArrayList(u8) = .empty;
    for (given.items, 0..) |g, i| {
        const name = try lang.library.fileName(s.a, g.name);
        if (zig) try made.append(s.a, .{ .root = g.name, .path = try std.fmt.allocPrint(s.a, "zig/{s}.zig", .{name}), .as = .{ .zig = .{ .types = if (std.mem.eql(u8, g.name, "Wraith.Math")) &.{.{ .name = "Wraith.Math", .is = "lib_math" }} else &.{} } } });
        if (rust) try made.append(s.a, .{ .root = g.name, .path = try std.fmt.allocPrint(s.a, "rust/{s}/lib.rs", .{name}), .as = .{ .rust = .{} } });
        if (cs) try made.append(s.a, .{ .root = g.name, .path = try std.fmt.allocPrint(s.a, "cs/{s}.cs", .{name}), .as = .{ .cs = .{} } });
        if (native) {
            try made.append(s.a, .{ .root = g.name, .path = try std.fmt.allocPrint(s.a, "include/{s}.h", .{name}), .as = .{ .c = .{} } });
            try made.append(s.a, .{ .root = g.name, .path = try std.fmt.allocPrint(s.a, "include/{s}.hpp", .{name}), .as = .{ .cpp = .{} } });
        }
        // Each plugin's, those it depends on first
        if (i >= sdk_count) try modules.print(s.a, "{s}\"{s}\"", .{ if (modules.items.len > 0) ", " else "", name });
    }
    if (!try s.writeAll(dir, given.items, made.items)) return false;

    if (zig and !try s.zigFiles(sdk, dir, d, modules.items)) return false;
    if (rust and !try s.rustFiles(sdk, dir, given.items)) return false;
    if (cs) for ([_][]const u8{ "cs/skry_rt.cs", "cs/Wraith.props", "cs/wraith_sdk/Sdk.cs" }) |x| if (!try s.copy(sdk, dir, x, x)) return false;
    if (native) for ([_][2][]const u8{
        .{ "cpp/skry_rt.hpp", "include/skry_rt.hpp" },
        .{ "c/wraith_sdk.h", "include/wraith_sdk.h" },
        .{ "c/wraith_sdk.c", "src/wraith_sdk.c" },
        .{ "c/wraith_windows.h", "src/wraith_windows.h" },
        .{ "cpp/wraith_sdk_new.cpp", "src/wraith_sdk_new.cpp" },
    }) |x| if (!try s.copy(sdk, dir, x[0], x[1])) return false;
    for (try plugins.languagesIn(s.a, d.plugin)) |language| if (!try s.scriptTypes(language, folder, to, d.name, given.items)) return false;
    if (built_with == .cmake) {
        if (!try s.copy(sdk, dir, "native/wraith.cmake", "cmake/wraith.cmake")) return false;
        const n = d.plugin.native.get();
        try write(s.io, dir, "cmake/project.cmake", try std.fmt.allocPrint(s.a, project_cmake, .{
            try cmakeName(s.a, if (n) |x| x.x64.optional() else null),
            try cmakeName(s.a, if (n) |x| x.x86.optional() else null),
        }));
    }
    try s.out.print("{s}\n", .{to});
    return true;
}

/// `.wraith/lua` or `.wraith/js`: each library's types for editors, by the language's tool from the `.skb`.
fn scriptTypes(s: Sdk, language: []const u8, folder: []const u8, to: []const u8, name: []const u8, given: []const lang.library.Given) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(s.a, &.{ try s.scriptTool(language), "--out", try std.fs.path.join(s.a, &.{ to, language }) });
    for (given) |g| {
        const file = try std.fmt.allocPrint(s.a, "{s}.skb", .{g.name});
        const path = if (std.mem.eql(u8, g.name, name)) try std.fs.path.join(s.a, &.{ to, skb_folder, file }) else try std.fs.path.join(s.a, &.{ to, skb_folder, "deps", file });
        try argv.appendSlice(s.a, &.{ "--library", try std.fmt.allocPrint(s.a, "{s}={s}", .{ g.name, path }) });
    }
    return s.runIn(folder, argv.items);
}

/// The tool installed with the plugin that runs `language`, like `wraith-lua-sdk.exe`.
fn scriptTool(s: Sdk, language: []const u8) ![]const u8 {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, s.a)) orelse ".";
    return std.fs.path.join(s.a, &.{ bin, "plugins", language, try std.fmt.allocPrint(s.a, "wraith-{s}-sdk.exe", .{language}) });
}

/// Compiles each of the plugin's own files in `language`.
fn scriptCheck(s: Sdk, language: []const u8, folder: []const u8, d: plugins.Definition) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(s.a, &.{ try s.scriptTool(language), "check" });
    for (try s.scriptFiles(language, folder, d)) |f| try argv.append(s.a, f.from);
    return s.runIn(folder, argv.items);
}

/// A file in the plugin, and where it's read from, in the project's folder.
const ScriptFile = struct { path: []const u8, from: []const u8 };

/// Each file in `language`, as any can be imported: what its build made, then the project's, but for its `wrs`.
fn scriptFiles(s: Sdk, language: []const u8, folder: []const u8, d: plugins.Definition) ![]const ScriptFile {
    const extension = try std.fmt.allocPrint(s.a, ".{s}", .{language});
    var names: std.ArrayList([]const u8) = .empty;
    for (d.plugin.wrs.slice()) |script| try names.append(s.a, script.slice());
    var files: std.ArrayList(ScriptFile) = .empty;
    for ([_][]const u8{ ".wraith/out/", "" }) |place| {
        const first = names.items.len;
        var dir = std.Io.Dir.cwd().openDir(s.io, try std.fs.path.join(s.a, &.{ folder, place }), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer dir.close(s.io);
        try s.filesIn(dir, "", extension, &names);
        for (names.items[first..]) |name| try files.append(s.a, .{ .path = name, .from = try std.mem.concat(s.a, u8, &.{ place, name }) });
    }
    return files.items;
}

/// What a project's built with, by the file it has. Null if it isn't built.
pub const Build = enum { zig, cmake, cargo, dotnet, typescript };

pub fn buildOf(io: std.Io, folder: []const u8) ?Build {
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    if (dir.access(io, "build.zig", .{})) |_| return .zig else |_| {}
    if (dir.access(io, "CMakeLists.txt", .{})) |_| return .cmake else |_| {}
    if (dir.access(io, "Cargo.toml", .{})) |_| return .cargo else |_| {}
    var it = dir.iterate();
    while (it.next(io) catch null) |e| if (e.kind == .file and std.ascii.endsWithIgnoreCase(e.name, ".csproj")) return .dotnet;
    if (dir.access(io, "tsconfig.json", .{})) |_| return .typescript else |_| {}
    return null;
}

/// One output of a library, or of Skry's own types if `root` is null.
const Made = struct { root: ?[]const u8, path: []const u8, as: lang.As };

/// Writes each of `made` in `dir`, each library's at once.
fn writeAll(s: Sdk, dir: std.Io.Dir, given: []const lang.library.Given, all: []const Made) !bool {
    var done: std.ArrayList(bool) = .empty;
    try done.appendNTimes(s.a, false, all.len);
    for (all, 0..) |m, i| {
        if (done.items[i]) continue;
        var outputs: std.ArrayList(lang.Output) = .empty;
        for (all[i..], i..) |other, j| if (sameRoot(m.root, other.root)) {
            try outputs.append(s.a, .{ .path = other.path, .as = other.as });
            done.items[j] = true;
        };
        if (std.fs.path.dirname(m.path)) |sub| try dir.createDirPath(s.io, sub);
        for (outputs.items) |o| if (std.fs.path.dirname(o.path)) |sub| try dir.createDirPath(s.io, sub);
        var problems: std.ArrayList(lang.Problem) = .empty;
        const root: ?lang.library.Root = if (m.root) |name| .{ .given = name } else null;
        lang.run(s.a, s.io, .{ .root = root, .libraries = given, .outputs = outputs.items, .dir = dir }, &problems) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (problems.items.len == 0) try s.wrong.print("can't write {s}: {t}\n", .{ m.path, err });
                for (problems.items) |p| if (p.path) |file|
                    try s.wrong.print("{s}:{d}:{d}: {s}\n", .{ file, p.line, p.column, p.message })
                else
                    try s.wrong.print("{s}\n", .{p.message});
                return false;
            },
        };
    }
    return true;
}

fn sameRoot(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// `.wraith/zig`'s files besides the generated ones: the SDK's, and what's written for the project.
fn zigFiles(s: Sdk, sdk: []const u8, dir: std.Io.Dir, d: plugins.Definition, modules: []const u8) !bool {
    for ([_][]const u8{ "lib_math.zig", "skry_rt_zig.zig", "build.zig" }) |name| if (!try s.copy(sdk, dir, try std.fmt.allocPrint(s.a, "zig/{s}", .{name}), try std.fmt.allocPrint(s.a, "zig/{s}", .{name}))) return false;
    var zig = try dir.createDirPathOpen(s.io, "zig", .{});
    defer zig.close(s.io);
    if (!try s.copyFolder(sdk, zig, "wraith_sdk")) return false;
    const native = d.plugin.native.get();
    try write(s.io, zig, "project.zig", try std.fmt.allocPrint(s.a, project_zig, .{
        modules,
        try nativeName(s.a, if (native) |n| n.x64.optional() else null),
        try nativeName(s.a, if (native) |n| n.x86.optional() else null),
    }));
    try write(s.io, zig, "build.zig.zon", try std.fmt.allocPrint(s.a, build_zig_zon, .{ fingerprint, builtin.zig_version_string }));
    return true;
}

/// `.wraith/rust`'s manifests, each crate depending on Skry's and those before it, and the SDK's `wraith_sdk`.
fn rustFiles(s: Sdk, sdk: []const u8, dir: std.Io.Dir, given: []const lang.library.Given) !bool {
    var deps: std.ArrayList(u8) = .empty;
    try write(s.io, dir, "rust/skry/Cargo.toml", try std.fmt.allocPrint(s.a, cargo_toml, .{ "skry", "" }));
    try deps.appendSlice(s.a, "skry = { path = \"../skry\" }\n");
    for (given) |g| {
        const name = try lang.library.fileName(s.a, g.name);
        try write(s.io, dir, try std.fmt.allocPrint(s.a, "rust/{s}/Cargo.toml", .{name}), try std.fmt.allocPrint(s.a, cargo_toml, .{ name, deps.items }));
        try deps.print(s.a, "{s} = {{ path = \"../{s}\" }}\n", .{ name, name });
    }
    for ([_][]const u8{ "Cargo.toml", "src/lib.rs" }) |file_| {
        const path = try std.fmt.allocPrint(s.a, "rust/wraith_sdk/{s}", .{file_});
        if (!try s.copy(sdk, dir, path, path)) return false;
    }
    return true;
}

/// The SDK's `from` into `to` in `dir`. Says what's wrong if it can't.
fn copy(s: Sdk, sdk: []const u8, dir: std.Io.Dir, from: []const u8, to: []const u8) !bool {
    const data = std.Io.Dir.cwd().readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ sdk, from }), s.a, .unlimited) catch |err| {
        try s.wrong.print("{s} has no {s}: {t}\n", .{ sdk, from, err });
        return false;
    };
    if (std.fs.path.dirname(to)) |sub| try dir.createDirPath(s.io, sub);
    try write(s.io, dir, to, data);
    return true;
}

/// The plugins in `folder`: itself, each folder in it, or each in those.
pub fn projectsIn(s: Sdk, folder: []const u8) ![]const plugins.Found {
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(s.a, s.api, s.io, folder, false, &found);
    if (found.items.len > 0) return found.items;
    var dir = std.Io.Dir.cwd().openDir(s.io, folder, .{ .iterate = true }) catch return found.items;
    defer dir.close(s.io);
    var it = dir.iterate();
    while (try it.next(s.io)) |e| if (e.kind == .directory and e.name[0] != '.') try plugins.scan(s.a, s.api, s.io, try std.fs.path.join(s.a, &.{ folder, e.name }), false, &found);
    return found.items;
}

/// Plugin `dep`'s library. A folder uses the SDK's and those in `known`.
fn library(s: Sdk, dep: Dependency, known: []const plugins.Definition) !lang.library.Given {
    const d = dep.definition;
    if (dep.from != .folder) return .{ .name = d.name, .from = dep.from };
    var uses: std.ArrayList([]const u8) = .empty;
    try uses.appendSlice(s.a, &libraries);
    const sources = try s.sourcesIn(dep.from.folder);
    for (d.depends) |x| for (known) |k| if (std.mem.eql(u8, k.id, x.id.slice()) and isUsed(sources, k)) try uses.append(s.a, k.name);
    return .{ .name = d.name, .from = dep.from, .uses = uses.items };
}

/// Whether Skry with these files is checked with `k`'s, as the host has it. One with games has to be named.
fn isUsed(sources: []const []const u8, k: plugins.Definition) bool {
    if (k.games.len == 0) return true;
    for (sources) |source| if (plugins.names(source, k.name)) return true;
    return false;
}

/// The text of the Skry in `folder`.
fn sourcesIn(s: Sdk, folder: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(s.io, folder, .{ .iterate = true });
    defer dir.close(s.io);
    var paths: std.ArrayList([]const u8) = .empty;
    try s.skryIn(dir, "", &paths);
    for (paths.items) |*path| path.* = try dir.readFileAlloc(s.io, path.*, s.a, .unlimited);
    return paths.items;
}

/// Adds what `d` depends on to `given` and `known`, dependencies first.
fn depend(s: Sdk, project: []const u8, d: plugins.Definition, given: *std.ArrayList(lang.library.Given), known: *std.ArrayList(plugins.Definition), seen: *std.ArrayList([]const u8)) !bool {
    for (d.depends) |x| {
        const id = x.id.slice();
        const was_seen = for (seen.items) |was| {
            if (std.mem.eql(u8, was, id)) break true;
        } else false;
        if (was_seen) {
            if (isKnown(known.items, id)) continue;
            try s.wrong.print("{s} depends on itself, through what it depends on\n", .{id});
            return false;
        }
        try seen.append(s.a, id);
        const found = try s.find(project, id, x.min.optional()) orelse return false;
        if (!try s.depend(project, found.definition, given, known, seen)) return false;
        try given.append(s.a, try s.library(found, known.items));
        try known.append(s.a, found.definition);
        try s.out.print("{s} {s} from {s}\n", .{ found.definition.name, found.definition.version, switch (found.from) {
            .folder, .skb => |path| path,
            .unit => unreachable,
        } });
    }
    return true;
}

/// Whether each feature `d` lists is declared by Wraith, a built-in or one of `deps`.
fn checkFeatures(s: Sdk, project: []const u8, d: plugins.Definition, deps: []const plugins.Definition) !bool {
    var known: std.ArrayList(plugins.Definition) = .empty;
    try known.append(s.a, plugins.wraith(build_info.version));
    for (try s.projectsIn(try s.builtins())) |f| if (f.read == .ok) try known.append(s.a, f.read.ok);
    try known.appendSlice(s.a, deps);
    var names: std.ArrayList([]const u8) = .empty;
    for ([_]@TypeOf(d.plugin.features){ d.plugin.features, d.plugin.without }) |list| for (list.slice()) |name| try names.append(s.a, name.slice());
    for (d.games) |g| for (g.tags) |t| {
        try names.appendSlice(s.a, t.features);
        try names.appendSlice(s.a, t.without);
    };
    var good = true;
    for (names.items) |name| {
        // The longest id it starts with, as a feature of wraith.unity's isn't Wraith's
        var owner: ?plugins.Definition = null;
        for (known.items) |k| if (plugins.featureIn(k.id, name) != null and (owner == null or k.id.len > owner.?.id.len)) {
            owner = k;
        };
        const k = owner orelse continue;
        const feature = plugins.featureIn(k.id, name).?;
        if (std.mem.eql(u8, k.id, "wraith") and isOther(k, feature)) continue;
        for (k.plugin.declares.slice()) |f| {
            if (std.mem.eql(u8, f.id.slice(), feature)) break;
        } else {
            try s.wrong.print("{s}: {s} doesn't declare {s}\n", .{ project, k.id, feature });
            good = false;
        }
    }
    return good;
}

/// Whether `feature`, in what's Wraith's by its name, is of a plugin that isn't here, like `unity.console`.
fn isOther(all: plugins.Definition, feature: []const u8) bool {
    const first = feature[0 .. std.mem.findScalar(u8, feature, '.') orelse return false];
    for (all.plugin.declares.slice()) |f| if (std.mem.eql(u8, f.id.slice(), first)) return false;
    return true;
}

/// Where the plugins that come with Wraith are.
fn builtins(s: Sdk) ![]const u8 {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, s.a)) orelse ".";
    return std.fs.path.join(s.a, &.{ bin, "plugins" });
}

fn isKnown(known: []const plugins.Definition, id: []const u8) bool {
    for (known) |k| if (std.mem.eql(u8, k.id, id)) return true;
    return false;
}

/// Plugin `id`, new enough: its fork, the repo, built-ins, then the catalog.
fn find(s: Sdk, project: []const u8, id: []const u8, min: ?[]const u8) !?Dependency {
    for (s.forks) |f| if (std.mem.eql(u8, f.id, id)) return s.forked(f.path);
    var older: ?[]const u8 = null;
    var at: []const u8 = project;
    while (std.fs.path.dirname(at)) |up| : (at = up) {
        std.Io.Dir.cwd().access(s.io, try std.fs.path.join(s.a, &.{ up, ".git" }), .{}) catch continue;
        if (try s.newEnough(up, id, min, &older)) |f| return .{ .definition = f.read.ok, .from = .{ .folder = f.folder } };
        break;
    }
    if (try s.newEnough(try s.builtins(), id, min, &older)) |f| return .{ .definition = f.read.ok, .from = try s.built(f.folder, f.read.ok) };
    return s.download(project, id, min, older);
}

/// The first plugin `id` in `place` at `min` or newer. `older` gets an older one.
fn newEnough(s: Sdk, place: []const u8, id: []const u8, min: ?[]const u8, older: *?[]const u8) !?plugins.Found {
    for (try s.projectsIn(place)) |f| switch (f.read) {
        .ok => |d| if (std.mem.eql(u8, d.id, id)) {
            if (min == null or std.mem.eql(u8, d.version, "0.0.0") or !plugins.older(d.version, min.?)) return f;
            older.* = d.version;
        },
        .bad => {},
    };
    return null;
}

/// A `--fork`: a folder to check, or a `.skb` with its plugin beside it.
fn forked(s: Sdk, path: []const u8) !?Dependency {
    const is_skb = std.mem.endsWith(u8, path, ".skb");
    const folder = if (is_skb) std.fs.path.dirname(path) orelse "." else path;
    const read = try plugins.read(s.a, s.a, s.api, s.io, folder) orelse {
        try s.wrong.print("--fork {s} has no " ++ plugins.file_name ++ "\n", .{folder});
        return null;
    };
    return switch (read) {
        .ok => |d| .{ .definition = d, .from = if (is_skb) .{ .skb = path } else .{ .folder = path } },
        .bad => |p| {
            try s.wrong.print("{s}: {f}\n", .{ folder, p });
            return null;
        },
    };
}

/// An installed plugin's `.skb`, or its folder if it has none.
fn built(s: Sdk, folder: []const u8, d: plugins.Definition) !lang.library.From {
    const path = try std.fs.path.join(s.a, &.{ folder, try std.fmt.allocPrint(s.a, "{s}.skb", .{d.name}) });
    std.Io.Dir.cwd().access(s.io, path, .{}) catch return .{ .folder = folder };
    return .{ .skb = path };
}

/// Plugin `id`'s newest release in the catalog, downloaded once to the cache.
fn download(s: Sdk, project: []const u8, id: []const u8, min: ?[]const u8, older: ?[]const u8) !?Dependency {
    const roots = try core.Roots.ofUser(s.a);
    var why: installing.Why = .{ .a = s.a };
    const c = catalog.get(s.a, s.api, s.io, .{}, try roots.catalog(s.a), &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("{s} depends on {s}, which isn't in the repo or beside wraith.exe, and the catalog can't be read: {s}\n", .{ project, id, why.text });
        return null;
    };
    const p = plugins.Index.find(&c.plugins, id) orelse {
        if (older) |v| try s.wrong.print("{s} needs {s} {s} or newer, but only found {s}\n", .{ project, id, min.?, v }) else try s.wrong.print("{s} depends on {s}, but it isn't in the repo, beside wraith.exe or in the catalog\n", .{ project, id });
        return null;
    };
    const r = plugins.Index.pick(p, null) orelse {
        try s.wrong.print("{s} depends on {s}, which has no release for this Wraith\n", .{ project, id });
        return null;
    };
    const version = r.manifest.plugin.version.slice();
    if (min != null and plugins.older(version, min.?)) {
        try s.wrong.print("{s} needs {s} {s} or newer, and the catalog's newest is {s}\n", .{ project, id, min.?, version });
        return null;
    }
    const folder = try std.fs.path.join(s.a, &.{ try roots.dependencies(s.a), version });
    const at = try std.fs.path.join(s.a, &.{ folder, id });
    const saved = if (try plugins.read(s.a, s.a, s.api, s.io, at)) |read| switch (read) {
        .ok => |d| if (std.mem.eql(u8, d.version, version)) d else null,
        .bad => null,
    } else null;
    const d = saved orelse got: {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(s.io, folder) catch |err| {
            try s.wrong.print("can't make {s}: {t}\n", .{ folder, err });
            return null;
        };
        const to = try std.fs.path.join(s.a, &.{ folder, try std.fmt.allocPrint(s.a, "{s}.wrp", .{id}) });
        defer cwd.deleteFile(s.io, to) catch {};
        try s.out.print("downloading {s} {s}\n", .{ id, version });
        installing.fetch.download(s.a, s.io, r.file.slice(), r.size, r.sha256.slice(), to, .{}, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try s.wrong.print("{s}\n", .{why.text});
            return null;
        };
        var text: []const u8 = "";
        const package = plugins.Package.read(s.a, s.api, s.io, to, &text) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try s.wrong.print("{s}\n", .{text});
            return null;
        };
        if (!std.mem.eql(u8, package.definition.id, id) or !std.mem.eql(u8, package.definition.version, version)) {
            try s.wrong.print("{s}'s package is {s} {s}, not {s} {s}\n", .{ r.file.slice(), package.definition.id, package.definition.version, id, version });
            return null;
        }
        package.install(s.a, s.io, folder, &text) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try s.wrong.print("{s}\n", .{text});
            return null;
        };
        break :got package.definition;
    };
    const from = try s.built(at, d);
    if (from != .skb) {
        try s.wrong.print("{s} {s} has no {s}.skb, so it can't be built against\n", .{ id, version, d.name });
        return null;
    }
    return .{ .definition = d, .from = from };
}

/// Runs its build into `.wraith/out`, then makes `dist` what was built and the plugin's other files.
fn build(s: Sdk, folder: []const u8, d: plugins.Definition, debug: bool) !bool {
    const cwd = std.Io.Dir.cwd();
    const languages = try plugins.languagesIn(s.a, d.plugin);
    const built_with = buildOf(s.io, folder);
    if (built_with == null and languages.len == 0) {
        try s.out.print("{s} has no build.zig, CMakeLists.txt, Cargo.toml, .csproj or tsconfig.json\n", .{folder});
        return true;
    }
    const out = try std.fs.path.join(s.a, &.{ folder, ".wraith", "out" });
    // Neither cleans anything out of it
    cwd.deleteTree(s.io, out) catch {};
    try s.out.flush();
    if (built_with) |with| {
        const ran = switch (with) {
            .zig => try s.zigBuild(folder, out, debug),
            .cmake => try s.cmakeBuild(folder, out, d, debug),
            .cargo => try s.cargoBuild(folder, out, d, debug),
            .dotnet => try s.dotnetBuild(folder, out, d, debug),
            .typescript => try s.typescriptBuild(folder, out),
        };
        if (!ran) return false;
    }
    for (languages) |language| if (!try s.scriptCheck(language, folder, d)) return false;

    var files: std.ArrayList(lib_files.File) = .empty;
    if (d.plugin.native.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }) |named| {
        const dll = named orelse continue;
        const bin = try std.fs.path.join(s.a, &.{ out, "bin" });
        try files.append(s.a, .{ .path = dll, .data = cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ bin, dll }), s.a, .unlimited) catch |err| {
            try s.wrong.print("{s}: {?t} didn't make {s}, named in " ++ plugins.file_name ++ ": {t}\n", .{ folder, built_with, dll, err });
            return false;
        } });
        // Its symbols, for crash reports. `wraith pack` puts them in `extra/`
        const pdb = try std.fmt.allocPrint(s.a, "{s}.pdb", .{std.mem.cutSuffix(u8, dll, ".dll") orelse dll});
        if (cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ bin, pdb }), s.a, .unlimited)) |data| try files.append(s.a, .{ .path = pdb, .data = data }) else |_| {}
    };
    // A .NET assembly's dependencies go next to it
    if (d.plugin.dotnet.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }, [_][]const u8{ "x64", "x86" }) |named, arch| {
        const dll = named orelse continue;
        const built_in = try std.fs.path.join(s.a, &.{ out, "dotnet", arch });
        const made = lib_files.read(s.a, s.io, built_in) catch |err| {
            try s.wrong.print("can't read {s}: {t}\n", .{ built_in, err });
            return false;
        };
        const at = std.fs.path.dirname(dll) orelse "";
        for (made) |f| try files.append(s.a, .{ .path = if (at.len > 0) try std.fmt.allocPrint(s.a, "{s}/{s}", .{ at, f.path }) else f.path, .data = f.data });
    };
    if (!try s.others(folder, d, &files)) return false;
    const dist = try std.fs.path.join(s.a, &.{ folder, "dist" });
    lib_files.write(s.a, s.io, dist, files.items) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ dist, err });
        return false;
    };
    try s.out.print("{s}\n", .{dist});
    return true;
}

/// `zig build` into `out`.
fn zigBuild(s: Sdk, folder: []const u8, out: []const u8, debug: bool) !bool {
    try s.sameZig(folder);
    return s.runIn(folder, &.{ "zig", "build", "--prefix", out, if (debug) "-Doptimize=debug" else "-Doptimize=fast" });
}

/// The project's own TypeScript into `out`, installed first if it hasn't been.
fn typescriptBuild(s: Sdk, folder: []const u8, out: []const u8) !bool {
    const tsc = "node_modules/typescript/bin/tsc";
    if (std.Io.Dir.cwd().access(s.io, try std.fs.path.join(s.a, &.{ folder, tsc }), .{})) |_| {} else |_| {
        if (!try s.runIn(folder, &.{ "npm", "install", "--no-audit", "--no-fund" })) return false;
    }
    return s.runIn(folder, &.{ "node", tsc, "-p", ".", "--outDir", out });
}

/// CMake for each architecture `native` names, each in its own folder in `.wraith/build`, into `out`.
fn cmakeBuild(s: Sdk, folder: []const u8, out: []const u8, d: plugins.Definition, debug: bool) !bool {
    const cmake = try s.cmakePath() orelse return false;
    const n = d.plugin.native.get() orelse return true;
    for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }, [_][]const u8{ "x64", "Win32" }) |named, platform| {
        if (named == null) continue;
        const at = try std.fs.path.join(s.a, &.{ folder, ".wraith", "build", platform });
        if (!try s.runIn(folder, &.{ cmake, "-S", folder, "-B", at, "-A", platform, try std.fmt.allocPrint(s.a, "-DWRAITH_OUT={s}", .{out}) })) return false;
        if (!try s.runIn(folder, &.{ cmake, "--build", at, "--config", if (debug) "Debug" else "Release" })) return false;
    }
    return true;
}

/// Cargo for each architecture `native` names, into `.wraith/build/cargo`, then the library it made into `out`.
fn cargoBuild(s: Sdk, folder: []const u8, out: []const u8, d: plugins.Definition, debug: bool) !bool {
    const n = d.plugin.native.get() orelse return true;
    const target_dir = try std.fs.path.join(s.a, &.{ folder, ".wraith", "build", "cargo" });
    const bin = try std.fs.path.join(s.a, &.{ out, "bin" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(s.io, bin);
    for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }, [_][]const u8{ "x86_64-pc-windows-msvc", "i686-pc-windows-msvc" }) |named, triple| {
        const dll = named orelse continue;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(s.a, &.{ "cargo", "build", "--lib", "--message-format=json-render-diagnostics", "--target", triple, "--target-dir", target_dir });
        if (!debug) try argv.append(s.a, "--release");
        try s.out.flush();
        // Its messages read as JSON, its diagnostics shown as they come
        var child = std.process.spawn(s.io, .{ .argv = argv.items, .cwd = .{ .path = folder }, .stdout = .pipe }) catch |err| {
            try s.wrong.print("can't run cargo: {t}. It has to be on PATH\n", .{err});
            return false;
        };
        var buffer: [4096]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(s.io, &buffer);
        const messages = reader.interface.allocRemaining(s.a, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        const term = child.wait(s.io) catch |err| {
            try s.wrong.print("cargo in {s} failed: {t}\n", .{ folder, err });
            return false;
        };
        if (term != .exited or term.exited != 0) {
            try s.wrong.print("cargo in {s} failed. A target that's missing is added with rustup target add {s}\n", .{ folder, triple });
            return false;
        }
        const made = try cdylibOf(s.a, messages) orelse {
            try s.wrong.print("{s}: cargo made no library. Cargo.toml's [lib] needs crate-type = [\"cdylib\"]\n", .{folder});
            return false;
        };
        try cwd.copyFile(made, cwd, try std.fs.path.join(s.a, &.{ bin, dll }), s.io, .{});
        // Its symbols, for crash reports
        const pdb = try std.fmt.allocPrint(s.a, "{s}.pdb", .{std.mem.cutSuffix(u8, made, ".dll") orelse made});
        const pdb_to = try std.fmt.allocPrint(s.a, "{s}.pdb", .{std.mem.cutSuffix(u8, dll, ".dll") orelse dll});
        cwd.copyFile(pdb, cwd, try std.fs.path.join(s.a, &.{ bin, pdb_to }), s.io, .{}) catch {};
    }
    return true;
}

/// NativeAOT for each arch `native` names, and `dotnet build` for each `dotnet` names.
fn dotnetBuild(s: Sdk, folder: []const u8, out: []const u8, d: plugins.Definition, debug: bool) !bool {
    const cwd = std.Io.Dir.cwd();
    const bin = try std.fs.path.join(s.a, &.{ out, "bin" });
    try cwd.createDirPath(s.io, bin);
    const config = if (debug) "Debug" else "Release";
    const archs = [_][]const u8{ "x64", "x86" };
    if (d.plugin.native.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }, archs) |named, arch| {
        const dll = named orelse continue;
        const name = std.fs.path.stem(dll);
        const to = try std.fs.path.join(s.a, &.{ folder, ".wraith", "build", "dotnet", "native", arch });
        if (!try s.dotnet(folder, &.{ "publish", "-r", try std.fmt.allocPrint(s.a, "win-{s}", .{arch}), "-p:PublishAot=true" }, arch, name, config, to)) return false;
        try cwd.copyFile(try std.fmt.allocPrint(s.a, "{s}/{s}.dll", .{ to, name }), cwd, try std.fs.path.join(s.a, &.{ bin, dll }), s.io, .{});
        // Its symbols, for crash reports
        cwd.copyFile(try std.fmt.allocPrint(s.a, "{s}/{s}.pdb", .{ to, name }), cwd, try std.fs.path.join(s.a, &.{ bin, try std.fmt.allocPrint(s.a, "{s}.pdb", .{name}) }), s.io, .{}) catch {};
    };
    if (d.plugin.dotnet.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }, archs) |named, arch| {
        const dll = named orelse continue;
        const to = try std.fs.path.join(s.a, &.{ out, "dotnet", arch });
        if (!try s.dotnet(folder, &.{ "build", try std.fmt.allocPrint(s.a, "-p:PlatformTarget={s}", .{arch}) }, arch, std.fs.path.stem(dll), config, to)) return false;
    };
    return true;
}

/// Runs dotnet `verb` for `arch` into `to`, with its own artifacts folder.
fn dotnet(s: Sdk, folder: []const u8, verb: []const []const u8, arch: []const u8, name: []const u8, config: []const u8, to: []const u8) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(s.a, "dotnet");
    try argv.appendSlice(s.a, verb);
    const artifacts = try std.fs.path.join(s.a, &.{ folder, ".wraith", "build", "dotnet", verb[0], arch });
    try argv.appendSlice(s.a, &.{ "-c", config, "-v:q", "-tl:off", "-nologo", "-o", to });
    // One left behind would hold our output open
    try argv.append(s.a, "-nodeReuse:false");
    try argv.append(s.a, try std.fmt.allocPrint(s.a, "-p:SkryArch={s}", .{if (std.mem.eql(u8, arch, "x86")) "X86" else "X64"}));
    try argv.append(s.a, try std.fmt.allocPrint(s.a, "-p:AssemblyName={s}", .{name}));
    try argv.append(s.a, try std.fmt.allocPrint(s.a, "--artifacts-path={s}", .{artifacts}));
    return s.runIn(folder, argv.items);
}

/// The `.dll` of the cdylib in cargo's JSON messages.
fn cdylibOf(a: std.mem.Allocator, messages: []const u8) !?[]const u8 {
    const Message = struct {
        reason: []const u8,
        target: ?struct { kind: []const []const u8 } = null,
        filenames: []const []const u8 = &.{},
    };
    var made: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, messages, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '{') continue;
        const m = std.json.parseFromSliceLeaky(Message, a, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (!std.mem.eql(u8, m.reason, "compiler-artifact")) continue;
        const target = m.target orelse continue;
        for (target.kind) |k| if (std.mem.eql(u8, k, "cdylib")) {
            for (m.filenames) |f| if (std.ascii.endsWithIgnoreCase(f, ".dll")) {
                made = f;
            };
        };
    }
    return made;
}

/// CMake on PATH, else Visual Studio's.
fn cmakePath(s: Sdk) !?[]const u8 {
    if (std.process.run(s.a, s.io, .{ .argv = &.{ "cmake", "--version" } })) |r| {
        if (r.term == .exited and r.term.exited == 0) return "cmake";
    } else |_| {}
    const vswhere = "C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe";
    if (std.process.run(s.a, s.io, .{ .argv = &.{ vswhere, "-latest", "-products", "*", "-property", "installationPath" } })) |r| {
        const vs = std.mem.trim(u8, r.stdout, " \r\n");
        if (r.term == .exited and r.term.exited == 0 and vs.len > 0) {
            const path = try std.fs.path.join(s.a, &.{ vs, "Common7", "IDE", "CommonExtensions", "Microsoft", "CMake", "CMake", "bin", "cmake.exe" });
            if (std.Io.Dir.cwd().access(s.io, path, .{})) |_| return path else |_| {}
        }
    } else |_| {}
    try s.wrong.writeAll("can't find CMake. Put it on PATH, or install Visual Studio with its C++ tools\n");
    return null;
}

/// Runs `argv` in `folder`, its output passed on. False if it failed, having said so.
fn runIn(s: Sdk, folder: []const u8, argv: []const []const u8) !bool {
    var child = std.process.spawn(s.io, .{ .argv = argv, .cwd = .{ .path = folder } }) catch |err| {
        try s.wrong.print("can't run {s}: {t}. It has to be on PATH\n", .{ argv[0], err });
        return false;
    };
    const term = child.wait(s.io) catch |err| {
        try s.wrong.print("{s} in {s} failed: {t}\n", .{ std.fs.path.stem(argv[0]), folder, err });
        return false;
    };
    if (term == .exited and term.exited == 0) return true;
    try s.wrong.print("{s} in {s} failed\n", .{ std.fs.path.stem(argv[0]), folder });
    return false;
}

/// Adds the plugin's files that aren't built, and a `skry.json` from its `plugin.skry`.
fn others(s: Sdk, folder: []const u8, d: plugins.Definition, files: *std.ArrayList(lib_files.File)) !bool {
    const skb = try std.fs.path.join(s.a, &.{ folder, ".wraith", skb_folder });
    try files.appendSlice(s.a, lib_files.read(s.a, s.io, skb) catch |err| {
        try s.wrong.print("can't read {s}: {t}\n", .{ skb, err });
        return false;
    });
    var uses: std.ArrayList([]const u8) = .empty;
    const sources = try s.sourcesIn(folder);
    for (d.depends) |x| {
        const k = (try s.find(folder, x.id.slice(), x.min.optional()) orelse return false).definition;
        if (isUsed(sources, k)) try uses.append(s.a, k.name);
    }
    try files.append(s.a, .{ .path = "skry.json", .data = try plugins.libraryFile(s.a, d, uses.items) });
    var names: std.ArrayList([]const u8) = .empty;
    for (d.plugin.wrs.slice()) |script| try names.append(s.a, script.slice());
    var dir = try std.Io.Dir.cwd().openDir(s.io, folder, .{ .iterate = true });
    defer dir.close(s.io);
    try s.skryIn(dir, "", &names);
    var given: std.ArrayList(ScriptFile) = .empty;
    for (names.items) |name| try given.append(s.a, .{ .path = name, .from = name });
    const had = given.items.len;
    for (try plugins.languagesIn(s.a, d.plugin)) |language| try given.appendSlice(s.a, try s.scriptFiles(language, folder, d));
    var needed: std.ArrayList([]const u8) = .empty;
    if (plugins.scriptOf(d.plugin)) |code| try needed.append(s.a, code.path);
    for (d.plugin.preludes.slice()) |x| try needed.append(s.a, x.slice());
    for (needed.items) |path| for (given.items[had..]) |f| {
        if (std.mem.eql(u8, f.path, path)) break;
    } else {
        try s.wrong.print("{s}: {s}, named in " ++ plugins.file_name ++ ", isn't there\n", .{ folder, path });
        return false;
    };
    for (given.items) |f| try files.append(s.a, .{ .path = f.path, .data = dir.readFileAlloc(s.io, f.from, s.a, .unlimited) catch |err| {
        try s.wrong.print("{s}: can't read {s}: {t}\n", .{ folder, f.from, err });
        return false;
    } });
    if (dir.access(s.io, assets_folder, .{})) |_| {
        const assets = try lib_files.read(s.a, s.io, try std.fs.path.join(s.a, &.{ folder, assets_folder }));
        for (assets) |f| {
            const path = try std.fmt.allocPrint(s.a, assets_folder ++ "/{s}", .{f.path});
            for (given.items) |g| {
                if (std.mem.eql(u8, g.path, path)) break;
            } else try files.append(s.a, .{ .path = path, .data = f.data });
        }
    } else |_| {}
    for ([_][]const u8{ "README.md", "CHANGELOG.md", "LICENSE" }) |name| try files.append(s.a, .{ .path = name, .data = dir.readFileAlloc(s.io, name, s.a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => continue,
        else => |e| return e,
    } });
    return true;
}

/// Whatever's in it is installed with the plugin.
const assets_folder = "assets";

/// Where `generate` writes in `.wraith` the plugin's own `.skb` and its `deps`.
const skb_folder = "skb";

/// What `pack` made.
pub const Packed = struct {
    id: []const u8,
    version: []const u8,
    wrp: []const u8,
};

/// Builds it for release, then writes `<id>-<version>.wrp` here. Null if it failed, having said why.
fn pack(s: Sdk, folder: []const u8, d: plugins.Definition, to: []const u8) !?Packed {
    var files: std.ArrayList(lib_files.File) = .empty;
    if (buildOf(s.io, folder) != null or (try plugins.languagesIn(s.a, d.plugin)).len > 0) {
        if (!try s.build(folder, d, false)) return null;
        const dist = try std.fs.path.join(s.a, &.{ folder, "dist" });
        try files.appendSlice(s.a, lib_files.read(s.a, s.io, dist) catch |err| {
            try s.wrong.print("can't read {s}: {t}\n", .{ dist, err });
            return null;
        });
    } else if (!try s.others(folder, d, &files)) return null;

    var code: std.ArrayList([]const u8) = .empty;
    if (d.plugin.native.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }) |x| if (x) |name| try code.append(s.a, name);
    if (d.plugin.dotnet.get()) |n| for ([_]?[]const u8{ n.x64.optional(), n.x86.optional() }) |x| if (x) |name| try code.append(s.a, name);
    for (code.items) |name| for (files.items) |f| {
        if (std.mem.eql(u8, f.path, name)) break;
    } else {
        try s.wrong.print("{s}: {s}, named in " ++ plugins.file_name ++ ", isn't there\n", .{ folder, name });
        return null;
    };

    var extras: std.ArrayList(lib_files.File) = .empty;
    var rest: std.ArrayList(lib_files.File) = .empty;
    for (files.items) |f| if (std.ascii.endsWithIgnoreCase(f.path, ".pdb"))
        try extras.append(s.a, .{ .path = try std.mem.concat(s.a, u8, &.{ "symbols/", f.path }), .data = f.data })
    else
        try rest.append(s.a, f);
    var why: []const u8 = "";
    const bytes = plugins.Package.pack(s.a, s.api, rest.items, extras.items, &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("{s}: {s}\n", .{ folder, why });
        return null;
    };
    if (!try s.save(try std.fs.path.join(s.a, &.{ to, try std.fmt.allocPrint(s.a, "{s}-{s}.wrp", .{ d.id, d.version }) }), bytes)) return null;
    return .{ .id = d.id, .version = d.version, .wrp = bytes };
}

fn save(s: Sdk, path: []const u8, data: []const u8) !bool {
    lib_files.writeOne(s.io, path, data) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ path, err });
        return false;
    };
    try s.out.print("{s}\n", .{path});
    return true;
}

/// Each file in `dir` ending in `extension` that `out` hasn't, but in hidden folders, `dist`, `node_modules` and other libraries.
fn filesIn(s: Sdk, dir: std.Io.Dir, prefix: []const u8, extension: []const u8, out: *std.ArrayList([]const u8)) !void {
    var it = dir.iterate();
    while (try it.next(s.io)) |e| {
        if (e.name[0] == '.' or (prefix.len == 0 and std.mem.eql(u8, e.name, "dist")) or std.mem.eql(u8, e.name, "node_modules")) continue;
        const path = if (prefix.len > 0) try std.fmt.allocPrint(s.a, "{s}/{s}", .{ prefix, e.name }) else try s.a.dupe(u8, e.name);
        switch (e.kind) {
            .file => if (std.ascii.endsWithIgnoreCase(e.name, extension)) {
                for (out.items) |had| {
                    if (std.mem.eql(u8, had, path)) break;
                } else try out.append(s.a, path);
            },
            .directory => {
                var inner = try dir.openDir(s.io, e.name, .{ .iterate = true });
                defer inner.close(s.io);
                if (inner.access(s.io, "skry.json", .{})) |_| continue else |_| {}
                try s.filesIn(inner, path, extension, out);
            },
            else => {},
        }
    }
}

/// The `.skry` in `dir` as Skry finds them, skipping hidden folders.
fn skryIn(s: Sdk, dir: std.Io.Dir, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    var it = dir.iterate();
    while (try it.next(s.io)) |e| {
        if (e.name[0] == '.') continue;
        const path = if (prefix.len > 0) try std.fmt.allocPrint(s.a, "{s}/{s}", .{ prefix, e.name }) else try s.a.dupe(u8, e.name);
        switch (e.kind) {
            .file => if (plugins.isSkry(e.name)) try out.append(s.a, path),
            .directory => {
                var inner = try dir.openDir(s.io, e.name, .{ .iterate = true });
                defer inner.close(s.io);
                if (inner.access(s.io, "skry.json", .{})) |_| continue else |_| {}
                try s.skryIn(inner, path, out);
            },
            else => {},
        }
    }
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
pub fn installed(s: Sdk) !?[]const u8 {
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
    const path = std.fmt.bufPrint(&buf, "{s}" ++ std.fs.path.sep_str ++ "skb" ++ std.fs.path.sep_str ++ "Wraith.skb", .{dir}) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A library's name in `native`, without `.dll`, for CMake, or empty.
fn cmakeName(a: std.mem.Allocator, dll: ?[]const u8) ![]const u8 {
    const name = dll orelse return "";
    return a.dupe(u8, std.mem.cutSuffix(u8, name, ".dll") orelse name);
}

/// A library's name in `native`, without `.dll`, as Zig, or `null`.
fn nativeName(a: std.mem.Allocator, dll: ?[]const u8) ![]const u8 {
    const name = dll orelse return "null";
    return std.fmt.allocPrint(a, "\"{f}\"", .{std.zig.fmtString(std.mem.cutSuffix(u8, name, ".dll") orelse name)});
}

/// The SDK's `zig/<name>` into `<name>` in `to`. Says what's wrong if it can't.
fn copyFolder(s: Sdk, sdk: []const u8, to: std.Io.Dir, name: []const u8) !bool {
    const from_path = try std.fs.path.join(s.a, &.{ sdk, "zig", name });
    var from = std.Io.Dir.cwd().openDir(s.io, from_path, .{ .iterate = true }) catch |err| {
        try s.wrong.print("{s} has no zig/{s}: {t}\n", .{ sdk, name, err });
        return false;
    };
    defer from.close(s.io);
    var into = try to.createDirPathOpen(s.io, name, .{});
    defer into.close(s.io);
    var it = from.iterate();
    while (try it.next(s.io)) |e| if (e.kind == .file) {
        try write(s.io, into, e.name, try from.readFileAlloc(s.io, e.name, s.a, .unlimited));
    };
    return true;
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

const cargo_toml =
    \\# Made by `wraith sdk`, each time it runs
    \\[package]
    \\name = "{s}"
    \\version = "0.0.0"
    \\edition = "2024"
    \\
    \\[lib]
    \\path = "lib.rs"
    \\
    \\[dependencies]
    \\{s}
;

const project_cmake =
    \\# Made by `wraith sdk`, each time it runs: the libraries plugin.skry's `native` names.
    \\set(WRAITH_NATIVE_X64 "{s}")
    \\set(WRAITH_NATIVE_X86 "{s}")
    \\
;

const project_zig =
    \\//! Made by `wraith sdk`, each time it runs: what `build.zig` builds.
    \\
    \\/// The plugin's own library, last, and those it depends on, each after those it depends on.
    \\pub const libraries = [_][]const u8{{ {s} }};
    \\
    \\/// The libraries `plugin.skry`'s `native` names, without `.dll`.
    \\pub const native: struct {{ x64: ?[]const u8, x86: ?[]const u8 }} = .{{ .x64 = {s}, .x86 = {s} }};
    \\
;
