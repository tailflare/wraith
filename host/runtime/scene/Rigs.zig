//! Bones that tools don't show: those the rig or player hides, and a Maya scene's cameras.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const PluginScene = @import("PluginScene.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Rigs = @This();

a: std.mem.Allocator,

/// Guards everything below.
lock: os.sync.Mutex = .{},

/// What the player chose, by `keyOf`.
said: std.array_hash_map.Auto(u64, Said) = .empty,

setting: ?W.Setting(W.HiddenBones) = null,
changes: Skry.Owned = .none,

const Said = struct { rig: []const u8, bone: []const u8, hidden: bool };

/// Maya adds these to every scene. Only hidden together, as a game can have its own `top`.
const mayas = [_][]const u8{ "persp", "top", "front", "side" };

pub fn deinit(r: *Rigs) void {
    r.clear();
    r.said.deinit(r.a);
}

/// Uses Wraith's own plugin. Call `stop` before it's freed.
pub fn start(r: *Rigs, api: W.Api) void {
    const setting = api.settings().of(W.HiddenBones);
    r.heard(setting.get());
    r.changes = setting.changed(.init(r, heard));
    r.lock.lock();
    defer r.lock.unlock();
    r.setting = setting;
}

pub fn stop(r: *Rigs) void {
    r.changes.drop();
    r.changes = .none;
    r.lock.lock();
    defer r.lock.unlock();
    r.setting = null;
}

fn clear(r: *Rigs) void {
    for (r.said.values()) |x| r.free(x);
    r.said.clearRetainingCapacity();
}

fn free(r: *Rigs, x: Said) void {
    r.a.free(x.rig);
    r.a.free(x.bone);
}

fn heard(r: *Rigs, now: W.HiddenBones) void {
    r.lock.lock();
    defer r.lock.unlock();
    r.clear();
    for (now.said.slice()) |*x| r.put(x.rig.slice(), x.bone.slice(), x.hidden) catch return std.log.warn("out of memory for the hidden bones", .{});
}

fn put(r: *Rigs, rig: []const u8, bone: []const u8, hidden: bool) error{OutOfMemory}!void {
    const at = try r.said.getOrPut(r.a, keyOf(rig, bone));
    if (at.found_existing) {
        at.value_ptr.hidden = hidden;
        return;
    }
    errdefer r.said.swapRemoveAt(at.index);
    const text = try r.a.dupe(u8, rig);
    errdefer r.a.free(text);
    at.value_ptr.* = .{ .rig = text, .bone = try r.a.dupe(u8, bone), .hidden = hidden };
}

fn keyOf(rig: []const u8, bone: []const u8) u64 {
    var h: std.hash.Wyhash = .init(rig.len);
    h.update(rig);
    h.update(bone);
    return h.final();
}

/// An entity's bones and rig, from a view.
const Seen = struct {
    bones: []const W.Bone,
    rig: ?*const W.Rig,

    fn of(p: *PluginScene, v: W.SceneView, entity: W.EntityId) ?Seen {
        const scene: W.Scene = .from(p);
        const bones = (scene.components(W.Skeleton).read(v, entity) orelse return null).bones.slice();
        return .{ .bones = bones, .rig = scene.components(W.Rig).read(v, entity) };
    }

    fn name(s: *const Seen) []const u8 {
        return if (s.rig) |x| x.name.slice() else "";
    }

    fn find(s: *const Seen, bone: []const u8) ?usize {
        return for (s.bones, 0..) |*b, i| {
            if (std.mem.eql(u8, b.name.slice(), bone)) break i;
        } else null;
    }

    /// Those hidden by default, in `a`.
    fn usual(s: *const Seen, a: std.mem.Allocator) error{OutOfMemory}![]bool {
        const out = try a.alloc(bool, s.bones.len);
        @memset(out, false);
        if (s.find(mayas[0]) != null) for (mayas) |x| if (s.find(x)) |i| {
            out[i] = true;
        }
        if (s.rig) |rig| for (rig.bones.slice()) |*x| if (x.hidden) if (s.find(x.name.slice())) |i| {
            out[i] = true;
        }
        return out;
    }
};

/// Like `SceneView.hiddenBones`, in `a`. `guard` is for `a`. Don't hold it while reading `v`.
pub fn hiddenIn(r: *Rigs, p: *PluginScene, v: W.SceneView, a: std.mem.Allocator, guard: *os.sync.Mutex, entity: W.EntityId) error{OutOfMemory}![]const W.PartId {
    const s = Seen.of(p, v, entity) orelse return &.{};
    guard.lock();
    defer guard.unlock();
    r.lock.lock();
    defer r.lock.unlock();
    var out: std.ArrayList(W.PartId) = .empty;
    for (s.bones, try s.usual(a)) |*b, usual| {
        const said = if (r.said.count() > 0) r.said.get(keyOf(s.name(), b.name.slice())) else null;
        if (if (said) |x| x.hidden else usual) try out.append(a, b.id);
    }
    return out.items;
}

/// Like `Scene.hideBone`.
pub fn hide(r: *Rigs, p: *PluginScene, entity: W.EntityId, part: W.PartId, hides: bool) error{ OutOfMemory, NotFound }!void {
    const v = p.view();
    if (v.table == null) return error.OutOfMemory;
    defer v.drop();
    const s = Seen.of(p, v, entity) orelse return error.NotFound;
    const at = for (s.bones, 0..) |*b, i| {
        if (b.id == part) break i;
    } else return error.NotFound;
    const bone = s.bones[at].name.slice();
    var arena: std.heap.ArenaAllocator = .init(r.a);
    defer arena.deinit();
    const usual = (try s.usual(arena.allocator()))[at];
    const setting, const all = blk: {
        r.lock.lock();
        defer r.lock.unlock();
        if (usual != hides) try r.put(s.name(), bone, hides) else if (r.said.fetchSwapRemove(keyOf(s.name(), bone))) |was| r.free(was.value);
        const all = try arena.allocator().alloc(W.HiddenBone, r.said.count());
        for (all, r.said.values()) |*to, x| to.* = .{ .rig = .from(try arena.allocator().dupe(u8, x.rig)), .bone = .from(try arena.allocator().dupe(u8, x.bone)), .hidden = x.hidden };
        break :blk .{ r.setting, all };
    };
    if (setting) |x| x.set(.{ .said = .from(all) });
}
