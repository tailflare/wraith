//! A tool's views, each a document showing a camera the player picks, or whatever the game's seen from. The tool's thread.

const std = @import("std");
const lib_view = @import("lib_view");
const wraith = @import("wraith");
const Flight = @import("Flight.zig");
const Flights = @import("Flights.zig");
const Handles = @import("../scene/Handles.zig");
const Marks = @import("../scene/Marks.zig");
const Strip = @import("Strip.zig");
const gizmo = @import("../scene/gizmo.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Views = @This();

/// A view's `W.NamedSubject.kind`. Its name is a number and the camera it starts with, or 0.
const kind = "wraith.view";

/// What differs by tool, all on its thread.
pub const Given = struct {
    ctx: *anyopaque,

    /// Its key.
    tool: []const u8,

    toolOf: *const fn (ctx: *anyopaque) W.Tool,

    /// The gizmo's buttons, with its keys. `a` is only used until it returns.
    buttons: *const fn (ctx: *anyopaque, h: *Handles, a: std.mem.Allocator, ui: Ui.View) void,

    /// Does what's pressed over the picture of `x`.
    pressed: *const fn (ctx: *anyopaque, x: *Flight, d: Ui.Draw) void,

    /// Those that face what's selected.
    face: *const fn (ctx: *anyopaque) []const Ui.Chord,

    /// Adds a camera like `x`'s, for it to show. Null for a tool that doesn't.
    add: ?*const fn (ctx: *anyopaque, x: *Flight) void = null,

    /// Whether `add` can.
    can_add: ?*const fn (ctx: *anyopaque) bool = null,

    /// The right-click menu of `x`'s camera.
    commands: ?*const fn (ctx: *anyopaque, x: *Flight, ui: Ui.View) void = null,

    /// Changes with the keys.
    changes: *const fn (ctx: *anyopaque) u32,
};

a: std.mem.Allocator,
api: W.Api,
flights: *Flights,
marks: *Marks,
handles: *Handles,
given: Given,

/// Those open.
all: std.ArrayList(*View) = .empty,

/// How many it's opened, so each has its own name.
opened: u32 = 0,

added: Skry.Owned = .none,

/// It can't be moved after this.
pub fn open(x: *Views) void {
    const options: W.ToolViewOptions = .{ .title = .from("View"), .tools = .from(&[_]skry.String{.from(x.given.tool)}) };
    x.added = x.api.tools().addSubjectView(kind, options, .init(x, opens));
}

/// Once the tool's thread has ended.
pub fn close(x: *Views) void {
    x.added.drop();
    x.added = .none;
    x.all.deinit(x.a);
}

/// Goes to a view of whatever the game's seen from, or opens one.
pub fn showGames(x: *Views, tool: W.Tool) void {
    for (x.all.items) |v| if (v.flight.isGames()) return v.page.focus();
    x.openNew(tool, null);
}

/// Goes to a view of `camera`, or opens one. The game's will do if it's seen from that anyway. False where other cameras can't be shown.
pub fn show(x: *Views, tool: W.Tool, camera: W.EntityId) bool {
    const cameras = x.api.cameras();
    const is_games = cameras.active() == camera and x.api.scene().components(W.ActiveCameraOverride).undriven(W.game_entity) == null;
    if (!is_games and !cameras.canShow()) return false;
    for (x.all.items) |v| if (v.flight.control.camera() == camera) {
        v.page.focus();
        return true;
    };
    if (is_games) x.showGames(tool) else x.openNew(tool, camera);
    return true;
}

/// Null for whatever the game's seen from.
fn openNew(x: *Views, tool: W.Tool, camera: ?W.EntityId) void {
    x.opened += 1;
    var name: [40]u8 = undefined;
    const said = std.fmt.bufPrint(&name, "{d} {d}", .{ x.opened, if (camera) |one| @backingInt(one) else 0 }) catch unreachable;
    tool.openDocument(.of(.{ .named = .{ .kind = .from(kind), .name = .from(said), .title = .from("Game"), .icon = .from("video") } }));
}

/// One of these.
pub fn isOf(subject: W.Subject) bool {
    return switch (subject.get() orelse return false) {
        .named => |n| std.mem.eql(u8, n.kind.slice(), kind),
        else => false,
    };
}

/// Shown in a view.
pub fn has(x: *const Views, camera: W.EntityId) bool {
    for (x.all.items) |v| if (v.flight.camera() == camera) return true;
    return false;
}

fn opens(x: *Views, page: W.ToolPage, name: []const u8) W.ToolView {
    return x.make(page, name) catch |err| {
        std.log.warn("can't show the camera: {t}", .{err});
        page.drop();
        return .none;
    };
}

fn make(x: *Views, page: W.ToolPage, name: []const u8) !W.ToolView {
    const at = std.mem.findScalar(u8, name, ' ') orelse return error.Unnamed;
    const id = try std.fmt.parseInt(u64, name[at + 1 ..], 10);
    const camera: ?W.EntityId = if (id == 0) null else @fromBackingInt(id);
    try x.all.ensureUnusedCapacity(x.a, 1);
    const v = try x.a.create(View);
    errdefer x.a.destroy(v);
    // One name, so what's shown over one is over them all
    const live = x.api.graphics().live("picture");
    if (live.table == null) return error.Closing;
    errdefer live.drop();
    const flight = try x.flightFor(camera);
    live.setControl(flight.control);
    v.* = .{ .of = x, .page = page, .name = try x.a.dupe(u8, name), .flight = flight, .live = live, .said = .init(x.a) };
    x.marks.showIn(live);
    if (x.handles.gizmo.table != null) live.show(x.handles.gizmo.asWorldDrawing(), true);
    x.all.appendAssumeCapacity(v);
    return .from(v);
}

/// The one that's there without a view, unless another has it.
fn flightFor(x: *const Views, camera: ?W.EntityId) !*Flight {
    const first = &x.flights.first;
    for (x.all.items) |v| {
        if (v.flight == first) return x.flights.add(camera);
    }
    first.choose(camera);
    return first;
}

const View = struct {
    of: *Views,
    page: W.ToolPage,

    /// Its document's.
    name: []const u8,

    /// The document's title. In `titled`.
    title: []const u8 = "",
    titled: std.ArrayList(u8) = .empty,

    flight: *Flight,
    live: W.LivePicture,

    /// What a build says.
    said: std.heap.ArenaAllocator,

    /// `hash`, as it was last built.
    was: u64 = 0,

    pub fn seen(v: *View) void {
        if (v.page.isUsed()) v.of.flights.use(v.flight);
        v.entitle();
        const now = v.hash();
        if (now != v.was) v.page.changed();
        v.was = now;
    }

    /// After the camera it shows.
    fn entitle(v: *View) void {
        const scene = v.of.api.scene();
        const view = scene.view();
        if (view.table == null) return;
        defer view.drop();
        const now = if (v.flight.control.camera()) |one| (if (scene.components(W.Name).read(view, one)) |x| x.text.slice() else "Camera") else "Game";
        if (std.mem.eql(u8, now, v.title)) return;
        v.titled.clearRetainingCapacity();
        v.titled.appendSlice(v.of.a, now) catch return;
        v.title = v.titled.items;
        v.page.rename(v.name, v.title);
    }

    /// Changes with everything `build` shows.
    fn hash(v: *View) u64 {
        const g = v.of.given;
        const h = v.of.handles;
        var out: std.hash.Wyhash = .init(0);
        Strip.hash(v.flight, &out);
        std.hash.autoHash(&out, .{ v.of.marks.isSelecting(), h.up.load(.acquire), h.mode.load(.acquire), h.alignment.load(.acquire), h.pivot.load(.acquire), h.snaps.load(.acquire), g.changes(g.ctx), v.canAdd(), v.of.api.cameras().canShow() });
        const view = v.of.api.scene().view();
        if (view.table == null) return out.final();
        defer view.drop();
        out.update(std.mem.sliceAsBytes(view.having(W.Camera)));
        return out.final();
    }

    pub fn build(v: *View, both: Ui.View, _: Ui.View) void {
        _ = v.said.reset(.retain_capacity);
        const a = v.said.allocator();
        const x = v.of;
        const g = x.given;
        // So the corners' contents don't cover the camera's line
        const ui = both.with(.{ .key = .from("picture"), .spacing = 0 }).column();
        ui.canvas(0, .init(v, draw));
        const corner = ui.with(.{ .key = .from("tools"), .spacing = 6 }).over(.topLeft).row().with(.{ .key = .from("buttons"), .spacing = 2 }).column();
        corner.with(.{ .key = .from("pick"), .icon = .from("crosshair"), .on = x.marks.isSelecting(), .marked = true, .tip = .from("Click something in the picture or the game to select it. [[key:Ctrl]] adds or removes. [[key:Escape]] stops. Turn off to select bones") }).button("", .init(x, pick));
        const is_up = x.handles.up.load(.acquire);
        if (is_up) g.buttons(g.ctx, x.handles, a, corner);
        const top = ui.with(.{ .key = .from("seen") }).over(.topRight).row();
        v.pickers(top);
        top.with(.{ .key = .from("fps") }).live(1, .init(v, rate));
        v.live.drawings(top.with(.{ .key = .from("shown"), .icon = .from("eye"), .tip = .from("What to draw in the picture") }).menu("Shown"));
        if (is_up) gizmo.axisButtons(x.handles, ui.with(.{ .key = .from("axes") }).over(.bottomLeft).row());
        const line = both.with(.{ .key = .from("camera"), .padding = 6, .spacing = 8 }).flow();
        Strip.build(v.flight, a, line, g.face(g.ctx));
        if (g.commands) |commands| commands(g.ctx, v.flight, line);
    }

    /// Which camera it shows. The game's own is there as "Game".
    fn pickers(v: *View, ui: Ui.View) void {
        if (!v.of.api.cameras().canShow()) return;
        const choice = ui.with(.{ .key = .from("camera"), .width = 160, .tip = .from("The camera to look through and move") });
        v.live.cameras(choice, if (v.canAdd()) .init(v, add) else .none);
        ui.with(.{ .key = .from("open"), .icon = .from("picture-in-picture-2"), .tip = .from("Open another view. Drag its tab off for its own window") }).button("", .init(v, another));
    }

    fn canAdd(v: *const View) bool {
        const g = v.of.given;
        return (g.can_add orelse return false)(g.ctx);
    }

    fn add(v: *View) void {
        const g = v.of.given;
        if (g.add) |f| f(g.ctx, v.flight);
    }

    /// Of the same camera, to pick another in.
    fn another(v: *View) void {
        const g = v.of.given;
        v.of.openNew(g.toolOf(g.ctx), v.flight.control.camera());
    }

    /// The game's, which is how often the picture's new.
    fn rate(v: *View, ui: Ui.View) void {
        var text: [32]u8 = undefined;
        ui.with(.{ .tone = .success, .size = .small }).text(std.fmt.bufPrint(&text, "Live {d:.0} fps", .{v.of.api.time().frames().stats().fps}) catch "Live");
    }

    fn draw(v: *View, d: Ui.Draw, room: Vec2f) void {
        const shown = v.live.fit(d, room) orelse return;
        const x = v.of;
        var mouse = shown.mouse;
        x.marks.ctrl.store(mouse.ctrl, .release);
        if (x.marks.picking.load(.acquire) and d.pressed(lib_view.keys.fixed("Escape").slice())) x.marks.setPicking(false);
        // The same keys fly
        if (!x.api.windows().mouse().buttons.right) x.given.pressed(x.given.ctx, v.flight, d);
        // It goes through what's under the mouse first
        if (mouse.wheel != 0 and v.flight.control.flying() == null and x.marks.step(mouse.wheel)) mouse.wheel = 0;
        v.live.fly(mouse);
    }

    pub fn drop(v: *View) void {
        const x = v.of;
        if (std.mem.findScalar(*View, x.all.items, v)) |i| _ = x.all.orderedRemove(i);
        x.marks.leave(v.live, if (x.all.items.len > 0) x.all.items[0].live else .none);
        v.live.drop();
        if (v.flight == &x.flights.first) v.flight.choose(null) else x.flights.remove(v.flight);
        v.page.drop();
        v.said.deinit();
        v.titled.deinit(x.a);
        x.a.free(v.name);
        x.a.destroy(v);
    }
};

fn pick(x: *Views) void {
    x.marks.setPicking(!x.marks.isSelecting());
}
