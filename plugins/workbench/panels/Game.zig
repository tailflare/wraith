//! Game: its current picture, without Wraith's overlay, and what copying it costs.

const std = @import("std");
const Shared = @import("../Shared.zig");
const Rates = @import("../Rates.zig");
const units = @import("../units.zig");
const described = @import("../Described.zig");
const Environment = @import("Environment.zig");
const Texture = @import("assets/Texture.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const Game = @This();

view: described.Described(Game),
shared: *Shared,

/// The game's, once it's first built.
live: W.LivePicture = .none,

rates: Rates,

/// The text under the picture, updated a few times a second so it's readable.
said: std.heap.ArenaAllocator,
lines: [2][]const u8 = @splat(""),
taken: u64 = 0,

const row_h = 18;
const status_h = row_h * 2 + 8;

const Counted = enum { frames, copied, missed };

pub fn open(p: *Game, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .rates = .init(shared.a), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("game"), .title = .from("Game"), .icon = .from("monitor-play") });
}

pub fn close(p: *Game) void {
    p.view.close();
    p.live.drop();
    p.rates.deinit();
    p.said.deinit();
}

pub fn build(p: *Game, _: std.mem.Allocator, ui: Ui.View) !void {
    if (p.live.table == null) p.live = p.shared.api.graphics().live("game");
    if (p.live.table != null) p.live.drawings(ui.corner().menu("Shown"));
    ui.canvas(0, .init(p, draw));
}

fn draw(p: *Game, d: Ui.Draw, all: Vec2f) void {
    if (p.live.table == null) return;
    const now = units.nanos(p.shared.api);
    if (p.taken == 0 or now - p.taken >= described.often * std.time.ns_per_ms) {
        p.taken = now;
        p.take(now) catch {};
    }
    const room: Vec2f = .{ .x = all.x, .y = all.y - status_h };
    const colors = d.colors();
    if (room.x >= 8 and room.y >= 8) {
        d.rect(.zero, room, colors.well, 0, 0);
        // Ask for it here, as the game is only copied while something draws it
        const size: Vec2f = if (p.live.size()) |s| .{ .x = @floatFromInt(s.width), .y = @floatFromInt(s.height) } else room;
        const drawn = size.scale(@min(room.x / size.x, room.y / size.y));
        const at = room.sub(drawn).scale(0.5);
        p.live.draw(d, at, drawn);
        const r = &p.shared.rendering;
        const area = d.area(0, .zero, room);
        if (r.shown and area.pressed) if (Texture.partOf(area.at, at, drawn)) |spot| {
            r.clicked = spot;
            p.shared.raise = r.page;
        };
    }
    for (p.lines, 0..) |line, i| {
        const y = room.y + 4 + @as(f32, @floatFromInt(i)) * row_h;
        _ = d.text(.{ .x = 8, .y = y }, line, .{ .font = .code, .size = 12, .color = if (i == 0) colors.soft else colors.dim, .room = all.x - 16, .fit = .cut });
    }
}

fn take(p: *Game, now: u64) !void {
    _ = p.said.reset(.retain_capacity);
    p.lines = @splat("");
    const a = p.said.allocator();
    const api = p.shared.api;
    const s = p.live.stats();
    p.rates.begin(now);
    const frames = try p.rates.of(@backingInt(Counted.frames), api.time().frames().count());
    const copied = try p.rates.of(@backingInt(Counted.copied), s.copied);
    const missed = try p.rates.of(@backingInt(Counted.missed), s.missed);
    const size = p.live.size() orelse {
        p.lines[0] = s.problem.optional() orelse "Waiting for the game to draw.";
        return;
    };
    const format = if (api.graphics().frame()) |f| f.format.slice() else "";
    p.lines[0] = units.say(a, "{d} x {d}  {s}  {s}  {s} old", .{ size.width, size.height, Environment.deviceName(p.shared), format, time(a, p.live.age() orelse 0) });
    const how = if (s.way.get()) |way| switch (way) {
        .shared_texture => " (shared texture)",
        .memory => " (through memory)",
        else => "",
    } else "";
    p.lines[1] = units.say(a, "Game {d:.0} fps  Copied {d:.0}/s{s}  Missed {d:.0}/s  Render thread {s}", .{
        frames, copied, how, missed, time(a, s.cpu),
    });
}

fn time(a: std.mem.Allocator, seconds: f64) []const u8 {
    return units.time(a, @trunc(@max(seconds, 0) * std.time.ns_per_s));
}
