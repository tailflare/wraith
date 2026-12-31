//! Everything the selected entities have in common, by component, shown by their drawers, and a button to add one.

const std = @import("std");
const wraith = @import("wraith");
const Entities = @import("Entities.zig");
const NewComponent = @import("NewComponent.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Components = @This();

entities: *Entities,
new: *NewComponent,

/// Shows the hidden ones too.
all: bool = false,

/// Changes with everything `build` uses except the values, which update by themselves.
pub fn fingerprint(p: *const Components) u64 {
    const e = p.entities;
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&h, .{ p.all, p.new.any(), e.components.len });
    h.update(std.mem.sliceAsBytes(e.picks.items));
    if (e.of(e.picked)) |one| {
        h.update(one.name.slice());
        h.update(one.plugin.slice());
    }
    h.update(e.problem.get());
    for (e.components) |*x| {
        h.update(x.name.slice());
        std.hash.autoHash(&h, .{ x.applied, x.canSet, x.held.get(), e.missing(x) != null, e.isHidden(x.name.slice()) });
    }
    return h.final();
}

/// Buttons to show the hidden ones and to add one.
pub fn buttons(p: *Components, ui: Ui.View) void {
    const e = p.entities;
    for (e.components) |*x| if (e.isHidden(x.name.slice())) {
        ui.with(.{ .key = .from("hidden"), .icon = .from("eye"), .on = p.all, .tip = .from("Show hidden components") }).button("", .init(p, turnAll));
        break;
    };
    const any = p.new.any();
    ui.with(.{ .key = .from("add"), .icon = .from("plus"), .enabled = any, .tip = .from(if (any) "Add component" else "It has every component") }).button("", .init(p, ask));
}

/// `a` lasts until the next build.
pub fn build(p: *Components, a: std.mem.Allocator, ui: Ui.View) error{OutOfMemory}!void {
    const e = p.entities;
    if (e.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .tone = .danger }).text(e.problem.get());
    for (e.components) |*x| if (p.all or !e.isHidden(x.name.slice())) try p.component(a, ui, x);
}

fn component(p: *Components, a: std.mem.Allocator, ui: Ui.View, x: *const W.ComponentInfo) error{OutOfMemory}!void {
    const e = p.entities;
    const in = ui.with(.{ .key = x.name, .tip = x.help, .size = .small, .spacing = 6 }).section(x.label.slice());
    const one = try a.create(Component);
    const held = x.held.get();
    one.* = .{ .of = p, .name = try a.dupe(u8, x.name.slice()), .label = try a.dupe(u8, x.label.slice()), .pinned = held == .pinned };
    const is_state = x.kind == .state;
    if (is_state or held != null) {
        const tools = in.corner();
        tools.with(.{ .key = .from("space"), .grow = 1 }).text("");
        if (is_state) tools.with(.{ .tone = .quiet, .icon = .from("x"), .tip = .from("Remove. None of it has this") }).button("", .init(one, Component.remove));
        if (held != null) {
            const tip = if (one.pinned) "Pinned, so the game can't move it. Click to let it" else if (held == .onTop) "Follows the game. Pin it to keep it where it's set" else "Pin it to keep it where it's set";
            tools.with(.{ .key = .from("pin"), .tone = .quiet, .icon = .from("pin"), .on = one.pinned, .tip = .from(tip) }).button("", .init(one, Component.pin));
            tools.with(.{ .key = .from("back") }).reset("Let go, back to the game's", .init(one, Component.letGo));
        }
    }
    if (is_state and x.applied != .yes) {
        in.with(.{ .key = .from("note"), .tone = .quiet }).text(if (x.applied == .unneeded) "Not needed in this game." else "Not used by any plugin in this game.");
    } else if (e.missing(x)) |what| in.with(.{ .key = .from("note"), .tone = .warning }).text(try std.fmt.allocPrint(a, "Needs {s}, which is missing.", .{what}));
    const drivers = x.drivers.slice();
    if (drivers.len > 0) {
        var who: std.ArrayList(u8) = .empty;
        for (drivers, 0..) |d, i| try who.print(a, "{s}{s}", .{ if (i > 0) ", " else "", d.title.slice() });
        in.with(.{ .key = .from("drivers"), .tone = .quiet }).text(try std.fmt.allocPrint(a, "Also changed by {s}", .{who.items}));
    }
    e.api.showNamed(in, e.picks.items, x.name.slice(), .init(one, Component.changed));
}

const Component = struct {
    of: *Components,
    name: []const u8,
    label: []const u8,
    pinned: bool = false,

    fn remove(x: *Component) void {
        x.of.entities.remove(x.name, x.label);
    }

    fn pin(x: *Component) void {
        x.of.entities.pin(x.name, !x.pinned);
    }

    fn letGo(x: *Component) void {
        x.of.entities.letGoOf(x.name, x.label);
    }

    fn changed(x: *Component, _: []const u8, problem: []const u8) void {
        const e = x.of.entities;
        if (problem.len > 0) e.failed(problem) else e.problem.clear();
    }
};

fn turnAll(p: *Components) void {
    p.all = !p.all;
}

fn ask(p: *Components) void {
    p.new.ask();
}
