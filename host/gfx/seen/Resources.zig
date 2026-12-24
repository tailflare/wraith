//! The textures and shaders the game has made, and how it uses them. Each API's recorder fills it in from the game's calls.

const std = @import("std");
const os = @import("lib_os");
const freed = @import("freed.zig");
const StringPool = @import("lib_memory").StringPool;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Resources = @This();

const Counter = os.atomic.Value(u32);

a: std.mem.Allocator,

/// Frames shown.
frame: Counter = .init(1),

/// This frame's, then the last one's.
draws: Counter = .init(0),

dispatches: Counter = .init(0),
last_draws: Counter = .init(0),
last_dispatches: Counter = .init(0),

/// For what follows. Shared is enough for counting.
lock: os.sync.RwLock = .{},

textures: std.hash_map.Auto(u64, Texture) = .empty,
shaders: std.hash_map.Auto(ShaderKey, Shader) = .empty,
names: StringPool,

/// How many textures say when they're freed.
watching: Counter = .init(0),

/// Draws with each are counted.
tells_draws: os.atomic.Value(bool) = .init(false),

/// Shaders' code by its hash, saved while `saving`.
codes: std.hash_map.Auto(u64, []const u8) = .empty,

codes_lock: os.sync.Mutex = .{},

/// Whether uses, writes and draws are counted. Recorders follow it at each frame.
pub var counting: os.atomic.Value(bool) = .init(false);

/// Whether shaders' code is saved as it's seen.
pub var saving: os.atomic.Value(bool) = .init(false);

/// What's marked in the game's drawing.
pub const Marked = struct {
    what: union(enum) {
        texture: u64,
        shader: struct { handle: u64, stage: W.ShaderStage },
    },
    how: W.Mark,

    pub fn isShader(m: *const Marked, stage: W.ShaderStage, handle: u64) bool {
        return handle != 0 and m.what == .shader and m.what.shader.stage == stage and m.what.shader.handle == handle;
    }
};

var is_marked: os.atomic.Value(bool) = .init(false);

/// For `marked`.
var marked_lock: os.sync.RwLock = .{};

var marked: ?Marked = null;

pub fn mark(what: ?Marked) void {
    marked_lock.lock();
    defer marked_lock.unlock();
    marked = what;
    is_marked.store(what != null, .monotonic);
}

pub fn getMarked() ?Marked {
    if (!is_marked.load(.monotonic)) return null;
    marked_lock.lockShared();
    defer marked_lock.unlockShared();
    return marked;
}

/// Whether what the game binds and draws is of use.
pub fn isFollowing() bool {
    return counting.load(.monotonic) or is_marked.load(.monotonic);
}

/// Calls on a thread that are Wraith's or a plugin's, though it's the game's thread.
pub var ours: os.thread.Count = .{};

/// Whether what this thread calls isn't the game's.
pub fn isOurs() bool {
    return os.thread.isOurs() or ours.get() != 0;
}

const Used = struct {
    times: Counter = .init(0),

    /// The frame, 0 for never.
    last: Counter = .init(0),

    /// This frame's, then the last one's.
    draws: Counter = .init(0),

    last_draws: Counter = .init(0),

    fn now(u: *Used, frame: u32) void {
        _ = u.times.fetchAdd(1, .monotonic);
        u.last.store(frame, .monotonic);
    }

    /// 0 for this frame and the one before, as this one may only have begun.
    fn idle(u: *const Used, frame: u32) ?u32 {
        const last = u.last.load(.monotonic);
        return if (last == 0) null else frame -| last -| 1;
    }
};

/// Its counts are here, not in `what`.
const Texture = struct {
    what: W.SeenTexture,
    used: Used = .{},
    writes: Counter,
    freed: ?*freed.Notice = null,

    /// It can't be told when it's freed.
    unsure: bool = false,
};

/// A pipeline has one for each stage. D3D8 and OpenGL count each stage's from 1.
const ShaderKey = struct { handle: u64, stage: u8 };

const Shader = struct { what: W.SeenShader, used: Used = .{} };

const no_stage = 0xFF;

fn keyOf(handle: u64, stage: ?W.ShaderStage) ShaderKey {
    return .{ .handle = handle, .stage = if (stage) |s| @intCast(@backingInt(s)) else no_stage };
}

pub fn deinit(r: *Resources) void {
    r.textures.deinit(r.a);
    r.shaders.deinit(r.a);
    var codes = r.codes.valueIterator();
    while (codes.next()) |code| r.a.free(code.*);
    r.codes.deinit(r.a);
    r.names.deinit();
}

/// The game's frame is over.
pub fn endFrame(r: *Resources) void {
    _ = r.frame.fetchAdd(1, .monotonic);
    r.last_draws.store(r.draws.swap(0, .monotonic), .monotonic);
    r.last_dispatches.store(r.dispatches.swap(0, .monotonic), .monotonic);
    if (!r.tells_draws.load(.monotonic) or !isFollowing()) return;
    r.lock.lockShared();
    defer r.lock.unlockShared();
    inline for (.{ &r.textures, &r.shaders }) |all| {
        var it = all.valueIterator();
        while (it.next()) |x| x.used.last_draws.store(x.used.draws.swap(0, .monotonic), .monotonic);
    }
}

/// Null if they aren't counted.
fn drawsOf(r: *const Resources, u: *const Used) ?u32 {
    return if (r.tells_draws.load(.monotonic) and counting.load(.monotonic)) u.last_draws.load(.monotonic) else null;
}

/// One draw had these bound. 0 is none, and textures can be there twice.
pub fn drewWith(r: *Resources, textures: []const u64, shaders: []const Bound) void {
    if (!counting.load(.monotonic)) return;
    r.lock.lockShared();
    defer r.lock.unlockShared();
    for (textures, 0..) |t, i| {
        if (t == 0 or std.mem.findScalar(u64, textures[0..i], t) != null) continue;
        if (r.textures.getPtr(t)) |x| _ = x.used.draws.fetchAdd(1, .monotonic);
    }
    for (shaders) |s| if (s.handle != 0) if (r.shaders.getPtr(keyOf(s.handle, s.stage))) |x| {
        _ = x.used.draws.fetchAdd(1, .monotonic);
    };
}

pub const Bound = struct { stage: W.ShaderStage, handle: u64 };

/// Replaces any with the same handle, as that has been freed since. `writes` in it is how often it's been written so far.
pub fn madeTexture(r: *Resources, what: W.SeenTexture) void {
    if (what.handle == 0) return;
    r.lock.lock();
    defer r.lock.unlock();
    r.textures.put(r.a, what.handle, .{ .what = what, .writes = .init(what.writes) }) catch {};
}

/// As `madeTexture`, for one that can be given its size again, which keeps its counts.
pub fn sizedTexture(r: *Resources, what: W.SeenTexture) void {
    if (what.handle == 0) return;
    r.lock.lock();
    defer r.lock.unlock();
    const entry = r.textures.getOrPut(r.a, what.handle) catch return;
    if (entry.found_existing) {
        entry.value_ptr.what = what;
        _ = entry.value_ptr.writes.fetchAdd(what.writes, .monotonic);
    } else entry.value_ptr.* = .{ .what = what, .writes = .init(what.writes) };
}

/// It has at least `levels`, for one that's given them one by one.
pub fn deepenTexture(r: *Resources, handle: u64, levels: u32) void {
    r.lock.lock();
    defer r.lock.unlock();
    const t = r.textures.getPtr(handle) orelse return;
    t.what.levels = @max(t.what.levels, levels);
}

/// It's used as a cube.
pub fn isCube(r: *Resources, handle: u64) void {
    r.lock.lock();
    defer r.lock.unlock();
    const t = r.textures.getPtr(handle) orelse return;
    t.what.shape = .cube;
}

pub fn knowsTexture(r: *Resources, handle: u64) bool {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    return r.textures.contains(handle);
}

pub fn goneTexture(r: *Resources, handle: u64) void {
    r.lock.lock();
    defer r.lock.unlock();
    _ = r.textures.remove(handle);
}

/// `by` says when it's freed, or nothing does.
pub fn watched(r: *Resources, handle: u64, by: ?*freed.Notice) void {
    r.lock.lock();
    defer r.lock.unlock();
    const t = r.textures.getPtr(handle) orelse return;
    t.freed = by;
    t.unsure = by == null;
}

/// As `goneTexture`, unless another's been made at the same address.
pub fn freedTexture(r: *Resources, handle: u64, by: *const freed.Notice) void {
    r.lock.lock();
    defer r.lock.unlock();
    const t = r.textures.getPtr(handle) orelse return;
    if (t.freed == by) _ = r.textures.remove(handle);
}

const IUnknown = os.sys.Win32.System.Com.IUnknown;

/// A texture that isn't freed until this is dropped.
pub const Held = struct {
    object: ?*IUnknown,

    pub fn drop(h: Held) void {
        if (h.object) |x| _ = x.Release();
    }
};

/// Null if it's been freed, or that can't be told.
pub fn holdTexture(r: *Resources, handle: u64) ?Held {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const t = r.textures.getPtr(handle) orelse return null;
    if (t.unsure) return null;
    if (t.freed == null) return .{ .object = null };
    const object: *IUnknown = @ptrFromInt(@as(usize, @intCast(handle)));
    _ = object.AddRef();
    return .{ .object = object };
}

/// Takes what's ours off the game's textures. False if some still has it, and then nothing's freed.
pub fn unwatch(r: *Resources) bool {
    while (true) {
        const f, const held = next: {
            r.lock.lock();
            defer r.lock.unlock();
            var it = r.textures.valueIterator();
            while (it.next()) |t| if (t.freed) |f| {
                const object: *IUnknown = @ptrFromInt(@as(usize, @intCast(t.what.handle)));
                _ = object.AddRef();
                t.freed = null;
                break :next .{ f, Held{ .object = object } };
            };
            break;
        };
        // Its lock is taken as this goes
        f.clear(held.object.?);
        held.drop();
    }
    return r.watching.load(.acquire) == 0;
}

/// False if it isn't known.
pub fn usedTexture(r: *Resources, handle: u64) bool {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const t = r.textures.getPtr(handle) orelse return false;
    t.used.now(r.frame.load(.monotonic));
    return true;
}

/// Nothing for one that isn't known, like a buffer.
pub fn wroteTexture(r: *Resources, handle: u64) void {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const t = r.textures.getPtr(handle) orelse return;
    _ = t.writes.fetchAdd(1, .monotonic);
}

/// Replaces any with the same handle and stage, for APIs that number each stage's apart. `code` isn't copied.
pub fn madeShader(r: *Resources, handle: u64, stage: ?W.ShaderStage, code: []const u8) void {
    if (handle == 0) return;
    const its = r.hashed(code);
    r.lock.lock();
    defer r.lock.unlock();
    r.put(handle, .{ .stage = stage, .code = its });
}

pub const Hashed = struct {
    hash: u64 = 0,
    length: u32 = 0,

    pub fn of(code: []const u8) Hashed {
        return .{ .hash = std.hash.XxHash3.hash(0, code), .length = @intCast(code.len) };
    }

    /// Of both, one after the other.
    pub fn with(h: Hashed, next: Hashed) Hashed {
        if (h.length == 0) return next;
        return .{ .hash = std.hash.XxHash3.hash(h.hash, std.mem.asBytes(&next.hash)), .length = h.length +| next.length };
    }
};

/// Saves it too, if it's asked to.
pub fn hashed(r: *Resources, code: []const u8) Hashed {
    const h: Hashed = .of(code);
    r.save(h.hash, &.{code});
    return h;
}

/// `Hashed.with`, saving both as one.
pub fn joined(r: *Resources, h: Hashed, next: Hashed) Hashed {
    const both = h.with(next);
    if (h.length == 0 or !saving.load(.monotonic)) return both;
    r.codes_lock.lock();
    const parts = [2]?[]const u8{ r.codes.get(h.hash), r.codes.get(next.hash) };
    r.codes_lock.unlock();
    // Never freed before all this is
    if (parts[0]) |first| if (parts[1]) |second| r.save(both.hash, &.{ first, second });
    return both;
}

fn save(r: *Resources, hash: u64, parts: []const []const u8) void {
    if (!saving.load(.monotonic)) return;
    r.codes_lock.lock();
    defer r.codes_lock.unlock();
    const entry = r.codes.getOrPut(r.a, hash) catch return;
    if (entry.found_existing) return;
    entry.value_ptr.* = std.mem.concat(r.a, u8, parts) catch {
        _ = r.codes.remove(hash);
        return;
    };
}

/// Valid as long as this is. Null if it wasn't saved.
pub fn codeOf(r: *Resources, hash: u64) ?[]const u8 {
    r.codes_lock.lock();
    defer r.codes_lock.unlock();
    return r.codes.get(hash);
}

/// Its code would be saved, but it was made before that was asked for.
pub fn lacksCode(r: *Resources, handle: u64, stage: W.ShaderStage) bool {
    if (!saving.load(.monotonic)) return false;
    const hash = blk: {
        r.lock.lockShared();
        defer r.lock.unlockShared();
        break :blk (r.shaders.getPtr(keyOf(handle, stage)) orelse return false).what.hash;
    };
    return r.codeOf(hash) == null;
}

/// One stage of a pipeline.
pub const Part = struct { stage: ?W.ShaderStage, code: Hashed = .{} };

/// Replaces any with the same handle, whatever its stages.
pub fn madePipeline(r: *Resources, handle: u64, parts: []const Part) void {
    if (handle == 0) return;
    r.lock.lock();
    defer r.lock.unlock();
    r.forget(handle);
    for (parts) |part| r.put(handle, part);
}

/// Under `lock`.
fn put(r: *Resources, handle: u64, part: Part) void {
    r.shaders.put(r.a, keyOf(handle, part.stage), .{ .what = .{ .handle = handle, .stage = .from(part.stage), .hash = part.code.hash, .length = part.code.length } }) catch {};
}

/// Under `lock`.
fn forget(r: *Resources, handle: u64) void {
    for (stages) |stage| _ = r.shaders.remove(keyOf(handle, stage));
}

pub fn goneShader(r: *Resources, handle: u64, stage: ?W.ShaderStage) void {
    r.lock.lock();
    defer r.lock.unlock();
    _ = r.shaders.remove(keyOf(handle, stage));
}

/// False if it isn't known.
pub fn usedShader(r: *Resources, handle: u64, stage: ?W.ShaderStage) bool {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const s = r.shaders.getPtr(keyOf(handle, stage)) orelse return false;
    s.used.now(r.frame.load(.monotonic));
    return true;
}

/// Every stage a pipeline could have.
const stages: [std.enums.values(W.ShaderStage).len + 1]?W.ShaderStage = blk: {
    var all: [std.enums.values(W.ShaderStage).len + 1]?W.ShaderStage = undefined;
    for (std.enums.values(W.ShaderStage), all[1..]) |s, *to| to.* = s;
    all[0] = null;
    break :blk all;
};

/// All of a pipeline's. False if it isn't known.
pub fn usedPipeline(r: *Resources, handle: u64) bool {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const frame = r.frame.load(.monotonic);
    var known = false;
    for (stages) |stage| if (r.shaders.getPtr(keyOf(handle, stage))) |s| {
        s.used.now(frame);
        known = true;
    };
    return known;
}

/// As `usedPipeline`, noting one that was made before Wraith came.
pub fn usedOldPipeline(r: *Resources, handle: u64, stage: ?W.ShaderStage) void {
    if (r.usedPipeline(handle)) return;
    r.madePipeline(handle, &.{.{ .stage = stage }});
    _ = r.usedPipeline(handle);
}

pub fn gonePipeline(r: *Resources, handle: u64) void {
    r.lock.lock();
    defer r.lock.unlock();
    r.forget(handle);
}

/// `to` has `from`'s shaders too, as one linked from it has.
pub fn copyPipeline(r: *Resources, from: u64, to: u64) void {
    if (to == 0) return;
    r.lock.lock();
    defer r.lock.unlock();
    for (stages) |stage| {
        var what = (r.shaders.get(keyOf(from, stage)) orelse continue).what;
        what.handle = to;
        r.shaders.put(r.a, keyOf(to, stage), .{ .what = what }) catch {};
    }
}

pub fn drew(r: *Resources) void {
    if (!isOurs()) _ = r.draws.fetchAdd(1, .monotonic);
}

pub fn dispatched(r: *Resources) void {
    if (!isOurs()) _ = r.dispatches.fetchAdd(1, .monotonic);
}

/// A name that lasts as long as this. For one that isn't a literal.
pub fn intern(r: *Resources, name: []const u8) skry.String {
    r.lock.lock();
    defer r.lock.unlock();
    return .from(r.names.intern(name) catch return .empty);
}

/// In `a`.
pub fn listTextures(r: *Resources, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenTexture {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const frame = r.frame.load(.monotonic);
    const out = try a.alloc(W.SeenTexture, r.textures.count());
    var it = r.textures.valueIterator();
    for (out) |*to| {
        const t = it.next().?;
        to.* = t.what;
        to.writes = t.writes.load(.monotonic);
        to.uses = t.used.times.load(.monotonic);
        to.idle = .from(t.used.idle(frame));
        to.draws = .from(r.drawsOf(&t.used));
    }
    return out;
}

/// In `a`.
pub fn listShaders(r: *Resources, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    r.lock.lockShared();
    defer r.lock.unlockShared();
    const frame = r.frame.load(.monotonic);
    const out = try a.alloc(W.SeenShader, r.shaders.count());
    var it = r.shaders.valueIterator();
    for (out) |*to| {
        const s = it.next().?;
        to.* = s.what;
        to.uses = s.used.times.load(.monotonic);
        to.idle = .from(s.used.idle(frame));
        to.draws = .from(r.drawsOf(&s.used));
    }
    return out;
}

const testing = std.testing;

test "what's made, used, written and freed" {
    var r: Resources = .{ .a = testing.allocator, .names = .init(testing.allocator) };
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    r.madeTexture(.{ .handle = 16, .shape = .flat, .size = .{ .width = 64, .height = 32 }, .writes = 1 });
    try testing.expectEqual(null, (try r.listTextures(a))[0].idle.get());
    try testing.expect(r.usedTexture(16) and !r.usedTexture(17));
    r.wroteTexture(16);
    r.wroteTexture(17);
    _ = r.frame.fetchAdd(2, .monotonic);
    const t = (try r.listTextures(a))[0];
    try testing.expectEqual(2, t.writes);
    try testing.expectEqual(1, t.uses);
    try testing.expectEqual(1, t.idle.get());
    // Another at the same address
    r.madeTexture(.{ .handle = 16, .shape = .cube, .size = .{ .width = 8, .height = 8 } });
    try testing.expectEqual(0, (try r.listTextures(a))[0].uses);
    r.goneTexture(16);
    try testing.expectEqual(0, (try r.listTextures(a)).len);

    r.madeShader(5, .vertex, "one");
    r.madeShader(5, .pixel, "two");
    r.copyPipeline(5, 6);
    try testing.expect(r.usedPipeline(6) and !r.usedPipeline(7));
    const all = try r.listShaders(a);
    try testing.expectEqual(4, all.len);
    for (all) |s| try testing.expectEqual(@as(u32, @intFromBool(s.handle == 6)), s.uses);
    try testing.expectEqual(3, all[0].length);
    r.gonePipeline(5);
    r.goneShader(6, .pixel);
    try testing.expectEqual(1, (try r.listShaders(a)).len);

    r.usedOldPipeline(6, null);
    r.usedOldPipeline(8, null);
    try testing.expectEqual(2, (try r.listShaders(a)).len);
    r.madePipeline(6, &.{.{ .stage = .compute, .code = .of("three") }});
    try testing.expectEqual(2, (try r.listShaders(a)).len);

    r.drew();
    r.drew();
    r.dispatched();
    r.endFrame();
    try testing.expectEqual(2, r.last_draws.load(.monotonic));
    try testing.expectEqual(1, r.last_dispatches.load(.monotonic));
    r.endFrame();
    try testing.expectEqual(0, r.last_draws.load(.monotonic));
}
