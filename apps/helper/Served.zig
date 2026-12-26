//! `Wraith.Link.Helper`, served to who started this.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const core = @import("shared_core");
const link = @import("shared_link");
const shaders = @import("shared_shaders");
const crash = @import("crash.zig");
const wraith = @import("wraith");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const L = link.Link;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Served = @This();

gpa: std.mem.Allocator,
io: std.Io,
runtime: rt.Runtime,
unit: core.Unit,

/// Running work.
group: std.Io.Group = .init,

/// Its other end's.
files: L.ShaderFiles = .none,

/// The shaders' DLLs', beside its own.
folder: []const u8,

/// Serves on stdin and stdout until the other end closes.
pub fn run(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io) !void {
    const conn: os.pipe.Connection = try .ofStdio();
    const exe = try os.Library.pathAlloc(null, a);
    var s: Served = .{ .gpa = gpa, .io = io, .runtime = .from(try skry_rt.Runtime.create(gpa)), .unit = try link.unit(gpa), .folder = try std.fs.path.join(a, &.{ std.fs.path.dirname(exe) orelse ".", "shaders" }) };
    const line = try core.Line.create(gpa, io, s.runtime, conn, &s.unit);
    const served = L.Helper.from(&s);
    try line.peer.serve(s.unit.decl("Wraith.Link.Helper"), .{ .self = @intFromPtr(served.self), .table = @intFromPtr(served.table) });
    const files = try line.peer.client(s.unit.decl("Wraith.Link.ShaderFiles"));
    s.files = .{ .self = @ptrFromInt(@as(usize, @intCast(files.self))), .table = @ptrFromInt(@as(usize, @intCast(files.table))) };
    try line.start();
    line.thread.?.join();
}

const Shader = skry.Result(W.ShaderError, W.ShaderCompiled);

pub fn compileShader(s: *Served, source: W.ShaderSource) Skry.Promise(Shader) {
    const pair = rt.make(s.runtime, Skry.Promise(Shader)) catch return .none;
    const copy = s.unit.copyOf("Wraith.ShaderSource", &source, rt.holding(&pair.resolver)) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    // Not included here, as what it includes is loaded on this thread
    s.group.concurrent(s.io, shaderLater, .{ s, @as(*const W.ShaderSource, @ptrCast(@alignCast(copy.value.ptr))), pair.resolver }) catch pair.resolver.fail(.internal);
    return pair.promise;
}

fn shaderLater(s: *Served, source: *const W.ShaderSource, resolver: rt.Resolver) void {
    defer skry_rt.letGo();
    rt.resolve(resolver, Shader.from(s.shader(rt.holding(&resolver), source.*)));
}

const Disassembled = skry.Result(W.ShaderError, skry.String);

pub fn disassembleShader(s: *Served, bytecode: []const u8) Skry.Promise(Disassembled) {
    const pair = rt.make(s.runtime, Skry.Promise(Disassembled)) catch return .none;
    const copy = rt.holding(&pair.resolver).dupe(u8, bytecode) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    s.group.concurrent(s.io, disassembleLater, .{ s, copy, pair.resolver }) catch pair.resolver.fail(.internal);
    return pair.promise;
}

fn disassembleLater(s: *Served, bytecode: []const u8, resolver: rt.Resolver) void {
    defer skry_rt.letGo();
    rt.resolve(resolver, Disassembled.from(s.textOf(rt.holding(&resolver), bytecode)));
}

fn textOf(s: *Served, a: std.mem.Allocator, bytecode: []const u8) W.ShaderError.Error!skry.String {
    if (builtin.cpu.arch != .x86_64) return rt.explain(s.runtime, error.Unsupported, "only the x64 helper can disassemble shaders", .{});
    return .from(shaders.disassemble(a, s.folder, bytecode) catch |err| return switch (err) {
        error.OutOfMemory => rt.explain(s.runtime, error.Failed, "out of memory", .{}),
        error.NotLoaded => rt.explain(s.runtime, error.Failed, "can't load what reads it from {s}", .{s.folder}),
        error.Unknown => rt.explain(s.runtime, error.Unsupported, "it isn't DXIL or SPIR-V", .{}),
        error.Broken => rt.explain(s.runtime, error.Failed, "its bytecode is broken", .{}),
    });
}

pub fn reportCrash(s: *Served, at: L.Crash) Skry.Promise(L.AfterCrash) {
    const pair = rt.make(s.runtime, Skry.Promise(L.AfterCrash)) catch return .none;
    const copy = s.unit.copyOf("Wraith.Link.Crash", &at, rt.holding(&pair.resolver)) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    // Not here, as the game may go while the player's asked
    s.group.concurrent(s.io, crashLater, .{ s, @as(*const L.Crash, @ptrCast(@alignCast(copy.value.ptr))), pair.resolver }) catch pair.resolver.fail(.internal);
    return pair.promise;
}

fn crashLater(s: *Served, at: *const L.Crash, resolver: rt.Resolver) void {
    const arena = s.gpa.create(std.heap.ArenaAllocator) catch return resolver.fail(.internal);
    arena.* = .init(s.gpa);
    rt.resolve(resolver, crash.run(s.gpa, arena.allocator(), s.io, at.*));
}

const Ended = Skry.Promise(L.DumpError);

pub fn dump(s: *Served, pid: u32, path: []const u8) Ended {
    const pair = rt.make(s.runtime, Ended) catch return .none;
    const copy = rt.holding(&pair.resolver).dupe(u8, path) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    s.group.concurrent(s.io, dumpLater, .{ s, pid, copy, pair.resolver }) catch pair.resolver.fail(.internal);
    return pair.promise;
}

fn dumpLater(s: *Served, pid: u32, path: []const u8, resolver: rt.Resolver) void {
    defer skry_rt.letGo();
    rt.resolve(resolver, L.DumpError.from(if (os.dump.writeOf(s.gpa, pid, path)) |_| {} else |err| rt.explain(s.runtime, error.Failed, "{s}", .{switch (err) {
        error.Unavailable => "can't load Windows' dbghelp.dll",
        error.CantOpenProcess => "it isn't running, or Windows won't allow it",
        error.BadPath, error.CantOpenFile => "can't write the file",
        error.DumpFailed => "Windows couldn't make the dump",
    }})));
}

fn readFile(context: *anyopaque, a: std.mem.Allocator, path: []const u8, why: *[]const u8) W.FilesError.Error![]const u8 {
    const s: *Served = @ptrCast(@alignCast(context));
    const data = rt.await(s.io, s.files.read(path)) catch |err| {
        if (rt.isFailure(err)) {
            why.* = @errorName(err);
            return error.Failed;
        }
        why.* = a.dupe(u8, rt.explanation(s.runtime, err)) catch "";
        return @errorCast(err);
    };
    return a.dupe(u8, data) catch error.Failed;
}

fn shader(s: *Served, a: std.mem.Allocator, source: W.ShaderSource) W.ShaderError.Error!W.ShaderCompiled {
    if (builtin.cpu.arch != .x86_64) return rt.explain(s.runtime, error.Unsupported, "only the x64 helper can compile shaders", .{});
    const compiler = shaders.Compiler.init(a, s.folder, s.folder) catch |err| return rt.explain(s.runtime, error.Failed, "can't load Slang from {s}: {t}", .{ s.folder, err });
    const made = compiler.compile(a, source, .{ .context = s, .read = readFile }) catch |err| return rt.explain(s.runtime, error.Failed, "{t}", .{err});
    return made.compiled();
}
