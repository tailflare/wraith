//! `Wraith.Files`: files in the plugin's, game's or player's folders. Uses `Fibers.io`, like everything in the host.

const std = @import("std");
const os = @import("lib_os");
const files = @import("lib_files");
const usage = @import("lib_usage");
const core = @import("shared_core");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const About = @import("../About.zig");
const Answers = @import("../game/Answers.zig");
const Bytes = @import("Bytes.zig");
const jobs = @import("../jobs.zig");
const Picking = @import("Picking.zig");
const Project = @import("../player/Project.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Files = @This();

const Error = W.FilesError.Error;
const Allocator = std.mem.Allocator;
const gpa = usage.heap.named("files");

tasks: *Tasks,

/// Null in tests, with nobody to ask.
things: ?*Things = null,

/// Whose `data` and the rest are.
id: []const u8,

/// Where it's installed, if it is.
folder: ?[]const u8,

/// If it's the project's code, which `plugin` is in, as it is in memory.
project: ?*Project = null,

/// Null in tests, with nowhere but whole paths and its own folder.
about: ?*About,

fn io(f: *const Files) std.Io {
    return f.tasks.fibers.io();
}

// `Wraith.Files`

pub fn fullPath(f: *Files, from: W.FilesFrom, path: []const u8) W.FilesError.Error![]const u8 {
    const a = Answers.fresh() catch return error.Failed;
    const full = f.resolved(a, from, path) catch |err| return f.explained(err);
    return full;
}

pub fn read(f: *Files, from: W.FilesFrom, path: []const u8) Error!Skry.Blob {
    return jobs.wait(f.tasks, Error, f.readAsync(from, path));
}

pub fn readAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, Skry.Blob)) {
    return f.start(skry.Result(W.FilesError, Skry.Blob), .{ from, path }, readAt);
}

pub fn write(f: *Files, from: W.FilesFrom, path: []const u8, data: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.writeAsync(from, path, data));
}

pub fn writeAsync(f: *Files, from: W.FilesFrom, path: []const u8, data: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path, data }, writeAt);
}

pub fn append(f: *Files, from: W.FilesFrom, path: []const u8, data: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.appendAsync(from, path, data));
}

pub fn appendAsync(f: *Files, from: W.FilesFrom, path: []const u8, data: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path, data }, appendAt);
}

pub fn open(f: *Files, from: W.FilesFrom, path: []const u8) Error!W.ByteReader {
    return jobs.wait(f.tasks, Error, f.openAsync(from, path));
}

pub fn openAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, W.ByteReader)) {
    return f.start(skry.Result(W.FilesError, W.ByteReader), .{ from, path }, openAt);
}

pub fn create(f: *Files, from: W.FilesFrom, path: []const u8) Error!W.ByteWriter {
    return jobs.wait(f.tasks, Error, f.createAsync(from, path));
}

pub fn createAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, W.ByteWriter)) {
    return f.start(skry.Result(W.FilesError, W.ByteWriter), .{ from, path }, createAt);
}

pub fn list(f: *Files, from: W.FilesFrom, path: []const u8) Error![]const W.FileInfo {
    return jobs.wait(f.tasks, Error, f.listAsync(from, path));
}

pub fn listAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, skry.ConstSlice(W.FileInfo))) {
    return f.start(skry.Result(W.FilesError, skry.ConstSlice(W.FileInfo)), .{ from, path }, listAt);
}

pub fn info(f: *Files, from: W.FilesFrom, path: []const u8) Error!W.FileInfo {
    return jobs.wait(f.tasks, Error, f.infoAsync(from, path));
}

pub fn infoAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, W.FileInfo)) {
    return f.start(skry.Result(W.FilesError, W.FileInfo), .{ from, path }, infoAt);
}

pub fn remove(f: *Files, from: W.FilesFrom, path: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.removeAsync(from, path));
}

pub fn removeAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path }, removeAt);
}

pub fn move(f: *Files, from: W.FilesFrom, path: []const u8, to: W.FilesFrom, to_path: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.moveAsync(from, path, to, to_path));
}

pub fn moveAsync(f: *Files, from: W.FilesFrom, path: []const u8, to: W.FilesFrom, to_path: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path, to, to_path }, moveAt);
}

pub fn makeFolder(f: *Files, from: W.FilesFrom, path: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.makeFolderAsync(from, path));
}

pub fn makeFolderAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path }, makeFolderAt);
}

pub fn version(f: *Files, from: W.FilesFrom, path: []const u8) Error!W.FileVersion {
    return jobs.wait(f.tasks, Error, f.versionAsync(from, path));
}

pub fn versionAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, W.FileVersion)) {
    return f.start(skry.Result(W.FilesError, W.FileVersion), .{ from, path }, versionAt);
}

pub fn readZip(f: *Files, from: W.FilesFrom, path: []const u8) Error![]const W.FileData {
    return jobs.wait(f.tasks, Error, f.readZipAsync(from, path));
}

pub fn readZipAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(skry.Result(W.FilesError, skry.ConstSlice(W.FileData))) {
    return f.start(skry.Result(W.FilesError, skry.ConstSlice(W.FileData)), .{ from, path }, readZipAt);
}

pub fn writeZip(f: *Files, from: W.FilesFrom, path: []const u8, these: []const W.FileData) Error!void {
    return jobs.wait(f.tasks, Error, f.writeZipAsync(from, path, these));
}

pub fn writeZipAsync(f: *Files, from: W.FilesFrom, path: []const u8, these: []const W.FileData) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path, these }, writeZipAt);
}

pub fn show(f: *Files, from: W.FilesFrom, path: []const u8) Error!void {
    return jobs.wait(f.tasks, Error, f.showAsync(from, path));
}

pub fn showAsync(f: *Files, from: W.FilesFrom, path: []const u8) Skry.Promise(W.FilesError) {
    return f.start(W.FilesError, .{ from, path }, showAt);
}

pub fn pickPath(f: *Files, options: W.PathOptions) Error!?[]const u8 {
    const path = try jobs.wait(f.tasks, Error, f.pickPathAsync(options));
    // Awaited, a null one is empty
    return if (path.len > 0) path else null;
}

pub fn pickPathAsync(f: *Files, options: W.PathOptions) Picking.Asked.Promise {
    return Picking.Asked.start(f, options);
}

const Call = struct {
    files: *Files,

    /// For while it runs.
    a: Allocator,

    /// For what its result points at.
    held: Allocator,
};

fn start(f: *Files, comptime R: type, args: anytype, comptime work: anytype) Skry.Promise(R) {
    const Args = @TypeOf(args);
    return jobs.start(f.tasks, R, null, .{ f, args }, struct {
        fn run(x: *Files, given: Args, held: Allocator) R {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const c: Call = .{ .files = x, .a = arena.allocator(), .held = held };
            const done = @call(.auto, work, .{c} ++ given) catch |err| return .from(x.explained(err));
            return if (@TypeOf(done) == void) @fromBackingInt(0) else .from(done);
        }
    }.run);
}

// Where they are

/// The folder `from` is.
fn base(f: *const Files, a: Allocator, from: W.FilesFrom) ![]const u8 {
    return (if (from == .plugin) f.folder orelse (if (f.project) |p| p.folder else null) else if (from == .pictures) try os.shell.folderAlloc(a, .pictures) else if (f.about) |about| try f.baseIn(a, from, about.get()) else null) orelse
        rt.explain(f.tasks.runtime, error.InvalidPath, "no {s} folder here", .{std.enums.tagName(W.FilesFrom, from) orelse "such"});
}

fn baseIn(f: *const Files, a: Allocator, from: W.FilesFrom, about: W.About) !?[]const u8 {
    if (from == .game) return std.fs.path.dirname(about.exe.slice());
    // Not until it's joined
    if (about.roaming.slice().len == 0) return null;
    const roots: core.Roots = .{ .roaming = about.roaming.slice(), .local = about.local.slice() };
    return switch (from) {
        .data => try roots.pluginData(a, f.id, null),
        .gameData => try roots.pluginData(a, f.id, (about.install.get() orelse return null).id.slice()),
        .cache => try roots.pluginCache(a, f.id),
        else => null,
    };
}

/// A whole one, however it's given.
pub fn resolved(f: *const Files, a: Allocator, from: W.FilesFrom, path: []const u8) ![]const u8 {
    if (path.len == 0) return rt.explain(f.tasks.runtime, error.InvalidPath, "the path is empty", .{});
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(a, &.{path});
    const in = try f.base(a, from);
    const full = try std.fs.path.resolve(a, &.{ in, path });
    const inside = std.ascii.startsWithIgnoreCase(full, in) and (full.len == in.len or std.fs.path.isSep(full[in.len]));
    if (!inside) return rt.explain(f.tasks.runtime, error.InvalidPath, "{s} is outside {s}", .{ path, in });
    return full;
}

/// A path in the project, as it has them. Null if `path` isn't in it. Empty for all of it.
fn inProject(f: *const Files, a: Allocator, from: W.FilesFrom, path: []const u8) !?struct { *Project, []const u8 } {
    const p = f.project orelse return null;
    if (from != .plugin or path.len == 0 or std.fs.path.isAbsolute(path)) return null;
    const root = "C:\\project";
    const full = try std.fs.path.resolve(a, &.{ root, path });
    if (full.len != root.len and !os.path.within(root, full)) return rt.explain(f.tasks.runtime, error.InvalidPath, "{s} is outside the project", .{path});
    const said = try a.dupe(u8, std.mem.trimStart(u8, full[root.len..], "\\"));
    std.mem.replaceScalar(u8, said, '\\', '/');
    if (try p.spelled(a, said)) |file| return .{ p, file };
    // Perhaps a folder, whatever its case
    for (try p.list(a, "", "")) |one| if (one.len > said.len and one[said.len] == '/' and std.ascii.startsWithIgnoreCase(one, said)) return .{ p, one[0..said.len] };
    return .{ p, said };
}

/// Why it has no file at `path`.
fn notThere(p: *Project, a: Allocator, path: []const u8) error{ OutOfMemory, IsDir, FileNotFound } {
    const under = p.list(a, path, "") catch |err| return err;
    return if (path.len == 0 or under.len > 0) error.IsDir else error.FileNotFound;
}

/// All of a file.
fn bytesOf(c: Call, from: W.FilesFrom, path: []const u8) ![]const u8 {
    if (try c.files.inProject(c.a, from, path)) |x| return x[0].read(c.a, x[1]) catch |err| return if (err == error.NotFound) notThere(x[0], c.a, x[1]) else err;
    return cwd().readFileAlloc(c.files.io(), try c.files.resolved(c.a, from, path), c.a, .unlimited);
}

/// `err` as the API's error, with an explanation where needed.
fn explained(f: *const Files, err: anyerror) Error {
    const r = f.tasks.runtime;
    return switch (err) {
        error.InvalidPath => error.InvalidPath,
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists => error.Exists,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.FileBusy, error.SharingViolation => error.Denied,
        error.IsDir, error.NotDir => error.WrongKind,
        error.DirNotEmpty => error.NotEmpty,
        error.BadPathName, error.NameTooLong => rt.explain(r, error.InvalidPath, "not a valid file name", .{}),
        error.BadZip => rt.explain(r, error.Failed, "not a valid zip", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        // Explained already
        error.Failed => error.Failed,
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

// File operations

const cwd = std.Io.Dir.cwd;

fn readAt(c: Call, from: W.FilesFrom, path: []const u8) !Skry.Blob {
    if (try c.files.inProject(c.a, from, path) != null) {
        const data = try bytesOf(c, from, path);
        const blob = c.files.tasks.runtime.blob(data.len);
        if (blob.owner.table == null) return error.OutOfMemory;
        @memcpy(@constCast(blob.bytes.slice()), data);
        return blob;
    }
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    const file = try cwd().openFile(on, full, .{});
    defer file.close(on);
    const stat = try file.stat(on);
    if (stat.kind == .directory) return error.IsDir;
    var blob = c.files.tasks.runtime.blob(std.math.cast(usize, stat.size) orelse return error.OutOfMemory);
    if (blob.owner.table == null) return error.OutOfMemory;
    errdefer blob.owner.drop();
    // It can be shorter by now
    const there = try file.readPositionalAll(on, @constCast(blob.bytes.slice()), 0);
    blob.bytes = .from(blob.bytes.slice()[0..there]);
    return blob;
}

fn writeAt(c: Call, from: W.FilesFrom, path: []const u8, data: []const u8) !void {
    if (try c.files.inProject(c.a, from, path)) |x| return x[0].write(x[1], data) catch |err| return badName(err);
    return files.writeOne(c.files.io(), try c.files.resolved(c.a, from, path), data);
}

/// A file that's open for its reader.
const OpenFile = struct {
    file: std.Io.File,
    len: u64,

    pub fn size(o: *const OpenFile) ?u64 {
        return o.len;
    }

    pub fn close(o: *OpenFile, things: *Things) void {
        o.file.close(Bytes.ioOf(things));
    }

    pub fn readInto(o: *OpenFile, things: *Things, offset: u64, into: []u8) Bytes.Error!usize {
        return o.file.readPositionalAll(Bytes.ioOf(things), into, offset) catch |err| Bytes.explained(things, err);
    }
};

fn openAt(c: Call, from: W.FilesFrom, path: []const u8) !W.ByteReader {
    const things = c.files.things orelse return error.NoPlugin;
    if (try c.files.inProject(c.a, from, path) != null) {
        const data = try bytesOf(c, from, path);
        return Bytes.Reader(Bytes.OfBlob).create(things, .{ .blob = try Bytes.blobOf(things, data) });
    }
    const on = c.files.io();
    const file = try cwd().openFile(on, try c.files.resolved(c.a, from, path), .{});
    const stat = file.stat(on) catch |err| {
        file.close(on);
        return err;
    };
    if (stat.kind == .directory) {
        file.close(on);
        return error.IsDir;
    }
    return Bytes.Reader(OpenFile).create(things, .{ .file = file, .len = stat.size });
}

/// A file written beside the one it replaces once it's finished.
const NewFile = struct {
    /// Null once it's closed.
    file: ?std.Io.File,

    at: u64 = 0,

    /// Both `gpa`'s.
    part: []const u8,
    full: []const u8,

    fn open(on: std.Io, folder: []const u8, full: []const u8) !NewFile {
        const part = try std.fmt.allocPrint(gpa, "{s}\\.{s}.{d}-{d}.part", .{ folder, std.fs.path.basename(full), std.os.windows.GetCurrentProcessId(), parts.fetchAdd(1, .monotonic) });
        errdefer gpa.free(part);
        const copy = try gpa.dupe(u8, full);
        errdefer gpa.free(copy);
        return .{ .file = try cwd().createFile(on, part, .{}), .part = part, .full = copy };
    }

    pub fn write(n: *NewFile, things: *Things, data: []const u8) Bytes.Error!void {
        n.file.?.writePositionalAll(Bytes.ioOf(things), data, n.at) catch |err| return Bytes.explained(things, err);
        n.at += data.len;
    }

    pub fn finish(n: *NewFile, things: *Things) Bytes.Error!void {
        const on = Bytes.ioOf(things);
        n.file.?.close(on);
        n.file = null;
        cwd().rename(n.part, cwd(), n.full, on) catch |err| {
            cwd().deleteFile(on, n.part) catch {};
            return Bytes.explained(things, err);
        };
    }

    pub fn close(n: *NewFile, things: *Things) void {
        const on = Bytes.ioOf(things);
        if (n.file) |file| {
            file.close(on);
            cwd().deleteFile(on, n.part) catch {};
        }
        gpa.free(n.part);
        gpa.free(n.full);
    }
};

/// Gathered for a file of the project, which is in memory.
const NewInProject = struct {
    project: *Project,

    /// `gpa`'s.
    path: []const u8,

    data: std.ArrayList(u8) = .empty,

    pub fn write(n: *NewInProject, things: *Things, data: []const u8) Bytes.Error!void {
        n.data.appendSlice(gpa, data) catch |err| return Bytes.explained(things, err);
    }

    pub fn finish(n: *NewInProject, things: *Things) Bytes.Error!void {
        n.project.write(n.path, n.data.items) catch |err| return if (err == error.InvalidPath) rt.explain(things.tasks.runtime, error.Failed, "not a valid file name", .{}) else Bytes.explained(things, err);
    }

    pub fn close(n: *NewInProject, _: *Things) void {
        n.data.deinit(gpa);
        gpa.free(n.path);
    }
};

/// For each one's own name while it's written.
var parts: os.atomic.Value(u32) = .init(0);

fn createAt(c: Call, from: W.FilesFrom, path: []const u8) !W.ByteWriter {
    const things = c.files.things orelse return error.NoPlugin;
    if (try c.files.inProject(c.a, from, path)) |x| return Bytes.Writer(NewInProject).create(things, .{ .project = x[0], .path = try gpa.dupe(u8, x[1]) });
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    const stat: ?std.Io.File.Stat = cwd().statFile(on, full, .{}) catch |err| if (err == error.FileNotFound) null else return err;
    if (stat) |s| if (s.kind == .directory) return error.IsDir;
    const folder = std.fs.path.dirname(full) orelse full;
    try cwd().createDirPath(on, folder);
    return Bytes.Writer(NewFile).create(things, try .open(on, folder, full));
}

fn badName(err: error{ OutOfMemory, InvalidPath }) error{ OutOfMemory, BadPathName } {
    return if (err == error.InvalidPath) error.BadPathName else error.OutOfMemory;
}

fn appendAt(c: Call, from: W.FilesFrom, path: []const u8, data: []const u8) !void {
    if (try c.files.inProject(c.a, from, path)) |x| return x[0].append(x[1], data) catch |err| return badName(err);
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    try cwd().createDirPath(on, std.fs.path.dirname(full) orelse full);
    // Read too, which asking how big it is needs
    const file = try cwd().createFile(on, full, .{ .truncate = false, .read = true });
    defer file.close(on);
    try file.writePositionalAll(on, data, (try file.stat(on)).size);
}

fn listAt(c: Call, from: W.FilesFrom, path: []const u8) !skry.ConstSlice(W.FileInfo) {
    if (try c.files.inProject(c.a, from, path)) |x| return listProject(c, x[0], x[1]);
    const on = c.files.io();
    var dir = try cwd().openDir(on, try c.files.resolved(c.a, from, path), .{ .iterate = true });
    defer dir.close(on);
    var out: std.ArrayList(W.FileInfo) = .empty;
    for (try os.folder.entriesAlloc(c.held, dir)) |e| {
        // A link is its target, if it exists
        if (e.is_link) {
            if (dir.statFile(on, e.name, .{})) |stat| try out.append(c.a, infoOf(e.name, stat)) else |_| {}
        } else try out.append(c.a, .{ .name = .from(e.name), .isFolder = e.is_folder, .size = e.size, .modified = e.modified });
    }
    return sorted(c, out.items);
}

fn sorted(c: Call, all: []W.FileInfo) !skry.ConstSlice(W.FileInfo) {
    std.mem.sort(W.FileInfo, all, {}, struct {
        fn before(_: void, x: W.FileInfo, y: W.FileInfo) bool {
            return std.ascii.orderIgnoreCase(x.name.slice(), y.name.slice()) == .lt;
        }
    }.before);
    return .from(try c.held.dupe(W.FileInfo, all));
}

fn listProject(c: Call, p: *Project, folder: []const u8) !skry.ConstSlice(W.FileInfo) {
    var out: std.array_hash_map.String(W.FileInfo) = .empty;
    for (try p.list(c.a, "", "")) |path| {
        if (folder.len > 0 and !(path.len > folder.len and path[folder.len] == '/' and std.mem.startsWith(u8, path, folder))) continue;
        const rest = path[if (folder.len > 0) folder.len + 1 else 0..];
        const end = std.mem.findScalar(u8, rest, '/');
        const name = try c.held.dupe(u8, rest[0 .. end orelse rest.len]);
        // Removed since it was listed
        const size = if (end == null) (p.read(c.a, path) catch |err| if (err == error.NotFound) continue else return err).len else 0;
        try out.put(c.a, name, .{ .name = .from(name), .isFolder = end != null, .size = size, .modified = 0 });
    }
    if (out.count() == 0 and folder.len > 0) return if (try p.spelled(c.a, folder) != null) error.NotDir else error.FileNotFound;
    return sorted(c, out.values());
}

fn infoAt(c: Call, from: W.FilesFrom, path: []const u8) !W.FileInfo {
    if (try c.files.inProject(c.a, from, path)) |x| {
        const name: skry.String = .from(try c.held.dupe(u8, std.fs.path.basename(x[1])));
        const data = x[0].read(c.a, x[1]) catch |err| switch (if (err == error.NotFound) notThere(x[0], c.a, x[1]) else err) {
            error.IsDir => return .{ .name = name, .isFolder = true, .size = 0, .modified = 0 },
            else => |e| return e,
        };
        return .{ .name = name, .isFolder = false, .size = data.len, .modified = 0 };
    }
    const full = try c.files.resolved(c.a, from, path);
    return infoOf(try c.held.dupe(u8, std.fs.path.basename(full)), try cwd().statFile(c.files.io(), full, .{}));
}

fn infoOf(name: []const u8, stat: std.Io.File.Stat) W.FileInfo {
    return .{ .name = .from(name), .isFolder = stat.kind == .directory, .size = stat.size, .modified = @intCast(@divFloor(stat.mtime.toNanoseconds(), std.time.ns_per_ms)) };
}

fn removeAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
    if (try c.files.inProject(c.a, from, path)) |x| {
        if (try x[0].spelled(c.a, x[1]) != null) return x[0].remove(x[1]);
        const why = notThere(x[0], c.a, x[1]);
        return if (why == error.IsDir) error.DirNotEmpty else why;
    }
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    const stat = try cwd().statFile(on, full, .{});
    if (stat.kind == .directory) try cwd().deleteDir(on, full) else try cwd().deleteFile(on, full);
}

/// In, into or out of the project. A folder can't go into it from disk.
fn moveProject(c: Call, from: W.FilesFrom, path: []const u8, to: W.FilesFrom, to_path: []const u8) !void {
    if (infoAt(c, to, to_path)) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    const data = bytesOf(c, from, path) catch |err| {
        const p, const folder = if (err == error.IsDir) try c.files.inProject(c.a, from, path) orelse return err else return err;
        if (folder.len == 0) return err;
        for (try p.list(c.a, folder, "")) |inner| {
            try writeAt(c, to, try std.mem.concat(c.a, u8, &.{ to_path, inner[folder.len..] }), try p.read(c.a, inner));
            p.remove(inner);
        }
        return;
    };
    try writeAt(c, to, to_path, data);
    return removeAt(c, from, path);
}

fn moveAt(c: Call, from: W.FilesFrom, path: []const u8, to: W.FilesFrom, to_path: []const u8) !void {
    if (try c.files.inProject(c.a, from, path) != null or try c.files.inProject(c.a, to, to_path) != null) return moveProject(c, from, path, to, to_path);
    const on = c.files.io();
    const before = try c.files.resolved(c.a, from, path);
    const after = try c.files.resolved(c.a, to, to_path);
    if (cwd().statFile(on, after, .{})) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    try cwd().createDirPath(on, std.fs.path.dirname(after) orelse after);
    try cwd().rename(before, cwd(), after, on);
}

fn makeFolderAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
    // The project's are there once they have a file
    if (try c.files.inProject(c.a, from, path) != null) return;
    try cwd().createDirPath(c.files.io(), try c.files.resolved(c.a, from, path));
}

fn versionAt(c: Call, from: W.FilesFrom, path: []const u8) !W.FileVersion {
    const full = try c.files.resolved(c.a, from, path);
    _ = try cwd().statFile(c.files.io(), full, .{});
    const said = try os.version.fileInfo(c.held, full) orelse return .{ .version = .empty, .description = .empty, .product = .empty, .company = .empty };
    return .{
        .version = if (said.versions) |v| .from(try std.fmt.allocPrint(c.held, "{f}", .{v.file})) else .empty,
        .description = .from(said.description),
        .product = .from(said.product_name),
        .company = .from(said.company_name),
    };
}

fn readZipAt(c: Call, from: W.FilesFrom, path: []const u8) !skry.ConstSlice(W.FileData) {
    const there = try files.zip.read(c.held, try bytesOf(c, from, path));
    const all = try c.held.alloc(W.FileData, there.len);
    for (there, all) |one, *to| to.* = .{ .path = .from(one.path), .data = .from(one.data) };
    return .from(all);
}

fn writeZipAt(c: Call, from: W.FilesFrom, path: []const u8, these: []const W.FileData) !void {
    const all = try c.a.alloc(files.File, these.len);
    for (these, all) |one, *to| to.* = .{ .path = one.path.slice(), .data = one.data.slice() };
    return writeAt(c, from, path, try files.zip.write(c.a, all, .stored));
}

fn showAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
    const full = try c.files.resolved(c.a, from, path);
    _ = try cwd().statFile(c.files.io(), full, .{});
    return os.process.showFile(c.a, full);
}

const tests = struct {
    const testing = std.testing;

    test "files are written whole, added to, read, listed, moved and removed, inside where they're from" {
        const Harness = @import("../Harness.zig");
        const on = testing.io;
        const a = testing.allocator;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(on, ".", a);
        defer a.free(root);
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var it: Files = .{ .tasks = &h.plugins[0].tasks, .id = "example.first", .folder = root, .about = null };
        const f: W.Files = .from(&it);

        try f.write(.plugin, "saves/a.txt", "one");
        try f.append(.plugin, "saves/a.txt", " two");
        const blob = try f.read(.plugin, "saves/a.txt");
        defer blob.owner.drop();
        try testing.expectEqualStrings("one two", blob.bytes.slice());
        const all = (try f.list(.plugin, "saves"));
        try testing.expectEqual(1, all.len);
        try testing.expectEqualStrings("a.txt", all[0].name.slice());
        try testing.expectEqual(7, all[0].size);
        const modified = all[0].modified;
        const one = try f.info(.plugin, "saves/a.txt");
        try testing.expectEqual(one.modified, modified);
        const folders = (try f.list(.plugin, "."));
        try testing.expectEqual(1, folders.len);
        try testing.expect(folders[0].isFolder);

        try testing.expectError(error.WrongKind, f.read(.plugin, "saves"));
        try testing.expectError(error.NotEmpty, f.remove(.plugin, "saves"));
        try testing.expectError(error.Exists, f.move(.plugin, "saves/a.txt", .plugin, "saves"));
        try f.move(.plugin, "saves/a.txt", .plugin, "old/b.txt");
        try testing.expectError(error.NotFound, f.info(.plugin, "saves/a.txt"));
        try f.remove(.plugin, "saves");
        try f.makeFolder(.plugin, "x/y");
        try testing.expect((try f.info(.plugin, "x/y")).isFolder);

        try f.writeZip(.plugin, "x/all.zip", &[_]W.FileData{.{ .path = .from("in/a.txt"), .data = .from("one") }});
        const zipped = (try f.readZip(.plugin, "x/all.zip"));
        try testing.expectEqual(1, zipped.len);
        try testing.expectEqualStrings("in/a.txt", zipped[0].path.slice());
        try testing.expectEqualStrings("one", zipped[0].data.slice());
        try f.write(.plugin, "x/b.txt", "not one");
        try testing.expectError(error.Failed, f.readZip(.plugin, "x/b.txt"));
        try testing.expectEqualStrings("", (try f.version(.plugin, "x/b.txt")).version.slice());
        const system = (try os.module.pathOf(a, os.module.findBase("kernel32.dll").?)).?;
        defer a.free(system);
        try testing.expect((try f.version(.plugin, system)).version.slice().len > 0);
        try testing.expectError(error.NotFound, f.version(.plugin, "x/none"));

        it.things = &h.plugins[0].things;
        const to = try f.create(.plugin, "parts/a.txt");
        try to.write("one");
        try to.write(" two");
        try testing.expectError(error.NotFound, f.info(.plugin, "parts/a.txt"));
        try to.finish();
        to.drop();
        const dropped = try f.create(.plugin, "parts/a.txt");
        try dropped.write("three");
        dropped.drop();
        try testing.expectEqual(1, (try f.list(.plugin, "parts")).len);
        const reader = try f.open(.plugin, "parts/a.txt");
        defer reader.drop();
        try testing.expectEqual(7, reader.size().?);
        const last = try reader.read(4, 100);
        defer last.owner.drop();
        try testing.expectEqualStrings("two", last.bytes.slice());
        try testing.expectError(error.NotFound, f.open(.plugin, "parts/none"));
        try testing.expectError(error.WrongKind, f.create(.plugin, "parts"));

        try testing.expectError(error.InvalidPath, f.fullPath(.plugin, "../other"));
        try testing.expectError(error.InvalidPath, f.fullPath(.plugin, ""));
        try testing.expectError(error.InvalidPath, f.fullPath(.data, "a"));
        try testing.expectEqualStrings("no data folder here", rt.explanation(h.runtime, error.InvalidPath));
        const full = try f.fullPath(.plugin, "x/y");
        try testing.expect(std.mem.startsWith(u8, full, root));
    }

    test "the project's code has its files as they are in memory" {
        const Harness = @import("../Harness.zig");
        const on = testing.io;
        const a = testing.allocator;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(on, ".", a);
        defer a.free(root);
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var project: Project = .{ .a = a, .fibers = &h.fibers, .log = &h.log };
        defer project.deinit();
        var it: Files = .{ .tasks = &h.plugins[0].tasks, .id = "project", .folder = null, .project = &project, .about = null };
        const f: W.Files = .from(&it);

        // Before it's saved anywhere
        try project.write("Files/a.txt", "one");
        const blob = try f.read(.plugin, "files\\A.txt");
        defer blob.owner.drop();
        try testing.expectEqualStrings("one", blob.bytes.slice());
        try testing.expectError(error.NotFound, f.read(.plugin, "Files/b.txt"));
        try testing.expectError(error.WrongKind, f.read(.plugin, "Files"));
        try testing.expectError(error.InvalidPath, f.read(.plugin, "../a.txt"));
        try testing.expectError(error.InvalidPath, f.fullPath(.plugin, "Files/a.txt"));

        try f.append(.plugin, "Files/a.txt", " two");
        try f.write(.plugin, "Files/in/b.txt", "b");
        const all = try f.list(.plugin, "files");
        try testing.expectEqual(2, all.len);
        try testing.expectEqualStrings("a.txt", all[0].name.slice());
        try testing.expectEqual(7, all[0].size);
        try testing.expect(all[1].isFolder);
        try testing.expectEqual(1, (try f.list(.plugin, ".")).len);
        try testing.expectError(error.NotFound, f.list(.plugin, "none"));
        try testing.expect((try f.info(.plugin, "Files/in")).isFolder);
        try testing.expectError(error.Exists, f.move(.plugin, "Files/a.txt", .plugin, "Files/in/b.txt"));
        try f.move(.plugin, "Files/a.txt", .plugin, "c.txt");
        try testing.expectError(error.NotFound, f.info(.plugin, "Files/a.txt"));
        try testing.expectError(error.NotEmpty, f.remove(.plugin, "Files"));
        try f.move(.plugin, "Files", .plugin, "Moved");
        try testing.expectError(error.NotFound, f.info(.plugin, "Files"));
        try f.remove(.plugin, "Moved/in/b.txt");
        try f.writeZip(.plugin, "all.zip", &[_]W.FileData{.{ .path = .from("in/a.txt"), .data = .from("one") }});
        try testing.expectEqualStrings("one", (try f.readZip(.plugin, "all.zip"))[0].data.slice());

        it.things = &h.plugins[0].things;
        const to = try f.create(.plugin, "new.txt");
        try to.write("new");
        try to.finish();
        to.drop();
        const reader = try f.open(.plugin, "New.txt");
        defer reader.drop();
        const new = try reader.read(1, 9);
        defer new.owner.drop();
        try testing.expectEqualStrings("ew", new.bytes.slice());

        // Whole paths are the folder's, which only has what's saved
        project.folder = try a.dupe(u8, root);
        const full = try f.fullPath(.plugin, "c.txt");
        try testing.expect(std.mem.startsWith(u8, full, root));
        try testing.expectError(error.NotFound, f.info(.plugin, full));
    }
};

test {
    _ = tests;
}
