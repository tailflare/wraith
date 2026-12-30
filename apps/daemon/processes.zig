//! Processes in this user's session that Wraith could get into, likeliest games first.

const std = @import("std");
const os = @import("lib_os");
const detect = @import("shared_games").detect;
const C = @import("shared_commands").Commands;

/// Our own, which has a window but isn't a game.
const launcher = "wraith-launcher.exe";

/// Processes with a window, without Windows' own, unless `all`. Allocated in `arena`.
pub fn list(arena: std.mem.Allocator, io: std.Io, all: bool) error{ OutOfMemory, Unexpected }![]C.Process {
    const self = std.os.windows.GetCurrentProcessId();
    const session = try os.process.sessionOf(self);
    const windows = try os.process.windowsAlloc(arena);
    var found: std.ArrayList(Ranked) = .empty;
    var ps: os.process.Processes = try .init();
    defer ps.deinit();
    while (ps.next()) |p| {
        // 0 and 4 are Windows itself
        if (p.pid == self or p.pid <= 4 or std.ascii.eqlIgnoreCase(p.name, launcher)) continue;
        if ((os.process.sessionOf(p.pid) catch continue) != session) continue;
        const title = titleOf(windows, p.pid);
        if (title == null and !all) continue;
        const r = try inspect(arena, io, p.pid, try arena.dupe(u8, p.name), title);
        if (!all) if (r.process.path.optional()) |path| if (detect.Folder.isWindows(path)) continue;
        try found.append(arena, r);
    }
    std.mem.sort(Ranked, found.items, {}, likelierFirst);
    const out = try arena.alloc(C.Process, found.items.len);
    for (found.items, out) |f, *o| o.* = f.process;
    return out;
}

/// A process and its exe's full path.
pub const Image = struct { pid: u32, path: []const u8 };

/// This user's processes that we can open, without Windows' own.
pub fn images(arena: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]Image {
    const session = try os.process.sessionOf(std.os.windows.GetCurrentProcessId());
    var found: std.ArrayList(Image) = .empty;
    var ps: os.process.Processes = try .init();
    defer ps.deinit();
    while (ps.next()) |p| {
        if (p.pid <= 4 or (os.process.sessionOf(p.pid) catch continue) != session) continue;
        const path = os.process.imagePathAlloc(arena, p.pid) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        if (!detect.Folder.isWindows(path)) try found.append(arena, .{ .pid = p.pid, .path = path });
    }
    return found.items;
}

const Ranked = struct { process: C.Process, score: i32 };

fn likelierFirst(_: void, a: Ranked, b: Ranked) bool {
    if (a.process.likely != b.process.likely) return a.process.likely;
    if (a.score != b.score) return a.score > b.score;
    return std.ascii.lessThanIgnoreCase(a.process.name.slice(), b.process.name.slice());
}

/// The first with a title, as a game can have nameless ones too. Null if it has no window.
fn titleOf(windows: []const os.process.Window, pid: u32) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (windows) |w| {
        if (w.pid != pid) continue;
        if (w.title.len != 0) return w.title;
        found = w.title;
    }
    return found;
}

/// By its path and, if it has a window, its files and modules. The rest aren't worth the time.
fn inspect(arena: std.mem.Allocator, io: std.Io, pid: u32, name: []const u8, title: ?[]const u8) error{OutOfMemory}!Ranked {
    var p: C.Process = .{ .pid = pid, .name = .from(name), .title = .from(title), .likely = false };
    var clues: detect.hints.Clues = .{ .windowed = title != null };
    var anticheat: detect.anticheat.List = .{};
    if (os.process.imagePathAlloc(arena, pid)) |path| {
        p.path = .from(path);
        p.arch = .from(detect.arch.ofExe(io, path) catch null);
        clues.hints.setUnion(detect.hints.ofPath(path));
        if (title != null) {
            try detect.anticheat.ofGame(arena, io, path, &anticheat);
            const engine = try detect.engine.ofGame(arena, io, path);
            p.engine = .from(engine);
            if (engine) |e| clues.engine = detect.hints.isGameEngine(e.id.slice());
        }
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    if (title != null) modules: {
        var modules = os.process.Modules.init(pid) catch break :modules;
        defer modules.deinit();
        while (modules.next()) |module| {
            if (detect.hints.ofModule(module)) |h| clues.hints.insert(h);
            try anticheat.check(arena, module);
        }
    }
    p.anticheat = .from(anticheat.items.items);
    clues.anticheat = anticheat.items.items.len != 0;
    p.likely = detect.hints.isLikely(clues);
    var labels: std.ArrayList(@TypeOf(p.name)) = .empty;
    var it = clues.hints.iterator();
    while (it.next()) |h| try labels.append(arena, .from(h.label()));
    p.clues = .from(labels.items);
    return .{ .process = p, .score = detect.hints.score(clues) };
}

const tests = struct {
    test "this session's processes, the likely first, without ourselves" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const found = try list(arena.allocator(), std.testing.io, true);
        var unlikely = false;
        for (found) |p| {
            try std.testing.expect(p.pid != std.os.windows.GetCurrentProcessId());
            if (!p.likely) unlikely = true else try std.testing.expect(!unlikely);
        }
        for (try list(arena.allocator(), std.testing.io, false)) |p| try std.testing.expect(p.title.optional() != null);
    }

    test titleOf {
        const windows = [_]os.process.Window{ .{ .pid = 1, .title = "" }, .{ .pid = 2, .title = "" }, .{ .pid = 1, .title = "Kai" } };
        try std.testing.expectEqualStrings("Kai", titleOf(&windows, 1).?);
        try std.testing.expectEqualStrings("", titleOf(&windows, 2).?);
        try std.testing.expectEqual(null, titleOf(&windows, 3));
    }
};

test {
    _ = tests;
}
