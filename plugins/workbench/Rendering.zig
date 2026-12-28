//! What Rendering follows: the frame that's shown, counts, and what's marked in the game. The tool's thread's.

const std = @import("std");
const lib_view = @import("lib_view");
const Facts = @import("places/Facts.zig");
const Page = @import("Described.zig").Page;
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

/// From `open`.
small: Small = undefined,

counting: Skry.Owned = .none,
marked: Skry.Owned = .none,

/// What the Inspector shows for the frame and its steps. Only a click changes it.
picked: ?Thing = null,

/// What's marked while the mode's shown.
at: ?Thing = null,
how: How = .normal,
shown: bool = false,

/// Steps lists the draws too that only wrote depth or were drawn over.
shows_covered: bool = false,

/// The step the mouse is on, which Frame shows small.
hover: ?u32 = null,

/// Where the game's picture was clicked in another panel, from 0 to 1, for Frame.
clicked: ?Vec2f = null,

/// A texture that was double clicked, for Frame to show.
looks: ?W.SeenTexture = null,

/// Frame's.
page: ?*Page = null,

/// Opened at the end of the frame.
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

/// Once `shared` is where it stays.
pub fn open(r: *Rendering, shared: *Shared) void {
    r.small = .init(shared);
    r.taken.small = &r.small;
}

pub fn deinit(r: *Rendering) void {
    r.show(false);
    r.small.deinit();
    r.taken.deinit();
}

fn drop(x: *Skry.Owned) void {
    x.drop();
    x.* = .none;
}

/// Each frame, with whether it's the mode shown.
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
    // Lists show which it is
    r.taken.turn +%= 1;
    if (to) |x| if (r.at) |at| if (at.isSame(x)) return;
    r.at = to;
    r.mark();
}

/// The step alone, so the Inspector stays as it is.
pub fn pickPass(r: *Rendering, i: ?u32) void {
    r.taken.pickPass(i);
}

/// With the texture it's mostly made of.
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

/// The file put in its place is seen, so it's not marked any more.
pub fn unmark(r: *Rendering, what: *const W.SeenTexture) void {
    if (r.how == .hide or r.at == null or !r.at.?.isSame(.{ .texture = what.* })) return;
    // How it's done stays for what's selected next
    r.at = null;
    r.mark();
}

/// Whether the game's draws only have descriptors and pipelines.
fn isIndirect(r: *const Rendering) bool {
    return switch (r.api.graphics().api() orelse return false) {
        .d3d12, .vulkan => true,
        else => false,
    };
}

/// How `one` is shown in the game, in its details.
pub fn control(r: *Rendering, f: Facts, one: Thing) !void {
    const is_compute = one == .shader and std.meta.eql(one.shader.stage.get(), .compute);
    const is_marked = r.marked.table != null and r.at != null and r.at.?.isSame(one);
    const now: How = if (is_marked) r.how else .normal;
    const row = f.room("In the game");
    row.with(.{ .key = .from("how"), .grow = 1 }).tabs(&[_]skry.String{ .from("Normal"), .from("Highlight"), .from("Hide") }, @backingInt(now), try lib_view.handlers.picked(f.a, setHow, .{ r, one }));
    if (is_compute) f.note(.quiet, "A compute shader draws nothing itself, so it can only be hidden.") else if (one == .shader and r.isIndirect() and one.shader.hash == 0) f.note(.quiet, "This one was loaded before Wraith was attached, so it can only be hidden.");
}

/// What a list misses as Wraith came after the game started, in a toolbar. Direct3D 8 and 9 miss nothing.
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
