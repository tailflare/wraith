//! The game's linked programs, and the assembly ones from before GLSL, until they're deleted.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const Frame = @import("../Frame.zig");
const Program = @import("../Program.zig");
const Shaders = @import("../Shaders.zig");
const W = @import("wraith").Wraith;

const Programs = @This();

/// Added to assembly programs' numbers, which are counted apart.
pub const assembly = 1 << 32;

/// A texture unit a program reads, or an image unit if it's an image.
pub const Sampler = struct {
    from: union(enum) {
        unit: u32,

        /// Of the uniform that says which, as the game can change it.
        location: i32,
    },

    /// What kind of texture, 0 for an image.
    target: u32,

    /// Null if the driver can't say.
    stage: ?W.ShaderStage,

    is_image: bool = false,
};

a: std.mem.Allocator,
shaders: Shaders,

/// Frames shown.
frame: os.atomic.Value(u32) = .init(1),

/// For what follows. Shared is enough for counting.
lock: os.sync.RwLock = .{},

all: std.hash_map.Auto(u64, One) = .empty,

const One = struct {
    it: Program,

    /// Null until it's drawn with, as asking waits for it to be linked.
    samplers: ?[]const Sampler = null,

    /// It also has textures by handles of their own, which only it knows.
    picks: bool = false,
};

pub fn init(a: std.mem.Allocator) Programs {
    return .{ .a = a, .shaders = .{ .a = a } };
}

pub fn deinit(p: *Programs) void {
    p.forget();
    p.all.deinit(p.a);
    p.shaders.deinit();
}

pub fn forget(p: *Programs) void {
    p.lock.lock();
    defer p.lock.unlock();
    var it = p.all.valueIterator();
    while (it.next()) |one| p.free(one);
    p.all.clearRetainingCapacity();
}

fn free(p: *Programs, one: *const One) void {
    one.it.dropCode();
    p.a.free(one.it.stages);
    if (one.samplers) |s| p.a.free(s);
}

/// Replaces any with its number. It owns the stages' code from here.
pub fn put(p: *Programs, handle: u64, stages: []const Program.Stage) error{OutOfMemory}!void {
    errdefer for (stages) |s| if (s.code) |c| c.drop();
    const its = try p.a.dupe(Program.Stage, stages);
    errdefer p.a.free(its);
    p.lock.lock();
    defer p.lock.unlock();
    const entry = try p.all.getOrPut(p.a, handle);
    if (entry.found_existing) p.free(entry.value_ptr);
    entry.value_ptr.* = .{ .it = .{ .handle = handle, .stages = its } };
}

pub fn gone(p: *Programs, handle: u64) void {
    p.lock.lock();
    defer p.lock.unlock();
    const kv = p.all.fetchRemove(handle) orelse return;
    p.free(&kv.value);
}

pub const Known = enum { no, yes, with_samplers };

pub fn knows(p: *Programs, handle: u64) Known {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const one = p.all.getPtr(handle) orelse return .no;
    return if (one.samplers == null) .yes else .with_samplers;
}

/// `samplers`, allocated with `a`, are its own from here.
pub fn setSamplers(p: *Programs, handle: u64, samplers: []const Sampler, picks: bool) void {
    p.lock.lock();
    defer p.lock.unlock();
    const one = p.all.getPtr(handle) orelse return p.a.free(samplers);
    if (one.samplers) |s| p.a.free(s);
    one.samplers = samplers;
    one.picks = picks;
}

/// The first stage's code, for the caller to drop.
pub fn codeOf(p: *Programs, handle: u64) ?*Shaders.Code {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const one = p.all.getPtr(handle) orelse return null;
    return (one.it.stages[0].code orelse return null).hold();
}

/// Whether none of these do what a pixel shader would, so OpenGL's own does.
pub fn isFixed(p: *Programs, handles: []const u64) bool {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    for (handles) |h| if (p.all.getPtr(h)) |one| {
        if (one.it.hasStage(.pixel) or one.it.stages[0].stage == null) return false;
    };
    return true;
}

/// Gives `to` each of its samplers, and answers whether it picks others itself.
pub fn eachSampler(p: *Programs, handle: u64, to: anytype) error{OutOfMemory}!bool {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const one = p.all.getPtr(handle) orelse return false;
    for (one.samplers orelse return false) |*s| try to.add(handle, s);
    return one.picks;
}

/// One draw had these. 0 is none, and one can be there twice.
pub fn drew(p: *Programs, handles: []const u64) void {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const frame = p.frame.load(.monotonic);
    for (handles, 0..) |h, i| {
        if (h == 0 or std.mem.findScalar(u64, handles[0..i], h) != null) continue;
        const one = p.all.getPtr(h) orelse continue;
        one.it.used(frame);
        _ = one.it.draws.fetchAdd(1, .monotonic);
    }
}

/// Their place in `f.programs`, and the one that stands for them: what has a pixel shader, or the first.
pub fn noteIn(p: *Programs, f: *Frame, handles: []const u64) error{OutOfMemory}!struct { u32, u64 } {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    var parts: [8]*const Program = undefined;
    var n: usize = 0;
    var main: ?*const Program = null;
    for (handles, 0..) |h, i| {
        if (h == 0 or std.mem.findScalar(u64, handles[0..i], h) != null) continue;
        const one = p.all.getPtr(h) orelse continue;
        parts[n] = &one.it;
        n += 1;
        if (main == null or one.it.hasStage(.pixel)) main = &one.it;
    }
    return .{ try f.programOf(parts[0..n]), if (main) |m| m.handle else 0 };
}

/// The game's frame is over.
pub fn endFrame(p: *Programs) void {
    _ = p.frame.fetchAdd(1, .monotonic);
    if (!root.counting.load(.monotonic)) return;
    p.lock.lockShared();
    defer p.lock.unlockShared();
    Program.endFrames(&p.all);
}

/// In `a`. Any thread.
pub fn list(p: *Programs, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return Program.listAll(&p.all, a, p.frame.load(.monotonic));
}

const tests = struct {
    const testing = std.testing;

    test "a program's replaced as it's linked again, and its code goes with it" {
        var p: Programs = .init(testing.allocator);
        defer p.deinit();
        try p.put(5, &.{ .{ .stage = .vertex, .code = try p.shaders.take("one") }, .{ .stage = .pixel, .code = try p.shaders.take("two") } });
        try testing.expectEqual(.yes, p.knows(5));
        p.setSamplers(5, try testing.allocator.dupe(Sampler, &.{.{ .from = .{ .unit = 1 }, .target = 2, .stage = .pixel }}), false);
        try testing.expect(!p.isFixed(&.{ 5, 0 }) and p.isFixed(&.{ 0, 6 }));
        try testing.expectEqual(.with_samplers, p.knows(5));
        p.drew(&.{ 5, 0, 5, 6 });
        const all = try p.list(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqual(2, all.len);
        for (all) |s| try testing.expectEqual(1, s.uses);
        try p.put(5, &.{.{ .stage = .vertex, .code = try p.shaders.take("one") }});
        try testing.expectEqual(.yes, p.knows(5));
        try testing.expectEqual(1, p.shaders.all.count());
        p.gone(5);
        try testing.expectEqual(.no, p.knows(5));
        try testing.expectEqual(0, p.shaders.all.count());
    }
};

test {
    _ = tests;
}
