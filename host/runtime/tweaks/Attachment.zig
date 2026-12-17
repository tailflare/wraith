//! Plugin code attached to a tweak or action, by id. Works before the tweak's file is read. Runs in the plugin's task.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Fibers = @import("host_fibers").Fibers;
const Bell = @import("../Bell.zig");
const PluginTweaks = @import("PluginTweaks.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Tweaks = @import("Tweaks.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const atomic = os.atomic;

const Attachment = @This();

const gpa = usage.heap.named("tweaks");

/// `fn(on: bool, values: []const SettingInfo) TweakError!void`, as the API hands it over.
pub const Any = @typeInfo(@TypeOf(W.Tweaks.attach)).@"fn".param_types[2].?;

thing: Things.Thing,
tweaks: *Tweaks,
id: []const u8,
heard: Things.Callback(Heard),

// Under the tweaks' lock

/// It was told its tweak is on, and not yet that it's off.
told: bool = false,

/// Set when its owner is ending, and waiting for it to be told the tweak is off.
leaving: ?*Bell = null,

pub const Heard = union(enum) {
    any: Any,
    typed: struct { function: PluginTweaks.Function, handle: *PluginTweaks.Handle },

    pub fn call(h: Heard, args: struct { *Call }) void {
        const c = args[0];
        h.tell(c) catch |err| {
            const why = rt.explanation(c.of.thing.things.tasks.runtime, err);
            c.why = c.arena.allocator().dupe(u8, if (why.len > 0) why else @errorName(err)) catch "out of memory";
        };
    }

    fn tell(h: Heard, c: *Call) !void {
        switch (h) {
            .any => |f| try f.call(.{ c.on, skry.ConstSlice(W.SettingInfo).from(try c.of.tweaks.valuesOf(c.arena.allocator(), c.of.id)) }).check(),
            .typed => |x| try x.handle.call(x.function, c),
        }
    }

    pub fn drop(h: Heard) void {
        switch (h) {
            .any => |f| f.drop(),
            .typed => |x| x.function.drop(),
        }
    }
};

/// Owns `heard` once made.
pub fn create(things: *Things, tweaks: *Tweaks, id: []const u8, heard: Heard) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try gpa.create(Attachment);
    errdefer gpa.destroy(x);
    const copy = try gpa.dupe(u8, id);
    errdefer gpa.free(copy);
    // Its holder's reference, and that of the tweaks' list
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .tweaks = tweaks, .id = copy, .heard = .init(things, heard) };
    errdefer x.heard.forget();
    try tweaks.addAttachment(x);
    return .from(x);
}

pub fn drop(x: *Attachment) void {
    x.thing.drop();
}

fn of(t: *Things.Thing) *Attachment {
    return @alignCast(@fieldParentPtr("thing", t));
}

fn end(t: *Things.Thing) void {
    const x = of(t);
    x.tweaks.removeAttachment(x);
    x.heard.end();
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const x = of(t);
    gpa.free(x.id);
    gpa.destroy(x);
}

/// It being told its tweak's on or off, or run.
pub const Call = struct {
    of: *Attachment,
    on: bool,

    /// Rung once it's done.
    bell: *Bell,
    arena: std.heap.ArenaAllocator,
    stop: Fibers.Stop = .{},

    /// Why it couldn't.
    why: ?[]const u8 = null,
    done: atomic.Value(bool) = .init(false),

    /// Holds a reference to `x` until it's destroyed.
    pub fn create(x: *Attachment, on: bool, bell: *Bell) error{OutOfMemory}!*Call {
        const c = try gpa.create(Call);
        x.thing.ref();
        c.* = .{ .of = x, .on = on, .bell = bell, .arena = .init(gpa) };
        return c;
    }

    /// Once it's done, or if it never began.
    pub fn destroy(c: *Call) void {
        c.arena.deinit();
        c.of.thing.unref();
        gpa.destroy(c);
    }

    pub fn run(c: *Call) void {
        c.stop.enter(c.bell.fibers);
        c.of.heard.call(.{c});
        c.stop.leave();
        // Whoever waits can free it once it's done
        const bell = c.bell;
        c.done.store(true, .release);
        bell.ring();
    }
};
