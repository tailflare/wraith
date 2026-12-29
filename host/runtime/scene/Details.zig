//! Every section and toggle of details added by plugins.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Details = @This();

a: Allocator,
lock: os.sync.Mutex = .{},

/// As shown.
all: std.ArrayList(*Section) = .empty,

/// As shown.
toggles: std.ArrayList(*Toggle) = .empty,

last: u64 = 0,

pub const Draw = @typeInfo(@TypeOf(W.Details.addNamed)).@"fn".param_types[3].?;

pub fn init(a: Allocator) Details {
    return .{ .a = a };
}

pub fn deinit(s: *Details) void {
    s.all.deinit(s.a);
    s.toggles.deinit(s.a);
}

/// A `Wraith.DetailsSection`.
pub const Section = struct {
    thing: Things.Thing,
    of: *Details,
    id: u64,

    /// Which details it's added to, by name, and for what component.
    where: []const u8,
    component: []const u8,
    without: []const u8,
    title: []const u8,
    order: i32,
    draws: Things.Callback(Draw),
    changes: os.atomic.Value(u32) = .init(0),

    pub fn changed(x: *Section) void {
        _ = x.changes.fetchAdd(1, .release);
    }

    pub fn drop(x: *Section) void {
        x.thing.drop();
    }

    /// Call when done with one from `those`.
    pub fn leave(x: *Section) void {
        x.draws.leave();
        x.thing.unref();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Section);
        {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            _ = x.of.all.orderedRemove(std.mem.findScalar(*Section, x.of.all.items, x).?);
        }
        x.draws.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Section);
        const a = x.of.a;
        x.free(a);
        a.destroy(x);
    }

    fn free(x: *const Section, a: Allocator) void {
        for ([_][]const u8{ x.where, x.component, x.without, x.title }) |text| a.free(text);
    }
};

/// A `Skry.Owned`.
pub const Toggle = struct {
    thing: Things.Thing,
    of: *Details,

    /// As a section's.
    where: []const u8,
    component: []const u8,
    order: i32,

    pub fn drop(x: *Toggle) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Toggle);
        {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            _ = x.of.toggles.orderedRemove(std.mem.findScalar(*Toggle, x.of.toggles.items, x).?);
        }
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Toggle);
        const a = x.of.a;
        a.free(x.where);
        a.free(x.component);
        a.destroy(x);
    }
};

pub fn addToggle(s: *Details, things: *Things, where: []const u8, component: []const u8, order: i32) error{ OutOfMemory, Closing }!*Toggle {
    const a = s.a;
    const x = try a.create(Toggle);
    errdefer a.destroy(x);
    const place = try a.dupe(u8, where);
    errdefer a.free(place);
    const name = try a.dupe(u8, component);
    errdefer a.free(name);
    // Its holder's reference, and the list's
    x.* = .{ .thing = .{ .things = things, .end = Toggle.end, .destroy = Toggle.destroy, .refs = .init(2) }, .of = s, .where = place, .component = name, .order = order };
    s.lock.lock();
    defer s.lock.unlock();
    try s.toggles.ensureUnusedCapacity(a, 1);
    try things.add(&x.thing);
    var i: usize = s.toggles.items.len;
    while (i > 0 and s.toggles.items[i - 1].order > order) i -= 1;
    s.toggles.insertAssumeCapacity(i, x);
    return x;
}

/// The components of the toggles of the one called `where`, in `a`, each once.
pub fn togglesOf(s: *Details, a: Allocator, where: []const u8) error{OutOfMemory}![]const []const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList([]const u8) = .empty;
    for (s.toggles.items) |x| {
        if (!std.mem.eql(u8, x.where, where)) continue;
        const is_in = for (out.items) |one| {
            if (std.mem.eql(u8, one, x.component)) break true;
        } else false;
        if (!is_in) try out.append(a, try a.dupe(u8, x.component));
    }
    return out.items;
}

/// `draw` is still the caller's on an error.
pub fn add(s: *Details, things: *Things, where: []const u8, component: []const u8, options: W.DetailsSectionOptions, draw: Draw) error{ OutOfMemory, Closing }!*Section {
    const a = s.a;
    const x = try a.create(Section);
    errdefer a.destroy(x);
    // Its holder's reference, and the list's
    x.* = .{ .thing = .{ .things = things, .end = Section.end, .destroy = Section.destroy, .refs = .init(2) }, .of = s, .id = undefined, .where = "", .component = "", .without = "", .title = "", .order = options.order, .draws = .init(things, draw) };
    errdefer x.draws.forget();
    errdefer x.free(a);
    x.where = try a.dupe(u8, where);
    x.component = try a.dupe(u8, component);
    x.without = try a.dupe(u8, options.without.slice());
    x.title = try a.dupe(u8, options.title.slice());
    s.lock.lock();
    defer s.lock.unlock();
    try s.all.ensureUnusedCapacity(a, 1);
    try things.add(&x.thing);
    s.last += 1;
    x.id = s.last;
    var i: usize = s.all.items.len;
    while (i > 0 and s.all.items[i - 1].order > x.order) i -= 1;
    s.all.insertAssumeCapacity(i, x);
    return x;
}

/// The sections of the one called `where`, in `a`, each to `leave`.
pub fn those(s: *Details, a: Allocator, where: []const u8) error{OutOfMemory}![]const *Section {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(*Section) = try .initCapacity(a, s.all.items.len);
    for (s.all.items) |x| if (std.mem.eql(u8, x.where, where) and x.draws.enter()) {
        x.thing.ref();
        out.appendAssumeCapacity(x);
    };
    return out.items;
}
