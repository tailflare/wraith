//! Details as one plugin has them: its `Wraith.Details` for each name.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Details = @import("Details.zig");
const PluginScene = @import("PluginScene.zig");
const Answers = @import("../game/Answers.zig");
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

    pub fn titles(_: *Nothing, _: []const W.Pick) []const skry.String {
        return &.{};
    }

    pub fn showTitled(_: *Nothing, _: Ui.View, _: []const W.Pick, _: []const u8) void {}

    pub fn changes(_: *Nothing, _: []const W.Pick) u64 {
        return 0;
    }

    pub fn addToggle(_: *Nothing, _: Skry.TypeId, _: i32) Skry.Owned {
        return .none;
    }

    pub fn addToggleNamed(_: *Nothing, _: []const u8, _: i32) Skry.Owned {
        return .none;
    }

    pub fn showToggles(_: *Nothing, _: Ui.View) void {}

    pub fn toggleChanges(_: *Nothing) u64 {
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

    pub fn addToggle(x: *Named, T: Skry.TypeId, order: i32) Skry.Owned {
        return x.addToggleNamed(x.of.scene.nameOf(T) orelse return .none, order);
    }

    pub fn addToggleNamed(x: *Named, component: []const u8, order: i32) Skry.Owned {
        return .from(x.of.everyones().addToggle(x.of.things, x.name, component, order) catch |err| {
            if (err == error.OutOfMemory) x.of.say("out of memory for a toggle of {s}", .{x.name});
            return .none;
        });
    }

    pub fn toggleChanges(x: *Named) u64 {
        const scratch = &x.of.things.display.drawers.scratch;
        const room = scratch.take() catch return 0;
        defer scratch.give(room);
        const a = room.arena.allocator();
        var h: std.hash.Wyhash = .init(0);
        for (x.of.everyones().togglesOf(a, x.name) catch return 0) |component| {
            const now = (x.of.scene.scene.toggling(a, component) catch return 0) orelse continue;
            h.update(component);
            h.update(if (now.on) "+" else "-");
            h.update(now.by);
        }
        return h.final();
    }

    pub fn showToggles(x: *Named, ui: Ui.View) void {
        x.toggles(ui) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
    }

    fn toggles(x: *Named, ui: Ui.View) error{OutOfMemory}!void {
        const scratch = &x.of.things.display.drawers.scratch;
        const room = try scratch.take();
        defer scratch.give(room);
        const a = room.arena.allocator();
        for (try x.of.everyones().togglesOf(a, x.name)) |component| {
            const now = try x.of.scene.scene.toggling(a, component) orelse continue;
            const tip = if (now.by.len > 0) try std.fmt.allocPrint(a, "Turned on by {s}", .{now.by}) else now.help;
            const in = ui.with(.{ .key = .from(component), .icon = .from(now.icon), .on = now.on, .enabled = now.by.len == 0, .tip = .from(tip) });
            in.button(now.label, try Click.make(x.of, component, now.label, !now.on));
            in.with(.{ .tip = .from("") }).command(now.label, &.{}, try Click.make(x.of, component, now.label, !now.on));
        }
    }

    pub fn titles(x: *Named, picks: []const W.Pick) []const skry.String {
        return x.titlesOf(picks) catch &.{};
    }

    fn titlesOf(x: *Named, picks: []const W.Pick) error{OutOfMemory}![]const skry.String {
        const a = try Answers.fresh();
        const s = x.of.everyones();
        var out: std.ArrayList(skry.String) = .empty;
        s.lock.lock();
        defer s.lock.unlock();
        for (s.all.items) |one| {
            if (!std.mem.eql(u8, one.where, x.name)) continue;
            const is_in = for (out.items) |t| {
                if (std.mem.eql(u8, t.slice(), one.title)) break true;
            } else false;
            if (is_in) continue;
            for (picks) |pick| if (x.of.scene.scene.fits(pick, one.component, one.without)) {
                try out.append(a, .from(try a.dupe(u8, one.title)));
                break;
            };
        }
        return out.items;
    }

    pub fn show(x: *Named, ui: Ui.View, picks: []const W.Pick) void {
        x.build(ui, picks, null);
    }

    pub fn showTitled(x: *Named, ui: Ui.View, picks: []const W.Pick, title: []const u8) void {
        x.build(ui, picks, title);
    }

    fn build(x: *Named, ui: Ui.View, picks: []const W.Pick, title: ?[]const u8) void {
        x.describe(ui, picks, title) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
    }

    /// Those titled `title`, or all with their titles.
    fn describe(x: *Named, ui: Ui.View, picks: []const W.Pick, title: ?[]const u8) error{OutOfMemory}!void {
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
            if (title) |t| if (!std.mem.eql(u8, one.title, t)) continue;
            var n: usize = 0;
            for (picks) |pick| if (p.scene.scene.fits(pick, one.component, one.without)) {
                its[n] = pick;
                n += 1;
            };
            if (n == 0) continue;
            const keyed = ui.with(.{ .key = .from(std.fmt.bufPrint(says, "{d}", .{one.id}) catch unreachable) });
            const in = if (title == null) keyed.section(one.title) else keyed.column();
            if (n < picks.len) (if (title == null) in.corner() else in).with(.{ .tone = .quiet, .size = .small }).text(std.fmt.bufPrint(says, "{d} of {d}", .{ n, picks.len }) catch unreachable);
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

const Clicked = @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?;

/// Turns a toggle on or off, as the plugin that shows it.
const Click = struct {
    of: *PluginDetails,
    component: []const u8,
    label: []const u8,
    on: bool,

    fn make(p: *PluginDetails, component: []const u8, label: []const u8, on: bool) error{OutOfMemory}!Clicked {
        const a = p.everyones().a;
        const x = try a.create(Click);
        errdefer a.destroy(x);
        const name = try a.dupe(u8, component);
        errdefer a.free(name);
        x.* = .{ .of = p, .component = name, .label = try a.dupe(u8, label), .on = on };
        return .owned(x, run, drop);
    }

    fn run(x: *Click) void {
        const p = x.of;
        const done = if (x.on) p.scene.addNamed(W.game_entity, x.component) else p.scene.removeNamed(W.game_entity, x.component);
        // Why is already in the log
        done.check() catch return;
        p.scene.history.step(x.label);
    }

    fn drop(x: *Click) void {
        const a = x.of.everyones().a;
        a.free(x.component);
        a.free(x.label);
        a.destroy(x);
    }
};
