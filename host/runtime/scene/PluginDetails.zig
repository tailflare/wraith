//! Details as one plugin has them: its `Wraith.Details` for each name.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Details = @import("Details.zig");
const PluginScene = @import("PluginScene.zig");
const Relay = @import("../drawers/Relay.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginDetails = @This();

things: *Things,
scene: *PluginScene,
lock: os.sync.Mutex = .{},
all: std.ArrayList(*Named) = .empty,

pub fn deinit(p: *PluginDetails) void {
    const a = p.everyones().a;
    for (p.all.items) |x| {
        a.free(x.name);
        a.destroy(x);
    }
    p.all.deinit(a);
}

/// The same one each time.
pub fn named(p: *PluginDetails, name: []const u8) W.Details {
    return .from(p.find(name) catch {
        p.say("out of memory for details", .{});
        return .from(&nothing);
    });
}

fn find(p: *PluginDetails, name: []const u8) error{OutOfMemory}!*Named {
    const a = p.everyones().a;
    p.lock.lock();
    defer p.lock.unlock();
    for (p.all.items) |x| if (std.mem.eql(u8, x.name, name)) return x;
    const x = try a.create(Named);
    errdefer a.destroy(x);
    x.* = .{ .of = p, .name = try a.dupe(u8, name) };
    errdefer a.free(x.name);
    try p.all.append(a, x);
    return x;
}

fn everyones(p: *PluginDetails) *Details {
    return &p.things.display.details;
}

fn say(p: *PluginDetails, comptime fmt: []const u8, args: anytype) void {
    p.scene.say(fmt, args);
}

/// Returned if out of memory.
var nothing: Nothing = .{};

const Nothing = struct {
    pub fn add(_: *Nothing, _: Skry.TypeId, _: W.DetailsSectionOptions, draw: Details.Draw) W.DetailsSection {
        draw.drop();
        return .none;
    }

    pub fn addNamed(_: *Nothing, _: []const u8, _: W.DetailsSectionOptions, draw: Details.Draw) W.DetailsSection {
        draw.drop();
        return .none;
    }

    pub fn show(_: *Nothing, _: Ui.View, _: []const W.Pick) void {}

    pub fn changes(_: *Nothing, _: []const W.Pick) u64 {
        return 0;
    }
};

const Named = struct {
    of: *PluginDetails,
    name: []const u8,

    pub fn add(x: *Named, T: Skry.TypeId, options: W.DetailsSectionOptions, draw: Details.Draw) W.DetailsSection {
        const component = x.of.scene.nameOf(T) orelse {
            draw.drop();
            return .none;
        };
        return x.addNamed(component, options, draw);
    }

    pub fn addNamed(x: *Named, component: []const u8, options: W.DetailsSectionOptions, draw: Details.Draw) W.DetailsSection {
        return .from(x.of.everyones().add(x.of.things, x.name, component, options, draw) catch |err| {
            if (err == error.OutOfMemory) x.of.say("out of memory for a section of {s}", .{x.name});
            draw.drop();
            return .none;
        });
    }

    pub fn changes(x: *Named, picks: []const W.Pick) u64 {
        const s = x.of.everyones();
        var h: std.hash.Wyhash = .init(0);
        s.lock.lock();
        defer s.lock.unlock();
        for (s.all.items) |one| {
            if (!std.mem.eql(u8, one.where, x.name)) continue;
            var any = false;
            for (picks) |pick| if (x.of.scene.scene.fits(pick, one.component, one.without)) {
                any = true;
                std.hash.autoHash(&h, .{ @backingInt(pick.entity), if (pick.part.get()) |id| @backingInt(id) else 0 });
            };
            if (any) std.hash.autoHash(&h, .{ one.id, one.changes.load(.acquire) });
        }
        return h.final();
    }

    pub fn show(x: *Named, ui: Ui.View, picks: []const W.Pick) void {
        x.describe(ui, picks) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
    }

    fn describe(x: *Named, ui: Ui.View, picks: []const W.Pick) error{OutOfMemory}!void {
        const p = x.of;
        const drawers = &p.things.display.drawers;
        const room = try drawers.scratch.take();
        defer drawers.scratch.give(room);
        const a = room.arena.allocator();
        // All the memory it needs first, so each is left once
        const its = try a.alloc(W.Pick, picks.len);
        const says = try a.alloc(u8, 64);
        const all = try p.everyones().those(a, x.name);
        for (all) |one| {
            defer one.leave();
            var n: usize = 0;
            for (picks) |pick| if (p.scene.scene.fits(pick, one.component, one.without)) {
                its[n] = pick;
                n += 1;
            };
            if (n == 0) continue;
            const in = ui.with(.{ .key = .from(std.fmt.bufPrint(says, "{d}", .{one.id}) catch unreachable) }).section(one.title);
            if (n < picks.len) in.corner().with(.{ .tone = .quiet, .size = .small }).text(std.fmt.bufPrint(says, "{d} of {d}", .{ n, picks.len }) catch unreachable);
            const C = struct { one: *Details.Section, ui: Ui.View, picks: []const W.Pick };
            const theirs = one.thing.things;
            theirs.tasks.runInGame(C{ .one = one, .ui = in, .picks = its[0..n] }, struct {
                fn run(c: C) void {
                    const of = c.one.thing.things;
                    var call: Relay.Call = .init(&of.display.drawers, null, of);
                    defer call.deinit();
                    const view = call.view(c.ui);
                    if (view.table != null) c.one.draws.invoke(.{ view, c.picks });
                }
            }.run);
        }
    }
};
