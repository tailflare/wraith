//! Details' page of a texture or a shader, the same wherever it was selected.

const std = @import("std");
const lib_view = @import("lib_view");
const names = @import("names.zig");
const Pictures = @import("Small.zig");
const units = @import("plugins_shared").units;
const Facts = @import("plugins_shared").Facts;
const Rendering = @import("../../Rendering.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const press = lib_view.handlers.press;

/// What's selected in the frame or its steps.
pub fn build(shared: *Shared, a: std.mem.Allocator, ui: Ui.View) !void {
    const f: Facts = .init(ui, a, &shared.common, null);
    const one = shared.rendering.picked orelse return ui.with(.{ .tone = .quiet }).text("Select a texture or shader to see more.");
    switch (one) {
        .texture => |x| try texture(f, &x, shared.rendering.taken.after(x.handle, shared.rendering.taken.pass)),
        .shader => |x| try shader(f, &x),
    }
}

/// As the taken frame has it, or null for as it is now.
pub fn texture(f: Facts, x: *const W.SeenTexture, after: ?Pictures.After) !void {
    try picture(f, f.ui, x, after, 240);
    const top = f.heading("A texture of the game's", names.titleOf(f.a, x));
    top.with(.{ .key = .from("open"), .size = .small }).button("Open", try press(f.a, open, .{ Shared.of(f.common), Rendering.Thing{ .texture = x.* } }));
    try names.texture(f, x);
    if (Shared.of(f.common).rendering.taken.by_handle.get(x.handle)) |i| try usedIn(f, .{ .texture = i });
}

pub fn shader(f: Facts, x: *const W.SeenShader) !void {
    const top = f.heading("A shader of the game's", names.shaderTitle(f.a, x));
    top.with(.{ .key = .from("open"), .size = .small }).button("Open", try press(f.a, open, .{ Shared.of(f.common), Rendering.Thing{ .shader = x.* } }));
    try names.shader(f, x);
    if (Shared.of(f.common).rendering.taken.shaderIndex(x)) |i| try usedIn(f, .{ .shader = i });
}

fn open(shared: *Shared, what: Rendering.Thing) void {
    shared.rendering.opens = what;
}

/// A texture's picture.
const Small = struct {
    shared: *Shared,
    /// Null for what's only drawn into, like the window's own.
    what: ?W.SeenTexture,

    after: ?Pictures.After,

    is_large: bool = false,

    fn draw(x: *Small, d: Ui.Draw, size: Vec2f) void {
        const all = &x.shared.rendering.small;
        const what: Pictures.What = if (x.after) |after| .{ .after = after } else if (x.what) |*what| .{ .now = what } else return;
        if (x.is_large) all.drawLarge(d, size, what) else all.draw(d, size, what);
    }
};

/// `high`, and as wide as there's room for.
fn picture(f: Facts, ui: Ui.View, what: *const W.SeenTexture, after: ?Pictures.After, high: f32) !void {
    const x = try f.a.create(Small);
    x.* = .{ .shared = Shared.of(f.common), .what = what.*, .after = after, .is_large = true };
    ui.with(.{ .key = .from("picture") }).canvas(high, .init(x, Small.draw));
}

/// In a row, `side` across. As pass `pass` of the taken frame had it.
pub fn thumbnail(shared: *Shared, a: std.mem.Allocator, row: Ui.View, handle: u64, what: ?W.SeenTexture, pass: ?u32, side: f32) !void {
    const x = try a.create(Small);
    x.* = .{ .shared = shared, .what = what, .after = shared.rendering.taken.after(handle, pass) };
    row.with(.{ .key = .from("picture"), .width = side }).canvas(side, .init(x, Small.draw));
}

const Used = union(enum) {
    /// An index in `Taken`.
    texture: u32,
    shader: u32,
};

/// The steps it's used in, which show as they're clicked.
fn usedIn(f: Facts, what: Used) !void {
    const t = &Shared.of(f.common).rendering.taken;
    const row = f.head("used", "Used in").ui.with(.{ .key = .from("steps"), .spacing = 4 }).flow();
    for (t.uses, 0..) |pass, n| {
        const uses, const of = switch (what) {
            .texture => |x| .{ pass.textures, x },
            .shader => |x| .{ pass.shaders, x },
        };
        const i: u32 = @intCast(n);
        for (uses) |u| if (u.of == of) {
            row.with(.{ .key = .from(units.say(f.a, "{d}", .{i})), .size = .small, .on = t.pass == i, .tip = .from(t.steps[i].name) }).button(units.say(f.a, "Step {d}", .{i + 1}), try press(f.a, Rendering.pickPass, .{ &Shared.of(f.common).rendering, @as(?u32, i) }));
            break;
        };
    }
}
