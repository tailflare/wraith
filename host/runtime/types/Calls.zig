//! `Types.stub` and `Types.caller`: native code made at run time from a plugin's Skry, for plugins that find their own
//! `[Locates]` attributes and can't make it themselves.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Locating = @import("../Locating.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Problem = @import("../game/Names.zig").Problem;
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Unit = lang.Unit;
const Error = W.TypeError.Error;

const gpa = usage.heap.named("calls");

/// What `Types.stub` hands its arguments to.
pub const To = @typeInfo(@TypeOf(W.Types.stub)).@"fn".param_types[3].?;

/// Where a plugin's stubs' entries are, freed once its code's gone.
pub const Entries = struct {
    lock: os.sync.Mutex = .{},
    stubs: dyn.Stubs = .{},

    /// Dropped stubs, kept as code can still call them.
    retired: std.DoublyLinkedList = .{},

    pub fn deinit(e: *Entries) void {
        while (e.retired.popFirst()) |n| @as(*Stub, @fieldParentPtr("retired", n)).free();
        e.stubs.deinit(gpa);
    }
};

/// The unit of plugin `id`, whose code has to be asking for something found by a plugin, held till `unref`.
fn checkedOf(id: []const u8, why: *Problem) Error!PluginSkry.Checked.Seen {
    return Locating.checkedOf(id) orelse {
        why.print("{s} isn't running, or asks for nothing a plugin finds", .{id});
        return error.NotFound;
    };
}

/// Native code with function `decl`'s signature, handing its arguments to `to`.
pub const Stub = struct {
    thing: Things.Thing,
    entries: *Entries,
    checked: PluginSkry.Checked.Seen,
    plan: dyn.Plan,
    closure: *dyn.Closure,
    to: Things.Callback(To),
    retired: std.DoublyLinkedList.Node = .{},

    pub fn create(things: *Things, entries: *Entries, plugin: []const u8, decl: []const u8, to: To, why: *Problem) Error!*Stub {
        errdefer to.drop();
        const seen = try checkedOf(plugin, why);
        errdefer seen.checked.unref();
        const u = seen.unit;
        const d = u.decl(u.find(decl) orelse {
            why.print("{s} has no {s}", .{ plugin, decl });
            return error.NotFound;
        });
        if (d.kind != .function) {
            why.print("{s} isn't a function", .{decl});
            return error.NotFound;
        }
        const s = gpa.create(Stub) catch return error.Failed;
        errdefer gpa.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .entries = entries, .checked = seen, .plan = undefined, .closure = undefined, .to = .init(things, to) };
        errdefer s.to.forget();
        s.plan = dyn.Plan.make(gpa, u, d.kind.function.signature, seen.variant, &.{}) catch |err| return unsupported(err, decl, why);
        errdefer s.plan.deinit(gpa);
        {
            entries.lock.lock();
            defer entries.lock.unlock();
            s.closure = dyn.Closure.make(gpa, &entries.stubs, &s.plan, handle, s) catch return error.Failed;
        }
        errdefer release(entries, s.closure);
        things.add(&s.thing) catch return error.Failed;
        return s;
    }

    pub fn address(s: *Stub) usize {
        return s.closure.code;
    }

    pub fn drop(s: *Stub) void {
        s.thing.drop();
    }

    fn handle(data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void {
        const s: *Stub = @ptrCast(@alignCast(data.?));
        if (!s.to.enter()) return @memset(@as([*]u8, @ptrCast(result))[0..s.plan.ret_size], 0);
        defer s.to.leave();
        s.to.invoke(.{ skry.ConstSlice(*anyopaque).from(args), result });
    }

    fn of(t: *Things.Thing) *Stub {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    /// Waits out running calls. Later ones do nothing.
    fn end(t: *Things.Thing) void {
        of(t).to.end();
    }

    /// Kept till its entries go, as code can still call it.
    fn destroy(t: *Things.Thing) void {
        const s = of(t);
        s.entries.lock.lock();
        defer s.entries.lock.unlock();
        s.entries.retired.append(&s.retired);
    }

    /// Once nothing can call it.
    fn free(s: *Stub) void {
        s.closure.destroy(gpa, &s.entries.stubs);
        s.plan.deinit(gpa);
        s.checked.checked.unref();
        gpa.destroy(s);
    }
};

fn release(e: *Entries, c: *dyn.Closure) void {
    e.lock.lock();
    defer e.lock.unlock();
    c.destroy(gpa, &e.stubs);
}

/// Calls native code with one signature, planned once.
pub const Caller = struct {
    thing: Things.Thing,
    plan: dyn.Plan,

    pub fn create(things: *Things, plugin: []const u8, params: []const skry.String, result: skry.String, why: *Problem) Error!*Caller {
        const seen = try checkedOf(plugin, why);
        defer seen.checked.unref();
        const u = seen.unit;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const taken = a.alloc(Unit.Param, params.len) catch return error.Failed;
        for (params, taken) |p, *to| to.* = .{ .name = "", .type = try typeNamed(a, u, plugin, p.slice(), why) };
        const sig: Unit.Signature = .{ .params = taken, .ret = try typeNamed(a, u, plugin, result.slice(), why) };
        const c = gpa.create(Caller) catch return error.Failed;
        errdefer gpa.destroy(c);
        c.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .plan = undefined };
        c.plan = dyn.Plan.make(gpa, u, sig, seen.variant, &.{}) catch |err| return unsupported(err, "its signature", why);
        errdefer c.plan.deinit(gpa);
        things.add(&c.thing) catch return error.Failed;
        return c;
    }

    pub fn call(c: *Caller, target: usize, args: skry.ConstSlice(*const anyopaque), result: *anyopaque) void {
        dyn.call(&c.plan, target, args.slice(), result);
    }

    pub fn drop(c: *Caller) void {
        c.thing.drop();
    }

    fn of(t: *Things.Thing) *Caller {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const c = of(t);
        c.plan.deinit(gpa);
        gpa.destroy(c);
    }
};

/// The type spelled `name` somewhere in `u`, like `i32` or `*Transform`, or declared as it, like `Math.Vec3`.
fn typeNamed(a: std.mem.Allocator, u: *const Unit, plugin: []const u8, name: []const u8, why: *Problem) Error!Unit.TypeId {
    if (u.find(name)) |d| if (u.decl(d).type) |t| return t;
    var out: std.Io.Writer.Allocating = .init(a);
    for (0..u.types.len) |i| {
        const t: Unit.TypeId = @fromBackingInt(@intCast(i));
        out.clearRetainingCapacity();
        u.spell(&out.writer, t) catch return error.Failed;
        if (std.mem.eql(u8, out.written(), name)) return t;
    }
    why.print("{s} isn't a type in {s}'s Skry", .{ name, plugin });
    return error.NotFound;
}

fn unsupported(err: dyn.Plan.Error, what: []const u8, why: *Problem) Error {
    if (err == error.OutOfMemory) return error.Failed;
    why.print("{s} has a type native code can't take or give here", .{what});
    return error.Unsupported;
}
