//! Plugin code attached to a tweak, by id. Works before the tweak's file is read. Runs in the plugin's task.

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

/// For a tweak by its id.
pub const Any = W.TweakCode(skry.ConstSlice(W.SettingInfo));

/// For one of the plugin's structs, whatever its type, as every one has the same table.
pub const Typed = W.TweakCode(Skry.AnyValue);

thing: Things.Thing,
tweaks: *Tweaks,
id: []const u8,
code: Things.Callback(Code),

// Under the tweaks' lock

/// It has started, and not stopped yet.
told: bool = false,

/// Set when its owner is ending, and waiting for it to stop.
leaving: ?*Bell = null,

pub const Code = union(enum) {
    any: Any,
    typed: struct { code: Typed, handle: *PluginTweaks.Handle },

    pub fn call(x: Code, args: struct { *Call }) void {
        const c = args[0];
        x.tell(c) catch |err| {
            const why = rt.explanation(c.of.thing.things.tasks.runtime, err);
            c.why = c.arena.allocator().dupe(u8, if (why.len > 0) why else @errorName(err)) catch "out of memory";
        };
    }

    fn tell(x: Code, c: *Call) !void {
        const a = c.arena.allocator();
        switch (x) {
            .any => |code| {
                const values: skry.ConstSlice(W.SettingInfo) = if (c.what == .stop) .empty else .from(try c.of.tweaks.valuesOf(a, c.of.id));
                try pass(code, c.what, &values);
            },
            .typed => |t| try pass(t.code, c.what, if (c.what == .stop) undefined else try t.handle.values(a)),
        }
    }

    fn pass(code: anytype, what: Call.What, values: anytype) W.TweakError.Error!void {
        const table = code.table.?;
        switch (what) {
            .start => try table.start(code.self, values).check(),
            .changed => try table.changed(code.self, values).check(),
            .stop => table.stop(code.self),
        }
    }
};

pub fn create(things: *Things, tweaks: *Tweaks, id: []const u8, code: Code) error{ OutOfMemory, Closing }!Skry.Owned {
    const x = try gpa.create(Attachment);
    errdefer gpa.destroy(x);
    const copy = try gpa.dupe(u8, id);
    errdefer gpa.free(copy);
    // Its holder's reference, and that of the tweaks' list
    x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .tweaks = tweaks, .id = copy, .code = .init(things, code) };
    errdefer x.code.forget();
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
    x.code.end();
    t.unref();
}

fn destroy(t: *Things.Thing) void {
    const x = of(t);
    gpa.free(x.id);
    gpa.destroy(x);
}

/// It starting, stopping or hearing of a changed value.
pub const Call = struct {
    of: *Attachment,
    what: What,

    /// Rung once it's done.
    bell: *Bell,
    arena: std.heap.ArenaAllocator,
    stop: Fibers.Stop = .{},

    /// Why it couldn't.
    why: ?[]const u8 = null,
    done: atomic.Value(bool) = .init(false),

    pub const What = enum { start, changed, stop };

    /// Holds a reference to `x` until it's destroyed.
    pub fn create(x: *Attachment, what: What, bell: *Bell) error{OutOfMemory}!*Call {
        const c = try gpa.create(Call);
        x.thing.ref();
        c.* = .{ .of = x, .what = what, .bell = bell, .arena = .init(gpa) };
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
        c.of.code.call(.{c});
        c.stop.leave();
        // Whoever waits can free it once it's done
        const bell = c.bell;
        c.done.store(true, .release);
        bell.ring();
    }
};
