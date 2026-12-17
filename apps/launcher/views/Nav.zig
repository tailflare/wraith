//! The sidebar: screens, recent games and the daemon's state. `tell` is for the model's thread, `draw` for the window's.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const gpu = @import("lib_gpu");
const c = @import("lib_imgui").c;
const wraith = @import("wraith");
const resources = @import("shared_resources");
const Covers = @import("../model/Covers.zig");
const Model = @import("../model/Model.zig");
const words = @import("../model/words.zig");
const colors = @import("colors.zig");

const W = wraith.Wraith;
const paint = kit.paint;
const Rect = paint.Rect;
const fade = paint.fade;

const Nav = @This();

pub const width = 240;

a: std.mem.Allocator,
m: *Model,
logo: *gpu.Image,

/// Over `shown`.
lock: os.sync.Mutex = .{},
shown: Shown,

const Shown = struct {
    arena: std.heap.ArenaAllocator,
    up: bool = false,
    screen: Model.Screen = .library,
    sessions: usize = 0,

    /// How many games are running without Wraith.
    without: usize = 0,

    /// How many dev plugins can't load, if shown.
    problems: ?usize = null,
    version: []const u8 = "",

    /// A newer version, offered.
    newest: ?[]const u8 = null,
    recent: []const Recent = &.{},
};

const Recent = struct {
    name: []const u8,
    id: []const u8,
    live: bool,

    /// The current page.
    picked: bool,
    cover: *Covers.Cover,
    sun: paint.Color,
};

pub fn init(a: std.mem.Allocator, m: *Model) !Nav {
    return .{ .a = a, .m = m, .logo = try .read(a, resources.logo_png, .{ .width = 200, .height = 200 }), .shown = .{ .arena = .init(a) } };
}

pub fn deinit(n: *Nav) void {
    n.shown.arena.deinit();
    n.logo.release();
}

/// What the model knows has changed.
pub fn tell(n: *Nav) void {
    const m = n.m;
    var next: Shown = .{ .arena = .init(n.a), .up = m.daemon != null, .screen = m.screen, .sessions = m.sessions.items.len, .problems = if (m.prefs.saved.showDevelop) m.machine.problems() else null };
    next.without = if (m.without(next.arena.allocator())) |list| list.len else |_| 0;
    next.recent = recentOf(next.arena.allocator(), m) catch &.{};
    if (m.updates.info()) |x| next.version = next.arena.allocator().dupe(u8, x.version.slice()) catch "";
    if (m.updates.offered()) |v| next.newest = next.arena.allocator().dupe(u8, v) catch null;
    n.lock.lock();
    std.mem.swap(Shown, &n.shown, &next);
    n.lock.unlock();
    next.arena.deinit();
}

/// Running games first, then the most recent.
fn recentOf(a: std.mem.Allocator, m: *Model) ![]const Recent {
    const most = 5;
    var all: std.ArrayList(*const W.Install) = .empty;
    for (m.sessions.items) |*s| try all.append(a, m.gameOf(s.install.id.slice()) orelse &s.install);
    const live = all.items.len;
    for (m.games.items) |*g| if (g.lastPlayed.has and m.sessionOf(g.id.slice()) == null) try all.append(a, g);
    std.mem.sort(*const W.Install, all.items[live..], {}, struct {
        fn later(_: void, x: *const W.Install, y: *const W.Install) bool {
            return x.lastPlayed.value > y.lastPlayed.value;
        }
    }.later);
    const out = try a.alloc(Recent, @min(all.items.len, most));
    for (out, all.items[0..out.len], 0..) |*to, g, i| to.* = .{
        .name = try a.dupe(u8, words.nameOf(g)),
        .id = try a.dupe(u8, g.id.slice()),
        .live = i < live,
        .picked = m.screen == .game and std.mem.eql(u8, m.game_id.items, g.id.slice()),
        .cover = try m.covers.of(g.id.slice(), .tall),
        .sun = @byteSwap(colors.Palette.of(g.id.slice()).sun),
    };
    return out;
}

pub fn draw(n: *Nav, ui: *kit.Widgets, r: Rect) void {
    const t = &ui.theme.colors;
    const p = ui.p;
    p.fill(r, t.side);
    p.clip(r);
    p.light(.{ .x = r.x + r.w * 0.3, .y = r.y }, 260, 200, fade(t.second, 0.22));
    p.unclip();
    p.down(.{ .x = r.right() - 2, .y = r.y, .w = 2, .h = r.h }, &ui.theme.neonStops());
    n.brand(ui, r.x + 18, r.y + 20);

    n.lock.lock();
    defer n.lock.unlock();
    var buf: [2][32]u8 = undefined;
    var y = r.y + 96;
    for ([_]Model.Screen{ .library, .running, .develop, .settings, .about }, [_][:0]const u8{ "LIBRARY", "RUNNING", "DEVELOP", "SETTINGS", "ABOUT" }) |screen, label| {
        if (screen == .develop and n.shown.problems == null) continue;
        const count = switch (screen) {
            .running => n.shown.sessions,
            .develop => n.shown.problems.?,
            else => 0,
        };
        const without = if (screen == .running) n.shown.without else 0;
        const badges = [_]kit.Widgets.Badge{
            .{ .text = std.fmt.bufPrint(&buf[0], "{d}", .{count}) catch unreachable, .color = if (screen == .develop) t.warn else t.accent },
            .{ .text = std.fmt.bufPrint(&buf[1], "{d}", .{without}) catch unreachable, .color = t.dim, .hollow = true },
        };
        if (ui.nav(label, .{ .x = r.x + 18, .y = y, .w = r.w - 36, .h = 42 }, n.shown.screen == screen, label, badges[@intFromBool(count == 0)..if (without == 0) 1 else 2])) n.m.go(screen, "");
        y += 46;
    }

    const status: Rect = .{ .x = r.x + 18, .y = r.bottom() - 100, .w = r.w - 36, .h = 60 };
    const offer: Rect = .{ .x = status.x, .y = status.y - 50, .w = status.w, .h = 40 };
    const above = if (n.shown.newest != null) offer.y else status.y;
    y += 22;
    if (n.shown.recent.len > 0) _ = p.text(ui.display(11, 3).in(t.dim), r.x + 18, y, "RECENT");
    y += 20;
    for (n.shown.recent, 0..) |*one, i| {
        // As many as fit
        if (y + 40 > above - 10) break;
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        if (recent(ui, .{ .x = r.x + 18, .y = y, .w = r.w - 36, .h = 40 }, one)) n.m.open(one.id);
        y += 46;
    }

    if (n.shown.newest) |v| {
        const label = std.fmt.allocPrint(ui.scratch(), "UPDATE TO {s}", .{v}) catch "UPDATE";
        if (ui.button("update", offer, .edge, label)) n.m.updates.want();
    }
    p.outline(.rect(status), t.line, 1);
    const small = ui.mono(12).in(t.dim);
    var dot = small.in(if (n.shown.up) t.accent else t.danger);
    dot.glow = .{ .color = dot.color, .radius = 8 };
    var x = p.text(small, status.x + 11, status.y + 12, "DAEMON ");
    x = p.text(dot, x, status.y + 12, "● ");
    _ = p.text(small, x, status.y + 12, if (n.shown.up) "ONLINE" else "REACHING…");
    const said = std.fmt.allocPrint(ui.scratch(), "{s}{s}{s}{d} {s}", .{ if (n.shown.version.len > 0) "v" else "", n.shown.version, if (n.shown.version.len > 0) " · " else "", n.shown.sessions, if (n.shown.sessions == 1) "SESSION" else "SESSIONS" }) catch "";
    _ = p.text(small, status.x + 11, status.y + 31, said);
    madeBy(ui, .{ .x = r.x, .y = status.bottom() + 12, .w = r.w, .h = 18 });
}

/// "Made with a heart by Tailflare", centred in `r`.
fn madeBy(ui: *kit.Widgets, r: Rect) void {
    const s = ui.body(12).in(ui.theme.colors.dim);
    const heart = 12;
    const gap = 4;
    const before = s.width("Made with");
    const after = s.width("by Tailflare");
    var x = r.x + (r.w - before - heart - after - 2 * gap) / 2;
    ui.p.textIn(s, .{ .x = x, .y = r.y, .w = before, .h = r.h }, .left, "Made with");
    x += before + gap;
    ui.icon(.{ .x = x, .y = r.y, .w = heart, .h = r.h }, heart, ui.theme.colors.second, kit.icon.named("heart"));
    x += heart + gap;
    ui.p.textIn(s, .{ .x = x, .y = r.y, .w = after, .h = r.h }, .left, "by Tailflare");
}

/// The logo and name. Click for the library.
fn brand(n: *Nav, ui: *kit.Widgets, x: f32, y: f32) void {
    const p = ui.p;
    const side = 50;
    if (ui.press("brand", .{ .x = x, .y = y, .w = width - 36, .h = side }).clicked) n.m.go(.library, "");
    const turn: f32 = @floatCast(@mod(ui.time / 3.2, 1) * std.math.tau);
    const r: Rect = .{ .x = x, .y = y - 1.5 * (1 - @cos(turn)), .w = side, .h = side };
    const from = p.mark();
    ui.picture(p, .{ .image = n.logo }, paint.Shape.rect(r).slice(), r, 0xFFFFFFFF, false);
    p.tilt(from, .{ .x = r.x + side / 2, .y = r.y + side / 2 }, std.math.degreesToRadians(-1.5) * @cos(turn));
    var name = ui.heavy(20, 4);
    name.glow = .{ .color = fade(ui.theme.colors.third, 0.35), .radius = 14 };
    p.textIn(name, .{ .x = x + side + 8, .y = y, .w = width - 36 - side - 8, .h = side }, .left, "WRAITH");
}

/// Whether it's clicked.
fn recent(ui: *kit.Widgets, r: Rect, one: *const Recent) bool {
    const t = &ui.theme.colors;
    const p = ui.p;
    const s = ui.item("recent", r, one.picked);
    if (one.picked) {
        p.fill(r, fade(t.accent, 0.12));
        p.fill(.{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, t.accent);
    } else if (s.hover > 0) p.fill(r, fade(t.second, 0.12 * s.hover));
    const chip: Rect = .{ .x = r.x + 12, .y = r.y + 7, .w = 26, .h = 26 };
    const shape: paint.Shape = .cut(chip, 6.5, 6.5);
    const image = one.cover.look();
    defer if (image) |i| i.release();
    if (image) |i| ui.picture(p, .{ .image = i }, shape.slice(), chip, 0xFFFFFFFF, false) else p.fillShape(shape, one.sun);
    const name = ui.body(16);
    p.textWithin(name, r.x + 48, r.y + (r.h - name.height()) / 2, r.w - 58 - if (one.live) @as(f32, 44) else 0, one.name);
    if (!one.live) return s.clicked;
    var live = ui.display(11, 1).in(t.accent);
    live.glow = .{ .color = t.accent, .radius = 8 };
    p.textIn(live, .{ .x = r.x, .y = r.y, .w = r.w - 10, .h = r.h }, .right, "LIVE");
    return s.clicked;
}
