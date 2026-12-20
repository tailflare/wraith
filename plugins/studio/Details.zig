//! The right side of Studio: what's selected and its numbers, then tabs for bones and everything else. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const Bones = @import("Bones.zig");
const Camera = @import("Camera.zig");
const Cast = @import("Cast.zig");
const Commands = @import("Commands.zig");
const Ik = @import("Ik.zig");
const Marks = @import("Marks.zig");
const Numbers = @import("Numbers.zig");
const Animations = @import("Animations.zig");
const Shapes = @import("Shapes.zig");
const pose = @import("pose.zig");
const Speed = @import("Speed.zig");
const Steps = @import("Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Details = @This();

/// What plugins add their sections to.
pub const name = "studio";

a: std.mem.Allocator,
api: W.Api,
picker: W.Picker,
cast: *const Cast,
camera: *Camera,
commands: *Commands,
speed: *Speed,
steps: *Steps,
marks: *Marks,
bones: Bones,
ik: Ik,
shapes: Shapes,
animations: Animations,
sections: W.Details,
panel: W.DockPanel = .none,
tab: Tab = .bones,

/// Holds the text and the selection below.
arena: std.heap.ArenaAllocator,

picks: []const W.Pick = &.{},

/// Who they're of, each once.
tops: []const W.EntityId = &.{},

who: []const u8 = "",
what: []const u8 = "",

/// Only cameras are selected.
is_cameras: bool = false,

shown: ?u64 = null,

const Tab = enum(u32) { bones, ik, shapes, animations, more };

pub fn open(p: *Details, a: std.mem.Allocator, api: W.Api, tool: W.Tool, picker: W.Picker, cast: *const Cast, camera: *Camera, commands: *Commands, speed: *Speed, steps: *Steps, marks: *Marks) void {
    p.* = .{ .a = a, .api = api, .picker = picker, .cast = cast, .camera = camera, .commands = commands, .speed = speed, .steps = steps, .marks = marks, .bones = .init(a, api, marks, picker), .ik = .init(a, api, picker, steps), .shapes = .init(a, api, picker, steps), .animations = .init(a, api, picker, steps), .sections = api.details(.from(name)), .arena = .init(a) };
    p.panel = tool.add(.{ .key = .from("details"), .title = .from("Details"), .icon = .from("sliders-horizontal") }, .init(p, build));
    p.bones.panel = p.panel;
}

pub fn close(p: *Details) void {
    if (p.panel.table != null) p.panel.drop();
    p.bones.deinit();
    p.ik.deinit();
    p.shapes.deinit();
    p.animations.deinit();
    p.arena.deinit();
}

/// Each entity once, in `a`, which the caller frees.
pub fn entitiesOf(a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const W.EntityId {
    var out: std.ArrayList(W.EntityId) = try .initCapacity(a, picks.len);
    errdefer out.deinit(a);
    for (picks) |pick| if (std.mem.findScalar(W.EntityId, out.items, pick.entity) == null) out.appendAssumeCapacity(pick.entity);
    return out.toOwnedSlice(a);
}

/// Each frame, after `cast`.
pub fn follow(p: *Details) void {
    p.look();
    var h: std.hash.Wyhash = .init(0);
    h.update(p.who);
    h.update(p.what);
    std.hash.autoHash(&h, .{ p.picks.len, p.sections.generation(.from(p.picks)) });
    for (p.picks) |pick| std.hash.autoHash(&h, .{ @backingInt(pick.entity), if (pick.part.get()) |id| @backingInt(id) else 0 });
    const now = h.final();
    if (p.shown == now) return;
    p.shown = now;
    if (p.panel.table != null) p.panel.changed();
}

fn look(p: *Details) void {
    p.read() catch {
        p.picks = &.{};
        p.tops = &.{};
        p.is_cameras = false;
        p.who = "";
        p.what = "";
    };
}

fn read(p: *Details) !void {
    p.picks = &.{};
    p.tops = &.{};
    _ = p.arena.reset(.retain_capacity);
    const a = p.arena.allocator();
    const scene = p.api.scene();
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    p.picks = try a.dupe(W.Pick, p.picker.all().slice());
    if (p.picks.len == 0) {
        p.is_cameras = false;
        p.who = "Nothing selected";
        p.what = "Click a character in the picture or in Scene";
        return;
    }
    const tops = try a.alloc(W.Pick, p.picks.len);
    var is_whole = true;
    p.is_cameras = true;
    for (p.picks, tops) |pick, *top| {
        top.* = .{ .entity = pose.topOf(scene, v, pick.entity) };
        is_whole = is_whole and pose.isSame(pick, top.*);
        p.is_cameras = p.is_cameras and Camera.isCamera(v, pick.entity);
    }
    p.tops = try entitiesOf(a, tops);
    const once = tops[0..p.tops.len];
    for (once, p.tops) |*to, one| to.* = .{ .entity = one };
    p.who = try p.cast.titleOf(a, once);
    p.what = if (is_whole) try p.cast.kindOf(a, p.picks) else try p.cast.titleOf(a, p.picks);
    // Two models can have bones of the same name
    const first = p.picks[0].entity;
    const is_on_one = for (p.picks) |pick| {
        if (pick.entity != first or pick.part.get() == null) break false;
    } else true;
    if (is_on_one and first != p.tops[0]) p.what = try std.fmt.allocPrint(a, "{s} of {s}", .{ p.what, try p.cast.titleOf(a, &.{.{ .entity = first }}) });
}

/// After a click here it's rebuilt with the new selection, before the next `follow`.
fn build(p: *Details, in: Ui.View) void {
    p.look();
    p.bones.gather() catch |err| std.log.warn("can't show the bones: {t}", .{err});
    p.commands.put(in);
    const ui = in.with(.{ .padding = 10, .spacing = 8 }).column();
    const top = ui.with(.{ .key = .from("top"), .spacing = 6 }).column();
    if (Numbers.make(p.a, p)) |x| top.with(.{ .key = .from("numbers") }).live(1, .owned(x, Numbers.build, Numbers.drop)) else |_| {}
    if (p.is_cameras) {
        const rest = ui.with(.{ .key = .from("camera") }).scroll(0);
        p.camera.build(rest.with(.{ .key = .from("numbers"), .spacing = 6 }).column(), p.picks);
        return p.sections.show(rest, .from(p.picks));
    }
    p.speed.line(top.with(.{ .key = .from("speed") }), p.tops);
    ui.tabs(.from(&[_]skry.String{ .from("Bones"), .from("IK"), .from("Shapes"), .from("Animations"), .from("More") }), @backingInt(p.tab), .init(p, setTab));
    switch (p.tab) {
        .bones => p.bones.build(ui.with(.{ .key = .from("bones"), .spacing = 8 }).column()),
        .ik => ui.with(.{ .key = .from("ik") }).scroll(0).live(1, .init(&p.ik, Ik.build)),
        .shapes => ui.with(.{ .key = .from("shapes") }).scroll(0).live(1, .init(&p.shapes, Shapes.build)),
        .animations => ui.with(.{ .key = .from("animations") }).scroll(0).live(1, .init(&p.animations, Animations.build)),
        .more => {
            const more = ui.with(.{ .key = .from("more") }).scroll(0);
            if (p.sections.generation(.from(p.picks)) == p.sections.generation(.empty)) return more.with(.{ .tone = .quiet }).text(.from(if (p.picks.len == 0) "Nothing selected." else "Nothing else to change."));
            p.sections.show(more, .from(p.picks));
        },
    }
}

fn setTab(p: *Details, to: u32) void {
    p.tab = @fromBackingInt(to);
    p.marks.light(null);
}
