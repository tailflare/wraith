//! A pipeline or a single shader of the game's, and how much it's used.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");
const Shaders = @import("Shaders.zig");
const W = @import("wraith").Wraith;

const Counter = os.atomic.Value(u32);
const Program = @This();

handle: u64,
stages: []const Stage = &.{},

state: ?W.DrawState = null,

/// How often it was set, and the last frame it was, 0 for never.
times: Counter = .init(0),

last: Counter = .init(0),

/// This frame's, then the last one's.
draws: Counter = .init(0),

last_draws: Counter = .init(0),

pub const Stage = struct {
    stage: ?W.ShaderStage,

    /// Null if from before Wraith attached.
    code: ?*Shaders.Code,
};

pub fn dropCode(p: *const Program) void {
    for (p.stages) |s| if (s.code) |c| c.drop();
}

pub fn isKnown(p: *const Program) bool {
    return p.stages.len == 0 or p.stages[0].code != null;
}

pub fn hasStage(p: *const Program, stage: W.ShaderStage) bool {
    for (p.stages) |s| if (s.stage == stage) return true;
    return false;
}

/// Counts it as set by a list, in `frame`.
pub fn used(p: *Program, frame: u32) void {
    _ = p.times.fetchAdd(1, .monotonic);
    p.last.store(frame, .monotonic);
}

fn endFrame(p: *Program) void {
    p.last_draws.store(p.draws.swap(0, .monotonic), .monotonic);
}

fn in(x: anytype) *Program {
    const One = switch (@typeInfo(@TypeOf(x.*))) {
        .pointer => |to| to.child,
        else => @TypeOf(x.*),
    };
    return if (comptime @hasField(One, "known")) &x.*.known.it else &x.*.it;
}

pub fn endFrames(all: anytype) void {
    var it = all.valueIterator();
    while (it.next()) |x| in(x).endFrame();
}

/// Allocated with `a`, as of `frame`.
pub fn listAll(all: anytype, a: std.mem.Allocator, frame: u32) error{OutOfMemory}![]W.SeenShader {
    const counts = root.counting.load(.monotonic);
    var out: std.ArrayList(W.SeenShader) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, all.count());
    var it = all.valueIterator();
    while (it.next()) |x| try in(x).list(a, &out, frame, counts);
    return out.toOwnedSlice(a);
}

/// `number` is Direct3D's.
pub fn comparisonOf(number: i32) W.Comparison {
    return switch (number) {
        1 => .never,
        2 => .less,
        3 => .equal,
        4 => .lessEqual,
        5 => .greater,
        6 => .notEqual,
        7 => .greaterEqual,
        else => .always,
    };
}

/// Leaves out the counts, like `uses`.
pub fn seen(p: *const Program, s: Stage) W.SeenShader {
    return .{
        .handle = p.handle,
        .stage = .from(s.stage),
        .hash = if (s.code) |c| c.hash else 0,
        .length = if (s.code) |c| @intCast(c.bytes.len) else 0,
        .format = if (s.code) |c| .from(c.format) else .none,
    };
}

/// `counts` means draws are counted.
fn list(p: *const Program, a: std.mem.Allocator, out: *std.ArrayList(W.SeenShader), frame: u32, counts: bool) error{OutOfMemory}!void {
    for (p.stages) |s| {
        var one = p.seen(s);
        one.uses = p.times.load(.monotonic);
        // 0 for the last two frames, as this one may have just begun
        const last = p.last.load(.monotonic);
        if (last != 0) one.idle = .from(frame -| last -| 1);
        if (counts) one.draws = .from(p.last_draws.load(.monotonic));
        try out.append(a, one);
    }
}
