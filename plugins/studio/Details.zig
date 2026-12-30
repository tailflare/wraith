//! The right side of Studio: what's selected and its numbers, then tabs for bones and the like, and one for each section of plugins'. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const lib_view = @import("lib_view");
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

/// The title of the plugins' section that's shown with `tab` as `.section`. Bones while nothing picked has it.
section: lib_view.Text = .{},

/// Holds the text and the selection below.
arena: std.heap.ArenaAllocator,

picks: []const W.Pick = &.{},

/// Who they're of, each once.
tops: []const W.EntityId = &.{},

who: []const u8 = "",
what: []const u8 = "",

/// Why the one selected can't be made, or empty.
problem: []const u8 = "",

/// Those picked whole with a place, but cameras.
placed: []const W.EntityId = &.{},

/// Bones are picked, or something that's moved by its own.
has_bones: bool = false,

/// The titles of plugins' sections for what's picked, each a tab.
titles: []const skry.String = &.{},

/// Only cameras are selected.
is_cameras: bool = false,

/// Only plugins' own kinds are, like the game's weather.
is_plugins: bool = false,

extras: Extras,

shown: ?u64 = null,

const Tab = enum(u32) { bones, ik, shapes, animations, section };

/// Those that are always there, in `Tab`'s order.
const tabs = [_]skry.String{ .from("Bones"), .from("IK"), .from("Shapes"), .from("Animations") };

pub fn open(p: *Details, a: std.mem.Allocator, api: W.Api, tool: W.Tool, picker: W.Picker, cast: *const Cast, camera: *Camera, commands: *Commands, speed: *Speed, steps: *Steps, marks: *Marks) void {
    p.* = .{ .a = a, .api = api, .picker = picker, .cast = cast, .camera = camera, .commands = commands, .speed = speed, .steps = steps, .marks = marks, .bones = .init(a, api, marks, picker), .ik = .init(a, api, picker, steps), .shapes = .init(a, api, picker, steps), .animations = .init(a, api, picker, cast, steps), .sections = api.details(name), .extras = .{ .arena = .init(a) }, .arena = .init(a) };
    p.panel = tool.add(.{ .key = .from("details"), .title = .from("Details"), .icon = .from("sliders-horizontal") }, .init(p, build));
    p.bones.panel = p.panel;
}

pub fn close(p: *Details) void {
    p.panel.drop();
    p.bones.deinit();
    p.ik.deinit();
    p.shapes.deinit();
    p.animations.deinit();
    p.extras.arena.deinit();
    p.section.deinit();
    p.arena.deinit();
}

/// Each entity once, in `a`, which the caller frees.
pub fn entitiesOf(a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}![]const W.EntityId {
    var out: std.ArrayList(W.EntityId) = try .initCapacity(a, picks.len);
    errdefer out.deinit(a);
    for (picks) |pick| if (std.mem.findScalar(W.EntityId, out.items, pick.entity) == null) out.appendAssumeCapacity(pick.entity);
    return out.toOwnedSlice(a);
}

/// Whether what's selected can be moved with its numbers.
pub fn hasPlace(p: *const Details) bool {
    return !p.is_cameras and (!p.is_plugins or p.extras.has_place);
}

/// Only the game itself is selected.
fn isGame(p: *const Details) bool {
    return p.picks.len == 1 and p.picks[0].entity == W.game_entity;
}

/// Each frame, after `cast`.
pub fn follow(p: *Details) void {
    p.look();
    var h: std.hash.Wyhash = .init(0);
    h.update(p.who);
    h.update(p.what);
    h.update(p.problem);
    std.hash.autoHash(&h, .{ p.picks.len, p.sections.changes(p.picks), p.extras.changes, p.has_bones });
    for (p.placed) |entity| std.hash.autoHash(&h, @backingInt(entity));
    for (p.picks) |pick| std.hash.autoHash(&h, .{ @backingInt(pick.entity), if (pick.part.get()) |id| @backingInt(id) else 0 });
    if (p.isGame()) std.hash.autoHash(&h, p.sections.toggleChanges());
    if (p.tab == .animations) std.hash.autoHash(&h, p.animations.changes());
    const now = h.final();
    if (p.shown == now) return;
    p.shown = now;
    if (p.panel.table != null) p.panel.changed();
}

fn look(p: *Details) void {
    p.read() catch {
        p.picks = &.{};
        p.titles = &.{};
        p.tops = &.{};
        p.placed = &.{};
        p.has_bones = false;
        p.is_cameras = false;
        p.is_plugins = false;
        p.who = "";
        p.what = "";
    };
}

fn read(p: *Details) !void {
    p.picks = &.{};
    p.titles = &.{};
    p.tops = &.{};
    p.placed = &.{};
    p.has_bones = false;
    p.problem = "";
    _ = p.arena.reset(.retain_capacity);
    const a = p.arena.allocator();
    const scene = p.api.scene();
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    p.picks = try a.dupe(W.Pick, p.picker.all());
    if (p.picks.len == 0) {
        p.is_cameras = false;
        p.is_plugins = false;
        p.who = "Nothing selected";
        p.what = "Click a character in the picture or in Scene";
        return;
    }
    const titles = p.sections.titles(p.picks);
    const copies = try a.alloc(skry.String, titles.len);
    for (copies, titles) |*to, title| to.* = .from(try a.dupe(u8, title.slice()));
    p.titles = copies;
    const tops = try a.alloc(W.Pick, p.picks.len);
    var is_whole = true;
    p.is_cameras = true;
    p.is_plugins = true;
    for (p.picks, tops) |pick, *top| {
        top.* = .{ .entity = pose.topOf(scene, v, pick.entity) };
        is_whole = is_whole and pose.isSame(pick, top.*);
        p.is_cameras = p.is_cameras and Camera.isCamera(v, pick.entity);
        p.is_plugins = p.is_plugins and p.cast.isOfPlugins(pick.entity);
    }
    try p.extras.look(v, if (p.is_cameras or p.is_plugins) p.picks else &.{}, p.is_plugins);
    var placed: std.ArrayList(W.EntityId) = .empty;
    for (try pose.heldOf(a, scene, v, p.picks)) |*held| {
        if (held.bones.len > 0) {
            p.has_bones = true;
            continue;
        }
        // A place is only read once it's asked for
        if (!Camera.isCamera(v, held.entity) and scene.components(W.Transform).read(v, held.entity) != null) try placed.append(a, held.entity);
    }
    p.placed = placed.items;
    p.tops = try entitiesOf(a, tops);
    if (p.tops.len == 1) if (scene.components(W.NotMade).read(v, p.tops[0])) |x| {
        p.problem = try a.dupe(u8, x.why.slice());
    };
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

/// What plugins' components have for the selected cameras, those that need one, or for a plugin's own kind.
const Extras = struct {
    arena: std.heap.ArenaAllocator,
    all: []const Extra = &.{},

    /// What it's of, and how often that's changed.
    of: u64 = 0,

    changes: u64 = 0,

    /// Any of it can be moved.
    has_place: bool = false,

    const Extra = struct { component: []const u8, title: []const u8 };

    /// Only read again once the scene or the selection changes.
    fn look(x: *Extras, v: W.SceneView, picks: []const W.Pick, is_plugins: bool) !void {
        var h: std.hash.Wyhash = .init(0);
        if (picks.len > 0) std.hash.autoHash(&h, v.changes());
        for (picks) |pick| std.hash.autoHash(&h, @backingInt(pick.entity));
        const now = h.final();
        if (x.of == now) return;
        x.all = &.{};
        x.has_place = false;
        x.changes += 1;
        _ = x.arena.reset(.retain_capacity);
        const a = x.arena.allocator();
        var out: std.ArrayList(Extra) = .empty;
        for (picks, 0..) |pick, i| {
            const infos = try v.components(pick.entity);
            for (infos) |c| if (std.mem.eql(u8, c.name.slice(), "Wraith.Transform")) {
                x.has_place = true;
            };
            if (i == 0) {
                for (infos) |c| if (isExtra(&c, is_plugins)) try out.append(a, .{ .component = try a.dupe(u8, c.name.slice()), .title = try a.dupe(u8, c.label.slice()) });
                continue;
            }
            var n = out.items.len;
            while (n > 0) {
                n -= 1;
                const has = for (infos) |c| {
                    if (std.mem.eql(u8, c.name.slice(), out.items[n].component)) break true;
                } else false;
                if (!has) _ = out.orderedRemove(n);
            }
        }
        x.all = out.items;
        x.of = now;
    }

    fn isExtra(c: *const W.ComponentInfo, is_plugins: bool) bool {
        if (std.mem.startsWith(u8, c.name.slice(), "Wraith.")) return false;
        // A tag has nothing to show
        if (is_plugins) return c.kind == .live or c.values.len > 0;
        return for (c.has.slice()) |n| {
            if (std.mem.eql(u8, n.slice(), "Wraith.Camera")) break true;
        } else false;
    }

    fn build(x: *const Extras, p: *Details, ui: Ui.View) void {
        if (x.all.len == 0) return;
        const picked = entitiesOf(p.a, p.picks) catch return;
        defer p.a.free(picked);
        for (x.all) |one| p.api.scene().showNamed(ui.with(.{ .key = .from(one.component), .spacing = 6 }).section(one.title), picked, one.component, .from(changed));
    }
};

fn changed(field: []const u8, problem: []const u8) void {
    if (problem.len > 0) std.log.warn("can't change the {s}: {s}", .{ field, problem });
}

/// After a click here it's rebuilt with the new selection, before the next `follow`.
fn build(p: *Details, in: Ui.View) void {
    p.look();
    p.bones.gather() catch |err| std.log.warn("can't show the bones: {t}", .{err});
    p.commands.put(in);
    const ui = in.with(.{ .padding = 10, .spacing = 8 }).column();
    const top = ui.with(.{ .key = .from("top"), .spacing = 6 }).column();
    if (Numbers.make(p.a, p)) |x| top.with(.{ .key = .from("numbers") }).live(1, .owned(x, Numbers.build, Numbers.drop)) else |_| {}
    if (p.problem.len > 0) top.with(.{ .key = .from("problem"), .tone = .danger, .icon = .from("triangle-alert") }).text(p.problem);
    if (p.hasPlace()) {
        if (p.placed.len > 0) p.api.scene().components(W.Transform).show(top.with(.{ .key = .from("place"), .spacing = 6 }).column(), p.placed, .from(changed));
        // Empty ones too, so nothing below moves
        if (p.has_bones or p.placed.len == 0) if (Numbers.make(p.a, p)) |x| top.with(.{ .key = .from("bones' numbers") }).live(1, .owned(x, Numbers.buildBones, Numbers.drop)) else |_| {};
    }
    if (p.is_cameras) {
        const rest = ui.with(.{ .key = .from("camera") }).scroll(0);
        p.camera.build(rest.with(.{ .key = .from("numbers"), .spacing = 6 }).column(), p.picks);
        p.extras.build(p, rest);
        return p.sections.show(rest, p.picks);
    }
    if (p.is_plugins) {
        const rest = ui.with(.{ .key = .from("plugins") }).scroll(0);
        if (p.isGame()) p.sections.showToggles(rest.with(.{ .key = .from("toggles") }).flow());
        p.extras.build(p, rest);
        return p.sections.show(rest, p.picks);
    }
    p.speed.line(top.with(.{ .key = .from("speed") }), p.tops);
    const section = if (p.tab == .section) p.titled() else null;
    const tab: Tab = if (p.tab == .section and section == null) .bones else p.tab;
    const all = std.mem.concat(p.a, skry.String, &.{ &tabs, p.titles }) catch return;
    defer p.a.free(all);
    ui.tabs(all, @backingInt(tab) + @as(u32, @intCast(section orelse 0)), .init(p, setTab));
    switch (tab) {
        .bones => p.bones.build(ui.with(.{ .key = .from("bones"), .spacing = 8 }).column()),
        .ik => ui.with(.{ .key = .from("ik") }).scroll(0).live(1, .init(&p.ik, Ik.build)),
        .shapes => ui.with(.{ .key = .from("shapes") }).scroll(0).live(1, .init(&p.shapes, Shapes.build)),
        .animations => p.animations.build(ui.with(.{ .key = .from("animations") }).scroll(0)),
        .section => p.sections.showTitled(ui.with(.{ .key = p.titles[section.?] }).scroll(0), p.picks, p.titles[section.?].slice()),
    }
}

/// Which of `titles` was last picked, if what's selected has it.
fn titled(p: *const Details) ?usize {
    return for (p.titles, 0..) |title, i| {
        if (std.mem.eql(u8, title.slice(), p.section.get())) break i;
    } else null;
}

fn setTab(p: *Details, to: u32) void {
    if (to < tabs.len) {
        p.tab = @fromBackingInt(to);
    } else {
        if (to - tabs.len >= p.titles.len) return;
        p.section.set(p.a, p.titles[to - tabs.len].slice()) catch return;
        p.tab = .section;
    }
    p.animations.leave();
    p.marks.light(null);
}
