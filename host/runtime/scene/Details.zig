//! Every section and toggle of details added by plugins.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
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

pub const Draw = @typeInfo(@TypeOf(W.Details.addNamed)).@"fn".param_types[4].?;
pub const DrawAsset = @typeInfo(@TypeOf(W.Details.addForAssets)).@"fn".param_types[4].?;

/// What a section's for, with what draws it.
pub const What = union(enum) {
    picks: struct { component: []const u8, draw: Draw },

    /// Any, with no types.
    asset: struct { types: []const skry.String, draw: DrawAsset },

    /// If it can't be added.
    pub fn drop(w: What) void {
        switch (w) {
            inline else => |x| x.draw.drop(),
        }
    }
};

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

    /// Its text, and what's in `what`.
    arena: std.heap.ArenaAllocator,

    what: What,
    without: []const u8,
    title: []const u8,

    /// Empty for the first.
    tab: []const u8,

    order: i32,

    /// The full name of its audience's struct.
    audience: []const u8,

    draws: Things.Callback(Draws),
    changes: os.atomic.Value(u32) = .init(0),

    /// What `draws` drops.
    const Draws = struct {
        what: What,

        pub fn drop(d: Draws) void {
            d.what.drop();
        }

        pub fn call(d: Draws, args: struct { Ui.View, Of }) void {
            const ui, const of = args;
            switch (d.what) {
                .picks => |x| x.draw.call(.{ ui, of.picks }),
                .asset => |x| x.draw.call(.{ ui, of.asset }),
            }
        }
    };

    pub const Of = union(enum) { picks: []const W.Pick, asset: W.AssetPart };

    pub fn isForType(x: *const Section, kind: []const u8) bool {
        if (x.what != .asset) return false;
        const types = x.what.asset.types;
        for (types) |one| if (std.ascii.eqlIgnoreCase(one.slice(), kind)) return true;
        return types.len == 0;
    }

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
        x.arena.deinit();
        a.destroy(x);
    }
};

/// A `Skry.Owned`.
pub const Toggle = struct {
    thing: Things.Thing,
    of: *Details,

    component: []const u8,

    /// As a section's.
    audience: []const u8,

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
        a.free(x.component);
        a.free(x.audience);
        a.destroy(x);
    }
};

pub fn addToggle(s: *Details, things: *Things, audience: []const u8, component: []const u8, order: i32) error{ OutOfMemory, Closing }!*Toggle {
    const a = s.a;
    const x = try a.create(Toggle);
    errdefer a.destroy(x);
    const name = try a.dupe(u8, component);
    errdefer a.free(name);
    const who = try a.dupe(u8, audience);
    errdefer a.free(who);
    // Its holder's reference, and the list's
    x.* = .{ .thing = .{ .things = things, .end = Toggle.end, .destroy = Toggle.destroy, .refs = .init(2) }, .of = s, .component = name, .audience = who, .order = order };
    s.lock.lock();
    defer s.lock.unlock();
    try s.toggles.ensureUnusedCapacity(a, 1);
    try things.add(&x.thing);
    var i: usize = s.toggles.items.len;
    while (i > 0 and s.toggles.items[i - 1].order > order) i -= 1;
    s.toggles.insertAssumeCapacity(i, x);
    return x;
}

/// The components of the toggles for `audiences`, in `a`, each once.
pub fn togglesFor(s: *Details, a: Allocator, audiences: []const []const u8) error{OutOfMemory}![]const []const u8 {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList([]const u8) = .empty;
    for (s.toggles.items) |x| {
        if (!isIn(audiences, x.audience)) continue;
        if (!isIn(out.items, x.component)) try out.append(a, try a.dupe(u8, x.component));
    }
    return out.items;
}

pub fn isIn(all: []const []const u8, name: []const u8) bool {
    for (all) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// `what` is still the caller's on an error. Its text is copied.
pub fn add(s: *Details, things: *Things, audience: []const u8, what: What, options: W.DetailsOptions) error{ OutOfMemory, Closing }!*Section {
    const a = s.a;
    const x = try a.create(Section);
    errdefer a.destroy(x);
    // Its holder's reference, and the list's
    x.* = .{ .thing = .{ .things = things, .end = Section.end, .destroy = Section.destroy, .refs = .init(2) }, .of = s, .id = undefined, .arena = .init(a), .what = what, .without = undefined, .title = undefined, .tab = undefined, .order = options.order, .audience = undefined, .draws = .init(things, .{ .what = what }) };
    errdefer x.draws.forget();
    errdefer x.arena.deinit();
    const text = x.arena.allocator();
    x.without = try text.dupe(u8, options.without.slice());
    x.title = try text.dupe(u8, options.title.slice());
    x.tab = try text.dupe(u8, options.tab.slice());
    x.audience = try text.dupe(u8, audience);
    switch (x.what) {
        .picks => |*of| of.component = try text.dupe(u8, of.component),
        .asset => |*of| {
            const types = try text.alloc(skry.String, of.types.len);
            for (types, of.types) |*to, one| to.* = .from(try text.dupe(u8, one.slice()));
            of.types = types;
        },
    }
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

/// All of them, in `a`, each to `leave`.
pub fn those(s: *Details, a: Allocator) error{OutOfMemory}![]const *Section {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(*Section) = try .initCapacity(a, s.all.items.len);
    for (s.all.items) |x| if (x.draws.enter()) {
        x.thing.ref();
        out.appendAssumeCapacity(x);
    };
    return out.items;
}
