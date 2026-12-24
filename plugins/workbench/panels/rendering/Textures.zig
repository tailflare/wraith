//! Textures: those the game's made, with a small picture of each, the most drawn first. The one selected is marked in the game.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const listing = @import("../Rows.zig");
const names = @import("names.zig");
const Facts = @import("../../places/Facts.zig");
const Shared = @import("../../Shared.zig");
const Small = @import("Small.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Textures = @This();

view: described.Described(Textures),
shared: *Shared,
rows: listing.Rows(Row),
small: Small,

/// Only those bound in the last frame.
in_use: bool = true,

show: Show = .all,

/// The row last marked.
marked: u64 = 0,

const Show = enum(u32) { all, read, drawn };

const columns = [_]Ui.Column{
    .{ .part = 0, .digits = 5, .sorts = false },
    .{ .title = .from("Size"), .part = 14, .digits = 9, .down = true },
    .{ .title = .from("Format"), .part = 18, .digits = 9 },
    .{ .title = .from("Draws"), .part = 8, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Type"), .part = 14, .digits = 8, .extra = true },
    .{ .title = .from("Mips"), .part = 6, .digits = 4, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Times written"), .part = 10, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Times bound"), .part = 10, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Handle"), .part = 14, .digits = 10, .@"align" = .right, .extra = true },
};

const Row = struct {
    key: u64,
    what: W.SeenTexture,

    /// Null if the game's API doesn't give them.
    small: ?*Small,

    /// Those under the mouse stay there as their draws change.
    pub const holds = true;

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        const t = &r.what;
        return switch (column) {
            0 => "",
            1 => names.sizeOf(a, t),
            2 => t.format.slice(),
            3 => if (t.draws.get()) |n| units.count(a, n) else "",
            4 => names.typeOf(t),
            5 => units.count(a, t.levels),
            6 => units.count(a, t.writes),
            7 => units.count(a, t.uses),
            else => units.say(a, "{X}", .{t.handle}),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            1 => .plain,
            3 => if (r.what.draws.get()) |n| (if (n > 0) .main else .quiet) else .quiet,
            2 => .soft,
            else => .quiet,
        };
    }

    pub fn searches(column: usize) bool {
        return column != 0;
    }

    pub fn put(r: Row, column: usize, ui: Ui.View) bool {
        if (column != 0) return false;
        const s = r.small orelse return false;
        const one = s.get(r.key, &r.what) orelse return false;
        ui.with(.{ .key = .from("picture"), .width = 36 }).canvas(36, .init(one, Small.One.draw));
        return true;
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        const x = &a.what;
        const y = &b.what;
        return switch (column) {
            0 => .eq,
            1 => std.math.order(texelsOf(x), texelsOf(y)),
            2 => listing.words(x.format.slice(), y.format.slice()),
            3 => std.math.order(x.draws.get() orelse 0, y.draws.get() orelse 0),
            4 => listing.words(names.typeOf(x), names.typeOf(y)),
            5 => std.math.order(x.levels, y.levels),
            6 => std.math.order(x.writes, y.writes),
            7 => std.math.order(x.uses, y.uses),
            else => std.math.order(x.handle, y.handle),
        };
    }
};

fn texelsOf(t: *const W.SeenTexture) u64 {
    return @as(u64, t.size.width) * t.size.height * t.depth * t.layers;
}

pub fn open(p: *Textures, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 3, .down = true }), .small = .init(shared) };
    p.rows.size = .big;
    p.view.open(shared, p, .{ .key = .from("textures"), .title = .from("Textures"), .icon = .from("image") });
}

pub fn close(p: *Textures) void {
    p.view.close();
    p.small.deinit();
    p.rows.deinit();
}

pub fn used(p: *Textures) void {
    if (p.rows.picked() != null) p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

/// Marks the one selected.
pub fn seen(p: *Textures) void {
    const one = p.rows.picked();
    const key = if (one) |x| x.key else 0;
    if (key == p.marked) return;
    const had = p.marked != 0;
    p.marked = key;
    const r = &p.shared.rendering;
    if (one) |x| {
        r.select(.{ .texture = x.what });
        p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
    } else if (had and r.at != null and r.at.? == .texture) r.select(null);
    p.view.changed();
}

pub fn build(p: *Textures, a: std.mem.Allocator, ui_: Ui.View) !void {
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const top = ui.toolbar();
    top.with(.{ .key = .from("filter"), .grow = 1, .tip = .from("By size or format, like 1024 or BC7") }).search("Filter", p.rows.filter.items, .init(&p.rows, listing.Rows(Row).setFilter));
    if (p.knowsUses()) top.with(.{ .key = .from("in use"), .size = .small, .on = p.in_use, .tip = .from("Only those used in the last frame") }).button("In use", .init(p, turnInUse));
    top.with(.{ .key = .from("show"), .width = 100 }).choice("", &[_]skry.String{ .from("All"), .from("Only read"), .from("Drawn into") }, @backingInt(p.show), .init(p, setShow));
    ui.live(described.often, .init(p, list));

    const one = p.rows.picked();
    ui_.with(.{ .enabled = one != null }).command("Open", &.{}, .init(p, openPicked));
    p.rows.copying(ui_, p.shared.keys.panel.now.copy);
    if (one) |x| ui_.command("Copy handle", &.{}, try lib_view.handlers.press(a, Shared.copyAddress, .{ p.shared, @as(usize, @intCast(x.what.handle)) }));
}

/// D3D12 and Vulkan don't bind them one by one.
fn knowsUses(p: *const Textures) bool {
    return switch (p.shared.api.graphics().api() orelse return true) {
        .d3d12, .vulkan => false,
        else => true,
    };
}

fn list(p: *Textures, ui: Ui.View) void {
    p.small.tidy();
    p.rows.restart();
    const graphics = p.shared.api.graphics();
    const small = if (Small.works(graphics.api())) &p.small else null;
    const only_used = p.in_use and p.knowsUses();
    for (graphics.textures()) |t| {
        if (only_used and !std.meta.eql(t.idle.get(), 0)) continue;
        switch (p.show) {
            .all => {},
            .read => if (t.target) continue,
            .drawn => if (!t.target) continue,
        }
        p.rows.add(.{ .key = keyOf(&t), .what = t, .small = small }) catch break;
    }
    p.view.count(p.rows.all.items.len);
    p.rows.table(ui, if (only_used) "None used in the last frame." else "None yet.", .init(p, openOne)) catch {};
}

/// Another at the same address has another, unless it's just like it.
fn keyOf(t: *const W.SeenTexture) u64 {
    return listing.keyOf(.{ t.handle, t.size.width, t.size.height, t.levels, t.format.slice() });
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Textures = @ptrCast(@alignCast(ctx));
    const x = p.rows.picked() orelse return ui.with(.{ .tone = .quiet }).text("Select a texture to see more.");
    const f: Facts = .init(ui, a, p.shared, null);
    const top = f.heading("A texture of the game's", names.titleOf(a, &x.what));
    top.with(.{ .key = .from("open"), .size = .small }).button("Open", .init(p, openPicked));
    try names.texture(f, &x.what);
}

// Actions

fn turnInUse(p: *Textures) void {
    p.in_use = !p.in_use;
}

fn setShow(p: *Textures, to: u32) void {
    p.show = @fromBackingInt(@min(to, 2));
}

fn openOne(p: *Textures, key: u64) void {
    if (p.rows.find(key)) |x| p.shared.rendering.opens = .{ .texture = x.what };
}

fn openPicked(p: *Textures) void {
    if (p.rows.picked()) |x| p.shared.rendering.opens = .{ .texture = x.what };
}
