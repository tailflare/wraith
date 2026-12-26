//! Frame: the game's picture, live till a click stops on a frame, then that frame at each of its steps.

const std = @import("std");
const described = @import("../../Described.zig");
const details = @import("details.zig");
const stepping = @import("stepping.zig");
const units = @import("../../units.zig");
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const Ghost = @import("../../Ghost.zig");
const Steps = @import("Steps.zig");
const listing = @import("../Rows.zig");
const names = @import("names.zig");
const Texture = @import("../assets/Texture.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Rendering = @import("wraith_workbench").Wraith.Workbench.Rendering;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Frame = @This();

view: described.Described(Frame),
shared: *Shared,

/// The game's, once it's first built.
live: W.LivePicture = .none,

/// It's stopped on a frame, or about to be.
is_still: bool = false,
still: Texture,

/// The number of the frame `still` was last asked for.
still_of: ?u32 = null,

/// What the picked step leaves in the one of its targets that's shown.
after: Texture,
target: u32 = 0,

/// What `after` was last asked for.
asked: ?Asked = null,

/// A texture of the step's that's shown in place of what it leaves.
inside: Texture,
inside_of: ?Inside = null,

pass: ?u32 = null,

turn: u32 = 0,

/// For a frame's text.
said: std.heap.ArenaAllocator,

const Asked = struct { number: u32, pass: u32, target: u32 };

const Inside = struct { number: u32, pass: ?u32, draw: ?u32, texture: W.SeenTexture };

const hover_w = 256;
const hover_h = 144;
const hover_says_h = 40;

pub fn open(p: *Frame, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .still = .init(shared), .after = .init(shared), .inside = .init(shared), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("frame"), .title = .from("Frame"), .icon = .from("monitor-play") });
    shared.rendering.page = &p.view.page;
}

pub fn close(p: *Frame) void {
    p.shared.rendering.page = null;
    p.view.close();
    p.live.drop();
    p.still.deinit();
    p.after.deinit();
    p.inside.deinit();
    p.said.deinit();
}

pub fn used(p: *Frame) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Frame) void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    if (r.clicked) |at| {
        r.clicked = null;
        p.click(at);
    }
    if (p.turn != t.turn) {
        p.turn = t.turn;
        if (!std.meta.eql(p.pass, t.pass)) p.target = p.usual();
        p.pass = t.pass;
    }
    // It couldn't be taken
    if (p.is_still and t.frame == null and t.taking == null) {
        p.is_still = false;
        p.forgetStill();
    }
    if (p.inside_of != null and p.insideOf() == null) p.showStep();
    if (r.looks) |x| {
        r.looks = null;
        p.lookAt(x);
    }
    p.follow();
    // Its pictures don't say when they're there
    p.view.changed();
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Frame = @ptrCast(@alignCast(ctx));
    try details.build(p.shared, a, ui);
}

/// The one its small picture is of.
fn usual(p: *Frame) u32 {
    const t = &p.shared.rendering.taken;
    const pass = t.passOf() orelse return 0;
    for (pass.targets.slice(), 0..) |x, i| if (!x.depth) return @intCast(i);
    return 0;
}

fn targetOf(p: *Frame) ?*const W.DrawnTarget {
    const targets = (p.shared.rendering.taken.passOf() orelse return null).targets.slice();
    return if (p.target < targets.len) &targets[p.target] else if (targets.len > 0) &targets[0] else null;
}

fn wanted(p: *Frame) ?Asked {
    const t = &p.shared.rendering.taken;
    if (p.targetOf() == null) return null;
    return .{ .number = t.number, .pass = t.pass.?, .target = p.target };
}

fn forgetStill(p: *Frame) void {
    p.still_of = null;
    p.still.forget();
}

/// Shows the finished frame, and what the picked step leaves.
fn follow(p: *Frame) void {
    const t = &p.shared.rendering.taken;
    if (t.frame) |frame| if (p.is_still and p.still_of != t.number) {
        p.still_of = t.number;
        p.still.showView(frame.view(), .{ .frame = t.number }, false, false, "Frame");
    };
    const want = p.wanted() orelse {
        if (t.frame == null and p.asked != null) {
            p.asked = null;
            p.after.forget();
        }
        return;
    };
    if (std.meta.eql(p.asked, want)) return;
    p.asked = want;
    const into = p.targetOf().?;
    _ = p.said.reset(.retain_capacity);
    const name = units.say(p.said.allocator(), "Step {d} {s} {s}", .{ want.pass + 1, t.stepOf().?.name, into.format.slice() });
    p.after.showView(t.frame.?.viewAfter(want.pass, into.handle), .{ .after = .{ .number = t.number, .pass = want.pass, .handle = into.handle } }, false, false, name);
}

/// Until another step or draw's picked.
fn insideOf(p: *const Frame) ?*const Inside {
    const x = if (p.inside_of) |*x| x else return null;
    const t = &p.shared.rendering.taken;
    return if (t.frame != null and t.taking == null and x.number == t.number and std.meta.eql(x.pass, t.pass) and std.meta.eql(x.draw, t.draw)) x else null;
}

/// As the picked step has it.
fn lookAt(p: *Frame, x: W.SeenTexture) void {
    const t = &p.shared.rendering.taken;
    const frame = t.frame orelse return;
    p.inside_of = .{ .number = t.number, .pass = t.pass, .draw = t.draw, .texture = x };
    _ = p.said.reset(.retain_capacity);
    const name = names.titleOf(p.said.allocator(), &x);
    const after = t.after(x.handle, t.pass) orelse return p.inside.showView(p.shared.api.graphics().view(x.handle), .{ .texture = x.handle }, false, false, name);
    p.inside.showView(frame.viewAfter(after.pass, x.handle), .{ .after = .{ .number = t.number, .pass = after.pass, .handle = x.handle } }, false, false, name);
}

fn showStep(p: *Frame) void {
    p.inside_of = null;
    p.inside.forget();
}

fn setTarget(p: *Frame, i: u32) void {
    p.target = i;
}

// The picture

/// Shows what drew `at`, from 0 to 1, of the frame it's stopped on, or of the next.
fn click(p: *Frame, at: Vec2f) void {
    const t = &p.shared.rendering.taken;
    if (!p.is_still or !t.canLook()) p.freeze();
    t.look(at);
    p.used();
}

fn freeze(p: *Frame) void {
    p.is_still = true;
}

fn again(p: *Frame) void {
    const t = &p.shared.rendering.taken;
    p.freeze();
    t.take(t.spot);
}

const scales = [_]f32{ 1, 0.5, 0.25, 0.125 };

fn setScale(p: *Frame, i: u32) void {
    if (i >= scales.len) return;
    p.shared.api.settings().of(Rendering).set(.{ .scale = scales[i] });
}

fn leave(p: *Frame) void {
    p.is_still = false;
    p.shared.rendering.taken.leave();
    p.forgetStill();
}

pub fn build(p: *Frame, a: std.mem.Allocator, in: Ui.View) !void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    const ui = in.with(.{ .spacing = 0 }).column();
    const top = ui.with(.{ .key = .from("top"), .spacing = 8, .padding = 5 }).row();
    const can = t.canTake() and t.taking == null;
    const inside = p.insideOf();
    if (inside) |x| {
        top.with(.{ .key = .from("inside"), .icon = .from("image"), .tone = .main }).text("Texture");
        const when = if (x.pass) |i| units.say(a, "{s}, in step {d}", .{ names.titleOf(a, &x.texture), i + 1 }) else names.titleOf(a, &x.texture);
        top.with(.{ .key = .from("what"), .tone = .soft, .grow = 1, .cut = true }).text(when);
        top.with(.{ .key = .from("step"), .size = .small, .icon = .from("chevron-left") }).button(if (x.pass != null) "Back to the step" else "Back to the frame", .init(p, showStep));
        try p.inside.build(a, ui, ui.with(.{ .key = .from("inside tools"), .spacing = 6, .padding = 5 }).flow());
        ui.with(.{ .key = .from("picture") }).canvas(0, .init(p, draw));
        in.command("Back to the step", &.{}, .init(p, showStep));
        return;
    }
    top.with(.{ .key = .from("state"), .icon = .from(if (p.is_still) "pause" else "play"), .tone = .main }).text(if (t.taking != null) "Stopping" else if (p.is_still) "Stopped" else "Live");
    const says = if (t.taking != null) "Taking a frame..." else if (!t.canTake()) "The game isn't drawing yet." else if (p.is_still) if (t.canLook()) "Click somewhere else to see what drew that." else "Click somewhere else to see what drew that, in a new frame." else "Click something to see what drew it.";
    top.with(.{ .key = .from("says"), .tone = .soft, .grow = 1, .cut = true }).text(says);
    const now = p.shared.api.settings().of(Rendering).get().scale;
    var scale: u32 = 0;
    // One from the settings can be between two
    while (scale + 1 < scales.len and scales[scale + 1] >= now) scale += 1;
    top.with(.{ .key = .from("scale"), .width = 84, .tip = .from("Size of the next frame's step pictures, by the game's. Smaller takes less memory") }).choice("", &[_]skry.String{ .from("Full"), .from("1/2"), .from("1/4"), .from("1/8") }, scale, .init(p, setScale));
    top.with(.{ .key = .from("new"), .size = .small, .enabled = can }).button("New frame", .init(p, again));
    if (p.is_still) top.with(.{ .key = .from("leave"), .size = .small, .icon = .from("chevron-left") }).button("Back to the game", .init(p, leave));
    r.warn(ui);
    if (t.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .padding = 6 }).row().with(.{ .tone = .danger, .grow = 1 }).text(try a.dupe(u8, t.problem.get()));
    if (p.is_still and t.taking == null) {
        const tools = ui.with(.{ .key = .from("tools"), .spacing = 6, .padding = 5 }).flow();
        if (t.passOf()) |pass| {
            const targets = pass.targets.slice();
            var color: u32 = 0;
            if (targets.len > 1) for (targets, 0..) |x, i| {
                color += @intFromBool(!x.depth);
                const name = if (x.depth) "Depth" else units.say(a, "Color {d}", .{color});
                tools.with(.{ .key = .from(units.say(a, "to {d}", .{i})), .size = .small, .on = p.target == i, .tip = .from(units.say(a, "{d} x {d} {s}", .{ x.size.width, x.size.height, x.format.slice() })) }).button(name, try lib_view.handlers.press(a, setTarget, .{ p, @as(u32, @intCast(i)) }));
            };
            if (targets.len > 0) try p.after.build(a, ui, tools);
        } else try p.still.build(a, ui, tools);
    }
    ui.with(.{ .key = .from("picture") }).canvas(0, .init(p, draw));

    in.with(.{ .enabled = can }).command("New frame", &.{}, .init(p, again));
    in.with(.{ .enabled = p.is_still }).command("Back to the game", &.{}, .init(p, leave));
}

fn draw(p: *Frame, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    Steps.hear(d, &p.shared.rendering);
    p.picture(d, all);
    p.hovered(d, all);
}

fn picture(p: *Frame, d: Ui.Draw, all: Vec2f) void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    const a = p.said.allocator();
    if (t.taking != null) return Ghost.draw(p.shared, d, all, "Taking a frame, with a copy of what each step leaves");
    if (p.insideOf() != null) {
        _ = p.inside.draw(a, d, all);
        return;
    }
    if (t.stepOf()) |s| {
        const want = p.wanted() orelse {
            _ = d.text(.{ .x = 0, .y = all.y / 2 - 10 }, "This step doesn't draw, so it has no picture.", .{ .size = 16, .color = d.colors().dim, .room = all.x, .@"align" = .center });
            return;
        };
        if (!std.meta.eql(p.asked, want)) return Ghost.draw(p.shared, d, all, units.say(a, "Opening step {d}", .{want.pass + 1}));
        const shown = p.after.draw(a, d, all) orelse return;
        // Only one of the picture's own shapes has the same spots
        if (stepping.isShaped(s.size, t.frame.?.sizes())) p.spotted(d, shown);
        return;
    }
    if (p.is_still) {
        const shown = p.still.draw(a, d, all) orelse return;
        p.spotted(d, shown);
        return;
    }
    if (p.live.table == null) p.live = r.api.graphics().live("rendering");
    if (p.live.table == null or all.x < 8 or all.y < 8) return;
    const size: Vec2f = if (p.live.size()) |s| .{ .x = @floatFromInt(s.width), .y = @floatFromInt(s.height) } else {
        p.live.draw(d, .zero, all);
        _ = d.text(.{ .x = 12, .y = 10 }, p.live.stats().problem.optional() orelse "Waiting for the game to draw.", .{ .color = d.colors().dim });
        return;
    };
    const drawn = size.scale(@min(all.x / size.x, all.y / size.y));
    const at = all.sub(drawn).scale(0.5);
    p.live.draw(d, at, drawn);
    const area = d.area(0, .zero, all);
    if (area.pressed) if (Texture.partOf(area.at, at, drawn)) |spot| p.click(spot);
}

/// The step the mouse is on in Steps, over the bottom of the picture.
fn hovered(p: *Frame, d: Ui.Draw, all: Vec2f) void {
    const r = &p.shared.rendering;
    const t = &r.taken;
    const i = r.hover orelse return;
    if (i >= t.steps.len or all.x < hover_w or all.y < hover_h + hover_says_h) return;
    const s = &t.steps[i];
    const colors = d.colors();
    const high: f32 = hover_says_h + @as(f32, if (s.target != null) hover_h else 0);
    const part = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(t.steps.len + 1));
    const size: Vec2f = .{ .x = hover_w, .y = high };
    const card = d.within(.{ .x = std.math.clamp(part * all.x - hover_w / 2, 0, all.x - hover_w), .y = all.y - high }, size);
    card.rect(.zero, size, colors.card, 0, 0);
    if (s.target) |into| {
        const place = t.places[i];
        const room: Vec2f = .{ .x = hover_w, .y = hover_h };
        if (r.small.after(listing.keyOf(.{ "step", place.handle, place.nth }), t.after(into.handle, i) orelse .{ .pass = i, .handle = into.handle, .copy = null })) |small| small.draw(card.within(.zero, room), room);
    }
    const y = high - hover_says_h;
    const a = p.said.allocator();
    _ = card.text(.{ .x = 8, .y = y + 3 }, units.say(a, "Step {d}, {s}", .{ i + 1, s.name }), .{ .size = 13, .color = colors.text, .room = hover_w - 16, .fit = .cut });
    const wide = if (s.size.width > 0) units.say(a, "{d} x {d}", .{ s.size.width, s.size.height }) else "No picture";
    const drew = stepping.hitsIn(t.hits, i).len > 0;
    _ = card.text(.{ .x = 8, .y = y + 20 }, units.say(a, "{s}{s}", .{ wide, if (drew) ", drew the spot" else "" }), .{ .size = 12, .color = if (drew) colors.warn else colors.dim, .room = hover_w - 16, .fit = .cut });
    card.rect(.zero, size, colors.lineStrong, 0, 1);
}

/// The clicked spot, which another click moves.
fn spotted(p: *Frame, d: Ui.Draw, shown: Texture.Drawn) void {
    if (shown.clicked) |at| return p.click(at);
    const spot = p.shared.rendering.taken.spot orelse return;
    const middle: Vec2f = .{ .x = shown.at.x + spot.x * shown.size.x, .y = shown.at.y + spot.y * shown.size.y };
    d.circle(middle, 11, 0x000000FF, 5);
    d.circle(middle, 9.5, d.colors().warn, 2);
}
