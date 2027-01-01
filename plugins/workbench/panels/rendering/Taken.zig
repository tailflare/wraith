//! The frame shown and what's picked in it, read by all of Rendering's panels. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Replacing = @import("../../Replacing.zig");
const Small = @import("Small.zig");
const stepping = @import("stepping.zig");
const Shared = @import("../../Shared.zig");
const Text = lib_view.Text;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Rendering = @import("wraith_workbench").Wraith.Workbench.Rendering;
const W = @import("wraith").Wraith;

const Taken = @This();

const Taking = @TypeOf(@as(W.Graphics, undefined).takeFrame(.{}));
const Asking = @TypeOf(@as(W.DrawnFrame, undefined).drewAt(.zero));

api: W.Api,
a: std.mem.Allocator,

/// Draws what steps leave. Set before there's a frame.
small: *Small = undefined,

taking: ?Taking = null,

/// Spots from 0 to 1, for `taking` and the frame after it.
taking_at: ?Vec2f = null,
then_at: ?Vec2f = null,

asking: ?Asking = null,

/// Dropped next frame, as this one can still use it.
is_left: bool = false,

/// The spot changed since this was last cleared.
is_fresh: bool = false,

problem: Text = .{},

frame: ?W.DrawnFrame = null,

number: u32 = 0,

/// Freed with the frame.
arena: std.heap.ArenaAllocator,

steps: []const stepping.Step = &.{},
runs: []const stepping.Run = &.{},
places: []const Place = &.{},
draws: u32 = 0,
nanos: u64 = 0,

/// In order of first use.
textures: []const W.SeenTexture = &.{},
shaders: []const W.SeenShader = &.{},

/// Indexes into `textures`, by handle.
by_handle: std.hash_map.Auto(u64, u32) = .empty,

uses: []const PassUses = &.{},

/// The spot looked at, from 0 to 1, and what drew it, last draw first.
spot: ?Vec2f = null,

/// Freed with the spot.
spot_arena: std.heap.ArenaAllocator,

hits: []const stepping.Hit = &.{},

/// Draws that couldn't be checked.
unknown: usize = 0,

/// A pass, or null for the finished frame, and one of `hits` by its command.
pass: ?u32 = null,
draw: ?u32 = null,

/// Goes up as any of it changes.
turn: u32 = 0,

pub const Use = struct {
    /// An index in `textures` or `shaders`.
    of: u32,

    draws: u32 = 0,
    nanos: u64 = 0,
    written: bool = false,
};

const PassUses = struct { textures: []const Use, shaders: []const Use };

pub fn init(a: std.mem.Allocator, api: W.Api) Taken {
    return .{ .a = a, .api = api, .arena = .init(a), .spot_arena = .init(a) };
}

pub fn deinit(t: *Taken) void {
    if (t.taking) |x| x.drop();
    if (t.asking) |x| x.drop();
    if (t.frame) |x| x.drop();
    t.problem.deinit();
    t.arena.deinit();
    t.spot_arena.deinit();
}

/// False until the game draws.
pub fn canTake(t: *const Taken) bool {
    return t.api.graphics().api() != null;
}

/// The frame can say what drew any spot.
pub fn canLook(t: *const Taken) bool {
    return t.taking == null and (t.frame orelse return false).hasSpots();
}

/// Finds what drew `at` in this frame, or the next if this can't tell.
pub fn look(t: *Taken, at: Vec2f) void {
    if (!t.canLook()) return t.take(at);
    if (t.asking) |x| x.drop();
    t.asking = t.frame.?.drewAt(at);
    t.spot = at;
    t.turn +%= 1;
}

pub fn take(t: *Taken, at: ?Vec2f) void {
    if (t.taking != null) {
        t.then_at = at;
        return;
    }
    const graphics = t.api.graphics();
    const x = graphics.takeFrame(.{ .spots = true, .pictures = true, .scale = .from(t.api.settings().of(Rendering).get().scale) });
    t.taking_at = at;
    if (x.table != null) t.taking = x;
    t.turn +%= 1;
}

/// Each frame the mode's shown.
pub fn follow(t: *Taken) void {
    if (t.is_left) {
        t.is_left = false;
        if (t.taking) |x| x.drop();
        t.taking = null;
        t.taking_at = null;
        t.then_at = null;
        t.clear();
        t.problem.clear();
        t.turn +%= 1;
    }
    t.hear();
    const got = lib_view.answered(&t.taking) orelse return;
    t.turn +%= 1;
    t.problem.clear();
    // Clicked again since
    defer if (t.then_at) |at| {
        t.then_at = null;
        t.look(at);
    }
    const frame = got catch |err| return t.problem.set(t.a, Shared.whyFrom(t.api, err)) catch {};
    t.show(frame) catch {
        t.clear();
        t.problem.set(t.a, "Out of memory.") catch {};
    };
}

fn hear(t: *Taken) void {
    const got = lib_view.answered(&t.asking) orelse return;
    t.turn +%= 1;
    t.problem.clear();
    const drew = got catch |err| {
        t.forgetHits();
        return t.problem.set(t.a, Shared.whyFrom(t.api, err)) catch {};
    };
    t.drewIt(drew) catch {
        t.forgetHits();
        t.problem.set(t.a, "Out of memory.") catch {};
    };
    t.pickUsual();
    t.is_fresh = true;
}

fn drewIt(t: *Taken, drew: []const W.Drew) !void {
    const frame = t.frame.?;
    t.forgetHits();
    t.hits = try stepping.hits(t.spot_arena.allocator(), frame, drew);
    t.unknown = stepping.unknown(frame.passes(), frame.commands(), drew, frame.sizes());
}

fn forgetHits(t: *Taken) void {
    t.hits = &.{};
    t.unknown = 0;
    _ = t.spot_arena.reset(.retain_capacity);
}

fn clear(t: *Taken) void {
    if (t.asking) |x| x.drop();
    t.asking = null;
    if (t.frame) |x| {
        t.small.follow(null);
        x.drop();
    }
    t.frame = null;
    _ = t.arena.reset(.retain_capacity);
    t.steps = &.{};
    t.runs = &.{};
    t.places = &.{};
    t.forgetHits();
    t.spot = null;
    t.nanos = 0;
    t.textures = &.{};
    t.shaders = &.{};
    t.by_handle = .empty;
    t.uses = &.{};
    t.draws = 0;
    t.pass = null;
    t.draw = null;
}

/// As `Common.Stopped.func`.
pub fn numbered(ctx: *anyopaque, number: u32) ?W.DrawnFrame {
    const t: *const Taken = @ptrCast(@alignCast(ctx));
    return if (t.number == number) t.frame else null;
}

fn show(t: *Taken, frame: W.DrawnFrame) !void {
    const was = if (t.pass) |i| t.places[i] else null;
    const spot = t.spot;
    t.clear();
    t.frame = frame;
    t.number +%= 1;
    t.small.follow(frame);
    const a = t.arena.allocator();
    const passes = frame.passes();
    const commands = frame.commands();
    t.steps = try stepping.all(a, passes, commands);
    t.runs = try stepping.runs(a, t.steps);
    t.places = try placesOf(a, passes);
    for (t.steps) |*s| {
        t.draws += s.draws;
        t.nanos += s.nanos orelse 0;
    }
    try t.collect(a);
    if (t.taking_at) |at| if (t.canLook()) t.look(at) else {
        t.spot = at;
        if (!std.meta.eql(spot, t.spot)) t.is_fresh = true;
        const drew = try a.alloc(W.Drew, commands.len);
        @memset(drew, .unknown);
        try t.drewIt(drew);
    }
    // Pick the same pass again, unless it draws into something else
    if (was) |had| for (t.places, 0..) |p, i| if (std.meta.eql(p, had)) {
        t.pass = @intCast(i);
    }
    t.pickUsual();
}

/// The `nth` pass whose first target is `handle`.
pub const Place = struct { handle: u64, nth: u32 };

fn firstOf(p: *const W.DrawnPass) u64 {
    const targets = p.targets.slice();
    return if (targets.len > 0) targets[0].handle else 0;
}

fn placesOf(a: std.mem.Allocator, passes: []const W.DrawnPass) ![]const Place {
    var counts: std.hash_map.Auto(u64, u32) = .empty;
    const out = try a.alloc(Place, passes.len);
    for (passes, out) |*pass, *p| {
        const handle = firstOf(pass);
        const n = try counts.getOrPutValue(a, handle, 0);
        p.* = .{ .handle = handle, .nth = n.value_ptr.* };
        n.value_ptr.* += 1;
    }
    return out;
}

fn stageKey(s: *const W.SeenShader) u64 {
    return s.handle *% 31 +% if (s.stage.get()) |x| @as(u64, @intCast(@backingInt(x))) + 1 else 0;
}

fn collect(t: *Taken, a: std.mem.Allocator) !void {
    const frame = t.frame.?;
    var seen: std.hash_map.Auto(u64, W.SeenTexture) = .empty;
    for (t.api.graphics().textures()) |x| try seen.put(a, x.handle, x);
    var textures: std.ArrayList(W.SeenTexture) = .empty;
    var shaders: std.ArrayList(W.SeenShader) = .empty;
    var shader_at: std.hash_map.Auto(u64, u32) = .empty;
    const commands = frame.commands();
    const uses = try a.alloc(PassUses, frame.passes().len);
    for (frame.passes(), uses) |*pass, *out| {
        var used: std.array_hash_map.Auto(u32, Use) = .empty;
        var ran: std.array_hash_map.Auto(u32, Use) = .empty;
        // Targets are listed too, so find them by handle
        for (pass.targets.slice()) |x| _ = try t.indexOf(a, &seen, &textures, x.handle);
        for (commands[pass.first..][0..pass.count], pass.first..) |*c, i| {
            const at: u32 = @intCast(i);
            const is_draw = c.kind == .draw or c.kind == .dispatch;
            for (frame.textures(at)) |x| {
                const n = try t.indexOf(a, &seen, &textures, x.handle) orelse continue;
                const one = try used.getOrPut(a, n);
                if (!one.found_existing) one.value_ptr.* = .{ .of = n };
                one.value_ptr.draws += @intFromBool(is_draw);
                if (x.written) one.value_ptr.written = true;
            }
            for (frame.shaders(at)) |s| {
                const known = try shader_at.getOrPut(a, stageKey(&s));
                if (!known.found_existing) {
                    known.value_ptr.* = @intCast(shaders.items.len);
                    try shaders.append(a, s);
                }
                const one = try ran.getOrPut(a, known.value_ptr.*);
                if (!one.found_existing) one.value_ptr.* = .{ .of = known.value_ptr.* };
                one.value_ptr.draws += @intFromBool(is_draw);
                one.value_ptr.nanos += c.nanos.get() orelse 0;
            }
        }
        out.* = .{ .textures = used.values(), .shaders = ran.values() };
    }
    t.textures = textures.items;
    t.shaders = shaders.items;
    t.uses = uses;
}

fn indexOf(t: *Taken, a: std.mem.Allocator, seen: *const std.hash_map.Auto(u64, W.SeenTexture), textures: *std.ArrayList(W.SeenTexture), handle: u64) !?u32 {
    if (t.by_handle.get(handle)) |i| return i;
    const x = seen.get(handle) orelse return null;
    const i: u32 = @intCast(textures.items.len);
    try textures.append(a, x);
    try t.by_handle.put(a, handle, i);
    return i;
}

/// Null for the window, a renderbuffer or a texture that's gone.
pub fn texture(t: *const Taken, handle: u64) ?*const W.SeenTexture {
    return &t.textures[t.by_handle.get(handle) orelse return null];
}

pub fn shaderIndex(t: *const Taken, s: *const W.SeenShader) ?u32 {
    for (t.shaders, 0..) |*x, i| if (stageKey(x) == stageKey(s)) return @intCast(i);
    return null;
}

pub fn passOf(t: *const Taken) ?*const W.DrawnPass {
    const i = t.pass orelse return null;
    return &t.frame.?.passes()[i];
}

pub fn stepOf(t: *const Taken) ?*const stepping.Step {
    return &t.steps[t.pass orelse return null];
}

/// What `handle` held after `pass`, or after the frame for null. Null if unused.
pub fn after(t: *const Taken, handle: u64, pass: ?u32) ?Small.After {
    const frame = t.frame orelse return null;
    if (t.steps.len == 0) return null;
    const at = pass orelse @as(u32, @intCast(t.steps.len - 1));
    const copy = frame.copyAfter(at, handle);
    return if (copy != null or t.by_handle.contains(handle)) .{ .pass = at, .handle = handle, .copy = copy } else null;
}

/// Null for the finished frame.
pub fn pickPass(t: *Taken, i: ?u32) void {
    if (t.frame == null) return;
    if (i) |n| if (n >= t.steps.len) return;
    t.turn +%= 1;
    t.pass = i;
    t.pickUsual();
}

/// The place on the slider. The last is the finished frame.
pub fn place(t: *const Taken) usize {
    return t.pass orelse t.steps.len;
}

pub fn pickPlace(t: *Taken, at: usize) void {
    t.pickPass(if (at < t.steps.len) @intCast(at) else null);
}

pub fn stepPass(t: *Taken, by: i32) void {
    const at = @as(i64, @intCast(t.place())) + by;
    if (at >= 0 and at <= t.steps.len) t.pickPlace(@intCast(at));
}

pub fn stepHit(t: *Taken, forward: bool) void {
    if (stepping.nextHit(t.hits, t.place(), forward)) |pass| t.pickPass(pass);
}

/// Picks its step too.
pub fn pickDraw(t: *Taken, command: u32) void {
    t.turn +%= 1;
    t.draw = command;
    if (t.hitOf(command)) |h| t.pass = h.pass;
}

pub fn pickWhole(t: *Taken) void {
    const h = t.hitOf(t.draw orelse return) orelse return;
    t.turn +%= 1;
    t.pass = h.pass;
    t.draw = null;
}

pub fn hitOf(t: *const Taken, command: u32) ?*const stepping.Hit {
    for (t.hits) |*h| if (h.command == command) return h;
    return null;
}

/// The last draw with a replaceable texture. One that covers everything is likely an effect.
fn pickUsual(t: *Taken) void {
    const its = if (t.pass) |i| stepping.hitsIn(t.hits, i) else t.hits;
    t.draw = null;
    for (its) |*h| {
        if (t.mainTexture(h.command) == null) continue;
        if (t.draw == null) t.draw = h.command;
        if (!h.is_whole) {
            t.draw = h.command;
            break;
        }
    }
    if (t.draw == null and its.len > 0) t.draw = its[0].command;
}

/// The draw's first texture that a file can replace and the game didn't render.
pub fn mainTexture(t: *const Taken, command: u32) ?*const W.SeenTexture {
    var found: ?*const W.SeenTexture = null;
    for ((t.frame orelse return null).textures(command)) |*x| {
        if (x.written) continue;
        const one = t.texture(x.handle) orelse continue;
        if (one.target or !Replacing.canReplace(one)) continue;
        if (std.meta.eql(x.stage.get(), .pixel)) return one;
        if (found == null) found = one;
    }
    return found;
}

pub fn leave(t: *Taken) void {
    t.is_left = true;
}

/// The shader that decides most of how `command` looks.
pub fn mainShader(t: *const Taken, command: u32) ?W.SeenShader {
    const shaders = (t.frame orelse return null).shaders(command);
    for (shaders) |s| if (std.meta.eql(s.stage.get(), .pixel)) return s;
    return if (shaders.len > 0) shaders[0] else null;
}

const tests = struct {
    test "nothing's picked till there's a frame" {
        var t: Taken = .init(std.testing.allocator, undefined);
        defer t.deinit();
        try std.testing.expectEqual(null, t.passOf());
        try std.testing.expectEqual(null, t.stepOf());
        t.stepPass(1);
        t.stepHit(true);
        t.pickWhole();
        try std.testing.expectEqual(0, t.place());
        try std.testing.expectEqual(null, t.mainShader(0));
    }

    test placesOf {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const into = [_]W.DrawnTarget{.{ .handle = 7, .size = .{ .width = 4, .height = 4 }, .format = .from("") }};
        const none: W.DrawnPass = .{ .first = 0, .count = 1, .targets = .from(&.{}) };
        const drawn: W.DrawnPass = .{ .first = 0, .count = 1, .targets = .from(&into) };
        const got = try placesOf(arena.allocator(), &.{ drawn, none, drawn });
        try std.testing.expectEqualSlices(Place, &.{ .{ .handle = 7, .nth = 0 }, .{ .handle = 0, .nth = 0 }, .{ .handle = 7, .nth = 1 } }, got);
    }
};

test {
    _ = tests;
}
