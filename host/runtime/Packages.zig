//! `Wraith.Plugins`' packages. Each is read or installed in its own task.

const std = @import("std");
const usage = @import("lib_usage");
const lib_files = @import("lib_files");
const core = @import("shared_core");
const folders = @import("shared_plugins");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Plugins = @import("Plugins.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const gpa = usage.heap.named("plugins");

pub const Result = skry.Result(W.PackageError, W.PluginPackage);
const Error = W.PackageError.Error;

/// `T` is `Result` to read the one at `path`, or the error alone to install it.
pub fn start(p: *Plugins, comptime T: type, path: []const u8) Skry.Promise(T) {
    const Job = struct {
        plugins: *Plugins,
        resolver: rt.Resolver,
        path: []const u8,

        fn run(j: *@This()) void {
            defer {
                gpa.free(j.path);
                gpa.destroy(j);
            }
            if (T == Result) {
                // What it points at is held with it
                const a = rt.holding(&j.resolver);
                return rt.resolve(j.resolver, Result.from(read(j.plugins, a, j.path) catch |err| return rt.resolve(j.resolver, Result.from(err))));
            }
            rt.resolve(j.resolver, W.PackageError.from(install(j.plugins, j.path)));
        }
    };
    const pair = rt.make(p.runtime, Skry.Promise(T)) catch return .none;
    const job = gpa.create(Job) catch {
        pair.resolver.fail(.internal);
        return pair.promise;
    };
    job.* = .{ .plugins = p, .resolver = pair.resolver, .path = gpa.dupe(u8, path) catch {
        gpa.destroy(job);
        pair.resolver.fail(.internal);
        return pair.promise;
    } };
    p.packages.start(p.host.fibers, job, Job.run) catch {
        gpa.free(job.path);
        gpa.destroy(job);
        pair.resolver.fail(.internal);
    };
    return pair.promise;
}

fn read(p: *Plugins, a: std.mem.Allocator, path: []const u8) Error!W.PluginPackage {
    const package = try open(p, a, path);
    const d = &package.definition;
    const files = a.alloc(W.FileData, package.files.len) catch |err| return explained(p, err, "");
    for (package.files, files) |from, *to| to.* = .{ .path = .from(from.path), .data = .from(from.data) };
    const installed: ?[]const u8 = if (folderOf(p, a) catch |err| return explained(p, err, "")) |folder| folders.Package.installed(a, p.host.api, p.host.fibers.io(), folder, d.id) catch |err| return explained(p, err, "") else null;
    return .{ .id = .from(d.id), .version = .from(d.version), .plugin = d.plugin.*, .files = .from(files), .installed = .from(installed) };
}

/// `files` as one at `path`. It's done in the caller's task, which theirs last for.
pub fn write(p: *Plugins, path: []const u8, files: []const W.FileData) Error!void {
    if (!std.fs.path.isAbsolute(path)) return needsWhole(p);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = a.alloc(lib_files.File, files.len) catch |err| return explained(p, err, "");
    for (files, all) |from, *to| to.* = .{ .path = from.path.slice(), .data = from.data.slice() };
    var why: []const u8 = "";
    const bytes = folders.Package.pack(a, p.host.api, all, &.{}, &why) catch |err| return explained(p, err, why);
    lib_files.writeOne(a, p.host.fibers.io(), path, bytes) catch |err| return rt.explain(p.runtime, error.Failed, "can't write {s}: {t}", .{ path, err });
}

fn install(p: *Plugins, path: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const package = try open(p, a, path);
    const id = package.definition.id;
    if (p.isBuiltIn(id)) return rt.explain(p.runtime, error.BuiltIn, "{s} comes with Wraith, so you can't install it", .{id});
    const folder = folderOf(p, a) catch |err| return explained(p, err, "");
    var why: []const u8 = "";
    package.install(a, p.host.fibers.io(), folder orelse return explained(p, error.Failed, "can't install it, the game isn't known"), &why) catch |err| return explained(p, err, why);
    p.host.log.print(.info, "wraith.plugins", "installed {s} {s}", .{ id, package.definition.version });
}

fn open(p: *Plugins, a: std.mem.Allocator, path: []const u8) Error!folders.Package {
    if (!std.fs.path.isAbsolute(path)) return needsWhole(p);
    var why: []const u8 = "";
    return folders.Package.read(a, p.host.api, p.host.fibers.io(), path, &why) catch |err| return explained(p, err, why);
}

fn needsWhole(p: *const Plugins) Error {
    return rt.explain(p.runtime, error.NotFound, "enter a full path, like C:\\games\\mine.wrp", .{});
}

/// The install folder, if known.
fn folderOf(p: *const Plugins, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const about = (p.host.about orelse return null).get();
    if (about.roaming.len == 0) return null;
    const roots: core.Roots = .{ .roaming = about.roaming.slice(), .local = about.local.slice() };
    return try roots.plugins(a);
}

fn explained(p: *const Plugins, err: folders.Package.Error, why: []const u8) Error {
    return switch (err) {
        error.OutOfMemory => rt.explain(p.runtime, error.Failed, "out of memory", .{}),
        error.Failed => rt.explain(p.runtime, error.Failed, "{s}", .{why}),
        error.NotFound => rt.explain(p.runtime, error.NotFound, "{s}", .{why}),
        error.NotAPlugin => rt.explain(p.runtime, error.NotAPlugin, "{s}", .{why}),
    };
}
