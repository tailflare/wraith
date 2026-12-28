//! Reads folders on a thread of its own, so a slow drive never holds up a UI.

const std = @import("std");
const os = @import("lib_os");
const Memory = @import("Memory.zig");

const Reader = @This();

const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

/// It's never on a fiber, so it can block.
const io = std.Io.Threaded.global_single_threaded.io();

pub const Wake = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void };

/// What's to be done with a path.
pub const Why = enum {
    /// Show it, or the nearest folder there is.
    start,

    go,

    /// Make the folder, then show it.
    make,

    pick,
};

pub const Found = struct {
    arena: std.heap.ArenaAllocator,
    why: Why,

    /// As it was asked for, or the folder that `entries` are of.
    path: []const u8,

    is: enum { folder, file, missing, unreadable },
    entries: []const os.folder.Entry = &.{},

    /// At the start, the name of the file that was asked for.
    name: []const u8 = "",

    /// For a missing one, whether the folder it'd be in is there.
    has_parent: bool = false,

    /// Why it can't be read.
    problem: []const u8 = "",

    pub fn deinit(f: *Found) void {
        const a = f.arena.child_allocator;
        f.arena.deinit();
        a.destroy(f);
    }
};

/// The user's folders, once they're known.
pub const Known = struct {
    desktop: ?[]const u8 = null,
    documents: ?[]const u8 = null,
    downloads: ?[]const u8 = null,
    drives: []const []const u8 = &.{},
    recent: []const []const u8 = &.{},
};

pub const Options = struct {
    /// A whole path, or a file's name, or empty.
    start: []const u8,

    /// Whether `start` is a folder.
    is_folder: bool,

    tag: []const u8,

    /// Where the tag's first one opens, or empty.
    folder: []const u8,
    memory: ?[]const u8,
};

a: Allocator,
options: Options,

/// Called on its thread as there's something new.
wake: Wake,

thread: os.thread.Thread = undefined,
signal: os.sync.Signal = .{},

/// Its thread's, till it ends.
arena: std.heap.ArenaAllocator,

/// For the rest.
lock: os.sync.Mutex = .{},
wanted: ?Want = null,
found: ?*Found = null,
known: ?Known = null,
over: bool = false,

/// It's reading a drive, which can be cancelled.
looking: bool = true,

/// The folder that was picked from, once it's over.
used: ?[]const u8 = null,

const Want = struct { path: []const u8, why: Why };

/// In place. `options` outlives it.
pub fn start(r: *Reader, a: Allocator, options: Options, wake: Wake) error{SystemResources}!void {
    r.* = .{ .a = a, .options = options, .wake = wake, .arena = .init(a) };
    r.thread = try os.thread.spawn("Wraith picker", r, run);
}

/// Waits for its thread. `used` is remembered, if there's one.
pub fn stop(r: *Reader, used: ?[]const u8) void {
    {
        r.lock.lock();
        defer r.lock.unlock();
        r.over = true;
        r.used = used;
    }
    r.signal.set();
    // A drive that doesn't answer is given up on
    while (!r.thread.joinWithin(50)) {
        r.lock.lock();
        defer r.lock.unlock();
        if (r.looking) r.thread.cancelIo();
    }
    if (r.found) |f| f.deinit();
    if (r.wanted) |w| r.a.free(w.path);
    r.arena.deinit();
}

/// In place of any that's still to be done.
pub fn want(r: *Reader, path: []const u8, why: Why) error{OutOfMemory}!void {
    const copy = try r.a.dupe(u8, path);
    {
        r.lock.lock();
        defer r.lock.unlock();
        if (r.wanted) |w| r.a.free(w.path);
        r.wanted = .{ .path = copy, .why = why };
    }
    r.signal.set();
}

/// The newest since the last call, for the caller to `deinit`.
pub fn take(r: *Reader) ?*Found {
    r.lock.lock();
    defer r.lock.unlock();
    defer r.found = null;
    return r.found;
}

pub fn knownNow(r: *Reader) ?Known {
    r.lock.lock();
    defer r.lock.unlock();
    return r.known;
}

fn run(r: *Reader) void {
    r.begin() catch |err| std.log.warn("can't find the user's folders: {t}", .{err});
    while (true) {
        r.lock.lock();
        const over = r.over;
        const next = r.wanted;
        r.wanted = null;
        r.looking = !over and next != null;
        r.lock.unlock();
        if (over) {
            if (next) |w| r.a.free(w.path);
            break;
        }
        const w = next orelse {
            _ = r.signal.wait(null);
            continue;
        };
        defer r.a.free(w.path);
        r.give(look(r.a, w.path, w.why) catch continue);
    }
    const path = r.options.memory orelse return;
    const used = r.used orelse return;
    Memory.save(r.arena.allocator(), io, path, r.options.tag, used) catch |err| std.log.warn("can't save the last folder in {s}: {t}", .{ path, err });
}

fn give(r: *Reader, f: *Found) void {
    const old = old: {
        r.lock.lock();
        defer r.lock.unlock();
        defer r.found = f;
        break :old r.found;
    };
    if (old) |x| x.deinit();
    r.wake.func(r.wake.ctx);
}

/// Finds what's beside the files, and where to start.
fn begin(r: *Reader) !void {
    const a = r.arena.allocator();
    const memory: Memory = if (r.options.memory) |path| try .read(a, io, path) else .{};
    var known: Known = .{
        .desktop = try os.shell.folderAlloc(a, .desktop),
        .documents = try os.shell.folderAlloc(a, .documents),
        .downloads = try os.shell.folderAlloc(a, .downloads),
        .recent = memory.recent,
    };
    var letters: [26][3]u8 = undefined;
    const drives = os.path.drives(&letters);
    const roots = try a.alloc([]const u8, drives.len);
    for (roots, drives) |*to, d| to.* = try a.dupe(u8, &d);
    known.drives = roots;
    {
        r.lock.lock();
        defer r.lock.unlock();
        r.known = known;
    }
    const from = r.options.start;
    const usual = memory.of(r.options.tag) orelse (if (r.options.folder.len > 0) r.options.folder else null) orelse known.documents orelse if (roots.len > 0) roots[0] else "C:\\";
    const whole = std.fs.path.isAbsolute(from);
    const at = if (whole) from else usual;
    const f = try startAt(r.a, at, r.options.is_folder or !whole);
    errdefer f.deinit();
    if (!whole and !r.options.is_folder) f.name = try f.arena.allocator().dupe(u8, from);
    r.give(f);
}

/// The folder at `path`, or the nearest there is. A file's name is taken off it first.
fn startAt(a: Allocator, path: []const u8, is_folder: bool) !*Found {
    var at = path;
    var name: []const u8 = "";
    const first = try look(a, at, .start);
    if (first.is == .folder) return first;
    first.deinit();
    if (!is_folder) name = std.fs.path.basename(path);
    while (std.fs.path.dirname(at)) |up| {
        at = up;
        const f = try look(a, at, .start);
        if (f.is == .folder) {
            errdefer f.deinit();
            f.name = try f.arena.allocator().dupe(u8, name);
            return f;
        }
        f.deinit();
    }
    // Not even a drive, which says why
    return look(a, path, .go);
}

/// What's at `path`.
fn look(gpa: Allocator, path: []const u8, why: Why) error{OutOfMemory}!*Found {
    const f = try gpa.create(Found);
    f.* = .{ .arena = .init(gpa), .why = why, .path = "", .is = .unreadable };
    errdefer f.deinit();
    const a = f.arena.allocator();
    f.path = try a.dupe(u8, path);
    if (why == .make) cwd().createDirPath(io, path) catch |err| {
        f.problem = try a.dupe(u8, said(err));
        return f;
    };
    var dir = cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        switch (err) {
            error.NotDir => f.is = .file,
            error.FileNotFound => {
                f.is = .missing;
                if (std.fs.path.dirname(path)) |up| if (cwd().statFile(io, up, .{})) |stat| {
                    f.has_parent = stat.kind == .directory;
                } else |_| {};
            },
            else => f.problem = try a.dupe(u8, said(err)),
        }
        return f;
    };
    defer dir.close(io);
    const all = os.folder.entriesAlloc(a, dir) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        f.problem = "Windows can't list this folder";
        return f;
    };
    var shown: std.ArrayList(os.folder.Entry) = .empty;
    for (all) |e| if (!e.is_hidden) try shown.append(a, e);
    f.entries = shown.items;
    f.is = .folder;
    return f;
}

fn said(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "Windows doesn't allow access to it",
        error.BadPathName, error.NameTooLong => "It isn't a valid path",
        error.NotDir, error.PathAlreadyExists => "There's a file with that name",
        error.NoDevice, error.NetworkNotFound => "The drive isn't there",
        else => @errorName(err),
    };
}
