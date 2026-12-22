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
const jobs = @import("../jobs.zig");
const Tasks = @import("../Tasks.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const sys = os.sys;
const F = sys.Win32.Storage.FileSystem;

const Files = @This();

const Error = W.FilesError.Error;
const Allocator = std.mem.Allocator;
const gpa = usage.heap.named("files");

tasks: *Tasks,

/// Whose `data` and the rest are.
id: []const u8,

/// Where it's installed, if it is.
folder: ?[]const u8,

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
    return (if (from == .plugin) f.folder else if (from == .pictures) try os.shell.folderAlloc(a, .pictures) else if (f.about) |about| try f.baseIn(a, from, about.get()) else null) orelse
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

fn resolved(f: *const Files, a: Allocator, from: W.FilesFrom, path: []const u8) ![]const u8 {
    if (path.len == 0) return rt.explain(f.tasks.runtime, error.InvalidPath, "the path is empty", .{});
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(a, &.{path});
    const in = try f.base(a, from);
    const full = try std.fs.path.resolve(a, &.{ in, path });
    const inside = std.ascii.startsWithIgnoreCase(full, in) and (full.len == in.len or std.fs.path.isSep(full[in.len]));
    if (!inside) return rt.explain(f.tasks.runtime, error.InvalidPath, "{s} is outside {s}", .{ path, in });
    return full;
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
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

// File operations

const cwd = std.Io.Dir.cwd;

fn readAt(c: Call, from: W.FilesFrom, path: []const u8) !Skry.Blob {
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
    return files.writeOne(c.a, c.files.io(), try c.files.resolved(c.a, from, path), data);
}

fn appendAt(c: Call, from: W.FilesFrom, path: []const u8, data: []const u8) !void {
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    try cwd().createDirPath(on, std.fs.path.dirname(full) orelse full);
    // Read too, which asking how big it is needs
    const file = try cwd().createFile(on, full, .{ .truncate = false, .read = true });
    defer file.close(on);
    try file.writePositionalAll(on, data, (try file.stat(on)).size);
}

const directory = 0x10;
const reparse_point = 0x400;

/// 1970, as Windows counts from 1601 in 100 ns.
const unix_epoch = 116_444_736_000_000_000;

fn listAt(c: Call, from: W.FilesFrom, path: []const u8) !skry.ConstSlice(W.FileInfo) {
    const on = c.files.io();
    var dir = try cwd().openDir(on, try c.files.resolved(c.a, from, path), .{ .iterate = true });
    defer dir.close(on);
    var out: std.ArrayList(W.FileInfo) = .empty;
    // Windows has their sizes in the folder, where `statFile` opens each
    const Info = F.FILE_FULL_DIR_INFO;
    const room = try c.a.alignedAlloc(u8, .of(Info), 64 << 10);
    while (sys.ok(F.GetFileInformationByHandleEx(@fromBackingInt(@bitCast(@intFromPtr(dir.handle))), .FileFullDirectoryInfo, room.ptr, @intCast(room.len)))) {
        var at: usize = 0;
        while (true) {
            const e: *const Info = @ptrCast(@alignCast(room.ptr + at));
            const wide = @as([*]const u16, @ptrCast(&e.FileName))[0 .. e.FileNameLength / 2];
            const name = try std.unicode.wtf16LeToWtf8Alloc(c.held, wide);
            const attributes: u32 = e.FileAttributes;
            if (attributes & reparse_point != 0) {
                // The link's target, if it exists
                if (dir.statFile(on, name, .{})) |stat| try out.append(c.a, infoOf(name, stat)) else |_| {}
            } else if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) try out.append(c.a, .{
                .name = .from(name),
                .isFolder = attributes & directory != 0,
                .size = @intCast(e.EndOfFile),
                .modified = @divFloor(e.LastWriteTime - unix_epoch, 10_000),
            });
            if (e.NextEntryOffset == 0) break;
            at += e.NextEntryOffset;
        }
    }
    const why = os.sys.Win32.Foundation.GetLastError();
    if (why != .ERROR_NO_MORE_FILES and why != .ERROR_FILE_NOT_FOUND) return error.Unexpected;
    std.mem.sort(W.FileInfo, out.items, {}, struct {
        fn before(_: void, x: W.FileInfo, y: W.FileInfo) bool {
            return std.ascii.orderIgnoreCase(x.name.slice(), y.name.slice()) == .lt;
        }
    }.before);
    return .from(try c.held.dupe(W.FileInfo, out.items));
}

fn infoAt(c: Call, from: W.FilesFrom, path: []const u8) !W.FileInfo {
    const full = try c.files.resolved(c.a, from, path);
    return infoOf(try c.held.dupe(u8, std.fs.path.basename(full)), try cwd().statFile(c.files.io(), full, .{}));
}

fn infoOf(name: []const u8, stat: std.Io.File.Stat) W.FileInfo {
    return .{ .name = .from(name), .isFolder = stat.kind == .directory, .size = stat.size, .modified = @intCast(@divFloor(stat.mtime.toNanoseconds(), std.time.ns_per_ms)) };
}

fn removeAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
    const on = c.files.io();
    const full = try c.files.resolved(c.a, from, path);
    const stat = try cwd().statFile(on, full, .{});
    if (stat.kind == .directory) try cwd().deleteDir(on, full) else try cwd().deleteFile(on, full);
}

fn moveAt(c: Call, from: W.FilesFrom, path: []const u8, to: W.FilesFrom, to_path: []const u8) !void {
    const on = c.files.io();
    const before = try c.files.resolved(c.a, from, path);
    const after = try c.files.resolved(c.a, to, to_path);
    if (cwd().statFile(on, after, .{})) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    try cwd().createDirPath(on, std.fs.path.dirname(after) orelse after);
    try cwd().rename(before, cwd(), after, on);
}

fn makeFolderAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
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
    const bytes = try cwd().readFileAlloc(c.files.io(), try c.files.resolved(c.a, from, path), c.a, .unlimited);
    const there = try files.zip.read(c.held, bytes);
    const all = try c.held.alloc(W.FileData, there.len);
    for (there, all) |one, *to| to.* = .{ .path = .from(one.path), .data = .from(one.data) };
    return .from(all);
}

fn writeZipAt(c: Call, from: W.FilesFrom, path: []const u8, these: []const W.FileData) !void {
    const all = try c.a.alloc(files.File, these.len);
    for (these, all) |one, *to| to.* = .{ .path = one.path.slice(), .data = one.data.slice() };
    return files.writeOne(c.a, c.files.io(), try c.files.resolved(c.a, from, path), try files.zip.write(c.a, all, .stored));
}

fn showAt(c: Call, from: W.FilesFrom, path: []const u8) !void {
    const full = try c.files.resolved(c.a, from, path);
    _ = try cwd().statFile(c.files.io(), full, .{});
    return os.process.showFile(c.a, full);
}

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

    try testing.expectError(error.InvalidPath, f.fullPath(.plugin, "../other"));
    try testing.expectError(error.InvalidPath, f.fullPath(.plugin, ""));
    try testing.expectError(error.InvalidPath, f.fullPath(.data, "a"));
    try testing.expectEqualStrings("no data folder here", rt.explanation(h.runtime, error.InvalidPath));
    const full = try f.fullPath(.plugin, "x/y");
    try testing.expect(std.mem.startsWith(u8, full, root));
}
