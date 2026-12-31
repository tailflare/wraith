//! What's selected: entities and parts, in order. The scene has one.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const Scene = @import("Scene.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Selection = @This();

lock: os.sync.Mutex = .{},

/// The last is the active one.
picks: std.ArrayList(W.Pick) = .empty,

changed_times: u64 = 0,
watches: Things.Watches(Tasks.Work) = .{},

/// Once no plugin's left.
pub fn deinit(x: *Selection, a: std.mem.Allocator) void {
    x.picks.deinit(a);
    x.watches.deinit(a);
}

fn is(x: W.Pick, y: W.Pick) bool {
    return x.entity == y.entity and x.part.get() == y.part.get();
}

fn find(all_: []const W.Pick, pick: W.Pick) ?usize {
    for (all_, 0..) |p, i| if (is(p, pick)) return i;
    return null;
}

/// Returns whether it changed.
fn put(x: *Selection, a: std.mem.Allocator, picks: []const W.Pick) error{OutOfMemory}!bool {
    var to: std.ArrayList(W.Pick) = .empty;
    defer to.deinit(a);
    for (picks) |p| if (find(to.items, p) == null) try to.append(a, p);
    x.lock.lock();
    defer x.lock.unlock();
    const same = to.items.len == x.picks.items.len and for (to.items, x.picks.items) |p, q| {
        if (!is(p, q)) break false;
    } else true;
    if (!same) {
        std.mem.swap(std.ArrayList(W.Pick), &to, &x.picks);
        x.changed_times += 1;
    }
    return !same;
}

/// `Wraith.Selection` for one plugin.
pub const Given = struct {
    scene: *Scene,
    things: *Things,

    pub fn all(g: *Given) skry.ConstSlice(W.Pick) {
        const a = Answers.fresh() catch return .empty;
        return .from(g.there(a) catch return .empty);
    }

    /// The selected ones that still exist, in `a`.
    fn there(g: *Given, a: std.mem.Allocator) error{OutOfMemory}![]const W.Pick {
        const x = &g.scene.selection;
        x.lock.lock();
        defer x.lock.unlock();
        const out = try a.alloc(W.Pick, x.picks.items.len);
        var n: usize = 0;
        for (x.picks.items) |p| if (if (p.part.get()) |part| g.scene.hasPart(p.entity, part) else g.scene.has(p.entity)) {
            out[n] = p;
            n += 1;
        };
        return out[0..n];
    }

    pub fn set(g: *Given, picks: []const W.Pick) void {
        const x = &g.scene.selection;
        if (x.put(g.scene.a, picks) catch return g.say("out of memory to select", .{})) x.watches.tell({}, Things.anyWatch);
    }

    pub fn toggle(g: *Given, pick: W.Pick) void {
        const x = &g.scene.selection;
        {
            x.lock.lock();
            defer x.lock.unlock();
            if (find(x.picks.items, pick)) |i| {
                _ = x.picks.orderedRemove(i);
            } else x.picks.append(g.scene.a, pick) catch return g.say("out of memory to select", .{});
            x.changed_times += 1;
        }
        x.watches.tell({}, Things.anyWatch);
    }

    pub fn changes(g: *Given) u64 {
        const x = &g.scene.selection;
        x.lock.lock();
        defer x.lock.unlock();
        return x.changed_times;
    }

    pub fn changed(g: *Given, heard: Tasks.Work) Skry.Owned {
        return g.scene.selection.watches.add(g.scene.a, g.things, heard) catch {
            heard.drop();
            return .none;
        };
    }

    fn say(g: *Given, comptime fmt: []const u8, args: anytype) void {
        g.scene.log.print(.err, g.things.id, fmt, args);
    }
};
