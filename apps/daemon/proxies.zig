//! Our proxy DLLs beside games' exes: put in, found and taken out, never over another mod's.

const std = @import("std");
const wraith = @import("wraith");
const boot = @import("boot.zig");
const L = @import("shared_link").Link;
const C = @import("shared_commands").Commands;
const detect = @import("shared_games").detect;
const W = wraith.Wraith;

const Error = boot.Error;
const all = std.enums.values(L.ProxyDll);

/// The folder of a game's exe, by its full path. `a` is an arena.
pub const Folder = struct {
    a: std.mem.Allocator,
    io: std.Io,
    exe: []const u8,

    /// Ours, if there is one.
    pub fn find(f: Folder) Error!?C.Proxy {
        for (all) |dll| if (try f.presence(dll) == .ours) return .{ .dll = dll, .arch = try f.arch() };
        return null;
    }

    /// Copies a proxy from `bin`, replacing ours, and tells it Wraith's at `where`. Uses `dll`, or the one already there, or the first free one.
    pub fn put(f: Folder, bin: []const u8, where: []const u8, pipe: ?[]const u8, dll: ?L.ProxyDll) Error!C.Proxy {
        const of = try f.arch();
        const pick = dll orelse try f.free();
        if (try f.presence(pick) == .theirs) return error.NotOurs;
        const name = std.fmt.allocPrint(f.a, "wraith_{t}_{t}.dll", .{ pick, of }) catch return error.Failed;
        const source = std.fs.path.join(f.a, &.{ bin, "proxies", name }) catch return error.Failed;
        const cwd = std.Io.Dir.cwd();
        // In use if the game's running
        cwd.copyFile(source, cwd, try f.dllPath(pick), f.io, .{}) catch |err| return denied(err);
        const said = std.fmt.allocPrint(f.a, "{s}\r\n{s}\r\n", .{ where, pipe orelse "" }) catch return error.Failed;
        cwd.writeFile(f.io, .{ .sub_path = try f.beside(std.mem.span(L.proxyPath)), .data = said }) catch |err| return denied(err);
        // Left by a start that never came
        cwd.deleteFile(f.io, try f.beside(std.mem.span(L.proxySkip))) catch |err| if (err != error.FileNotFound) return denied(err);
        // Only one, so it loads once
        for (all) |other| if (other != pick and try f.presence(other) == .ours) {
            cwd.deleteFile(f.io, try f.dllPath(other)) catch |err| return denied(err);
        };
        return .{ .dll = pick, .arch = of };
    }

    /// The next start is without Wraith.
    pub fn skipOnce(f: Folder) Error!void {
        std.Io.Dir.cwd().writeFile(f.io, .{ .sub_path = try f.beside(std.mem.span(L.proxySkip)), .data = "" }) catch |err| return denied(err);
    }

    /// Takes out ours and what came with it. False if there was none.
    pub fn remove(f: Folder) Error!bool {
        const cwd = std.Io.Dir.cwd();
        var removed = false;
        for (all) |dll| if (try f.presence(dll) == .ours) {
            cwd.deleteFile(f.io, try f.dllPath(dll)) catch |err| return denied(err);
            removed = true;
        };
        if (!removed) return false;
        for ([_][]const u8{ std.mem.span(L.proxyPath), std.mem.span(L.proxyLog), std.mem.span(L.proxySkip) }) |name| {
            cwd.deleteFile(f.io, try f.beside(name)) catch |err| if (err != error.FileNotFound) return denied(err);
        }
        return true;
    }

    /// The name of our proxy there, or else the first free one.
    fn free(f: Folder) Error!L.ProxyDll {
        var missing: ?L.ProxyDll = null;
        for (all) |dll| switch (try f.presence(dll)) {
            .ours => return dll,
            .missing => missing = missing orelse dll,
            .theirs => {},
        };
        return missing orelse error.NotOurs;
    }

    /// Ours has the marker. Any other is another mod's, or Windows'.
    fn presence(f: Folder, dll: L.ProxyDll) Error!enum { missing, ours, theirs } {
        const data = std.Io.Dir.cwd().readFileAlloc(f.io, try f.dllPath(dll), f.a, .limited(64 << 20)) catch |err| return switch (err) {
            error.FileNotFound => .missing,
            // Bigger than ours ever are
            error.StreamTooLong => .theirs,
            else => denied(err),
        };
        return if (std.mem.indexOf(u8, data, std.mem.span(L.proxyMarker)) != null) .ours else .theirs;
    }

    /// The exe's, from its PE header. Xbox games lock theirs, and are x64 only.
    fn arch(f: Folder) Error!W.Arch {
        return detect.arch.ofExe(f.io, f.exe) catch |err| switch (err) {
            error.NotFound => error.NotFound,
            error.Denied => .x64,
            error.NotAnExe => error.Failed,
            error.Unsupported => error.ArchMismatch,
        };
    }

    fn dllPath(f: Folder, dll: L.ProxyDll) Error![]const u8 {
        return f.beside(std.fmt.allocPrint(f.a, "{t}.dll", .{dll}) catch return error.Failed);
    }

    fn beside(f: Folder, name: []const u8) Error![]const u8 {
        return std.fs.path.join(f.a, &.{ std.fs.path.dirname(f.exe) orelse return error.NotFound, name }) catch error.Failed;
    }
};

fn denied(err: anyerror) Error {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy => error.Denied,
        else => error.Failed,
    };
}

test "they go in beside a game, never over another's, and come out" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bits = if (@import("builtin").cpu.arch == .x86) "x86" else "x64";
    const ours = std.mem.span(L.proxyMarker);
    try tmp.dir.createDirPath(io, "wraith/proxies");
    for ([_][]const u8{ "version", "winmm", "dsound" }) |dll| {
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "wraith/proxies/wraith_{s}_{s}.dll", .{ dll, bits }), .data = ours });
    }
    // This test's own exe stands in for the game, at our bitness
    try tmp.dir.createDirPath(io, "game");
    const self = try @import("lib_os").Library.pathAlloc(null, a);
    const exe = try std.fs.path.join(a, &.{ top, "game", "game.exe" });
    try std.Io.Dir.cwd().copyFile(self, std.Io.Dir.cwd(), exe, io, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "game/version.dll", .data = "another mod's" });
    const f: Folder = .{ .a = a, .io = io, .exe = exe };
    const bin = try std.fs.path.join(a, &.{ top, "wraith" });

    try testing.expectEqual(null, try f.find());
    // version's taken, so winmm
    const p = try f.put(bin, "C:\\example", "a-pipe", null);
    try testing.expectEqual(.winmm, p.dll);
    try testing.expectEqualStrings(bits, @tagName(p.arch));
    var buf: [512]u8 = undefined;
    const said = try tmp.dir.readFile(io, "game/wraith_path.txt", &buf);
    try testing.expectEqualStrings("C:\\example\r\na-pipe\r\n", said);
    try testing.expectError(error.NotOurs, f.put(bin, bin, null, .version));
    try testing.expectEqual(.winmm, (try f.find()).?.dll);

    // Using another name replaces the old one
    _ = try f.put(bin, bin, null, .dsound);
    try testing.expectEqual(.dsound, (try f.find()).?.dll);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "game/winmm.dll", .{}));

    try testing.expect(try f.remove());
    try testing.expect(!try f.remove());
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "game/wraith_path.txt", .{}));
    try testing.expectEqualStrings("another mod's", try tmp.dir.readFile(io, "game/version.dll", &buf));
}
