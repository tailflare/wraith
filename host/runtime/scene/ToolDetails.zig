//! A tool's `Wraith.ToolDetails`: what plugins have added, for one tool to show.

const std = @import("std");
const wraith = @import("wraith");
const Details = @import("Details.zig");
const PluginDetails = @import("PluginDetails.zig");
const PluginScene = @import("PluginScene.zig");
const Answers = @import("../game/Answers.zig");
const Relay = @import("../drawers/Relay.zig");
const Things = @import("../Things.zig");
const ToolViews = @import("../ui/ToolViews.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const ToolDetails = @This();

things: *Things,

/// Null in tests without a scene.
scene: ?*PluginScene,

/// The full names of the audiences it takes, in `arena`.
audiences: std.ArrayList([]const u8) = .empty,

arena: std.heap.ArenaAllocator,

pub fn deinit(p: *ToolDetails) void {
    p.arena.deinit();
}

pub fn takes(p: *ToolDetails, A: Skry.TypeId) void {
    const name = PluginDetails.audienceOf(p.things, A) orelse return;
    if (Details.isIn(p.audiences.items, name)) return;
    const a = p.arena.allocator();
    p.audiences.append(a, a.dupe(u8, name) catch return) catch {};
}

fn everyones(p: *ToolDetails) *Details {
    return &p.things.display.details;
}

/// What the details are for, with an asset's type.
const Subject = union(enum) {
    picks: []const W.Pick,
    asset: struct { part: W.AssetPart, type: []const u8 },

    /// Null for an asset that doesn't exist. Its type is the asset's.
    fn from(p: *ToolDetails, of: W.Detailed) ?Subject {
        switch (of.get() orelse return null) {
            .picks => |x| return .{ .picks = x.slice() },
            .asset => |part| {
                const all = p.things.api.assets().get(&[_]u32{part.asset});
                return if (all.len > 0) .{ .asset = .{ .part = part, .type = ToolViews.typeOf(all[0]) } } else null;
            },
        }
    }

    fn fits(s: Subject, p: *ToolDetails, one: *const Details.Section) bool {
        if (!Details.isIn(p.audiences.items, one.audience)) return false;
        switch (s) {
            .picks => |all| for (all) |pick| if (s.fitting(p, one, pick) != null) return true,
            .asset => |x| return one.isForType(x.type),
        }
        return false;
    }

    fn fitting(_: Subject, p: *ToolDetails, one: *const Details.Section, pick: W.Pick) ?W.Pick {
        const scene = p.scene orelse return null;
        return if (one.what == .picks) scene.scene.fitting(pick, one.what.picks.component, one.without) else null;
    }
};

pub fn changes(p: *ToolDetails, of: W.Detailed) u64 {
    var h: std.hash.Wyhash = .init(0);
    const subject = Subject.from(p, of) orelse return h.final();
    const s = p.everyones();
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |one| {
        if (!subject.fits(p, one)) continue;
        std.hash.autoHash(&h, .{ one.id, one.changes.load(.acquire) });
        switch (subject) {
            .picks => |all| for (all) |pick| if (subject.fitting(p, one, pick)) |x| std.hash.autoHash(&h, .{ @backingInt(x.entity), if (x.part.get()) |id| @backingInt(id) else 0 }),
            .asset => |x| std.hash.autoHash(&h, .{ x.part.asset, x.part.item.get() }),
        }
    }
    return h.final();
}

pub fn tabs(p: *ToolDetails, of: W.Detailed) []const skry.String {
    return p.tabsOf(of) catch &.{};
}

fn tabsOf(p: *ToolDetails, of: W.Detailed) error{OutOfMemory}![]const skry.String {
    const subject = Subject.from(p, of) orelse return &.{};
    const a = try Answers.fresh();
    const s = p.everyones();
    var out: std.ArrayList(skry.String) = .empty;
    s.lock.lock();
    defer s.lock.unlock();
    for (s.all.items) |one| {
        if (one.tab.len == 0) continue;
        const is_in = for (out.items) |t| {
            if (std.mem.eql(u8, t.slice(), one.tab)) break true;
        } else false;
        if (!is_in and subject.fits(p, one)) try out.append(a, .from(try a.dupe(u8, one.tab)));
    }
    return out.items;
}

pub fn has(p: *ToolDetails, T: Skry.TypeId) bool {
    return p.hasNamed(T.name.slice());
}

pub fn hasNamed(p: *ToolDetails, component: []const u8) bool {
    const s = p.everyones();
    s.lock.lock();
    defer s.lock.unlock();
    return for (s.all.items) |one| {
        if (one.what == .picks and std.mem.eql(u8, one.what.picks.component, component) and Details.isIn(p.audiences.items, one.audience)) break true;
    } else false;
}

pub fn show(p: *ToolDetails, ui: Ui.View, of: W.Detailed, tab: []const u8) void {
    p.describe(ui, of, tab) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
}

fn describe(p: *ToolDetails, ui: Ui.View, of: W.Detailed, tab: []const u8) error{OutOfMemory}!void {
    const subject = Subject.from(p, of) orelse return;
    const drawers = &p.things.display.drawers;
    const room = try drawers.scratch.take();
    defer drawers.scratch.give(room);
    const a = room.arena.allocator();
    // Allocate everything first, so each section is left once
    const its = try a.alloc(W.Pick, if (subject == .picks) subject.picks.len else 0);
    const says = try a.alloc(u8, 64);
    const all = try p.everyones().those(a);
    // Alone on its tab, it has no title
    var on_tab: usize = 0;
    for (all) |one| if (std.mem.eql(u8, one.tab, tab) and subject.fits(p, one)) {
        on_tab += 1;
    }
    for (all) |one| {
        defer one.leave();
        if (!std.mem.eql(u8, one.tab, tab) or !subject.fits(p, one)) continue;
        var fitting: usize = 0;
        const given: Details.Section.Of = switch (subject) {
            .asset => |x| .{ .asset = x.part },
            .picks => |picks| picks: {
                var n: usize = 0;
                for (picks) |pick| if (subject.fitting(p, one, pick)) |x| {
                    fitting += 1;
                    // Show several bones once, where the last is, as that's the active one
                    for (its[0..n], 0..) |was, i| if (std.meta.eql(was, x)) {
                        std.mem.copyForwards(W.Pick, its[i .. n - 1], its[i + 1 .. n]);
                        n -= 1;
                        break;
                    }
                    its[n] = x;
                    n += 1;
                }
                break :picks .{ .picks = its[0..n] };
            },
        };
        const is_titled = one.title.len > 0 and (on_tab > 1 or !std.mem.eql(u8, one.title, tab));
        const keyed = ui.with(.{ .key = .from(std.fmt.bufPrint(says, "{d}", .{one.id}) catch unreachable) });
        const in = if (is_titled) keyed.section(one.title) else keyed.column();
        if (given == .picks and fitting < its.len) (if (is_titled) in.corner() else in).with(.{ .tone = .quiet, .size = .small }).text(std.fmt.bufPrint(says, "{d} of {d}", .{ fitting, its.len }) catch unreachable);
        const C = struct { one: *Details.Section, ui: Ui.View, of: Details.Section.Of };
        one.thing.things.tasks.runInGame(C{ .one = one, .ui = in, .of = given }, struct {
            fn run(c: C) void {
                const things = c.one.thing.things;
                var call: Relay.Call = .init(&things.display.drawers, null, things);
                defer call.deinit();
                const view = call.view(c.ui);
                if (view.table != null) c.one.draws.invoke(.{ view, c.of });
            }
        }.run);
    }
}

pub fn toggleChanges(p: *ToolDetails) u64 {
    const scene = p.scene orelse return 0;
    const scratch = &p.things.display.drawers.scratch;
    const room = scratch.take() catch return 0;
    defer scratch.give(room);
    const a = room.arena.allocator();
    var h: std.hash.Wyhash = .init(0);
    for (p.everyones().togglesFor(a, p.audiences.items) catch return 0) |component| {
        const now = (scene.scene.toggling(a, component) catch return 0) orelse continue;
        h.update(component);
        h.update(if (now.on) "+" else "-");
        h.update(now.by);
    }
    return h.final();
}

pub fn showToggles(p: *ToolDetails, ui: Ui.View) void {
    p.toggles(ui) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
}

fn toggles(p: *ToolDetails, ui: Ui.View) error{OutOfMemory}!void {
    const scene = p.scene orelse return;
    const scratch = &p.things.display.drawers.scratch;
    const room = try scratch.take();
    defer scratch.give(room);
    const a = room.arena.allocator();
    for (try p.everyones().togglesFor(a, p.audiences.items)) |component| {
        const now = try scene.scene.toggling(a, component) orelse continue;
        const tip = if (now.by.len > 0) try std.fmt.allocPrint(a, "Turned on by {s}", .{now.by}) else now.help;
        const in = ui.with(.{ .key = .from(component), .icon = .from(now.icon), .on = now.on, .enabled = now.by.len == 0, .tip = .from(tip) });
        in.button(now.label, try Click.make(scene, component, now.label, !now.on));
        in.with(.{ .tip = .from("") }).command(now.label, &.{}, try Click.make(scene, component, now.label, !now.on));
    }
}

const Clicked = @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?;

/// Turns a toggle on or off, as the plugin whose tool shows it.
const Click = struct {
    scene: *PluginScene,
    component: []const u8,
    label: []const u8,
    on: bool,

    fn make(scene: *PluginScene, component: []const u8, label: []const u8, on: bool) error{OutOfMemory}!Clicked {
        const a = scene.things.display.details.a;
        const x = try a.create(Click);
        errdefer a.destroy(x);
        const name = try a.dupe(u8, component);
        errdefer a.free(name);
        x.* = .{ .scene = scene, .component = name, .label = try a.dupe(u8, label), .on = on };
        return .owned(x, run, drop);
    }

    fn run(x: *Click) void {
        const done = if (x.on) x.scene.addNamed(W.game_entity, x.component) else x.scene.removeNamed(W.game_entity, x.component);
        // Already logged why
        done.check() catch return;
        x.scene.history.step(x.label);
    }

    fn drop(x: *Click) void {
        const a = x.scene.things.display.details.a;
        a.free(x.component);
        a.free(x.label);
        a.destroy(x);
    }
};
