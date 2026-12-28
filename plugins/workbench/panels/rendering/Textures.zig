//! Textures: a picture of each the game has, or that the frame or what's picked uses. The selected one is marked in the game.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const details = @import("details.zig");
const label = @import("../frames/label.zig");
const names = @import("names.zig");
const units = @import("../../units.zig");
const Order = @import("Order.zig");
const Replacing = @import("../../Replacing.zig");
const Scope = @import("scope.zig").Scope;
const Shared = @import("../../Shared.zig");
const Span = @import("../../places/Span.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Textures = @This();

view: described.Described(Textures),
shared: *Shared,
scope: Scope = .loaded,
filter: std.ArrayList(u8) = .empty,

/// Only those that are replaced.
only_replaced: bool = false,

/// What's shown, copied when it can have changed.
all: std.ArrayList(W.SeenTexture) = .empty,
order: Order,
copied_at: u64 = 0,
turn: u32 = 0,

/// How many the game has loaded, and how many are replaced, as they were last said.
loaded: usize = 0,
replaced: usize = 0,

top: f32 = 0,
picked: ?W.SeenTexture = null,

/// For a frame's text.
said: std.heap.ArenaAllocator,

const least_w = 118;
const gap = 6;
const says_h = 20;

pub fn open(p: *Textures, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .order = .init(shared.a), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("textures"), .title = .from("Textures"), .icon = .from("image") });
}

pub fn close(p: *Textures) void {
    p.view.close();
    p.filter.deinit(p.shared.a);
    p.all.deinit(p.shared.a);
    p.order.deinit();
    p.said.deinit();
}

pub fn used(p: *Textures) void {
    if (p.picked != null) p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Textures) void {
    const now = units.nanos(p.shared.api);
    const is_turned = p.turn != p.shared.rendering.taken.turn;
    if (!is_turned and p.copied_at != 0 and now -| p.copied_at < described.often * std.time.ns_per_ms) return;
    p.turn = p.shared.rendering.taken.turn;
    p.copied_at = now;
    const had = .{ p.loaded, p.replaced };
    p.copy() catch {};
    if (is_turned or !std.meta.eql(had, .{ p.loaded, p.replaced })) p.view.changed();
}

/// Copies them again, by the next frame.
fn again(p: *Textures) void {
    p.copied_at = 0;
}

fn copy(p: *Textures) !void {
    const a = p.shared.a;
    const t = &p.shared.rendering.taken;
    p.all.clearRetainingCapacity();
    const loaded = p.shared.api.graphics().textures();
    p.loaded = loaded.len;
    p.replaced = 0;
    for (loaded) |*x| p.replaced += @intFromBool(p.shared.replacing.has(x));
    if (p.replaced == 0) p.only_replaced = false;
    p.scope = p.scope.usable(p.counts());
    switch (p.scope) {
        .draw => for (t.frame.?.textures(t.draw.?)) |x| if (t.texture(x.handle)) |one| try p.all.append(a, one.*),
        .step => if (t.pass) |i| for (t.uses[i].textures) |u| try p.all.append(a, t.textures[u.of]),
        .frame => try p.all.appendSlice(a, t.textures),
        .loaded => {
            try p.all.appendSlice(a, loaded);
            try p.order.sort(W.SeenTexture, p.all.items, names.keyOf);
        },
    }
    var n: usize = 0;
    for (p.all.items) |x| if (p.lets(&x)) {
        p.all.items[n] = x;
        n += 1;
    };
    p.all.shrinkRetainingCapacity(n);
}

fn counts(p: *Textures) [4]?usize {
    const t = &p.shared.rendering.taken;
    const frame = t.frame orelse return .{ p.loaded, null, null, null };
    return .{ p.loaded, t.textures.len, if (t.pass) |i| t.uses[i].textures.len else null, if (t.draw) |c| frame.textures(c).len else null };
}

fn lets(p: *Textures, x: *const W.SeenTexture) bool {
    if (p.only_replaced and !p.shared.replacing.has(x)) return false;
    if (p.filter.items.len == 0) return true;
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    return std.ascii.findIgnoreCase(units.say(a, "{s} {s}", .{ names.titleOf(a, x), names.typeOf(x) }), p.filter.items) != null;
}

pub fn build(p: *Textures, a: std.mem.Allocator, in: Ui.View) !void {
    const r = &p.shared.rendering;
    const ui = in.with(.{ .spacing = 0 }).column();
    const top = ui.toolbar();
    try p.scope.build(a, top, p.counts(), p, setScope);
    top.with(.{ .key = .from("filter"), .grow = 1, .tip = .from("By size, format or type, like 1024, BC7 or Cube") }).search("Filter", p.filter.items, .init(p, setFilter));
    if (p.replaced > 0) top.with(.{ .key = .from("replaced"), .size = .small, .on = p.only_replaced }).button(units.say(a, "Replaced {d}", .{p.replaced}), .init(p, turnReplaced));
    r.sayLate(top);
    ui.with(.{ .key = .from("tiles") }).canvas(0, .init(p, draw));

    const one = p.picked;
    in.with(.{ .enabled = one != null }).command("Open", &.{}, .init(p, openPicked));
    in.with(.{ .enabled = if (one) |x| Replacing.canReplace(&x) else false }).command("Replace...", &.{}, .init(p, replace));
    if (one) |x| if (p.shared.replacing.has(&x)) in.command("Put the game's back", &.{}, .init(p, putBack));
    if (one) |x| in.command("Copy handle", &.{}, try lib_view.handlers.press(a, Shared.copyAddress, .{ p.shared, @as(usize, @intCast(x.handle)) }));
}

fn draw(p: *Textures, d: Ui.Draw, all: Vec2f) void {
    const colors = d.colors();
    const r = &p.shared.rendering;
    r.small.tidy();
    _ = p.said.reset(.retain_capacity);
    if (p.all.items.len == 0) {
        const says = if (p.filter.items.len > 0) "No matches." else if (r.taken.taking != null) "Taking a frame..." else if (p.scope == .step) "This step uses none." else if (p.scope == .draw) "This draw uses none." else "None yet.";
        _ = d.text(.{ .x = 12, .y = 10 }, says, .{ .color = colors.dim });
        return;
    }
    const wide = all.x - Span.wide - gap;
    const across: usize = @trunc(@max(wide / least_w, 1));
    const each = wide / @as(f32, @floatFromInt(across));
    const side = each - gap;
    const high = side + says_h + gap;
    const lines = std.math.divCeil(usize, p.all.items.len, across) catch unreachable;
    const whole = @as(f32, @floatFromInt(lines)) * high + gap;
    const area = d.area(0, .zero, .{ .x = all.x - Span.wide, .y = all.y });
    p.top += area.wheel * high / 2;
    if (whole > all.y) if (d.scrollbar(1, .{ .x = all.x - Span.wide, .y = 0 }, .{ .x = Span.wide, .y = all.y }, p.top, all.y, whole)) |to| {
        p.top = @floatCast(to);
    };
    p.top = std.math.clamp(p.top, 0, @max(whole - all.y, 0));

    const first: usize = @trunc(p.top / high);
    var i = first * across;
    while (i < p.all.items.len) : (i += 1) {
        const x = &p.all.items[i];
        const at: Vec2f = .{ .x = gap + @as(f32, @floatFromInt(i % across)) * each, .y = gap + @as(f32, @floatFromInt(i / across)) * high - p.top };
        if (at.y >= all.y) break;
        const size: Vec2f = .{ .x = side, .y = side + says_h };
        const is_over = area.over and area.at.x >= at.x and area.at.y >= at.y and area.at.x < at.x + size.x and area.at.y < at.y + size.y;
        const is_picked = if (p.picked) |one| names.keyOf(&one) == names.keyOf(x) else false;
        d.rect(at, size, if (is_picked) colors.selected else colors.card, 0, 0);
        const room: Vec2f = .{ .x = side, .y = side };
        if (r.small.get(names.keyOf(x), x)) |one| one.draw(d.within(at, room), room);
        d.rect(at, size, if (is_picked) colors.accent else if (is_over) colors.lineOn else colors.lineStrong, 0, 1);
        _ = label.put(d, .{ .x = at.x + 6, .y = at.y + side + 2 }, side - 12, .left, if (is_picked) colors.accent else colors.soft, names.shortSize(p.said.allocator(), x));
        if (p.shared.replacing.has(x)) {
            const tag: Vec2f = .{ .x = 62, .y = 16 };
            d.rect(at.add(.{ .x = 4, .y = 4 }), tag, colors.bg, 0, 0);
            _ = label.put(d, at.add(.{ .x = 4, .y = 4 }), tag.x, .center, colors.warn, "Replaced");
        }
        if (is_over and (area.pressed or area.right)) p.pick(x.*);
        if (is_over and area.doubled) r.opens = .{ .texture = x.* };
    }
}

fn pick(p: *Textures, x: W.SeenTexture) void {
    p.picked = x;
    p.shared.rendering.select(.{ .texture = x });
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
    p.view.changed();
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Textures = @ptrCast(@alignCast(ctx));
    const x = p.picked orelse return ui.with(.{ .tone = .quiet }).text("Select a texture to see more.");
    try details.texture(.init(ui, a, p.shared, null), &x, null);
}

// Actions

fn setScope(p: *Textures, to: Scope) void {
    if (p.scope != to) p.top = 0;
    p.scope = to;
    p.again();
    p.view.changed();
}

fn setFilter(p: *Textures, to: []const u8) void {
    p.filter.clearRetainingCapacity();
    p.filter.appendSlice(p.shared.a, to) catch {};
    p.top = 0;
    p.again();
}

fn turnReplaced(p: *Textures) void {
    p.only_replaced = !p.only_replaced;
    p.top = 0;
    p.again();
}

fn replace(p: *Textures) void {
    if (p.picked) |x| p.shared.replacing.pick(x);
}

fn putBack(p: *Textures) void {
    if (p.picked) |x| p.shared.replacing.putBack(x);
}

fn openPicked(p: *Textures) void {
    if (p.picked) |x| p.shared.rendering.opens = .{ .texture = x };
}
