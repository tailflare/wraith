//! Which world drawings the player shows in which live pictures, saved in `Wraith.LivePictureSettings`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const PictureDrawings = @This();

a: std.mem.Allocator,
lock: os.sync.Mutex = .{},

/// As saved, one choice per line.
text: std.ArrayList(u8) = .empty,

/// Null until `start`.
setting: ?W.Setting(W.LivePictureSettings) = null,

changes: Skry.Owned = .none,

pub fn deinit(p: *PictureDrawings) void {
    p.text.deinit(p.a);
}

/// Uses Wraith's own plugin. Call `stop` before that's freed.
pub fn start(p: *PictureDrawings, api: W.Api) void {
    const setting = api.settings().of(W.LivePictureSettings);
    p.changed(setting.get());
    p.changes = setting.changed(.init(p, changed));
    p.lock.lock();
    defer p.lock.unlock();
    p.setting = setting;
}

pub fn stop(p: *PictureDrawings) void {
    p.changes.drop();
    p.changes = .none;
    p.lock.lock();
    defer p.lock.unlock();
    p.setting = null;
}

fn changed(p: *PictureDrawings, now: W.LivePictureSettings) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.text.clearRetainingCapacity();
    p.text.appendSlice(p.a, now.drawings.slice()) catch {};
}

pub fn of(p: *PictureDrawings, picture: []const u8, drawing: []const u8) ?bool {
    p.lock.lock();
    defer p.lock.unlock();
    var lines = std.mem.splitScalar(u8, p.text.items, '\n');
    while (lines.next()) |line| if (isOf(line, picture, drawing)) return line[0] == '+';
    return null;
}

fn isOf(line: []const u8, picture: []const u8, drawing: []const u8) bool {
    if (line.len == 0) return false;
    const tab = std.mem.findScalar(u8, line, '\t') orelse return false;
    return std.mem.eql(u8, line[1..tab], picture) and std.mem.eql(u8, line[tab + 1 ..], drawing);
}

/// Null goes back to the plugin's choice.
pub fn say(p: *PictureDrawings, picture: []const u8, drawing: []const u8, on: ?bool) error{OutOfMemory}!void {
    var next: std.ArrayList(u8) = .empty;
    defer next.deinit(p.a);
    const setting = said: {
        p.lock.lock();
        defer p.lock.unlock();
        var lines = std.mem.splitScalar(u8, p.text.items, '\n');
        while (lines.next()) |line| if (line.len > 0 and !isOf(line, picture, drawing)) try next.print(p.a, "{s}\n", .{line});
        if (on) |x| try next.print(p.a, "{c}{s}\t{s}\n", .{ @as(u8, if (x) '+' else '-'), picture, drawing });
        p.text.clearRetainingCapacity();
        try p.text.appendSlice(p.a, next.items);
        break :said p.setting;
    };
    if (setting) |x| x.set(.{ .drawings = .from(next.items) });
}

const tests = struct {
    test "what the player's said of each picture's drawings" {
        const testing = std.testing;
        var p: PictureDrawings = .{ .a = testing.allocator };
        defer p.deinit();
        try testing.expectEqual(null, p.of("studio/game", "studio/bones"));
        try p.say("studio/game", "studio/bones", true);
        try p.say("studio/game", "workbench/picked", false);
        try testing.expectEqual(true, p.of("studio/game", "studio/bones"));
        try testing.expectEqual(false, p.of("studio/game", "workbench/picked"));
        try testing.expectEqual(null, p.of("workbench/game", "studio/bones"));
        try p.say("studio/game", "studio/bones", false);
        try testing.expectEqualStrings("-studio/game\tworkbench/picked\n-studio/game\tstudio/bones\n", p.text.items);
        try p.say("studio/game", "studio/bones", null);
        try testing.expectEqual(null, p.of("studio/game", "studio/bones"));
    }
};

test {
    _ = tests;
}
