//! The launcher's settings and each game's start options, saved to a file.

const std = @import("std");
const W = @import("wraith").Wraith;

const Prefs = @This();

a: std.mem.Allocator,
io: std.Io,

/// The settings file.
path: []const u8,

/// What was read, until the launcher quits.
arena: std.heap.ArenaAllocator,
saved: Saved = .{},

/// Changed since the last save.
dirty: bool = false,

pub const Saved = struct {
    /// Hide to the tray when Wraith attaches to a game.
    trayWhilePlaying: bool = true,

    /// Close to the tray instead of quitting.
    closeToTray: bool = true,

    /// Minimizing the window puts it in the tray rather than on the taskbar.
    minimizeToTray: bool = false,

    /// The daemon's last theme, used until it connects.
    theme: W.Theme = .neon,

    /// The daemon's last too.
    reduceMotion: bool = false,

    /// How solid the window's ground is.
    opacity: f32 = 0.9,

    showDevelop: bool = false,

    /// Only the top of the Develop page's log shows.
    foldLog: bool = false,

    /// Print Screen is the launcher's, to take screenshots of Windows with.
    screenshots: bool = false,

    /// Games got into from the Running page open their console with the log.
    runningConsole: bool = false,

    sort: Sort = .recent,

    /// Games with changed options, by id.
    games: std.json.ArrayHashMap(Options) = .{},
};

pub const Sort = enum { recent, name, store, engine };

pub const Start = enum {
    /// Through its store, if it has one.
    usual,

    /// Straight from its exe, with `args`.
    exe,

    /// By the player, and Wraith waits for it.
    wait,
};

/// How a game's started.
pub const Options = struct {
    /// The player's own pick of the game's exe.
    exe: ?[]const u8 = null,

    /// Opens the game's console with the log.
    console: bool = false,

    start: Start = .usual,

    /// As typed.
    args: []const u8 = "",
};

/// `path` outlives it.
pub fn init(a: std.mem.Allocator, io: std.Io, path: []const u8) Prefs {
    var p: Prefs = .{ .a = a, .io = io, .path = path, .arena = .init(a) };
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, p.arena.allocator(), .limited(1 << 20)) catch return p;
    p.saved = std.json.parseFromSliceLeaky(Saved, p.arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch .{};
    return p;
}

pub fn deinit(p: *Prefs) void {
    p.save();
    p.arena.deinit();
}

/// Whatever of `Saved` it's for.
pub fn set(p: *Prefs, comptime which: std.meta.FieldEnum(Saved), to: @FieldType(Saved, @tagName(which))) void {
    @field(p.saved, @tagName(which)) = to;
    p.dirty = true;
}

/// Game `id`'s.
pub fn of(p: *const Prefs, id: []const u8) Options {
    return p.saved.games.map.get(id) orelse .{};
}

pub fn setExe(p: *Prefs, id: []const u8, exe: ?[]const u8) void {
    const o = p.options(id) orelse return;
    o.exe = if (exe) |e| p.arena.allocator().dupe(u8, e) catch return else null;
}

pub fn setConsole(p: *Prefs, id: []const u8, on: bool) void {
    (p.options(id) orelse return).console = on;
}

pub fn setStart(p: *Prefs, id: []const u8, start: Start) void {
    (p.options(id) orelse return).start = start;
}

pub fn setArgs(p: *Prefs, id: []const u8, args: []const u8) void {
    const o = p.options(id) orelse return;
    // Typed one letter at a time, so the old text can be freed
    const a = p.arena.allocator();
    const was = o.args;
    o.args = a.dupe(u8, args) catch return;
    a.free(was);
}

/// To change. Null without the memory.
fn options(p: *Prefs, id: []const u8) ?*Options {
    const a = p.arena.allocator();
    p.dirty = true;
    if (p.saved.games.map.getPtr(id)) |o| return o;
    const key = a.dupe(u8, id) catch return null;
    const slot = p.saved.games.map.getOrPut(a, key) catch return null;
    slot.value_ptr.* = .{};
    return slot.value_ptr;
}

/// Saves if anything changed. If it fails, changes last until the launcher quits.
pub fn save(p: *Prefs) void {
    if (!p.dirty) return;
    p.dirty = false;
    const text = std.json.Stringify.valueAlloc(p.a, p.saved, .{ .whitespace = .indent_2 }) catch return;
    defer p.a.free(text);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(p.path)) |dir| cwd.createDirPath(p.io, dir) catch {};
    cwd.writeFile(p.io, .{ .sub_path = p.path, .data = text }) catch |err| std.log.scoped(.launcher).warn("can't save the launcher's settings: {t}", .{err});
}

const tests = struct {
    test "kept between runs" {
        const testing = std.testing;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(folder);
        const path = try std.fs.path.join(testing.allocator, &.{ folder, "launcher", "settings.json" });
        defer testing.allocator.free(path);
        {
            var p: Prefs = .init(testing.allocator, testing.io, path);
            defer p.deinit();
            try testing.expect(p.saved.closeToTray and p.of("steam.1").start == .usual);
            p.set(.closeToTray, false);
            p.set(.sort, .store);
            p.setStart("steam.1", .exe);
            p.setArgs("steam.1", "-win");
            p.setArgs("steam.1", "-windowed");
            p.setExe("steam.1", "C:\\game.exe");
        }
        var p: Prefs = .init(testing.allocator, testing.io, path);
        defer p.deinit();
        try testing.expect(!p.saved.closeToTray and p.saved.sort == .store);
        const o = p.of("steam.1");
        try testing.expectEqual(.exe, o.start);
        try testing.expectEqualStrings("-windowed", o.args);
        try testing.expectEqualStrings("C:\\game.exe", o.exe.?);
        try testing.expectEqual(null, p.of("steam.2").exe);
    }
};

test {
    _ = tests;
}
