//! `Wraith.Scene` for one plugin, with its components and queries.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const Pool = @import("lib_memory").Pool;
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig").ByType;
const Game = @import("../game/Game.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Things = @import("../Things.zig");
const Component = @import("Component.zig");
const list = @import("../collections/list.zig");
const Applier = @import("Applier.zig");
const Lacking = @import("Lacking.zig");
const IkSolvers = @import("IkSolvers.zig");
const Mapping = @import("Mapping.zig");
const Objects = @import("Objects.zig");
const Locating = @import("../Locating.zig");
const Drawn = @import("Drawn.zig");
const PluginHistory = @import("../history/PluginHistory.zig");
const Usage = @import("../Usage.zig");
const PluginPhases = @import("../graphics/PluginPhases.zig").PluginPhases;
const Selection = @import("Selection.zig");
const Rows = @import("Rows.zig");
const Applying = @import("Applying.zig");
const Overriding = @import("Overriding.zig");
const Reader = @import("Reader.zig");
const ReadIn = @import("ReadIn.zig");
const Drive = @import("Drive.zig");
const EntityData = @import("EntityData.zig");
const Scene = @import("Scene.zig");
const Space = @import("Space.zig");
const Spots = @import("Spots.zig");
const placing = @import("placing.zig");
const Stored = @import("Stored.zig");
const Made = @import("Made.zig");
const Making = @import("Making.zig");
const Watcher = @import("Watcher.zig");
const Types = @import("../types/Types.zig");
const Problem = @import("../game/Names.zig").Problem;
const Unit = lang.Unit;
const Mat4d = @import("lib_math").Mat4d;
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Vec3d = @import("lib_math").Vec3d;

const PluginScene = @This();

const Error = W.SceneError.Error;
const Failure = @import("../ByType.zig").Error;
const failed = @import("../ByType.zig").failed;
const typeIn = @import("../ByType.zig").typeIn;

scene: *Scene,
things: *Things,

game: *Game,

/// Null in tests without one.
locating: ?*Locating = null,

mappings: []const Mapping = &.{},

/// Under the scene's lock.
finders: std.ArrayList(*Objects.Finder) = .empty,

checked: ?PluginSkry.Checked.Seen = null,

/// Holds the declarations and the handles' data.
arena: std.heap.ArenaAllocator,

declared: []const Component = &.{},

/// Has the changes not in an undo step yet.
history: *PluginHistory,

handles: ByType(PluginScene, Handle) = .{},
objects_: ByType(PluginScene, Objects) = .{},
queries: ByType(PluginScene, Query) = .{},
ik_solvers: ByType(PluginScene, IkSolvers.Handle) = .{},

types: ?*Types = null,

/// Made by `make`. Kept until `deinit`, as readers can outlast a drop.
made: std.ArrayList(*MadeType) = .empty,

made_lock: os.sync.Mutex = .{},

views: Pool(View),
drawn: Pool(Drawn),
selected: Selection.Given,

/// Stands for any type, as they share one table.
pub const Components = W.Components(Skry.AnyValue);

/// The type of argument `i` of function `name`.
pub fn Taken(comptime name: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(Components, name))).@"fn".param_types[i + 1].?;
}

pub const Apply = Taken("apply", 0);

pub const Read = Taken("map", 0);

const Map = W.ComponentMap(Skry.AnyValue);

pub const Write = @typeInfo(@typeInfo(@FieldType(Map.Table, "apply")).pointer.child).@"fn".param_types[3].?;

pub const Handle = struct {
    of: *PluginScene,
    kind: *Scene.Kind,
    component: Component,

    /// Which of its plugin's objects give it.
    sources: []const Objects.Source,

    /// Its default value, or empty if it has lists.
    default: []const u8,

    pub fn make(p: *PluginScene, T: Skry.TypeId, why: *[]const u8) Failure!Handle {
        const seen, const t = try typeIn(p.checked, T, why);
        const component = try Component.of(p.arena.allocator(), .{ .unit = seen.unit, .variant = seen.variant, .checked = seen.checked, .bridges = p.scene.bridges }, t) orelse return failed(why, "not a Component");
        if (!component.canBe()) return failed(why, "it contains a pointer, function or object, which breaks when the plugin unloads");
        if (component.wrongName()) |name| return failed(why, try std.fmt.allocPrint(p.arena.allocator(), "it needs {s}, which isn't a component", .{name}));
        const a = p.arena.allocator();
        const sources = try Objects.sourcesOf(a, p, seen.unit.resolved(t).decl);
        const default = if (sources.len > 0 and component.lists.len == 0) try component.start(a) else null;
        return .{ .of = p, .kind = try p.scene.kindNamed(component.name), .component = component, .sources = sources, .default = if (default) |x| x.ptr[0..@intCast(x.size())] else &.{} };
    }

    const table: Components.Table = .{
        .read = tableRead,
        .changes = tableChanges,
        .set = tableSet,
        .remove = tableRemove,
        .drive = tableDrive,
        .undriven = tableUndriven,
        .drivers = tableDrivers,
        .unedited = tableUnedited,
        .hold = tableHold,
        .held = tableHeld,
        .letGo = tableLetGo,
        .apply = tableApply,
        .applied = tableApplied,
        .canSet = tableCanSet,
        .map = tableMap,
        .add = tableAdd,
        .give = tableGive,
        .reread = tableReread,
        .show = tableShow,
        .addPart = tableAddPart,
        .raw = tableRaw,
        .unneeded = tableUnneeded,
        .lacks = tableLacks,
        .maker = tableMaker,
        .hide = tableHide,
    };

    fn given(self: ?*anyopaque) *Handle {
        return @ptrCast(@alignCast(self));
    }

    fn tableRead(self: ?*anyopaque, v: W.SceneView, entity: W.EntityId) callconv(.c) ?*const Skry.AnyValue {
        return @ptrCast(given(self).read(View.given(v), entity));
    }

    fn tableChanges(self: ?*anyopaque, v: W.SceneView, entity: W.EntityId) callconv(.c) u64 {
        return if (View.given(v) != null) given(self).generation(entity) else 0;
    }

    fn tableSet(self: ?*anyopaque, entity: W.EntityId, value: *const Skry.AnyValue) callconv(.c) W.SceneError {
        const h = given(self);
        return .from(h.of.said(entity, h.component.name, "", h.set(entity, value)));
    }

    fn tableRemove(self: ?*anyopaque, entity: W.EntityId) callconv(.c) W.SceneError {
        const h = given(self);
        return .from(h.of.said(entity, h.component.name, "", h.remove(entity)));
    }

    fn tableDrive(self: ?*anyopaque, entity: W.EntityId, title: skry.String) callconv(.c) W.Drive(Skry.AnyValue) {
        const h = given(self);
        const d = Drive.create(h, entity, title.slice()) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to drive {s}", .{h.component.name});
            return .none;
        };
        return .{ .self = d, .table = &drives };
    }

    fn tableUndriven(self: ?*anyopaque, entity: W.EntityId, out: *Skry.AnyValue) callconv(.c) bool {
        const h = given(self);
        return h.undriven(entity, @ptrCast(out)) catch {
            h.of.say("out of memory to read {s}", .{h.component.name});
            return false;
        };
    }

    fn tableUnedited(self: ?*anyopaque, v: W.SceneView, entity: W.EntityId, out: *Skry.AnyValue) callconv(.c) bool {
        const h = given(self);
        return h.unedited(View.given(v), entity, @ptrCast(out)) catch {
            h.of.say("out of memory to read {s}", .{h.component.name});
            return false;
        };
    }

    fn tableDrivers(self: ?*anyopaque, entity: W.EntityId) callconv(.c) skry.ConstSlice(W.Driver) {
        const h = given(self);
        const s = h.of.scene;
        const a = Answers.fresh() catch return .empty;
        s.lock.lock();
        defer s.lock.unlock();
        return .from(s.driversOf(a, h.kind, entity) catch {
            h.of.say("out of memory to list what drives {s}", .{h.component.name});
            return .empty;
        });
    }

    fn tableHold(self: ?*anyopaque, entity: W.EntityId, held: skry.Opt(W.Held)) callconv(.c) W.SceneError {
        const h = given(self);
        return .from(h.of.said(entity, h.component.name, "", h.hold(entity, held.get())));
    }

    fn tableHeld(self: ?*anyopaque, entity: W.EntityId) callconv(.c) skry.Opt(W.Held) {
        const h = given(self);
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        if (!h.kind.edits.contains(entity)) return .none;
        return .from(h.kind.held.get(entity) orelse .once);
    }

    fn tableLetGo(self: ?*anyopaque, entity: W.EntityId) callconv(.c) W.SceneError {
        const h = given(self);
        const c = &h.component;
        return .from(h.of.said(entity, c.name, "", h.of.scene.letGoOf(h.kind, c, entity, &h.of.history.pending)));
    }

    const drives: W.Drive(Skry.AnyValue).Table = .{ .Owned = .{ .drop = dropDrive }, .set = setDrive };

    fn dropDrive(self: ?*anyopaque) callconv(.c) void {
        driveOf(self).drop();
    }

    fn setDrive(self: ?*anyopaque, to: ?*const Skry.AnyValue) callconv(.c) void {
        const d = driveOf(self);
        d.set(to) catch |err| d.handle.of.say("can't drive {s}: {s}", .{ d.handle.component.name, if (err == error.OutOfMemory) "out of memory" else "not a Component" });
    }

    fn driveOf(self: ?*anyopaque) *Drive {
        return @ptrCast(@alignCast(self));
    }

    fn tableApply(self: ?*anyopaque, work: Apply) callconv(.c) Skry.Owned {
        return given(self).apply(work);
    }

    fn tableApplied(self: ?*anyopaque) callconv(.c) W.Applied {
        return given(self).applied();
    }

    fn tableUnneeded(self: ?*anyopaque) callconv(.c) Skry.Owned {
        const h = given(self);
        return Applier.unneeded(h) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to say {s} isn't needed", .{h.component.name});
            return .none;
        };
    }

    fn tableLacks(self: ?*anyopaque, fields: skry.ConstSlice(skry.String)) callconv(.c) Skry.Owned {
        const h = given(self);
        return Lacking.create(h, fields.slice()) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to say what {s} lacks", .{h.component.name});
            return .none;
        };
    }

    fn tableMaker(self: ?*anyopaque, P: Skry.TypeId, when: W.When, make_: Making.Maker.Make, free: Making.Maker.Free, describe: Making.Maker.Describe, change: Making.Maker.Change) callconv(.c) Skry.Owned {
        const h = given(self);
        return h.makeBy(P, when, make_, free, describe, change) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to make {s}", .{h.component.name});
            make_.drop();
            free.drop();
            describe.drop();
            change.drop();
            return .none;
        };
    }

    fn makeBy(h: *Handle, P: Skry.TypeId, when: W.When, make_: Making.Maker.Make, free: Making.Maker.Free, describe: Making.Maker.Describe, change: Making.Maker.Change) error{ OutOfMemory, Closing, Failed }!Skry.Owned {
        if (!h.component.is_made_from) {
            h.of.say("can't make {s}, it isn't state with MadeFrom", .{h.component.name});
            return error.Failed;
        }
        const at_ = pointOf(h.of.things, P, when) orelse return error.Failed;
        if (at_.phase.pipeline.is_pooled) {
            h.of.say("{s} can't be made in {s}, as its Pipeline has fields, so each round is only for them", .{ h.component.name, P.name.slice() });
            return error.Failed;
        }
        return Making.Maker.create(h, at_.phase, at_.when, make_, free, describe, change);
    }

    fn tableShow(self: ?*anyopaque, ui: Ui.View, entities: skry.ConstSlice(W.EntityId), changed: Drawn.Changed) callconv(.c) void {
        const h = given(self);
        h.of.showNamed(ui, entities.slice(), h.component.name, changed);
    }

    fn tableHide(self: ?*anyopaque) callconv(.c) Skry.Owned {
        const h = given(self);
        return Lacking.create(h, null) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to hide {s}", .{h.component.name});
            return .none;
        };
    }

    fn tableCanSet(self: ?*anyopaque, entity: W.EntityId) callconv(.c) bool {
        return given(self).of.scene.canSet(given(self).kind, entity);
    }

    fn tableMap(self: ?*anyopaque, read_: Read) callconv(.c) Map {
        return given(self).map(read_);
    }

    const maps: Map.Table = .{ .Owned = .{ .drop = dropMap }, .apply = applyMap, .rollback = rollbackMap, .add = addMap };

    fn mapOf(self: ?*anyopaque) *Reader {
        return @ptrCast(@alignCast(self));
    }

    fn dropMap(self: ?*anyopaque) callconv(.c) void {
        mapOf(self).drop();
    }

    fn applyMap(self: ?*anyopaque, P: Skry.TypeId, when: W.When, work: Write) callconv(.c) W.SceneError {
        return .from(told(mapOf(self), .apply, P, when, work));
    }

    fn rollbackMap(self: ?*anyopaque, P: Skry.TypeId, when: W.When, work: Write) callconv(.c) W.SceneError {
        return .from(told(mapOf(self), .rollback, P, when, work));
    }

    fn addMap(self: ?*anyopaque, entity: W.EntityId, options: W.AddOptions) callconv(.c) W.SceneError {
        return .from(mapOf(self).handle.addTo(mapOf(self), entity, options));
    }

    fn told(x: *Reader, how: @typeInfo(@TypeOf(Reader.tell)).@"fn".param_types[1].?, P: Skry.TypeId, when: W.When, work: Write) Error!void {
        const h = x.handle;
        const runtime = h.of.things.tasks.runtime;
        errdefer work.drop();
        if (h.component.lists.len > 0 and !h.of.scene.isOverridden(h.kind)) return rt.explain(runtime, error.ReadOnly, "{s} has Lists, which are read only", .{h.component.name});
        const point = pointOf(h.of.things, P, when) orelse return rt.explain(runtime, error.Failed, "{s} isn't a phase", .{P.name.slice()});
        x.tell(how, point, work) catch |err| return switch (err) {
            error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
            error.Late => rt.explain(runtime, error.Failed, "it has entities already, so say it before the first add", .{}),
            error.Said => rt.explain(runtime, error.Failed, "it's been said already", .{}),
            error.Unapplied => rt.explain(runtime, error.Failed, "say where it's applied first", .{}),
        };
    }

    fn tableAdd(self: ?*anyopaque, entity: W.EntityId, options: W.AddOptions) callconv(.c) W.SceneError {
        return .from(given(self).add(entity, options));
    }

    fn tableReread(self: ?*anyopaque, entity: W.EntityId) callconv(.c) void {
        given(self).reread(entity);
    }

    fn tableAddPart(self: ?*anyopaque, entity: W.EntityId, handle: W.GameHandle) callconv(.c) W.PartId {
        return given(self).addPart(entity, handle);
    }

    fn tableRaw(self: ?*anyopaque, entity: W.EntityId, out: *Skry.AnyValue) callconv(.c) bool {
        const h = given(self);
        return h.raw(entity, @ptrCast(out)) catch {
            h.of.say("out of memory to read {s}", .{h.component.name});
            return false;
        };
    }

    fn tableGive(self: ?*anyopaque, entity: W.EntityId, value: *const Skry.AnyValue) callconv(.c) W.SceneError {
        return .from(given(self).giveTo(entity, value));
    }

    /// `value` as the plugin's own type.
    pub fn at(h: *const Handle, value: *const anyopaque) dyn.Value {
        const c = &h.component;
        return .at(c.unit, c.variant, c.type, @constCast(value));
    }

    /// Reads it from `v`, as the plugin's type.
    fn read(h: *Handle, in: ?*View, entity: W.EntityId) ?*const anyopaque {
        const v = in orelse return null;
        if (h.kind.unread.load(.acquire) != 0) {
            const scene = h.of.scene;
            scene.lock.lock();
            defer scene.lock.unlock();
            scene.asks(h.kind, entity);
        }
        const x = if (h.component.kind == .live) (h.kind.live.read(entity) orelse return null).value else (h.kind.values.read(entity) orelse return null).stored.value;
        const c = &h.component;
        if (x.unit == c.unit and x.type == c.type and x.variant == c.variant) return x.ptr;
        v.lock.lock();
        defer v.lock.unlock();
        return ((Stored.converted(v.arena.allocator(), x, c) catch return null) orelse return null).ptr;
    }

    fn generation(h: *Handle, entity: W.EntityId) u64 {
        if (h.component.kind == .live) return if (h.kind.live.read(entity)) |e| e.generation else 0;
        return if (h.kind.values.read(entity)) |e| e.generation else 0;
    }

    /// Text and lists go in this task's answers. False if there's no value.
    fn get(h: *Handle, entity: W.EntityId, to: [*]u8) error{OutOfMemory}!bool {
        const scene = h.of.scene;
        const s = blk: {
            scene.lock.lock();
            defer scene.lock.unlock();
            scene.asks(h.kind, entity);
            const s = h.kind.values.get(entity) orelse return false;
            s.ref();
            break :blk s;
        };
        defer s.unref();
        try h.give(try s.as(try Answers.fresh(), &h.component) orelse return false, to);
        return true;
    }

    /// Like `get`, but ignores drives.
    fn undriven(h: *Handle, entity: W.EntityId, to: [*]u8) error{OutOfMemory}!bool {
        const scene = h.of.scene;
        if (h.component.kind != .state) {
            const room = try scene.scratch.take();
            defer scene.scratch.give(room);
            const epoch = try scene.open();
            defer scene.close(epoch);
            scene.lock.lock();
            defer scene.lock.unlock();
            try h.give(try Scene.gamesSet(room.arena.allocator(), h.kind, &h.component, entity) orelse return false, to);
            return true;
        }
        const s = blk: {
            scene.lock.lock();
            defer scene.lock.unlock();
            const s = h.kind.wasSet(entity) orelse return false;
            s.ref();
            break :blk s;
        };
        defer s.unref();
        try h.give(try s.as(try Answers.fresh(), &h.component) orelse return false, to);
        return true;
    }

    /// Like `read`, without its edits.
    fn unedited(h: *Handle, in: ?*View, entity: W.EntityId, to: [*]u8) error{OutOfMemory}!bool {
        const c = &h.component;
        if (c.kind == .state or c.lists.len > 0) return false;
        const now = h.at(h.read(in, entity) orelse return false);
        const scene = h.of.scene;
        const room = try scene.scratch.take();
        defer scene.scratch.give(room);
        scene.lock.lock();
        defer scene.lock.unlock();
        try h.give(try Scene.startOf(room.arena.allocator(), h.kind, c, entity, now) orelse return false, to);
        return true;
    }

    /// Copies `x` to `to`, with text and lists in this task's answers.
    pub fn give(h: *const Handle, x: dyn.Value, to: [*]u8) error{OutOfMemory}!void {
        const n: usize = @intCast(x.size());
        if (h.component.is_plain) {
            @memcpy(to[0..n], x.ptr[0..n]);
            return;
        }
        const lists = h.component.lists;
        if (lists.len > 0) {
            // Everything else is plain
            @memcpy(to[0..n], x.ptr[0..n]);
            return list.copy(try Answers.fresh(), lists, to);
        }
        const copied = dyn.copy.copy(try Answers.fresh(), x, .{}) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else unreachable;
        @memcpy(to[0..n], copied.value.ptr[0..n]);
    }

    fn raw(h: *Handle, entity: W.EntityId, to: [*]u8) error{OutOfMemory}!bool {
        if (h.component.kind == .state) return h.get(entity, to);
        var i: usize = 0;
        while (h.of.scene.nextOf(h.kind, entity, false, &i)) |x| {
            defer Scene.letGo(x);
            if (try x.readOne(entity, h, to)) return true;
        }
        return false;
    }

    fn set(h: *Handle, entity: W.EntityId, value: *const anyopaque) Scene.Error!void {
        const c = &h.component;
        if (c.kind != .state) return h.of.scene.setGames(h.kind, c, entity, h.at(value), &h.of.history.pending);
        const s = try Stored.create(h.of.scene.a, c, h.at(value));
        defer s.unref();
        try h.of.scene.set(h.kind, entity, s, &h.of.history.pending);
        return h.of.scene.startWith(h.kind, entity, s, h.of.things);
    }

    fn remove(h: *Handle, entity: W.EntityId) Scene.Error!void {
        if (h.component.kind != .state) return h.detach(entity);
        return h.of.scene.set(h.kind, entity, null, &h.of.history.pending);
    }

    fn apply(h: *Handle, f: Apply) Skry.Owned {
        return Applier.create(h, f) catch |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to apply {s}", .{h.component.name});
            f.drop();
            return .none;
        };
    }

    fn hold(h: *Handle, entity: W.EntityId, held: ?W.Held) Scene.Error!void {
        const s = h.of.scene;
        if (h.component.kind == .state) return error.ReadOnly;
        s.lock.lock();
        defer s.lock.unlock();
        if (!s.tree.has(entity)) return error.NotFound;
        try s.holdFromNow(h.kind, &h.component, entity, held, &h.of.history.pending);
    }

    fn map(h: *Handle, read_: Read) Map {
        const c = &h.component;
        if (c.kind == .state) h.of.say("can't map {s}, it's state, so set it instead", .{c.name}) else if (c.kind == .live and !c.can_be_live) h.of.say("can't map {s}, live components can't have text or slices", .{c.name}) else if (Reader.map(h, read_)) |made| return .{ .self = made, .table = &maps } else |err| {
            if (err == error.OutOfMemory) h.of.say("out of memory to map {s}", .{c.name});
        }
        read_.drop();
        return .none;
    }

    fn add(h: *Handle, entity: W.EntityId, options: W.AddOptions) Error!void {
        const c = &h.component;
        const x = h.byDefault(false) orelse made: {
            if (c.at != null and c.kind != .state and c.is_plain) Reader.there(h) catch |err| return h.of.explained(entity, c.name, "", if (err == error.OutOfMemory) error.OutOfMemory else error.NotFound) else if (h.isFound()) Reader.fromObjects(h) catch |err| return h.of.explained(entity, c.name, "", if (err == error.OutOfMemory) error.OutOfMemory else error.NotFound);
            break :made h.byDefault(false) orelse h.byDefault(true) orelse return rt.explain(h.of.things.tasks.runtime, error.Failed, "{s} isn't mapped, has no At and no object that maps it, so it can't be read", .{c.name});
        };
        return h.addTo(x, entity, options);
    }

    fn giveTo(h: *Handle, entity: W.EntityId, value: *const anyopaque) Error!void {
        const c = &h.component;
        const s = h.of.scene;
        if (c.kind == .state or c.lists.len > 0) return rt.explain(h.of.things.tasks.runtime, error.Failed, "{s} {s}", .{ c.name, if (c.kind == .state) "is state, so set it instead" else "has lists, so map it instead" });
        const to = h.kind.hold(c, h.at(value)) catch |err| return h.of.explained(entity, c.name, "", err);
        defer to.unref();
        const x = h.giver() orelse (Reader.giving(h) catch null) orelse return h.of.explained(entity, c.name, "", error.OutOfMemory);
        s.lock.lock();
        defer s.lock.unlock();
        if (!s.tree.has(entity)) return rt.explain(h.of.things.tasks.runtime, error.NotFound, "no entity {d}", .{@backingInt(entity)});
        x.attachAs(entity, to) catch return rt.explain(h.of.things.tasks.runtime, error.Failed, "out of memory", .{});
        for (s.readers.items) |y| if (y != x and y.handle == h) y.forget(entity);
    }

    /// The reader with the values it's given.
    fn giver(h: *const Handle) ?*Reader {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        return for (s.readers.items) |x| {
            if (x.handle == h and x.how == .given) break x;
        } else null;
    }

    /// Adds it through `x`, not its plugin's other readers.
    fn addTo(h: *Handle, x: *Reader, entity: W.EntityId, options: W.AddOptions) Error!void {
        const s = h.of.scene;
        const made: error{ OutOfMemory, NotFound }!void = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            if (!s.tree.has(entity) or std.mem.findScalar(*Reader, s.readers.items, x) == null) break :blk error.NotFound;
            x.attach(entity, options) catch |err| break :blk err;
            for (s.readers.items) |y| if (y != x and y.handle == h) y.forget(entity);
            break :blk s.addHeld(h.kind, entity, options.held);
        };
        made catch |err| return h.of.explained(entity, h.component.name, "", err);
    }

    /// The first `map` with a read, or the one from its `At` or `Maps`. A `map` that says where it's applied only counts with `any`.
    fn byDefault(h: *const Handle, any: bool) ?*Reader {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        var made: ?*Reader = null;
        for (s.readers.items) |x| if (x.handle == h) {
            if (x.how == .given) continue;
            if (!x.is_told) made = x else if (x.how.mapped.read != null and (any or x.by.span == null)) return x;
        }
        return made;
    }

    fn isFound(h: *const Handle) bool {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        return h.component.kind != .state and Objects.isFound(h.of, h.sources);
    }

    fn detach(h: *Handle, entity: W.EntityId) Scene.Error!void {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        if (!s.tree.has(entity)) return error.NotFound;
        for (s.readers.items) |x| if (x.handle == h and x.attached.contains(entity)) return x.forget(entity);
        return error.ReadOnly;
    }

    fn reread(h: *Handle, entity: W.EntityId) void {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        for (s.readers.items) |x| if (x.handle == h) x.want(entity);
    }

    fn addPart(h: *Handle, entity: W.EntityId, handle: W.GameHandle) W.PartId {
        const p = h.of;
        const none: W.PartId = @fromBackingInt(0);
        const id = p.scene.addPart(p.things, entity, h.kind, handle) catch {
            p.say("out of memory for another part of entity {d}", .{@backingInt(entity)});
            return none;
        };
        if (id == null) p.say("can't add a part to entity {d}, it doesn't exist", .{@backingInt(entity)});
        return id orelse none;
    }

    fn applied(h: *Handle) W.Applied {
        const s = h.of.scene;
        s.lock.lock();
        defer s.lock.unlock();
        return h.kind.applied();
    }
};

/// For types that can't be used.
const nothing: Components.Table = .{
    .read = Nothing.read,
    .changes = Nothing.changes,
    .set = Nothing.set,
    .remove = Nothing.remove,
    .drive = Nothing.drive,
    .undriven = Nothing.undriven,
    .drivers = Nothing.drivers,
    .unedited = Nothing.unedited,
    .hold = Nothing.hold,
    .held = Nothing.held,
    .letGo = Nothing.remove,
    .apply = Nothing.apply,
    .applied = Nothing.applied,
    .canSet = Nothing.canSet,
    .map = Nothing.map,
    .add = Nothing.add,
    .give = Nothing.set,
    .reread = Nothing.reread,
    .show = Nothing.show,
    .addPart = Nothing.addPart,
    .raw = Nothing.raw,
    .unneeded = Nothing.unneeded,
    .lacks = Nothing.lacks,
    .maker = Nothing.maker,
    .hide = Nothing.hide,
};

/// Its data pointer is the `PluginScene`.
const Nothing = struct {
    fn show(_: ?*anyopaque, _: Ui.View, _: skry.ConstSlice(W.EntityId), changed: Drawn.Changed) callconv(.c) void {
        changed.drop();
    }

    fn missing(self: ?*anyopaque) W.SceneError {
        const p: *PluginScene = @ptrCast(@alignCast(self));
        return .from(@as(Error!void, rt.explain(p.things.tasks.runtime, error.NotFound, "unknown component. Check the log", .{})));
    }

    fn read(_: ?*anyopaque, _: W.SceneView, _: W.EntityId) callconv(.c) ?*const Skry.AnyValue {
        return null;
    }

    fn changes(_: ?*anyopaque, _: W.SceneView, _: W.EntityId) callconv(.c) u64 {
        return 0;
    }

    fn set(self: ?*anyopaque, _: W.EntityId, _: *const Skry.AnyValue) callconv(.c) W.SceneError {
        return missing(self);
    }

    fn remove(self: ?*anyopaque, _: W.EntityId) callconv(.c) W.SceneError {
        return missing(self);
    }

    fn drive(_: ?*anyopaque, _: W.EntityId, _: skry.String) callconv(.c) W.Drive(Skry.AnyValue) {
        return .none;
    }

    fn undriven(_: ?*anyopaque, _: W.EntityId, _: *Skry.AnyValue) callconv(.c) bool {
        return false;
    }

    fn unedited(_: ?*anyopaque, _: W.SceneView, _: W.EntityId, _: *Skry.AnyValue) callconv(.c) bool {
        return false;
    }

    fn drivers(_: ?*anyopaque, _: W.EntityId) callconv(.c) skry.ConstSlice(W.Driver) {
        return .empty;
    }

    fn hold(self: ?*anyopaque, _: W.EntityId, _: skry.Opt(W.Held)) callconv(.c) W.SceneError {
        return missing(self);
    }

    fn held(_: ?*anyopaque, _: W.EntityId) callconv(.c) skry.Opt(W.Held) {
        return .none;
    }

    fn apply(_: ?*anyopaque, f: Apply) callconv(.c) Skry.Owned {
        f.drop();
        return .none;
    }

    fn applied(_: ?*anyopaque) callconv(.c) W.Applied {
        return .no;
    }

    fn unneeded(_: ?*anyopaque) callconv(.c) Skry.Owned {
        return .none;
    }

    fn lacks(_: ?*anyopaque, _: skry.ConstSlice(skry.String)) callconv(.c) Skry.Owned {
        return .none;
    }

    fn maker(_: ?*anyopaque, _: Skry.TypeId, _: W.When, make_: Making.Maker.Make, free: Making.Maker.Free, describe: Making.Maker.Describe, change: Making.Maker.Change) callconv(.c) Skry.Owned {
        make_.drop();
        free.drop();
        describe.drop();
        change.drop();
        return .none;
    }

    fn hide(_: ?*anyopaque) callconv(.c) Skry.Owned {
        return .none;
    }

    fn canSet(_: ?*anyopaque, _: W.EntityId) callconv(.c) bool {
        return false;
    }

    fn map(_: ?*anyopaque, r: Read) callconv(.c) Map {
        r.drop();
        return .none;
    }

    fn add(self: ?*anyopaque, _: W.EntityId, _: W.AddOptions) callconv(.c) W.SceneError {
        return missing(self);
    }

    fn reread(_: ?*anyopaque, _: W.EntityId) callconv(.c) void {}

    fn addPart(_: ?*anyopaque, _: W.EntityId, _: W.GameHandle) callconv(.c) W.PartId {
        return @fromBackingInt(0);
    }

    fn raw(_: ?*anyopaque, _: W.EntityId, _: *Skry.AnyValue) callconv(.c) bool {
        return false;
    }
};

pub const Query = struct {
    of: *PluginScene,
    shape: Rows.Shape,

    pub fn make(p: *PluginScene, T: Skry.TypeId, why: *[]const u8) Failure!Query {
        const seen, const t = try typeIn(p.checked, T, why);
        return .{ .of = p, .shape = try Rows.Shape.of(p.arena.allocator(), p.scene, .{ .unit = seen.unit, .variant = seen.variant, .checked = seen.checked, .bridges = p.scene.bridges }, t, why) };
    }

    const table: W.Query(Skry.AnyValue).Table = .{ .open = open };
    const none: W.Query(Skry.AnyValue).Table = .{ .open = openNone };
    const rows: W.Rows(Skry.AnyValue).Table = .{ .Owned = .{ .drop = drop }, .all = all, .changes = changes };

    fn open(self: ?*anyopaque, rate: W.Rate) callconv(.c) W.Rows(Skry.AnyValue) {
        const q: *Query = @ptrCast(@alignCast(self));
        const x = Rows.create(q.of.scene, q.of.things, &q.shape, rate) catch |err| {
            if (err == error.OutOfMemory) q.of.say("out of memory to query the scene", .{});
            return .none;
        };
        return .{ .self = x, .table = &rows };
    }

    fn openNone(_: ?*anyopaque, _: W.Rate) callconv(.c) W.Rows(Skry.AnyValue) {
        return .none;
    }

    fn drop(self: ?*anyopaque) callconv(.c) void {
        rowsOf(self).drop();
    }

    fn all(self: ?*anyopaque) callconv(.c) skry.ConstSlice(Skry.AnyValue) {
        const x = rowsOf(self);
        const bytes = x.all();
        return .{ .ptr = @ptrCast(bytes.ptr), .len = bytes.len / x.shape.size };
    }

    fn changes(self: ?*anyopaque) callconv(.c) u32 {
        return rowsOf(self).changed();
    }

    fn rowsOf(self: ?*anyopaque) *Rows {
        return @ptrCast(@alignCast(self));
    }
};

/// Registers the components declared in `checked`. Freed by `deinit`, even on failure.
pub fn see(p: *PluginScene, checked: ?PluginSkry.Checked.Seen) error{OutOfMemory}!void {
    p.checked = checked;
    const x = checked orelse return;
    try p.scene.bridges.structs.add(x.unit, x.variant, x.checked);
    var problems: std.ArrayList([]const u8) = .empty;
    p.mappings = try Mapping.all(p.arena.allocator(), x, &problems);
    for (problems.items) |why| p.say("{s}", .{why});
    const all = try Scene.componentsIn(p.arena.allocator(), .{ .unit = x.unit, .variant = x.variant, .checked = x.checked, .bridges = p.scene.bridges }, false);
    for (all, 1..) |*c, n| {
        try p.scene.declare(c);
        p.declared = all[0..n];
    }
}

/// Call once none of its plugin's code runs, before it unloads.
pub fn deinit(p: *PluginScene) void {
    const a = p.scene.a;
    p.scene.leave(p.things);
    p.queries.deinit(a);
    for (p.declared) |*c| p.scene.undeclare(c);
    for (p.made.items) |m| m.destroy();
    p.made.deinit(a);
    p.views.deinit();
    p.drawn.deinit();
    p.handles.deinit(a);
    p.objects_.deinit(a);
    p.ik_solvers.deinit(a);
    p.finders.deinit(a);
    p.arena.deinit();
}

pub fn say(p: *PluginScene, comptime fmt: []const u8, args: anytype) void {
    p.scene.log.print(.err, p.things.id, fmt, args);
}

pub fn components(p: *PluginScene, T: Skry.TypeId) Components {
    return if (p.handles.get(p.scene.a, p, T)) |h| .{ .self = h, .table = &Handle.table } else .{ .self = p, .table = &nothing };
}

/// Null, and logged, if `T` isn't a component.
pub fn nameOf(p: *PluginScene, T: Skry.TypeId) ?[]const u8 {
    return (p.handles.get(p.scene.a, p, T) orelse return null).component.name;
}

pub fn objects(p: *PluginScene, T: Skry.TypeId) W.Objects(Skry.AnyValue) {
    return if (p.objects_.get(p.scene.a, p, T)) |o| .{ .self = o, .table = &Objects.table } else .{ .self = p, .table = &Objects.none };
}

pub fn entityData(p: *PluginScene, T: Skry.TypeId) W.EntityData(Skry.AnyValue) {
    var why: []const u8 = "out of memory";
    const x = EntityData.create(p, T, &why) catch |err| {
        if (err != error.Closing) p.say("can't have data of {s}: {s}", .{ T.name.slice(), why });
        return .none;
    };
    return x.given();
}

pub fn query(p: *PluginScene, T: Skry.TypeId) W.Query(Skry.AnyValue) {
    return if (p.queries.get(p.scene.a, p, T)) |q| .{ .self = q, .table = &Query.table } else .{ .self = p, .table = &Query.none };
}

/// A plugin's view of the scene. Everything read through it lasts until it's dropped.
pub const View = struct {
    of: *PluginScene,

    epoch: u64,

    /// What `changes` returns.
    version: u64,

    /// Memory for converted values and other results, until dropped.
    arena: std.heap.ArenaAllocator,

    lock: os.sync.Mutex = .{},

    fn given(v: W.SceneView) ?*View {
        return @ptrCast(@alignCast(v.self));
    }

    pub fn drop(v: *View) void {
        const p = v.of;
        p.scene.closeFor(v.epoch, p.things.id);
        p.views.give(v);
    }

    pub fn changes(v: *View) u64 {
        return v.version;
    }

    pub fn entities(v: *View) skry.ConstSlice(W.EntityInfo) {
        v.lock.lock();
        defer v.lock.unlock();
        return .from(v.of.scene.entities(v.arena.allocator()) catch return .empty);
    }

    pub fn kinds(v: *View) skry.ConstSlice(W.ComponentInfo) {
        v.lock.lock();
        defer v.lock.unlock();
        return .from(v.of.scene.toAdd(v.arena.allocator()) catch return .empty);
    }

    pub fn types(v: *View) skry.ConstSlice(W.ComponentType) {
        v.lock.lock();
        defer v.lock.unlock();
        return .from(v.of.scene.types(v.arena.allocator()) catch return .empty);
    }

    pub fn having(v: *View, T: Skry.TypeId) skry.ConstSlice(W.EntityId) {
        return .from(v.havingNamed(v.of.nameOf(T) orelse return .empty));
    }

    pub fn havingNamed(v: *View, component: []const u8) []const W.EntityId {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.having(v.arena.allocator(), component) catch return &.{};
    }

    pub fn listed(v: *View, options: W.ListOptions) []const W.ListedEntity {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.listedFor(v.arena.allocator(), options) catch return &.{};
    }

    pub fn canList(v: *View, entity: W.EntityId, options: W.ListOptions) bool {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.canList(v.arena.allocator(), entity, options) catch false;
    }

    pub fn has(v: *View, T: Skry.TypeId, entity: W.EntityId) bool {
        return v.hasNamed(entity, v.of.nameOf(T) orelse return false);
    }

    pub fn hasNamed(v: *View, entity: W.EntityId, component: []const u8) bool {
        return v.of.scene.hasNamed(entity, component);
    }

    pub fn edits(v: *View) []const W.EntityEdit {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.allEdits(v.arena.allocator()) catch return &.{};
    }

    pub fn hit(v: *View, T: Skry.TypeId, ray: W.Ray) skry.ConstSlice(W.EntityId) {
        return .from(v.hitNamed(ray, &.{.from(v.of.nameOf(T) orelse return .empty)}));
    }

    pub fn hitNamed(v: *View, ray: W.Ray, with: []const skry.String) []const W.EntityId {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.hit(v.arena.allocator(), ray, with) catch return &.{};
    }

    pub fn components(v: *View, entity: W.EntityId) W.SceneError.Error![]const W.ComponentInfo {
        v.lock.lock();
        defer v.lock.unlock();
        const all = v.of.scene.components(v.arena.allocator(), entity) catch |err| return v.of.explained(entity, "", "", err);
        return all;
    }

    pub fn children(v: *View, entity: W.EntityId) skry.ConstSlice(W.EntityId) {
        v.lock.lock();
        defer v.lock.unlock();
        return .from(v.of.scene.children(v.arena.allocator(), entity) catch return .empty);
    }

    pub fn exists(v: *View, entity: W.EntityId) bool {
        return v.of.scene.has(entity);
    }

    pub fn worldOf(v: *View, entity: W.EntityId) W.World {
        v.lock.lock();
        defer v.lock.unlock();
        return v.of.scene.worldOf(v.arena.allocator(), entity);
    }

    pub fn places(v: *View, entity: W.EntityId) []const W.PlaceInfo {
        return placing.listed(v.of, .from(v), v.arena.allocator(), &v.lock, entity) catch return &.{};
    }

    pub fn havingPlaces(v: *View) []const W.EntityId {
        v.lock.lock();
        defer v.lock.unlock();
        return placing.having(v.of.scene, v.arena.allocator()) catch return &.{};
    }

    pub fn ikSolverInfos(v: *View) []const W.IkSolverInfo {
        v.lock.lock();
        defer v.lock.unlock();
        return IkSolvers.infos(v.of.scene, v.arena.allocator()) catch &.{};
    }

    pub fn hiddenBones(v: *View, entity: W.EntityId) []const W.PartId {
        return v.of.scene.rigs.hiddenIn(v.of, .from(v), v.arena.allocator(), &v.lock, entity) catch &.{};
    }

    pub fn whereIs(v: *View, entity: W.EntityId, place: W.Place) ?W.Transform {
        return placing.whereIs(v.of, .from(v), entity, place);
    }

    pub fn toWraith(v: *View, entity: W.EntityId, place: W.Transform) W.Transform {
        return Space.toWraith(v.worldOf(entity), place);
    }

    pub fn fromWraith(v: *View, entity: W.EntityId, place: W.Transform) W.Transform {
        return Space.fromWraith(v.worldOf(entity), place);
    }
};

// `Wraith.Scene`

pub fn view(p: *PluginScene) W.SceneView {
    const epoch = p.scene.openFor(p.things.id) catch {
        p.say("out of memory to view the scene", .{});
        return .none;
    };
    const v = p.views.take() catch {
        p.scene.closeFor(epoch, p.things.id);
        p.say("out of memory to view the scene", .{});
        return .none;
    };
    v.* = .{ .of = p, .epoch = epoch, .version = p.scene.listed.load(.acquire), .arena = v.arena };
    return .from(v);
}

pub fn create(p: *PluginScene, T: Skry.TypeId, from: *const Skry.AnyValue, at: W.Transform) skry.Result(W.SceneError, W.EntityId) {
    const h = p.handles.get(p.scene.a, p, T) orelse return .from(@as(Error!W.EntityId, rt.explain(p.things.tasks.runtime, error.NotFound, "unknown component. Check the log", .{})));
    return .from(p.created(h.component.name, Making.createFrom(p.scene, h, from, at, &p.history.pending)));
}

pub fn createNamed(p: *PluginScene, component: []const u8, at: W.Transform) Error!W.EntityId {
    return p.created(component, Making.createNamed(p.scene, p.things, component, at, &p.history.pending));
}

pub fn duplicate(p: *PluginScene, entity: W.EntityId, at: W.Transform) Error!W.EntityId {
    return Making.duplicate(p.scene, p.things, entity, at, &p.history.pending) catch |err| {
        if (err == error.NotFound and p.scene.has(entity)) return rt.explain(p.things.tasks.runtime, error.NotFound, "nothing says what entity {d} is made from", .{@backingInt(entity)});
        return p.explained(entity, "", "", err);
    };
}

pub fn delete(p: *PluginScene, entity: W.EntityId) Error!void {
    Making.delete(p.scene, entity, &p.history.pending) catch |err| {
        if (err == error.Invalid) return rt.explain(p.things.tasks.runtime, error.Invalid, "entity {d} is the game's, and only one that was created can be deleted", .{@backingInt(entity)});
        return p.explained(entity, "", "", err);
    };
}

pub fn clear(p: *PluginScene) void {
    Making.clear(p.scene, p.history.history) catch p.say("out of memory to clear the scene", .{});
}

/// Explains its error.
fn created(p: *PluginScene, component: []const u8, result: Scene.Error!W.EntityId) Error!W.EntityId {
    const runtime = p.things.tasks.runtime;
    return result catch |err| switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.NotFound => rt.explain(runtime, error.NotFound, "no component {s}", .{component}),
        error.Invalid, error.ReadOnly => rt.explain(runtime, error.Invalid, "{s} isn't what an entity's made from, or its value is invalid", .{component}),
    };
}

pub fn addEntity(p: *PluginScene, handle: W.GameHandle) W.EntityId {
    return p.scene.addEntity(p.things, handle) catch p.noEntity();
}

pub fn removeEntity(p: *PluginScene, handle: W.GameHandle) void {
    p.scene.removeEntity(p.things, handle) catch p.say("out of memory to remove an entity", .{});
}

pub fn detachHandle(p: *PluginScene, P: Skry.TypeId, handle: W.GameHandle, rounds: u32) void {
    const phase = PluginPhases.phase(@ptrCast(p.things), P) orelse return;
    p.scene.detachHandle(handle, phase.pipeline, rounds) catch p.say("out of memory to detach an entity", .{});
}

pub fn attachHandle(p: *PluginScene, entity: W.EntityId, handle: W.GameHandle) W.SceneError.Error!void {
    p.scene.attachHandle(entity, handle) catch |err| return switch (err) {
        error.Taken => rt.explain(p.things.tasks.runtime, error.Failed, "another entity has that handle", .{}),
        error.OutOfMemory, error.NotFound => |x| p.explained(entity, "", "", x),
    };
}

pub fn fromHandle(p: *PluginScene, handle: W.GameHandle) W.EntityId {
    return p.scene.fromHandle(p.things, handle) catch p.noEntity();
}

pub fn find(p: *PluginScene, handle: W.GameHandle) skry.Opt(W.EntityId) {
    return .from(p.scene.find(handle) catch null);
}

pub fn lent(p: *PluginScene) W.Heap {
    const use = p.scene.detached.here() orelse return .none;
    return if (use.memory != null) Usage.heapBy(use) else .none;
}

pub fn fromId(p: *PluginScene, entity: W.EntityId) skry.Opt(W.GameHandle) {
    return .from(p.scene.fromId(Answers, entity) catch null);
}

pub fn part(p: *PluginScene, id: W.PartId) skry.Opt(W.PartInfo) {
    return .from(p.scene.partOf(Answers, id) catch null);
}

fn noEntity(p: *PluginScene) W.EntityId {
    p.say("out of memory for another entity", .{});
    return @fromBackingInt(0);
}

pub fn addNamed(p: *PluginScene, entity: W.EntityId, component: []const u8) W.SceneError {
    return .from(p.said(entity, component, "", p.scene.edit(entity, component, null, undefined, &p.history.pending)));
}

pub fn setNamed(p: *PluginScene, entity: W.EntityId, component: []const u8, field: []const u8, value: W.SettingValue) W.SceneError {
    return .from(p.said(entity, component, field, p.scene.edit(entity, component, field, value, &p.history.pending)));
}

pub fn removeNamed(p: *PluginScene, entity: W.EntityId, component: []const u8) W.SceneError {
    return .from(p.said(entity, component, "", p.scene.remove(entity, component, &p.history.pending)));
}

pub fn holdNamed(p: *PluginScene, entity: W.EntityId, component: []const u8, held: ?W.Held) W.SceneError {
    return .from(p.said(entity, component, "", p.scene.holdNamed(entity, component, held, &p.history.pending)));
}

pub fn letGoNamed(p: *PluginScene, entity: W.EntityId, component: []const u8) W.SceneError {
    return .from(p.said(entity, component, "", p.scene.letGoNamed(entity, component, &p.history.pending)));
}

pub fn selection(p: *PluginScene) W.Selection {
    return .from(&p.selected);
}

pub fn showNamed(p: *PluginScene, ui: Ui.View, entities: []const W.EntityId, component: []const u8, changed: Drawn.Changed) void {
    if (entities.len == 0) return changed.drop();
    Drawn.show(p, ui, entities, component, changed) catch p.say("out of memory to show {s}", .{component});
}

pub fn figures(p: *PluginScene) W.SceneFigures {
    const empty: W.SceneFigures = .{ .epoch = 0, .views = .empty, .kinds = .empty, .data = .empty };
    const a = Answers.fresh() catch return empty;
    return p.scene.figures(a) catch empty;
}

pub fn dataOf(p: *PluginScene, entity: W.EntityId) skry.ConstSlice(W.DataInfo) {
    return .from(p.sayDataOf(entity) catch return .empty);
}

fn sayDataOf(p: *PluginScene, entity: W.EntityId) error{OutOfMemory}![]const W.DataInfo {
    const a = try Answers.fresh();
    const all = try p.scene.dataOf(a, entity);
    defer for (all) |x| x.deinit();
    const out = try a.alloc(W.DataInfo, all.len);
    for (out, all) |*to, x| to.* = try x.say(a, p.game.names);
    return out;
}

pub fn pose(p: *PluginScene, entity: W.EntityId, bones: []Mat4d) bool {
    // This may run inside a reader, as it makes one of this task's answers
    const aside = Answers.setAside();
    defer Answers.restore(aside);
    return p.scene.pose(Answers.fresh() catch return false, entity, bones) catch false;
}

pub fn unpose(p: *PluginScene, entity: W.EntityId, model: Mat4d, bones: []Mat4d) void {
    Overriding.takeOff(p.scene, entity, model, bones);
}

pub fn played(p: *PluginScene, entity: W.EntityId, play: W.AnimationPlay) f64 {
    const aside = Answers.setAside();
    defer Answers.restore(aside);
    return p.scene.played(Answers.fresh() catch return play.at, entity, play) catch play.at;
}

pub fn weightOf(p: *PluginScene, entity: W.EntityId, play: W.AnimationPlay) f64 {
    return p.scene.weightOf(entity, play);
}

pub fn bakeIk(p: *PluginScene, entity: W.EntityId, tip: W.PartId) skry.Result(W.SceneError, skry.ConstSlice(W.BoneOverride)) {
    return .from(p.bakedIk(entity, tip));
}

fn bakedIk(p: *PluginScene, entity: W.EntityId, tip: W.PartId) W.SceneError.Error!skry.ConstSlice(W.BoneOverride) {
    return .from(p.scene.bakeIk(Answers.fresh() catch return error.Failed, entity, tip) catch |err| return switch (err) {
        error.OutOfMemory => error.Failed,
        error.NotFound => error.NotFound,
    });
}

pub fn ikSolvers(p: *PluginScene, T: Skry.TypeId) W.IkSolvers(Skry.AnyValue) {
    return IkSolvers.of(p, T);
}

pub fn drawnFrom(p: *PluginScene, camera: W.EntityId) W.EntityId {
    return p.scene.drawnFrom(camera);
}

pub fn aimOf(p: *PluginScene, entity: W.EntityId, place: W.Transform, distance: f64) W.Aim {
    return Space.aimOf(p.worldHere(entity), place, distance);
}

pub fn placeOf(p: *PluginScene, entity: W.EntityId, eye: Vec3d, target: Vec3d, up: ?Vec3d, roll: f64) W.Transform {
    return Space.placeOf(p.worldHere(entity), eye, target, up, roll);
}

/// Called each frame, so it doesn't allocate.
fn worldHere(p: *PluginScene, entity: W.EntityId) W.World {
    var bytes: [@sizeOf(W.World) * 4]u8 align(16) = undefined;
    var room: std.heap.FixedBufferAllocator = .init(&bytes);
    return p.scene.worldOf(room.allocator(), entity);
}

/// Null, and logged, if `P` isn't a phase.
fn pointOf(things: *Things, P: Skry.TypeId, when: W.When) ?Applying.Point {
    const phase = PluginPhases.phase(@ptrCast(things), P) orelse return null;
    if (phase.moment(when) == null) return null;
    return .{ .phase = phase, .when = when };
}

pub fn readIn(p: *PluginScene, P: Skry.TypeId, when: W.When) Skry.Owned {
    const at = pointOf(p.things, P, when) orelse return .none;
    if (at.phase.pipeline.is_pooled) {
        p.say("the scene can't be read in {s}, as its Pipeline has fields, so each round is only for them", .{P.name.slice()});
        return .none;
    }
    return ReadIn.create(p.things, p.scene, at) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to read the scene in {s}", .{P.name.slice()});
        return .none;
    };
}

pub fn newPlace(p: *PluginScene) W.Transform {
    return Spots.place(p);
}

pub fn newPlaceAsync(p: *PluginScene) Skry.Promise(W.Transform) {
    return Spots.placeLater(p);
}

pub fn freeSpot(p: *PluginScene, search: W.SpotSearch) ?Vec3d {
    return Spots.free(p.scene, search);
}

pub fn findsSpots(p: *PluginScene, by: Spots.Find) Skry.Owned {
    return Spots.create(p.things, p.scene, by) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to find free spots", .{});
        by.drop();
        return .none;
    };
}

pub fn movePlace(p: *PluginScene, entity: W.EntityId, place: W.PartId, at: W.Transform) Error!void {
    return p.said(entity, "", "", placing.move(p, entity, place, at));
}

pub fn hideBone(p: *PluginScene, entity: W.EntityId, bone: W.PartId, hides: bool) Error!void {
    return p.scene.rigs.hide(p, entity, bone, hides) catch |err| if (err == error.NotFound) error.NotFound else error.Failed;
}

pub fn whereIs(p: *PluginScene, entity: W.EntityId, place: W.Place) ?W.Transform {
    const room = p.scene.scratch.take() catch return null;
    defer p.scene.scratch.give(room);
    return placing.whereNow(p.scene, room.arena.allocator(), entity, place) catch null;
}

pub fn pushActiveCamera(p: *PluginScene, camera: W.EntityId) Skry.Owned {
    return .from(p.scene.cameras.say(p.things, camera) catch return .none);
}

pub fn watch(p: *PluginScene, T: Skry.TypeId, added: Watcher.Function, removed: Watcher.Function) Skry.Owned {
    const name = p.nameOf(T) orelse {
        added.drop();
        removed.drop();
        return .none;
    };
    return p.watchNamed(name, added, removed);
}

pub fn watchNamed(p: *PluginScene, component: []const u8, added: Watcher.Function, removed: Watcher.Function) Skry.Owned {
    return Watcher.create(p.scene, p.things, component, added, removed) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to watch {s}", .{component});
        added.drop();
        removed.drop();
        return .none;
    };
}

const MadeRead = @typeInfo(@TypeOf(W.Scene.make)).@"fn".param_types[4].?;

const MadeWrite = @typeInfo(@TypeOf(W.Scene.make)).@"fn".param_types[5].?;

pub fn make(p: *PluginScene, name: []const u8, source: []const u8, type_: []const u8, read_: MadeRead, write: MadeWrite) W.SceneError.Error!W.MadeComponent {
    const m = p.madeType(name, source, type_) catch |err| {
        read_.drop();
        write.drop();
        return err;
    };
    m.mapping = m.handle.map(skry.cast(Read, read_));
    if (m.mapping.table == null) {
        write.drop();
        m.end();
        return rt.explain(p.things.tasks.runtime, error.Failed, "can't read {s}", .{name});
    }
    if (write.table != null) Handle.mapOf(m.mapping.self).writeBy(skry.cast(Write, write));
    return W.MadeComponent.from(m);
}

const MadeType = struct {
    of: *PluginScene,
    arena: std.heap.ArenaAllocator,
    handle: Handle,
    mapping: Map = .none,
    declared: bool = false,

    /// In `arena`.
    unit: ?*const Unit = null,

    pub fn add(m: *MadeType, entity: W.EntityId) W.SceneError {
        return .from(m.handle.add(entity, .{}));
    }

    pub fn remove(m: *MadeType, entity: W.EntityId) W.SceneError {
        return .from(m.of.said(entity, m.handle.component.name, "", m.handle.remove(entity)));
    }

    /// Removes it from every entity. Freed with its plugin.
    pub fn drop(m: *MadeType) void {
        m.end();
    }

    fn end(m: *MadeType) void {
        m.mapping.drop();
        m.mapping = .none;
        if (m.declared) m.of.scene.undeclare(&m.handle.component);
        m.declared = false;
    }

    fn destroy(m: *MadeType) void {
        m.end();
        if (m.unit) |u| m.of.scene.bridges.forget(u);
        m.arena.deinit();
        m.of.scene.a.destroy(m);
    }
};

/// Makes a component of a type in `types`. Freed with the plugin, and not mapped yet.
fn madeType(p: *PluginScene, name: []const u8, source: []const u8, type_: []const u8) Error!*MadeType {
    const runtime = p.things.tasks.runtime;
    const types = p.types orelse return rt.explain(runtime, error.Failed, "there are no types to make {s} from", .{name});
    const gpa = p.scene.a;
    const m = gpa.create(MadeType) catch return error.Failed;
    m.* = .{ .of = p, .arena = .init(gpa), .handle = undefined };
    var handed = false;
    defer if (!handed) {
        if (m.unit) |u| p.scene.bridges.forget(u);
        m.arena.deinit();
        gpa.destroy(m);
    }
    const a = m.arena.allocator();
    var why: Problem = .init(a);
    const top = types.outline(a, source, type_, &why) catch |err| return rt.explain(runtime, if (err == error.NotFound) error.NotFound else error.Failed, "can't find {s} in {s}: {s}", .{ type_, source, why.message() });
    const Outlines = struct {
        types: *Types,
        source: []const u8,

        fn outline(context: *anyopaque, scratch: std.mem.Allocator, n: []const u8) anyerror!W.TypeOutline {
            const o: *@This() = @ptrCast(@alignCast(context));
            var problem: Problem = .init(scratch);
            return o.types.outline(scratch, o.source, n, &problem);
        }
    };
    var outlines: Outlines = .{ .types = types, .source = source };
    var invalid: []const u8 = "";
    const text = Made.source(a, name, top, .{ .context = &outlines, .outline = Outlines.outline }, &invalid) catch |err| return switch (err) {
        error.OutOfMemory => error.Failed,
        error.Invalid => rt.explain(runtime, error.Invalid, "can't make {s}: {s}", .{ name, invalid }),
    };
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const unit = a.create(Unit) catch return error.Failed;
    unit.* = lang.check(a, &.{ .{ .path = "wraith.skry", .source = Made.api }, .{ .path = "made.skry", .source = text } }, .{}, &diagnostics) catch |err| return switch (err) {
        error.OutOfMemory => error.Failed,
        error.CheckFailed => rt.explain(runtime, error.Invalid, "can't make {s}, as its Skry has a problem: {s}\n{s}", .{ name, if (diagnostics.items.len > 0) diagnostics.items[0].message else "", text }),
    };
    m.unit = unit;
    const variant = unit.variant(p.scene.platform, &.{}) orelse return rt.explain(runtime, error.Failed, "can't make {s} for this platform", .{name});
    const t = unit.decl(unit.find(name).?).type.?;
    const component = (Component.of(a, .{ .unit = unit, .variant = variant, .bridges = p.scene.bridges }, t) catch return error.Failed).?;
    m.handle = .{ .of = p, .kind = p.scene.kindNamed(component.name) catch return error.Failed, .component = component, .sources = &.{}, .default = &.{} };
    p.scene.declare(&m.handle.component) catch return error.Failed;
    m.declared = true;
    {
        p.made_lock.lock();
        defer p.made_lock.unlock();
        p.made.append(gpa, m) catch {
            m.end();
            return error.Failed;
        };
    }
    handed = true;
    return m;
}

/// Explains its error.
pub fn said(p: *PluginScene, entity: W.EntityId, component: []const u8, field: []const u8, result: Scene.Error!void) Error!void {
    result catch |err| return p.explained(entity, component, field, err);
}

fn explained(p: *PluginScene, entity: W.EntityId, component: []const u8, field: []const u8, err: Scene.Error) Error {
    const runtime = p.things.tasks.runtime;
    return switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.NotFound => if (!p.scene.has(entity))
            rt.explain(runtime, error.NotFound, "no entity {d}", .{@backingInt(entity)})
        else if (field.len > 0)
            rt.explain(runtime, error.NotFound, "no {s} in {s}, or no {s}", .{ field, component, component })
        else
            rt.explain(runtime, error.NotFound, "can't find {s}", .{component}),
        error.Invalid => rt.explain(runtime, error.Invalid, "invalid value for {s}", .{if (field.len > 0) field else component}),
        error.ReadOnly => rt.explain(runtime, error.ReadOnly, "no plugin can change {s}", .{component}),
    };
}
