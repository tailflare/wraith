//! Waits for a new process by exe name, exe path or folder. Skips ones that were already running or are in `ignore`.

const std = @import("std");
const os = @import("lib_os");

const Watch = @This();

gpa: std.mem.Allocator,
target: Target,

/// Running at `init`, ignored, or checked and not it.
known: std.ArrayList(u32) = .empty,

/// Nothing started in `give_up_ms`.
gave_up: bool = false,

pub const give_up_ms = 5 * std.time.ms_per_min;

pub const Target = union(enum) {
    /// Any case.
    name: []const u8,

    /// That exe, not another of the same name.
    path: []const u8,

    /// Any exe in this folder or below, as a store may start the game from anywhere in it.
    folder: []const u8,

    /// A full path to a folder, a full path to an exe, or an exe's name.
    pub fn of(io: std.Io, text: []const u8) Target {
        if (!std.fs.path.isAbsolute(text)) return .{ .name = text };
        var dir = std.Io.Dir.openDirAbsolute(io, text, .{}) catch return .{ .path = text };
        dir.close(io);
        return .{ .folder = text };
    }

    /// Whether the exe at `path` is one.
    pub fn is(t: Target, path: []const u8) bool {
        return switch (t) {
            .name => |name| isNamed(name, std.fs.path.basename(path)),
            .path => |exe| sameChars(exe, path),
            .folder => |dir| isWithin(dir, path),
        };
    }
};

pub fn init(gpa: std.mem.Allocator, target: Target) error{ OutOfMemory, Unexpected }!Watch {
    var w: Watch = .{ .gpa = gpa, .target = target };
    errdefer w.deinit();
    var ps: os.process.Processes = try .init();
    defer ps.deinit();
    while (ps.next()) |p| try w.known.append(gpa, p.pid);
    return w;
}

pub fn deinit(w: *Watch) void {
    w.known.deinit(w.gpa);
}

/// Never counts `pid`, like one that turned out not to be the game.
pub fn ignore(w: *Watch, pid: u32) error{OutOfMemory}!void {
    if (!w.isKnown(pid)) try w.known.append(w.gpa, pid);
}

/// A process started since, if one has. Doesn't wait.
pub fn poll(w: *Watch) error{ OutOfMemory, Unexpected }!?u32 {
    var ps: os.process.Processes = try .init();
    defer ps.deinit();
    // Forget closed processes, as their pids can be reused. Skip ones already checked
    var still: std.ArrayList(u32) = .empty;
    errdefer still.deinit(w.gpa);
    var found: ?u32 = null;
    while (ps.next()) |p| {
        if (found == null and !w.isKnown(p.pid) and w.matches(p)) {
            found = p.pid;
            continue;
        }
        try still.append(w.gpa, p.pid);
    }
    w.known.deinit(w.gpa);
    w.known = still;
    return found;
}

fn matches(w: *Watch, p: os.process.Processes.Entry) bool {
    switch (w.target) {
        .name => |name| return isNamed(name, p.name),
        .path => |path| {
            if (!std.ascii.eqlIgnoreCase(p.name, std.fs.path.basename(path))) return false;
            const image = os.process.imagePathAlloc(w.gpa, p.pid) catch return false;
            defer w.gpa.free(image);
            return sameChars(path, image);
        },
        .folder => |dir| {
            const image = os.process.imagePathAlloc(w.gpa, p.pid) catch return false;
            defer w.gpa.free(image);
            return isWithin(dir, image);
        },
    }
}

/// `name` can be without its `.exe`.
fn isNamed(name: []const u8, exe: []const u8) bool {
    return std.ascii.eqlIgnoreCase(exe, name) or
        (!std.ascii.endsWithIgnoreCase(name, ".exe") and exe.len == name.len + 4 and
            std.ascii.eqlIgnoreCase(exe[0..name.len], name) and std.ascii.endsWithIgnoreCase(exe, ".exe"));
}

fn isKnown(w: *const Watch, pid: u32) bool {
    return std.mem.indexOfScalar(u32, w.known.items, pid) != null;
}

/// Any case, either slash.
fn isWithin(dir: []const u8, path: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "\\/");
    if (path.len <= d.len) return false;
    return sameChars(d, path[0..d.len]) and (path[d.len] == '\\' or path[d.len] == '/');
}

fn sameChars(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const fx = if (x == '/') '\\' else std.ascii.toLower(x);
        const fy = if (y == '/') '\\' else std.ascii.toLower(y);
        if (fx != fy) return false;
    }
    return true;
}

const tests = struct {
    const testing = std.testing;

    test "paths and folders" {
        try testing.expect(isWithin("C:\\Games\\X\\", "c:/games/x/bin/x.exe"));
        try testing.expect(!isWithin("C:\\Games\\X", "C:\\Games\\Xtra\\x.exe"));
        try testing.expect(sameChars("C:\\a\\B.exe", "c:/A/b.EXE"));
        try testing.expect(isNamed("game", "Game.exe") and isNamed("game.exe", "Game.exe") and !isNamed("gam", "game.exe"));
    }

    test "what's running already doesn't count" {
        const self = try os.process.imagePathAlloc(testing.allocator, std.os.windows.GetCurrentProcessId());
        defer testing.allocator.free(self);
        var w: Watch = try .init(testing.allocator, .{ .path = self });
        defer w.deinit();
        try testing.expectEqual(null, try w.poll());
    }
};

test {
    _ = tests;
}
