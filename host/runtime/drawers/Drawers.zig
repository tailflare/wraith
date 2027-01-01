//! How each type is drawn. The newest drawer wins. Tracks what drawers give other plugins' panels, for unloading.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Pool = @import("lib_memory").Pool;
const Room = @import("lib_memory").Room;
const Stored = @import("../scene/Stored.zig");
const Guest = @import("Guest.zig");
const Things = @import("../Things.zig");
const PluginDrawers = @import("PluginDrawers.zig");
const Values = @import("Values.zig");

const Drawers = @This();

a: std.mem.Allocator,

/// For the lists.
lock: os.sync.Mutex = .{},

all: std.ArrayList(*Added) = .empty,
links: std.DoublyLinkedList = .{},

/// Live `Values.Root`s. Without any, cached memory is freed.
shown: os.atomic.Value(u32) = .init(0),

/// Reused each frame.
roots: Pool(Values.Root),
builds: Pool(Values.Build),
given: Pool(PluginDrawers.Held),
held: Pool(Room),
scratch: Pool(Room),

pub fn init(a: std.mem.Allocator) Drawers {
    return .{ .a = a, .roots = .init(a), .builds = .init(a), .given = .init(a), .held = .init(a), .scratch = .init(a) };
}

pub fn deinit(d: *Drawers) void {
    inline for (.{ &d.roots, &d.builds, &d.given, &d.held, &d.scratch }) |x| x.deinit();
    d.all.deinit(d.a);
}

/// A `Values.Root` is gone.
pub fn hidden(d: *Drawers) void {
    if (d.shown.fetchSub(1, .acq_rel) == 1) inline for (.{ &d.roots, &d.builds, &d.given, &d.held, &d.scratch }) |x| x.clear();
}

/// As the plugin passes it.
pub const Given = wraith.Wraith.Drawer(wraith.Skry.AnyValue);

/// In use until its plugin drops it or unloads.
pub const Added = struct {
    thing: Things.Thing,
    of: *Drawers,
    handle: *PluginDrawers.Handle,
    uses: Things.Callback(Given),

    pub fn drop(x: *Added) void {
        x.thing.drop();
    }

    pub fn leave(x: *Added) void {
        x.uses.leave();
        x.thing.unref();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Added);
        {
            x.of.lock.lock();
            defer x.of.lock.unlock();
            if (std.mem.findScalar(*Added, x.of.all.items, x)) |i| _ = x.of.all.orderedRemove(i);
        }
        x.uses.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Added);
        x.of.a.destroy(x);
    }
};

/// On an error the caller still owns `given`.
pub fn add(d: *Drawers, h: *PluginDrawers.Handle, given: Given) error{ OutOfMemory, Closing }!*Added {
    const things = h.of.things;
    const x = try d.a.create(Added);
    errdefer d.a.destroy(x);
    // References for the holder and the list
    x.* = .{ .thing = .{ .things = things, .end = Added.end, .destroy = Added.destroy, .refs = .init(2) }, .of = d, .handle = h, .uses = .init(things, given) };
    errdefer x.uses.forget();
    d.lock.lock();
    defer d.lock.unlock();
    try d.all.ensureUnusedCapacity(d.a, 1);
    try things.addProviding(&x.thing, .{ .kind = .drawer, .name = h.name });
    d.all.appendAssumeCapacity(x);
    return x;
}

/// The newest. Call `leave` after.
pub fn find(d: *Drawers, t: Stored.Type) ?*Added {
    d.lock.lock();
    defer d.lock.unlock();
    var i = d.all.items.len;
    while (i > 0) {
        i -= 1;
        const x = d.all.items[i];
        if (!Stored.alike(x.handle.type, t) or !x.uses.enter()) continue;
        x.thing.ref();
        return x;
    }
    return null;
}

/// A plugin's object, held by another's panel.
pub const Link = struct {
    of: *Drawers,
    things: *Things,

    guest: ?*const Guest = null,

    /// The plugin isn't called after this.
    end: *const fn (l: *Link) void,

    destroy: *const fn (l: *Link) void,
    refs: os.atomic.RefCount(u32) = .init(1),
    over: bool = false,
    node: std.DoublyLinkedList.Node = .{},

    /// False if its plugin is unloading.
    pub fn start(l: *Link) bool {
        l.of.lock.lock();
        defer l.of.lock.unlock();
        if (l.things.isClosing()) return false;
        l.of.links.append(&l.node);
        return true;
    }

    /// The holder is done with it.
    pub fn drop(l: *Link) void {
        l.of.lock.lock();
        const was = l.over;
        l.over = true;
        if (!was) l.of.links.remove(&l.node);
        l.of.lock.unlock();
        if (!was) l.end(l);
        l.release();
    }

    fn release(l: *Link) void {
        if (l.refs.release()) l.destroy(l);
    }
};

/// Ends every link of `things`, as it's closing.
pub fn leave(d: *Drawers, things: *const Things) void {
    while (d.take(things, null)) |l| finish(l);
}

/// For links given to `guest`.
pub fn leaveGuest(d: *Drawers, guest: *const Guest) void {
    while (d.take(guest.thing.things, guest)) |l| finish(l);
}

fn finish(l: *Link) void {
    l.end(l);
    l.release();
}

/// Any of `things`' if `guest` is null.
fn take(d: *Drawers, things: *const Things, guest: ?*const Guest) ?*Link {
    d.lock.lock();
    defer d.lock.unlock();
    var at = d.links.first;
    while (at) |n| : (at = n.next) {
        const l: *Link = @fieldParentPtr("node", n);
        if (l.things != things or (guest != null and l.guest != guest)) continue;
        l.over = true;
        d.links.remove(n);
        l.refs.retain();
        return l;
    }
    return null;
}
