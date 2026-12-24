//! The sidebar: screens, recent games, and icons for settings, about and what's going on, with more on hover. `tell` is for the model's thread, `draw` for the window's.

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

    /// How many plugins have updates.
    updates: usize = 0,

    /// How many dev plugins can't load, if shown.
    problems: ?usize = null,
    version: []const u8 = "",

    /// A newer version, offered.
    newest: ?[]const u8 = null,

    /// The names of anti-cheat running on the PC, or empty.
    anticheat: []const u8 = "",

    recent: []const Recent = &.{},

    /// Who's signed in, null for a guest.
    name: ?[]const u8 = null,
    signing_in: bool = false,
    problem: ?[]const u8 = null,

    /// The account's page on the site, empty till it's known.
    page: []const u8 = "",

    /// Their picture, held till the next `tell`.
    picture: ?*gpu.Image = null,

    fn deinit(s: *Shown) void {
        if (s.picture) |p| p.release();
        s.arena.deinit();
    }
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
    n.shown.deinit();
    n.logo.release();
}

/// What the model knows has changed.
pub fn tell(n: *Nav) void {
    const m = n.m;
    var next: Shown = .{ .arena = .init(n.a), .up = m.daemon != null, .screen = m.screen, .sessions = m.sessions.items.len, .updates = m.plugins.updates(), .problems = if (m.prefs.saved.showDevelop) m.machine.problems() else null };
    next.without = if (m.without(next.arena.allocator())) |list| list.len else |_| 0;
    next.recent = recentOf(next.arena.allocator(), m) catch &.{};
    if (m.updates.info()) |x| next.version = next.arena.allocator().dupe(u8, x.version.slice()) catch "";
    if (m.updates.offered()) |v| next.newest = next.arena.allocator().dupe(u8, v) catch null;
    next.anticheat = namesOf(next.arena.allocator(), m.anticheat.items) catch "";
    if (m.account.info()) |x| {
        const a = next.arena.allocator();
        next.name = if (x.name.optional()) |v| a.dupe(u8, v) catch null else null;
        next.signing_in = x.signingIn;
        next.problem = if (x.problem.optional()) |v| a.dupe(u8, v) catch null else null;
        next.page = a.dupe(u8, x.page.slice()) catch "";
        next.picture = m.account.look();
    }
    n.lock.lock();
    std.mem.swap(Shown, &n.shown, &next);
    n.lock.unlock();
    next.deinit();
}

fn namesOf(a: std.mem.Allocator, all: []const W.AntiCheat) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (all, 0..) |one, i| try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", one.label.slice() });
    return names.items;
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
    for ([_]Model.Screen{ .library, .running, .plugins, .develop }, [_][:0]const u8{ "LIBRARY", "RUNNING", "PLUGINS", "DEVELOP" }) |screen, label| {
        if (screen == .develop and n.shown.problems == null) continue;
        const count = switch (screen) {
            .running => n.shown.sessions,
            .plugins => n.shown.updates,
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

    const icons: Rect = .{ .x = r.x + 18, .y = r.bottom() - 82, .w = r.w - 36, .h = 36 };
    const you: Rect = .{ .x = icons.x, .y = icons.y - 8 - 12 - 48, .w = icons.w, .h = 48 };
    y += 22;
    if (n.shown.recent.len > 0) _ = p.text(ui.display(11, 3).in(t.dim), r.x + 18, y, "RECENT");
    y += 20;
    for (n.shown.recent, 0..) |*one, i| {
        // As many as fit
        if (y + 40 > you.y - 16) break;
        c.ImGui_PushIDInt(@intCast(i));
        defer c.ImGui_PopID();
        if (recent(ui, .{ .x = r.x + 18, .y = y, .w = r.w - 36, .h = 40 }, one)) n.m.open(one.id);
        y += 46;
    }

    n.account(ui, you);
    p.fill(.{ .x = icons.x, .y = icons.y - 8, .w = icons.w, .h = 1 }, t.line);
    var at: Rect = .{ .x = icons.x, .y = icons.y, .w = icons.h, .h = icons.h };
    if (iconButton(ui, "settings", at, kit.icon.named("settings"), t.text, n.shown.screen == .settings, "Settings")) n.m.go(.settings, "");
    at.x += at.w + 4;
    if (iconButton(ui, "about", at, kit.icon.named("info"), t.text, n.shown.screen == .about, "About")) n.m.go(.about, "");

    // What's going on, from the right
    at.x = icons.right() - at.w;
    const daemon = if (n.shown.up)
        std.fmt.allocPrint(ui.scratch(), "The daemon's online, with {d} {s}", .{ n.shown.sessions, if (n.shown.sessions == 1) "game" else "games" }) catch ""
    else
        "Reaching the daemon…";
    _ = iconButton(ui, "daemon", at, kit.icon.named("circle"), if (n.shown.up) t.accent else t.danger, false, daemon);
    if (n.shown.anticheat.len > 0) {
        at.x -= at.w + 4;
        const said = std.fmt.allocPrint(ui.scratch(), "Anti-cheat is running: {s}. It may notice Wraith in any game.", .{n.shown.anticheat}) catch "";
        _ = iconButton(ui, "anticheat", at, kit.icon.named("triangle-alert"), t.danger, false, said);
    }
    if (n.shown.newest) |v| {
        at.x -= at.w + 4;
        const said = std.fmt.allocPrint(ui.scratch(), "Update to {s}", .{v}) catch "";
        if (iconButton(ui, "update", at, kit.icon.named("circle-arrow-up"), t.accent, false, said)) n.m.updates.want();
    }
    madeBy(ui, .{ .x = r.x, .y = icons.bottom() + 12, .w = r.w, .h = 18 }, n.shown.version);
}

/// Who's signed in, with a picture and their name, or Guest. Click to sign in, or for the account's page.
fn account(n: *Nav, ui: *kit.Widgets, r: Rect) void {
    const t = &ui.theme.colors;
    const p = ui.p;
    const shown = &n.shown;
    const s = ui.item("account", r, shown.screen == .account);
    p.fill(r, fade(t.second, 0.06 + 0.08 * s.hover));
    p.outline(.rect(r), t.line, 1);
    const pic: Rect = .{ .x = r.x + 8, .y = r.y + 8, .w = r.h - 16, .h = r.h - 16 };
    const shape: paint.Shape = .cut(pic, 6, 6);
    if (shown.picture) |image| ui.picture(p, .{ .image = image }, shape.slice(), pic, 0xFFFFFFFF, false) else {
        p.fillShape(shape, if (shown.name != null) fade(t.accent, 0.25) else fade(t.dim, 0.25));
        ui.icon(pic, 18, if (shown.name != null) t.accent else t.dim, kit.icon.named("user"));
    }
    const x = pic.right() + 10;
    const room = r.right() - 10 - x;
    const name = ui.body(16);
    const note = ui.body(12).in(if (shown.problem != null) t.danger else t.dim);
    const under = if (shown.problem) |why| why else if (shown.signing_in) "Finish in the browser" else if (shown.name != null) "Your account" else "Sign in";
    const top = r.y + (r.h - name.height() - note.height()) / 2;
    p.textWithin(name, x, top, room, shown.name orelse "Guest");
    p.textWithin(note, x, top + name.height(), room, under);
    if ((s.entered orelse 0) > 0.3) ui.tip(if (shown.problem) |why| why else if (shown.name != null) "Your account" else "Sign in on the site");
    if (!s.clicked) return;
    if (shown.name != null) n.m.go(.account, "") else n.m.account.wantSignIn();
}

/// A square icon to click, with what it's for on hover. Whether it's clicked.
fn iconButton(ui: *kit.Widgets, id: [*:0]const u8, r: Rect, of: u21, color: paint.Color, on: bool, said: []const u8) bool {
    const t = &ui.theme.colors;
    const s = ui.item(id, r, on);
    if (on) ui.p.fill(r, fade(t.accent, 0.12)) else if (s.hover > 0) ui.p.fill(r, fade(t.second, 0.12 * s.hover));
    ui.icon(r, 18, if (on) t.accent else color, of);
    if ((s.entered orelse 0) > 0.3) ui.tip(said);
    return s.clicked;
}

/// "v1.2.0 made with a heart by Tailflare", centred in `r`, without the version till it's known.
fn madeBy(ui: *kit.Widgets, r: Rect, version: []const u8) void {
    const s = ui.body(12).in(ui.theme.colors.dim);
    const heart = 12;
    const gap = 4;
    const made = if (version.len > 0) std.fmt.allocPrint(ui.scratch(), "v{s} made with", .{version}) catch "Made with" else "Made with";
    const before = s.width(made);
    const after = s.width("by Tailflare");
    var x = r.x + (r.w - before - heart - after - 2 * gap) / 2;
    ui.p.textIn(s, .{ .x = x, .y = r.y, .w = before, .h = r.h }, .left, made);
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
