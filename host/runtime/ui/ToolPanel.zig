//! A `Wraith.ToolPart`: a panel a plugin added, in one tool. Its thread's, but for what says otherwise.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Added = @import("Added.zig");
const DockPanel = @import("DockPanel.zig");
const Docked = @import("Docked.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const ToolPanel = @This();

thing: Things.Thing,
a: std.mem.Allocator,

/// Has a reference to it, and to `kind`.
of: *Docked,

kind: *Added.Kind,
panel: W.DockPanel = .none,

/// Null before it's first shown.
open: ?*Added.Open = null,

/// It couldn't be opened.
is_empty: bool = false,

/// `Added.Open.changes` when it was last built.
built: u32 = 0,

gone: os.atomic.Value(bool) = .init(false),

/// Guards the next two.
lock: os.sync.Mutex = .{},

name: []const u8,

/// What `title` last gave.
said: []const u8 = "",

/// With a reference for its tool, and one for who it's told to.
pub fn create(x: *Docked, kind: *Added.Kind) error{ OutOfMemory, Closing }!*ToolPanel {
    const a = x.a;
    const o = &kind.what.panel.options;
    const t = try a.create(ToolPanel);
    errdefer a.destroy(t);
    const name = try a.dupe(u8, o.title.slice());
    errdefer a.free(name);
    t.* = .{ .thing = .{ .things = x.thing.things, .end = end, .destroy = destroy, .refs = .init(2) }, .a = a, .of = x, .kind = kind, .name = name };
    t.panel = .from(DockPanel.create(x, .{ .key = o.key, .title = o.title, .icon = o.icon, .beside = o.beside, .size = o.size }, .init(t, build), .added) orelse return error.Closing);
    errdefer t.panel.drop();
    try x.thing.things.add(&t.thing);
    x.thing.ref();
    kind.thing.ref();
    return t;
}

fn end(_: *Things.Thing) void {}

fn destroy(x: *Things.Thing) void {
    const t = x.as(ToolPanel);
    t.a.free(t.name);
    t.a.free(t.said);
    t.kind.thing.unref();
    t.of.thing.unref();
    t.a.destroy(t);
}

/// The tool's done with it.
pub fn letGo(t: *ToolPanel) void {
    t.gone.store(true, .release);
    if (t.open) |o| o.close();
    t.open = null;
    t.panel.drop();
    t.thing.unref();
}

fn build(t: *ToolPanel, ui: Ui.View) void {
    if (t.open == null and !t.is_empty) {
        t.open = t.of.thing.things.display.added.open(t.kind, null, .{ .panel = t }) catch return ui.with(.{ .tone = .danger }).text("Out of memory to show this");
        t.is_empty = t.open == null;
    }
    const o = t.open orelse return;
    t.built = o.changes();
    if (!o.isShown()) return;
    const in = ui.with(.{ .spacing = 0 }).column();
    const tools = in.with(.{ .key = .from("tools"), .spacing = 6 }).flow();
    o.build(in.with(.{ .key = .from("view") }).column(), tools);
}

/// Each frame, before it's built.
pub fn follow(t: *ToolPanel) void {
    const o = t.open orelse return;
    if (t.panel.isSeen()) o.seen();
    if (o.takeTitle()) t.entitle(o.title);
    t.panel.setCount(o.count());
    if (t.built != o.changes()) t.panel.changed();
}

fn entitle(t: *ToolPanel, to: []const u8) void {
    t.panel.setTitle(to);
    const new = t.a.dupe(u8, to) catch return;
    t.lock.lock();
    defer t.lock.unlock();
    t.a.free(t.name);
    t.name = new;
}

// `Wraith.ToolPart`

pub fn drop(t: *ToolPanel) void {
    t.thing.drop();
}

pub fn title(t: *ToolPanel) []const u8 {
    t.lock.lock();
    defer t.lock.unlock();
    if (!std.mem.eql(u8, t.said, t.name)) {
        const copy = t.a.dupe(u8, t.name) catch return t.said;
        t.a.free(t.said);
        t.said = copy;
    }
    return t.said;
}

pub fn isGone(t: *ToolPanel) bool {
    return t.gone.load(.acquire);
}

pub fn isUsed(t: *ToolPanel) bool {
    return !t.isGone() and t.panel.isUsed();
}

pub fn focus(t: *ToolPanel) void {
    if (!t.isGone()) t.panel.focus();
}

pub fn hasDetails(t: *ToolPanel) bool {
    return if (t.open) |o| o.hasDetails() else false;
}

pub fn details(t: *ToolPanel, ui: Ui.View) void {
    if (t.open) |o| o.details(ui);
}

pub fn detailedAsset(t: *ToolPanel) ?W.AssetPart {
    return if (t.open) |o| o.detailedAsset() else null;
}
