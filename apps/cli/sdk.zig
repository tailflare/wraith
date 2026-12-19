//! `wraith sdk`: writes what a plugin builds against into its `.wraith` folder, from the SDK of the Wraith it names.
//! `wraith build` does that, builds it, and makes its `dist` the plugin as it's installed.
//! `wraith pack` builds it for release and packs that into a `.wrp`, with its symbols and its API's `api.json`, for the
//! site's reference, in `extra/`. `wraith publish` packs it and uploads that to the site.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const lang = @import("skry_lang");
const build_info = @import("build_info");
const core = @import("shared_core");
const installing = @import("shared_install");
const plugins = @import("shared_plugins");
const lib_files = @import("lib_files");
const publishing = @import("publish.zig");

const Sdk = @This();

a: std.mem.Allocator,
io: std.Io,
out: *std.Io.Writer,
wrong: *std.Io.Writer,

/// The Skry libraries in each SDK's `skry` folder, each given to every library generated.
const libraries = [_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Gpu", "Wraith.Ui", "Wraith" };

pub const Doing = enum { sdk, build, pack, publish };

/// Does each plugin in the folder given, or the current one: itself, each folder in it, or each in those, as a repo has
/// them in `libraries`, `games` and `engines`. False if any failed, having said why.
pub fn run(s: Sdk, args: []const []const u8, doing: Doing) !bool {
    var debug = false;
    var site: []const u8 = publishing.site;
    var given: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (doing == .build and std.mem.eql(u8, arg, "--debug")) {
            debug = true;
        } else if (doing == .publish and std.mem.eql(u8, arg, "--site")) {
            i += 1;
            if (i == args.len) return error.Usage;
            site = std.mem.trimEnd(u8, args[i], "/");
        } else if (given == null) given = arg else return error.Usage;
    }
    var uploading: ?publishing.Uploads = if (doing == .publish) try publishing.Uploads.init(s, site) orelse return false else null;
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
            if (!plugins.isPublic(d.id)) {
                try s.wrong.print("{s}: \"{s}\" can't have a dot, as only Wraith's own plugins can. Use one like ExampleTools\n", .{ f.folder, d.name });
                good = false;
                continue;
            }
            const done = try s.generate(f.folder, d) and switch (doing) {
                .sdk => true,
                .build => try s.build(f.folder, d, debug),
                .pack => try s.pack(f.folder, d) != null,
                .publish => if (try s.pack(f.folder, d)) |p| try uploading.?.upload(p) else false,
            };
            if (!done) good = false;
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

    var given: std.ArrayList(lang.library.Given) = .empty;
    for (libraries) |name| try given.append(s.a, .{ .name = name, .dir = try std.fs.path.join(s.a, &.{ sdk, "skry", name }) });
    const sdk_count = given.items.len;
    var seen: std.ArrayList([]const u8) = .empty;
    if (!try s.depend(folder, d, &given, &seen)) return false;
    if (!try s.checkFeatures(folder, d)) return false;
    try given.append(s.a, .{ .name = d.name, .dir = folder });
    const Made = struct { library: ?[]const u8, path: []const u8, as: lang.As, all: bool = false };
    var made: std.ArrayList(Made) = .empty;
    try made.appendSlice(s.a, &.{
        .{ .library = null, .path = "skry.zig", .as = .{ .zig = .{ .skry = true } } },
        .{ .library = given.items[0].dir, .path = "skryrt.zig", .as = .{ .zig = .{} } },
        .{ .library = given.items[1].dir, .path = "wraith_math.zig", .as = .{ .zig = .{ .types = &.{.{ .name = "Wraith.Math", .is = "lib_math" }} } } },
        .{ .library = given.items[2].dir, .path = "wraith_gpu.zig", .as = .{ .zig = .{} } },
        .{ .library = given.items[3].dir, .path = "wraith_ui.zig", .as = .{ .zig = .{} } },
        .{ .library = given.items[4].dir, .path = "wraith.zig", .as = .{ .zig = .{} } },
    });
    // Each plugin's, those it depends on first. They can use any of those, as `depends` says, not `skry.json`
    var modules: std.ArrayList(u8) = .empty;
    for (given.items[sdk_count..]) |g| {
        const module = try lang.library.fileName(s.a, g.name);
        try made.append(s.a, .{ .library = g.dir, .path = try std.fmt.allocPrint(s.a, "{s}.zig", .{module}), .as = .{ .zig = .{} }, .all = true });
        try modules.print(s.a, "{s}\"{s}\"", .{ if (modules.items.len > 0) ", " else "", module });
    }
    // Its own API as Skry's JSON, without what it uses, which the site links to. `pack` puts it in its package
    try made.append(s.a, .{ .library = folder, .path = api_json, .as = .{ .json = .{ .libraries = false } }, .all = true });
    for (made.items, 0..) |m, i| {
        var problems: std.ArrayList(lang.Problem) = .empty;
        // Only those before it, so a dependency doesn't take the plugin as one of its own
        const libs = if (m.as == .json) given.items[0 .. given.items.len - 1] else if (m.all) given.items[0 .. sdk_count + i - 6] else given.items[0..sdk_count];
        lang.run(s.a, s.io, .{ .library = m.library, .libraries = libs, .uses_all = m.all, .outputs = &.{.{ .path = m.path, .as = m.as }}, .dir = dir }, &problems) catch |err| switch (err) {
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
    for ([_][]const u8{ "lib_math.zig", "skry_rt_zig.zig" }) |name| {
        const copy = cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ sdk, "zig", name }), s.a, .unlimited) catch |err| {
            try s.wrong.print("{s} has no zig/{s}: {t}\n", .{ sdk, name, err });
            return false;
        };
        try write(s.io, dir, name, copy);
    }
    const native = d.plugin.native.get();
    try write(s.io, dir, "build.zig", try std.fmt.allocPrint(s.a, build_zig, .{
        modules.items,
        try nativeName(s.a, if (native) |n| n.x64.optional() else null),
        try nativeName(s.a, if (native) |n| n.x86.optional() else null),
    }));
    try write(s.io, dir, "build.zig.zon", try std.fmt.allocPrint(s.a, build_zig_zon, .{ fingerprint, builtin.zig_version_string }));
    try s.out.print("{s}\n", .{to});
    return true;
}

/// The plugins in `folder`: itself, each folder in it, or each in those.
fn projectsIn(s: Sdk, folder: []const u8) ![]const plugins.Found {
    var found: std.ArrayList(plugins.Found) = .empty;
    try plugins.scan(s.a, s.io, folder, false, &found);
    if (found.items.len > 0) return found.items;
    var dir = std.Io.Dir.cwd().openDir(s.io, folder, .{ .iterate = true }) catch return found.items;
    defer dir.close(s.io);
    var it = dir.iterate();
    while (try it.next(s.io)) |e| if (e.kind == .directory and e.name[0] != '.') try plugins.scan(s.a, s.io, try std.fs.path.join(s.a, &.{ folder, e.name }), false, &found);
    return found.items;
}

/// Adds the plugins `d` depends on to `given`, each after those it depends on. `seen` has the ids being looked at.
fn depend(s: Sdk, project: []const u8, d: plugins.Definition, given: *std.ArrayList(lang.library.Given), seen: *std.ArrayList([]const u8)) !bool {
    for (d.plugin.depends.slice()) |x| {
        const id = x.id.slice();
        const was_seen = for (seen.items) |was| {
            if (std.mem.eql(u8, was, id)) break true;
        } else false;
        if (was_seen) {
            if (isGiven(given.items, id)) continue;
            try s.wrong.print("{s} depends on itself, through what it depends on\n", .{id});
            return false;
        }
        try seen.append(s.a, id);
        const found = try s.find(project, id, x.min.optional()) orelse return false;
        if (!try s.depend(project, found.read.ok, given, seen)) return false;
        try given.append(s.a, .{ .name = found.read.ok.name, .dir = found.folder });
        try s.out.print("{s} {s} from {s}\n", .{ found.read.ok.name, found.read.ok.version, found.folder });
    }
    return true;
}

/// Each feature `d` lists from Wraith, a built-in or a plugin it depends on must be declared there. Others' aren't here to check.
fn checkFeatures(s: Sdk, project: []const u8, d: plugins.Definition) !bool {
    var known: std.ArrayList(plugins.Definition) = .empty;
    try known.append(s.a, plugins.wraith(build_info.version));
    for (try s.projectsIn(try s.builtins())) |f| if (f.read == .ok) try known.append(s.a, f.read.ok);
    for (d.plugin.depends.slice()) |x| if (try s.find(project, x.id.slice(), x.min.optional())) |f| try known.append(s.a, f.read.ok);
    var names: std.ArrayList([]const u8) = .empty;
    for ([_]@TypeOf(d.plugin.features){ d.plugin.features, d.plugin.without }) |list| for (list.slice()) |name| try names.append(s.a, name.slice());
    for (d.games) |g| for (g.tags) |t| {
        try names.appendSlice(s.a, t.features);
        try names.appendSlice(s.a, t.without);
    };
    var good = true;
    for (names.items) |name| {
        // The longest id it starts with, as wraith.studio.posing is Studio's, not Wraith's
        var owner: ?plugins.Definition = null;
        for (known.items) |k| if (plugins.featureIn(k.id, name) != null and (owner == null or k.id.len > owner.?.id.len)) {
            owner = k;
        };
        const k = owner orelse continue;
        const feature = plugins.featureIn(k.id, name).?;
        for (k.plugin.declares.slice()) |f| {
            if (std.mem.eql(u8, f.id.slice(), feature)) break;
        } else {
            try s.wrong.print("{s}: {s} doesn't declare {s}\n", .{ project, k.id, feature });
            good = false;
        }
    }
    return good;
}

/// Where the plugins that come with Wraith are.
fn builtins(s: Sdk) ![]const u8 {
    const bin = std.fs.path.dirname(try os.Library.pathAlloc(null, s.a)) orelse ".";
    return std.fs.path.join(s.a, &.{ bin, "plugins" });
}

fn isGiven(given: []const lang.library.Given, id: []const u8) bool {
    for (given) |g| if (std.ascii.eqlIgnoreCase(g.name, id)) return true;
    return false;
}

/// Plugin `id`, new enough: the first in `project`'s repo, the folder above it with a `.git`, then beside `wraith.exe`.
fn find(s: Sdk, project: []const u8, id: []const u8, min: ?[]const u8) !?plugins.Found {
    var places: std.ArrayList([]const u8) = .empty;
    var at: []const u8 = project;
    while (std.fs.path.dirname(at)) |up| : (at = up) {
        std.Io.Dir.cwd().access(s.io, try std.fs.path.join(s.a, &.{ up, ".git" }), .{}) catch continue;
        try places.append(s.a, up);
        break;
    }
    try places.append(s.a, try s.builtins());
    var older: ?[]const u8 = null;
    for (places.items) |place| for (try s.projectsIn(place)) |f| switch (f.read) {
        .ok => |d| if (std.mem.eql(u8, d.id, id)) {
            if (min == null or std.mem.eql(u8, d.version, "0.0.0") or !plugins.older(d.version, min.?)) return f;
            older = d.version;
        },
        .bad => {},
    };
    if (older) |v| try s.wrong.print("{s} needs {s} {s} or newer, but only found {s}\n", .{ project, id, min.?, v }) else try s.wrong.print("{s} depends on {s}, but it isn't in the repo or beside wraith.exe\n", .{ project, id });
    return null;
}

/// Runs `zig build` into `.wraith/out`, then makes `dist` what was built and the plugin's other files.
fn build(s: Sdk, folder: []const u8, d: plugins.Definition, debug: bool) !bool {
    const cwd = std.Io.Dir.cwd();
    cwd.access(s.io, try std.fs.path.join(s.a, &.{ folder, "build.zig" }), .{}) catch {
        try s.out.print("{s} has no build.zig\n", .{folder});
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
            try s.wrong.print("{s}: zig build didn't make {s}, named in " ++ plugins.file_name ++ ": {t}\n", .{ folder, dll, err });
            return false;
        } });
        // Its symbols, for crash reports. `wraith pack` puts them in `extra/`
        const pdb = try std.fmt.allocPrint(s.a, "{s}.pdb", .{std.mem.cutSuffix(u8, dll, ".dll") orelse dll});
        if (cwd.readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ bin, pdb }), s.a, .unlimited)) |data| try files.append(s.a, .{ .path = pdb, .data = data }) else |_| {}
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

/// Adds the plugin's files that aren't built: `skry.json`, its `.skry`, its scripts, and its readme, changelog and licence.
fn others(s: Sdk, folder: []const u8, d: plugins.Definition, files: *std.ArrayList(lib_files.File)) !bool {
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(s.a, "skry.json");
    for (d.plugin.scripts.slice()) |script| try names.append(s.a, script.slice());
    var dir = try std.Io.Dir.cwd().openDir(s.io, folder, .{ .iterate = true });
    defer dir.close(s.io);
    try s.skryIn(dir, "", &names);
    for (names.items) |name| try files.append(s.a, .{ .path = name, .data = dir.readFileAlloc(s.io, name, s.a, .unlimited) catch |err| {
        try s.wrong.print("{s}: can't read {s}: {t}\n", .{ folder, name, err });
        return false;
    } });
    for ([_][]const u8{ "README.md", "CHANGELOG.md", "LICENSE" }) |name| try files.append(s.a, .{ .path = name, .data = dir.readFileAlloc(s.io, name, s.a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => continue,
        else => |e| return e,
    } });
    return true;
}

/// What `generate` writes in `.wraith/zig` of the plugin's own API.
const api_json = "api.json";

/// What `pack` made.
pub const Packed = struct {
    id: []const u8,
    version: []const u8,
    wrp: []const u8,
};

/// Builds it for release, then writes `<id>-<version>.wrp` here. Null if it failed, having said why.
fn pack(s: Sdk, folder: []const u8, d: plugins.Definition) !?Packed {
    var files: std.ArrayList(lib_files.File) = .empty;
    if (std.Io.Dir.cwd().access(s.io, try std.fs.path.join(s.a, &.{ folder, "build.zig" }), .{})) |_| {
        if (!try s.build(folder, d, false)) return null;
        const dist = try std.fs.path.join(s.a, &.{ folder, "dist" });
        try files.appendSlice(s.a, lib_files.read(s.a, s.io, dist) catch |err| {
            try s.wrong.print("can't read {s}: {t}\n", .{ dist, err });
            return null;
        });
    } else |_| if (!try s.others(folder, d, &files)) return null;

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
    const api = try std.fs.path.join(s.a, &.{ folder, ".wraith", "zig", api_json });
    try extras.append(s.a, .{ .path = api_json, .data = std.Io.Dir.cwd().readFileAlloc(s.io, api, s.a, .unlimited) catch |err| {
        try s.wrong.print("can't read {s}: {t}\n", .{ api, err });
        return null;
    } });
    var why: []const u8 = "";
    const bytes = plugins.Package.pack(s.a, rest.items, extras.items, &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try s.wrong.print("{s}: {s}\n", .{ folder, why });
        return null;
    };
    const name = try std.fmt.allocPrint(s.a, "{s}-{s}", .{ d.id, d.version });
    if (!try s.save(try std.fmt.allocPrint(s.a, "{s}.wrp", .{name}), bytes)) return null;
    return .{ .id = d.id, .version = d.version, .wrp = bytes };
}

fn save(s: Sdk, path: []const u8, data: []const u8) !bool {
    lib_files.writeOne(s.a, s.io, path, data) catch |err| {
        try s.wrong.print("can't write {s}: {t}\n", .{ path, err });
        return false;
    };
    try s.out.print("{s}\n", .{path});
    return true;
}

/// The paths of the `.skry` in `dir`, under `prefix`, as Skry finds them: in folders without a `skry.json` of their
/// own, and not hidden ones like `.wraith`.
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
    \\/// The plugin's own library, last, and those it depends on, each after those it depends on.
    \\const libraries = [_][]const u8{{ {s} }};
    \\
    \\/// What its code imports.
    \\const modules = [_][]const u8{{ "skry", "skryrt", "skry_rt_zig", "wraith_math", "wraith_gpu", "wraith_ui", "wraith" }} ++ libraries;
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
    \\    const gpu = generated(b, "wraith_gpu", &.{{.{{ .name = "skry", .module = skry }}}});
    \\    const ui = generated(b, "wraith_ui", &.{{ .{{ .name = "skry", .module = skry }}, .{{ .name = "wraith_math", .module = math }} }});
    \\    const uses = [_]std.Build.Module.Import{{ .{{ .name = "skry", .module = skry }}, .{{ .name = "skryrt", .module = skryrt }}, .{{ .name = "wraith_math", .module = math }}, .{{ .name = "wraith_gpu", .module = gpu }}, .{{ .name = "wraith_ui", .module = ui }} }};
    \\    const wraith = generated(b, "wraith", &uses);
    \\    var imports: std.ArrayList(std.Build.Module.Import) = .empty;
    \\    imports.appendSlice(b.allocator, &(uses ++ [_]std.Build.Module.Import{{.{{ .name = "wraith", .module = wraith }}}})) catch @panic("out of memory");
    \\    for (libraries) |name| {{
    \\        const module = generated(b, name, b.allocator.dupe(std.Build.Module.Import, imports.items) catch @panic("out of memory"));
    \\        imports.append(b.allocator, .{{ .name = name, .module = module }}) catch @panic("out of memory");
    \\    }}
    \\}}
    \\
    \\fn generated(b: *std.Build, name: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {{
    \\    return b.addModule(name, .{{ .root_source_file = b.path(b.fmt("{{s}}.zig", .{{name}})), .imports = imports }});
    \\}}
    \\
;
