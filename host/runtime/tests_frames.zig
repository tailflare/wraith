//! Checks that nothing allocates once warm, with the bar, a window and each workbench panel open in turn.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const devices = @import("lib_devices");
const kit = @import("lib_ui");
const fakes = @import("test_plugins");
const History = @import("history/History.zig");
const Scene = @import("scene/Scene.zig");
const Usage = @import("Usage.zig");
const Docked = @import("ui/Docked.zig");
const Things = @import("Things.zig");
const Harness = @import("tests_plugins.zig").Harness;

const testing = std.testing;
const io = testing.io;

const Game = struct {
    h: *Harness,
    chain: devices.d3d11.SwapChain,

    fn run(g: Game, frames: usize) void {
        const router = g.h.display.input.router();
        for (0..frames) |i| {
            const at: i32 = 100 + @as(i32, @intCast(i % 7)) * 40;
            _ = router.cursor(.{}, .{ .x = at, .y = 12 }, .{ .x = at, .y = 12 });
            g.chain.present();
            g.h.plugins.step();
            os.thread.sleepMs(10);
        }
    }

    /// How often something may still grow in 300 frames, like the frame time history.
    const grows = 3;

    /// How many places allocated more than that in `frames`.
    fn allocates(g: Game, frames: usize) !usize {
        usage.traces.follow({}, struct {
            fn any(_: void, _: *const usage.heap.Record) bool {
                return true;
            }
        }.any);
        defer usage.traces.stop();
        g.run(frames);
        var found: std.ArrayList(usage.traces.Trace) = .empty;
        defer found.deinit(testing.allocator);
        try usage.traces.copy(testing.allocator, &found);
        var bad: usize = 0;
        for (found.items) |*t| {
            if (t.allocs <= grows) break;
            bad += 1;
            std.debug.print("{s} {s}: {d} allocations in {d} frames, from\n", .{ t.heap.owner, t.heap.name, t.allocs, frames });
            for (t.callers()) |address| {
                const name = try os.symbols.describe(testing.allocator, address -| 1) orelse continue;
                defer testing.allocator.free(name);
                std.debug.print("  {s}\n", .{name});
            }
        }
        return bad;
    }
};

/// What shows some of the workbench's panels, by their titles.
const Seen = struct {
    panels: []const []const u8,
    by: union(enum) {
        nothing,
        mode: u32,

        /// The one with this key.
        panel: []const u8,

        /// A command of the title bar's.
        command: []const u8,

        /// One of where documents go, while there are none.
        empty: []const u8,
    } = .nothing,
};

/// The tool the workbench has.
fn workbench(h: *Harness) !*Docked {
    const things = &h.plugins.named("wraith.workbench").?.plugin.?.lifetime.things;
    things.lock.lock();
    defer things.lock.unlock();
    var it = things.all.first;
    while (it) |node| : (it = node.next) {
        const t: *Things.Thing = @alignCast(@fieldParentPtr("node", node));
        if (t.end == Docked.ends) return @alignCast(@fieldParentPtr("thing", t));
    }
    return error.NoTool;
}

fn show(x: *Docked, by: @FieldType(Seen, "by")) !void {
    switch (by) {
        .nothing => {},
        .mode => |to| x.setMode(to),
        .panel => |key| (found: {
            x.lock.lock();
            defer x.lock.unlock();
            for (x.holds.items) |p| if (std.mem.eql(u8, p.key, key)) break :found p;
            return error.NoPanel;
        }).focus(),
        .command => |label| try run(x.strips.get(.bar).?.view, label),
        .empty => |label| try run(x.modes.items[0].empty.?.view, label),
    }
}

/// As if it was clicked in its menu.
fn run(p: *kit.Panel, label: []const u8) !void {
    p.lock.lock();
    defer p.lock.unlock();
    _ = p.say(commandOf(&p.tree.?.root, label) orelse return error.NoCommand, .clicked, false);
}

fn commandOf(n: anytype, label: []const u8) ?u64 {
    var it = n.first;
    while (it) |one| : (it = one.next) {
        if (one.what == .command and std.mem.eql(u8, one.what.command.label, label)) return one.id;
        if (commandOf(one, label)) |id| return id;
    }
    return null;
}

/// How often the workbench's drawn a panel.
fn drawings(title: []const u8) u64 {
    return (usage.timing.find("wraith.workbench", .scope, title) catch unreachable).get().calls;
}

test "nothing allocates once it's warm" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    var figures: Usage = .{ .runtime = h.runtime, .fibers = &h.fibers };
    defer figures.deinit();
    const plugins = &h.plugins;
    plugins.host.usage = .from(&figures);

    const chain: devices.d3d11.SwapChain = try .create();
    defer chain.destroy();
    try testing.expect(chain.resize(1280, 720));
    try h.display.graphics.start(false, null);
    const folder = try h.folder("spots", "example.spots", "title: \"Spots\", scripts: { \"main.lua\" }", null);
    try h.write("spots", "spots.skry",
        \\namespace Example;
        \\use Wraith;
        \\[Component(state)] struct Spot { at: Math.Vec3, turn: Math.Quat, all: Math.Mat4, who: EntityId, level: i32, near: ?Math.Vec3 }
    );
    try h.write("spots", "main.lua", "spots = wraith:scene():components(Example.Spot)");
    try plugins.read(io, folder, .{});
    for ([_][2][]const u8{ .{ "lua", fakes.lua }, .{ "shell", fakes.shell }, .{ "workbench", fakes.workbench } }) |p| try plugins.read(io, try h.shipped(p[0], p[1]), .{ .source = .builtin });
    try h.player.project.write("addresses.wraith",
        \\{"entries": [
        \\    {"id": 1, "group": true, "label": "Player", "name": "player"},
        \\    {"id": 2, "depth": 1, "name": "hp", "location": "kernel32.dll+0x10"},
        \\    {"id": 3, "depth": 1, "location": "player.hp", "kind": "text"},
        \\    {"id": 4, "location": "[0x10]"}
        \\]}
    );
    try h.player.project.write("cheats.wrs", "use Wraith;\n[Tweak] namespace Fast { static most: i32 = 5; }\n");
    try h.display.overlay.start(plugins.host);
    defer h.display.overlay.stop();
    try plugins.start();
    plugins.idle();
    defer {
        plugins.stop();
        plugins.idle();
    }
    var game: Game = .{ .h = &h, .chain = chain };
    game.run(5);

    // The game has some of every look there is, for the Inspector
    var by: History.Pending = .{ .a = h.history.a };
    defer by.deinit();
    try h.scene.edit(Scene.game, "Example.Spot", "level", .of(.{ .number = 3 }), &by);

    // The bar, with the workbench
    const overlay = &h.display.overlay;
    overlay.toggleBar();
    game.run(5);
    const tile = for (overlay.bar.tiles.items) |t| {
        if (std.mem.eql(u8, t.tile.label.slice(), "Workbench")) break t.id;
    } else return error.NoTile;
    overlay.bar.press(tile);
    const tool = usage.timing.find("wraith.workbench", .tool, "Workbench") catch unreachable;
    for (0..300) |_| {
        if (tool.get().calls > 5) break;
        game.run(1);
    } else return error.NeverOpened;

    const bench = try workbench(&h);
    const drawn = tool.get().calls;
    for ([_]Seen{
        // The workspace, as it opens
        .{ .panels = &.{ "Project", "Addresses", "Inspector" } },
        .{ .panels = &.{"Search"}, .by = .{ .panel = "search" } },
        .{ .panels = &.{"Declarations"}, .by = .{ .panel = "declarations" } },
        .{ .panels = &.{"Console"}, .by = .{ .panel = "console" } },
        .{ .panels = &.{"Sessions"}, .by = .{ .panel = "sessions" } },
        .{ .panels = &.{"Log"}, .by = .{ .panel = "log" } },
        .{ .panels = &.{"Breakpoints"}, .by = .{ .panel = "breakpoints" } },
        .{ .panels = &.{"Watches"}, .by = .{ .panel = "watches" } },
        .{ .panels = &.{"Stopped"}, .by = .{ .panel = "stopped" } },
        .{ .panels = &.{"Registers"}, .by = .{ .panel = "registers" } },
        .{ .panels = &.{"Inspector"}, .by = .{ .panel = "inspector" } },
        // Documents
        .{ .panels = &.{"Editor"}, .by = .{ .empty = "cheats.wrs" } },
        .{ .panels = &.{ "Hex", "Inspector" }, .by = .{ .command = "New hex view" } },
        .{ .panels = &.{ "Disassembly", "Inspector" }, .by = .{ .command = "New disassembly" } },
        // Explore
        .{ .panels = &.{ "Scene", "Inspector" }, .by = .{ .mode = 1 } },
        .{ .panels = &.{ "Assets", "Inspector" }, .by = .{ .panel = "assets" } },
        // Diagnostics
        .{ .panels = &.{ "Frames", "Timings", "Files" }, .by = .{ .mode = 2 } },
        .{ .panels = &.{"Memory"}, .by = .{ .panel = "memory" } },
        .{ .panels = &.{"Threads"}, .by = .{ .panel = "threads" } },
        .{ .panels = &.{"Input"}, .by = .{ .panel = "input" } },
        .{ .panels = &.{"Modules"}, .by = .{ .panel = "modules" } },
        .{ .panels = &.{"Claims"}, .by = .{ .panel = "claims" } },
        .{ .panels = &.{"Phases"}, .by = .{ .panel = "phases" } },
        .{ .panels = &.{"Environment"}, .by = .{ .panel = "environment" } },
        .{ .panels = &.{"Game"}, .by = .{ .panel = "game" } },
        // Going to anything, over it
        .{ .panels = &.{"Game"}, .by = .{ .command = "Search everything" } },
    }) |seen| {
        show(bench, seen.by) catch |err| {
            std.debug.print("{s} can't be shown: {t}\n", .{ seen.panels[0], err });
            return err;
        };
        // Allocations made once are done, and lists are copied a few times a second
        game.run(150);
        errdefer std.debug.print("with {s} seen\n", .{seen.panels[seen.panels.len - 1]});
        var before: [5]u64 = undefined;
        for (seen.panels, before[0..seen.panels.len]) |title, *calls| calls.* = drawings(title);
        // The second of `Answers`' two may first have a long one only now, and grows for it just once
        if (try game.allocates(300) > 0) try testing.expectEqual(0, try game.allocates(300));
        for (seen.panels, before[0..seen.panels.len]) |title, calls| if (drawings(title) == calls) {
            std.debug.print("{s} wasn't drawn\n", .{title});
            return error.NotDrawn;
        };
    }
    try testing.expect(tool.get().calls - drawn > 100);

    // When closed it has no view open, which would keep every live frame
    try show(bench, .{ .mode = 1 });
    game.run(60);
    bench.setOpen(false);
    game.run(60);
    const closed = h.scene.epoch.load(.acquire);
    game.run(60);
    {
        h.scene.views_lock.lock();
        defer h.scene.views_lock.unlock();
        for (h.scene.views.items) |x| if (x.epoch < closed) {
            std.debug.print("{s} has a view open\n", .{x.who});
            return error.ViewOpen;
        };
    }

    // Each heap gets back what it allocated
    plugins.stop();
    plugins.idle();
    var i: usize = 0;
    while (h.log.at(i)) |e| : (i += 1) try testing.expect(!std.mem.startsWith(u8, e.message, "it leaked "));
}
