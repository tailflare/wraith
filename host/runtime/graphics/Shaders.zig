//! `Wraith.Shaders`: compiled by the daemon, as Slang has no x86 build. Results are shared between games.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Api = @import("shared_units");
const L = @import("shared_link").Link;
const lang = @import("skry_lang");
const Files = @import("../files/Files.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Plugins = @import("../Plugins.zig");
const Project = @import("../player/Project.zig");
const jobs = @import("../jobs.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Fxc = os.sys.Win32.Graphics.Direct3D.Fxc;

const Shaders = @This();

const Error = W.ShaderError.Error;
const Compiled = skry.Result(W.ShaderError, W.ShaderCompiled);

things: *Things,
files: *Files,

/// Whose shaders they are, by its id.
plugin: []const u8,

api: *const Api,

/// Null in a test with none.
daemon: ?*const L.Daemon,

// `Wraith.Shaders`

pub fn compile(s: *Shaders, source: W.ShaderSource) Error!W.ShaderCompiled {
    return jobs.wait(s.things.tasks, Error, s.compileAsync(source));
}

pub fn compileAsync(s: *Shaders, source: W.ShaderSource) Skry.Promise(Compiled) {
    return jobs.start(s.things.tasks, Compiled, null, .{ s, source }, struct {
        fn run(x: *Shaders, asked: W.ShaderSource, held: Allocator) Compiled {
            return .from(x.ask(asked, held));
        }
    }.run);
}

pub fn disassemble(s: *Shaders, bytecode: []const u8) Error!skry.String {
    return .from(try jobs.wait(s.things.tasks, Error, s.disassembleAsync(bytecode)));
}

const Disassembled = skry.Result(W.ShaderError, skry.String);

pub fn disassembleAsync(s: *Shaders, bytecode: []const u8) Skry.Promise(Disassembled) {
    return jobs.start(s.things.tasks, Disassembled, null, .{ s, skry.ConstSlice(u8).from(bytecode) }, struct {
        fn run(x: *Shaders, code: skry.ConstSlice(u8), held: Allocator) Disassembled {
            return .from(x.textOf(code.slice(), held));
        }
    }.run);
}

fn textOf(s: *Shaders, code: []const u8, a: Allocator) Error!skry.String {
    const r = s.things.tasks.runtime;
    if (Fxc.D3DDisassemble_find() == null) return rt.explain(r, error.Unsupported, "d3dcompiler_47.dll isn't here", .{});
    if (code.len == 0) return rt.explain(r, error.Unsupported, "it's empty", .{});
    var out: *os.sys.Win32.Graphics.Direct3D.ID3DBlob = undefined;
    const hr = Fxc.D3DDisassemble(@constCast(code.ptr), code.len, 0, null, &out);
    if (!os.com.ok(hr)) return s.askText(code, a);
    defer _ = out.Release();
    const text = @as([*]const u8, @ptrCast(out.GetBufferPointer().?))[0..out.GetBufferSize()];
    return .from(a.dupe(u8, std.mem.trimEnd(u8, text, "\x00")) catch return error.Failed);
}

/// The daemon's, as what reads DXIL and SPIR-V has no x86 build.
fn askText(s: *Shaders, code: []const u8, a: Allocator) Error!skry.String {
    const r = s.things.tasks.runtime;
    for ([_][]const u8{ "DXBC", "\x03\x02\x23\x07" }) |magic| {
        if (std.mem.startsWith(u8, code, magic)) break;
    } else return rt.explain(r, error.Unsupported, "it isn't D3D's or Vulkan's bytecode", .{});
    const daemon = if (s.daemon) |d| d.* else L.Daemon.none;
    if (daemon.table == null) return rt.explain(r, error.Failed, "can't reach the daemon to disassemble it", .{});
    const text = rt.await(s.things.tasks.fibers.io(), daemon.disassembleShader(code)) catch |err| return if (rt.isFailure(err)) rt.explain(r, error.Failed, "lost the daemon: {t}", .{err}) else @errorCast(err);
    return .from(a.dupe(u8, text) catch return error.Failed);
}

fn ask(s: *Shaders, asked: W.ShaderSource, held: Allocator) Error!W.ShaderCompiled {
    const r = s.things.tasks.runtime;
    var source = asked;
    source.file = .from(try s.pathOf(held, asked.file.slice()));
    const api = s.things.display.graphics.currentApi();
    if (!source.target.has) source.target = .from(try s.targetOf(api));
    // All D3D10 has
    if (api == .d3d10 and source.target.value == .dxbc and source.profile.len == 0) source.profile = .from("sm_4_0");

    const daemon = if (s.daemon) |d| d.* else L.Daemon.none;
    if (daemon.table == null) return rt.explain(r, error.Failed, "can't reach the daemon to compile it", .{});
    const compiled = rt.await(s.things.tasks.fibers.io(), daemon.compileShader(source, s.plugin)) catch |err| return if (rt.isFailure(err)) rt.explain(r, error.Failed, "lost the daemon: {t}", .{err}) else @errorCast(err);
    const copy = s.api.copyOf("Wraith.ShaderCompiled", &compiled, held) catch |err| return rt.explain(r, error.Failed, "{t}", .{err});
    return @as(*const W.ShaderCompiled, @ptrCast(@alignCast(copy.value.ptr))).*;
}

/// The project's are as if they were in its folder, for `readFile`.
fn pathOf(s: *Shaders, a: Allocator, path: []const u8) Error![]const u8 {
    const r = s.things.tasks.runtime;
    const full = s.files.fullPath(.plugin, path) catch |err| return rt.explain(r, error.Failed, "{s}", .{rt.explanation(r, err)});
    return a.dupe(u8, full) catch error.Failed;
}

/// Reads the file at `path`. The project's come from memory, others from disk.
pub fn readFile(project: *Project, runtime: rt.Runtime, io: std.Io, a: Allocator, path: []const u8) W.FilesError.Error![]const u8 {
    if (project.folder) |folder| if (os.path.within(folder, path)) {
        const name = std.mem.trimStart(u8, path[folder.len..], "\\/");
        const said = a.dupe(u8, name) catch return error.Failed;
        std.mem.replaceScalar(u8, said, '\\', '/');
        return project.read(a, said) catch |err| switch (err) {
            error.NotFound => rt.explain(runtime, error.NotFound, "can't find {s} in the project", .{said}),
            error.OutOfMemory => error.Failed,
        };
    };
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => rt.explain(runtime, error.NotFound, "can't find {s}", .{path}),
        error.IsDir => rt.explain(runtime, error.WrongKind, "{s} is a folder", .{path}),
        error.AccessDenied, error.PermissionDenied, error.FileBusy => rt.explain(runtime, error.Denied, "can't read {s}: {t}", .{ path, err }),
        else => rt.explain(runtime, error.Failed, "can't read {s}: {t}", .{ path, err }),
    };
}

/// Reads a shader file from a library that the plugin `id` uses, like `Acme/Noise.slang` for its types or `Acme/Noise/blur.slang`.
pub fn readLibrary(plugins: *Plugins, runtime: rt.Runtime, io: std.Io, a: Allocator, id: []const u8, path: []const u8) W.FilesError.Error![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(plugins.a);
    defer arena.deinit();
    const x = arena.allocator();
    var why: []const u8 = "";
    const sources = plugins.readSkry(id, x, &why) catch |err| return rt.explain(runtime, error.Failed, "{s}", .{if (why.len > 0) why else @errorName(err)});
    defer sources.unref();
    const found = Library.of(sources, path) orelse return rt.explain(runtime, error.NotFound, "{s} doesn't use a library with {s}", .{ id, path });
    if (found.file.len > 0) {
        const is_project = if (found.index) |i| plugins.isProjects(sources.libraries[i].name) else std.mem.eql(u8, id, plugins.project.id());
        const folder = if (is_project) {
            return plugins.host.player.project.read(a, found.file) catch |err| if (err == error.NotFound) rt.explain(runtime, error.NotFound, "can't find {s} in the project", .{found.file}) else error.Failed;
        } else if (found.index) |i| sources.libraries[i].folder else plugins.named(id).?.folder;
        // Wraith's own have none
        if (folder.len == 0) return rt.explain(runtime, error.NotFound, "can't find {s}", .{path});
        const full = std.fs.path.resolve(x, &.{ folder, found.file }) catch return error.Failed;
        if (!os.path.within(std.fs.path.resolve(x, &.{folder}) catch return error.Failed, full)) return rt.explain(runtime, error.NotFound, "{s} is outside its library", .{path});
        return readFile(&plugins.host.player.project, runtime, io, a, full);
    }
    const checked = sources.check(null) catch return error.Failed;
    defer checked.unref();
    const is_broken = if (found.index) |i| sources.libraries[i].unit == null else for (sources.files) |f| {
        if (f.is_broken) break true;
    } else false;
    const unit = if (checked.unit) |*u| u else null;
    if (unit == null or is_broken) return rt.explain(runtime, error.Failed, "{s}", .{checked.why(x) catch return error.Failed});
    var out: std.Io.Writer.Allocating = .init(x);
    const library: ?u32 = if (found.index) |i| for (unit.?.libraries, 0..) |l, n| {
        if (std.mem.eql(u8, l.name, sources.libraries[i].name)) break @intCast(n);
    } else return rt.explain(runtime, error.NotFound, "{s} doesn't use {s}", .{ id, sources.libraries[i].name }) else null;
    lang.slang.write(x, unit.?, .{ .module = .{ .library = library } }, &out.writer, &why) catch |err| return if (err == error.Unsupported) rt.explain(runtime, error.Failed, "{s}", .{why}) else error.Failed;
    return a.dupe(u8, out.written()) catch error.Failed;
}

const Library = struct {
    /// The index of a library the plugin sees, or null for its own.
    index: ?usize,

    /// In its folder, or empty for its types.
    file: []const u8,

    /// The one with the longest name `path` starts with, as one can be `Acme` and another `Acme.Noise`.
    fn of(sources: *const PluginSkry.Sources, path: []const u8) ?Library {
        var best: ?Library = null;
        var longest: usize = 0;
        for (0..sources.libraries.len + 1) |i| {
            const index: ?usize = if (i == sources.libraries.len) null else i;
            const name = if (index) |n| sources.libraries[n].name else sources.name;
            if (name.len <= longest) continue;
            const file = after(name, path) orelse continue;
            longest = name.len;
            best = .{ .index = index, .file = file };
        }
        return best;
    }

    fn after(name: []const u8, path: []const u8) ?[]const u8 {
        if (path.len <= name.len) return null;
        for (name, path[0..name.len]) |n, p| if (p != if (n == '.') '/' else n) return null;
        const rest = path[name.len..];
        if (std.mem.eql(u8, rest, ".slang")) return "";
        return if (rest[0] == '/' and rest.len > 1) rest[1..] else null;
    }
};

/// What a game on `api` makes its shaders of.
fn targetOf(s: *const Shaders, api: ?W.GraphicsApi) Error!W.ShaderTarget {
    const r = s.things.tasks.runtime;
    const a = api orelse return rt.explain(r, error.Unsupported, "the game hasn't drawn a frame yet, so give a target", .{});
    return switch (a) {
        .d3d9 => .d3d9,
        .d3d10, .d3d11 => .dxbc,
        .d3d12 => .dxil,
        .vulkan => .spirv,
        .opengl => .glsl,
        else => rt.explain(r, error.Unsupported, "can't compile shaders for {s}", .{std.enums.tagName(W.GraphicsApi, a) orelse "this game"}),
    };
}

const tests = struct {
    const testing = std.testing;

    test "a shader's asked of the daemon by its whole path, for the game's graphics API" {
        const Harness = @import("../Harness.zig");
        const a = testing.allocator;
        const Daemon = struct {
            runtime: rt.Runtime,
            arena: std.heap.ArenaAllocator,
            asked: W.ShaderSource = undefined,

            pub fn compileShader(d: *@This(), source: W.ShaderSource, _: []const u8) Skry.Promise(Compiled) {
                const x = d.arena.allocator();
                d.asked = source;
                d.asked.file = .from(x.dupe(u8, source.file.slice()) catch unreachable);
                d.asked.profile = .from(x.dupe(u8, source.profile.slice()) catch unreachable);
                if (std.mem.eql(u8, source.entry.slice(), "gone")) return .ready(d.runtime, rt.explain(d.runtime, error.NotFound, "no such file", .{}));
                return .ready(d.runtime, W.ShaderCompiled{ .bytecode = .from("bytes"), .messages = .from(&.{}), .registers = .from(&.{}) });
            }

            pub fn disassembleShader(d: *@This(), bytecode: []const u8) Skry.Promise(Disassembled) {
                return .ready(d.runtime, @as([]const u8, if (bytecode[0] == 3) "; SPIR-V" else "; DXIL"));
            }

            // Not asked here
            pub fn available(_: *@This()) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginListing))) {
                return .none;
            }
            pub fn games(_: *@This()) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginGame))) {
                return .none;
            }
            pub fn updateGameIds(_: *@This(), _: []const W.PluginGame) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginGame))) {
                return .none;
            }
            pub fn install(_: *@This(), _: []const u8) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) {
                return .none;
            }
            pub fn installNeeded(_: *@This(), _: []const W.Dependency) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) {
                return .none;
            }
            pub fn installPackage(_: *@This(), _: []const u8) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) {
                return .none;
            }
            pub fn update(_: *@This(), _: ?[]const u8) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) {
                return .none;
            }
            pub fn uninstall(_: *@This(), _: []const u8) Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) {
                return .none;
            }
            pub fn pluginWork(_: *@This()) Skry.Promise(W.PluginWork) {
                return .none;
            }
            pub fn pluginChanges(_: *@This(), _: u64) Skry.Promise(W.PluginsChanged) {
                return .none;
            }
            pub fn pluginsChanged(_: *@This()) Skry.Done {
                return .none;
            }

            pub fn join(_: *@This(), _: L.Session) Skry.Promise(L.Joined) {
                return .none;
            }

            pub fn setPlugin(_: *@This(), _: []const u8, _: bool) Skry.Done {
                return .none;
            }

            pub fn reloadPlugins(_: *@This(), _: ?[]const u8) Skry.Promise(W.PluginError) {
                return .none;
            }
        };
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var api: Api = try .init(a);
        defer api.deinit();
        var served: Daemon = .{ .runtime = h.runtime, .arena = .init(a) };
        defer served.arena.deinit();
        const daemon: L.Daemon = .from(&served);
        const p = &h.plugins[0];
        var files: Files = .{ .tasks = &p.tasks, .id = "example.first", .folder = "C:\\plugin", .about = null };
        var project: Project = .{ .a = a, .fibers = &h.fibers, .log = &h.log };
        defer project.deinit();
        var it: Shaders = .{ .things = &p.things, .files = &files, .plugin = "example.first", .api = &api, .daemon = &daemon };
        const s: W.Shaders = .from(&it);
        var source: W.ShaderSource = .{ .file = .from("fx/a.slang"), .entry = .from("psMain") };

        try testing.expectError(error.Unsupported, s.compile(source));
        h.display.graphics.api = .d3d8;
        try testing.expectError(error.Unsupported, s.compile(source));
        try testing.expectEqualStrings("can't compile shaders for d3d8", rt.explanation(h.runtime, error.Unsupported));
        h.display.graphics.api = .d3d10;
        const made = try s.compile(source);
        try testing.expectEqualStrings("bytes", made.bytecode.optional().?);
        try testing.expectEqualStrings("C:\\plugin\\fx\\a.slang", served.asked.file.slice());
        try testing.expectEqual(.dxbc, served.asked.target.get().?);
        try testing.expectEqualStrings("sm_4_0", served.asked.profile.slice());

        source.target = .from(.spirv);
        _ = try s.compile(source);
        try testing.expectEqual(.spirv, served.asked.target.get().?);
        source.entry = .from("gone");
        try testing.expectError(error.NotFound, s.compile(source));
        try testing.expectEqualStrings("no such file", rt.explanation(h.runtime, error.NotFound));

        try testing.expect(std.mem.find(u8, try s.disassemble(@import("lib_gpu").shaders.dxbc.psFlat), "ps_4_0") != null);
        try testing.expectError(error.Unsupported, s.disassemble("not one"));
        // Only the daemon can read these
        try testing.expectEqualStrings("; SPIR-V", try s.disassemble("\x03\x02\x23\x07"));
        try testing.expectEqualStrings("; DXIL", try s.disassemble("DXBC, but not one FXC reads"));

        source.file = .from("../a.slang");
        try testing.expectError(error.Failed, s.compile(source));

        // The project, which has no folder
        files.folder = null;
        files.project = &project;
        project.folder = try a.dupe(u8, "C:\\projects\\kai");
        source.entry = .from("psMain");
        try testing.expectError(error.Failed, s.compile(source));
        source.file = .from("fx/b.slang");
        _ = try s.compile(source);
        try testing.expectEqualStrings("C:\\projects\\kai\\fx\\b.slang", served.asked.file.slice());
    }

    test "the project's files are read from memory, and the rest from disk" {
        const Harness = @import("../Harness.zig");
        const io = testing.io;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        try tmp.dir.writeFile(io, .{ .sub_path = "a.slang", .data = "on disk" });
        var project: Project = .{ .a = testing.allocator, .fibers = &h.fibers, .log = &h.log };
        defer project.deinit();
        project.folder = try testing.allocator.dupe(u8, "C:\\projects\\kai");
        try project.write("fx/b.slang", "in memory");
        try testing.expectEqualStrings("in memory", try readFile(&project, h.runtime, io, a, "C:\\projects\\kai\\fx\\b.slang"));
        try testing.expectEqualStrings("on disk", try readFile(&project, h.runtime, io, a, try std.fs.path.join(a, &.{ root, "a.slang" })));
        try testing.expectError(error.NotFound, readFile(&project, h.runtime, io, a, "C:\\projects\\kai\\a.slang"));
        try testing.expectError(error.NotFound, readFile(&project, h.runtime, io, a, try std.fs.path.join(a, &.{ root, "b.slang" })));
    }
};

test {
    _ = tests;
}
