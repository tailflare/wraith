//! What plugin code calls for a `Managed` function. Converts the arguments, calls the method and converts the result.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Answers = @import("Answers.zig");
const Managed = @import("Managed.zig");
const Names = @import("Names.zig");
const PluginManaged = @import("PluginManaged.zig");
const W = wraith.Wraith;
const Unit = lang.Unit;

const StandIn = @This();

of: *PluginManaged,
name: []const u8,

/// Like `Game.Player:Heal`.
method: []const u8,
signature: Unit.Signature,
plan: dyn.Plan,
closure: *dyn.Closure,

/// Already logged why it failed, until it works again.
said: os.atomic.Value(bool) = .init(false),

/// Makes one for the function `name`. On failure, `why` has the reason. Under `p`'s lock.
pub fn create(p: *PluginManaged, name: []const u8, why: *[]const u8) error{ OutOfMemory, NotFound, Unsupported }!*StandIn {
    const a = p.game.a;
    const memory_short = why.*;
    why.* = "its Skry library has no such function";
    const checked = p.checked orelse return error.NotFound;
    const u = checked.unit;
    const x = u.decl(u.find(name) orelse return error.NotFound);
    const attribute = u.attribute(x.attributes, "Wraith.Managed") orelse return error.NotFound;
    if (x.kind != .function) return error.NotFound;
    why.* = "it isn't on this platform";
    const method = (attribute.arg(0, checked.variant) orelse return error.NotFound).string;

    why.* = "it only supports bools, numbers, enums, text and pointers, and structs and lists of them as arguments";
    const signature = x.kind.function.signature;
    const has_objects = try hasObjects(u, signature);

    why.* = memory_short;
    const s = try a.create(StandIn);
    errdefer a.destroy(s);
    s.* = .{ .of = p, .name = x.name, .method = method, .signature = signature, .plan = try .make(a, u, signature, checked.variant, &.{}), .closure = undefined };
    errdefer s.plan.deinit(a);
    s.closure = try .make(a, &p.stubs, &s.plan, call, s);
    errdefer s.closure.destroy(a, &p.stubs);
    try p.registry().addStandIn(s.closure.code, .{ .method = method, .has_objects = has_objects });
    errdefer p.registry().removeStandIn(s.closure.code);
    try p.stand_ins.put(a, s.name, s);
    return s;
}

/// Once nothing can call it.
pub fn destroy(s: *StandIn) void {
    const p = s.of;
    const a = p.game.a;
    p.registry().removeStandIn(s.closure.code);
    s.closure.destroy(a, &p.stubs);
    s.plan.deinit(a);
    a.destroy(s);
}

fn call(data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void {
    const s: *StandIn = @ptrCast(@alignCast(data));
    const out = s.value(s.signature.ret, result);
    @memset(out.ptr[0..@intCast(out.size())], 0);
    var why: Names.Problem = .init(s.of.game.a);
    defer why.deinit();
    s.answer(args, out, &why) catch |err| return s.failed(out, err, why.message());
    s.said.store(false, .monotonic);
}

fn value(s: *StandIn, t: Unit.TypeId, at: *anyopaque) dyn.Value {
    const c = s.of.checked.?;
    return .at(c.unit, c.variant, t, at);
}

fn answer(s: *StandIn, args: []const *anyopaque, out: dyn.Value, why: *Names.Problem) Managed.Error!void {
    var usual: [16]W.ManagedValue = undefined;
    const a = s.of.game.a;
    const given = if (args.len <= usual.len) usual[0..args.len] else a.alloc(W.ManagedValue, args.len) catch return error.Failed;
    defer if (args.len > usual.len) a.free(given);
    // Read before calling the method, which can use up as many answers
    const lists = Answers.fresh() catch return error.Failed;
    for (given, args, s.signature.params) |*to, arg, param| to.* = valueOf(lists, s.value(param.type, arg)) catch return error.Failed;
    return through(s.of.registry(), s.name, s.method, given, out, why);
}

/// Calls `method` for the function `name`. The result goes in zeroed `out`, and its text lasts until the task's next answer.
pub fn through(registry: *Managed, name: []const u8, method: []const u8, given: []const W.ManagedValue, out: dyn.Value, why: *Names.Problem) Managed.Error!void {
    var at: usize = 0;
    var missed: Managed.Error = error.NotRunning;
    why.set("the game's C# isn't running");
    while (registry.next(&at)) |o| {
        defer o.leave();
        const got = o.ask("invoke", .{ wraith.skry.String.from(method), wraith.skry.ConstSlice(W.ManagedValue).from(given) }, why) catch |err| {
            if (err != error.NotFound) return err;
            missed = err;
            continue;
        };
        const to = if (out.kind() == .error_union) out.payload() catch return error.Failed else out;
        return put(to, got) catch {
            why.print("{s} returned the wrong type", .{name});
            return error.Unsupported;
        };
    }
    return missed;
}

/// Reports through the return value if possible, or else logs it once until it works again.
fn failed(s: *StandIn, out: dyn.Value, err: Managed.Error, why: []const u8) void {
    if (out.kind() == .error_union) {
        const failure = out.failure() catch return;
        failure.setMember(@errorName(err)) catch {};
        return s.of.game.runtime.explain(.from(@errorName(err)), .from(why));
    }
    if (!s.said.swap(true, .monotonic)) s.of.say(.warn, "{s} failed: {t}: {s}", .{ s.name, err, why });
}

/// Whether any argument or result is an object in C# but not here, if C# can have all of them.
pub fn hasObjects(u: *const Unit, signature: Unit.Signature) error{Unsupported}!bool {
    var has = false;
    for (signature.params) |param| switch (givenAs(u, param.type)) {
        .no, .nothing => return error.Unsupported,
        .object => has = true,
        .plain => {},
    };
    switch (crossing(u, payloadOf(u, signature.ret))) {
        .no => return error.Unsupported,
        .object => has = true,
        .nothing, .plain => {},
    }
    return has;
}

/// How a type crosses to C#.
const Crossing = enum { no, nothing, plain, object };

fn crossing(u: *const Unit, t: Unit.TypeId) Crossing {
    return switch (u.resolved(t)) {
        .void => .nothing,
        .bool, .int, .usize, .isize, .float, .pointer => .plain,
        .string, .cstring => .object,
        .optional => |of| switch (u.resolved(of)) {
            .pointer => .plain,
            .string, .cstring => .object,
            else => .no,
        },
        .decl => |d| if (u.decl(d).kind == .@"enum") .plain else .no,
        else => .no,
    };
}

/// Like `crossing`, for types that are only passed in, with structs and lists too.
fn givenAs(u: *const Unit, t: Unit.TypeId) Crossing {
    switch (u.resolved(t)) {
        .slice => |s| return if (givenAs(u, s.child) == .no) .no else .object,
        .decl => |d| if (u.decl(d).kind == .@"struct") {
            const c = u.decl(d).kind.@"struct";
            if (c.base != null) return .no;
            var as: Crossing = .plain;
            for (c.fields) |f| switch (givenAs(u, f.type orelse return .no)) {
                .no, .nothing => return .no,
                .object => as = .object,
                .plain => {},
            };
            return as;
        },
        else => {},
    }
    return crossing(u, t);
}

/// The value inside a `ManagedError` union, or `t` itself.
fn payloadOf(u: *const Unit, t: Unit.TypeId) Unit.TypeId {
    const e = switch (u.resolved(t)) {
        .error_union => |e| e,
        else => return t,
    };
    const set = switch (u.resolved(e.set)) {
        .decl => |d| u.decl(d).name,
        else => return t,
    };
    return if (std.mem.eql(u8, set, "Wraith.ManagedError")) e.payload else t;
}

/// Converts `x` to a C# value, with its lists in `a`.
pub fn valueOf(a: std.mem.Allocator, x: dyn.Value) error{OutOfMemory}!W.ManagedValue {
    return switch (x.kind()) {
        .bool => .of(.{ .flag = x.boolean() catch false }),
        .float => .of(.{ .number = x.float() catch 0 }),
        .pointer => .of(.{ .object = @intCast(x.address() catch 0) }),
        .string, .cstring => if (x.text() catch null) |t| .of(.{ .text = .from(t) }) else .of(.none),
        .optional => if (x.some() catch null) |inner| valueOf(a, inner) else .of(.none),
        .slice => blk: {
            const items = try a.alloc(W.ManagedValue, @intCast(x.len() catch 0));
            for (items, 0..) |*to, i| to.* = try valueOf(a, x.element(i) catch break :blk .of(.none));
            break :blk .of(.{ .list = .from(items) });
        },
        .@"struct" => blk: {
            const fields = x.fields() catch break :blk .of(.none);
            const parts = try a.alloc(W.ManagedPart, fields.len);
            for (parts, fields, 0..) |*to, f, i| to.* = .{ .name = .from(f.name), .value = try valueOf(a, x.field(@intCast(i)) catch break :blk .of(.none)) };
            break :blk .of(.{ .fields = .from(parts) });
        },
        else => .of(.{ .integer = @truncate(x.int() catch 0) }),
    };
}

/// What C# gave, in zeroed `x`.
fn put(x: dyn.Value, given: W.ManagedValue) !void {
    const v = given.get() orelse return error.WrongKind;
    if (x.kind() == .void or v == .none) return;
    if (x.kind() == .optional) return put(try x.setSome(), given);
    switch (v) {
        .none => unreachable,
        .flag => |b| try x.setBool(b),
        .integer => |n| switch (x.kind()) {
            .float => try x.setFloat(@floatFromInt(n)),
            .pointer => try x.setAddress(@bitCast(n)),
            // A 64-bit unsigned one comes as a signed one
            else => x.setInt(n) catch try x.setInt(@as(u64, @bitCast(n))),
        },
        .number => |f| try x.setFloat(f),
        .object => |o| try x.setAddress(o),
        .list, .fields => return error.WrongKind,
        .text => |t| {
            const copy = try (try Answers.fresh()).dupeSentinel(u8, t.slice(), 0);
            if (x.kind() == .string) try x.setSlice(@intFromPtr(copy.ptr), copy.len) else try x.setAddress(@intFromPtr(copy.ptr));
        },
    }
}
