//! Studio's Details panel, and what it says of what's selected: its numbers, then tabs for bones and the like, then plugins'. Window thread only.

const std = @import("std");
const wraith = @import("wraith");
const plugins_shared = @import("plugins_shared");
const Settings = @import("wraith_studio").Wraith.Studio;
const Posing = plugins_shared.Posing;
const Camera = @import("Camera.zig");
const Cast = @import("Cast.zig");
const Commands = @import("Commands.zig");
const Marks = @import("plugins_shared").Marks;
const Numbers = @import("Numbers.zig");
const Pool = @import("lib_memory").Pool;
const pose = @import("plugins_shared").pose;
const Speed = @import("Speed.zig");
const Steps = @import("plugins_shared").Steps;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Details = @This();

a: std.mem.Allocator,
api: W.Api,
selection: W.Selection,
cast: *const Cast,
camera: *Camera,
commands: *Commands,
speed: *Speed,
steps: *Steps,
posing: Posing,
sections: W.ToolDetails,
panel: W.DockPanel = .none,

/// What the panel shows, the selection's `page` or a document.
shown_in: plugins_shared.Details,

page: plugins_shared.Page,

/// For the Components tab, which is there once the player asks for it.
entities: plugins_shared.Entities,
new: plugins_shared.NewComponent,
components: plugins_shared.Components,
has_components: bool = false,

/// That tab's the one shown.
on_components: bool = false,

/// For the panel, until it's next built.
building: std.heap.ArenaAllocator,

numbers: Pool(Numbers),

/// What the top says, each time it's built.
said: std.heap.ArenaAllocator,

/// The tabs' `turns` as last followed.
turns: u32 = 0,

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

/// Only cameras are selected.
is_cameras: bool = false,

/// Only plugins' own kinds are, like the game's weather.
is_plugins: bool = false,

extras: Extras,

/// Of all that's shown, as last followed.
shown: u64 = 0,

const components_title: skry.String = .from("Components");
const our_tabs = Posing.titles ++ .{components_title};

pub fn open(p: *Details, common: *plugins_shared.Common, selection: W.Selection, cast: *const Cast, camera: *Camera, commands: *Commands, speed: *Speed, steps: *Steps, marks: *Marks) void {
    const a, const api, const tool = .{ common.a, common.api, common.tool };
    p.* = .{ .a = a, .api = api, .selection = selection, .cast = cast, .camera = camera, .commands = commands, .speed = speed, .steps = steps, .posing = .init(common, marks, steps), .sections = tool.details(), .shown_in = .init(a, tool), .page = .{ .panel = cast.panel, .key = "scene", .title = "Scene", .icon = "users", .document = false }, .entities = .init(common, false), .new = .{ .entities = &p.entities }, .components = .{ .entities = &p.entities, .new = &p.new }, .building = .init(a), .extras = .{ .arena = .init(a) }, .numbers = .init(a), .said = .init(a), .arena = .init(a) };
    p.readSettings();
    p.use();
    p.panel = tool.add(plugins_shared.Details.options, .init(p, build));
    p.sections.takes(W.Player);
}

pub fn close(p: *Details) void {
    p.panel.drop();
    p.posing.deinit();
    p.extras.arena.deinit();
    p.shown_in.deinit();
    p.new.deinit();
    p.entities.deinit();
    p.building.deinit();
    p.numbers.deinit();
    p.said.deinit();
    p.arena.deinit();
}

/// As the player has them now.
pub fn readSettings(p: *Details) void {
    p.has_components = p.api.settings().of(Settings.DetailsTabs).get().components;
}

/// The Components tab isn't seen.
pub fn hide(p: *Details) void {
    p.entities.finish();
    p.entities.letGo();
}

/// The selection's what was used last.
pub fn use(p: *Details) void {
    p.shown_in.show(.{ .ctx = p, .page = &p.page, .build = describe, .moves = changes, .commands = commandsOf });
}

pub fn used(ctx: *anyopaque) void {
    of(ctx).use();
}

fn changes(ctx: *anyopaque) u64 {
    return of(ctx).shown;
}

fn of(ctx: *anyopaque) *Details {
    return @ptrCast(@alignCast(ctx));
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
    const turns = p.shown_in.entity_tabs.turns;
    if (p.turns != turns) {
        p.turns = turns;
        p.posing.leave();
    }
    var h: std.hash.Wyhash = .init(0);
    h.update(p.who);
    h.update(p.what);
    h.update(p.problem);
    std.hash.autoHash(&h, .{ p.picks.len, p.sections.changes(p.detailed()), p.extras.changes, p.has_bones });
    for (p.placed) |entity| std.hash.autoHash(&h, @backingInt(entity));
    for (p.picks) |pick| std.hash.autoHash(&h, .{ @backingInt(pick.entity), if (pick.part.get()) |id| @backingInt(id) else 0 });
    if (p.isGame()) std.hash.autoHash(&h, p.sections.toggleChanges());
    if (p.panel.table != null and p.panel.isSeen()) std.hash.autoHash(&h, p.posing.changes());
    std.hash.autoHash(&h, .{ turns, p.has_components, p.on_components });
    // It reads the whole scene, so only while it's seen
    if (p.on_components and p.shown_in.built == @as(*anyopaque, p) and p.panel.table != null and p.panel.isSeen()) {
        p.entities.follow(p.api.windows().mouse().buttons.left);
        std.hash.autoHash(&h, p.components.fingerprint());
    } else p.hide();
    p.shown = h.final();
    if (p.panel.table != null and p.panel.isSeen() and p.shown_in.follow()) p.panel.changed();
}

fn detailed(p: *const Details) W.Detailed {
    return .of(.{ .picks = .from(p.picks) });
}

fn look(p: *Details) void {
    p.read() catch {
        p.picks = &.{};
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
    p.picks = try a.dupe(W.Pick, p.selection.all());
    if (p.picks.len == 0) {
        p.is_cameras = false;
        p.is_plugins = false;
        p.who = "Nothing selected";
        p.what = "Click a character in the picture or in Scene";
        return;
    }
    const tops = try a.alloc(W.Pick, p.picks.len);
    var is_whole = true;
    p.is_cameras = true;
    p.is_plugins = true;
    for (p.picks, tops) |pick, *top| {
        top.* = .{ .entity = pose.topOf(scene, v, pick.entity) };
        is_whole = is_whole and pose.isSame(pick, top.*);
        p.is_cameras = p.is_cameras and pose.isCamera(v, pick.entity);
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
        if (!pose.isCamera(v, held.entity) and scene.components(W.Transform).read(v, held.entity) != null) try placed.append(a, held.entity);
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

/// For cameras and plugins' own kinds, which have no bones.
fn plain(p: *Details, a: std.mem.Allocator, ui: Ui.View) !void {
    const own = [_]skry.String{ .from("Details"), components_title };
    const tabs = &p.shown_in.entity_tabs;
    const picked = try tabs.put(ui, p.detailed(), own[0..if (p.has_components) 2 else 1]);
    p.on_components = picked == 1;
    const rest = ui.with(.{ .key = .from(if (p.is_cameras) "camera" else "plugins") }).scroll(0);
    if (p.on_components) try p.everything(a, rest);
    if (picked == 0) {
        if (p.is_cameras) p.camera.build(rest.with(.{ .key = .from("numbers"), .spacing = 6 }).column(), p.picks);
        if (p.isGame()) p.sections.showToggles(rest.with(.{ .key = .from("toggles") }).flow());
        p.extras.build(p, rest);
    }
    tabs.sections(rest, p.detailed());
}

fn everything(p: *Details, a: std.mem.Allocator, ui: Ui.View) !void {
    p.components.buttons(ui.with(.{ .key = .from("tools"), .size = .small }).row());
    try p.components.build(a, ui);
}

fn build(p: *Details, ui: Ui.View) void {
    _ = p.building.reset(.retain_capacity);
    p.shown_in.build(p.building.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn commandsOf(ctx: *anyopaque, _: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    p.commands.put(ui);
    ui.line();
    ui.with(.{ .on = p.has_components, .tip = .from("Show a tab with everything the selection has") }).command("Components", &.{}, .init(p, turnComponents));
}

fn turnComponents(p: *Details) void {
    p.has_components = !p.has_components;
    p.api.settings().of(Settings.DetailsTabs).set(.{ .components = p.has_components });
}

/// After a click here it's rebuilt with the new selection, before the next `follow`.
fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    p.look();
    p.posing.tab = null;
    p.on_components = false;
    const top = ui.with(.{ .key = .from("top"), .spacing = 6 }).column();
    if (Numbers.make(p)) |x| top.with(.{ .key = .from("numbers") }).live(1, .owned(x, Numbers.build, Numbers.drop)) else |_| {}
    if (p.problem.len > 0) top.with(.{ .key = .from("problem"), .tone = .danger, .icon = .from("triangle-alert") }).text(p.problem);
    if (p.hasPlace()) {
        if (p.placed.len > 0) p.api.scene().components(W.Transform).show(top.with(.{ .key = .from("place"), .spacing = 6 }).column(), p.placed, .from(changed));
        // Empty ones too, so nothing below moves
        if (p.has_bones or p.placed.len == 0) p.posing.numbers(top.with(.{ .key = .from("bones' numbers") }));
    }
    if (p.is_cameras or p.is_plugins) return p.plain(a, ui);
    p.speed.line(top.with(.{ .key = .from("speed") }), p.tops);
    const tabs = &p.shown_in.entity_tabs;
    const picked = try tabs.put(ui, p.detailed(), our_tabs[0..if (p.has_components) our_tabs.len else Posing.titles.len]);
    p.on_components = picked == Posing.titles.len;
    if (p.on_components) return p.everything(a, ui.with(.{ .key = .from("components") }).scroll(0));
    const tab = picked orelse return tabs.sections(ui.with(.{ .key = .from("plugins") }).scroll(0), p.detailed());
    tabs.sections(ui.with(.{ .key = .from("sections") }).column(), p.detailed());
    p.posing.build(@fromBackingInt(@as(u32, @intCast(tab))), ui);
}
