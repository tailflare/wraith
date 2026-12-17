//! A `Wraith.DockPanel`: a page of a `Docked`, built and drawn on its thread.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Docked = @import("Docked.zig");
const Build = @import("Panels.zig").Build;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Dock = kit.Dock;

const DockPanel = @This();

const Run = @typeInfo(@TypeOf(W.DockPanel.closing)).@"fn".param_types[1].?;
pub const Closing = Things.Callback(Run);

thing: Things.Thing,
a: std.mem.Allocator,

/// Has a reference to it.
of: *Docked,
build: Things.Callback(Build),
key: []const u8,
scope: W.Scope,
live: bool,
size: math.Size,

/// Its plugin's done with it, so its tool's thread lets it go.
over: os.atomic.Value(bool) = .init(false),
open: os.atomic.Value(bool),
seen: os.atomic.Value(bool) = .init(false),
used: os.atomic.Value(bool) = .init(false),

/// Under its tool's lock, for its page.
count: ?u64 = null,
unsaved: bool = false,

/// Null once it's released, which happens under its tool's lock.
view: ?*kit.Panel,

// Its tool's thread's

page: Dock.Page,
title: []const u8,
closes: ?*Closing = null,
seeing: bool = false,

/// Its tool has placed it.
placed: bool = false,
next: ?*DockPanel = null,

/// Null with `build` dropped if it can't be.
pub fn create(x: *Docked, options: W.DockPanelOptions, build: Build) ?*DockPanel {
    return tryCreate(x, options, build) catch |err| {
        if (err != error.Closing) log.warn("can't add a panel to {s}'s tool: {t}", .{ x.thing.things.id, err });
        return null;
    };
}

const log = std.log.scoped(.tools);

fn tryCreate(x: *Docked, options: W.DockPanelOptions, build: Build) !*DockPanel {
    const things = x.thing.things;
    const a = x.a;
    const p = make: {
        errdefer build.drop();
        const p = try a.create(DockPanel);
        errdefer a.destroy(p);
        const key = try a.dupe(u8, options.key.slice());
        errdefer a.free(key);
        const title = try a.dupe(u8, options.title.slice());
        errdefer a.free(title);
        const view = try kit.Panel.create(.{ .a = a, .build = .init(p, describe), .wake = .{ .ctx = p, .func = woken }, .look = .small, .docked = true });
        // Its holder's, and its tool's
        p.* = .{
            .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) },
            .a = a,
            .of = x,
            .build = undefined,
            .key = key,
            // Documents are unlimited, and each one's timing record lasts forever
            .scope = things.api.scope(if (options.document) options.key else options.title),
            .live = options.live,
            .size = options.size,
            .open = .init(options.document),
            .view = view,
            .title = title,
            .page = .{
                .id = key,
                .title = title,
                .draw = .{ .ctx = p, .func = draw },
                .tools = .{ .ctx = p, .func = corner },
                .commands = .{ .ctx = p, .func = commands },
                .icon = if (kit.icon.find(options.icon.slice())) |one| one else null,
                .document = if (options.document) .{ .ctx = p, .closed = closed } else null,
            },
        };
        break :make p;
    };
    p.build = .init(things, build);
    things.begin();
    x.thing.ref();
    things.add(&p.thing) catch |err| {
        p.build.end();
        p.letGo();
        p.thing.unref();
        return err;
    };
    if (x.keep(p)) |_| {} else |err| {
        p.letGo();
        p.drop();
        return err;
    }
    if (options.document) p.focus();
    return p;
}

pub fn ofPage(page: *Dock.Page) *DockPanel {
    return @alignCast(@fieldParentPtr("page", page));
}

fn from(ctx: *anyopaque) *DockPanel {
    return @ptrCast(@alignCast(ctx));
}

fn ofThing(t: *Things.Thing) *DockPanel {
    return @alignCast(@fieldParentPtr("thing", t));
}

/// It's looked at each frame anyway.
pub fn woken(_: *anyopaque) void {}

fn end(t: *Things.Thing) void {
    const p = ofThing(t);
    p.over.store(true, .release);
    p.open.store(false, .release);
    p.build.end();
}

fn destroy(t: *Things.Thing) void {
    const p = ofThing(t);
    p.a.free(p.key);
    p.a.free(p.title);
    p.of.thing.unref();
    p.a.destroy(p);
}

/// The tool no longer uses it. Frees everything from its plugin.
pub fn letGo(p: *DockPanel) void {
    p.over.store(true, .release);
    p.open.store(false, .release);
    const view = view: {
        p.of.lock.lock();
        defer p.of.lock.unlock();
        defer p.view = null;
        break :view p.view.?;
    };
    view.destroy();
    p.build.end();
    if (p.closes) |one| letGoOf(p.a, one);
    p.closes = null;
    const things = p.thing.things;
    p.thing.unref();
    things.finish();
}

pub fn letGoOf(a: std.mem.Allocator, one: *Closing) void {
    one.end();
    a.destroy(one);
}

// `Wraith.DockPanel`

pub fn drop(p: *DockPanel) void {
    p.thing.drop();
}

pub fn changed(p: *DockPanel) void {
    p.of.lock.lock();
    defer p.of.lock.unlock();
    if (p.view) |v| v.changed();
}

pub fn setTitle(p: *DockPanel, title: skry.String) void {
    const copy = p.a.dupe(u8, title.slice()) catch return;
    p.thing.ref();
    if (p.of.ask(.{ .title = .{ .panel = p, .title = copy } })) return;
    p.a.free(copy);
    p.thing.unref();
}

pub fn isOpen(p: *DockPanel) bool {
    return p.open.load(.acquire);
}

pub fn setOpen(p: *DockPanel, open: bool) void {
    p.thing.ref();
    if (!p.of.ask(.{ .open = .{ .panel = p, .open = open } })) return p.thing.unref();
    p.open.store(open, .release);
}

pub fn focus(p: *DockPanel) void {
    p.thing.ref();
    if (!p.of.ask(.{ .focus = p })) return p.thing.unref();
    p.open.store(true, .release);
}

pub fn isUsed(p: *DockPanel) bool {
    return p.used.load(.acquire);
}

pub fn isSeen(p: *DockPanel) bool {
    return p.seen.load(.acquire);
}

pub fn setCount(p: *DockPanel, count: skry.Opt(u64)) void {
    p.of.lock.lock();
    defer p.of.lock.unlock();
    p.count = count.get();
}

pub fn setUnsaved(p: *DockPanel, unsaved: bool) void {
    p.of.lock.lock();
    defer p.of.lock.unlock();
    p.unsaved = unsaved;
}

pub fn closing(p: *DockPanel, run: Run) void {
    const one = p.a.create(Closing) catch return run.drop();
    one.* = .init(p.thing.things, run);
    p.thing.ref();
    if (p.of.ask(.{ .closing = .{ .panel = p, .run = one } })) return;
    letGoOf(p.a, one);
    p.thing.unref();
}

// Its tool's thread

/// Updates its page's title and icon. Call with its tool's lock held.
pub fn tell(p: *DockPanel) void {
    p.page.count = if (p.count) |n| std.math.lossyCast(usize, n) else null;
    p.page.unsaved = p.unsaved;
}

pub const Taken = union(enum) { title: []const u8, closing: *Closing };

/// With the reference it was asked with.
pub fn take(p: *DockPanel, what: Taken) void {
    defer p.thing.unref();
    switch (what) {
        .title => |t| {
            p.a.free(p.title);
            p.title = t;
            p.page.title = t;
        },
        .closing => |one| {
            if (p.closes) |old| letGoOf(p.a, old);
            p.closes = one;
            if (p.view != null) return;
            // It was released
            letGoOf(p.a, one);
            p.closes = null;
        },
    }
}

/// Records how it was shown in the last frame.
pub fn drew(p: *DockPanel, d: *const Dock) void {
    p.seen.store(p.seeing, .release);
    p.used.store(p.seeing and d.used == &p.page, .release);
    p.seeing = false;
    if (!p.over.load(.acquire)) p.open.store(d.find(&p.page) != null, .release);
}

/// Its tool's hidden.
pub fn hid(p: *DockPanel) void {
    p.seen.store(false, .release);
    p.used.store(false, .release);
}

/// While it's entered.
fn describe(p: *DockPanel, ui: Ui.View) void {
    p.build.func.call(.{ui});
}

/// Nothing of its plugin's is called once it's false. `leave` after true.
fn enter(p: *DockPanel) ?W.Entered {
    if (p.over.load(.acquire) or !p.build.enter()) return null;
    return p.scope.enter();
}

fn leave(p: *DockPanel, in: W.Entered) void {
    p.scope.leave(in);
    p.build.leave();
}

fn draw(ctx: *anyopaque, w: *kit.Widgets, r: kit.paint.Rect, _: bool) void {
    const p = from(ctx);
    p.seeing = true;
    const in = p.enter() orelse return;
    defer p.leave(in);
    const v = p.view.?;
    if (p.live) v.changed();
    v.run();
    if (!p.over.load(.acquire)) v.show(w, r);
}

fn corner(ctx: *anyopaque, t: *kit.Tools) void {
    const p = from(ctx);
    const in = p.enter() orelse return;
    defer p.leave(in);
    p.view.?.corner(t);
}

fn commands(ctx: *anyopaque, m: *kit.Menu) void {
    const p = from(ctx);
    const in = p.enter() orelse return;
    defer p.leave(in);
    p.view.?.commands(m);
}

fn closed(ctx: *anyopaque, page: *Dock.Page) void {
    const p = from(ctx);
    const one = p.closes orelse return p.of.hide(page);
    if (p.over.load(.acquire) or !one.enter()) return;
    defer one.leave();
    one.func.call(.{});
}
