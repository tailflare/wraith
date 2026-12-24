//! Shaders: those the game's made, with the stage, hash and draws of each, the most drawn first. The one selected is marked in the game.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const listing = @import("../Rows.zig");
const names = @import("names.zig");
const Facts = @import("../../places/Facts.zig");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Shaders = @This();

view: described.Described(Shaders),
shared: *Shared,
rows: listing.Rows(Row),

/// Only those bound in the last frame.
in_use: bool = true,

/// 0 for all, or one of `stages` after that.
stage: u32 = 0,

/// The row last marked.
marked: u64 = 0,

const stages = [_]W.ShaderStage{ .vertex, .hull, .domain, .geometry, .pixel, .compute };
const stage_names = [_]skry.String{ .from("All"), .from("Vertex"), .from("Hull"), .from("Domain"), .from("Geometry"), .from("Pixel"), .from("Compute") };

const columns = [_]Ui.Column{
    .{ .title = .from("Stage"), .part = 12, .digits = 7 },
    .{ .title = .from("Hash"), .part = 26, .digits = 16 },
    .{ .title = .from("Size"), .part = 12, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Draws"), .part = 9, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Times bound"), .part = 10, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Handle"), .part = 14, .digits = 10, .@"align" = .right, .extra = true },
};

const Row = struct {
    key: u64,
    what: W.SeenShader,

    /// Those under the mouse stay there as their draws change.
    pub const holds = true;

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        const s = &r.what;
        return switch (column) {
            0 => names.stageOf(s),
            1 => names.hashOf(a, s),
            2 => if (s.length > 0) units.size(a, s.length) else "",
            3 => if (s.draws.get()) |n| units.count(a, n) else "",
            4 => units.count(a, s.uses),
            else => units.say(a, "{X}", .{s.handle}),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            1 => .soft,
            3 => if (r.what.draws.get()) |n| (if (n > 0) .main else .quiet) else .quiet,
            else => .quiet,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        const x = &a.what;
        const y = &b.what;
        return switch (column) {
            0 => listing.words(names.stageOf(x), names.stageOf(y)),
            1 => std.math.order(x.hash, y.hash),
            2 => std.math.order(x.length, y.length),
            3 => std.math.order(x.draws.get() orelse 0, y.draws.get() orelse 0),
            4 => std.math.order(x.uses, y.uses),
            else => std.math.order(x.handle, y.handle),
        };
    }
};

pub fn open(p: *Shaders, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 3, .down = true }) };
    p.view.open(shared, p, .{ .key = .from("shaders"), .title = .from("Shaders"), .icon = .from("code") });
}

pub fn close(p: *Shaders) void {
    p.view.close();
    p.rows.deinit();
}

pub fn used(p: *Shaders) void {
    if (p.rows.picked() != null) p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

/// Marks the one selected.
pub fn seen(p: *Shaders) void {
    const one = p.rows.picked();
    const key = if (one) |x| x.key else 0;
    if (key == p.marked) return;
    const had = p.marked != 0;
    p.marked = key;
    const r = &p.shared.rendering;
    if (one) |x| {
        r.select(.{ .shader = x.what });
        p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
    } else if (had and r.at != null and r.at.? == .shader) r.select(null);
    p.view.changed();
}

pub fn build(p: *Shaders, a: std.mem.Allocator, ui_: Ui.View) !void {
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const top = ui.toolbar();
    top.with(.{ .key = .from("filter"), .grow = 1 }).search("Filter", p.rows.filter.items, .init(&p.rows, listing.Rows(Row).setFilter));
    top.with(.{ .key = .from("in use"), .size = .small, .on = p.in_use, .tip = .from("Only those used in the last frame") }).button("In use", .init(p, turnInUse));
    top.with(.{ .key = .from("stage"), .width = 100 }).choice("", &stage_names, p.stage, .init(p, setStage));
    ui.live(described.often, .init(p, list));

    const one = p.rows.picked();
    ui_.with(.{ .enabled = one != null }).command("Open", &.{}, .init(p, openPicked));
    p.rows.copying(ui_, p.shared.keys.panel.now.copy);
    if (one) |x| if (x.what.hash != 0) {
        ui_.command("Copy hash", &.{}, try lib_view.handlers.press(a, Shared.copy, .{ p.shared, names.hashOf(a, &x.what) }));
    };
}

fn list(p: *Shaders, ui: Ui.View) void {
    p.rows.restart();
    for (p.shared.api.graphics().shaders()) |s| {
        if (p.in_use and !std.meta.eql(s.idle.get(), 0)) continue;
        if (p.stage > 0 and !std.meta.eql(s.stage.get(), stages[p.stage - 1])) continue;
        p.rows.add(.{ .key = listing.keyOf(.{ s.handle, names.stageOf(&s), s.hash }), .what = s }) catch break;
    }
    p.view.count(p.rows.all.items.len);
    p.rows.table(ui, if (p.in_use) "None used in the last frame." else "None yet.", .init(p, openOne)) catch {};
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Shaders = @ptrCast(@alignCast(ctx));
    const x = p.rows.picked() orelse return ui.with(.{ .tone = .quiet }).text("Select a shader to see more.");
    const f: Facts = .init(ui, a, p.shared, null);
    const top = f.heading("A shader of the game's", names.shaderTitle(a, &x.what));
    top.with(.{ .key = .from("open"), .size = .small }).button("Open", .init(p, openPicked));
    try names.shader(f, &x.what);
}

// Actions

fn turnInUse(p: *Shaders) void {
    p.in_use = !p.in_use;
}

fn setStage(p: *Shaders, to: u32) void {
    p.stage = @min(to, @as(u32, stages.len));
}

fn openOne(p: *Shaders, key: u64) void {
    if (p.rows.find(key)) |x| p.shared.rendering.opens = .{ .shader = x.what };
}

fn openPicked(p: *Shaders) void {
    if (p.rows.picked()) |x| p.shared.rendering.opens = .{ .shader = x.what };
}
