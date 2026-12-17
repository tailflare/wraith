//! Plugins read from folders, started in dependency order and stopped in reverse.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const testing = std.testing;
const io = testing.io;
const fakes = @import("test_plugins");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Log = @import("shared_log");
const Api = @import("shared_api");
const Plugins = @import("Plugins.zig");
const Game = @import("game/Game.zig");
const Types = @import("types/Types.zig");
const Display = @import("Display.zig");
const Runtime = @import("Runtime.zig");
const Phases = @import("graphics/Phases.zig");
const History = @import("history/History.zig");
const Scene = @import("scene/Scene.zig");
const Assets = @import("assets/Assets.zig");
const Store = @import("settings/Store.zig");
const Fibers = @import("host_fibers").Fibers;
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");

/// What tests' plugins run in.
pub const Harness = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    api: Api,
    log: Log,
    names: Game.Names,
    player: Game.Player,
    types: Types,
    runtime: rt.Runtime,
    fibers: Fibers,
    display: Display,
    settings: Store,
    scene: Scene,
    history: History,
    assets: Assets,
    plugins: Plugins,

    pub fn init(h: *Harness, workers: u16) !void {
        // Counted, and reported as a leak like any of the tests'
        const a = usage.heap.named("test");
        h.arena = .init(a);
        h.tmp = testing.tmpDir(.{});
        h.api = try .init(a);
        h.log = .init(a);
        try h.names.init(a);
        h.runtime = .from(try skry_rt.Runtime.create(a));
        try h.fibers.init(a, .{ .workers = workers, .stack = Runtime.task_stack });
        try h.types.init(a, &h.fibers, &h.names, &h.api);
        h.player.init(a, &h.fibers, &h.log, &h.names);
        h.display.init(.of(a), &h.fibers);
        h.settings = .{ .a = a, .chosen = &h.player.chosen, .runtime = h.runtime, .log = &h.log, .input = &h.display.input };
        h.history = .{ .a = a, .log = &h.log };
        try h.scene.init(a, &h.fibers, &h.log, &h.api.unit, h.api.variant);
        try h.display.graphics.declare(&h.api.unit, h.api.variant);
        h.scene.follow(&h.display.graphics.phases);
        h.assets = try .init(a);
        try h.plugins.init(h.runtime, .{ .a = a, .fibers = &h.fibers, .api = &h.api, .log = &h.log, .names = &h.names, .player = &h.player, .types = &h.types, .display = &h.display, .settings = &h.settings, .scene = &h.scene, .history = &h.history, .assets = &h.assets });
    }

    pub fn deinit(h: *Harness) void {
        // One that failed can leave them running
        h.plugins.stop();
        h.plugins.idle();
        h.plugins.deinit();
        h.settings.deinit();
        h.history.deinit();
        h.scene.deinit();
        h.assets.deinit();
        _ = h.display.deinit(null);
        h.types.deinit();
        h.player.deinit();
        h.fibers.deinit();
        h.runtime.drop();
        h.names.deinit();
        h.log.deinit();
        h.api.deinit();
        h.tmp.cleanup();
        h.arena.deinit();
    }

    /// The log, for a test that failed.
    pub fn show(h: *Harness) void {
        var entries = h.log.entries.iterator();
        while (entries.next()) |e| std.debug.print("{s}: {s}\n", .{ e.scope, e.message });
    }

    /// Makes a plugin folder for `id`, with `fields` in its `Wraith.Plugin` and the `.skry` files from `also`.
    pub fn folder(h: *Harness, name: []const u8, id: []const u8, fields: []const u8, also: ?[]const u8) ![]const u8 {
        const a = h.arena.allocator();
        try h.tmp.dir.createDirPath(io, name);
        try h.write(name, "skry.json", try std.fmt.allocPrint(a, "{{ \"name\": \"{s}\", \"version\": \"1.2\", \"libraries\": {{ \"Wraith\": {{}}, \"SkryRt\": {{}} }} }}", .{id}));
        try h.write(name, "plugin.skry", try std.fmt.allocPrint(a, "namespace {s};\nconst plugin: Wraith.Plugin = {{ {s} }};\n", .{ id, fields }));
        if (also) |from| try copyFolder(a, from, ".skry", h.tmp.dir, name);
        return std.fs.path.join(a, &.{ ".zig-cache", "tmp", &h.tmp.sub_path, name });
    }

    pub fn write(h: *Harness, folder_name: []const u8, name: []const u8, text: []const u8) !void {
        try h.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(h.arena.allocator(), &.{ folder_name, name }), .data = text });
    }

    /// A folder for the fake at `code`. One depending on another sees what that declares.
    pub fn fake(h: *Harness, name: []const u8, id: []const u8, code: []const u8, depends: []const u8) ![]const u8 {
        const a = h.arena.allocator();
        const path = std.json.fmt(try std.Io.Dir.cwd().realPathFileAlloc(io, code, a), .{});
        return h.folder(name, id, try std.fmt.allocPrint(a,
            \\title: "Example", native: {{ x64: {f}, x86: {f} }}, depends: {{ {s} }}
        , .{ path, path, depends }), if (depends.len == 0) "tests/plugins/skry" else null);
    }

    /// A built-in plugin as it ships, its `.skry` and `code` beside it.
    pub fn shipped(h: *Harness, id: []const u8, code: []const u8) ![]const u8 {
        const a = h.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        try h.tmp.dir.createDirPath(io, id);
        const from = try std.fmt.allocPrint(a, "plugins/{s}", .{id});
        for ([_][]const u8{ ".skry", "skry.json" }) |ending| try copyFolder(a, from, ending, h.tmp.dir, id);
        const arch = if (@import("builtin").cpu.arch == .x86) "x86" else "x64";
        try cwd.copyFile(code, h.tmp.dir, try std.fmt.allocPrint(a, "{s}/wraith-{s}_{s}.dll", .{ id, id, arch }), io, .{});
        // For where it allocates to have names
        const pdb = try std.fmt.allocPrint(a, "{s}.pdb", .{code[0 .. code.len - ".dll".len]});
        cwd.copyFile(pdb, h.tmp.dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ id, std.fs.path.basename(pdb) }), io, .{}) catch {};
        if (std.mem.eql(u8, id, "managed")) try cwd.copyFile("plugins/managed/wraith-clr.runtimeconfig.json", h.tmp.dir, "managed/wraith-clr.runtimeconfig.json", io, .{});
        return std.fs.path.join(a, &.{ ".zig-cache", "tmp", &h.tmp.sub_path, id });
    }

    /// The files in `from` that end with `ending`, in `to` of `dir`.
    fn copyFolder(a: std.mem.Allocator, from: []const u8, ending: []const u8, dir: std.Io.Dir, to: []const u8) !void {
        const source = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
        defer source.close(io);
        var files = source.iterate();
        while (try files.next(io)) |f| if (f.kind == .file and std.mem.endsWith(u8, f.name, ending)) try source.copyFile(f.name, dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ to, f.name }), io, .{ .make_path = true });
    }

    /// How often `message` is in the log.
    pub fn times(h: *Harness, message: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (h.log.at(i)) |e| : (i += 1) n += @intFromBool(std.mem.eql(u8, e.message, message));
        return n;
    }

    /// Steps the plugins until a log line contains `text`.
    pub fn heard(h: *Harness, text: []const u8) !void {
        for (0..500) |_| {
            h.plugins.step();
            var i: usize = 0;
            while (h.log.at(i)) |e| : (i += 1) if (std.mem.indexOf(u8, e.message, text) != null) return;
            os.thread.sleepMs(10);
        }
        std.debug.print("not heard: {s}\n", .{text});
        return error.TestUnexpectedResult;
    }
};

test "plugins start after what they depend on and stop before it, and those that can't say why" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    // Read last first, so it's the order that puts them right
    const folders = [_][]const u8{
        try h.fake("a", "example.a", fakes.zig, "{ id: \"example.b\" }"),
        try h.fake("b", "example.b", fakes.cpp, "{ id: \"example.c\", min: \"1.0\" }"),
        try h.fake("c", "example.c", fakes.c, ""),
        try h.fake("lonely", "example.lonely", fakes.c, "{ id: \"example.missing\" }"),
        try h.fake("newer", "example.newer", fakes.c, "{ id: \"example.c\", min: \"2.0\" }"),
        try h.fake("again", "example.c", fakes.c, ""),
        try h.folder("bad", "example.bad", "", null),
        try h.folder("data", "example.data", "title: \"Data\"", null),
    };
    for (folders) |f| try plugins.read(io, f, .{});
    try testing.expectEqual(7, plugins.list.items.len);

    try plugins.start();
    plugins.idle();
    try testing.expect(plugins.settled);
    const states = .{ .{ "example.a", .running }, .{ "example.b", .running }, .{ "example.c", .running }, .{ "example.data", .running }, .{ "example.lonely", .skipped }, .{ "example.newer", .skipped } };
    inline for (states) |s| try testing.expectEqual(@as(Plugins.State, s[1]), plugins.named(s[0]).?.state);

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
    for (plugins.list.items) |e| try testing.expect(e.state == .stopped or e.state == .skipped);

    // What the plugins wrote, in order, and why the rest didn't run
    var said: std.ArrayList(u8) = .empty;
    var all = h.log.entries.iterator();
    while (all.next()) |e| try said.print(h.arena.allocator(), "{s}: {s}\n", .{ e.scope, e.message });
    const expect = [_][]const u8{
        "example.c: started\nexample.c: worked\nexample.b: started\nexample.b: worked\nexample.a: started\nexample.a: worked\n",
        "example.a: stopped\nexample.b: stopped\nexample.c: stopped\n",
        "bad: plugin.skry: missing title",
        "example.c is already at",
        "example.lonely needs example.missing, which isn't installed",
        "example.newer needs example.c 2.0 or later, not 1.2",
    };
    var plugin_lines: std.ArrayList(u8) = .empty;
    var infos = h.log.entries.iterator();
    while (infos.next()) |e| if (e.level == .info and !std.mem.eql(u8, e.scope, "wraith.plugins")) try plugin_lines.print(h.arena.allocator(), "{s}: {s}\n", .{ e.scope, e.message });
    try testing.expectEqualStrings(expect[0] ++ expect[1], plugin_lines.items);
    for (expect[2..]) |line| if (std.mem.indexOf(u8, said.items, line) == null) {
        std.debug.print("not in the log: {s}\n{s}", .{ line, said.items });
        return error.TestExpectedEqual;
    };
}

test "the shell, as it ships: its `.skry` and its code beside it" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.shipped("shell", fakes.shell), .{ .source = .builtin });
    try h.display.overlay.start(plugins.host);
    defer h.display.overlay.stop();
    try plugins.start();
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("wraith.shell").?.state);
    plugins.stop();
    plugins.idle();
    try testing.expectEqual(.stopped, plugins.named("wraith.shell").?.state);
    try testing.expectEqual(0, h.log.entries.len);
}

test "Studio, as it ships, starts with no game's camera to fly, and leaves nothing as it stops" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.shipped("studio", fakes.studio), .{ .source = .builtin });
    try h.display.overlay.start(plugins.host);
    defer h.display.overlay.stop();
    try plugins.start();
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("wraith.studio").?.state);
    plugins.stop();
    plugins.idle();
    try testing.expectEqual(.stopped, plugins.named("wraith.studio").?.state);
    try testing.expectEqual(0, h.log.entries.len);
}

/// A fake Granblue update loop, with the bytes its plugin looks for.
const granblue = struct {
    var phases: *Phases = undefined;
    var updates: u32 = 0;
    var ticks: u64 = 0;

    /// One that exists before the plugin starts, and one made after.
    var made: [2]Actor = .{ .named("Pl0000"), .named("Em1700") };
    var list: [1]*Actor = .{&made[0]};
    var all: [2]usize = undefined;
    var freed: ?*Actor = null;

    /// The first one's transform node, nested like in the game.
    var node: Node = .{};
    var model: extern struct { table: *const [82]*const anyopaque, rest: [0x2C6 - 8]u8 = @splat(0), is_stale: bool = false } = .{ .table = &table };
    const table = made: {
        var slots: [82]*const anyopaque = @splat(&rootOf);
        slots[13] = &movedOf;
        slots[20] = &jointOf;
        slots[26] = &jointCountOf;
        slots[80] = &middleOf;
        slots[81] = &halfOf;
        break :made slots;
    };
    var parts: [2]usize = undefined;
    var behavior: [6]usize = undefined;

    /// The second one is a weapon held by the first.
    var weapon: extern struct { start: [6]usize, rest: [0x588 - 0x30]u8, holder: Handle } = undefined;
    var classes: [4]Class = .{ .{}, .{}, .{}, .{} };
    var weapon_like: Class = .{ .base = &classes[2] };
    const behavior_table: [1]*const anyopaque = .{&classOf};

    /// A player, and a weapon.
    var resources: [2]Resource = .{ .{ .table = &resource_table, .id = 0x10000 }, .{ .table = &resource_table, .id = 0x30200 } };
    const resource_table: [4]*const anyopaque = @splat(&idOf);
    const weapon_table: [1]*const anyopaque = .{&weaponOf};
    var held: [1]?*Actor = undefined;
    var stamps: [1]u64 = .{7};
    var handles: extern struct { before: [0x20]u8 = @splat(0), actors: *[1]?*Actor = &held, between: [0x20]u8 = @splat(0), stamps: *[1]u64 = &stamps } = .{};
    var handles_at: *@TypeOf(handles) = &handles;

    const Class = extern struct { base: ?*Class = null };
    const Handle = extern struct { index: u32, actor: ?*Actor, stamp: u64 };

    const Resource = extern struct { table: *const [4]*const anyopaque, id: u32 };

    fn idOf(x: *const Resource) callconv(.c) u32 {
        return x.id;
    }

    fn classOf(_: *anyopaque) callconv(.c) *Class {
        return &classes[0];
    }

    fn weaponOf(_: *anyopaque) callconv(.c) *Class {
        return &weapon_like;
    }

    var cameras: [2]Camera = .{ .{}, .{ .fov = 0.75, .near = 0.5 } };
    var first_camera: *Camera = &cameras[0];
    var camera_count: i32 = 2;
    var drawn_camera: i32 = 1;

    const Node = extern struct {
        world: [16]f32 align(16) = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 4, 5, 6, 1 },
        position: [4]f32 = @splat(0),
        rotation: [4]f32 = @splat(0),
        scale: [4]f32 = @splat(0),
        rest: [0xF8 - 0x70]u8 = @splat(0),
        parent: ?*Node = null,
        number: i16 = -1,
        last: [0x110 - 0x102]u8 = @splat(0),
    };

    /// The first's on the second.
    var joints: [2]Node = undefined;

    fn jointOf(_: *anyopaque, out: *?*Node, index: i32) callconv(.c) *?*Node {
        out.* = if (index < joints.len) &joints[@intCast(index)] else null;
        return out;
    }

    fn jointCountOf(_: *anyopaque) callconv(.c) i32 {
        return joints.len;
    }

    /// The x position of its joints when last skinned, and whether that was requested.
    var skinned: struct { x: [2]f32 = @splat(0), stale: bool = false } = .{};

    fn skin(_: *anyopaque, _: u32) callconv(.c) void {
        skinned = .{ .x = .{ joints[0].world[12], joints[1].world[12] }, .stale = model.is_stale };
        model.is_stale = false;
    }

    extern fn wraith_test_granblue_skin(model: *anyopaque, frame: u32) callconv(.c) void;

    /// Waits for its joints to be drawn from `x`, and checks whether it was asked to.
    fn skinsAt(x: [2]f32, stale: bool) !bool {
        var once: u8 = 0;
        for (0..1000) |_| {
            wraith_test_granblue_loop(&once);
            wraith_test_granblue_skin(&model, 0);
            try testing.expect(joints[0].world[12] == 4 and joints[1].world[12] == 4);
            if (std.meta.eql(skinned.x, x) and skinned.stale == stale) return true;
            os.thread.sleepMs(2);
        }
        return false;
    }

    const Camera = extern struct {
        view: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -9, 1 },
        projection: [16]f32 = @splat(0),
        rest: [0x9A0 - 0x80]u8 = @splat(0),
        near: f32 = 0,
        far: f32 = 0,
        more: [0x9D4 - 0x9A8]u8 = @splat(0),
        fov: f32 = 0,
        more_still: [0x9DE - 0x9D8]u8 = @splat(0),
        is_dirty: bool = false,
        last: [0x9F0 - 0x9DF]u8 = @splat(0),
    };

    /// The position and target it was last placed with.
    var placed: [2][4]f32 = undefined;

    fn lookAt(_: **Camera, eye: *align(16) const [4]f32, target: *align(16) const [4]f32, _: *align(16) const [4]f32, _: f32, _: bool, _: bool) callconv(.c) void {
        placed = .{ eye.*, target.* };
    }

    extern fn wraith_test_granblue_look_at(link: **Camera, eye: *align(16) const [4]f32, target: *align(16) const [4]f32, up: *align(16) const [4]f32, roll: f32, cull: bool, keep: bool) callconv(.c) void;

    /// Placed by the game at `x` along, looking down -Z.
    fn place(camera: usize, x: f32) void {
        var link: *Camera = &cameras[camera];
        const eye: [4]f32 align(16) = .{ x, 0, 0, 1 };
        const target: [4]f32 align(16) = .{ x, 0, -4, 1 };
        const up: [4]f32 align(16) = .{ 0, 1, 0, 0 };
        wraith_test_granblue_look_at(&link, &eye, &target, &up, 0, false, false);
    }

    const SlowRates = extern struct {
        before: [0x58]u8 = @splat(0),
        groups: [6]extern struct { rate: f32 = 1, scale: f32 = 1, last: f32 = 1, step: f32 = 0 } = @splat(.{}),
        after: [0xC0 - 0xB8]u8 = @splat(0),
    };
    var slow_rates: SlowRates = .{};
    var slow_rates_at: *SlowRates = &slow_rates;

    /// The party's rate, which everyone else is within, as the game last went by it.
    var went: f32 = 0;
    var spare: f32 = 0;

    /// How often its UI's been drawn.
    var uis: u32 = 0;

    fn ui(_: *u8) callconv(.c) void {
        uis += 1;
    }

    extern fn wraith_test_granblue_draw_ui(callback: *u8, builder: **u8, resources: **u8) callconv(.c) void;

    /// Waits until the UI is drawn or hidden, as settings are applied in a task.
    fn drawsUi(is: bool) bool {
        var byte: u8 = 0;
        var at: *u8 = &byte;
        for (0..1000) |_| {
            const before = uis;
            wraith_test_granblue_draw_ui(&byte, &at, &at);
            if ((uis > before) == is) return true;
            @import("lib_os").thread.sleepMs(2);
        }
        return false;
    }

    fn slow() callconv(.c) void {
        went = slow_rates.groups[1].rate;
        slow_rates.groups[1].last = went;
    }

    /// Waits until the game runs at `rate`, as settings are applied in a task.
    fn goesAt(rate: f32) bool {
        var once: u8 = 0;
        for (0..1000) |_| {
            wraith_test_granblue_loop(&once);
            if (went == rate) return true;
            @import("lib_os").thread.sleepMs(2);
        }
        return false;
    }

    fn rootOf(_: *anyopaque, out: **Node) callconv(.c) **Node {
        out.* = &node;
        return out;
    }

    /// How many times it's been told it moved.
    var moves: u32 = 0;

    fn movedOf(_: *anyopaque) callconv(.c) void {
        moves += 1;
    }

    fn middleOf(_: *anyopaque, out: *align(16) [4]f32) callconv(.c) *[4]f32 {
        out.* = .{ 4, 6, 6, 1 };
        return out;
    }

    fn halfOf(_: *anyopaque, out: *align(16) [4]f32) callconv(.c) *[4]f32 {
        out.* = .{ 1, 2, 3, 0 };
        return out;
    }

    const Actor = extern struct {
        vtable: usize = 0,
        name: [0x20]u8,
        length: u64,
        rest: [0x50 - 0x30]u8 = @splat(0),
        resource: ?*anyopaque = null,
        more: [0x70 - 0x58]u8 = @splat(0),
        behavior: ?*anyopaque = null,
        last: [0x10]u8 = @splat(0),

        fn named(text: []const u8) Actor {
            var x: Actor = .{ .name = @splat(0), .length = text.len };
            @memcpy(x.name[0..text.len], text);
            return x;
        }
    };

    /// One field of a component, as shown.
    fn number(h: *Harness, a: std.mem.Allocator, entity: @import("wraith").Wraith.EntityId, component: []const u8, field: []const u8) !f64 {
        for (try h.scene.components(a, entity)) |c| if (std.mem.eql(u8, c.name.slice(), component)) {
            for (c.values.slice()) |v| if (std.mem.eql(u8, v.name.slice(), field)) return v.value.get().?.number;
        };
        return error.NotThere;
    }

    /// One of the game's values, valid until the next update.
    fn valueOf(comptime T: type, h: *Harness, entity: W.EntityId, component: []const u8) !*const T {
        const k = try h.scene.kindNamed(component);
        const x = if (k.isLive()) (k.live.read(entity) orelse return error.NotThere).value else (k.values.get(entity) orelse return error.NotThere).copy.value;
        return @ptrCast(@alignCast(x.ptr));
    }

    /// How many there are in the scene now.
    fn count(h: *Harness) !usize {
        var a: std.heap.ArenaAllocator = .init(testing.allocator);
        defer a.deinit();
        return (try h.scene.entities(a.allocator())).len;
    }

    extern fn wraith_test_granblue_loop(loop: *u8) callconv(.c) void;
    extern fn wraith_test_granblue_create(system: *u8, name: *u8, resource: *u8, info: ?*u8) callconv(.c) ?*Actor;
    extern fn wraith_test_granblue_free(actor: *Actor) callconv(.c) void;

    /// One archive, whose index has one packed file, in `data.11`.
    const loader = struct {
        const String = @import("wraith").skry.String;

        var archive: extern struct { before: [0x40]u8 = @splat(0), index: *const [192]u8 = &index } = .{};
        var index: [192]u8 = @splat(0);
        var first: [1]*anyopaque = .{@ptrCast(&archive)};
        var archives: extern struct { first: *anyopaque, end: usize = 0, capacity: usize = 0, seed: u64 = 0, is_open: u8 = 0 } = .{ .first = @ptrCast(&first) };

        /// Not open yet. Its index is a FlatBuffer: its fields' places, then each of them, one of each.
        fn close() void {
            archives.is_open = 0;
            archives.end = @intFromPtr(&first) + @sizeOf(usize);
            for ([_][2]u8{
                .{ 0, 32 },  .{ 8, 20 },  .{ 18, 4 },  .{ 20, 8 },   .{ 22, 12 }, .{ 24, 16 }, .{ 26, 20 },
                .{ 32, 24 }, .{ 36, 28 }, .{ 40, 40 }, .{ 44, 52 },  .{ 48, 80 }, .{ 52, 92 }, .{ 64, 1 },
                .{ 80, 1 },  .{ 88, 9 },  .{ 96, 1 },  .{ 122, 11 }, .{ 128, 1 }, .{ 144, 1 }, .{ 148, 6 },
            }) |at| index[at[0]] = at[1];
            std.mem.writeInt(u64, index[68..76], std.hash.XxHash64.hash(0, "model/packed.bin"), .little);
            std.mem.writeInt(u64, index[132..140], std.hash.XxHash64.hash(0, "model/loose.bin"), .little);
        }

        /// Opens the archives and waits for the plugin to list them.
        fn openAll(h: *Harness, a: std.mem.Allocator, expected: usize) !void {
            archives.is_open = 1;
            for (0..1000) |_| {
                if ((try h.assets.find(a, .{ .folder = .empty, .text = .empty })).len == expected) return;
                os.thread.sleepMs(5);
            }
            return error.NotListed;
        }

        fn hash(text: [*]const u8, len: usize) callconv(.c) u64 {
            return std.hash.XxHash64.hash(0, text[0..len]);
        }

        fn findLoose(of: u64) callconv(.c) u64 {
            return if (of == std.hash.XxHash64.hash(0, "model/loose.bin")) 0 else std.math.maxInt(u64);
        }

        fn findPacked(of: u64) callconv(.c) u64 {
            return if (of == std.hash.XxHash64.hash(0, "model/packed.bin")) 0 else std.math.maxInt(u64);
        }

        fn exists(path: *const String) callconv(.c) bool {
            return std.mem.endsWith(u8, path.slice(), "acked.bin");
        }

        fn size(path: *const String) callconv(.c) i64 {
            return if (exists(path)) 5 else 0;
        }

        fn load(_: u32, _: *const String, _: ?*u8, _: usize) callconv(.c) usize {
            return 7;
        }

        fn read(out: *[3]usize, _: usize, path: *const String) callconv(.c) *[3]usize {
            out.* = if (exists(path)) .{ 1, 1, 5 } else @splat(0);
            return out;
        }

        fn open(out: *[2]usize, path: *const String) callconv(.c) *[2]usize {
            out.* = if (exists(path)) .{ 1, 1 } else @splat(0);
            return out;
        }

        extern fn wraith_test_granblue_exists(path: *const String) callconv(.c) bool;
        extern fn wraith_test_granblue_size(path: *const String) callconv(.c) i64;
        extern fn wraith_test_granblue_load(kind: u32, path: *const String, done: ?*u8, context: usize, more: usize) callconv(.c) usize;
        extern fn wraith_test_granblue_read(out: *[3]usize, kind: usize, path: *const String) callconv(.c) *[3]usize;
        extern fn wraith_test_granblue_open(out: *[2]usize, path: *const String) callconv(.c) *[2]usize;
        extern fn wraith_test_granblue_listed(text: [*]const u8, len: usize) callconv(.c) u64;

        /// Asks for some in each way it can.
        fn ask() !void {
            const is_packed: String = .from("C:\\Example\\Data\\Model\\Packed.bin");
            const loose: String = .from("data/model/loose.bin");
            const none: String = .from("data/none.bin");
            try testing.expect(wraith_test_granblue_exists(&is_packed));
            try testing.expectEqual(5, wraith_test_granblue_size(&is_packed));
            try testing.expectEqual(7, wraith_test_granblue_load(1, &loose, null, 2, 3));
            var data: [3]usize = undefined;
            try testing.expectEqual(0, wraith_test_granblue_read(&data, 0, &none)[0]);
            var reader: [2]usize = undefined;
            try testing.expectEqual(1, wraith_test_granblue_open(&reader, &is_packed)[0]);
            for ([_][]const u8{ "model/packed.bin", "model/loose.bin" }) |text| _ = wraith_test_granblue_listed(text.ptr, text.len);
        }

        /// Reading fails, as the file doesn't exist here.
        fn expectUnread(h: *Harness, a: std.mem.Allocator) !void {
            // Clears the thread's error text, so it doesn't outlive the plugin
            defer skry_rt.letGo();
            const one = try h.assets.readable(a, 0);
            defer one.reader.thing.unref();
            var into: [9]u8 = undefined;
            const is = @import("wraith").skry;
            try testing.expectError(error.Failed, one.reader.read.func.call(.{ is.ConstSlice(@import("wraith").Wraith.AssetId).from(one.ids), 0, is.Slice(u8).from(&into) }).get());
        }

        /// Compares each asset's path, source, and its requests, loads, misses and checks.
        fn check(h: *Harness, a: std.mem.Allocator) !void {
            const said = try h.assets.get(a, &.{ 0, 1, 2, 3 });
            try testing.expectEqual(3, said.len);
            for (said, [_]?u64{ 9, 6, null }) |x, bytes| try testing.expectEqual(bytes, x.size.get());
            for (said, [_][]const u8{ "model/packed.bin", "model/loose.bin", "none.bin" }, [_][]const u8{ "data.11", "loose", "" }, [_][4]u32{ .{ 2, 1, 0, 2 }, .{ 1, 0, 0, 0 }, .{ 1, 0, 1, 0 } }) |x, path, from, counts| {
                try testing.expectEqualStrings(path, x.ids.slice()[1].text.slice());
                try testing.expectEqual(std.hash.XxHash64.hash(0, path), x.ids.slice()[0].value);
                try testing.expectEqualStrings(from, x.from.slice());
                try testing.expectEqual(counts, [4]u32{ x.asks, x.loads, x.misses, x.checks });
            }
        }
    };

    fn create(_: *u8, _: *u8, _: *u8, _: ?*u8) callconv(.c) ?*Actor {
        return &made[1];
    }

    fn free(actor: *Actor) callconv(.c) void {
        freed = actor;
        held[0] = null;
    }

    fn update(loop: *u8) callconv(.c) void {
        updates += loop.*;
        ticks = phases.ticks.load(.monotonic);
    }

    comptime {
        if (@import("builtin").cpu.arch == .x86_64) {
            @export(&update, .{ .name = "wraith_test_granblue_update" });
            @export(&create, .{ .name = "wraith_test_granblue_made" });
            @export(&free, .{ .name = "wraith_test_granblue_freed" });
            @export(&spare, .{ .name = "wraith_test_granblue_spare" });
            @export(&ui, .{ .name = "wraith_test_granblue_ui" });
            @export(&lookAt, .{ .name = "wraith_test_granblue_look_at" });
            @export(&skin, .{ .name = "wraith_test_granblue_skin" });
            @export(&slow, .{ .name = "wraith_test_granblue_slow" });
            @export(&slow_rates_at, .{ .name = "wraith_test_granblue_rates" });
            @export(&all, .{ .name = "wraith_test_granblue_all" });
            @export(&first_camera, .{ .name = "wraith_test_granblue_cameras" });
            @export(&camera_count, .{ .name = "wraith_test_granblue_count" });
            @export(&drawn_camera, .{ .name = "wraith_test_granblue_drawn" });
            @export(&handles_at, .{ .name = "wraith_test_granblue_handles" });
            @export(&classes, .{ .name = "wraith_test_granblue_classes" });
            @export(&loader.archives, .{ .name = "wraith_test_granblue_archives" });
            for (.{ "hash", "findLoose", "findPacked", "exists", "size", "load", "read", "open" }) |name| @export(&@field(loader, name), .{ .name = "wraith_test_granblue_on_" ++ name });
            asm (
                \\.intel_syntax noprefix
                \\.text
                \\.globl wraith_test_granblue_loop
                \\wraith_test_granblue_loop:
                \\    sub rsp, 40
                \\    mov qword ptr [rsp + 48], rcx
                \\    call 4f
                \\    call 5f
                \\    mov rax, qword ptr [rip + wraith_test_granblue_rates]
                \\    .byte 0x83, 0xB8, 0xBC, 0, 0, 0, 0
                \\    mov rcx, qword ptr [rsp + 48]
                \\    call wraith_test_granblue_update
                \\    mov rax, qword ptr [rip + 2f]
                \\    test rax, rax
                \\    .byte 0x0F, 0x84
                \\    .long 1f - . - 4
                \\    cmp byte ptr [rax + 0xEA], 0
                \\1:  add rsp, 40
                \\    ret
                \\4:  push rbx
                \\    .byte 0xC5, 0xFA, 0x10, 0x05
                \\    .long 2f - . - 4
                \\    .byte 0xC5, 0xFA, 0x11, 0x05
                \\    .long wraith_test_granblue_spare - . - 4
                \\    sub rsp, 32
                \\    call wraith_test_granblue_slow
                \\    add rsp, 32
                \\    pop rbx
                \\5:  ret
                \\2:  .quad 0
                \\    .byte 0x48, 0x8B, 0x15
                \\    .long wraith_test_granblue_handles - . - 4
                \\    .byte 0x48, 0x8B, 0x86, 0x90, 5, 0, 0
                \\    .byte 0x48, 0x8D, 0x0D
                \\    .long wraith_test_granblue_classes + 8 - . - 4
                \\    .byte 0x48, 0x39, 0xC8, 0x74, 0, 0x48, 0x8B, 0, 0x48, 0x39, 0xC8, 0x74, 0, 0x48, 0x85, 0xC0, 0x75, 0, 0x48, 0x85, 0xC0, 0x74, 0
                \\    .byte 0xC7, 0x86, 0xD0, 3, 0, 0
                \\    .byte 0x48, 0x8D, 0x05
                \\    .long wraith_test_granblue_classes + 16 - . - 4
                \\    .byte 0xC3, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC, 0xCC
                \\    .byte 0x56, 0x57, 0x48, 0x83, 0xEC, 0x28, 0x89, 0xD7, 0x48, 0x89, 0xCE, 0x48, 0x81, 0xC1, 0, 4, 0, 0
                \\    .byte 0x48, 0x8D, 0x0D
                \\    .long wraith_test_granblue_classes + 24 - . - 4
                \\    .byte 0x48, 0x39, 0xC8, 0x74, 0, 0x48, 0x8B, 0, 0x48, 0x39, 0xC8, 0x74, 0, 0x48, 0x85, 0xC0, 0x75, 0, 0x48, 0x85, 0xC0, 0x74, 0
                \\    .byte 0x8B, 0x86, 0x38, 9, 0, 0
                \\    .byte 0x48, 0x8B, 0x05
                \\    .long wraith_test_granblue_rates - . - 4
                \\    .byte 0x0F, 0x84, 0, 0, 0, 0, 0xC5, 0xF8, 0x28, 0xE1
                \\    .byte 0xE8
                \\    .long wraith_test_granblue_look_at - . - 4
                \\    .byte 0xC5, 0xF8, 0x29, 0x7C, 0x24, 0, 0x48, 0x8D, 0x4C, 0x24
                \\    .byte 0xE8
                \\    .long wraith_test_granblue_skin - . - 4
                \\    .byte 0x4D, 0x8B, 0xAC, 0x24, 0, 0, 0, 0, 0x4D, 0x85, 0xED, 0x0F, 0x84
                \\    .byte 0x48, 0x8B, 0x1D
                \\    .long wraith_test_granblue_all - . - 4
                \\    .byte 0x4C, 0x8B, 0x3D
                \\    .long wraith_test_granblue_all + 8 - . - 4
                \\    .byte 0x48, 0x89, 0xF9
                \\    .byte 0x39, 0x15
                \\    .long wraith_test_granblue_count - . - 4
                \\    .byte 0x0F, 0x8E, 0, 0, 0, 0, 0x48, 0x8B, 0x0D
                \\    .long wraith_test_granblue_cameras - . - 4
                \\    .byte 0x41, 0x89, 0xD0, 0x49, 0x69, 0xD0
                \\    .byte 0x8B, 0x35
                \\    .long wraith_test_granblue_drawn - . - 4
                \\    .byte 0x48, 0x8D, 0x05, 0, 0, 0, 0, 0x48, 0x8B, 0x04
                \\.globl wraith_test_granblue_create
                \\.seh_proc wraith_test_granblue_create
                \\wraith_test_granblue_create:
                \\    push rdi
                \\    .seh_pushreg rdi
                \\    sub rsp, 32
                \\    .seh_stackalloc 32
                \\    .seh_endprologue
                \\    call wraith_test_granblue_made
                \\    jmp 3f
                \\    .byte 0x48, 0x89, 0xCF, 0x8B, 0x05, 0, 0, 0, 0, 0x65, 0x48, 0x8B, 0x0C, 0x25, 0x58, 0, 0, 0
                \\    .byte 0x48, 0x8B, 0x04, 0xC1, 0x80, 0xB8, 0x39, 0x16, 0, 0, 0
                \\3:  add rsp, 32
                \\    pop rdi
                \\    ret
                \\.seh_endproc
                \\.globl wraith_test_granblue_draw_ui
                \\wraith_test_granblue_draw_ui:
                \\    .byte 0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x81, 0xEC, 0x58, 1, 0, 0
                \\    .byte 0xC5, 0xF8, 0x29, 0xB4, 0x24, 0x40, 1, 0, 0
                \\    .byte 0x49, 0x8B, 0x30, 0x48, 0x8B, 0x3A, 0x48, 0x89, 0xF9
                \\    call wraith_test_granblue_ui
                \\    .byte 0xC5, 0xF8, 0x28, 0xB4, 0x24, 0x40, 1, 0, 0
                \\    add rsp, 0x158
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    ret
                \\.globl wraith_test_granblue_free
                \\wraith_test_granblue_free:
                \\    push rbp
                \\    push r15
                \\    push r14
                \\    push rsi
                \\    push rdi
                \\    push rbx
                \\    sub rsp, 72
                \\    lea rbp, [rsp + 64]
                \\    mov qword ptr [rbp], -2
                \\    mov rbx, rcx
                \\    call wraith_test_granblue_freed
                \\    add rsp, 72
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    pop r15
                \\    pop rbp
                \\    ret
                \\    .byte 0x48, 0x8B, 0x15
                \\    .long wraith_test_granblue_archives - . - 4
                \\    .byte 0x48, 0x8B, 0x0C, 0xCA, 0x48, 0x85, 0xC9, 0x74
                \\.seh_proc wraith_test_granblue_find_loose
                \\wraith_test_granblue_find_loose:
                \\    sub rsp, 40
                \\    .seh_stackalloc 40
                \\    .seh_endprologue
                \\    call wraith_test_granblue_on_findLoose
                \\    jmp 3f
                \\    .byte 0x4C, 0x89, 0xDF, 0x48, 0x29, 0xF7, 0x66, 0x83, 0x3F, 0x11
                \\3:  add rsp, 40
                \\    ret
                \\.seh_endproc
                \\.seh_proc wraith_test_granblue_find_packed
                \\wraith_test_granblue_find_packed:
                \\    sub rsp, 40
                \\    .seh_stackalloc 40
                \\    .seh_endprologue
                \\    call wraith_test_granblue_on_findPacked
                \\    jmp 3f
                \\    .byte 0x4C, 0x89, 0xDF, 0x48, 0x29, 0xF7, 0x66, 0x83, 0x3F, 0x0B
                \\3:  add rsp, 40
                \\    ret
                \\.seh_endproc
                \\.globl wraith_test_granblue_exists
                \\wraith_test_granblue_exists:
                \\    .byte 0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x58, 0x80, 0x3D
                \\    .long wraith_test_granblue_archives + 0x20 - . - 5
                \\    .byte 1
                \\    call wraith_test_granblue_on_exists
                \\    add rsp, 0x58
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    ret
                \\.globl wraith_test_granblue_size
                \\wraith_test_granblue_size:
                \\    .byte 0x41, 0x56, 0x56, 0x57, 0x55, 0x53, 0x48, 0x83, 0xEC, 0x60, 0x80, 0x3D
                \\    .long wraith_test_granblue_archives + 0x20 - . - 5
                \\    .byte 1
                \\    call wraith_test_granblue_on_size
                \\    add rsp, 0x60
                \\    pop rbx
                \\    pop rbp
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    ret
                \\.globl wraith_test_granblue_load
                \\wraith_test_granblue_load:
                \\    .byte 0x55, 0x41, 0x57, 0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x81, 0xEC, 8, 1, 0, 0
                \\    .byte 0x48, 0x8D, 0xAC, 0x24, 0x80, 0, 0, 0, 0x48, 0xC7, 0x85, 0x80, 0, 0, 0, 0xFE, 0xFF, 0xFF, 0xFF
                \\    call wraith_test_granblue_on_load
                \\    add rsp, 0x108
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    pop r15
                \\    pop rbp
                \\    ret
                \\.globl wraith_test_granblue_read
                \\wraith_test_granblue_read:
                \\    .byte 0x55, 0x41, 0x57, 0x41, 0x56, 0x41, 0x54, 0x56, 0x57, 0x53, 0x48, 0x81, 0xEC, 0x90, 0, 0, 0
                \\    .byte 0x48, 0x8D, 0xAC, 0x24, 0x80, 0, 0, 0, 0x48, 0xC7, 0x45, 8, 0xFE, 0xFF, 0xFF, 0xFF, 0x4C, 0x89, 0xC7
                \\    call wraith_test_granblue_on_read
                \\    add rsp, 0x90
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r12
                \\    pop r14
                \\    pop r15
                \\    pop rbp
                \\    ret
                \\.globl wraith_test_granblue_open
                \\wraith_test_granblue_open:
                \\    .byte 0x55, 0x41, 0x57, 0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x81, 0xEC, 0xB8, 0, 0, 0
                \\    .byte 0x48, 0x8D, 0xAC, 0x24, 0x80, 0, 0, 0, 0xC5, 0xF8, 0x29, 0x75, 0x20
                \\    .byte 0x48, 0xC7, 0x45, 0x18, 0xFE, 0xFF, 0xFF, 0xFF, 0x48, 0x89, 0xD7
                \\    call wraith_test_granblue_on_open
                \\    add rsp, 0xB8
                \\    pop rbx
                \\    pop rdi
                \\    pop rsi
                \\    pop r14
                \\    pop r15
                \\    pop rbp
                \\    ret
                \\.globl wraith_test_granblue_listed
                \\wraith_test_granblue_listed:
                \\    push rbx
                \\    push r14
                \\    sub rsp, 40
                \\    call wraith_test_granblue_on_hash
                \\    mov rcx, rax
                \\    call wraith_test_granblue_find_packed
                \\    mov rbx, rax
                \\    mov r14, rax
                \\    add rsp, 40
                \\    pop r14
                \\    pop rbx
                \\    ret
                \\.att_syntax prefix
            );
        }
    }
};

test "Baldur's Gate 3's plugin, as it ships, runs only in either of its exes, and without what it looks for in them" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    for ([_][]const u8{ "notepad.exe", "bg3.exe", "bg3_dx11.exe" }, [_]Plugins.State{ .off, .running, .running }) |exe, state| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        h.player.targets.here.exe = exe;
        try h.plugins.read(io, try h.shipped("granite", fakes.granite), .{ .source = .builtin });
        try h.plugins.read(io, try h.shipped("baldurs_gate_3", fakes.baldurs_gate_3), .{ .source = .builtin });
        try h.plugins.start();
        h.plugins.idle();
        try testing.expectEqual(state, h.plugins.named("baldursgate3").?.state);
    }
}

test "Granblue's plugin, as it ships, runs only in its game, ticks around its update and has what's in it" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    for ([_][]const u8{ "notepad.exe", "granblue_fantasy_relink.exe" }, [_]Plugins.State{ .off, .running }) |exe, state| {
        var h: Harness = undefined;
        try h.init(2);
        defer h.deinit();
        errdefer h.show();
        // The game's thread has its own
        defer @import("game/Answers.zig").letGo();
        h.player.targets.here.exe = exe;
        try h.plugins.read(io, try h.shipped("granite", fakes.granite), .{ .source = .builtin });
        try h.plugins.read(io, try h.shipped("granblue_relink", fakes.granblue_relink), .{ .source = .builtin });
        granblue.loader.close();
        try h.plugins.start();
        h.plugins.idle();
        try testing.expectEqual(state, h.plugins.named("granbluerelink").?.state);

        granblue.phases = &h.display.graphics.phases;
        granblue.updates = 0;
        granblue.ticks = 0;
        granblue.node = .{};
        granblue.joints = .{ .{ .number = 0x12, .parent = &granblue.joints[1] }, .{ .number = 0xa, .parent = &granblue.node } };
        granblue.joints[0].world[13] = 7;
        granblue.slow_rates = .{};
        granblue.slow_rates.groups[1].rate = 2;
        granblue.parts = .{ 0, @intFromPtr(&granblue.model) };
        granblue.behavior = @splat(0);
        granblue.behavior[0] = @intFromPtr(&granblue.behavior_table);
        granblue.behavior[5] = @intFromPtr(&granblue.parts);
        granblue.made[0].behavior = &granblue.behavior;
        for (&granblue.made, &granblue.resources) |*one, *from| one.resource = from;
        granblue.weapon = .{ .start = granblue.behavior, .rest = @splat(0), .holder = .{ .index = 1, .actor = &granblue.made[0], .stamp = 7 } };
        granblue.weapon.start[0] = @intFromPtr(&granblue.weapon_table);
        granblue.made[1].behavior = &granblue.weapon;
        granblue.held = .{&granblue.made[0]};
        granblue.all = .{ @intFromPtr(&granblue.list), @intFromPtr(&granblue.list) + @sizeOf(usize) };
        var once: u8 = 1;

        // Ticks while its speed's tried
        var paced: u64 = 0;
        granblue.wraith_test_granblue_loop(&once);
        const ticks: u32 = @intFromBool(state == .running);
        try testing.expectEqual(1, granblue.updates);
        try testing.expectEqual(ticks, granblue.ticks);

        var a: std.heap.ArenaAllocator = .init(testing.allocator);
        defer a.deinit();
        try testing.expectEqual(&granblue.made[1], granblue.wraith_test_granblue_create(&once, &once, &once, null));
        granblue.wraith_test_granblue_loop(&once);
        const world = h.scene.worldOf(a.allocator(), Scene.game);
        if (state == .running) {
            const all = try h.scene.entities(a.allocator());
            try testing.expectEqual(4, all.len);
            const player = for (all) |x| {
                if (std.mem.eql(u8, x.name.slice(), "Pl0000")) break x.entity;
            } else return error.NoPlayer;
            const camera = for (all) |x| {
                if (std.mem.eql(u8, x.name.slice(), "Camera")) break x.entity;
            } else return error.NoCamera;
            const made = for (all) |x| {
                if (std.mem.eql(u8, x.name.slice(), "Em1700")) break x.entity;
            } else return error.NotMade;

            try testing.expectEqualSlices(@TypeOf(player), &.{player}, try h.scene.having(a.allocator(), "Wraith.Character"));

            // Read from the update after they're read
            _ = try h.scene.components(a.allocator(), player);
            _ = try h.scene.components(a.allocator(), camera);
            granblue.wraith_test_granblue_loop(&once);
            try testing.expectEqual(5, try granblue.number(&h, a.allocator(), player, "Wraith.Transform", "position.y"));
            try testing.expectEqual(1, try granblue.number(&h, a.allocator(), player, "Wraith.Transform", "scale.x"));
            try testing.expectEqual(8, try granblue.number(&h, a.allocator(), player, "Wraith.Bounds", "max.y"));
            try testing.expectEqual(9, try granblue.number(&h, a.allocator(), camera, "Wraith.Transform", "position.z"));
            try testing.expectEqual(0.75, try granblue.number(&h, a.allocator(), camera, "Wraith.Camera", "fov"));

            // The root bone comes first, and its pose matches them
            const updates = granblue.updates;
            const ticked = granblue.ticks;
            for (0..2) |_| {
                _ = try h.scene.components(a.allocator(), player);
                granblue.wraith_test_granblue_loop(&once);
            }
            granblue.updates = updates;
            paced += granblue.ticks - ticked;
            const bones = (try granblue.valueOf(W.Skeleton, &h, player, "Wraith.Skeleton")).bones.slice();
            try testing.expectEqual(2, bones.len);
            try testing.expectEqualStrings("_00a", bones[0].name.slice());
            try testing.expectEqualStrings("_012", bones[1].name.slice());
            try testing.expect(bones[0].id != bones[1].id and h.scene.hasPart(player, bones[0].id) and h.scene.hasPart(player, bones[1].id));
            try testing.expect(bones[0].parent.get() == null and bones[1].parent.get().? == 0);
            const pose = (try granblue.valueOf(W.Pose, &h, player, "Wraith.Pose")).bones.items().slice();
            try testing.expectEqual(2, pose.len);
            try testing.expect(pose[0].getTranslation().y == 5 and pose[1].getTranslation().y == 7);

            // The drawn model is posed with its children, while the game's joints don't move
            {
                const before = .{ granblue.updates, granblue.ticks };
                var by: History.Pending = .{ .a = h.history.a };
                defer by.deinit();
                const moved = [_]W.BoneOverride{.{ .bone = bones[0].id, .position = .from(@import("lib_math").Vec3.init(3, 0, 0)), .rotation = .none, .scale = .none }};
                var to: W.SkeletonOverride = .{ .bones = .from(&moved), .chains = .empty };
                const k = try h.scene.kindNamed("Wraith.SkeletonOverride");
                const c = k.newest().?;
                const stored = try k.hold(h.scene.a, c, .at(c.unit, c.variant, c.type, &to));
                defer stored.unref();
                try testing.expect(try granblue.skinsAt(.{ 4, 4 }, false));
                try h.scene.set(k, player, stored, &by);
                try testing.expect(try granblue.skinsAt(.{ 7, 7 }, true));
                for ([_]W.EntityId{ player, made }) |entity| {
                    for (0..2) |_| {
                        _ = try h.scene.components(a.allocator(), entity);
                        granblue.wraith_test_granblue_loop(&once);
                    }
                    for ((try granblue.valueOf(W.Pose, &h, entity, "Wraith.Pose")).bones.items().slice()) |at| try testing.expectEqual(7, at.getTranslation().x);
                }
                // A chain's solved on that, and baked it's the same without it
                {
                    const math = @import("lib_math");
                    const looks = [_]W.IkChain{.{ .tip = bones[1].id, .solver = .lookAt, .space = .world, .target = .init(50, 7, 6), .rotation = .none, .pole = .none }};
                    to.chains = .from(&looks);
                    const chained = try k.hold(h.scene.a, c, .at(c.unit, c.variant, c.type, &to));
                    defer chained.unref();
                    try h.scene.set(k, player, chained, &by);
                    const game = [_]math.Mat4{ .translation(.init(4, 5, 6)), .translation(.init(4, 7, 6)) };
                    var solved = game;
                    try testing.expect(try h.scene.pose(a.allocator(), player, &solved));
                    to.bones = .from(try h.scene.bakeIk(a.allocator(), player, bones[1].id));
                    try testing.expectError(error.NotFound, h.scene.bakeIk(a.allocator(), player, bones[0].id));
                    to.chains = .empty;
                    const baked = try k.hold(h.scene.a, c, .at(c.unit, c.variant, c.type, &to));
                    defer baked.unref();
                    try h.scene.set(k, player, baked, &by);
                    var again = game;
                    try testing.expect(try h.scene.pose(a.allocator(), player, &again));
                    for (solved, again) |want, got| try testing.expect(got.approxEql(want, 1e-4) and got.getTranslation().x == 7);
                }
                try h.scene.remove(player, "Wraith.SkeletonOverride", &by);
                // After another skin, it's drawn in the game's pose
                try testing.expect(try granblue.skinsAt(.{ 4, 4 }, true));
                try testing.expect(try granblue.skinsAt(.{ 4, 4 }, false));
                paced += granblue.ticks - before[1];
                granblue.updates = before[0];
            }

            // A weapon's under who holds it
            for (try h.scene.entities(a.allocator())) |x| if (x.entity == made) try testing.expectEqual(player, x.parent);

            // Written before the next update, without changing the rest
            var by: History.Pending = .{ .a = h.history.a };
            try h.scene.edit(player, "Wraith.Transform", "position.y", .of(.{ .number = 8 }), &by);
            granblue.wraith_test_granblue_loop(&once);
            try testing.expectEqual([3]f32{ 4, 8, 6 }, granblue.node.position[0..3].*);
            try testing.expectEqual([4]f32{ 0, 0, 0, 1 }, granblue.node.rotation);
            try testing.expectEqual(8, granblue.node.world[13]);
            try testing.expectEqual(1, granblue.moves);
            granblue.moves = 0;

            // The drawn camera moves there, with the rest from the game, then goes back
            granblue.place(1, 2);
            try testing.expectEqual([2][4]f32{ .{ 2, 0, 0, 1 }, .{ 2, 0, -4, 1 } }, granblue.placed);
            var to: @import("wraith").Wraith.CameraOverride = .{ .position = .from(@import("lib_math").Vec3.init(7, 8, 9)), .fov = .from(@as(f32, 1.5)) };
            const steered = for (h.scene.kinds.values()) |k| {
                if (std.mem.eql(u8, k.name, "Wraith.CameraOverride")) break k;
            } else unreachable;
            const c = steered.newest().?;
            const stored = try steered.hold(h.scene.a, c, .at(c.unit, c.variant, c.type, &to));
            defer stored.unref();
            try h.scene.set(steered, camera, stored, &by);
            granblue.place(0, 2);
            try testing.expectEqual(2, granblue.placed[0][0]);
            granblue.place(1, 2);
            try testing.expectEqual([2][4]f32{ .{ 7, 8, 9, 1 }, .{ 7, 8, 5, 1 } }, granblue.placed);
            try testing.expect(granblue.cameras[1].fov == 1.5 and granblue.cameras[1].is_dirty);
            try h.scene.remove(camera, "Wraith.CameraOverride", &by);
            granblue.place(1, 3);
            try testing.expectEqual(3, granblue.placed[0][0]);
            try testing.expectEqual(0.75, granblue.cameras[1].fov);

            // The game's own rate is there again after
            defer by.deinit();
            const had = granblue.ticks;
            for ([_]f64{ 0.5, 0, 1.5 }, [_]f32{ 1, 0, 3 }) |speed, rate| {
                try h.scene.edit(Scene.game, "Wraith.Speed", "simulation", .of(.{ .number = speed }), &by);
                try testing.expect(granblue.goesAt(rate));
                try testing.expectEqual(2, granblue.slow_rates.groups[1].rate);
                try testing.expectEqual(2, granblue.slow_rates.groups[1].last);
                try testing.expectEqual(@as(f32, @floatCast(speed)), h.scene.time.speed(Scene.game));
            }
            try h.scene.edit(Scene.game, "Wraith.Speed", "paused", .of(.{ .toggle = true }), &by);
            try testing.expect(granblue.goesAt(0));
            paced += granblue.ticks - had;

            try testing.expect(granblue.drawsUi(true));
            try h.scene.edit(Scene.game, "Wraith.HideHud", null, undefined, &by);
            try testing.expect(granblue.drawsUi(false));
            try h.scene.remove(Scene.game, "Wraith.HideHud", &by);
            try testing.expect(granblue.drawsUi(true));
            // It's back as the plugin stops too
            try h.scene.edit(Scene.game, "Wraith.HideHud", null, undefined, &by);
            try testing.expect(granblue.drawsUi(false));
        }
        try testing.expectEqual(state != .running, world.leftHanded);

        // Requests aren't logged before its archives are open
        try granblue.loader.ask();
        try testing.expectEqual(0, (try h.assets.get(a.allocator(), &.{0})).len);
        try granblue.loader.openAll(&h, a.allocator(), if (state == .running) 2 else 0);
        try granblue.loader.ask();
        if (state == .running) {
            try granblue.loader.check(&h, a.allocator());
            try granblue.loader.expectUnread(&h, a.allocator());
        }
        granblue.wraith_test_granblue_free(&granblue.made[0]);
        try testing.expectEqual(&granblue.made[0], granblue.freed);
        try testing.expectEqual(1 + 2 * ticks, try granblue.count(&h));
        h.plugins.stop();
        h.plugins.idle();
        granblue.wraith_test_granblue_loop(&once);
        try granblue.loader.ask();
        if (state == .running) try granblue.loader.check(&h, a.allocator()) else try testing.expectEqual(0, (try h.assets.get(a.allocator(), &.{0})).len);
        try testing.expectEqual(3 + 2 * ticks, granblue.updates);
        try testing.expectEqual(4 * ticks + paced, granblue.ticks);
        try testing.expectEqual(2, granblue.went);
        try testing.expect(granblue.drawsUi(true));
        try testing.expectEqual(1, h.scene.time.speed(Scene.game));
        try testing.expectEqual(1, try granblue.count(&h));
        try testing.expectEqual(0, h.log.entries.len);
    }
}

test "a plugin turned off stops with those needing it, and starts again once on" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("base", "example.base", fakes.c, ""), .{});
    try plugins.read(io, try h.fake("top", "example.top", fakes.zig, "{ id: \"example.base\" }"), .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.cpp, ""), .{ .off = true });
    try plugins.start();
    plugins.idle();
    try testing.expectEqual(.running, plugins.named("example.top").?.state);
    try testing.expectEqual(.off, plugins.named("example.other").?.state);

    // Through `control`, as a plugin or the daemon would
    const control: @import("wraith").Wraith.Plugins = .from(&plugins.control);
    try (try rt.await(io, control.set(.from("example.base"), false))).check();
    plugins.idle();
    try testing.expect(plugins.settled);
    try testing.expectEqual(.off, plugins.named("example.base").?.state);
    try testing.expectEqual(.off, plugins.named("example.top").?.state);

    try testing.expect(plugins.set("example.base", true));
    try testing.expect(plugins.set("example.other", true));
    plugins.idle();
    for (plugins.list.items) |e| try testing.expectEqual(.running, e.state);
    try testing.expect(!plugins.set("example.missing", true));

    // The list the daemon sees, valid until this task asks again
    defer skry_rt.letGo();
    const infos = (try rt.await(io, control.list())).slice();
    try testing.expectEqualStrings("example.base", infos[0].id.slice());
    try testing.expectEqual(1, infos[0].neededBy.len);
    try testing.expectEqualStrings("example.top", infos[0].neededBy.slice()[0].slice());
    try testing.expectError(error.NotFound, (try rt.await(io, control.set(.from("example.missing"), true))).check());

    plugins.stop();
    plugins.idle();
    try testing.expect(plugins.settled);
}

test "a package is read, with why one can't be or isn't installed" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const a = h.arena.allocator();
    const control: @import("wraith").Wraith.Plugins = .from(&h.plugins.control);
    const path = try std.fs.path.join(a, &.{ try h.tmp.dir.realPathFileAlloc(io, ".", a), "tools.wrp" });
    var why: []const u8 = "";
    try h.tmp.dir.writeFile(io, .{ .sub_path = "tools.wrp", .data = try @import("shared_plugins").Package.pack(a, &.{
        .{ .path = "plugin.skry", .data = "namespace Example.Tools;\nconst plugin: Wraith.Plugin = { title: \"Tools\", scripts: { \"main.lua\" } };" },
        .{ .path = "skry.json", .data = "{ \"name\": \"Example.Tools\", \"version\": \"1.2\" }" },
        .{ .path = "main.lua", .data = "print('hi')" },
    }, &why) });
    defer skry_rt.letGo();
    const p = try (try rt.await(io, control.readPackage(.from(path)))).get();
    try testing.expectEqualStrings("example.tools", p.id.slice());
    try testing.expectEqualStrings("main.lua", p.plugin.scripts.slice()[0].slice());
    try testing.expectEqualStrings("print('hi')", p.files.slice()[2].data.slice());
    try testing.expectEqual(null, p.installed.optional());
    try testing.expectError(error.NotFound, (try rt.await(io, control.readPackage(.from("tools.wrp")))).get());
    const again = try std.fs.path.join(a, &.{ try h.tmp.dir.realPathFileAlloc(io, ".", a), "again.wrp" });
    try (try rt.await(io, control.writePackage(.from(again), .from(p.files.slice())))).check();
    try testing.expectEqualStrings("1.2", (try (try rt.await(io, control.readPackage(.from(again)))).get()).version.slice());
    try testing.expectError(error.NotAPlugin, (try rt.await(io, control.writePackage(.from(again), .empty))).check());
    // There's no game, so nowhere for it
    try testing.expectError(error.Failed, (try rt.await(io, control.install(.from(path)))).check());
}

test "one that never starts holds up no other, and gives up as it's turned off or they stop" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;

    try plugins.read(io, try h.fake("stuck", "example.stuck", fakes.zig, ""), .{});
    try plugins.read(io, try h.fake("other", "example.other", fakes.c, ""), .{});
    try plugins.start();
    const other = plugins.named("example.other").?;
    const stuck = plugins.named("example.stuck").?;
    while (!plugins.running(other)) {
        plugins.wake.wait();
        plugins.step();
    }
    for (0..500) |_| {
        if (h.times("started") == 2) break;
        os.thread.sleepMs(10);
    }
    try testing.expectEqual(.starting, stuck.state);

    try testing.expect(plugins.set("example.stuck", false));
    plugins.idle();
    try testing.expectEqual(.off, stuck.state);
    try testing.expectEqual(null, stuck.problem);

    // Told to give up then, not now
    try testing.expect(plugins.set("example.stuck", true));
    plugins.step();
    for (0..500) |_| {
        if (h.times("started") >= 3) break;
        os.thread.sleepMs(10);
    }
    os.thread.sleepMs(50);
    plugins.step();
    try testing.expectEqual(3, h.times("started"));
    plugins.stop();
    plugins.idle();
    for (plugins.list.items) |e| try testing.expectEqual(.stopped, e.state);
}

test "a plugin for other games is off, and starts as this is picked as one" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    const folder = try h.fake("kuro", "example.kuro", fakes.c, "");
    const said = try h.tmp.dir.readFileAlloc(io, "kuro/plugin.skry", h.arena.allocator(), .unlimited);
    try h.write("kuro", "plugin.skry", try std.fmt.allocPrint(h.arena.allocator(), "{s}targets Trails {{ [Wraith.Exes(\"kai.exe\")] Kai, [Wraith.Exes(\"kuro.exe\")] Kuro }}\n", .{said}));
    h.player.targets.here.exe = "notepad.exe";
    try plugins.read(io, folder, .{});
    try plugins.start();
    plugins.idle();
    const e = plugins.named("example.kuro").?;
    try testing.expectEqual(.off, e.state);

    const control: @import("wraith").Wraith.Plugins = .from(&plugins.control);
    {
        defer skry_rt.letGo();
        const infos = (try rt.await(io, control.list())).slice();
        try testing.expect(!infos[0].off);
        try testing.expectEqualStrings("it's for other games: Kai, Kuro", infos[0].problem.slice());
    }

    try h.player.targets.pick("Trails", "Kuro");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expectEqual(1, h.times("started"));

    // It starts again for another, and stops once it's none
    try h.player.targets.pick("Trails", "Kai");
    plugins.idle();
    try testing.expectEqual(.running, e.state);
    try testing.expectEqual(2, h.times("started"));
    try h.player.targets.pick("Trails", null);
    plugins.idle();
    try testing.expectEqual(.off, e.state);
    plugins.stop();
    plugins.idle();
}

/// Another version of `W.Window`, by its name.
const Window = extern struct {
    self: ?*anyopaque = null,
    table: ?*const anyopaque = null,

    pub const skry_type: Skry.TypeId = .{ .name = W.Window.skry_type.name, .hash = 1 };
};

test "what a plugin provides is had by those needing it, through others too, till it's dropped or the plugin stops" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    // A DLL each, as one loaded twice shares its globals
    for ([_][]const u8{
        try h.fake("top", "example.top", fakes.zig, "{ id: \"example.mid\" }"),
        try h.fake("mid", "example.mid", fakes.c, "{ id: \"example.base\" }"),
        try h.fake("base", "example.base", fakes.cpp, ""),
    }) |f| try plugins.read(io, f, .{});
    try plugins.start();
    plugins.idle();

    const Handed = struct {
        fn of(p: *Plugins, id: []const u8) W.Plugins {
            return W.Api.from(&p.named(id).?.plugin.?.lifetime.handed).plugins();
        }
    };
    const base = Handed.of(plugins, "example.base");
    const mid = Handed.of(plugins, "example.mid");
    const top = Handed.of(plugins, "example.top");
    // Any trait's object does
    var one: Skry.Any = undefined;
    const given: Skry.Owned = .{ .self = &one, .table = @ptrCast(&one) };
    try testing.expectEqual(null, top.get(Skry.Owned).table);
    // Its dependency doesn't see it
    const up = mid.provide(Skry.Owned, given);
    try testing.expectEqual(null, base.get(Skry.Owned).table);
    up.drop();
    const held = base.provide(Skry.Owned, given);
    try testing.expectEqual(given, top.get(Skry.Owned));
    try testing.expectEqual(given, mid.get(Skry.Owned));
    try testing.expectEqual(null, top.get(W.Window).table);

    // The newest counts, then the one before again
    var two: Skry.Any = undefined;
    const newer: Skry.Owned = .{ .self = &two, .table = @ptrCast(&two) };
    const again = base.provide(Skry.Owned, newer);
    try testing.expectEqual(newer, top.get(Skry.Owned));
    again.drop();
    try testing.expectEqual(given, top.get(Skry.Owned));
    held.drop();
    try testing.expectEqual(null, top.get(Skry.Owned).table);
    try testing.expectEqual(null, base.provide(Skry.Owned, .none).table);

    // Never dropped, and of another version than what asks has
    try testing.expect(base.provide(Window, .{ .self = &one, .table = &one }).table != null);
    {
        std.testing.log_level = .err;
        defer std.testing.log_level = .warn;
        try testing.expectEqual(null, top.get(W.Window).table);
    }
    plugins.stop();
    plugins.idle();
}

test "a plugin's own address list names places while it's on" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    const plugins = &h.plugins;
    try plugins.read(io, try h.folder("named", "example.named", "title: \"Named\"", null), .{});
    try h.write("named", "addresses.wraith", "{ \"entries\": [ { \"name\": \"Player\", \"location\": \"0x1230\" } ] }");
    try plugins.start();
    plugins.idle();
    const a = h.arena.allocator();
    const me: Game.Names.Owner = .{ .id = "example.other" };
    var why: Game.Names.Problem = .init(a);
    try testing.expectEqual(0x1230, try h.names.eval(&me, "Player", &.{}, &why));
    try testing.expect(plugins.set("example.named", false));
    plugins.idle();
    try testing.expectError(error.UnknownName, h.names.eval(&me, "Player", &.{}, &why));
}

test "a plugin's shaders have the libraries it sees, as Slang and by their files, and its own" {
    const readLibrary = @import("graphics/Shaders.zig").readLibrary;
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    defer skry_rt.letGo();
    errdefer h.show();
    const a = h.arena.allocator();
    const plugins = &h.plugins;
    try plugins.read(io, try h.folder("noise", "Acme.Noise", "title: \"Noise\"", null), .{});
    try h.write("noise", "noise.skry", "namespace Acme.Noise;\nstruct Vec { x: f32, y: f32 }\n[ConstantBuffer] struct Noise { at: Vec, size: f32, more: f32 }");
    try h.write("noise", "blur.slang", "// blur");
    try plugins.read(io, try h.folder("top", "Example.Top", "title: \"Top\", depends: { { id: \"acme.noise\" } }", null), .{});
    try h.write("top", "top.skry", "namespace Example.Top;\n[StructuredBuffer] struct Mine { of: Acme.Noise.Noise }");
    try h.write("top", "wrong.slang", "// wrong");
    try plugins.read(io, try h.folder("apart", "Example.Apart", "title: \"Apart\"", null), .{});
    try plugins.start();
    plugins.idle();
    try h.player.project.write("mine.skry", "[Shader] const most: u32 = 4;");
    try h.player.project.write("fx/glow.slang", "// glow");

    const has = struct {
        fn has(x: *Harness, id: []const u8, path: []const u8, text: []const u8) !void {
            const given = readLibrary(&x.plugins, x.runtime, io, x.arena.allocator(), id, path) catch |err| {
                std.debug.print("{s}: {s}\n", .{ path, rt.explanation(x.runtime, err) });
                return err;
            };
            errdefer std.debug.print("{s}\n", .{given});
            try testing.expect(std.mem.indexOf(u8, given, text) != null);
        }
    }.has;
    try has(&h, "example.top", "Acme/Noise.slang", "struct Noise");
    try has(&h, "example.top", "Acme/Noise/blur.slang", "// blur");
    try has(&h, "example.top", "Example/Top.slang", "import Acme.Noise;\n\nnamespace Example.Top");
    try has(&h, "example.top", "Example/Top/wrong.slang", "// wrong");
    try has(&h, "project", "Acme/Noise.slang", "struct Noise");
    try has(&h, "project", "project.slang", "most = 4u;");
    try has(&h, "project", "project/fx/glow.slang", "// glow");
    for ([_][2][]const u8{ .{ "example.top", "Acme/Noise/gone.slang" }, .{ "example.top", "Acme/Noise.slang-module" }, .{ "example.top", "Acme/Noise/../top/wrong.slang" }, .{ "example.top", "Wraith/gone.slang" }, .{ "example.apart", "Acme/Noise.slang" }, .{ "project", "project/gone.slang" } }) |gone|
        try testing.expectError(error.NotFound, readLibrary(plugins, h.runtime, io, a, gone[0], gone[1]));

    // What can't be shared says which, and only where it's asked for
    try h.write("noise", "noise.skry", "namespace Acme.Noise;\n[ConstantBuffer] struct Noise { at: u64 }");
    try testing.expectError(error.Failed, readLibrary(plugins, h.runtime, io, a, "example.top", "Acme/Noise.slang"));
    try testing.expectEqualStrings("Acme.Noise.Noise.at: a shader's number has to be 32 bits", rt.explanation(h.runtime, error.Failed));
    try has(&h, "example.apart", "Example/Apart.slang", "// Generated");

    try h.write("noise", "noise.skry", "namespace Acme.Noise;\nstruct Noise { at: Nope }");
    try testing.expectError(error.Failed, readLibrary(plugins, h.runtime, io, a, "example.top", "Example/Top.slang"));
    try testing.expect(std.mem.indexOf(u8, rt.explanation(h.runtime, error.Failed), "Nope") != null);
    plugins.stop();
    plugins.idle();
}
