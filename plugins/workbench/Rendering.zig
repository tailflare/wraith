//! What Rendering follows of the game's drawing: counts while it's shown, the one marked in the game, and shaders' code. The tool's thread's, but for `save`.

const std = @import("std");
const lib_view = @import("lib_view");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const danger = @import("danger.zig");
const Facts = @import("places/Facts.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Rendering = @This();

api: W.Api,
counting: Skry.Owned = .none,
saving: Skry.Owned = .none,
marked: Skry.Owned = .none,

/// What's selected, which is marked while the mode's shown.
at: ?Thing = null,
how: How = .highlight,
shown: bool = false,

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

pub fn deinit(r: *Rendering) void {
    r.show(false);
    drop(&r.saving);
}

fn drop(x: *Skry.Owned) void {
    x.drop();
    x.* = .none;
}

/// Each frame, with whether it's the mode shown.
pub fn show(r: *Rendering, on: bool) void {
    if (on == r.shown) return;
    r.shown = on;
    if (on) {
        r.counting = r.api.graphics().countUses();
        // Until the game ends, as D3D doesn't give it back
        if (r.saving.table == null) r.saving = r.api.graphics().saveShaders();
    } else drop(&r.counting);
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
    if (to) |x| if (r.at) |at| if (at.isSame(x)) return;
    r.at = to;
    r.mark();
}

fn setHow(r: *Rendering, to: Thing, how: u32) void {
    r.how = @fromBackingInt(@min(how, 2));
    r.at = to;
    r.mark();
}

/// Whether the game's API can mark things.
fn marks(r: *const Rendering) bool {
    return switch (r.api.graphics().api() orelse return false) {
        .d3d9, .d3d11 => true,
        else => false,
    };
}

/// How `one` is shown in the game, in its details.
pub fn control(r: *Rendering, f: Facts, one: Thing) !void {
    if (!r.marks()) return f.note(.quiet, "Only games on D3D9 and D3D11 can highlight or hide it so far.");
    const is_compute = one == .shader and std.meta.eql(one.shader.stage.get(), .compute);
    const is_marked = r.marked.table != null and r.at != null and r.at.?.isSame(one);
    const now: How = if (is_marked) r.how else .normal;
    const row = f.room("In the game");
    row.with(.{ .key = .from("how"), .grow = 1 }).tabs(&[_]skry.String{ .from("Normal"), .from("Highlight"), .from("Hide") }, @backingInt(now), try lib_view.handlers.picked(f.a, setHow, .{ r, one }));
    if (is_compute) f.note(.quiet, "A compute shader draws nothing itself, so it can only be hidden.");
}

/// Keeps saving shaders from the next start on.
pub fn save(api: W.Api) void {
    if (danger.isAllowed(api) and api.settings().of(Settings.Rendering).get().savesShaders) _ = api.graphics().saveShaders();
}
