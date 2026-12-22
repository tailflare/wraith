//! `Code.caller` and `Code.stub`: a plugin's calls to and from native code by signatures known at run time.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Locating = @import("../Locating.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Problem = @import("Names.zig").Problem;
const Things = @import("../Things.zig");
const Api = @import("shared_units");
const W = wraith.Wraith;
const Unit = lang.Unit;
const Error = error{ NotFound, Unsupported, Failed };

const Calls = @This();

const gpa = usage.heap.named("calls");

things: *Things,

/// Wraith's own, for code that sees no more.
api: *const Api,

/// What its code sees.
checked: ?PluginSkry.Checked.Seen = null,
entries: Entries = .{},

/// Once its things are gone.
pub fn deinit(c: *Calls) void {
    c.entries.deinit();
}

pub fn caller(c: *Calls, signature: W.CallSignature, why: *Problem) Error!W.Caller {
    return .from(try Caller.create(c, signature, why));
}

pub fn stub(c: *Calls, plugin: []const u8, decl: []const u8, to: To, why: *Problem) Error!W.CallStub {
    return .from(try Stub.create(c, plugin, decl, to, why));
}

/// What `Code.stub` hands its arguments to.
pub const To = @typeInfo(@TypeOf(W.Code.stub)).@"fn".param_types[3].?;

/// Where a plugin's stubs' entries are, freed once its code's gone.
const Entries = struct {
    lock: os.sync.Mutex = .{},
    stubs: dyn.Stubs = .{},

    /// Dropped stubs, kept as code can still call them.
    retired: std.DoublyLinkedList = .{},

    pub fn deinit(e: *Entries) void {
        while (e.retired.popFirst()) |n| @as(*Stub, @fieldParentPtr("retired", n)).free();
        e.stubs.deinit(gpa);
    }
};

/// The unit types are named in, held till `unref`.
const Sees = struct {
    unit: *const Unit,
    variant: usize,
    checked: ?*const PluginSkry.Checked,

    fn unref(s: Sees) void {
        if (s.checked) |c| c.unref();
    }
};

/// This plugin's own if `id` is empty, else that of one asking for something found by a plugin.
fn seen(c: *const Calls, id: []const u8, why: *Problem) Error!Sees {
    if (id.len == 0) {
        const s = c.checked orelse return .{ .unit = &c.api.unit, .variant = c.api.variant, .checked = null };
        s.checked.ref();
        return .{ .unit = s.unit, .variant = s.variant, .checked = s.checked };
    }
    const s = Locating.checkedOf(id) orelse {
        why.print("{s} isn't running, or asks for nothing a plugin finds", .{id});
        return error.NotFound;
    };
    return .{ .unit = s.unit, .variant = s.variant, .checked = s.checked };
}

/// Native code with function `decl`'s signature, handing its arguments to `to`.
const Stub = struct {
    thing: Things.Thing,
    entries: *Entries,
    sees: Sees,
    plan: dyn.Plan,
    closure: *dyn.Closure,
    to: Things.Callback(To),
    retired: std.DoublyLinkedList.Node = .{},

    fn create(c: *Calls, plugin: []const u8, decl: []const u8, to: To, why: *Problem) Error!*Stub {
        errdefer to.drop();
        const things = c.things;
        const entries = &c.entries;
        const sees = try c.seen(plugin, why);
        errdefer sees.unref();
        const u = sees.unit;
        const d = u.decl(u.find(decl) orelse {
            why.print("{s} isn't in {s}'s Skry", .{ decl, if (plugin.len > 0) plugin else "this plugin" });
            return error.NotFound;
        });
        if (d.kind != .function) {
            why.print("{s} isn't a function", .{decl});
            return error.NotFound;
        }
        const s = gpa.create(Stub) catch return error.Failed;
        errdefer gpa.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .entries = entries, .sees = sees, .plan = undefined, .closure = undefined, .to = .init(things, to) };
        errdefer s.to.forget();
        s.plan = dyn.Plan.make(gpa, u, d.kind.function.signature, sees.variant, &.{}) catch |err| return unsupported(err, decl, why);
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
        s.to.invoke(.{ args, result });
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
        s.sees.unref();
        gpa.destroy(s);
    }
};

fn release(e: *Entries, c: *dyn.Closure) void {
    e.lock.lock();
    defer e.lock.unlock();
    c.destroy(gpa, &e.stubs);
}

/// Calls native code with one signature, planned once.
const Caller = struct {
    thing: Things.Thing,
    plan: dyn.Plan,

    fn create(calls: *Calls, signature: W.CallSignature, why: *Problem) Error!*Caller {
        const things = calls.things;
        const plugin = signature.plugin.slice();
        const params = signature.params.slice();
        const sees = try calls.seen(plugin, why);
        defer sees.unref();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const u = try withPlain(a, sees.unit);
        const taken = a.alloc(Unit.Param, params.len) catch return error.Failed;
        for (params, taken) |p, *to| to.* = .{ .name = "", .type = try typeNamed(a, &u, p.slice(), why) };
        const sig: Unit.Signature = .{ .params = taken, .ret = try typeNamed(a, &u, signature.result.slice(), why), .convention = conventionOf(signature.convention) orelse return error.Unsupported };
        const c = gpa.create(Caller) catch return error.Failed;
        errdefer gpa.destroy(c);
        c.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .plan = undefined };
        c.plan = dyn.Plan.make(gpa, &u, sig, sees.variant, &.{}) catch |err| return unsupported(err, "its signature", why);
        errdefer c.plan.deinit(gpa);
        things.add(&c.thing) catch return error.Failed;
        return c;
    }

    pub fn call(c: *Caller, target: usize, args: []const *const anyopaque, result: *anyopaque) void {
        dyn.call(&c.plan, target, args, result);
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

/// `u` with every type that has no name of its own, as it only has those it uses.
fn withPlain(a: std.mem.Allocator, u: *const Unit) Error!Unit {
    var out = u.*;
    out.types = std.mem.concat(a, Unit.Type, &.{ u.types, &plain }) catch return error.Failed;
    return out;
}

const plain = blk: {
    var list: []const Unit.Type = &.{ .void, .bool, .usize, .isize, .{ .float = 32 }, .{ .float = 64 } };
    for ([_]u8{ 8, 16, 32, 64 }) |bits| list = list ++ [_]Unit.Type{ .{ .int = .{ .signed = true, .bits = bits } }, .{ .int = .{ .signed = false, .bits = bits } } };
    break :blk list[0..list.len].*;
};

/// Null for one that isn't of the enum.
fn conventionOf(c: W.CallConvention) ?Unit.Convention {
    return switch (c) {
        .c => .c,
        .system => .system,
        .stdcall => .stdcall,
        .thiscall => .thiscall,
        .fastcall => .fastcall,
        else => null,
    };
}

/// The type spelled `name` in `u`, like `i32`, `*Transform` or `Math.Vec3f`.
fn typeNamed(a: std.mem.Allocator, u: *const Unit, name: []const u8, why: *Problem) Error!Unit.TypeId {
    if (u.find(name)) |d| if (u.decl(d).type) |t| return t;
    var out: std.Io.Writer.Allocating = .init(a);
    for (0..u.types.len) |i| {
        const t: Unit.TypeId = @fromBackingInt(@intCast(i));
        out.clearRetainingCapacity();
        u.spell(&out.writer, t) catch return error.Failed;
        if (std.mem.eql(u8, out.written(), name)) return t;
    }
    why.print("{s} isn't a type here", .{name});
    return error.NotFound;
}

fn unsupported(err: dyn.Plan.Error, what: []const u8, why: *Problem) Error {
    if (err == error.OutOfMemory) return error.Failed;
    why.print("{s} has a type native code can't take or give here", .{what});
    return error.Unsupported;
}
