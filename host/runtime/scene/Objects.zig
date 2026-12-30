//! A plugin's objects of one of the game's types, `Wraith.Objects`. Their `Maps` are what they are of components.

const std = @import("std");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const Component = @import("Component.zig");
const Mapping = @import("Mapping.zig");
const PluginScene = @import("PluginScene.zig");
const Reader = @import("Reader.zig");
const Things = @import("../Things.zig");
const typeNamed = @import("../ByType.zig").declared;
const Failure = @import("../ByType.zig").Error;
const failed = @import("../ByType.zig").failed;
const dyn = @import("skry_dyn");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Unit = lang.Unit;

const Objects = @This();

of: *PluginScene,
type: Unit.DeclId,

/// What finds one, a `Wraith.Objects`' own.
const Find = @typeInfo(@TypeOf(W.Objects(Skry.AnyValue).find)).@"fn".param_types[1].?;

pub const table: W.Objects(Skry.AnyValue).Table = .{ .find = find };
pub const none: W.Objects(Skry.AnyValue).Table = .{ .find = findNone };

pub fn make(p: *PluginScene, T: Skry.TypeId, why: *[]const u8) Failure!Objects {
    const d = try typeNamed((p.checked orelse return failed(why, "the plugin has no Skry library")).unit, T, why);
    for (p.mappings) |m| if (m.of == d) return .{ .of = p, .type = d };
    return failed(why, "nothing in it has a Maps");
}

fn find(self: ?*anyopaque, by: Find) callconv(.c) Skry.Owned {
    const o: *Objects = @ptrCast(@alignCast(self));
    return .from(Finder.create(o, by) catch |err| {
        const name = o.of.checked.?.unit.decl(o.type).name;
        if (err == error.OutOfMemory) o.of.say("out of memory to find {s}", .{name});
        if (err == error.Taken) o.of.say("{s} is already found. Each plugin can find it once", .{name});
        by.drop();
        return .none;
    });
}

fn findNone(_: ?*anyopaque, by: Find) callconv(.c) Skry.Owned {
    by.drop();
    return .none;
}

/// Finds them, until dropped.
pub const Finder = struct {
    thing: Things.Thing,
    of: *PluginScene,
    type: Unit.DeclId,
    by: Things.Callback(Each),

    fn create(o: *const Objects, by: Find) error{ OutOfMemory, Closing, Taken }!*Finder {
        const p = o.of;
        const s = p.scene;
        const f = try s.a.create(Finder);
        errdefer s.a.destroy(f);
        f.* = .{ .thing = .{ .things = p.things, .end = end, .destroy = destroy }, .of = p, .type = o.type, .by = .init(p.things, .{ .function = by }) };
        errdefer f.by.forget();
        s.lock.lock();
        defer s.lock.unlock();
        for (p.finders.items) |x| if (x.type == o.type) return error.Taken;
        try p.finders.ensureUnusedCapacity(s.a, 1);
        try p.things.add(&f.thing);
        p.finders.appendAssumeCapacity(f);
        s.moved();
        return f;
    }

    pub fn drop(f: *Finder) void {
        f.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const f = t.as(Finder);
        const p = f.of;
        {
            p.scene.lock.lock();
            defer p.scene.lock.unlock();
            _ = p.finders.orderedRemove(std.mem.findScalar(*Finder, p.finders.items, f).?);
            p.scene.moved();
        }
        f.by.end();
    }

    fn destroy(t: *Things.Thing) void {
        const f = t.as(Finder);
        f.of.scene.a.destroy(f);
    }
};

/// The one finding `p`'s objects of type `d`, with a reference.
fn finderOf(p: *PluginScene, d: Unit.DeclId) ?*Finder {
    p.scene.lock.lock();
    defer p.scene.lock.unlock();
    for (p.finders.items) |f| if (f.type == d) {
        f.thing.ref();
        return f;
    };
    return null;
}

/// All one of a plugin's types is to a component.
pub const Source = struct {
    type: Unit.DeclId,
    maps: []const Mapping,

    /// How many are in the sources before it.
    first: u32,
};

/// Those of `p`'s that map to component `to`, in `a`.
pub fn sourcesOf(a: std.mem.Allocator, p: *const PluginScene, to: Unit.DeclId) error{OutOfMemory}![]const Source {
    var out: std.ArrayList(Source) = .empty;
    var first: u32 = 0;
    for (p.mappings, 0..) |m, i| {
        if (m.to != to) continue;
        const had = for (p.mappings[0..i]) |x| {
            if (x.to == to and x.of == m.of) break true;
        } else false;
        if (had) continue;
        var maps: std.ArrayList(Mapping) = .empty;
        // Whole ones first, so its fields go on top
        for ([_]bool{ true, false }) |whole| for (p.mappings) |x| if (x.to == to and x.of == m.of and (x.path.len == 0) == whole) try maps.append(a, x);
        try out.append(a, .{ .type = m.of, .maps = maps.items, .first = first });
        first += @intCast(maps.items.len);
    }
    return out.items;
}

/// Whether anything finds the objects of any of `sources`. Under the scene's lock.
pub fn isFound(p: *const PluginScene, sources: []const Source) bool {
    for (sources) |x| for (p.finders.items) |f| if (f.type == x.type) return true;
    return false;
}

/// The words `given` takes for each entity.
pub fn wordsOf(sources: []const Source) usize {
    if (sources.len == 0) return 0;
    const last = sources[sources.len - 1];
    return (last.first + last.maps.len + 31) / 32;
}

/// Reads each of `asked` from the objects it has, on top of what's there. `given` has a bit for each that gave something.
pub fn read(h: *PluginScene.Handle, asked: *const Reader.Asked, given: ?[]u32) void {
    for (h.sources) |*x| run(h, .{ .handle = h, .source = x, .what = .{ .read = .{ .asked = asked, .given = given } } });
}

/// Writes what of `to` isn't as in `was` to the objects `entity` has. `why` says what couldn't be, in `a`.
pub fn write(h: *PluginScene.Handle, a: std.mem.Allocator, entity: W.EntityId, to: dyn.Value, was: dyn.Value, why: *[]const u8) Mapping.Error!void {
    var failure: ?Mapping.Error = null;
    for (h.sources) |*x| run(h, .{ .handle = h, .source = x, .what = .{ .write = .{ .a = a, .entity = entity, .to = to, .was = was, .why = why, .failure = &failure } } });
    if (failure) |err| return err;
}

fn run(h: *PluginScene.Handle, each: Doing) void {
    const f = finderOf(h.of, each.source.type) orelse return;
    defer f.thing.unref();
    f.by.call(.{each});
}

const Doing = struct {
    handle: *PluginScene.Handle,
    source: *const Source,
    what: union(enum) {
        read: struct { asked: *const Reader.Asked, given: ?[]u32 },
        write: Write,
    },

    const Write = struct {
        a: std.mem.Allocator,
        entity: W.EntityId,
        to: dyn.Value,
        was: dyn.Value,
        why: *[]const u8,

        /// The first.
        failure: *?Mapping.Error,

        fn fail(w: *const Write, on: *const Mapping.On, err: Mapping.Error) void {
            if (w.failure.* != null) return;
            w.failure.* = err;
            if (err == error.Failed) w.why.* = w.a.dupe(u8, on.why) catch "";
        }
    };
};

const Each = struct {
    function: Find,

    pub fn call(e: Each, args: struct { Doing }) void {
        const d = args[0];
        const p = d.handle.of;
        const room = p.scene.scratch.take() catch |err| return switch (d.what) {
            .read => p.say("out of memory to read {s}", .{d.handle.component.name}),
            .write => |w| w.failure.* = err,
        };
        defer p.scene.scratch.give(room);
        var on: Mapping.On = .{ .seen = p.checked.?, .locating = p.locating.?, .runtime = p.things.tasks.runtime, .a = room.arena.allocator(), .object = 0, .entity = undefined };
        switch (d.what) {
            .read => |r| {
                const words = wordsOf(d.handle.sources);
                for (r.asked.of, r.asked.had, 0..) |entity, *had, i| {
                    if (!r.asked.enter(i)) continue;
                    defer r.asked.leave();
                    if (!e.find(&on, entity)) continue;
                    const to = r.asked.at(i);
                    if (!had.*) @memcpy(to[0..d.handle.default.len], d.handle.default);
                    had.* = true;
                    for (d.source.maps, d.source.first..) |*m, n| {
                        if (!m.isRead()) continue;
                        const gave = m.load(&on, d.handle.at(to)) catch false;
                        if (gave) if (r.given) |all| {
                            all[i * words + n / 32] |= @as(u32, 1) << @intCast(n % 32);
                        };
                        _ = room.arena.reset(.retain_capacity);
                    }
                }
            },
            .write => |w| {
                if (!e.find(&on, w.entity)) return;
                var written: ?*const Mapping = null;
                for (d.source.maps) |*m| {
                    if (!m.isWritten()) continue;
                    if (m.store(&on, w.to, w.was)) |changed| {
                        if (changed) written = m;
                    } else |err| w.fail(&on, err);
                }
                if (written) |m| m.finish(&on) catch |err| w.fail(&on, err);
            },
        }
    }

    fn find(e: Each, on: *Mapping.On, entity: W.EntityId) bool {
        on.entity = entity;
        on.object = @intFromPtr(e.function.table.?.call(e.function.self, entity));
        return on.object != 0;
    }

    pub fn drop(e: Each) void {
        e.function.drop();
    }
};
