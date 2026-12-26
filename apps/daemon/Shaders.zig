//! Compiles and disassembles shaders in helper processes, and caches them until a compiler or source file changes.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const core = @import("shared_core");
const dyn = @import("skry_dyn");
const files = @import("lib_files");
const rt = @import("skry_rt_zig");
const L = @import("shared_link").Link;
const Helpers = @import("Helpers.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Shaders = @This();

const log = std.log.scoped(.daemon);
const cwd = std.Io.Dir.cwd;
const Error = W.ShaderError.Error;

/// How long one can take. Big ones can keep DXC busy for most of a minute.
const compile_s = 180;
const longest: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(compile_s), .clock = .awake } };

gpa: Allocator,
io: std.Io,
runtime: rt.Runtime,
unit: *const core.Unit,
roots: core.Roots,

helpers: *Helpers,

/// Helpers that can be started now: one for each of the CPU's threads.
free: std.Io.Semaphore,

/// Where a game's files are. It waits for the game.
pub const Files = struct {
    context: *anyopaque,

    /// Reads the file at `path`, like `Wraith.Link.Runtime.readShader`, in `a`. Any thread.
    read: *const fn (context: *anyopaque, a: Allocator, path: []const u8) W.FilesError.Error![]const u8,

    fn get(f: Files, a: Allocator, path: []const u8) W.FilesError.Error![]const u8 {
        return f.read(f.context, a, path);
    }
};

/// What it gives is in `a`, an arena. On a thread that may block.
pub fn compile(s: *Shaders, a: Allocator, from: Files, asked: W.ShaderSource) Error!W.ShaderCompiled {
    return s.find(a, from, asked) catch |err| switch (err) {
        error.NotFound, error.Unsupported, error.Failed => |e| e,
        error.Unexpected => rt.explain(s.runtime, error.Failed, "Windows gave no reason", .{}),
        error.OutOfMemory => rt.explain(s.runtime, error.Failed, "out of memory", .{}),
    };
}

fn find(s: *Shaders, a: Allocator, from: Files, asked: W.ShaderSource) (Error || error{OutOfMemory})!W.ShaderCompiled {
    var source = asked;
    const path = asked.file.slice();
    if (asked.code.optional() == null) source.code = .from(from.get(a, path) catch |err| {
        const why = try a.dupe(u8, rt.explanation(s.runtime, err));
        return if (err == error.NotFound) rt.explain(s.runtime, error.NotFound, "{s}", .{why}) else rt.explain(s.runtime, error.Failed, "{s}", .{why});
    });
    const compilers = try s.compilersNow(a);
    const saved_at = try s.placeOf(a, asked);
    if (try s.saved(a, from, saved_at, source, compilers)) |x| return x;

    var given: Given = .{ .shaders = s, .from = from, .path = path, .code = source.code.slice(), .arena = .init(s.gpa) };
    defer given.arena.deinit();
    const compiled = try s.make(a, &given, source);
    if (compiled.bytecode.optional() != null) {
        const made_of = try a.alloc(L.SavedShaderFile, given.files.items.len + 1);
        made_of[0] = .{ .path = .from(path), .hash = .from(try hashOf(a, given.code)) };
        @memcpy(made_of[1..], given.files.items);
        const x: L.SavedShader = .{ .compilers = .from(compilers), .files = .from(made_of), .compiled = compiled };
        files.writeOne(s.io, saved_at, try s.json(a, "Wraith.Link.SavedShader", &x)) catch |err| log.warn("can't save the shader {s} in {s}: {t}", .{ asked.entry.slice(), path, err });
    }
    return compiled;
}

/// `Wraith.Link.ShaderFiles` for one being compiled, on its helper's line's thread.
const Given = struct {
    shaders: *Shaders,
    from: Files,
    path: []const u8,
    code: []const u8,
    arena: std.heap.ArenaAllocator,

    /// Every other file it used, as it was then.
    files: std.ArrayList(L.SavedShaderFile) = .empty,

    const Data = skry.Result(W.FilesError, skry.ConstSlice(u8));

    pub fn read(g: *Given, path: []const u8) Skry.Promise(Data) {
        const runtime = g.shaders.runtime;
        const data = g.get(g.arena.allocator(), path) catch |err| return .ready(runtime, if (err == error.OutOfMemory) error.Failed else @as(W.FilesError.Error, @errorCast(err)));
        const pair = rt.make(runtime, Skry.Promise(Data)) catch return .none;
        const held = rt.holding(&pair.resolver).dupe(u8, data) catch {
            pair.resolver.fail(.internal);
            return pair.promise;
        };
        rt.resolve(pair.resolver, Data.from(@as(skry.ConstSlice(u8), .from(held))));
        return pair.promise;
    }

    fn get(g: *Given, a: Allocator, path: []const u8) (W.FilesError.Error || error{OutOfMemory})![]const u8 {
        if (os.path.same(path, g.path)) return g.code;
        const data = try g.from.get(a, path);
        try g.files.append(a, .{ .path = .from(try a.dupe(u8, path)), .hash = .from(try hashOf(a, data)) });
        return data;
    }
};

fn hashOf(a: Allocator, data: []const u8) error{OutOfMemory}![]const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &hash, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

/// The cache path for `asked`. Ignores its code, so an edited file only has one.
fn placeOf(s: *Shaders, a: Allocator, asked: W.ShaderSource) error{ OutOfMemory, Failed }![]const u8 {
    var key = asked;
    key.code = .from(null);
    const hash = try hashOf(a, try s.json(a, "Wraith.ShaderSource", &key));
    return std.fs.path.join(a, &.{ try s.roots.shaders(a), try std.mem.concat(a, u8, &.{ hash, ".json" }) });
}

/// The current version of each compiler DLL, including Windows' own.
fn compilersNow(s: *Shaders, a: Allocator) error{OutOfMemory}![]const u8 {
    const windows = (os.process.envAlloc(a, "SystemRoot") catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null) orelse "C:\\Windows";
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const []const u8{ &.{ s.helpers.utils, "shaders", "slang-compiler.dll" }, &.{ s.helpers.utils, "shaders", "dxcompiler.dll" }, &.{ windows, "System32", "d3dcompiler_47.dll" } }) |parts| {
        const stat = cwd().statFile(s.io, try std.fs.path.join(a, parts), .{}) catch {
            try out.print(a, "{s} none;", .{parts[parts.len - 1]});
            continue;
        };
        try out.print(a, "{s} {d} {d};", .{ parts[parts.len - 1], stat.size, stat.mtime.toNanoseconds() });
    }
    return out.items;
}

/// Null if it isn't cached or something it used has changed.
fn saved(s: *Shaders, a: Allocator, from: Files, at: []const u8, source: W.ShaderSource, compilers: []const u8) error{OutOfMemory}!?W.ShaderCompiled {
    const text = cwd().readFileAlloc(s.io, at, a, .unlimited) catch return null;
    const value = dyn.json.read(a, &s.unit.unit, s.unit.variant, s.unit.typeOf("Wraith.Link.SavedShader"), text, null) catch return null;
    const x: *const L.SavedShader = @ptrCast(@alignCast(value.ptr));
    if (!std.mem.eql(u8, x.compilers.slice(), compilers)) return null;
    for (x.files.slice()) |f| {
        const now = if (os.path.same(f.path.slice(), source.file.slice())) source.code.slice() else from.get(a, f.path.slice()) catch return null;
        if (!std.mem.eql(u8, f.hash.slice(), try hashOf(a, now))) return null;
    }
    return x.compiled;
}

fn json(s: *Shaders, a: Allocator, name: []const u8, x: anytype) error{ OutOfMemory, Failed }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    dyn.json.write(&out.writer, .at(&s.unit.unit, s.unit.variant, s.unit.typeOf(name), @ptrCast(@constCast(x))), .{}) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else error.Failed;
    return out.written();
}

/// Compiles it in a new helper.
fn make(s: *Shaders, a: Allocator, given: *Given, source: W.ShaderSource) (Error || error{OutOfMemory})!W.ShaderCompiled {
    s.free.waitUncancelable(s.io);
    defer s.free.post(s.io);
    const helper = try s.helpers.start(.x64, .from(given));
    defer helper.end();
    const compiled = rt.awaitFor(s.io, helper.calls.compileShader(source), longest) catch |err| {
        if (!rt.isFailure(err)) return @errorCast(err);
        return s.failure(&helper, err, "compiling {s} in {s}", .{ source.entry.slice(), source.file.slice() });
    };
    const copy = s.unit.copyOf("Wraith.ShaderCompiled", &compiled, a) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    return @as(*const W.ShaderCompiled, @ptrCast(@alignCast(copy.value.ptr))).*;
}

/// DXIL or SPIR-V as text, in `a`. On a thread that may block.
pub fn disassemble(s: *Shaders, a: Allocator, bytecode: []const u8) Error!skry.String {
    s.free.waitUncancelable(s.io);
    defer s.free.post(s.io);
    const helper = s.helpers.start(.x64, .none) catch |err| return if (err == error.OutOfMemory) rt.explain(s.runtime, error.Failed, "out of memory", .{}) else error.Failed;
    defer helper.end();
    const text = rt.awaitFor(s.io, helper.calls.disassembleShader(bytecode), longest) catch |err| {
        if (!rt.isFailure(err)) return @errorCast(err);
        return s.failure(&helper, err, "disassembling a shader of {d} bytes", .{bytecode.len});
    };
    return .from(a.dupe(u8, text) catch return rt.explain(s.runtime, error.Failed, "out of memory", .{}));
}

/// Why `helper` never answered, while `doing` something.
fn failure(s: *Shaders, helper: *const Helpers.Helper, err: anyerror, comptime doing: []const u8, what: anytype) Error {
    if (err == error.Timeout) return s.refuse(doing ++ " took over {d} s", what ++ .{compile_s});
    if (s.helpers.closed) return s.refuse("Wraith is stopping", .{});
    if (os.process.exitsWithin(helper.process.pid, 1000)) if (helper.process.exitCode()) |code| return s.refuse("the compiler crashed " ++ doing ++ ", with 0x{x}", what ++ .{code});
    return s.refuse(doing ++ " failed: {t}", what ++ .{err});
}

fn refuse(s: *Shaders, comptime fmt: []const u8, args: anytype) Error {
    log.warn(fmt, args);
    return rt.explain(s.runtime, error.Failed, fmt, args);
}
