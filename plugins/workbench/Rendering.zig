//! Rendering's state: the shown frame, counts, and marks in the game. Tool's thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Facts = @import("plugins_shared").Facts;
const Page = @import("plugins_shared").Page;
const Shared = @import("Shared.zig");
const Small = @import("panels/rendering/Small.zig");
const Taken = @import("panels/rendering/Taken.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Rendering = @This();

api: W.Api,
taken: Taken,

small: Small = undefined,

counting: Skry.Owned = .none,
marked: Skry.Owned = .none,

/// What Details shows for the frame and its steps. Only a click changes it.
picked: ?Thing = null,

/// Marked in the game while the mode is shown.
at: ?Thing = null,
how: How = .normal,
shown: bool = false,

/// Steps also lists draws that only wrote depth or were drawn over.
shows_covered: bool = false,

/// The hovered step, shown small in Frame.
hover: ?u32 = null,

/// Where another panel's game picture was clicked, from 0 to 1. For Frame.
clicked: ?Vec2f = null,

/// A texture that was double clicked, for Frame to show.
looks: ?W.SeenTexture = null,

page: ?*Page = null,

/// What to open at the end of the frame.
opens: ?Thing = null,

pub const Thing = union(enum) {
    texture: W.SeenTexture,
    shader: W.SeenShader,

    pub fn isSame(t: Thing, o: Thing) bool {
        return switch (t) {
            .texture => |x| o == .texture and x.handle == o.texture.handle,
            .shader => |x| o == .shader and x.handle == o.shader.handle and std.meta.eql(x.stage, o.shader.stage),
        };
    }
};

pub const How = enum(u32) { normal, highlight, hide };

pub fn init(a: std.mem.Allocator, api: W.Api) Rendering {
    return .{ .api = api, .taken = .init(a, api) };
}

/// `shared` must not move after this.
pub fn open(r: *Rendering, shared: *Shared) void {
    r.small.start(shared);
    r.taken.small = &r.small;
}

pub fn deinit(r: *Rendering) void {
    r.show(false);
    r.taken.deinit();
    r.small.deinit();
}

fn drop(x: *Skry.Owned) void {
    x.drop();
    x.* = .none;
}

/// Call each frame. `on` while the mode is shown.
pub fn show(r: *Rendering, on: bool) void {
    if (on) {
        r.taken.follow();
        if (r.taken.is_fresh) {
            r.taken.is_fresh = false;
            r.follow();
        }
    }
    if (on == r.shown) return;
    r.shown = on;
    if (on) r.counting = r.api.graphics().countUses() else drop(&r.counting);
    r.mark();
}

fn mark(r: *Rendering) void {
    drop(&r.marked);
    if (!r.shown or r.how == .normal) return;
    const how: W.Mark = if (r.how == .hide) .hide else .highlight;
    r.marked = switch (r.at orelse return) {
        .texture => |x| r.api.graphics().markTexture(x.handle, how),
        .shader => |x| r.api.graphics().markShader(x, how),
    };
}

pub fn select(r: *Rendering, to: ?Thing) void {
    r.picked = to;
    r.taken.turn +%= 1;
    if (to) |x| if (r.at) |at| if (at.isSame(x)) return;
    r.at = to;
    r.mark();
}

/// Details stays as it is.
pub fn pickPass(r: *Rendering, i: ?u32) void {
    r.taken.pickPass(i);
}

/// Also selects its main texture.
pub fn pickDraw(r: *Rendering, command: u32) void {
    r.taken.pickDraw(command);
    r.follow();
}

/// Selects the picked draw's main texture, or its shader if it has none.
fn follow(r: *Rendering) void {
    const t = &r.taken;
    const draw = t.draw orelse return;
    if (t.mainTexture(draw)) |x| return r.select(.{ .texture = x.* });
    if (t.mainShader(draw)) |x| r.select(.{ .shader = x });
}

fn setHow(r: *Rendering, to: Thing, how: u32) void {
    r.how = @fromBackingInt(@min(how, 2));
    r.at = to;
    r.mark();
}

/// For a replaced texture, so its new picture can be seen.
pub fn unmark(r: *Rendering, what: *const W.SeenTexture) void {
    if (r.how == .hide or r.at == null or !r.at.?.isSame(.{ .texture = what.* })) return;
    // `how` stays, for the next selection
    r.at = null;
    r.mark();
}

/// Draws use descriptors and pipelines.
fn isIndirect(r: *const Rendering) bool {
    return switch (r.api.graphics().api() orelse return false) {
        .d3d12, .vulkan => true,
        else => false,
    };
}

/// Details' controls for how `one` shows in the game.
pub fn control(r: *Rendering, f: Facts, one: Thing) !void {
    const is_compute = one == .shader and std.meta.eql(one.shader.stage.get(), .compute);
    const is_marked = r.marked.table != null and r.at != null and r.at.?.isSame(one);
    const now: How = if (is_marked) r.how else .normal;
    const row = f.room("In the game");
    row.with(.{ .key = .from("how"), .grow = 1 }).tabs(&[_]skry.String{ .from("Normal"), .from("Highlight"), .from("Hide") }, @backingInt(now), try lib_view.handlers.picked(f.a, setHow, .{ r, one }));
    if (is_compute) f.note(.quiet, "A compute shader draws nothing itself, so it can only be hidden.") else if (one == .shader and r.isIndirect() and one.shader.hash == 0) f.note(.quiet, "This one was loaded before Wraith was attached, so it can only be hidden.");
}

/// Says what a list lacks because Wraith attached late. Direct3D 8 and 9 lack nothing.
pub fn sayLate(r: *const Rendering, top: Ui.View) void {
    const g = r.api.graphics();
    if (!g.isLate()) return;
    const why = "Wraith was attached after the game started. ";
    const fix = ". Start the game from Wraith to see everything.";
    const tip = switch (g.api() orelse return) {
        .d3d8, .d3d9 => return,
        .d3d12, .vulkan => why ++ "Some textures and shaders may be missing, or can't be highlighted or replaced" ++ fix,
        else => why ++ "Textures and shaders are listed once they're used, and older shaders have no code" ++ fix,
    };
    top.with(.{ .key = .from("late"), .tone = .soft, .icon = .from("info"), .tip = .from(tip) }).text("");
}
