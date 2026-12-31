//! Steps: a slider through the frame's passes, over what drew the clicked spot and what the step or draw uses.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const details = @import("details.zig");
const label = @import("../frames/label.zig");
const names = @import("names.zig");
const stepping = @import("stepping.zig");
const units = @import("plugins_shared").units;
const wording = @import("wording.zig");
const Rendering = @import("../../Rendering.zig");
const Shared = @import("../../Shared.zig");
const Taken = @import("Taken.zig");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Steps = @This();

const tipped = lib_view.keys.tipped;
const press = lib_view.handlers.press;

view: described.Described(Steps),
shared: *Shared,
turn: u32 = 0,

/// What's listed, in the last build's `made`.
made: std.mem.Allocator = undefined,
drew: []const Drew = &.{},
uses: []const Use = &.{},

/// For a frame's text.
said: std.heap.ArenaAllocator,

const edge = 10;
const slider_h = 62;
const ticks_h = 40;
const row_h = 44;
const picture_side = 36;

/// A draw of the spot, or several alike in a row.
const Drew = struct {
    command: u32,
    is_picked: bool,
    texture: ?W.SeenTexture,
    what: []const u8,
    where: []const u8,
};

/// Something a step or a draw uses.
const Use = struct {
    slot: []const u8,
    what: ?Rendering.Thing,

    /// What it draws into, if so.
    target: ?u64 = null,

    says: []const u8,
    more: []const u8 = "",
};

pub fn open(p: *Steps, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("steps"), .title = .from("Steps"), .icon = .from("layers") });
}

pub fn close(p: *Steps) void {
    p.view.close();
    p.said.deinit();
}

pub fn used(p: *Steps) void {
    p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe });
}

pub fn seen(p: *Steps) void {
    const t = &p.shared.rendering.taken;
    if (p.turn == t.turn) return;
    p.turn = t.turn;
    p.view.changed();
}

fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Steps = @ptrCast(@alignCast(ctx));
    try details.build(p.shared, a, ui);
}

pub fn build(p: *Steps, a: std.mem.Allocator, in: Ui.View) !void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    p.made = a;
    p.drew = &.{};
    p.uses = &.{};
    const ui = in.with(.{ .spacing = 0 }).column();
    const frame = t.frame orelse {
        const says = if (t.taking != null) "Taking a frame..." else if (t.canTake()) "Click something in the game's picture to stop on a frame and see its steps." else "The game isn't drawing yet.";
        return ui.with(.{ .key = .from("none"), .padding = 12 }).row().with(.{ .tone = .soft, .grow = 1 }).text(says);
    };
    const time = if (t.nanos > 0) units.say(a, "   {s} on the GPU", .{units.time(a, t.nanos)}) else "";
    in.corner().with(.{ .key = .from("all"), .tone = .quiet, .cut = true }).text(units.say(a, "{s} {s}   {s} {s}{s}", .{ units.count(a, t.steps.len), if (t.steps.len == 1) "step" else "steps", units.count(a, t.draws), if (t.draws == 1) "draw" else "draws", time }));

    const keys = &p.shared.keys.frame.now;
    const at = t.place();
    const line = ui.with(.{ .key = .from("line"), .spacing = 6, .padding = 6 }).row();
    line.with(.{ .key = .from("at"), .tone = .main }).text(if (t.pass) |i| units.say(a, "After step {d}", .{i + 1}) else "The finished frame");
    line.with(.{ .key = .from("what"), .tone = .soft, .grow = 1, .cut = true }).text(if (t.pass) |i| try wording.ofStep(a, t, i) else "");
    if (t.spot != null) {
        line.with(.{ .key = .from("hits"), .tone = .soft }).text("Drew the spot");
        for ([_]bool{ false, true }, [_][]const u8{ "hit before", "hit after" }, [_][]const u8{ "chevron-left", "chevron-right" }, [_][]const u8{ try tipped(a, "The one before", keys.hitBack.slice()), try tipped(a, "The next", keys.hitForward.slice()) }) |forward, key, icon, tip|
            line.with(.{ .key = .from(key), .size = .small, .icon = .from(icon), .marked = true, .tip = .from(tip), .enabled = stepping.nextHit(t.hits, at, forward) != null }).button("", try press(a, Taken.stepHit, .{ t, forward }));
    }
    line.with(.{ .key = .from("steps"), .tone = .soft }).text("Step");
    line.with(.{ .key = .from("before"), .size = .small, .icon = .from("chevron-left"), .marked = true, .tip = .from(try tipped(a, "The one before", keys.back.slice())), .enabled = at > 0 }).button("", try press(a, Taken.stepPass, .{ t, @as(i32, -1) }));
    line.with(.{ .key = .from("after"), .size = .small, .icon = .from("chevron-right"), .marked = true, .tip = .from(try tipped(a, "The next", keys.forward.slice())), .enabled = at < t.steps.len }).button("", try press(a, Taken.stepPass, .{ t, @as(i32, 1) }));

    ui.with(.{ .key = .from("slider") }).canvas(slider_h, .init(p, draw));
    const missed = frame.missed();
    if (missed > 0) ui.with(.{ .key = .from("missed"), .padding = 6 }).row().with(.{ .tone = .soft, .grow = 1 }).text(units.say(a, "{s} started before this frame, so what's in {s} isn't known.", .{ if (missed == 1) "1 list" else units.say(a, "{s} lists", .{units.count(a, missed)}), if (missed == 1) "it" else "them" }));

    const sides = ui.with(.{ .key = .from("sides") }).sides(0.4);
    try p.spot(a, sides.with(.{ .key = .from("spot"), .spacing = 4, .padding = 6 }).column());
    try p.using(a, sides.with(.{ .key = .from("uses"), .spacing = 4, .padding = 6 }).column());
}

// What drew the spot

fn spot(p: *Steps, a: std.mem.Allocator, ui: Ui.View) !void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    const head = ui.with(.{ .key = .from("head"), .spacing = 6 }).row();
    head.with(.{ .key = .from("title"), .tone = .main, .grow = 1, .cut = true }).text("What drew the spot, last first");
    if (t.spot == null) return ui.with(.{ .key = .from("none"), .tone = .soft }).text("Click something in the game's picture to see what drew it.");

    var all: std.ArrayList(Drew) = .empty;
    var hidden: usize = 0;
    var i: usize = 0;
    while (i < t.hits.len) {
        const h = &t.hits[i];
        var n: usize = 1;
        var is_picked = t.draw == h.command;
        while (i + n < t.hits.len and isAlike(t, h, &t.hits[i + n])) : (n += 1) if (t.draw == t.hits[i + n].command) {
            is_picked = true;
        };
        i += n;
        const step = &t.steps[h.pass];
        const is_depth = if (step.target) |x| x.depth else false;
        if ((h.is_over or is_depth) and !is_picked) {
            hidden += n;
            if (!r.shows_covered) continue;
        }
        const c = &t.frame.?.commands()[h.command];
        const main = t.mainTexture(h.command);
        try all.append(a, .{
            .command = h.command,
            .is_picked = is_picked,
            .texture = if (main) |x| x.* else null,
            .what = if (main) |x| names.titleOf(a, x) else if (is_depth) "Depth only" else units.say(a, "{s} {s}", .{ units.count(a, c.count), wording.partsOf(c) }),
            .where = units.say(a, "Step {d}, {s}{s}{s}", .{ h.pass + 1, step.name, if (n > 1) units.say(a, ", {d} draws", .{n}) else "", if (h.is_over) ", drawn over since" else "" }),
        });
    }
    p.drew = all.items;
    if (hidden > 0) head.with(.{ .key = .from("hidden"), .size = .small, .tip = .from("Those that only wrote depth, or that others drew over") }).button(if (r.shows_covered) "Fewer" else units.say(a, "{s} more", .{units.count(a, hidden)}), .init(r, turnCovered));
    if (t.unknown > 0) ui.with(.{ .key = .from("unknown"), .tone = .quiet }).text(units.say(a, "{s} {s} couldn't be checked.", .{ units.count(a, t.unknown), if (t.unknown == 1) "draw" else "draws" }));
    if (all.items.len == 0) return ui.with(.{ .key = .from("nothing"), .tone = .soft }).text(if (hidden > 0) "Only depth, or drawn over." else if (t.asking != null) "Looking..." else "Nothing that can be told.");
    ui.with(.{ .key = .from("drew") }).scroll(0).list(all.items.len, row_h, .init(p, drewRow));
}

fn turnCovered(r: *Rendering) void {
    r.shows_covered = !r.shows_covered;
}

/// The same thing drawn again, like each of a hundred sparks.
fn isAlike(t: *const Taken, x: *const stepping.Hit, y: *const stepping.Hit) bool {
    const commands = t.frame.?.commands();
    const had = if (t.mainTexture(x.command)) |one| one.handle else 0;
    const has = if (t.mainTexture(y.command)) |one| one.handle else 0;
    return x.pass == y.pass and x.is_over == y.is_over and had == has and commands[x.command].pipeline == commands[y.command].pipeline;
}

fn drewRow(p: *Steps, ui: Ui.View, i: u64) void {
    if (i >= p.drew.len) return;
    const r = &p.shared.rendering;
    const one = &p.drew[@intCast(i)];
    edgeOf(ui);
    if (one.texture) |x| details.thumbnail(p.shared, p.made, ui, x.handle, x, if (r.taken.hitOf(one.command)) |h| h.pass else r.taken.pass, picture_side) catch return else noPicture(ui);
    p.twoLines(ui, one.what, one.where, one.is_picked);
    lib_view.parts.option(ui, one.is_picked, press(p.made, Rendering.pickDraw, .{ r, one.command }) catch return);
    if (one.texture) |x| ui.doubled(press(p.made, look, .{ p.shared, x }) catch return);
}

/// Room for the line a picked row has.
fn edgeOf(ui: Ui.View) void {
    ui.with(.{ .key = .from("edge"), .width = 2 }).text("");
}

/// So the text's in line with the others'.
fn noPicture(ui: Ui.View) void {
    ui.with(.{ .key = .from("picture"), .width = picture_side }).text("");
}

fn twoLines(_: *Steps, ui: Ui.View, first: []const u8, second: []const u8, is_on: bool) void {
    const says = ui.with(.{ .key = .from("says"), .grow = 1, .spacing = 1 }).column();
    says.with(.{ .key = .from("first"), .tone = if (is_on) .main else .plain, .cut = true }).text(first);
    if (second.len > 0) says.with(.{ .key = .from("second"), .tone = .soft, .size = .small, .cut = true }).text(second);
}

// What the picked draw uses, or the step

fn using(p: *Steps, a: std.mem.Allocator, ui: Ui.View) !void {
    const t = &p.shared.rendering.taken;
    const frame = t.frame.?;
    const head = ui.with(.{ .key = .from("head"), .spacing = 6 }).row();
    const title = head.with(.{ .key = .from("title"), .tone = .main, .grow = 1, .cut = true });
    var all: std.ArrayList(Use) = .empty;
    if (t.draw) |command| {
        const pass = if (t.hitOf(command)) |h| h.pass else return;
        title.text(units.say(a, "This draw, in step {d}, uses", .{pass + 1}));
        head.with(.{ .key = .from("whole"), .size = .small }).button("Whole step", .init(t, Taken.pickWhole));
        const c = &frame.commands()[command];
        ui.with(.{ .key = .from("about"), .tone = .soft, .cut = true }).text(try wording.ofDraw(a, c, frame.state(command), t.nanos));
        for (frame.textures(command)) |x| {
            const slot = if (x.stage.get() == null) (if (x.written) "To" else "From") else units.say(a, "{s}{d}{s}", .{ if (x.written) "u" else "t", x.register, if (x.space > 0) units.say(a, " space {d}", .{x.space}) else "" });
            try all.append(a, p.useOf(a, slot, x.handle, ""));
        }
        for (frame.shaders(command)) |*s| try all.append(a, shaderUse(a, s, ""));
        try p.targets(a, &all, &frame.passes()[pass]);
        if (c.picks) ui.with(.{ .key = .from("picks"), .tone = .quiet }).text("Its shaders also pick textures from a big table, and which ones isn't known.");
    } else if (t.pass) |i| {
        title.text(units.say(a, "Step {d} uses", .{i + 1}));
        ui.with(.{ .key = .from("about"), .tone = .soft, .cut = true }).text(units.say(a, "{s} {s}", .{ units.count(a, frame.passes()[i].count), if (frame.passes()[i].count == 1) "command" else "commands" }));
        try p.targets(a, &all, &frame.passes()[i]);
        for (t.uses[i].textures) |u| try all.append(a, p.useOf(a, if (u.written) "Written" else "Texture", t.textures[u.of].handle, timesOf(a, u.draws, t.steps[i].target != null)));
        for (t.uses[i].shaders) |u| try all.append(a, shaderUse(a, &t.shaders[u.of], timesOf(a, u.draws, t.steps[i].target != null)));
    } else {
        title.text("The finished frame");
        return ui.with(.{ .key = .from("none"), .tone = .soft }).text("Drag the slider to a step to see what it uses.");
    }
    p.uses = all.items;
    if (all.items.len == 0) return ui.with(.{ .key = .from("nothing"), .tone = .soft }).text("No textures or shaders.");
    ui.with(.{ .key = .from("list") }).scroll(0).list(all.items.len, row_h, .init(p, useRow));
}

fn timesOf(a: std.mem.Allocator, n: u32, draws: bool) []const u8 {
    const what = if (draws) "draw" else "run";
    return if (n == 0) "" else units.say(a, "{s} {s}{s}", .{ units.count(a, n), what, if (n == 1) "" else "s" });
}

fn targets(p: *Steps, a: std.mem.Allocator, all: *std.ArrayList(Use), pass: *const W.DrawnPass) !void {
    var color: u32 = 0;
    for (pass.targets.slice()) |*x| {
        color += @intFromBool(!x.depth);
        const one = p.useOf(a, if (x.depth) "Depth" else units.say(a, "Color {d}", .{color}), x.handle, if (x.level > 0) units.say(a, "Drawn into, mip {d}", .{x.level}) else "Drawn into");
        try all.append(a, .{ .slot = one.slot, .what = one.what, .target = x.handle, .more = one.more, .says = units.say(a, "{d} x {d} {s}", .{ x.size.width, x.size.height, x.format.slice() }) });
    }
}

fn useOf(p: *Steps, a: std.mem.Allocator, slot: []const u8, handle: u64, more: []const u8) Use {
    const t = &p.shared.rendering.taken;
    const one = t.texture(handle) orelse {
        // The window's own or a renderbuffer, on OpenGL
        const is_window = t.api.graphics().api() == .opengl and handle >> 32 != 0;
        return .{ .slot = slot, .what = null, .says = if (is_window) "The screen" else "Not there anymore", .more = more };
    };
    return .{ .slot = slot, .what = .{ .texture = one.* }, .says = names.titleOf(a, one), .more = more };
}

fn shaderUse(a: std.mem.Allocator, s: *const W.SeenShader, more: []const u8) Use {
    return .{ .slot = names.stageOf(s), .what = .{ .shader = s.* }, .says = if (s.hash == 0) "Loaded before Wraith" else names.hashOf(a, s), .more = more };
}

fn useRow(p: *Steps, ui: Ui.View, i: u64) void {
    if (i >= p.uses.len) return;
    const r = &p.shared.rendering;
    const one = &p.uses[@intCast(i)];
    edgeOf(ui);
    ui.with(.{ .key = .from("slot"), .tone = .soft, .width = 76, .cut = true }).text(one.slot);
    const what = one.what orelse {
        if (one.target) |handle| details.thumbnail(p.shared, p.made, ui, handle, null, r.taken.pass, picture_side) catch return;
        return p.twoLines(ui, one.says, one.more, false);
    };
    const is_on = if (r.picked) |x| x.isSame(what) else false;
    switch (what) {
        .texture => |x| details.thumbnail(p.shared, p.made, ui, x.handle, x, r.taken.pass, picture_side) catch return,
        .shader => noPicture(ui),
    }
    p.twoLines(ui, one.says, one.more, is_on);
    lib_view.parts.option(ui, is_on, press(p.made, Rendering.select, .{ r, @as(?Rendering.Thing, what) }) catch return);
    ui.doubled(switch (what) {
        .texture => |x| press(p.made, look, .{ p.shared, x }) catch return,
        .shader => press(p.made, openShader, .{ r, what }) catch return,
    });
}

/// Shows it in Frame.
fn look(shared: *Shared, x: W.SeenTexture) void {
    shared.rendering.looks = x;
    shared.visit = shared.rendering.page;
}

fn openShader(r: *Rendering, what: Rendering.Thing) void {
    r.opens = what;
}

// The slider

/// Its keys, in any panel that shows the frame.
pub fn hear(d: Ui.Draw, r: *Rendering, keys: *const Settings.FrameKeys) void {
    if (!d.focused()) return;
    if (d.pressed(keys.back.slice())) r.taken.stepPass(-1);
    if (d.pressed(keys.forward.slice())) r.taken.stepPass(1);
    if (d.pressed(keys.hitBack.slice())) r.taken.stepHit(false);
    if (d.pressed(keys.hitForward.slice())) r.taken.stepHit(true);
}

fn draw(p: *Steps, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    const r = &p.shared.rendering;
    const t = &r.taken;
    r.hover = null;
    hear(d, r, &p.shared.keys.frame.now);
    if (t.frame == null or all.x < 4 * edge) return;
    const colors = d.colors();
    const count = t.steps.len + 1;
    const each = (all.x - 2 * edge) / @as(f32, @floatFromInt(count));

    const area = d.area(0, .zero, all);
    const under = stepping.placeAt(area.at.x - edge, each, count);
    if (area.held and under != t.place()) t.pickPlace(under);
    if (area.over and area.wheel != 0) t.stepPass(if (area.wheel > 0) 1 else -1);
    if ((area.over or area.held) and under < t.steps.len) r.hover = @intCast(under);

    const wide = @max(each - 1, 1);
    for (t.steps, 0..) |*s, i| tick(d, i, each, wide, if (s.target == null) 8 else 18, if (r.hover != null and r.hover.? == i) colors.text else if (s.target == null) colors.lineStrong else colors.mute);
    tick(d, t.steps.len, each, @max(wide, 3), 26, colors.soft);
    // Over the others, as they can be narrower than a pixel
    for (t.hits) |*h| tick(d, h.pass, each, @max(wide, 3), 32, colors.warn);
    p.labels(d, each);

    const x = edge + (@as(f32, @floatFromInt(t.place())) + 0.5) * each;
    d.rect(.{ .x = x - 1.5, .y = 6 }, .{ .x = 3, .y = ticks_h - 2 }, colors.accent, 0, 0);
    d.shape(&[_]Vec2f{ .{ .x = x, .y = 0 }, .{ .x = x + 7, .y = 7 }, .{ .x = x, .y = 14 }, .{ .x = x - 7, .y = 7 } }, colors.accent);
}

fn tick(d: Ui.Draw, i: usize, each: f32, wide: f32, high: f32, color: u32) void {
    const x = edge + @as(f32, @floatFromInt(i)) * each;
    d.rect(.{ .x = x, .y = ticks_h - high }, .{ .x = wide, .y = high }, color, 0, 0);
}

/// Under each run of steps, where there's room for it.
fn labels(p: *Steps, d: Ui.Draw, each: f32) void {
    const t = &p.shared.rendering.taken;
    const colors = d.colors();
    const style: Ui.TextStyle = .{ .font = .code, .size = 11 };
    for (t.runs) |run| {
        const x = edge + @as(f32, @floatFromInt(run.first)) * each;
        const wide = @as(f32, @floatFromInt(run.count)) * each - 2;
        if (wide > 1) d.rect(.{ .x = x, .y = ticks_h + 3 }, .{ .x = wide, .y = 1 }, colors.lineStrong, 0, 0);
        const s = &t.steps[run.first];
        const full = if (s.size.width > 0) units.say(p.said.allocator(), "{s} {d} x {d}", .{ s.name, s.size.width, s.size.height }) else s.name;
        const says = for ([_][]const u8{ full, s.name }) |one| {
            if (d.measure(one, style).x + 6 <= wide) break one;
        } else continue;
        _ = label.put(d, .{ .x = x, .y = ticks_h + 5 }, 0, .left, colors.dim, says);
    }
}
