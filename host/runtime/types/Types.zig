//! Every type, from plugins' Skry, Wraith's API and what plugins offer, by source id. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;
const wraith = @import("wraith");
const Api = @import("shared_units");
const offered = @import("../offered.zig");
const Gate = @import("../Gate.zig");
const Answers = @import("../game/Answers.zig");
const copied = @import("lib_memory").copied;
const Names = @import("../game/Names.zig");
const SkryTypes = @import("SkryTypes.zig");
const atomic = os.atomic;
const W = wraith.Wraith;
const skry = wraith.skry;
const Problem = Names.Problem;

const Types = @This();

pub const Error = W.TypeError.Error;

a: std.mem.Allocator,
fibers: *Fibers,

/// Where Skry's statics and functions are.
names: *Names,

/// For `sources`.
lock: os.sync.Mutex = .{},

/// By origin, then as they came.
sources: std.ArrayList(*Source) = .empty,

changes: atomic.Value(u32) = .init(1),

/// Wraith's own.
api: *Source,

pub const Source = struct {
    id: []const u8,
    title: []const u8,
    origin: W.TypeOrigin,
    changes: atomic.Value(u32) = .init(1),
    gate: Gate = .{},
    from: From,
};

pub const From = union(enum) {
    skry: SkryTypes,
    offered: W.TypeSource,
};

const owner: Names.Owner = .{ .id = "wraith" };

/// With `api`'s, which outlasts this.
pub fn init(t: *Types, a: std.mem.Allocator, fibers: *Fibers, names: *Names, api: *const Api) error{OutOfMemory}!void {
    t.* = .{ .a = a, .fibers = fibers, .names = names, .api = undefined };
    errdefer t.sources.deinit(a);
    var from: SkryTypes = try .of(a, fibers, names, &owner, &api.unit, api.variant);
    errdefer from.deinit();
    t.api = t.add("wraith", "Wraith", .wraith, .{ .skry = from }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Taken => unreachable,
    };
}

/// Once plugins' have been removed.
pub fn deinit(t: *Types) void {
    t.remove(t.api);
    std.debug.assert(t.sources.items.len == 0);
    t.sources.deinit(t.a);
}

/// `from` is the source's from here on, unless it fails.
pub fn add(t: *Types, id: []const u8, title: []const u8, origin: W.TypeOrigin, from: From) error{ OutOfMemory, Taken }!*Source {
    const s = try t.a.create(Source);
    errdefer t.a.destroy(s);
    s.* = .{ .id = try t.a.dupe(u8, id), .title = "", .origin = origin, .from = from };
    errdefer t.a.free(s.id);
    s.title = try t.a.dupe(u8, title);
    errdefer t.a.free(s.title);
    {
        t.lock.lock();
        defer t.lock.unlock();
        var at: usize = 0;
        for (t.sources.items) |x| {
            if (std.mem.eql(u8, x.id, id)) return error.Taken;
            if (@backingInt(x.origin) <= @backingInt(origin)) at += 1;
        }
        try t.sources.insert(t.a, at, s);
    }
    t.moved();
    return s;
}

/// Puts `from` in `s`'s place, and waits for calls in `s`.
pub fn replace(t: *Types, s: *Source, from: From) error{OutOfMemory}!*Source {
    const next = try t.a.create(Source);
    errdefer t.a.destroy(next);
    next.* = .{ .id = try t.a.dupe(u8, s.id), .title = "", .origin = s.origin, .from = from };
    errdefer t.a.free(next.id);
    next.title = try t.a.dupe(u8, s.title);
    next.changes.store(s.changes.load(.acquire) +% 1, .release);
    {
        t.lock.lock();
        defer t.lock.unlock();
        t.sources.items[std.mem.findScalar(*Source, t.sources.items, s).?] = next;
    }
    t.moved();
    t.free(s);
    return next;
}

/// Waits for running calls.
pub fn remove(t: *Types, s: *Source) void {
    {
        t.lock.lock();
        defer t.lock.unlock();
        _ = t.sources.orderedRemove(std.mem.findScalar(*Source, t.sources.items, s).?);
    }
    t.moved();
    t.free(s);
}

fn free(t: *Types, s: *Source) void {
    s.gate.close(t.fibers, {}, Gate.nothing);
    if (s.from == .skry) s.from.skry.deinit();
    t.a.free(s.id);
    t.a.free(s.title);
    t.a.destroy(s);
}

pub fn changed(t: *Types, s: *Source) void {
    _ = s.changes.fetchAdd(1, .release);
    t.moved();
}

fn moved(t: *Types) void {
    _ = t.changes.fetchAdd(1, .release);
}

/// Every source, allocated with `a`.
pub fn all(t: *Types, a: std.mem.Allocator) error{OutOfMemory}![]W.TypeSourceState {
    t.lock.lock();
    defer t.lock.unlock();
    const out = try a.alloc(W.TypeSourceState, t.sources.items.len);
    for (t.sources.items, out) |s, *to| to.* = .{
        .info = .{ .id = .from(try a.dupe(u8, s.id)), .title = .from(try a.dupe(u8, s.title)), .origin = s.origin },
        .changes = s.changes.load(.acquire),
    };
    return out;
}

fn enter(t: *Types, id: []const u8) ?*Source {
    t.lock.lock();
    defer t.lock.unlock();
    for (t.sources.items) |s| if (std.mem.eql(u8, s.id, id)) {
        _ = s.gate.enter();
        return s;
    };
    return null;
}

fn enterAt(t: *Types, i: usize) ?*Source {
    t.lock.lock();
    defer t.lock.unlock();
    if (i >= t.sources.items.len) return null;
    _ = t.sources.items[i].gate.enter();
    return t.sources.items[i];
}

/// Calls `method` on the source `id`, or the first with an answer if empty. Copies the result with `a`.
fn ask(t: *Types, a: std.mem.Allocator, comptime method: []const u8, id: []const u8, args: anytype, why: *Problem) Error!offered.Answer(W.TypeSource, W.TypeError, method) {
    if (id.len > 0) {
        const s = t.enter(id) orelse {
            why.print("no source named {s}", .{id});
            return error.NotFound;
        };
        defer s.gate.leave(t.fibers, {}, Gate.nothing);
        return t.askOf(a, method, s, args, why);
    }
    why.set("no type with that name");
    var i: usize = 0;
    while (t.enterAt(i)) |s| : (i += 1) {
        defer s.gate.leave(t.fibers, {}, Gate.nothing);
        var other: Problem = .init(why.a);
        defer other.deinit();
        return t.askOf(a, method, s, args, &other) catch |err| switch (err) {
            // One that can't be read keeps nothing from being found in the rest
            error.NotFound, error.Unreadable => continue,
            else => {
                why.set(other.message());
                return err;
            },
        };
    }
    return error.NotFound;
}

fn askOf(t: *Types, a: std.mem.Allocator, comptime method: []const u8, s: *Source, args: anytype, why: *Problem) Error!offered.Answer(W.TypeSource, W.TypeError, method) {
    var arena: std.heap.ArenaAllocator = .init(t.a);
    defer arena.deinit();
    const got = switch (s.from) {
        .skry => |*v| try @call(.auto, @field(SkryTypes, method), .{ v, arena.allocator() } ++ args ++ .{why}),
        .offered => |o| try offered.ask(W.TypeError, t.fibers, o, method, args, why),
    };
    return copied(a, got) catch error.Failed;
}

pub fn list(t: *Types, a: std.mem.Allocator, id: []const u8, why: *Problem) Error!skry.ConstSlice(W.Declared) {
    return t.ask(a, "list", id, .{}, why);
}

pub fn outline(t: *Types, a: std.mem.Allocator, id: []const u8, name: []const u8, why: *Problem) Error!W.TypeOutline {
    return t.ask(a, "outline", id, .{skry.String.from(name)}, why);
}

pub fn address(t: *Types, a: std.mem.Allocator, id: []const u8, name: []const u8, why: *Problem) Error!usize {
    return t.ask(a, "address", id, .{skry.String.from(name)}, why);
}

pub fn call(t: *Types, a: std.mem.Allocator, id: []const u8, name: []const u8, args: skry.ConstSlice(skry.String), why: *Problem) Error!skry.String {
    return t.ask(a, "call", id, .{ skry.String.from(name), args }, why);
}
