//! The scene, shared by all plugins. State is stored by component name, so it survives a plugin reloading.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Log = @import("shared_log");
const usage = @import("lib_usage");
const memory = @import("lib_memory");
const Things = @import("../Things.zig");
const Field = @import("../settings/Field.zig");
const Overriding = @import("Overriding.zig");
const Phases = @import("../graphics/Phases.zig");
const Component = @import("Component.zig");
const Bridges = @import("../Bridges.zig");
const Applier = @import("Applier.zig");
const Lacking = @import("Lacking.zig");
const CameraControls = @import("CameraControls.zig");
const Rows = @import("Rows.zig");
const Drive = @import("Drive.zig");
const EntityData = @import("EntityData.zig");
const Difference = @import("Difference.zig");
const Applying = @import("Applying.zig");
const Detached = @import("Detached.zig");
const History = @import("../history/History.zig");
const Live = @import("Live.zig");
const Making = @import("Making.zig");
const list = @import("../collections/list.zig");
const Reader = @import("Reader.zig");
const Rigs = @import("Rigs.zig");
const ReadIn = @import("ReadIn.zig");
const Watcher = @import("Watcher.zig");
const Selection = @import("Selection.zig");
const Spots = @import("Spots.zig");
const Stored = @import("Stored.zig");
const Shown = @import("../drawers/Values.zig");
const placing = @import("placing.zig");
const copied = @import("../drawers/PluginDrawers.zig").copied;
const Tree = @import("Tree.zig");
const Values = @import("Values.zig");
const Time = @import("../time/Time.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const math = @import("lib_math");
const posing = @import("posing.zig");
const ik = @import("ik.zig");
const IkSolvers = @import("IkSolvers.zig");
const Vec3d = math.Vec3d;
const rt = @import("skry_rt_zig");
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Scene = @This();

a: Allocator,

/// Memory for one call, returned when it ends. Any thread, and a task can hold one across a wait.
scratch: memory.Pool(memory.Room),

log: *Log,

bridges: *Bridges,

/// Raised when the contents change, or which components can be added or applied.
listed: os.atomic.Value(u64) = .init(1),

/// Pushed cameras. Each world's `ActiveCamera` is its newest. World drawings use the one shown in the newest's world.
cameras: Things.Newest(W.EntityId, unheard),
selection: Selection = .{},

/// Taken by `undeclare`, so components read without the lock aren't freed.
declared_lock: os.sync.RwLock = .{},

/// Guards everything below. Never calls a plugin while held.
lock: os.sync.Mutex = .{},

/// By name. Never removed.
kinds: std.array_hash_map.String(*Kind) = .empty,

/// Undo: restores state components, and reverses changes to the game's.
state: History.System = .{ .set = undoState, .isThere = isStateThere, .kind = typeOf },

games: History.System = .{ .set = undoGames, .isThere = isGamesThere, .kind = typeOf },

/// Every entity a plugin has named, except the game. Existing ones are in `tree` too, with the game.
known: std.array_hash_map.Auto(W.EntityId, Known) = .empty,

/// By the game's handle, as a `Key`.
handles: std.hash_map.String(W.EntityId) = .empty,

/// Guards `known` and `handles`. Changes take this and the scene's lock, so either is enough to read.
handles_lock: os.sync.RwLock = .{},

tree: Tree = .{},

/// Every plugin that has added entities, once each.
added_by: std.ArrayList(*Tree.By) = .empty,

/// Parts of entities' components, from plugins. Guarded by the scene's lock.
parts: std.array_hash_map.Auto(W.PartId, Part) = .empty,

parts_in: std.hash_map.Auto(W.EntityId, std.array_hash_map.Auto(W.PartId, void)) = .empty,

/// The last id given to an entity or part.
last: u64 = @backingInt(W.game_entity),

/// Read and write the game's components.
readers: std.ArrayList(*Reader) = .empty,

/// For made components, from the API's unit.
platform: Unit.Platform = undefined,

watchers: std.ArrayList(*Watcher) = .empty,

data: std.ArrayList(*EntityData) = .empty,

/// Whether cached values need reading, and the current tick, as each is asked once per tick.
is_asking: os.atomic.Value(bool) = .init(false),

ticks: u64 = 0,

queries: std.ArrayList(*Rows) = .empty,

/// Live readers in the frame being written. Game thread only.
taking: std.ArrayList(*Reader) = .empty,

/// Puts edits on as the scene is read, for readers with no phases of their own.
applying: Applying,

/// One for each other pair of phases edits go on in. Not freed until `deinit`.
applyings: std.ArrayList(*Applying) = .empty,

/// Set by `follow`.
phases: ?*Phases = null,

/// Where plugins have the scene read, newest last, and where it is.
reads_in: std.ArrayList(*ReadIn) = .empty,

read_at: ?*Phases.Moment = null,
reading: Phases.Hook = undefined,

controls: CameraControls,

rigs: Rigs,

/// Reused by `combined`. Under the lock.
combining_arena: std.heap.ArenaAllocator,

arena: std.heap.ArenaAllocator,

/// Wraith's own components used here, and their kinds.
name: *const Component = undefined,

world: *const Component = undefined,
speed: *const Component = undefined,
speed_range: *const Component = undefined,
active_camera: *const Component = undefined,

detached_type: *const Component = undefined,

detached_ones: *Kind = undefined,

detached: Detached = .{},

/// There or not. Under the lock.
created: std.array_hash_map.Auto(W.EntityId, Making.Created) = .empty,

/// Find spots for new things. Newest last. Guarded by the lock.
spots: std.ArrayList(*Spots) = .empty,

created_type: *const Component = undefined,

created_ones: *Kind = undefined,
not_made_type: *const Component = undefined,
not_made_ones: *Kind = undefined,
active_camera_override: *const Component = undefined,
skeleton: *const Component = undefined,
skeleton_override: *const Component = undefined,
blend_shapes: *const Component = undefined,
blend_shapes_override: *const Component = undefined,
names: *Kind = undefined,
not_drawn: *Kind = undefined,
not_for_players_type: *const Component = undefined,
not_for_players: *Kind = undefined,
worlds: *Kind = undefined,
speeds: *Kind = undefined,
speed_ranges: *Kind = undefined,
active_cameras: *Kind = undefined,
active_camera_overrides: *Kind = undefined,
skeletons: *Kind = undefined,
skeleton_overrides: *Kind = undefined,
blend_shape_sets: *Kind = undefined,
blend_shapes_overrides: *Kind = undefined,
animation_clips: *const Component = undefined,
animation_clip_sets: *Kind = undefined,
pose_type: *const Component = undefined,
transform_type: *const Component = undefined,
transforms: *Kind = undefined,
poses: *Kind = undefined,
blend_weights: *const Component = undefined,
weighings: *Kind = undefined,

/// Overrides on bones and blend shapes. Under the lock.
overriding: Overriding = .{},

/// How IK last turned each entity's bones, for `bakeIk`. Guarded by the lock.
ik_turns: std.array_hash_map.Auto(W.EntityId, std.ArrayList(ik.Turn)) = .empty,

/// Oldest first. Guarded by the lock.
ik_solvers: std.ArrayList(*IkSolvers.Added) = .empty,

/// The `SkeletonOverride` generation each was last posed with, so `once` bones go on once. Under the lock.
posed_at: std.array_hash_map.Auto(W.EntityId, u64) = .empty,

/// Real time, and each world's.
time: Time,

/// Goes up after each game update. Replaced values are freed once no view is open from their epoch.
epoch: os.atomic.Value(u64) = .init(1),

/// The last live beat, and how long one lasts. Values stay live for at least that long after a read.
beat_at: u64 = 0,

beat_ns: u64 = 250 * std.time.ns_per_ms,

/// Guards `views`, the open views by epoch.
views_lock: os.sync.Mutex = .{},

views: std.ArrayList(Open) = .empty,

/// The last epoch logged for a view being open too long.
said_open: ?u64 = null,

/// The last generation a value got.
stamp: u64 = 0,

timed: Timed = .{},

pub const game: W.EntityId = W.game_entity;

/// Each is a scope of Wraith's own.
pub const Timed = struct {
    reading: ?*usage.timing.Record = null,

    /// Reading cached values, reading live ones, and writing those to frames.
    cached: ?*usage.timing.Record = null,

    live: ?*usage.timing.Record = null,
    frames: ?*usage.timing.Record = null,

    /// Putting edits on and taking them off.
    edits: ?*usage.timing.Record = null,

    queries: ?*usage.timing.Record = null,
    entities: ?*usage.timing.Record = null,
    components: ?*usage.timing.Record = null,
    waits: ?*usage.timing.Record = null,
};

/// An entity in the game, or one that has only been named so far.
pub const Known = struct {
    /// The game's handle, as in `handles`. Null while it's detached.
    key: ?[]const u8,

    /// The plugins that added it. It exists while there's at least one.
    by: std.ArrayList(*const Things) = .empty,

    /// Who asked for it first. Forgotten with them if it never exists and nothing names it. Null for a created entity.
    asked: ?*const Things,

    /// How many times components name it. If it isn't there, it's forgotten at 0.
    refs: usize = 0,

    /// Children added before this existed.
    waiting: std.ArrayList(W.EntityId) = .empty,
};

pub const Kind = struct {
    name: []const u8,

    /// From each running plugin, newest last. Empty once they're gone.
    declared: std.ArrayList(*const Component) = .empty,

    /// By entity, for components that aren't live.
    values: Values = .{},

    unread: os.atomic.Value(u32) = .init(0),

    /// Driven entities. `values` has the result.
    driven: std.array_hash_map.Auto(W.EntityId, Driven) = .empty,

    live: Live = .{},

    /// Newest last.
    appliers: std.ArrayList(*Applier) = .empty,

    /// Set by a plugin that applies it, so it isn't an edit. Each has a reference.
    starts: std.array_hash_map.Auto(W.EntityId, Start) = .empty,

    /// Make the game's objects from it. Newest last.
    makers: std.ArrayList(*Making.Maker) = .empty,

    lacking: std.ArrayList(*Lacking) = .empty,

    /// The host's applier only counts while a plugin writes this. Otherwise it only listens.
    needs: ?*Kind = null,

    /// The game's component that an override of bones or blend shapes goes on.
    goes_on: ?*Kind = null,

    /// How many plugins other than the host's map it with a write.
    written_by: u32 = 0,

    queried: u32 = 0,

    /// Whether live values are being written now, and which. Game thread only.
    writing: bool = false,

    taking: Reader.Taking = .used,

    /// The frame being written. Game thread only.
    next: ?*Live.Frame = null,

    pool: Stored.Pool,

    /// Values to write before the game's next update, and ones written since the last read.
    sets: std.array_hash_map.Auto(W.EntityId, Set) = .empty,

    written: std.array_hash_map.Auto(W.EntityId, Set) = .empty,

    /// Changes to the game's values, with what they were before.
    edits: std.array_hash_map.Auto(W.EntityId, Edited) = .empty,

    /// How edits are held, if not `once`, and what each `add` said.
    held: std.array_hash_map.Auto(W.EntityId, W.Held) = .empty,

    added_held: std.array_hash_map.Auto(W.EntityId, W.Held) = .empty,

    /// The game's latest values under held edits, for `holdFromNow`.
    under_held: std.array_hash_map.Auto(W.EntityId, *Stored) = .empty,

    pub fn isLive(k: *const Kind) bool {
        return if (k.newest()) |c| c.kind == .live else false;
    }

    pub fn newest(k: *const Kind) ?*const Component {
        return k.declared.getLastOrNull();
    }

    /// What `entity` was set to, ignoring drives.
    pub fn wasSet(k: *const Kind, entity: W.EntityId) ?*Stored {
        return if (k.driven.getPtr(entity)) |x| x.set else k.values.get(entity);
    }

    /// The newest plugin's that isn't ending, or the host's.
    pub fn applier(k: *const Kind) ?*Applier {
        var host: ?*Applier = null;
        var i = k.appliers.items.len;
        while (i > 0) {
            i -= 1;
            const h = k.appliers.items[i];
            if (h.leaving) continue;
            if (!h.by_host) return h;
            if (host == null) host = h;
        }
        return host;
    }

    pub fn maker(k: *const Kind) ?*Making.Maker {
        return k.makers.getLastOrNull();
    }

    pub fn applied(k: *const Kind) W.Applied {
        if (k.makers.items.len > 0) return .yes;
        const h = k.applier() orelse return if (k.goes_on) |x| (if (x.written_by > 0) .yes else .no) else .no;
        if (h.by_host) return if ((k.needs orelse return .no).written_by > 0) .yes else .no;
        return if (h.heard == null) .unneeded else .yes;
    }

    /// A pooled copy of `x`, a value of `c`.
    pub fn hold(k: *Kind, c: *const Component, x: dyn.Value) error{ OutOfMemory, Invalid }!*Stored {
        return k.pool.make(c, x);
    }

    /// `now` without the change `x`. Temporary memory comes from `a`.
    fn without(k: *Kind, a: Allocator, c: *const Component, now: *Stored, x: Edited) error{ OutOfMemory, Invalid }!*Stored {
        // Unchanged since our edit, like during a drag
        if (Stored.same(now, x.to)) {
            x.from.ref();
            return x.from;
        }
        return k.hold(c, try x.off(a, c, try now.as(a, c) orelse return error.Invalid));
    }

    /// Starts appliers that have something new.
    pub fn tell(k: *Kind) void {
        for (k.appliers.items) |h| h.tell();
    }
};

/// State a plugin set from the start.
const Start = struct { set: *Stored, by: *const Things };

const Driven = struct {
    set: ?*Stored,

    /// Changes when any part of it does.
    stamp: u64 = 0,

    /// The game's value from before any drive, which values set while driven start from.
    game: ?*Stored = null,

    /// Newest last.
    by: std.ArrayList(*Drive) = .empty,
};

/// A changed game value: the original and the new one.
pub const Edited = struct {
    from: *Stored,
    to: *Stored,

    pub fn ref(x: Edited) void {
        x.from.ref();
        x.to.ref();
    }

    pub fn unref(x: Edited) void {
        x.from.unref();
        x.to.unref();
    }

    /// `now` with the edit, in `a`. Unchanged if it can't be converted.
    pub fn on(x: Edited, a: Allocator, c: *const Component, now: dyn.Value) error{OutOfMemory}!dyn.Value {
        return Difference.of(a, now, try x.from.as(a, c) orelse return now, try x.to.as(a, c) orelse return now);
    }

    /// `now` without the edit, in `a`. Unchanged if it can't be converted.
    fn off(x: Edited, a: Allocator, c: *const Component, now: dyn.Value) error{OutOfMemory}!dyn.Value {
        return Difference.of(a, now, try x.to.as(a, c) orelse return now, try x.from.as(a, c) orelse return now);
    }
};

pub const Set = struct {
    value: ?*Stored = null,
    by: std.ArrayList(Edited) = .empty,

    pub fn deinit(x: *Set, a: Allocator) void {
        x.clear();
        x.by.deinit(a);
    }

    fn clear(x: *Set) void {
        if (x.value) |v| v.unref();
        x.value = null;
        for (x.by.items) |e| e.unref();
        x.by.clearRetainingCapacity();
    }

    /// `x` is written after it.
    fn add(to: *Set, a: Allocator, x: *const Set) error{OutOfMemory}!void {
        if (x.value) |v| {
            v.ref();
            to.clear();
            to.value = v;
        }
        try to.by.ensureUnusedCapacity(a, x.by.items.len);
        for (x.by.items) |e| {
            e.ref();
            to.by.appendAssumeCapacity(e);
        }
    }

    /// The result on `was`, partly in `a`. Null if it needs `was` and there's none.
    pub fn on(x: *const Set, a: Allocator, c: *const Component, was: ?dyn.Value) error{OutOfMemory}!?dyn.Value {
        var now = (if (x.value) |v| try v.as(a, c) else was) orelse return null;
        for (x.by.items) |e| now = try e.on(a, c, now);
        return now;
    }
};

fn freeSets(a: Allocator, sets: *std.array_hash_map.Auto(W.EntityId, Set)) void {
    for (sets.values()) |*x| x.deinit(a);
    sets.deinit(a);
}

pub const Error = error{ OutOfMemory, NotFound, Invalid, ReadOnly };

fn unheard(_: ?W.EntityId) void {}

/// `unit` is the API's.
pub fn init(s: *Scene, a: Allocator, log: *Log, bridges: *Bridges, unit: *Unit, variant: usize) error{OutOfMemory}!void {
    s.* = .{ .applying = .{ .scene = s, .going = .{ .arena = .init(a) } }, .a = a, .scratch = .{ .a = a, .limit = memory.scratch_room }, .log = log, .bridges = bridges, .arena = .init(a), .combining_arena = .init(a), .controls = .{ .a = a, .hands = .{} }, .rigs = .{ .a = a }, .cameras = .{ .a = a }, .time = .{ .scene = s }, .timed = .{
        .reading = usage.timing.find("", .scope, "Scene reading") catch null,
        .cached = usage.timing.find("", .scope, "Scene reading cached") catch null,
        .live = usage.timing.find("", .scope, "Scene reading live") catch null,
        .frames = usage.timing.find("", .scope, "Scene writing frames") catch null,
        .edits = usage.timing.find("", .scope, "Scene edits") catch null,
        .queries = usage.timing.find("", .scope, "Scene queries") catch null,
        .entities = usage.timing.find("", .scope, "Scene entities") catch null,
        .components = usage.timing.find("", .scope, "Scene components") catch null,
        .waits = usage.timing.find("", .scope, "Scene lock waits") catch null,
    } };
    errdefer s.deinit();
    s.platform = unit.variants[variant].platform;
    unit.finder = bridges.structs.finder();
    try bridges.structs.add(unit, variant, null);
    try s.tree.init(a);
    for (try componentsIn(s.arena.allocator(), .{ .unit = unit, .variant = variant, .bridges = bridges }, true)) |*c| {
        try s.declare(c);
        const k = s.kinds.get(c.name).?;
        if (std.mem.eql(u8, c.name, "Wraith.Name")) {
            s.name = c;
            s.names = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.NotDrawn")) s.not_drawn = k;
        if (std.mem.eql(u8, c.name, "Wraith.NotForPlayers")) {
            s.not_for_players_type = c;
            s.not_for_players = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.World")) {
            s.world = c;
            s.worlds = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Speed")) {
            s.speed = c;
            s.speeds = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.SpeedRange")) {
            s.speed_range = c;
            s.speed_ranges = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.ActiveCamera")) {
            s.active_camera = c;
            s.active_cameras = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Detached")) {
            s.detached_type = c;
            s.detached_ones = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Created")) {
            s.created_type = c;
            s.created_ones = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.NotMade")) {
            s.not_made_type = c;
            s.not_made_ones = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.ActiveCameraOverride")) {
            s.active_camera_override = c;
            s.active_camera_overrides = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Skeleton")) {
            s.skeleton = c;
            s.skeletons = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.SkeletonOverride")) {
            s.skeleton_override = c;
            s.skeleton_overrides = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.BlendShapes")) {
            s.blend_shapes = c;
            s.blend_shape_sets = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.AnimationClips")) {
            s.animation_clips = c;
            s.animation_clip_sets = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.BlendShapesOverride")) {
            s.blend_shapes_override = c;
            s.blend_shapes_overrides = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Transform")) {
            s.transform_type = c;
            s.transforms = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.Pose")) {
            s.pose_type = c;
            s.poses = k;
        }
        if (std.mem.eql(u8, c.name, "Wraith.BlendWeights")) {
            s.blend_weights = c;
            s.weighings = k;
        }
    }
    s.skeleton_overrides.goes_on = s.poses;
    s.blend_shapes_overrides.goes_on = s.weighings;
}

/// Reads the scene on each game update. Edits go on for that, and come off before the next. The API's phases must be declared.
pub fn follow(s: *Scene, phases: *Phases) void {
    const Runs = struct {
        fn off(context: *anyopaque, _: ?*const Phases.Round) void {
            ticking(@ptrCast(@alignCast(context)));
        }

        fn reads(context: *anyopaque) void {
            tick(@ptrCast(@alignCast(context)));
        }
    };
    s.phases = phases;
    s.reading = .{ .context = s, .call = Runs.reads };
    s.applying.going_off = .{ .context = s, .call = Runs.off };
    phases.addEdits(&phases.phaseOf(W.Update).moment(.before).?.off, &s.applying.going_off);
    s.lock.lock();
    defer s.lock.unlock();
    s.settleReading();
}

/// Reads where the newest `ReadIn` says, or as `Update` ends. Call with the lock held.
pub fn settleReading(s: *Scene) void {
    const phases = s.phases orelse return;
    const to = if (s.reads_in.getLastOrNull()) |x| x.at.moment() else phases.phaseOf(W.Update).moment(.after).?;
    if (s.read_at) |was| {
        if (was == to) return;
        was.reads.store(null, .release);
    }
    s.read_at = to;
    to.reads.store(&s.reading, .release);
}

/// Call once no plugin is left.
pub fn deinit(s: *Scene) void {
    while (s.created.count() > 0) {
        const e = s.created.keys()[s.created.count() - 1];
        if (s.tree.has(e)) s.drop(e);
        s.forgetCreated(e);
    }
    s.created.deinit(s.a);
    s.spots.deinit(s.a);
    for (s.ik_turns.values()) |*x| x.deinit(s.a);
    s.ik_turns.deinit(s.a);
    s.ik_solvers.deinit(s.a);
    s.rigs.deinit();
    s.posed_at.deinit(s.a);
    s.overriding.deinit(s.a);
    s.cameras.deinit();
    s.selection.deinit(s.a);
    s.time.deinit();
    s.applying.deinit();
    std.debug.assert(s.reads_in.items.len == 0);
    s.reads_in.deinit(s.a);
    for (s.applyings.items) |d| {
        d.deinit();
        s.a.destroy(d);
    }
    s.applyings.deinit(s.a);
    std.debug.assert(s.views.items.len == 0);
    s.views.deinit(s.a);
    for (s.kinds.values()) |k| {
        std.debug.assert(k.appliers.items.len == 0);
        std.debug.assert(k.driven.count() == 0);
        k.driven.deinit(s.a);
        k.values.deinit(s.a);
        freeSets(s.a, &k.sets);
        freeSets(s.a, &k.written);
        for (k.edits.values()) |x| x.unref();
        k.edits.deinit(s.a);
        k.held.deinit(s.a);
        k.added_held.deinit(s.a);
        for (k.under_held.values()) |x| x.unref();
        k.under_held.deinit(s.a);
        k.live.deinit(s.a);
        k.pool.deinit();
        k.declared.deinit(s.a);
        k.appliers.deinit(s.a);
        for (k.starts.values()) |x| x.set.unref();
        k.starts.deinit(s.a);
        k.lacking.deinit(s.a);
        k.makers.deinit(s.a);
        s.a.free(k.name);
        s.a.destroy(k);
    }
    s.kinds.deinit(s.a);
    std.debug.assert(s.known.count() == 0 and s.readers.items.len == 0 and s.queries.items.len == 0 and s.watchers.items.len == 0 and s.data.items.len == 0);
    s.data.deinit(s.a);
    s.watchers.deinit(s.a);
    s.queries.deinit(s.a);
    s.known.deinit(s.a);
    s.handles.deinit(s.a);
    s.detached.deinit(s.a);
    std.debug.assert(s.parts.count() == 0);
    s.parts.deinit(s.a);
    s.parts_in.deinit(s.a);
    s.readers.deinit(s.a);
    s.taking.deinit(s.a);
    s.tree.deinit(s.a);
    for (s.added_by.items) |b| {
        s.a.free(b.id);
        s.a.destroy(b);
    }
    s.added_by.deinit(s.a);
    s.arena.deinit();
    s.controls.deinit();
    s.combining_arena.deinit();
    s.scratch.deinit();
    s.bridges.structs.clear();
}

/// Who `id` is in the tree, valid as long as the scene. Call with the lock held.
pub fn byOf(s: *Scene, id: []const u8) error{OutOfMemory}!*const Tree.By {
    if (s.byFound(id)) |b| return b;
    try s.added_by.ensureUnusedCapacity(s.a, 1);
    const b = try s.a.create(Tree.By);
    errdefer s.a.destroy(b);
    b.* = .{ .id = try s.a.dupe(u8, id) };
    s.added_by.appendAssumeCapacity(b);
    return b;
}

fn byFound(s: *const Scene, id: []const u8) ?*const Tree.By {
    for (s.added_by.items) |b| if (std.mem.eql(u8, b.id, id)) return b;
    return null;
}

/// The components declared in a library's own files, or with `all` its dependencies' too, in `a`.
pub fn componentsIn(a: Allocator, from: Component.Source, all: bool) error{OutOfMemory}![]const Component {
    const u = from.unit;
    var out: std.ArrayList(Component) = .empty;
    for (u.decls) |*d| {
        if (d.kind != .@"struct" or (!all and u.files[d.source.file].library != null)) continue;
        if (try Component.of(a, from, d.type orelse continue)) |c| if (c.canBe()) try out.append(a, c);
    }
    return out.items;
}

pub fn declare(s: *Scene, c: *const Component) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    const k = try s.kindOf(c.name);
    try k.declared.append(s.a, c);
    s.moved();
}

pub fn undeclare(s: *Scene, c: *const Component) void {
    s.declared_lock.lock();
    defer s.declared_lock.unlock();
    s.lock.lock();
    defer s.lock.unlock();
    const k = s.kinds.get(c.name).?;
    _ = k.declared.orderedRemove(std.mem.findScalar(*const Component, k.declared.items, c).?);
    s.moved();
}

/// Call with the lock held.
fn kindOf(s: *Scene, name: []const u8) error{OutOfMemory}!*Kind {
    if (s.kinds.get(name)) |k| return k;
    try s.kinds.ensureUnusedCapacity(s.a, 1);
    const copy = try s.a.dupe(u8, name);
    errdefer s.a.free(copy);
    const k = try s.a.create(Kind);
    k.* = .{ .name = copy, .pool = .init(s.a) };
    s.kinds.putAssumeCapacity(copy, k);
    return k;
}

/// The same one every time.
pub fn kindNamed(s: *Scene, name: []const u8) error{OutOfMemory}!*Kind {
    s.lock.lock();
    defer s.lock.unlock();
    return s.kindOf(name);
}

/// Times the wait, for where it may be long.
pub fn lockTimed(s: *Scene) void {
    const started = usage.timing.now();
    s.lock.lock();
    if (s.timed.waits) |t| t.end(started);
}

/// Call when the contents change, or which components can be added or applied.
pub fn moved(s: *Scene) void {
    _ = s.listed.fetchAdd(1, .release);
}

/// Tells watchers of `name`, or of entities if it's empty. Call with the lock held.
pub fn heard(s: *Scene, name: []const u8, entity: W.EntityId, added: bool) void {
    for (s.watchers.items) |x| if (std.mem.eql(u8, x.component, name)) x.hear(entity, added);
}

/// Whether a live reader of `k` other than `except` has `entity`. Under the lock.
pub fn livesIn(s: *const Scene, k: *const Kind, entity: W.EntityId, except: *const Reader) bool {
    for (s.readers.items) |r| if (r != except and r.handle.kind == k and r.isLive() and r.attached.contains(entity)) return true;
    return false;
}

/// Call when a value of `k` changed, with the lock held. `came` if an entity got or lost one.
fn touch(s: *Scene, k: *Kind, came: bool) void {
    // Names and parents depend on it
    if (came or k == s.names or std.mem.eql(u8, k.name, "Wraith.Parent")) s.moved();
}

// The contents

/// The bytes something is looked up by, valid until dropped.
const Key = struct {
    s: *Scene,
    space: [9]u8 = undefined,

    /// For longer keys.
    room: ?*memory.Room = null,

    fn drop(k: *Key) void {
        if (k.room) |x| k.s.scratch.give(x);
    }

    fn alloc(k: *Key, n: usize) error{OutOfMemory}![]u8 {
        if (k.room == null) k.room = try k.s.scratch.take();
        return k.room.?.arena.allocator().alloc(u8, n);
    }

    /// A handle's kind, then its bytes or its text.
    fn of(k: *Key, handle: W.GameHandle) error{OutOfMemory}![]const u8 {
        const n: u64 = switch (handle.get() orelse return "") {
            .pointer => |p| @intFromPtr(p),
            .number => |n| n,
            .text => |t| {
                const key = try k.alloc(t.slice().len + 1);
                key[0] = @intCast(@backingInt(handle.tag));
                @memcpy(key[1..], t.slice());
                return key;
            },
        };
        k.space[0] = @intCast(@backingInt(handle.tag));
        std.mem.writeInt(u64, k.space[1..], n, .little);
        return &k.space;
    }

    /// The entity, its component's kind, then the part's handle.
    fn ofPart(k: *Key, e: W.EntityId, kind: *const Kind, handle: W.GameHandle) error{OutOfMemory}![]const u8 {
        const last = try k.of(handle);
        const key = try k.alloc(part_key + last.len);
        std.mem.writeInt(u64, key[0..8], @backingInt(e), .little);
        std.mem.writeInt(u64, key[8..16], @intFromPtr(kind), .little);
        @memcpy(key[part_key..], last);
        return key;
    }
};

/// The entity for `handle`, whether it exists or not.
pub fn fromHandle(s: *Scene, things: *const Things, handle: W.GameHandle) error{OutOfMemory}!W.EntityId {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    {
        s.handles_lock.lockShared();
        defer s.handles_lock.unlockShared();
        if (s.handles.get(key)) |e| return e;
    }
    s.lock.lock();
    defer s.lock.unlock();
    return s.know(things, key);
}

pub fn find(s: *Scene, handle: W.GameHandle) error{OutOfMemory}!?W.EntityId {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    s.handles_lock.lockShared();
    defer s.handles_lock.unlockShared();
    const e = s.handles.get(key) orelse return null;
    return if (s.known.getPtr(e).?.by.items.len > 0) e else null;
}

/// `e`'s handle, with its text in `a`. Null if it doesn't exist.
pub fn fromId(s: *Scene, a: anytype, e: W.EntityId) error{OutOfMemory}!?W.GameHandle {
    s.handles_lock.lockShared();
    defer s.handles_lock.unlockShared();
    const one = s.known.getPtr(e) orelse return null;
    if (one.by.items.len == 0) return null;
    return handleOf(a, one.key orelse return null);
}

/// The handle `key` was made from, with its text in `a`.
fn handleOf(a: anytype, key: []const u8) error{OutOfMemory}!?W.GameHandle {
    if (key.len == 0) return null;
    const at = handleIn(key);
    if (at.tag == .text) return .of(.{ .text = .from(try (try a.fresh()).dupe(u8, key[1..])) });
    return at;
}

/// Call with the lock held.
fn know(s: *Scene, things: *const Things, key: []const u8) error{OutOfMemory}!W.EntityId {
    if (s.handles.get(key)) |e| return e;
    const copy = try s.a.dupe(u8, key);
    errdefer s.a.free(copy);
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    try s.handles.ensureUnusedCapacity(s.a, 1);
    const e: W.EntityId = @fromBackingInt(s.last + 1);
    try s.known.put(s.a, e, .{ .key = copy, .asked = things });
    s.handles.putAssumeCapacity(copy, e);
    s.last += 1;
    return e;
}

/// An id for an entity with no handle yet. Call with the lock held.
pub fn knowNew(s: *Scene) error{OutOfMemory}!W.EntityId {
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    const e: W.EntityId = @fromBackingInt(s.last + 1);
    try s.known.put(s.a, e, .{ .key = null, .asked = null });
    s.last += 1;
    return e;
}

/// `things` has it too, as it's getting an object. Call with the lock held.
pub fn addBy(s: *Scene, e: W.EntityId, things: *const Things) error{OutOfMemory}!void {
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    const x = s.known.getPtr(e).?;
    if (std.mem.findScalar(*const Things, x.by.items, things) == null) try x.by.append(s.a, things);
}

pub fn removeBy(s: *Scene, e: W.EntityId, things: *const Things) void {
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    const x = s.known.getPtr(e) orelse return;
    _ = x.by.orderedRemove(std.mem.findScalar(*const Things, x.by.items, things) orelse return);
}

/// The handle `key` was made from. Its text points into `key`.
pub fn handleIn(key: []const u8) W.GameHandle {
    const kind: W.GameHandleKind = @fromBackingInt(key[0]);
    if (kind == .text) return .of(.{ .text = .from(key[1..]) });
    const n = std.mem.readInt(u64, key[1..9], .little);
    return if (kind == .pointer) .of(.{ .pointer = @ptrFromInt(@as(usize, @intCast(n))) }) else .of(.{ .number = n });
}

/// Forgets an entity that's gone, unless undo can bring it back. Call with the lock held.
fn forgetOne(s: *Scene, e: W.EntityId) void {
    if (s.created.contains(e)) return s.putAway(e);
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    var was = s.known.fetchSwapRemove(e).?.value;
    if (was.key) |key| {
        _ = s.handles.remove(key);
        s.a.free(key);
    }
    s.detached.remove(e);
    was.by.deinit(s.a);
    was.waiting.deinit(s.a);
    s.forgetParts(null, e);
}

/// Removes a created entity, but keeps it known with its parts for undo. Call with the lock held.
fn putAway(s: *Scene, e: W.EntityId) void {
    s.dropHandle(e);
    s.detached.remove(e);
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    const x = s.known.getPtr(e).?;
    x.by.clearAndFree(s.a);
    x.waiting.clearAndFree(s.a);
}

/// Nothing can bring it back now. It must not exist. Call with the lock held.
pub fn forgetCreated(s: *Scene, e: W.EntityId) void {
    var was = s.created.fetchSwapRemove(e).?.value;
    was.deinit();
    for (s.kinds.values()) |k| {
        _ = k.held.swapRemove(e);
        _ = k.added_held.swapRemove(e);
    }
    s.forgetParts(null, e);
    if (s.known.getPtr(e).?.refs == 0) s.forgetOne(e);
}

/// Adds a created entity, new or put away. Call with the lock held.
fn bringBack(s: *Scene, e: W.EntityId) error{OutOfMemory}!void {
    const x = s.created.getPtr(e) orelse return;
    try s.tree.add(s.a, e, x.by);
    errdefer s.tree.remove(e);
    try s.detached.add(s.a, e, null, 0);
    x.asked = 0;
    s.heard("", e, true);
    s.markDetached(e) catch s.log.print(.err, "wraith.scene", "out of memory to say an entity is detached", .{});
    try s.nameNew(e, x.kind);
    if (s.kinds.get("Wraith.Parent")) |k| {
        var all = k.values.each();
        while (all.next()) |one| if (one[1].entities.len > 0 and one[1].entities[0] == e and s.tree.has(one[0])) s.putUnder(one[0], e);
    }
    s.moved();
}

/// Names it after what it's made from, until its plugin reads a name.
fn nameNew(s: *Scene, e: W.EntityId, kind: *const Kind) error{OutOfMemory}!void {
    const label = (kind.newest() orelse return).label;
    var value: W.Name = .{ .text = .from(label) };
    const c = s.name;
    const name = Stored.create(s.a, c, .at(c.unit, c.variant, c.type, &value)) catch return error.OutOfMemory;
    defer name.unref();
    try s.give(s.names, e, name);
}

/// Call when a created entity's object is gone, with the lock held. It waits for another.
pub fn loseObject(s: *Scene, e: W.EntityId) void {
    s.created.getPtr(e).?.forgetMade();
    s.dropHandle(e);
    {
        s.handles_lock.lock();
        defer s.handles_lock.unlock();
        s.known.getPtr(e).?.by.clearRetainingCapacity();
    }
    s.detached.add(s.a, e, null, 0) catch s.log.print(.err, "wraith.scene", "out of memory to detach an entity", .{});
    s.markDetached(e) catch s.log.print(.err, "wraith.scene", "out of memory to say an entity is detached", .{});
    s.forgetPut(e);
    s.moved();
}

/// Queues a created entity's edits for its new object, except held ones, which go on anyway. Call with the lock held.
fn putAgain(s: *Scene, e: W.EntityId) error{OutOfMemory}!void {
    for (s.kinds.values()) |k| {
        const x = k.edits.get(e) orelse continue;
        if (k.held.contains(e)) continue;
        const at = try s.setOf(k, e);
        at.clear();
        try at.by.append(s.a, x);
        x.ref();
    }
}

/// Waits for what used it. Call after dropping it, with no lock held.
pub fn isGone(s: *Scene, e: W.EntityId) void {
    s.detached.waitOut(e);
    s.removeData(null, e);
}

const Part = struct {
    entity: W.EntityId,
    kind: *const Kind,

    /// From `Key.ofPart`.
    key: []const u8,

    by: std.ArrayList(By),

    const By = struct { things: *const Things, state: State = .added };

    const State = enum {
        /// No value has listed it yet.
        added,

        listed,

        /// Not in the first value after it was added, which may have been read before.
        missed,

        leaving,
    };

    fn of(x: *const Part, things: *const Things) ?*By {
        return for (x.by.items) |*one| {
            if (one.things == things) break one;
        } else null;
    }
};

/// The bytes before the handle in a part's key.
const part_key = 16;

/// Adds the part `handle` to `e`'s component of `kind`, for `things`. Null if the entity doesn't exist.
pub fn addPart(s: *Scene, things: *const Things, e: W.EntityId, kind: *const Kind, handle: W.GameHandle) error{OutOfMemory}!?W.PartId {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.ofPart(e, kind, handle);
    // A hash of its key, so a part that comes back keeps its edits. 0 is none
    const id: W.PartId = @fromBackingInt(@max(std.hash.Wyhash.hash(0, key), 1));
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(e)) return null;
    if (s.parts.getPtr(id)) |x| {
        if (x.of(things)) |by| by.state = .added else try x.by.append(s.a, .{ .things = things });
        return id;
    }
    const copy = try s.a.dupe(u8, key);
    errdefer s.a.free(copy);
    try s.parts.ensureUnusedCapacity(s.a, 1);
    // Nearly always one plugin's, and there are many parts
    var by: std.ArrayList(Part.By) = try .initCapacity(s.a, 1);
    by.appendAssumeCapacity(.{ .things = things });
    errdefer by.deinit(s.a);
    const in = try s.parts_in.getOrPut(s.a, e);
    if (!in.found_existing) in.value_ptr.* = .empty;
    errdefer if (in.value_ptr.count() == 0) {
        in.value_ptr.deinit(s.a);
        _ = s.parts_in.remove(e);
    }
    try in.value_ptr.put(s.a, id, {});
    s.parts.putAssumeCapacity(id, .{ .entity = e, .kind = kind, .key = copy, .by = by });
    return id;
}

/// `things` lists `ids` as `e`'s parts of `kind`, so its others are gone. Call with the lock held.
pub fn listParts(s: *Scene, things: *const Things, e: W.EntityId, kind: *const Kind, ids: []const W.PartId) void {
    const in = s.parts_in.getPtr(e) orelse return;
    for (in.keys()) |id| {
        const x = s.parts.getPtr(id).?;
        if (x.kind != kind) continue;
        const by = x.of(things) orelse continue;
        by.state = if (by.state == .added) .missed else .leaving;
    }
    s.stillLists(things, e, kind, ids);
    var i = in.count();
    while (i > 0) {
        i -= 1;
        // Removing the last part removes this
        const all = s.parts_in.getPtr(e) orelse return;
        const id = all.keys()[i];
        const x = s.parts.getPtr(id).?;
        if (x.kind == kind) if (x.of(things)) |by| if (by.state == .leaving) s.partLeft(things, id);
    }
}

/// `things` still lists `ids`. They can include other parts, like a clip's slot. Call with the lock held.
pub fn stillLists(s: *Scene, things: *const Things, e: W.EntityId, kind: *const Kind, ids: []const W.PartId) void {
    for (ids) |id| {
        const x = s.parts.getPtr(id) orelse continue;
        if (x.entity != e or x.kind != kind) continue;
        if (x.of(things)) |by| by.state = .listed;
    }
}

/// Null `things` means everyone. Call with the lock held.
fn partLeft(s: *Scene, things: ?*const Things, id: W.PartId) void {
    const x = s.parts.getPtr(id) orelse return;
    if (things) |t| {
        const by = x.of(t) orelse return;
        _ = x.by.swapRemove(by - x.by.items.ptr);
        if (x.by.items.len > 0) return;
    }
    const in = s.parts_in.getPtr(x.entity).?;
    _ = in.swapRemove(id);
    if (in.count() == 0) {
        in.deinit(s.a);
        _ = s.parts_in.remove(x.entity);
    }
    s.a.free(x.key);
    x.by.deinit(s.a);
    _ = s.parts.swapRemove(id);
}

/// Removes `things`' parts of `e`, or everyone's for null. Call with the lock held.
fn forgetParts(s: *Scene, things: ?*const Things, e: W.EntityId) void {
    var i = (s.parts_in.getPtr(e) orelse return).count();
    while (i > 0) {
        i -= 1;
        // Removing the last part removes this
        s.partLeft(things, (s.parts_in.getPtr(e) orelse return).keys()[i]);
    }
}

/// With its handle's text in `a`. Null if it's gone.
pub fn partOf(s: *Scene, a: anytype, id: W.PartId) error{OutOfMemory}!?W.PartInfo {
    s.lock.lock();
    defer s.lock.unlock();
    const x = s.parts.getPtr(id) orelse return null;
    // Kinds are never removed, so neither is the name
    return .{ .entity = x.entity, .component = .from(x.kind.name), .handle = try handleOf(a, x.key[part_key..]) orelse return null };
}

pub fn hasPart(s: *Scene, e: W.EntityId, id: W.PartId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.parts.getPtr(id)) |x| return x.entity == e;
    return placing.componentOf(s, e, id) != null;
}

/// Adds it for `things`, and moves children that were waiting under it.
pub fn addEntity(s: *Scene, things: *const Things, handle: W.GameHandle) error{OutOfMemory}!W.EntityId {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    s.lock.lock();
    defer s.lock.unlock();
    const e = try s.know(things, key);
    const x = s.known.getPtr(e).?;
    if (std.mem.findScalar(*const Things, x.by.items, things) != null) return e;
    // A created entity exists before it has a handle
    const is_new = !s.tree.has(e);
    errdefer if (is_new and x.refs == 0) s.forgetOne(e);
    const by = try s.byOf(things.id);
    if (is_new) try s.tree.add(s.a, e, by);
    errdefer if (is_new) s.tree.remove(e);
    {
        s.handles_lock.lock();
        defer s.handles_lock.unlock();
        try x.by.append(s.a, things);
    }
    for (x.waiting.items) |child| if (try s.parentNamed(child) == e) s.putUnder(child, e);
    x.waiting.clearAndFree(s.a);
    if (is_new) s.heard("", e, true);
    s.moved();
    return e;
}

/// Removes it for `things`. It's gone once nobody has it, and its children move to the top.
pub fn removeEntity(s: *Scene, things: *const Things, handle: W.GameHandle) error{OutOfMemory}!void {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    const e = e: {
        s.lock.lock();
        defer s.lock.unlock();
        const e = s.handles.get(key) orelse return;
        s.removeFrom(things, e);
        break :e e;
    };
    s.detached.waitOut(e);
    s.removeData(things, e);
}

/// Removes `things`' data of `e`, or everyone's once `e` is gone. Call with no lock held.
fn removeData(s: *Scene, things: ?*const Things, e: W.EntityId) void {
    while (true) {
        const x = x: {
            s.lock.lock();
            defer s.lock.unlock();
            const is_there = s.tree.has(e);
            for (s.data.items) |x| if ((!is_there or x.thing.things == things) and x.has(e)) {
                x.thing.ref();
                break :x x;
            }
            return;
        };
        defer x.thing.unref();
        x.remove(e);
    }
}

/// Data of an entity that's gone, with a reference.
fn lostData(s: *Scene) ?struct { *EntityData, W.EntityId } {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.data.items) |x| if (x.lost(&s.tree)) |e| {
        x.thing.ref();
        return .{ x, e };
    }
    return null;
}

/// Call when `handle`'s object is being freed. Its entity goes after `rounds` of `pipeline`, unless attached to another first.
pub fn detachHandle(s: *Scene, handle: W.GameHandle, pipeline: *const Phases.Pipeline, rounds: u32) error{OutOfMemory}!void {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    var is_lost = false;
    const e = e: {
        s.lock.lock();
        defer s.lock.unlock();
        const e = s.handles.get(key) orelse return;
        if (!s.tree.has(e)) return;
        if (s.created.contains(e)) {
            s.loseObject(e);
        } else if (s.detached.add(s.a, e, pipeline, rounds)) {
            s.dropHandle(e);
            s.markDetached(e) catch s.log.print(.err, "wraith.scene", "out of memory to say an entity is detached", .{});
        } else |_| {
            // Out of memory to wait for a new object
            s.drop(e);
            is_lost = true;
        }
        break :e e;
    };
    s.detached.waitOut(e);
    if (is_lost) {
        s.removeData(null, e);
        return error.OutOfMemory;
    }
    s.lock.lock();
    defer s.lock.unlock();
    s.forgetPut(e);
}

/// Call with the lock held.
pub fn markDetached(s: *Scene, e: W.EntityId) error{OutOfMemory}!void {
    var value: W.Detached = .{};
    const c = s.detached_type;
    const made = Stored.create(s.a, c, .at(c.unit, c.variant, c.type, &value)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => unreachable,
    };
    defer made.unref();
    try s.give(s.detached_ones, e, made);
}

/// Replaces any handle `e` had.
pub fn attachHandle(s: *Scene, e: W.EntityId, handle: W.GameHandle) error{ OutOfMemory, NotFound, Taken }!void {
    var looked: Key = .{ .s = s };
    defer looked.drop();
    const key = try looked.of(handle);
    {
        s.lock.lock();
        defer s.lock.unlock();
        if (e == game or !s.tree.has(e)) return error.NotFound;
        if (s.handles.get(key)) |other| {
            if (other == e) return;
            if (s.tree.has(other) or s.known.getPtr(other).?.refs > 0) return error.Taken;
            // Only asked for, never there
            s.forgetOne(other);
        }
        const copy = try s.a.dupe(u8, key);
        errdefer s.a.free(copy);
        try s.handles.ensureUnusedCapacity(s.a, 1);
        s.dropHandle(e);
        s.handles_lock.lock();
        defer s.handles_lock.unlock();
        s.known.getPtr(e).?.key = copy;
        s.handles.putAssumeCapacity(copy, e);
    }
    // Its old object can be freed after this
    s.detached.waitOut(e);
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(e)) return;
    s.detached.remove(e);
    s.take(s.detached_ones, e);
    s.forgetPut(e);
    if (s.created.contains(e)) s.putAgain(e) catch s.log.print(.err, "wraith.scene", "out of memory to edit entity {d} again", .{@backingInt(e)});
    for (s.readers.items) |x| x.want(e);
    for (s.kinds.values()) |k| for (k.appliers.items) |x| x.renew(e);
    s.moved();
}

/// Call with the lock held.
fn dropHandle(s: *Scene, e: W.EntityId) void {
    if (s.takeKey(e)) |key| s.a.free(key);
}

/// Like `dropHandle`, but the caller owns the key. Call with the lock held.
pub fn takeKey(s: *Scene, e: W.EntityId) ?[]const u8 {
    s.handles_lock.lock();
    defer s.handles_lock.unlock();
    const x = s.known.getPtr(e).?;
    const key = x.key orelse return null;
    x.key = null;
    _ = s.handles.remove(key);
    return key;
}

/// Forgets what was put on its object, which is gone. Call with the lock held.
fn forgetPut(s: *Scene, e: W.EntityId) void {
    for (s.readers.items) |x| if (x.attached.contains(e)) x.by.forget(x.handle.kind, e);
}

/// Removes detached entities the game didn't make again in time.
fn removeLate(s: *Scene) void {
    while (s.detached.late()) |e| {
        {
            s.lock.lock();
            defer s.lock.unlock();
            // Attached meanwhile
            if (s.known.getPtr(e) == null or s.known.getPtr(e).?.key != null) return;
            s.drop(e);
        }
        s.removeData(null, e);
    }
}

/// Call with the lock held.
fn removeFrom(s: *Scene, things: *const Things, e: W.EntityId) void {
    const x = s.known.getPtr(e).?;
    const i = std.mem.findScalar(*const Things, x.by.items, things) orelse return;
    if (x.by.items.len == 1) return if (s.created.contains(e)) s.loseObject(e) else s.drop(e);
    {
        s.handles_lock.lock();
        defer s.handles_lock.unlock();
        _ = x.by.orderedRemove(i);
    }
    if (i == 0 and !s.created.contains(e)) s.tree.setBy(e, s.byFound(x.by.items[0].id));
    for (s.readers.items) |r| if (r.thing.things == things) r.forget(e);
    s.forgetParts(things, e);
    s.moved();
}

/// Whether `things` added `e`, or makes its object. Under the lock.
pub fn isBy(s: *const Scene, e: W.EntityId, things: *const Things) bool {
    if (s.created.getPtr(e)) |x| if (x.made) |made| if (made.by.thing.things == things) return true;
    const x = s.known.getPtr(e) orelse return false;
    return std.mem.findScalar(*const Things, x.by.items, things) != null;
}

/// Removes everything `things` added, and forgets entities it only asked for.
pub fn leave(s: *Scene, things: *const Things) void {
    // Other plugins' data of them
    defer while (s.lostData()) |x| {
        x[0].remove(x[1]);
        x[0].thing.unref();
    }
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| {
        var at = k.starts.count();
        while (at > 0) {
            at -= 1;
            const x = k.starts.values()[at];
            if (x.by != things) continue;
            k.starts.swapRemoveAt(at);
            x.set.unref();
        }
    }
    var part = s.parts.count();
    while (part > 0) {
        part -= 1;
        s.partLeft(things, s.parts.keys()[part]);
    }
    var i = s.known.count();
    while (i > 0) {
        i = @min(i, s.known.count());
        if (i == 0) break;
        i -= 1;
        const e = s.known.keys()[i];
        const x = &s.known.values()[i];
        if (x.by.items.len == 0 and x.refs == 0 and x.asked == things) s.forgetOne(e) else s.removeFrom(things, e);
    }
}

/// Call with the lock held, then `isGone` without it.
pub fn drop(s: *Scene, e: W.EntityId) void {
    const created = s.created.getPtr(e);
    if (created) |x| if (x.made) |made| {
        // Its maker frees it
        if (s.takeKey(e)) |key| made.by.gone.appendAssumeCapacity(.{ .entity = e, .key = key });
        x.forgetMade();
    }
    if (s.tree.has(e)) {
        for (s.kinds.values()) |k| {
            if (k.driven.getPtr(e)) |x| {
                for (x.by.items) |d| {
                    if (d.value) |y| y.unref();
                    d.value = null;
                    d.gone = true;
                    d.thing.unref();
                }
                s.forgetDriven(k, e);
            }
            if (k.values.contains(e)) s.take(k, e);
            for ([_]*std.array_hash_map.Auto(W.EntityId, Set){ &k.sets, &k.written }) |sets| if (sets.fetchSwapRemove(e)) |was| {
                var x = was.value;
                x.deinit(s.a);
            }
            if (k.edits.fetchSwapRemove(e)) |was| was.value.unref();
            if (k.starts.fetchSwapRemove(e)) |was| was.value.set.unref();
            // A created entity that comes back is held as before
            if (created == null) {
                _ = k.held.swapRemove(e);
                _ = k.added_held.swapRemove(e);
            }
            if (k.under_held.fetchSwapRemove(e)) |was| was.value.unref();
        }
        for (s.readers.items) |x| {
            x.forget(e);
        }
        s.tree.remove(e);
        s.heard("", e, false);
        s.moved();
    }
    s.forgetOne(e);
}

/// Counts the entities `x` names, as an entity has it now. Call with the lock held.
fn refer(s: *Scene, x: *const Stored) void {
    for (x.entities) |e| if (s.known.getPtr(e)) |one| {
        one.refs += 1;
    }
}

/// Call when an entity no longer has `x`.
fn unrefer(s: *Scene, x: *const Stored) void {
    for (x.entities) |e| if (s.known.getPtr(e)) |one| {
        one.refs -|= 1;
        if (one.refs == 0 and !s.tree.has(e)) s.forgetOne(e);
    }
}

/// What `e`'s `Parent` names, there or not. Call with the lock held.
fn parentNamed(s: *Scene, e: W.EntityId) error{OutOfMemory}!?W.EntityId {
    const k = s.kinds.get("Wraith.Parent") orelse return null;
    const x = k.values.get(e) orelse return null;
    return x.entities[0];
}

/// Call with the lock held.
fn putUnder(s: *Scene, e: W.EntityId, parent: W.EntityId) void {
    s.tree.move(e, parent) catch {
        s.tree.move(e, game) catch {};
        const by = s.tree.links.get(e).?.by.raw;
        s.log.print(.err, if (by) |x| x.id else "wraith.scene", "entity {d} can't go there, it's already below it", .{@backingInt(e)});
    };
}

pub fn has(s: *Scene, e: W.EntityId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return s.tree.has(e);
}

/// Puts edits on, reads the game's values and updates queries, after each game update, on its thread.
pub fn tick(s: *Scene) void {
    const now = os.time.nanos();
    s.removeLate();
    s.applying.putOn();
    s.readGame(now);
    s.settleCameras() catch s.log.print(.err, "wraith.scene", "out of memory for a world's active camera", .{});
    s.time.tick(now);
    s.lockTimed();
    defer s.lock.unlock();
    defer s.reclaim();
    if (s.queries.items.len == 0) return;
    const span = usage.timing.begin(s.timed.queries);
    defer _ = span.end();
    for (s.queries.items) |x| x.make(now);
}

fn readGame(s: *Scene, now: u64) void {
    const span = usage.timing.begin(s.timed.reading);
    defer _ = span.end();
    s.readCached();
    s.writeFrames(now);
    // What was read now includes the writes
    s.lockTimed();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| {
        for (k.written.values()) |*x| x.deinit(s.a);
        k.written.clearRetainingCapacity();
    }
}

fn readCached(s: *Scene) void {
    if (!s.is_asking.swap(false, .acquire)) return;
    const span = usage.timing.begin(s.timed.cached);
    defer _ = span.end();
    s.lockTimed();
    s.ticks += 1;
    s.lock.unlock();
    while (s.nextToAsk()) |x| {
        const things = x.thing.things;
        defer things.finish();
        defer x.thing.unref();
        x.ask() catch s.log.print(.err, x.thing.things.id, "out of memory to read {s}", .{x.handle.component.name});
    }
}

/// Writes the next frame of live values, for components that are in use.
fn writeFrames(s: *Scene, now: u64) void {
    const span = usage.timing.begin(s.timed.live);
    defer _ = span.end();
    {
        s.lockTimed();
        defer s.lock.unlock();
        s.taking.clearRetainingCapacity();
        const beats = now -% s.beat_at >= s.beat_ns;
        if (beats) s.beat_at = now;
        for (s.kinds.values()) |k| {
            if (beats) k.live.beatOn();
            k.taking = if (k.queried > 0) .all else if (k.live.isWanted(&k.live.all)) .turns else .used;
            k.writing = k.live.isWanted(&k.live.wanted) or k.taking != .used;
            if (!k.writing) k.live.clear(s.epoch.load(.acquire));
        }
        for (s.readers.items) |x| if (x.isLive() and x.handle.kind.writing) {
            x.take(x.handle.kind.taking) catch {
                s.log.print(.err, x.thing.things.id, "out of memory to read {s}", .{x.handle.component.name});
                continue;
            };
            s.taking.append(s.a, x) catch break;
            x.thing.ref();
            x.thing.things.begin();
        }
        for (s.kinds.values()) |k| {
            k.next = null;
            var stride: usize = 0;
            var lists: []const list.Field = &.{};
            for (s.taking.items) |x| if (x.handle.kind == k) {
                stride = @max(stride, x.size());
                lists = x.handle.component.lists;
            }
            if (stride == 0) continue;
            k.next = k.live.begin(s.a, stride, lists) catch {
                s.log.print(.err, "wraith.scene", "out of memory to read {s}", .{k.name});
                continue;
            };
        }
    }
    defer for (s.taking.items) |x| letGo(x);
    // Directly into the frames, as poses are too big to copy
    for (s.taking.items) |x| x.readInto(x.handle.kind.next orelse continue) catch s.log.print(.err, x.thing.things.id, "out of memory to read {s}", .{x.handle.component.name});
    const writing = usage.timing.begin(s.timed.frames);
    defer _ = writing.end();
    s.lockTimed();
    defer s.lock.unlock();
    const epoch = s.epoch.load(.acquire);
    for (s.kinds.values()) |k| {
        const f = k.next orelse continue;
        k.next = null;
        // Skip readers that ended meanwhile
        for (s.taking.items) |x| if (x.handle.kind == k and std.mem.findScalar(*Reader, s.readers.items, x) != null) x.place(f);
        for (s.taking.items) |x| if (x.handle.kind == k) k.live.carry(f, x.carried.items);
        for (s.taking.items) |x| if (x.handle.kind == k and k.live.note(f, x.slots.items)) s.moved();
        k.live.finish(f, epoch);
    }
}

/// The next reader that maps this component, from `i` on, with a reference. Release with `letGo`.
pub fn nextOf(s: *Scene, k: *const Kind, entity: W.EntityId, writes: bool, i: *usize) ?*Reader {
    s.lock.lock();
    defer s.lock.unlock();
    const all = s.readers.items;
    while (i.* < all.len) {
        // Newest first
        const x = all[all.len - 1 - i.*];
        i.* += 1;
        if (x.handle.kind != k or !(if (writes) x.writes(entity) else x.attached.contains(entity))) continue;
        x.thing.ref();
        x.thing.things.begin();
        return x;
    }
    return null;
}

pub fn letGo(x: *Reader) void {
    const things = x.thing.things;
    x.thing.unref();
    things.finish();
}

/// Fields of `k` the game doesn't have, for `entity` if given, in `a`. Call with the lock held.
fn lacks(s: *const Scene, k: *const Kind, a: Allocator, entity: ?W.EntityId) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (k.lacking.items) |x| for (x.fields orelse continue) |f| try out.append(a, try a.dupe(u8, f));
    if (entity) |e| for (s.readers.items) |x| if (x.handle.kind == k) try x.lacks(a, e, &out);
    return out.items;
}

/// Whether a plugin hides all of it. Call with the lock held.
fn isHidden(k: *const Kind) bool {
    return for (k.lacking.items) |x| {
        if (x.fields == null) break true;
    } else false;
}

/// Whether anything writes `entity`'s `k`. Under the lock.
fn isWritten(s: *const Scene, k: *const Kind, entity: W.EntityId) bool {
    if (s.isOverridden(k)) return false;
    return for (s.readers.items) |x| {
        if (x.handle.kind == k and x.writes(entity)) break true;
    } else false;
}

/// Whether only its own override changes it.
pub fn isOverridden(s: *const Scene, k: *const Kind) bool {
    return k == s.poses or k == s.weighings;
}

pub fn canSet(s: *Scene, k: *const Kind, entity: W.EntityId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    const c = k.newest() orelse return false;
    return c.kind == .state or s.isWritten(k, entity);
}

/// Queues a write for when edits next go on. Recorded as `by`'s change if `was` is known. Call with the lock held.
fn queue(s: *Scene, a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId, was: ?dyn.Value, value: dyn.Value, by: *History.Pending) Error!void {
    if (!s.tree.has(entity)) return error.NotFound;
    if (!s.isWritten(k, entity)) return error.ReadOnly;
    const to = try k.hold(c, value);
    defer to.unref();
    if (was) |x| try s.edited(a, k, c, entity, x, to, by);
    const at = try s.setOf(k, entity);
    at.clear();
    to.ref();
    at.value = to;
}

/// The pending write for it. Call with the lock held.
fn setOf(s: *Scene, k: *Kind, entity: W.EntityId) error{OutOfMemory}!*Set {
    const at = try k.sets.getOrPut(s.a, entity);
    if (!at.found_existing) at.value_ptr.* = .{};
    return at.value_ptr;
}

/// Records an edit. Leaves out changes the game made itself. Under the lock.
fn edited(s: *Scene, a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId, was: dyn.Value, to: *Stored, by: *History.Pending) Error!void {
    const now = try k.hold(c, was);
    defer now.unref();
    if (Stored.same(now, to)) {
        // The game rounded the edit away, so there's none now
        const x = k.edits.get(entity) orelse return;
        const start = try k.without(a, c, now, x);
        defer start.unref();
        if (Stored.same(start, to)) k.edits.fetchSwapRemove(entity).?.value.unref();
        return;
    }
    const what: History.What = .{ .system = &s.games, .of = .{ .component = .{ .kind = k, .entity = entity } } };
    const last = by.get(what);
    defer if (last) |x| x.unref();
    const from = if (last) |x| try k.without(a, c, now, .{ .from = x.before.?, .to = x.after.? }) else blk: {
        now.ref();
        break :blk now;
    };
    defer from.unref();
    try by.note(what, .{ .before = from, .after = to }, true);
    s.prune(by);
    const at = try k.edits.getOrPut(s.a, entity);
    errdefer if (!at.found_existing) {
        _ = k.edits.swapRemove(entity);
    }
    const start = if (at.found_existing) try k.without(a, c, now, at.value_ptr.*) else blk: {
        now.ref();
        break :blk now;
    };
    if (at.found_existing) at.value_ptr.unref();
    to.ref();
    at.value_ptr.* = .{ .from = start, .to = to };
    if (Stored.same(start, to)) k.edits.fetchSwapRemove(entity).?.value.unref();
}

/// Forgets changes to entities that are gone, once there are many. Call with the lock held.
fn prune(s: *Scene, by: *History.Pending) void {
    if (!by.isMany()) return;
    for ([_]*History.System{ &s.state, &s.games }) |x| by.forget(x, s, struct {
        fn isGone(in: *Scene, of: History.Of) bool {
            return !in.tree.has(of.component.entity) and !in.created.contains(of.component.entity);
        }
    }.isGone);
}

/// Sets the game's value, as a plugin does.
pub fn setGames(s: *Scene, k: *Kind, c: *const Component, entity: W.EntityId, value: dyn.Value, by: *History.Pending) Error!void {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    var was = if (s.isWritten(k, entity)) try gamesSet(a, k, c, entity) else null;
    // Not read lately, but still edited
    if (was == null) if (k.edits.get(entity)) |x| {
        was = try x.to.as(a, c);
    }
    return s.queue(a, k, c, entity, was, value, by);
}

/// The game's value with what's set, but without drives. Call with the lock held, in a view.
pub fn gamesSet(a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId) error{OutOfMemory}!?dyn.Value {
    if (k.driven.get(entity)) |d| if (d.game) |g| if (try heldOn(a, k, c, entity, g)) |x| return x;
    return pendingOf(a, k, c, entity);
}

/// `raw`, the game's own value, with its held edit. Call with the lock held.
fn heldOn(a: Allocator, k: *const Kind, c: *const Component, entity: W.EntityId, raw: *Stored) error{OutOfMemory}!?dyn.Value {
    const now = try raw.as(a, c) orelse return null;
    const x = k.edits.get(entity) orelse return now;
    return switch (k.held.get(entity) orelse .once) {
        .pinned => try x.to.as(a, c),
        // The game may not have recomputed it since
        .onTop => if (Stored.same(raw, x.to)) now else try x.on(a, c, now),
        else => now,
    };
}

/// Puts back the game's value from before its edits, as a change in `by`.
pub fn letGoOf(s: *Scene, k: *Kind, c: *const Component, entity: W.EntityId, by: *History.Pending) Error!void {
    if (c.kind == .state) return s.backToStart(k, entity, by);
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const x = k.edits.get(entity) orelse return;
    const now = (try pendingOf(a, k, c, entity) orelse try x.to.as(a, c)) orelse return;
    const start = try startOf(a, k, c, entity, now) orelse return;
    try s.queue(a, k, c, entity, now, start, by);
    try s.holdAs(k, entity, null);
}

/// Puts the game's own values back. Runs before each update, on its thread.
pub fn ticking(s: *Scene) void {
    s.applying.takeOff();
}

/// The newest that writes `entity`'s value, with a reference. Release with `letGo`.
pub fn writerOf(s: *Scene, k: *const Kind, entity: W.EntityId) ?*Reader {
    var i: usize = 0;
    return s.nextOf(k, entity, true, &i);
}

/// The newest with `entity`'s value whose edits `d` puts on, with a reference. Release with `letGo`.
pub fn readerBy(s: *Scene, k: *const Kind, entity: W.EntityId, d: *const Applying) ?*Reader {
    s.lock.lock();
    defer s.lock.unlock();
    var i = s.readers.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.readers.items[i];
        if (x.handle.kind != k or x.by != d or !x.attached.contains(entity)) continue;
        x.thing.ref();
        x.thing.things.begin();
        return x;
    }
    return null;
}

pub fn isHeldUnedited(s: *Scene, k: *const Kind, entity: W.EntityId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return k.held.contains(entity) and !k.edits.contains(entity) and !k.driven.contains(entity);
}

/// Holds a value set before the game's own, `now`, was known. Has references. Null if it was edited meanwhile or nothing changes.
pub fn holdSet(s: *Scene, k: *Kind, c: *const Component, entity: W.EntityId, now: dyn.Value, to: dyn.Value) error{OutOfMemory}!?Holding {
    const from = k.hold(c, now) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer from.unref();
    const end = k.hold(c, to) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer end.unref();
    if (Stored.same(from, end)) return null;
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity) or !k.held.contains(entity) or k.driven.contains(entity)) return null;
    const at = try k.edits.getOrPut(s.a, entity);
    if (at.found_existing) return null;
    from.ref();
    end.ref();
    at.value_ptr.* = .{ .from = from, .to = end };
    return s.holdingOf(k, entity);
}

/// Whether its edit stays on through the game's update. Under the lock.
pub fn staysOn(_: *const Scene, k: *const Kind, entity: W.EntityId) bool {
    if (!k.edits.contains(entity) or k.driven.contains(entity)) return false;
    return (k.held.get(entity) orelse .once) == .once;
}

/// An edit to put on the game's value: `to` itself, or the change from `from` to `to`.
pub const Holding = struct {
    held: W.Held,
    from: ?*Stored,
    to: *Stored,

    /// A drive that doesn't know the game's value yet.
    keeps: bool = false,

    pub fn unref(x: Holding) void {
        if (x.from) |y| y.unref();
        x.to.unref();
    }

    /// `now`, the game's value, with the edit, in `a`. Unchanged if it can't be converted.
    pub fn on(x: Holding, a: Allocator, c: *const Component, now: dyn.Value) error{OutOfMemory}!dyn.Value {
        const to = try x.to.as(a, c) orelse return now;
        if (x.held == .pinned or x.from == null) return to;
        return Difference.of(a, now, try x.from.?.as(a, c) orelse return now, to);
    }
};

/// The newest drive's value, or else the held edit, with a reference. Under the lock.
pub fn holdingOf(_: *const Scene, k: *Kind, entity: W.EntityId) ?Holding {
    if (k.driven.get(entity)) |d| {
        var i = d.by.items.len;
        while (i > 0) {
            i -= 1;
            const to = d.by.items[i].value orelse continue;
            to.ref();
            return .{ .held = .pinned, .from = null, .to = to, .keeps = d.game == null };
        }
    }
    const held = k.held.get(entity) orelse return null;
    const x = k.edits.get(entity) orelse return null;
    x.ref();
    return .{ .held = held, .from = x.from, .to = x.to };
}

/// Null uses what its `add` said. Call with the lock held.
pub fn holdAs(s: *Scene, k: *Kind, entity: W.EntityId, held: ?W.Held) error{OutOfMemory}!void {
    const to = held orelse k.added_held.get(entity) orelse .once;
    if (to == .once) if (k.under_held.fetchSwapRemove(entity)) |x| x.value.unref();
    if (to == .once) {
        _ = k.held.swapRemove(entity);
        return;
    }
    try k.held.put(s.a, entity, to);
}

/// Like `holdAs`, but keeps the current value: pinned here, or following the game from here. A change in `by` if undo needs it. Call with the lock held.
pub fn holdFromNow(s: *Scene, k: *Kind, c: *const Component, entity: W.EntityId, held: ?W.Held, by: *History.Pending) Error!void {
    const to = held orelse k.added_held.get(entity) orelse .once;
    const was = k.held.get(entity) orelse .once;
    if (to != was and !k.driven.contains(entity)) if (k.edits.get(entity)) |x| {
        const room = try s.scratch.take();
        defer s.scratch.give(room);
        const a = room.arena.allocator();
        x.ref();
        defer x.unref();
        const raw: ?dyn.Value = if (k.under_held.get(entity)) |y| try y.as(a, c) else null;
        if (to == .pinned) {
            // As far from the game's value as before, so undo has nothing new
            const from = if (was == .onTop) raw else if (try pendingOf(a, k, c, entity)) |now| try x.off(a, c, now) else null;
            if (from) |y| try pinAt(k, c, entity, y, try x.on(a, c, y));
        } else if (to == .onTop and was == .pinned) {
            // From where it would jump to
            if (raw) |now| try s.edited(a, k, c, entity, try x.on(a, c, now), x.to, by);
        }
    }
    try s.holdAs(k, entity, held);
}

/// Makes its edit go from `from` to `to`. Call with the lock held.
fn pinAt(k: *Kind, c: *const Component, entity: W.EntityId, from: dyn.Value, to: dyn.Value) Error!void {
    const start = try k.hold(c, from);
    errdefer start.unref();
    const end = try k.hold(c, to);
    const at = k.edits.getPtr(entity).?;
    at.unref();
    at.* = .{ .from = start, .to = end };
}

pub fn keepUnder(s: *Scene, k: *Kind, entity: W.EntityId, c: *const Component, now: dyn.Value) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    const held = k.held.get(entity) orelse return;
    if (k.driven.contains(entity)) return;
    const x = k.edits.get(entity) orelse return;
    const made = k.hold(c, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return,
    };
    errdefer made.unref();
    // Still ours, so the game hasn't recomputed it
    if (held == .pinned and Stored.same(made, x.to)) return made.unref();
    const at = try k.under_held.getOrPut(s.a, entity);
    if (at.found_existing) at.value_ptr.*.unref();
    at.value_ptr.* = made;
}

/// Holds edits as `add` says. Call with the lock held.
pub fn addHeld(s: *Scene, k: *Kind, entity: W.EntityId, held: W.Held) error{OutOfMemory}!void {
    if (held == .once) _ = k.added_held.swapRemove(entity) else try k.added_held.put(s.a, entity, held);
    // Made again, it stays held as before
    if (s.created.contains(entity) and k.edits.contains(entity)) return;
    try s.holdAs(k, entity, held);
}

/// How its edits are held. Null without any. Call with the lock held.
pub fn heldOf(_: *const Scene, k: *const Kind, entity: W.EntityId) ?W.Held {
    if (!k.edits.contains(entity)) return null;
    return k.held.get(entity) orelse .once;
}

/// Like `Wraith.Scene.holdNamed`.
pub fn holdNamed(s: *Scene, entity: W.EntityId, component: []const u8, held: ?W.Held, by: *History.Pending) Error!void {
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity)) return error.NotFound;
    const k = s.kinds.get(component) orelse return error.NotFound;
    const c = k.newest() orelse return error.NotFound;
    if (c.kind == .state) return error.ReadOnly;
    try s.holdFromNow(k, c, entity, held, by);
}

fn backToStart(s: *Scene, k: *Kind, entity: W.EntityId, by: *History.Pending) Error!void {
    s.lock.lock();
    defer s.lock.unlock();
    const to = if (k.starts.get(entity)) |x| x.set else null;
    if (!s.tree.has(entity)) return error.NotFound;
    if (to == null and k.wasSet(entity) == null) return;
    try s.check(k, entity);
    // `delete` removes what an entity is made from
    if (to == null and k.newest().?.is_made_from) return error.ReadOnly;
    return s.change(k, entity, to, by);
}

/// Like `Wraith.Scene.letGoNamed`.
pub fn letGoNamed(s: *Scene, entity: W.EntityId, component: []const u8, by: *History.Pending) Error!void {
    const k = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        break :blk s.kinds.get(component) orelse return error.NotFound;
    };
    return s.letGoOf(k, k.newest() orelse return error.NotFound, entity, by);
}

/// Logs why, and lets go of a held edit.
pub fn cantPut(s: *Scene, w: *Reader, p: *const Applying.Put, err: anyerror) void {
    const why = rt.explanation(w.thing.things.tasks.runtime, err);
    const reason = if (err == error.NotFound and p.what == .set) "it has none right now" else if (why.len > 0) why else @errorName(err);
    if (p.what != .holding) return s.log.print(.err, w.thing.things.id, "can't set {s} of entity {d}: {s}", .{ p.kind.name, @backingInt(p.entity), reason });
    s.log.print(.err, w.thing.things.id, "can't hold {s} of entity {d}, so it's let go: {s}", .{ p.kind.name, @backingInt(p.entity), reason });
    s.lock.lock();
    defer s.lock.unlock();
    _ = p.kind.held.swapRemove(p.entity);
}

pub fn cantPutBack(s: *Scene, w: *Reader, k: *const Kind, entity: W.EntityId, err: anyerror) void {
    const why = rt.explanation(w.thing.things.tasks.runtime, err);
    s.log.print(.err, w.thing.things.id, "can't put {s} of entity {d} back: {s}", .{ k.name, @backingInt(entity), if (why.len > 0) why else @errorName(err) });
}

pub fn applyingOf(s: *Scene, phases: *Phases, span: Applying.Span) error{OutOfMemory}!*Applying {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.applyings.items) |d| if (d.span.?.is(span)) return d;
    try s.applyings.ensureUnusedCapacity(s.a, 1);
    const d = try s.a.create(Applying);
    d.* = .{ .scene = s, .span = span, .going = .{ .arena = .init(s.a) } };
    s.applyings.appendAssumeCapacity(d);
    d.follow(phases);
    return d;
}

/// Components of `entity` whose edits `d` puts on, in `a`.
pub fn kindsBy(s: *Scene, a: Allocator, d: *const Applying, entity: W.EntityId) error{OutOfMemory}![]const *Kind {
    var out: std.ArrayList(*Kind) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.readers.items) |x| if (x.by == d and x.attached.contains(entity) and std.mem.findScalar(*Kind, out.items, x.handle.kind) == null) try out.append(a, x.handle.kind);
    return out.items;
}

/// What puts on `entity`'s edits. Null if nothing writes it. Call with the lock held.
pub fn putBy(s: *const Scene, k: *const Kind, entity: W.EntityId) ?*Applying {
    var i = s.readers.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.readers.items[i];
        if (x.handle.kind == k and x.writes(entity)) return x.by;
    }
    return null;
}

/// Collects what `d` has to put on: held edits, drives, set values, and dropped edits still on.
pub fn gather(s: *Scene, d: *Applying, g: *Applying.Going) error{OutOfMemory}!void {
    const out = &g.puts;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| {
        if (k.edits.count() == 0 and k.driven.count() == 0) continue;
        const c = k.newest() orelse continue;
        if (c.kind == .state) continue;
        // Not all of `held`, which can have thousands of unedited entities
        for ([_][]const W.EntityId{ k.driven.keys(), k.edits.keys() }, 0..) |all, i| for (all) |e| {
            if (!g.has(e) or (i == 1 and (k.driven.contains(e) or !k.held.contains(e))) or s.putBy(k, e) != d) continue;
            try out.ensureUnusedCapacity(s.a, 1);
            const x = s.holdingOf(k, e) orelse continue;
            out.appendAssumeCapacity(.{ .kind = k, .entity = e, .what = .{ .holding = x } });
        }
    }
    const held = out.items.len;
    for (s.kinds.values()) |k| {
        var i = k.sets.count();
        while (i > 0) {
            i -= 1;
            const e = k.sets.keys()[i];
            if (!g.has(e) or s.detached.has(e)) continue;
            const by = s.putBy(k, e);
            // Its components can arrive after its object
            if (by == null and s.created.contains(e)) continue;
            // Dropped if nothing writes it
            if (by != d and (by != null or d != &s.applying)) continue;
            try out.ensureUnusedCapacity(s.a, 1);
            const at = try k.written.getOrPut(s.a, e);
            if (!at.found_existing) at.value_ptr.* = .{};
            try at.value_ptr.add(s.a, &k.sets.values()[i]);
            var x = k.sets.values()[i];
            k.sets.swapRemoveAt(i);
            const is_held = for (out.items[0..held]) |p| {
                if (p.kind == k and p.entity == e) break true;
            } else false;
            // A held edit includes it. If let go, the game's own value is put back instead
            if (is_held or by == null or (!k.edits.contains(e) and d.entries.contains(.{ .kind = k, .entity = e }))) x.deinit(s.a) else out.appendAssumeCapacity(.{ .kind = k, .entity = e, .what = .{ .set = x } });
        }
    }
    for (d.entries.keys(), d.entries.values()) |key, x| {
        const k, const e = .{ key.kind, key.entity };
        if (!g.has(e)) continue;
        const is_in = for (out.items) |p| {
            if (p.kind == k and p.entity == e) break true;
        } else false;
        if (is_in or s.putBy(k, e) != d) continue;
        try out.ensureUnusedCapacity(s.a, 1);
        if (x.on) {
            if (!s.staysOn(k, e)) out.appendAssumeCapacity(.{ .kind = k, .entity = e, .what = .gone });
        } else if (s.staysOn(k, e)) {
            const edit_ = k.edits.get(e).?;
            edit_.ref();
            out.appendAssumeCapacity(.{ .kind = k, .entity = e, .what = .{ .stays = edit_ } });
        }
    }
}

/// Saves the game's value from before it was driven.
pub fn keepGames(s: *Scene, k: *Kind, entity: W.EntityId, c: *const Component, now: dyn.Value) error{OutOfMemory}!void {
    const made = k.hold(c, now) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return,
    };
    s.lock.lock();
    defer s.lock.unlock();
    const d = k.driven.getPtr(entity) orelse return made.unref();
    if (d.game != null) return made.unref();
    d.game = made;
}

/// Call after a write, to read its cached value again.
pub fn wrote(s: *Scene, k: *const Kind, entity: W.EntityId) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.readers.items) |x| if (x.handle.kind == k) x.want(entity);
}

/// Call when something asks for the value, so it's read if it hasn't been. Call with the lock held.
pub fn asks(s: *Scene, k: *const Kind, entity: W.EntityId) void {
    if (k.unread.load(.acquire) == 0) return;
    for (s.readers.items) |x| if (x.handle.kind == k) x.asks(entity);
}

/// The next reader to ask, with a reference, once per tick. Finish with `Things.finish`.
fn nextToAsk(s: *Scene) ?*Reader {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.readers.items) |x| if (x.wanted.count() > 0) {
        if (x.asked == s.ticks) continue;
        x.asked = s.ticks;
        x.thing.ref();
        x.thing.things.begin();
        return x;
    }
    return null;
}

/// Sets the game's value, or none, as its plugin read it. Call with the lock held.
pub fn give(s: *Scene, k: *Kind, entity: W.EntityId, to: ?*Stored) error{OutOfMemory}!void {
    const x = to orelse return s.take(k, entity);
    if (Stored.same(k.values.get(entity), x)) return;
    try s.put(k, entity, x);
    if (entity == game or !std.mem.eql(u8, k.name, "Wraith.Parent")) return;
    const parent = x.entities[0];
    if (s.tree.has(parent)) return s.putUnder(entity, parent);
    s.tree.move(entity, game) catch {};
    if (s.known.getPtr(parent)) |one| try one.waiting.append(s.a, entity);
}

/// Call with the lock held.
pub fn take(s: *Scene, k: *Kind, entity: W.EntityId) void {
    const was = k.values.get(entity) orelse return;
    s.unrefer(was);
    _ = k.values.remove(entity, s.epoch.load(.acquire));
    s.heard(k.name, entity, false);
    if (std.mem.eql(u8, k.name, "Wraith.Parent")) s.tree.move(entity, game) catch {};
    s.touch(k, true);
    k.tell();
}

/// Gives each world its newest pushed camera. Needed every update, as entities can change worlds.
fn settleCameras(s: *Scene) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    // No longer a world, so it has none
    while (blk: {
        var all = s.active_cameras.values.each();
        break :blk while (all.next()) |one| {
            if (one[0] != game and !s.worlds.values.contains(one[0])) break one[0];
        } else null;
    }) |e| s.take(s.active_cameras, e);
    try s.settleCamera(game);
    var all = s.worlds.values.each();
    while (all.next()) |one| if (one[0] != game) try s.settleCamera(one[0]);
}

/// Call with the lock held.
fn settleCamera(s: *Scene, world: W.EntityId) error{OutOfMemory}!void {
    const k = s.active_cameras;
    const now = s.cameras.find(.{ s, world }, struct {
        fn fits(in: struct { *Scene, W.EntityId }, camera_: W.EntityId) bool {
            return in[0].tree.has(camera_) and in[0].worldEntity(camera_) == in[1];
        }
    }.fits) orelse return s.take(k, world);
    if (k.values.get(world)) |was| if (was.entities[0] == now) return;
    var value: W.ActiveCamera = .{ .camera = now };
    const c = s.active_camera;
    const made = Stored.create(s.a, c, .at(c.unit, c.variant, c.type, &value)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => unreachable,
    };
    defer made.unref();
    try s.give(k, world, made);
}

/// The shown camera's view, as of the last game update.
pub fn camera(s: *Scene) ?W.Camera {
    const pushed = s.cameras.get() orelse return null;
    s.lock.lock();
    defer s.lock.unlock();
    const k = s.kinds.get("Wraith.Camera") orelse return null;
    const c = k.newest() orelse return null;
    const instead: ?W.EntityId = if (s.active_camera_overrides.values.get(s.worldEntity(pushed))) |x| (if (x.entities.len > 0) x.entities[0] else null) else null;
    // Read both, so either is ready when it's shown
    const game_one = k.live.read(pushed);
    const one = (if (instead) |e| k.live.read(e) else null) orelse game_one orelse return null;
    const room = s.scratch.take() catch return null;
    defer s.scratch.give(room);
    return @as(*const W.Camera, @ptrCast(@alignCast(((Stored.converted(room.arena.allocator(), one.value, c) catch return null) orelse return null).ptr))).*;
}

/// Moves cameras' pinned places, and all that's saved for added ones. Not undoable. Game thread only.
pub fn moveCameras(s: *Scene, by: Vec3d) Error!void {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    const places = s.kinds.get("Wraith.Transform") orelse return;
    const c = places.newest() orelse return;
    const added = s.kinds.get("Wraith.AddedCamera");
    const cameras = s.kinds.get("Wraith.Camera") orelse return;
    for (places.edits.keys(), places.edits.values()) |entity, *x| {
        const is_pinned = places.held.get(entity) == .pinned and s.isRead(cameras, entity);
        if (!is_pinned and !s.isAdded(added, entity)) continue;
        try movePlace(a, places, c, &x.from, by);
        try movePlace(a, places, c, &x.to, by);
    }
    for (places.driven.keys(), places.driven.values()) |entity, *x| if (s.isAdded(added, entity)) if (x.game) |*at| try movePlace(a, places, c, at, by);
    for (s.applyings.items) |d| for (d.entries.keys(), d.entries.values()) |key, *x| {
        if (key.kind != places or !s.isAdded(added, key.entity)) continue;
        try movePlace(a, places, c, &x.was, by);
        try movePlace(a, places, c, &x.with, by);
        if (x.left) |*at| try movePlace(a, places, c, at, by);
    }
}

/// Call with the lock held.
fn isAdded(s: *const Scene, added: ?*Kind, entity: W.EntityId) bool {
    return s.isRead(added orelse return false, entity);
}

/// `at` is a `Wraith.Transform`. Call with the lock held.
fn movePlace(a: Allocator, places: *Kind, c: *const Component, at: **Stored, by: Vec3d) Error!void {
    const was = try at.*.as(a, c) orelse return;
    var to = @as(*const W.Transform, @ptrCast(@alignCast(was.ptr))).*;
    to.position = to.position.add(by);
    const made = try places.hold(c, .at(c.unit, c.variant, c.type, &to));
    at.*.unref();
    at.* = made;
}

/// Call with the lock held.
fn isRead(s: *const Scene, k: *const Kind, entity: W.EntityId) bool {
    return for (s.readers.items) |x| {
        if (x.handle.kind == k and x.attached.contains(entity)) break true;
    } else false;
}

/// Like `Wraith.Scene.drawnFrom`: its world's `ActiveCameraOverride` if it's that world's active camera.
pub fn drawnFrom(s: *Scene, camera_: W.EntityId) W.EntityId {
    s.lock.lock();
    defer s.lock.unlock();
    const world = s.worldEntity(camera_);
    const active = s.active_cameras.values.get(world) orelse return camera_;
    if (active.entities.len == 0 or active.entities[0] != camera_) return camera_;
    const instead = s.active_camera_overrides.values.get(world) orelse return camera_;
    if (instead.entities.len == 0 or !s.tree.has(instead.entities[0])) return camera_;
    return instead.entities[0];
}

/// Like `Wraith.Scene.pose`. Temporary memory comes from `a`.
pub fn pose(s: *Scene, a: Allocator, entity: W.EntityId, bones: []math.Mat4d) error{OutOfMemory}!bool {
    const posed = try s.posedOf(a, entity) orelse return false;
    defer posed.drop();
    const chains = posed.override.chains.slice();
    // `once` edits are already the game's where its `Pose` is applied
    const which: posing.Which = if (s.poses.written_by == 0 and try s.isNewPose(entity, posed.generation)) .all else .lasting;
    const is_edited = try posing.apply(a, posed.bones, posed.override.bones.slice(), bones, which);
    if (chains.len == 0) return is_edited;
    return try s.solveIk(a, entity, posed.bones, chains, bones, s.poses.written_by == 0) or is_edited;
}

/// Like `Wraith.Scene.played`. Temporary memory comes from `a`.
pub fn played(s: *Scene, a: Allocator, entity: W.EntityId, play: W.AnimationPlay) error{OutOfMemory}!f64 {
    const at = s.unlooped(entity, play);
    const length = try s.lengthOf(a, entity, play.clip) orelse return at;
    if (length <= 0) return 0;
    // Dragged to its end, it stays there
    if (at == length) return at;
    return if (play.loops) @mod(at, length) else std.math.clamp(at, 0, length);
}

pub fn weightOf(s: *Scene, entity: W.EntityId, play: W.AnimationPlay) f64 {
    const weight = std.math.clamp(play.weight, 0, 1);
    return if (play.blendIn > 0) weight * std.math.clamp(s.unlooped(entity, play) / play.blendIn, 0, 1) else weight;
}

/// Seconds `play` has run, ignoring its clip's length.
fn unlooped(s: *Scene, entity: W.EntityId, play: W.AnimationPlay) f64 {
    const since: f64 = if (play.since.get()) |t| s.time.secondsBy(entity, play.source) - t else 0;
    return play.at + since * play.rate;
}

/// In seconds. Null if the entity doesn't have the clip.
fn lengthOf(s: *Scene, a: Allocator, entity: W.EntityId, clip: W.PartId) error{OutOfMemory}!?f64 {
    const stored = held: {
        s.lock.lock();
        defer s.lock.unlock();
        s.asks(s.animation_clip_sets, entity);
        const x = s.animation_clip_sets.values.get(entity) orelse return null;
        x.ref();
        break :held x;
    };
    defer stored.unref();
    const clips: *const W.AnimationClips = @ptrCast(@alignCast((try stored.as(a, s.animation_clips) orelse return null).ptr));
    for (clips.clips.slice()) |c| if (c.id == clip) return c.length;
    return null;
}

/// An entity's blend shapes and their override, valid until it's dropped.
const Blend = struct {
    held: [2]*Stored,
    shapes: []const W.BlendShape,
    edits: []const W.BlendShapeOverride,

    pub fn drop(b: *const Blend) void {
        for (b.held) |x| x.unref();
    }
};

/// Null if it has none. `a` must outlive it.
pub fn blendOf(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}!?Blend {
    const shapes, const override = held: {
        s.lock.lock();
        defer s.lock.unlock();
        const override = s.blend_shapes_overrides.values.get(entity) orelse return null;
        const shapes = s.blend_shape_sets.values.get(entity) orelse return null;
        override.ref();
        shapes.ref();
        break :held .{ shapes, override };
    };
    var made: Blend = .{ .held = .{ shapes, override }, .shapes = &.{}, .edits = &.{} };
    errdefer made.drop();
    const shapes_as = try shapes.as(a, s.blend_shapes);
    const override_as = try override.as(a, s.blend_shapes_override);
    if (shapes_as == null or override_as == null) {
        made.drop();
        return null;
    }
    made.shapes = @as(*const W.BlendShapes, @ptrCast(@alignCast(shapes_as.?.ptr))).shapes.slice();
    made.edits = @as(*const W.BlendShapesOverride, @ptrCast(@alignCast(override_as.?.ptr))).shapes.slice();
    return made;
}

/// Like `Wraith.Scene.bakeIk`, in `a`.
pub fn bakeIk(s: *Scene, a: Allocator, entity: W.EntityId, tip: W.PartId) error{ OutOfMemory, NotFound }![]const W.BoneOverride {
    const posed = try s.posedOf(a, entity) orelse return error.NotFound;
    defer posed.drop();
    const chains = posed.override.chains.slice();
    for (chains) |*c| {
        if (c.tip == tip) break;
    } else return error.NotFound;
    const turns = copied: {
        s.lock.lock();
        defer s.lock.unlock();
        break :copied try a.dupe(ik.Turn, (s.ik_turns.get(entity) orelse return error.NotFound).items);
    };
    return ik.baked(a, posed.override.bones.slice(), turns, tip);
}

/// Where `bone` was before the chain ending at `tip` was last solved.
pub fn beforeIk(s: *Scene, entity: W.EntityId, tip: W.PartId, bone: W.PartId) ?math.Mat4d {
    s.lock.lock();
    defer s.lock.unlock();
    for ((s.ik_turns.get(entity) orelse return null).items) |*t| if (t.tip == tip and t.bone == bone) return t.from;
    return null;
}

/// Solves `chains` on world-space `bones`. `is_last` records it for `bakeIk`. Temporary memory comes from `a`.
pub fn solveIk(s: *Scene, a: Allocator, entity: W.EntityId, skeleton: []const W.Bone, chains: []const W.IkChain, bones: []math.Mat4d, is_last: bool) error{OutOfMemory}!bool {
    var turns: std.ArrayList(ik.Turn) = .empty;
    var solving: IkSolvers.Solving = .{ .scene = s, .entity = entity };
    solving.begin();
    defer solving.end();
    const any = try ik.apply(a, &solving, skeleton, chains, bones, &turns);
    if (is_last) try s.noteTurns(entity, turns.items);
    return any;
}

/// The game's value now with edits, read on this thread. In `a`, as `c`'s type.
fn valueNow(s: *Scene, a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId) error{OutOfMemory}!?dyn.Value {
    var i: usize = 0;
    while (s.nextOf(k, entity, false, &i)) |x| {
        defer letGo(x);
        const seen = x.seenOf(k, entity);
        defer if (seen) |y| y.unref();
        const now = try x.now(a, entity) orelse continue;
        const y = seen orelse return Stored.converted(a, now, c);
        const was = dyn.copy.copy(a, y.value, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        return Stored.converted(a, was.value, c);
    }
    return null;
}

/// In the game's world.
pub fn transformNow(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}!?W.Transform {
    const x = try s.valueNow(a, s.transforms, s.transform_type, entity) orelse return null;
    return @as(*const W.Transform, @ptrCast(@alignCast(x.ptr))).*;
}

/// Where a bone is posed now, in the game's world.
pub fn boneNow(s: *Scene, a: Allocator, entity: W.EntityId, part: W.PartId) error{OutOfMemory}!?math.Mat4d {
    const skeleton = held: {
        s.lock.lock();
        defer s.lock.unlock();
        const x = s.skeletons.values.get(entity) orelse return null;
        x.ref();
        break :held x;
    };
    defer skeleton.unref();
    const bones: *const W.Skeleton = @ptrCast(@alignCast((try skeleton.as(a, s.skeleton) orelse return null).ptr));
    const i = for (bones.bones.slice(), 0..) |*b, i| {
        if (b.id == part) break i;
    } else return null;
    const x = try s.valueNow(a, s.poses, s.pose_type, entity) orelse return null;
    const all = @as(*const W.Pose, @ptrCast(@alignCast(x.ptr))).bones.items();
    return if (i < all.len) all[i] else null;
}

/// An entity's pose data, valid until it's dropped.
const Posed = struct {
    skeleton: *Stored,
    stored: *Stored,
    bones: []const W.Bone,
    override: *const W.SkeletonOverride,
    generation: u64,

    pub fn drop(p: *const Posed) void {
        p.skeleton.unref();
        p.stored.unref();
    }
};

/// Null if it isn't posed. `a` must outlive it.
pub fn posedOf(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}!?Posed {
    const skeleton, const found = held: {
        s.lock.lock();
        defer s.lock.unlock();
        const found = s.skeleton_overrides.values.found(entity) orelse return null;
        const skeleton = s.skeletons.values.get(entity) orelse return null;
        found.stored.ref();
        skeleton.ref();
        break :held .{ skeleton, found };
    };
    const override = found.stored;
    errdefer skeleton.unref();
    errdefer override.unref();
    const skeleton_as = try skeleton.as(a, s.skeleton);
    const override_as = try override.as(a, s.skeleton_override);
    if (skeleton_as == null or override_as == null) {
        skeleton.unref();
        override.unref();
        return null;
    }
    const skeleton_now: *const W.Skeleton = @ptrCast(@alignCast(skeleton_as.?.ptr));
    const override_now: *const W.SkeletonOverride = @ptrCast(@alignCast(override_as.?.ptr));
    return .{ .skeleton = skeleton, .stored = override, .bones = skeleton_now.bones.slice(), .override = override_now, .generation = found.generation };
}

/// True the first time it's posed with `generation`.
pub fn isNewPose(s: *Scene, entity: W.EntityId, generation: u64) error{OutOfMemory}!bool {
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.posed_at.contains(entity)) {
        // Drop unused ones, so there's at most one more than in use
        var i = s.posed_at.count();
        while (i > 0) {
            i -= 1;
            if (!s.skeleton_overrides.values.contains(s.posed_at.keys()[i])) s.posed_at.swapRemoveAt(i);
        }
    }
    const was = try s.posed_at.fetchPut(s.a, entity, generation);
    return if (was) |x| x.value != generation else true;
}

fn noteTurns(s: *Scene, entity: W.EntityId, turns: []const ik.Turn) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.ik_turns.contains(entity)) {
        // Reuse removed ones, so there's at most one more than in use
        var i = s.ik_turns.count();
        while (i > 0) {
            i -= 1;
            if (s.skeleton_overrides.values.contains(s.ik_turns.keys()[i])) continue;
            s.ik_turns.values()[i].deinit(s.a);
            s.ik_turns.swapRemoveAt(i);
        }
        try s.ik_turns.put(s.a, entity, .empty);
    }
    const to = s.ik_turns.getPtr(entity).?;
    try to.resize(s.a, turns.len);
    @memcpy(to.items, turns);
}

// State

/// Sets it, or removes it with null. `by` is who changed it.
pub fn set(s: *Scene, k: *Kind, entity: W.EntityId, to: ?*Stored, by: *History.Pending) Error!void {
    if (to == null and s.isMadeFrom(k, entity)) return Making.delete(s, entity, by);
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity)) return error.NotFound;
    try s.check(k, entity);
    return s.change(k, entity, to, by);
}

/// Sets what it starts as, if `things` applies it.
pub fn startWith(s: *Scene, k: *Kind, entity: W.EntityId, to: *Stored, things: *const Things) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    for (k.appliers.items) |h| {
        if (h.thing.things == things and !h.leaving) break;
    } else return;
    const at = try k.starts.getOrPut(s.a, entity);
    if (at.found_existing) at.value_ptr.set.unref();
    to.ref();
    at.value_ptr.* = .{ .set = to, .by = things };
}

/// Whether `entity` was created from its `k`.
fn isMadeFrom(s: *Scene, k: *const Kind, entity: W.EntityId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return s.tree.has(entity) and (s.created.getPtr(entity) orelse return false).kind == k;
}

/// Whether plugins and players can set it. Under the lock.
fn check(s: *Scene, k: *const Kind, entity: W.EntityId) Error!void {
    if (k == s.created_ones) return error.ReadOnly;
    if (!(k.newest() orelse return).is_made_from) return;
    if ((s.created.getPtr(entity) orelse return error.Invalid).kind != k) return error.Invalid;
}

/// Call with the lock held.
pub fn change(s: *Scene, k: *Kind, entity: W.EntityId, to: ?*Stored, by: *History.Pending) error{OutOfMemory}!void {
    const was = k.wasSet(entity);
    if (Stored.same(was, to)) return;
    try by.note(.{ .system = &s.state, .of = .{ .component = .{ .kind = k, .entity = entity } } }, .{ .before = was, .after = to }, false);
    s.prune(by);
    try s.putSet(k, entity, to);
}

/// Sets the value under any driven one. Call with the lock held.
fn putSet(s: *Scene, k: *Kind, entity: W.EntityId, to: ?*Stored) error{OutOfMemory}!void {
    if (k == s.created_ones and to != null and !s.tree.has(entity)) try s.bringBack(entity);
    const x = k.driven.getPtr(entity) orelse return s.put(k, entity, to);
    // Counts the entities it names, as undriven values do
    if (to) |y| {
        y.ref();
        s.refer(y);
    }
    const was = x.set;
    x.set = to;
    if (was) |y| {
        s.unrefer(y);
        y.unref();
    }
    try s.settleDriven(k, entity);
}

/// Makes room for another `Drive`, if `entity` exists. Call with the lock held.
pub fn reserveDrive(s: *Scene, k: *Kind, entity: W.EntityId) error{OutOfMemory}!void {
    if (!s.tree.has(entity)) return;
    if (k.driven.getPtr(entity)) |x| return x.by.ensureUnusedCapacity(s.a, 1);
    try k.driven.ensureUnusedCapacity(s.a, 1);
    var x: Driven = .{ .set = k.values.get(entity) };
    try x.by.ensureUnusedCapacity(s.a, 1);
    if (x.set) |y| {
        y.ref();
        s.refer(y);
    }
    k.driven.putAssumeCapacity(entity, x);
}

/// Undoes `reserveDrive` if no drive was added. Call under the same lock.
pub fn unreserveDrive(s: *Scene, k: *Kind, entity: W.EntityId) void {
    const x = k.driven.getPtr(entity) orelse return;
    if (x.by.items.len == 0) s.forgetDriven(k, entity);
}

/// Call after `reserveDrive`, under the same lock.
pub fn addDrive(_: *Scene, k: *Kind, d: *Drive) void {
    if (k.driven.getPtr(d.entity)) |x| return x.by.appendAssumeCapacity(d);
    d.gone = true;
    d.thing.unref();
}

/// Call with the lock held.
pub fn endDrive(s: *Scene, k: *Kind, d: *Drive) void {
    const x = k.driven.getPtr(d.entity).?;
    _ = x.by.orderedRemove(std.mem.findScalar(*Drive, x.by.items, d).?);
    if (d.value) |y| y.unref();
    d.value = null;
    s.settleDriven(k, d.entity) catch s.log.print(.err, "wraith.scene", "out of memory to restore {s}", .{k.name});
    s.unreserveDrive(k, d.entity);
}

/// Works out the value from the set one and the drives. Call with the lock held.
pub fn settleDriven(s: *Scene, k: *Kind, entity: W.EntityId) error{OutOfMemory}!void {
    const x = k.driven.getPtr(entity).?;
    s.stamp += 1;
    x.stamp = s.stamp;
    if (k.newest()) |c| {
        // Held edits write the game's values
        if (c.kind != .state) return;
        if (c.combines) {
            const made = try s.combined(k, c, x);
            defer if (made) |y| y.unref();
            if (!Stored.same(k.values.get(entity), made)) try s.put(k, entity, made);
            return;
        }
    }
    var to = x.set;
    var i = x.by.items.len;
    while (i > 0) {
        i -= 1;
        to = x.by.items[i].value orelse continue;
        break;
    }
    if (!Stored.same(k.values.get(entity), to)) try s.put(k, entity, to);
}

/// With a reference. Call with the lock held.
fn combined(s: *Scene, k: *Kind, c: *const Component, x: *const Driven) error{OutOfMemory}!?*Stored {
    defer _ = s.combining_arena.reset(.retain_capacity);
    const a = s.combining_arena.allocator();
    var all: ?dyn.Value = null;
    if (x.set) |y| if (try y.as(a, c)) |v| {
        all = try copied(a, v);
    }
    for (x.by.items) |d| {
        const v = try (d.value orelse continue).as(a, c) orelse continue;
        if (all) |to| c.combine(to, v) else all = try copied(a, v);
    }
    return k.hold(c, all orelse return null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => null,
    };
}

/// What drives `entity`'s value, all in `a`. Call with the lock held.
pub fn driversOf(_: *const Scene, a: Allocator, k: *const Kind, entity: W.EntityId) error{OutOfMemory}![]const W.Driver {
    const x = k.driven.getPtr(entity) orelse return &.{};
    const c = k.newest() orelse return &.{};
    const out = try a.alloc(W.Driver, x.by.items.len);
    var n = out.len;
    var is_newest = true;
    while (n > 0) {
        n -= 1;
        const d = x.by.items[n];
        const id = d.thing.things.id;
        var fields: std.ArrayList(skry.String) = .empty;
        if (d.value) |y| if (try y.as(a, c)) |v| {
            for (c.fields) |*p| if (Component.changes(p, v, is_newest)) try fields.append(a, .from(try a.dupe(u8, p.as.name)));
            is_newest = false;
        }
        out[n] = .{ .title = .from(try a.dupe(u8, if (d.title.len > 0) d.title else id)), .plugin = .from(try a.dupe(u8, id)), .fields = .from(fields.items) };
    }
    return out;
}

/// Call with the lock held.
fn forgetDriven(s: *Scene, k: *Kind, entity: W.EntityId) void {
    var x = k.driven.fetchSwapRemove(entity).?.value;
    x.by.deinit(s.a);
    if (x.game) |y| y.unref();
    if (x.set) |y| {
        s.unrefer(y);
        y.unref();
    }
}

/// Call with the lock held.
fn put(s: *Scene, k: *Kind, entity: W.EntityId, to: ?*Stored) error{OutOfMemory}!void {
    const x = to orelse return s.take(k, entity);
    const was = k.values.get(entity);
    s.stamp += 1;
    const came = try k.values.put(s.a, entity, x, s.stamp, s.epoch.load(.acquire));
    s.refer(x);
    if (was) |y| s.unrefer(y);
    if (came) s.heard(k.name, entity, true);
    s.touch(k, came);
    k.tell();
}

/// Ends `things`' appliers, undoing what they applied. For code like a script's.
pub fn release(s: *Scene, things: *const Things) void {
    var ending: std.ArrayList(*Applier) = .empty;
    defer ending.deinit(s.a);
    {
        s.lock.lock();
        defer s.lock.unlock();
        for (s.kinds.values()) |k| for (k.appliers.items) |h| if (h.thing.things == things and !h.leaving) {
            ending.append(s.a, h) catch {
                s.log.print(.err, things.id, "out of memory to undo what it applied", .{});
                break;
            };
            h.thing.ref();
        }
    }
    for (ending.items) |h| {
        h.thing.expire();
        h.thing.unref();
    }
}

// For panels that show and edit it

/// Null `name` adds the component with its starting value.
pub fn edit(s: *Scene, entity: W.EntityId, component: []const u8, name: ?[]const u8, to: W.SettingValue, by: *History.Pending) Error!void {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity)) return error.NotFound;
    const k = s.kinds.get(component) orelse return error.NotFound;
    const c = k.newest() orelse return error.NotFound;
    if (c.kind != .state) {
        const field = name orelse return error.ReadOnly;
        const now = try pendingOf(a, k, c, entity) orelse return error.NotFound;
        return s.queue(a, k, c, entity, now, try c.edited(a, now, field, to), by);
    }
    try s.check(k, entity);
    const now = k.wasSet(entity);
    if (name == null and now != null) return;
    const was = (if (now) |x| try x.as(a, c) else null) orelse try c.start(a);
    const made = try Stored.create(s.a, c, if (name) |f| try c.edited(a, was, f, to) else was);
    defer made.unref();
    return s.change(k, entity, made, by);
}

/// Edits the last one's value, and changes the others by the same amount. Adds state first.
pub fn alter(s: *Scene, entities_: []const W.EntityId, component: []const u8, to: *const Shown.Edit, by: *History.Pending) Error!void {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    if (entities_.len == 0) return error.NotFound;
    const entity = entities_[entities_.len - 1];
    if (!s.tree.has(entity)) return error.NotFound;
    const k = s.kinds.get(component) orelse return error.NotFound;
    const c = k.newest() orelse return error.NotFound;
    const was = try beforeOf(a, k, c, entity) orelse return error.NotFound;
    const value = try putBack(a, k, c, entity, was, to) orelse try to.apply(a, was);
    try s.altered(a, k, c, entity, was, value, by);
    if (to.to == .each) {
        const Other = struct { entity: W.EntityId, its: dyn.Value };
        var all: std.ArrayList(Other) = .empty;
        for (entities_[0 .. entities_.len - 1]) |one| if (try pendingOf(a, k, c, one)) |its| try all.append(a, .{ .entity = one, .its = its });
        // One is gone, so they can't be matched up. They're shown again right away
        if (all.items.len + 1 != to.to.each.to.len) return;
        for (all.items, 1..) |one, i| try s.altered(a, k, c, one.entity, one.its, try to.applyTo(a, one.its, i), by);
        return;
    }
    for (entities_[0 .. entities_.len - 1]) |one| {
        // It can disappear during a drag
        if (!s.tree.has(one)) continue;
        const its = try beforeOf(a, k, c, one) orelse continue;
        const end = if (to.to == .back) try putBack(a, k, c, one, its, to) orelse if (c.kind == .state) try to.apply(a, its) else continue else try Difference.along(a, its, was, value, to.dragged);
        try s.altered(a, k, c, one, its, end, by);
    }
}

/// What an edit of `entity` starts from, in `a`. Call with the lock held.
fn beforeOf(a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId) error{OutOfMemory}!?dyn.Value {
    if (c.kind != .state) return pendingOf(a, k, c, entity);
    return (if (k.wasSet(entity)) |x| try x.as(a, c) else null) orelse try c.start(a);
}

/// The value with one part restored to the game's current one. Null if nothing was changed. Under the lock.
fn putBack(a: Allocator, k: *const Kind, c: *const Component, entity: W.EntityId, was: dyn.Value, to: *const Shown.Edit) Error!?dyn.Value {
    if (c.kind == .state or to.to != .back) return null;
    const start = try startOf(a, k, c, entity, was) orelse return null;
    var edit_ = to.*;
    edit_.to = .{ .back = Shown.walk(start, to.path) orelse return null };
    return try edit_.apply(a, was);
}

/// Call with the lock held.
fn altered(s: *Scene, a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId, was: dyn.Value, value: dyn.Value, by: *History.Pending) Error!void {
    if (c.kind != .state) return s.queue(a, k, c, entity, was, value, by);
    try s.check(k, entity);
    const made = try Stored.create(s.a, c, value);
    defer made.unref();
    return s.change(k, entity, made, by);
}

/// What `entity` has, or will have after queued writes. Under the lock, in a view.
fn pendingOf(a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId) error{OutOfMemory}!?dyn.Value {
    // Edits change what's set, not what it's driven to
    if (c.kind == .state) return if (k.wasSet(entity) orelse k.values.get(entity)) |x| try x.as(a, c) else null;
    var now: ?dyn.Value = if (c.kind == .live) (if (k.live.read(entity)) |x| try Stored.converted(a, x.value, c) else null) else if (k.values.get(entity)) |x| try x.as(a, c) else null;
    for ([_]*std.array_hash_map.Auto(W.EntityId, Set){ &k.written, &k.sets }) |sets| if (sets.getPtr(entity)) |x| {
        now = try x.on(a, c, now);
    }
    return now;
}

/// The game's value without any edits. Null if there are none. Under the lock.
pub fn startOf(a: Allocator, k: *const Kind, c: *const Component, entity: W.EntityId, now: dyn.Value) error{OutOfMemory}!?dyn.Value {
    return try (k.edits.get(entity) orelse return null).off(a, c, now);
}

/// A full copy of `x`, a value of `c`, in `a`.
fn copyOf(a: Allocator, c: *const Component, x: dyn.Value) error{OutOfMemory}!dyn.Value {
    if (c.lists.len == 0) return copied(a, x);
    // Everything else is plain
    const out = try dyn.fill.make(a, x.unit, x.variant, x.type);
    const n: usize = @intCast(x.size());
    @memcpy(out.ptr[0..n], x.ptr[0..n]);
    try list.copy(a, c.lists, out.ptr);
    return out;
}

/// Keeps values updated for a panel, until `hide`.
pub fn show(s: *Scene, k: *Kind, entities_: []const W.EntityId) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    for (entities_, 0..) |e, i| {
        errdefer for (entities_[0..i]) |x| k.live.hide(x);
        try k.live.show(s.a, e);
    }
}

pub fn hide(s: *Scene, k: *Kind, entities_: []const W.EntityId) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (entities_) |e| k.live.hide(e);
}

/// The last entity's `component` and the others' values, for a panel. Opens a view until they're released.
pub fn shownNow(s: *Scene, a: Allocator, entities_: []const W.EntityId, component: []const u8) error{OutOfMemory}!?Shown.Now {
    if (entities_.len == 0) return null;
    const entity = entities_[entities_.len - 1];
    const epoch = try s.open();
    var is_open = false;
    defer if (!is_open) s.close(epoch);
    s.lock.lock();
    defer s.lock.unlock();
    const k = s.kinds.get(component) orelse return null;
    const c = k.newest() orelse return null;
    if (!s.tree.has(entity)) return null;
    // Request them together, as live values arrive an update after the first read
    var others: std.ArrayList(dyn.Value) = .empty;
    for (entities_[0 .. entities_.len - 1]) |one| if (try inView(a, k, c, one)) |y| try others.append(a, y);
    const x = try inView(a, k, c, entity) orelse if (c.kind == .state) try c.start(a) else return null;
    var can_set = true;
    if (c.kind != .state) for (entities_) |one| {
        can_set = can_set and s.isWritten(k, one);
    }
    const lacking = try s.lacks(k, a, entity);
    const start = if (!can_set) null else if (c.kind == .state) try c.start(a) else if (try startOf(a, k, c, entity, x)) |y| try copied(a, y) else null;
    if (c.checked) |checked| checked.ref();
    is_open = true;
    return .{ .value = x, .start = start, .start_is = if (c.kind == .state) "Default" else "Original", .can_set = can_set, .others = others.items, .checked = c.checked, .view = .{ .scene = s, .epoch = epoch }, .lacks = lacking };
}

/// Like `pendingOf`, but valid until the view closes. Call with the lock held.
fn inView(a: Allocator, k: *Kind, c: *const Component, entity: W.EntityId) error{OutOfMemory}!?dyn.Value {
    const x = try pendingOf(a, k, c, entity) orelse return null;
    // Views don't protect queued values, or ones set under a drive
    const is_ours = if (c.kind == .state) k.driven.contains(entity) else k.written.contains(entity) or k.sets.contains(entity);
    return if (is_ours) try copyOf(a, c, x) else x;
}

pub fn remove(s: *Scene, entity: W.EntityId, component: []const u8, by: *History.Pending) Error!void {
    const k = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        const k = s.kinds.get(component) orelse return error.NotFound;
        if (k.newest()) |c| if (c.kind != .state) return if (k.values.contains(entity)) error.ReadOnly else error.NotFound;
        if (k.wasSet(entity) == null) return error.NotFound;
        break :blk k;
    };
    return s.set(k, entity, null, by);
}

pub fn toAdd(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.ComponentInfo {
    var out: std.ArrayList(W.ComponentInfo) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| if (k.newest()) |c| if (c.kind == .state and !c.is_made_from and k != s.created_ones and !isHidden(k)) try out.append(a, try c.info(a, try c.start(a), k.applied(), true, 0, try s.lacks(k, a, null)));
    return out.items;
}

pub const Toggling = struct {
    label: []const u8,
    help: []const u8,
    icon: []const u8,

    on: bool,

    /// What drives it, or empty.
    by: []const u8,
};

/// The state of a toggle for the game's `component`, in `a`. Null while nothing applies it.
pub fn toggling(s: *Scene, a: Allocator, component: []const u8) error{OutOfMemory}!?Toggling {
    s.lock.lock();
    defer s.lock.unlock();
    const k = s.kinds.get(component) orelse return null;
    const c = k.newest() orelse return null;
    if (c.kind != .state or k.applied() != .yes) return null;
    const on = k.values.contains(game);
    var by: std.ArrayList(u8) = .empty;
    if (on) for (try s.driversOf(a, k, game)) |d| {
        if (by.items.len > 0) try by.appendSlice(a, ", ");
        try by.appendSlice(a, d.title.slice());
    }
    return .{ .label = try a.dupe(u8, c.label), .help = try a.dupe(u8, c.help), .icon = try a.dupe(u8, c.icon), .on = on, .by = by.items };
}

/// Every component type, in `a`, by label.
pub fn types(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.ComponentType {
    var out: std.ArrayList(W.ComponentType) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| if (k.newest()) |c| try out.append(a, .{
        .name = try Field.copied(a, c.name),
        .label = try Field.copied(a, c.label),
        .help = try Field.copied(a, c.help),
        .icon = try Field.copied(a, c.icon),
        .filters = c.filters,
        .hidden = c.hidden,
        .entities = std.math.lossyCast(u32, if (c.kind == .live) k.live.count() else k.values.count()),
        .listed = c.listed != null,
        .group = try Field.copied(a, c.listed orelse ""),
        .order = c.order,
        .canMake = c.is_made_from and k.makers.items.len > 0,
    });
    std.mem.sort(W.ComponentType, out.items, {}, struct {
        fn lessThan(_: void, x: W.ComponentType, y: W.ComponentType) bool {
            return std.ascii.lessThanIgnoreCase(x.label.slice(), y.label.slice());
        }
    }.lessThan);
    return out.items;
}

/// `pick` if it's in `component`, or its entity if that has `component` and not `without`.
pub fn fitting(s: *Scene, pick: W.Pick, component: []const u8, without: []const u8) ?W.Pick {
    s.lock.lock();
    defer s.lock.unlock();
    if (pick.part.get()) |id| {
        const of = if (s.parts.getPtr(id)) |part| part.kind.name else placing.componentOf(s, pick.entity, id) orelse "";
        if (std.mem.eql(u8, of, component)) return pick;
    }
    return if (s.hasOne(pick.entity, component) and !s.hasOne(pick.entity, without)) .{ .entity = pick.entity } else null;
}

pub fn hasNamed(s: *Scene, entity: W.EntityId, component: []const u8) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return s.hasOne(entity, component);
}

/// Call with the lock held.
fn hasOne(s: *Scene, entity: W.EntityId, component: []const u8) bool {
    const k = s.kinds.get(component) orelse return false;
    return if (k.isLive()) k.live.has(entity) else k.values.contains(entity);
}

/// In `a`, oldest first.
pub fn having(s: *Scene, a: Allocator, name: []const u8) error{OutOfMemory}![]const W.EntityId {
    const k = blk: {
        s.lock.lock();
        defer s.lock.unlock();
        break :blk s.kinds.get(name) orelse return &.{};
    };
    // Kinds last as long as the scene
    const all = try if (k.isLive()) k.live.those(a) else k.values.those(a);
    std.mem.sort(W.EntityId, all, {}, struct {
        fn before(_: void, x: W.EntityId, y: W.EntityId) bool {
            return @backingInt(x) < @backingInt(y);
        }
    }.before);
    return all;
}

/// Like `SceneView.listed`, in `a`. Only holds the lock briefly, as the game waits for it.
pub fn listedFor(s: *Scene, a: Allocator, options: W.ListOptions) error{OutOfMemory}![]const W.ListedEntity {
    var all: std.ArrayList(W.ComponentType) = .empty;
    for (try s.types(a)) |t| if (t.listed) try all.append(a, t);
    // Stable, as they're sorted by label
    std.mem.sort(W.ComponentType, all.items, {}, struct {
        fn before(_: void, x: W.ComponentType, y: W.ComponentType) bool {
            return x.order < y.order;
        }
    }.before);
    var out: std.ArrayList(W.ListedEntity) = .empty;
    var met: std.hash_map.Auto(W.EntityId, void) = .empty;
    for (all.items) |t| {
        const those = try s.having(a, t.name.slice());
        for (those) |e| {
            if ((try met.getOrPut(a, e)).found_existing or !try s.canList(a, e, options)) continue;
            try out.append(a, .{ .entity = e, .name = .from(try s.nameOf(a, e)), .component = t.name, .label = t.label, .group = t.group });
        }
    }
    return out.items;
}

/// Call in a view.
pub fn canList(s: *Scene, a: Allocator, entity: W.EntityId, options: W.ListOptions) error{OutOfMemory}!bool {
    if (!options.notDrawn and s.not_drawn.values.read(entity) != null) return false;
    const tree = s.tree.share();
    defer tree.done();
    if (tree.get(entity) == null) return false;
    if (options.unsafe == .all) return true;
    var at = entity;
    // A game can parent two entities to each other
    for (0..64) |_| {
        if (at == game) break;
        if (s.not_for_players.values.read(at)) |x| {
            if (options.unsafe == .none) return false;
            const tag = try x.stored.as(a, s.not_for_players_type) orelse return false;
            if (!@as(*const W.NotForPlayers, @ptrCast(@alignCast(tag.ptr))).isAllowed) return false;
        }
        at = (tree.get(at) orelse break).parent.load(.acquire);
    }
    return true;
}

fn nameOf(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}![]const u8 {
    const named = s.names.values.read(entity) orelse return "";
    const v = try named.stored.as(a, s.name) orelse return "";
    return @as(*const W.Name, @ptrCast(@alignCast(v.ptr))).text.slice();
}

/// Like `SceneView.edits`. Names last as long as the scene.
pub fn allEdits(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.EntityEdit {
    var out: std.ArrayList(W.EntityEdit) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.kinds.values()) |k| {
        const c = k.newest() orelse continue;
        if (c.kind != .state) {
            for (k.edits.keys()) |e| try out.append(a, .{ .entity = e, .component = .from(k.name) });
            continue;
        }
        if (k.applied() != .yes or c.is_made_from) continue;
        var each = k.values.each();
        // Skip values that are only driven
        while (each.next()) |x| if (k.wasSet(x[0])) |set_| {
            if (if (k.starts.get(x[0])) |y| Stored.same(set_, y.set) else false) continue;
            try out.append(a, .{ .entity = x[0], .component = .from(k.name) });
        }
        for (k.starts.keys()) |e| if (k.wasSet(e) == null) try out.append(a, .{ .entity = e, .component = .from(k.name) });
    }
    return out.items;
}

/// Like `SceneView.hit`, in `a`.
pub fn hit(s: *Scene, a: Allocator, ray: W.Ray, with: []const skry.String) error{OutOfMemory}![]const W.EntityId {
    const half: math.Vec3d = .splat(0.15 * s.worldOf(a, game).unitsPerMetre);
    s.lock.lock();
    defer s.lock.unlock();
    const places = s.kinds.get("Wraith.Transform") orelse return &.{};
    const place = places.newest() orelse return &.{};
    places.live.wantAll();
    const boxes = s.kinds.get("Wraith.Bounds");
    if (boxes) |k| k.live.wantAll();
    const Hit = struct {
        entity: W.EntityId,
        has_bounds: bool,
        score: f64,

        fn before(_: void, x: @This(), y: @This()) bool {
            if (x.has_bounds != y.has_bounds) return x.has_bounds;
            if (x.score != y.score) return x.score < y.score;
            return @backingInt(x.entity) < @backingInt(y.entity);
        }
    };
    var hits: std.ArrayList(Hit) = .empty;
    var all = places.live.each();
    each: while (all.next()) |one| {
        const at = @as(*const W.Transform, @ptrCast(@alignCast((try Stored.converted(a, one[1], place) orelse continue).ptr))).position;
        var b: W.Bounds = .{ .min = at.sub(half), .max = at.add(half) };
        var has_bounds = false;
        if (boxes) |k| if (k.newest()) |c| if (k.live.peek(one[0])) |x| if (try Stored.converted(a, x, c)) |v| {
            b = @as(*const W.Bounds, @ptrCast(@alignCast(v.ptr))).*;
            has_bounds = true;
        }
        const away = reach(ray, b) orelse continue;
        for (with) |name| if (!s.hasOne(one[0], name.slice())) continue :each;
        try hits.append(a, .{ .entity = one[0], .has_bounds = has_bounds, .score = away + b.min.distance(b.max) });
    }
    std.mem.sort(Hit, hits.items, {}, Hit.before);
    const out = try a.alloc(W.EntityId, hits.items.len);
    for (hits.items, out) |x, *to| to.* = x.entity;
    return out;
}

/// How far along `ray` it enters `b`. Null if it misses or starts inside.
fn reach(ray: W.Ray, b: W.Bounds) ?f64 {
    var in = -std.math.inf(f64);
    var out = std.math.inf(f64);
    for (axes(ray.from), axes(ray.direction), axes(b.min), axes(b.max)) |from, by, low, high| {
        if (by == 0) {
            if (from < low or from > high) return null;
            continue;
        }
        in = @max(in, @min((low - from) / by, (high - from) / by));
        out = @min(out, @max((low - from) / by, (high - from) / by));
    }
    return if (in > 0 and in <= out) in else null;
}

fn axes(v: anytype) [3]f64 {
    return .{ v.x, v.y, v.z };
}

/// `entity`'s components by their `Order`, in `a`. Their values last until the caller's view closes.
pub fn components(s: *Scene, a: Allocator, entity: W.EntityId) Error![]const W.ComponentInfo {
    const span = usage.timing.begin(s.timed.components);
    defer _ = span.end();
    const Found = struct { c: *const Component, value: ?dyn.Value, applied: W.Applied, can_set: bool, generation: u64, held: ?W.Held, drivers: []const W.Driver = &.{}, set: ?*Stored = null, lacks: []const []const u8 };
    var found: std.ArrayList(Found) = .empty;
    defer for (found.items) |f| if (f.set) |x| x.unref();
    // Components stay declared while this is held, so rows don't need the scene's lock
    s.declared_lock.lockShared();
    defer s.declared_lock.unlockShared();
    {
        s.lockTimed();
        defer s.lock.unlock();
        if (!s.tree.has(entity)) return error.NotFound;
        for (s.kinds.values()) |k| if (k.newest()) |c| {
            if (isHidden(k)) continue;
            if (c.kind == .live) {
                const e = k.live.read(entity);
                if (e == null and !k.live.mayHave(entity)) continue;
                try found.append(a, .{ .c = c, .value = if (e) |x| x.value else null, .applied = .no, .can_set = s.isWritten(k, entity), .generation = if (e) |x| x.generation else 0, .held = s.heldOf(k, entity), .lacks = try s.lacks(k, a, entity) });
                continue;
            }
            s.asks(k, entity);
            const e = k.values.read(entity) orelse continue;
            if (c.kind == .state) if (k.driven.getPtr(entity)) |d| {
                const drivers = try s.driversOf(a, k, entity);
                const lacking = try s.lacks(k, a, entity);
                // It can be replaced once unlocked
                const x = d.set orelse e.stored;
                try found.ensureUnusedCapacity(a, 1);
                x.ref();
                found.appendAssumeCapacity(.{ .c = c, .value = x.value, .applied = k.applied(), .can_set = true, .generation = d.stamp, .held = null, .drivers = drivers, .set = x, .lacks = lacking });
                continue;
            }
            try found.append(a, .{ .c = c, .value = e.stored.value, .applied = k.applied(), .can_set = c.kind == .state or s.isWritten(k, entity), .generation = e.generation, .held = if (c.kind != .state) s.heldOf(k, entity) else null, .lacks = try s.lacks(k, a, entity) });
        }
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn before(_: void, x: Found, y: Found) bool {
            return x.c.order < y.c.order;
        }
    }.before);
    // The view keeps live frames and stored values from being reused
    var out: std.ArrayList(W.ComponentInfo) = try .initCapacity(a, found.items.len);
    for (found.items) |f| {
        const value = if (f.value) |v| try Stored.converted(a, v, f.c) orelse continue else null;
        var x = try f.c.info(a, value, f.applied, f.can_set, f.generation, f.lacks);
        x.held = .from(f.held);
        x.drivers = .from(f.drivers);
        out.appendAssumeCapacity(x);
    }
    return out.items;
}

/// The axes and scale of the entity's world, from its nearest parent or the game.
pub fn worldOf(s: *Scene, a: Allocator, entity: W.EntityId) W.World {
    s.lock.lock();
    defer s.lock.unlock();
    const x = s.worlds.values.get(s.worldEntity(entity)) orelse return .{};
    const v = (x.as(a, s.world) catch return .{}) orelse return .{};
    return @as(*const W.World, @ptrCast(@alignCast(v.ptr))).*;
}

/// The nearest with a `World`, from `entity` up, or the game. Call with the lock held.
pub fn worldEntity(s: *const Scene, entity: W.EntityId) W.EntityId {
    var at = if (s.tree.has(entity)) entity else game;
    while (at != game and !s.worlds.values.contains(at)) at = s.tree.parentOf(at);
    return at;
}

pub fn children(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}![]const W.EntityId {
    var out: std.ArrayList(W.EntityId) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    var it = s.tree.children(entity);
    while (it.next()) |e| try out.append(a, e);
    return out.items;
}

// Views

/// Opens a view and returns its epoch. Ends with `close`.
pub fn open(s: *Scene) error{OutOfMemory}!u64 {
    return s.openFor(ours);
}

/// `who`'s plugin must outlive the view.
pub fn openFor(s: *Scene, who: []const u8) error{OutOfMemory}!u64 {
    s.views_lock.lock();
    defer s.views_lock.unlock();
    const epoch = s.epoch.load(.acquire);
    for (s.views.items) |*x| if (x.is(epoch, who)) {
        x.count += 1;
        return epoch;
    }
    try s.views.append(s.a, .{ .epoch = epoch, .who = who, .count = 1 });
    return epoch;
}

pub fn close(s: *Scene, epoch: u64) void {
    s.closeFor(epoch, ours);
}

pub fn closeFor(s: *Scene, epoch: u64, who: []const u8) void {
    s.views_lock.lock();
    defer s.views_lock.unlock();
    const i = for (s.views.items, 0..) |*x, i| {
        if (x.is(epoch, who)) break i;
    } else unreachable;
    s.views.items[i].count -= 1;
    if (s.views.items[i].count == 0) _ = s.views.swapRemove(i);
}

/// One plugin's open views in one epoch.
const Open = struct {
    epoch: u64,
    who: []const u8,
    count: u32,

    fn is(x: *const Open, epoch: u64, who: []const u8) bool {
        return x.epoch == epoch and x.who.ptr == who.ptr;
    }
};

/// For views Wraith opens.
const ours: []const u8 = "Wraith";

/// Updates a view can stay open before it counts as forgotten.
const most_open = 1000;

/// Warns about views left open, as their memory can't be freed. Under `views_lock`.
fn warnOfOpen(s: *Scene, oldest: u64) void {
    if (s.said_open == oldest or s.epoch.load(.monotonic) - oldest < most_open) return;
    const x = for (s.views.items) |x| {
        if (x.epoch == oldest) break x;
    } else return;
    s.said_open = oldest;
    s.log.print(.err, "wraith.scene", "{s} has kept a scene view open for {d} game updates. Memory can't be freed until it's dropped", .{ x.who, most_open });
}

/// Advances the epoch, and frees what no open view can use. Call with the lock held.
fn reclaim(s: *Scene) void {
    const oldest = blk: {
        s.views_lock.lock();
        defer s.views_lock.unlock();
        var oldest = s.epoch.fetchAdd(1, .acq_rel) + 1;
        for (s.views.items) |x| oldest = @min(oldest, x.epoch);
        s.warnOfOpen(oldest);
        break :blk oldest;
    };
    for (s.kinds.values()) |k| {
        k.values.reclaim(oldest);
        k.live.reclaim(oldest);
    }
}

/// Every entity with its name. Names last until the caller's view closes. Any thread, without the scene's lock.
pub fn entities(s: *Scene, a: Allocator) error{OutOfMemory}![]const W.EntityInfo {
    const span = usage.timing.begin(s.timed.entities);
    defer _ = span.end();
    const Listed = struct { entity: W.EntityId, parent: W.EntityId, by: ?*const Tree.By };
    const listed = blk: {
        const shared = s.tree.share();
        defer shared.done();
        const out = try a.alloc(Listed, shared.count());
        var it = shared.each();
        for (out) |*to| {
            const e, const links = it.next().?;
            to.* = .{ .entity = e, .parent = links.parent.load(.acquire), .by = links.by.load(.acquire) };
        }
        break :blk out;
    };
    const out = try a.alloc(W.EntityInfo, listed.len);
    for (listed, out) |x, *to| {
        to.* = .{ .entity = x.entity, .parent = x.parent, .name = .from("Game"), .plugin = .empty };
        if (x.entity == game) continue;
        if (x.by) |b| to.plugin = .from(b.id);
        const text = try s.nameOf(a, x.entity);
        to.name = .from(if (text.len > 0) text else try std.fmt.allocPrint(a, "Entity {d}", .{@backingInt(x.entity)}));
    }
    return out;
}

/// Copied to `a`. Call `deinit` on each.
pub fn dataOf(s: *Scene, a: Allocator, entity: W.EntityId) error{OutOfMemory}![]const EntityData.Copy {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(EntityData.Copy) = .empty;
    errdefer for (out.items) |x| x.deinit();
    try out.ensureTotalCapacity(a, s.data.items.len);
    for (s.data.items) |x| if (try x.copyOf(a, entity)) |copy| out.appendAssumeCapacity(copy);
    return out.items;
}

/// For debug panels, in `a`.
pub fn figures(s: *Scene, a: Allocator) error{OutOfMemory}!W.SceneFigures {
    var views: std.ArrayList(W.OpenViews) = .empty;
    {
        s.views_lock.lock();
        defer s.views_lock.unlock();
        for (s.views.items) |x| {
            for (views.items) |*v| {
                if (v.epoch != x.epoch) continue;
                v.views += x.count;
                break;
            } else try views.append(a, .{ .epoch = x.epoch, .views = x.count });
        }
    }
    std.mem.sort(W.OpenViews, views.items, {}, struct {
        fn lessThan(_: void, x: W.OpenViews, y: W.OpenViews) bool {
            return x.epoch < y.epoch;
        }
    }.lessThan);
    var kinds: std.ArrayList(W.KindFigures) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    const data = try a.alloc(W.DataFigures, s.data.items.len);
    for (data, s.data.items) |*to, x| to.* = try x.figures(a);
    for (s.kinds.values()) |k| {
        const c = k.newest() orelse continue;
        const live = c.kind == .live;
        const waiting: struct { count: u32, oldest: u64, newest: u64 } = if (live) blk: {
            const w = k.live.waiting();
            break :blk .{ .count = w.count, .oldest = w.oldest, .newest = w.newest };
        } else blk: {
            const w = k.values.waiting();
            break :blk .{ .count = w.count, .oldest = w.oldest, .newest = w.newest };
        };
        try kinds.append(a, .{
            .name = .from(try a.dupe(u8, k.name)),
            .kind = c.kind,
            .values = @intCast(if (live) k.live.count() else k.values.count()),
            .retired = waiting.count,
            .oldestRetired = waiting.oldest,
            .newestRetired = waiting.newest,
            .spare = @intCast(if (live) k.live.spare.items.len else 0),
            .queried = k.queried,
            .appliers = @intCast(k.appliers.items.len),
        });
    }
    return .{ .epoch = s.epoch.load(.acquire), .views = .from(views.items), .kinds = .from(kinds.items), .data = .from(data) };
}

// Undo

fn undoState(x: *History.System, of: History.Of, _: ?*Stored, to: ?*Stored) void {
    const s: *Scene = @alignCast(@fieldParentPtr("state", x));
    const k: *Kind = @ptrCast(@alignCast(of.component.kind));
    const e = of.component.entity;
    if (k == s.created_ones and to == null) {
        {
            s.lock.lock();
            defer s.lock.unlock();
            if (!s.tree.has(e)) return;
            s.drop(e);
        }
        return s.isGone(e);
    }
    s.lock.lock();
    defer s.lock.unlock();
    if (k != s.created_ones and !s.tree.has(e)) return;
    if (k == s.created_ones and !s.created.contains(e)) return;
    s.putSet(k, e, to) catch s.log.print(.err, "wraith.scene", "out of memory to undo {s}", .{k.name});
}

fn undoGames(x: *History.System, of: History.Of, from: ?*Stored, to: ?*Stored) void {
    const s: *Scene = @alignCast(@fieldParentPtr("games", x));
    const k: *Kind = @ptrCast(@alignCast(of.component.kind));
    s.nudge(k, of.component.entity, .{ .from = from.?, .to = to.? }) catch |err| s.log.print(.err, "wraith.scene", "can't undo {s} of entity {d}: {s}", .{ k.name, @backingInt(of.component.entity), switch (err) {
        error.ReadOnly => "no plugin can change it now",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    } });
}

/// Changes whatever the game's value is by `x`, before its next update.
fn nudge(s: *Scene, k: *Kind, entity: W.EntityId, x: Edited) Error!void {
    const room = try s.scratch.take();
    defer s.scratch.give(room);
    const a = room.arena.allocator();
    s.lock.lock();
    defer s.lock.unlock();
    if (!s.tree.has(entity)) return;
    // A created entity gets it with its object
    const is_created = s.created.contains(entity);
    const c = k.newest() orelse return error.ReadOnly;
    if (!is_created and !s.isWritten(k, entity)) return error.ReadOnly;
    const at = try s.setOf(k, entity);
    try at.by.ensureUnusedCapacity(s.a, 1);
    // Take it off the total change too
    const was = k.edits.getPtr(entity);
    const from = if (was) |e| e.from else x.from;
    const to = if (was) |e| try k.hold(c, try x.on(a, c, try e.to.as(a, c) orelse return error.Invalid)) else blk: {
        x.to.ref();
        break :blk x.to;
    };
    if (Stored.same(from, to)) {
        to.unref();
        if (k.edits.fetchSwapRemove(entity)) |e| e.value.unref();
    } else if (was) |e| {
        e.to.unref();
        e.to = to;
    } else {
        errdefer to.unref();
        try k.edits.put(s.a, entity, .{ .from = from, .to = to });
        from.ref();
    }
    x.ref();
    at.by.appendAssumeCapacity(x);
}

fn isStateThere(x: *History.System, of: History.Of) bool {
    return @as(*Scene, @alignCast(@fieldParentPtr("state", x))).canUndo(of.component.entity);
}

fn isGamesThere(x: *History.System, of: History.Of) bool {
    return @as(*Scene, @alignCast(@fieldParentPtr("games", x))).canUndo(of.component.entity);
}

/// Whether it exists, or can again.
fn canUndo(s: *Scene, e: W.EntityId) bool {
    s.lock.lock();
    defer s.lock.unlock();
    return s.tree.has(e) or s.created.contains(e);
}

fn typeOf(_: *History.System, of: History.Of) []const u8 {
    return @as(*const Kind, @ptrCast(@alignCast(of.component.kind))).name;
}

const tests = struct {
    test "a ray is in what's ahead of it, not behind, beside or around it" {
        const testing = std.testing;
        const b: W.Bounds = .{ .min = .init(-1, -1, 4), .max = .init(1, 1, 6) };
        try testing.expectEqual(4, reach(.{ .from = .init(0, 0, 0), .direction = .init(0, 0, 1) }, b));
        try testing.expectEqual(null, reach(.{ .from = .init(0, 0, 0), .direction = .init(0, 0, -1) }, b));
        try testing.expectEqual(null, reach(.{ .from = .init(3, 0, 0), .direction = .init(0, 0, 1) }, b));
        try testing.expectEqual(null, reach(.{ .from = .init(0, 0, 5), .direction = .init(0, 0, 1) }, b));
        try testing.expectEqual(null, reach(.{ .from = .init(0, 0, 0), .direction = Vec3d.init(1, 0, 1).normalize() }, b));
    }
};

test {
    _ = tests;
    _ = @import("PluginScene.zig");
    _ = Stored;
    _ = Difference;
    _ = Tree;
    _ = @import("Slots.zig");
    _ = @import("blending.zig");
    _ = posing;
    _ = @import("tests.zig");
    _ = @import("tests_making.zig");
    _ = @import("tests_ik.zig");
    _ = @import("tests_rigs.zig");
}
