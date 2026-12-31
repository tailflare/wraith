//! Shaders: those the game has, or that the frame or what's picked uses, beside the code of the selected one, which is marked in the game.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const details = @import("details.zig");
const listing = @import("plugins_shared").Rows;
const names = @import("names.zig");
const Order = @import("Order.zig");
const Scope = @import("scope.zig").Scope;
const ShaderCode = @import("ShaderCode.zig");
const Shared = @import("../../Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Shaders = @This();

view: described.Described(Shaders),
shared: *Shared,
rows: listing.Rows(Row),

scope: Scope = .loaded,
order: Order,
code: ShaderCode,

/// How many the game has loaded, as it was last said.
loaded: usize = 0,

turn: u32 = 0,

/// 0 for all, or one of `stages` after that.
stage: u32 = 0,

/// The row last marked.
marked: u64 = 0,

const stages = [_]W.ShaderStage{ .vertex, .hull, .domain, .geometry, .pixel, .compute };
const stage_names = [_]skry.String{ .from("All"), .from("Vertex"), .from("Hull"), .from("Domain"), .from("Geometry"), .from("Pixel"), .from("Compute") };

const columns = [_]Ui.Column{
    .{ .title = .from("Stage"), .part = 12, .digits = 7 },
    .{ .title = .from("Hash"), .part = 26, .digits = 16 },
    .{ .title = .from("Draws"), .part = 9, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("GPU"), .part = 12, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Size"), .part = 12, .digits = 7, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Handle"), .part = 14, .digits = 10, .@"align" = .right, .extra = true },
};

const Row = struct {
    key: u64,
    what: W.SeenShader,
    draws: ?u32 = null,
    nanos: u64 = 0,

    /// Those under the mouse stay there as their draws change.
    pub const holds = true;

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        const s = &r.what;
        return switch (column) {
            0 => names.stageOf(s),
            1 => names.hashOf(a, s),
            2 => if (r.draws) |n| units.count(a, n) else "",
            3 => if (r.nanos > 0) units.time(a, r.nanos) else "",
            4 => if (s.length > 0) units.size(a, s.length) else "",
            else => units.say(a, "{X}", .{s.handle}),
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            1 => .soft,
            2 => if ((r.draws orelse 0) > 0) .main else .quiet,
            else => .quiet,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        const x = &a.what;
        const y = &b.what;
        return switch (column) {
            0 => listing.words(names.stageOf(x), names.stageOf(y)),
            1 => std.math.order(x.hash, y.hash),
            2 => std.math.order(a.draws orelse 0, b.draws orelse 0),
            3 => std.math.order(a.nanos, b.nanos),
            4 => std.math.order(x.length, y.length),
            else => std.math.order(x.handle, y.handle),
        };
    }
};

pub fn open(p: *Shaders, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null), .order = .init(shared.a), .code = undefined };
    p.code = .init(shared, &p.view.page);
    p.view.open(shared, p, .{ .key = .from("shaders"), .title = .from("Shaders"), .icon = .from("code") });
}

pub fn close(p: *Shaders) void {
    p.code.deinit();
    p.view.close();
    p.order.deinit();
    p.rows.deinit();
}

pub fn used(p: *Shaders) void {
    if (p.rows.picked() != null) p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe });
}

/// Marks the one selected.
pub fn seen(p: *Shaders) void {
    p.code.seen();
    if (p.turn != p.shared.rendering.taken.turn) {
        p.turn = p.shared.rendering.taken.turn;
        p.view.changed();
    }
    const one = p.rows.picked();
    const key = if (one) |x| x.key else 0;
    if (key == p.marked) return;
    const had = p.marked != 0;
    p.marked = key;
    const r = &p.shared.rendering;
    if (one) |x| {
        r.select(.{ .shader = x.what });
        p.code.show(x.what);
        p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe });
    } else if (had and r.at != null and r.at.? == .shader) r.select(null);
    p.view.changed();
}

pub fn build(p: *Shaders, a: std.mem.Allocator, ui_: Ui.View) !void {
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const r = &p.shared.rendering;
    const top = ui.toolbar();
    try p.scope.build(a, top, p.counts(), p, setScope);
    top.with(.{ .key = .from("filter"), .grow = 1 }).search("Filter", p.rows.filter.items, .init(&p.rows, listing.Rows(Row).setFilter));
    top.with(.{ .key = .from("stage"), .width = 100 }).choice("", &stage_names, p.stage, .init(p, setStage));
    r.sayLate(top);
    const sides = ui.with(.{ .key = .from("sides") }).sides(0.34);
    sides.with(.{ .key = .from("list") }).column().live(described.often, .init(p, list));
    try p.code.build(a, sides.with(.{ .key = .from("code"), .spacing = 0 }).column());

    const one = p.rows.picked();
    p.rows.copying(ui_, p.shared.keys.panel.now.copy);
    if (one) |x| if (x.what.hash != 0) {
        ui_.command("Copy hash", &.{}, try lib_view.handlers.press(a, Shared.copy, .{ p.shared, names.hashOf(a, &x.what) }));
    };
}

fn keyOf(s: *const W.SeenShader) u64 {
    return listing.keyOf(.{ s.handle, names.stageOf(s), s.hash });
}

fn list(p: *Shaders, ui: Ui.View) void {
    p.copy() catch {};
    const t = &p.shared.rendering.taken;
    p.rows.table(ui, if (p.scope == .loaded) "None yet." else if (t.taking != null) "Taking a frame..." else if (p.scope == .step) "This step uses none." else if (p.scope == .draw) "This draw uses none." else "None in the frame.", .init(p, openOne)) catch {};
}

fn counts(p: *Shaders) [4]?usize {
    const t = &p.shared.rendering.taken;
    const frame = t.frame orelse return .{ p.loaded, null, null, null };
    return .{ p.loaded, t.shaders.len, if (t.pass) |i| t.uses[i].shaders.len else null, if (t.draw) |c| frame.shaders(c).len else null };
}

fn copy(p: *Shaders) !void {
    p.rows.restart();
    const t = &p.shared.rendering.taken;
    const loaded = p.shared.api.graphics().shaders();
    if (p.loaded != loaded.len) p.view.changed();
    p.loaded = loaded.len;
    p.scope = p.scope.usable(p.counts());
    switch (p.scope) {
        .draw => for (t.frame.?.shaders(t.draw.?)) |*s| try p.add(s, 1, 0),
        .step => if (t.pass) |i| for (t.uses[i].shaders) |u| try p.add(&t.shaders[u.of], u.draws, u.nanos),
        .frame => {
            const sums = try p.rows.arena.allocator().alloc(struct { draws: u32 = 0, nanos: u64 = 0 }, t.shaders.len);
            @memset(sums, .{});
            for (t.uses) |pass| for (pass.shaders) |u| {
                sums[u.of].draws += u.draws;
                sums[u.of].nanos += u.nanos;
            };
            for (t.shaders, sums) |*s, sum| try p.add(s, sum.draws, sum.nanos);
        },
        .loaded => {
            const all = try p.rows.arena.allocator().dupe(W.SeenShader, loaded);
            try p.order.sort(W.SeenShader, all, keyOf);
            for (all) |*s| try p.add(s, s.draws.get(), 0);
        },
    }
}

fn add(p: *Shaders, s: *const W.SeenShader, draws: ?u32, nanos: u64) !void {
    if (p.stage > 0 and !std.meta.eql(s.stage.get(), stages[p.stage - 1])) return;
    try p.rows.add(.{ .key = keyOf(s), .what = s.*, .draws = draws, .nanos = nanos });
}

/// Selects it.
pub fn goTo(p: *Shaders, s: *const W.SeenShader) void {
    // One made before Wraith came may only be in the frame
    p.scope = for (p.shared.api.graphics().shaders()) |*x| {
        if (keyOf(x) == keyOf(s)) break .loaded;
    } else .frame;
    p.stage = 0;
    p.rows.setFilter("");
    p.copy() catch return;
    p.rows.pick(keyOf(s));
    p.rows.arrangeNow() catch return;
    p.view.changed();
}

fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Shaders = @ptrCast(@alignCast(ctx));
    const x = p.rows.picked() orelse return ui.with(.{ .tone = .quiet }).text("Select a shader to see more.");
    try details.shader(.init(ui, a, &p.shared.common, null), &x.what);
}

// Actions

fn setScope(p: *Shaders, to: Scope) void {
    p.scope = to;
}

fn setStage(p: *Shaders, to: u32) void {
    p.stage = @min(to, @as(u32, stages.len));
}

/// It's beside them already.
fn openOne(_: *Shaders, _: u64) void {}
