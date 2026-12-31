//! Plays the sounds in the asset that's picked, in Details.

const std = @import("std");
const Facts = @import("plugins_shared").Facts;
const Items = @import("plugins_shared").Items;
const Shared = @import("../../Shared.zig");
const Sound = @import("plugins_shared").Sound;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Heard = @This();

const wave_h = 110;

/// Its number. Null for none.
number: ?u32 = null,

items: Items,
sound: Sound,

/// Of those that can be played, which one's shown.
at: u32 = 0,

/// For a frame's text.
said: std.heap.ArenaAllocator,

pub fn init(shared: *Shared) Heard {
    return .{ .items = .init(&shared.common), .sound = .init(&shared.common), .said = .init(shared.a) };
}

pub fn deinit(h: *Heard) void {
    h.sound.deinit();
    h.items.deinit();
    h.said.deinit();
}

/// Stops it, unless it's of asset `number`.
pub fn keep(h: *Heard, number: ?u32) void {
    if (h.number == null or h.number == number) return;
    h.number = null;
    h.sound.clear();
}

pub fn build(h: *Heard, a: std.mem.Allocator, f: Facts, x: *const W.Asset) !void {
    if (h.number != x.number) {
        h.keep(null);
        h.number = x.number;
        h.at = 0;
        h.items.show(x.number);
    }
    if (h.items.follow()) h.show(a, x);
    const part = f.head("heard", "Sound");
    if (h.items.problem.get().len > 0) return part.note(.danger, h.items.problem.get());
    if (!h.items.is_known) return part.note(.quiet, "Opening...");
    if (h.items.any) {
        const all = try h.sounds(a);
        if (all.len == 0) return part.note(.quiet, "Nothing in it can be played.");
        if (all.len > 1) {
            const names = try a.alloc(skry.String, all.len);
            for (names, all) |*to, one| to.* = .from(one.name);
            part.ui.with(.{ .key = .from("which") }).choice("Which", names, h.at, .init(h, setAt));
        }
    }
    const tools = part.ui.with(.{ .key = .from("tools"), .spacing = 6 }).flow();
    try h.sound.build(a, part.ui, tools);
    part.ui.with(.{ .key = .from("wave") }).canvas(wave_h, .init(h, draw));
}

/// In the order its plugin has them.
fn sounds(h: *const Heard, a: std.mem.Allocator) ![]const Items.Item {
    var out: std.ArrayList(Items.Item) = .empty;
    for (h.items.rows.all.items) |one| if (one.has_sound) try out.append(a, one);
    return out.items;
}

/// The one that's shown, or null for an asset with only one.
pub fn item(h: *const Heard, a: std.mem.Allocator) !?u64 {
    const all = try h.sounds(a);
    return if (h.at < all.len) all[h.at].id() else null;
}

fn show(h: *Heard, a: std.mem.Allocator, x: *const W.Asset) void {
    if (!h.items.any) return h.sound.show(x.number, 0, Sound.nameOf(a, x.ids.slice(), ""));
    const all = h.sounds(a) catch return;
    if (h.at < all.len) h.sound.show(x.number, all[h.at].id(), Sound.nameOf(a, x.ids.slice(), all[h.at].name));
}

fn setAt(h: *Heard, to: u32) void {
    h.at = to;
    const number = h.number orelse return;
    const all = h.sound.common.api.assets().get(&[_]u32{number});
    if (all.len == 0) return;
    _ = h.said.reset(.retain_capacity);
    h.show(h.said.allocator(), &all[0]);
}

fn draw(h: *Heard, d: Ui.Draw, all: Vec2f) void {
    _ = h.said.reset(.retain_capacity);
    h.sound.draw(h.said.allocator(), d, all);
}
