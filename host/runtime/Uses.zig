//! Files' uses of each other's statics and functions. When a used file ends, its users restart or fail.

const std = @import("std");
const lang = @import("skry_lang");
const usage = @import("lib_usage");
const Checked = @import("PluginSkry.zig").Checked;
const ScriptFile = @import("ScriptFile.zig");
const ScriptFiles = @import("ScriptFiles.zig");
const Running = ScriptFile.Running;
const Allocator = std.mem.Allocator;
const Unit = lang.Unit;

const Uses = @This();

const gpa = usage.heap.named("scripts");

/// All under the files' lock.
all: std.ArrayList(Use) = .empty,

const Use = struct {
    by: *ScriptFile,
    of: *ScriptFile,
    name: []const u8,
    state: State = .asked,

    why: []const u8 = "",

    const State = enum {
        /// Not started yet.
        asked,

        /// The file started everything wanted.
        seen,

        has,

        /// The file failed. Not tried again for this run of `by`.
        refused,
    };

    fn free(x: Use) void {
        gpa.free(x.name);
        gpa.free(x.why);
    }
};

pub const Error = error{ OutOfMemory, NotThere };

pub fn deinit(u: *Uses) void {
    for (u.all.items) |x| x.free();
    u.all.deinit(gpa);
}

fn filesOf(u: *Uses) *ScriptFiles {
    return @alignCast(@fieldParentPtr("uses", u));
}

/// Finds `d` in another file of the plugin, running that file if needed. Parks until ready. Any thread.
pub fn find(u: *Uses, r: *Running, d: *const Unit.Decl, a: Allocator, why: *[]const u8) Error!usize {
    {
        r.lock.lock();
        defer r.lock.unlock();
        if (r.others.get(d.name)) |at| return at;
    }
    const files = u.filesOf();
    const path = r.checked.unit.files[d.source.file].path;
    const key = try (ScriptFile.Place{ .plugin = r.file.place.plugin, .path = path }).keyIn(a);
    const in = while (true) {
        const seen = files.changed.load(.acquire);
        if (try u.look(r, d, key, a, why)) |in| break in;
        files.wait(seen, false) catch unreachable;
    };
    // In use, so `in` can't go away
    const at = in.located(d.name) orelse 0;
    if (at == 0) {
        why.* = try in.whyNot(a, d.name);
        return error.NotThere;
    }
    if (d.kind == .static) {
        r.lock.lock();
        defer r.lock.unlock();
        try r.others.put(gpa, d.name, at);
    }
    return at;
}

/// Where `d` is now, for a console. Doesn't keep its file running.
pub fn peek(u: *Uses, c: *const Checked, d: *const Unit.Decl, plugin: []const u8, a: Allocator, why: *[]const u8) Error!usize {
    const files = u.filesOf();
    if (d.source.file >= c.inputs.len) {
        why.* = try std.fmt.allocPrint(a, "{s} isn't in the plugin's own files", .{d.name});
        return error.NotThere;
    }
    const in = c.inputs[d.source.file];
    const key = try (ScriptFile.Place{ .plugin = plugin, .path = in.path }).keyIn(a);
    files.lock.lock();
    defer files.lock.unlock();
    const r = u.readyIn(files.named(key)) orelse {
        why.* = try std.fmt.allocPrint(a, "{s} isn't running, and {s} is in it", .{ in.path, d.name });
        return error.NotThere;
    };
    if (!isSame(r, &c.unit.?, c.variant.?, d)) {
        why.* = try std.fmt.allocPrint(a, "{s} has changed since it ran", .{in.path});
        return error.NotThere;
    }
    const at = r.located(d.name) orelse 0;
    if (at == 0) why.* = try r.whyNot(a, d.name);
    return if (at == 0) error.NotThere else at;
}

/// Null until the file is ready to use.
fn look(u: *Uses, r: *Running, d: *const Unit.Decl, key: []const u8, a: Allocator, why: *[]const u8) Error!?*Running {
    const files = u.filesOf();
    const by = r.file;
    files.lock.lock();
    defer files.lock.unlock();
    const at = for (u.all.items, 0..) |x, i| {
        if (x.by == by and std.mem.eql(u8, x.name, d.name)) break i;
    } else null;
    if (at) |i| switch (u.all.items[i].state) {
        .has => return u.all.items[i].of.running.?,
        .refused => {
            why.* = try a.dupe(u8, u.all.items[i].why);
            return error.NotThere;
        },
        .asked, .seen => {},
    };
    if (by.told or by.broken.len > 0 or by.closing or r.is_ending) {
        if (at) |i| u.all.swapRemove(i).free();
        why.* = "it's stopping";
        return error.NotThere;
    }
    const of = if (at) |i| u.all.items[i].of else try files.made(key);
    const x = if (at) |i| &u.all.items[i] else blk: {
        try u.all.ensureUnusedCapacity(gpa, 1);
        const name = try gpa.dupe(u8, d.name);
        u.all.appendAssumeCapacity(.{ .by = by, .of = of, .name = name });
        break :blk &u.all.items[u.all.items.len - 1];
    };
    const in = u.readyIn(of) orelse {
        try files.start(of);
        return null;
    };
    if (!isSame(in, r.checked.unit, r.checked.variant, d)) {
        // The older file ran before the change
        if (of.order < by.order) {
            files.again(of);
            return null;
        }
        files.again(by);
        why.* = try std.fmt.allocPrint(a, "{s} has changed, running this again", .{of.place.path});
        return error.NotThere;
    }
    // Files waiting for each other can't start any further
    if (!u.waits(of, by, u.all.items.len)) {
        of.ring();
        return null;
    }
    x.state = .has;
    return in;
}

fn readyIn(_: *const Uses, of: ?*ScriptFile) ?*Running {
    const f = of orelse return null;
    const r = f.running orelse return null;
    return if (f.told or f.broken.len > 0 or r.is_ending) null else r;
}

/// Whether `r` and `u` have the same version of `d`.
fn isSame(r: *const Running, u: *const Unit, variant: usize, d: *const Unit.Decl) bool {
    const mine = r.checked.unit;
    const index = r.skry.?.file() orelse return false;
    if (!std.mem.eql(u8, mine.files[index].source, u.files[d.source.file].source)) return false;
    const x = mine.decl(mine.find(d.name) orelse return false);
    switch (d.kind) {
        .static => |s| return x.kind == .static and isAsBig(mine, r.checked.variant, x.kind.static.type, u, variant, s.type),
        .function => |f| {
            if (x.kind != .function) return false;
            const sig = x.kind.function.signature;
            if (sig.params.len != f.signature.params.len) return false;
            for (sig.params, f.signature.params) |p, q| if (!isAsBig(mine, r.checked.variant, p.type, u, variant, q.type)) return false;
            return isAsBig(mine, r.checked.variant, sig.ret, u, variant, f.signature.ret);
        },
        else => return false,
    }
}

/// Compares layouts too, as a type can change and keep its name.
fn isAsBig(u: *const Unit, v: usize, t: Unit.TypeId, other: *const Unit, w: usize, x: Unit.TypeId) bool {
    if (u.resolved(t) == .void or other.resolved(x) == .void) return u.resolved(t) == .void and other.resolved(x) == .void;
    return std.meta.eql(u.mem(t, v), other.mem(x, w));
}

/// Directly, or through at most `most` other files.
fn waits(u: *const Uses, f: *const ScriptFile, on: *const ScriptFile, most: usize) bool {
    if (f == on) return true;
    if (most == 0) return false;
    for (u.all.items) |x| if (x.by == f and (x.state == .asked or x.state == .seen) and u.waits(x.of, on, most - 1)) return true;
    return false;
}

/// Directly, or through at most `most` other files.
fn needs(u: *const Uses, f: *const ScriptFile, of: *const ScriptFile, most: usize) bool {
    if (f == of) return true;
    if (most == 0) return false;
    for (u.all.items) |x| if (x.by == f and x.state != .refused and u.needs(x.of, of, most - 1)) return true;
    return false;
}

/// Whether any file uses `f` or is about to.
pub fn isUsed(u: *const Uses, f: *const ScriptFile) bool {
    for (u.all.items) |x| if (x.of == f and x.state != .refused) return true;
    return false;
}

/// Adds the groups that `r` uses to `wanted`, unless they're inside a tweak.
pub fn want(u: *Uses, r: *const Running, wanted: []bool) void {
    for (u.all.items) |*x| if (x.of == r.file and x.state != .refused and x.by.broken.len == 0) {
        if (x.state == .asked) x.state = .seen;
        const entries = r.defined.entries;
        const inner = r.entryRound(x.name) orelse continue;
        var at: ?u32 = inner;
        const is_off = while (at) |e| : (at = entries[e].parent) {
            if (entries[e].kind != .group) break true;
        } else false;
        if (is_off) continue;
        at = inner;
        while (at) |e| : (at = entries[e].parent) wanted[e] = true;
    }
}

/// Everything wanted from `f` has started, so earlier requests are ready.
pub fn settle(u: *Uses, f: *const ScriptFile) void {
    var any = false;
    for (u.all.items) |*x| if (x.of == f and x.state == .seen) {
        x.state = .has;
        any = true;
    }
    if (any) u.filesOf().moved();
}

/// Marks `f` or its group `entry` as failed, along with everything waiting on it.
pub fn refuse(u: *Uses, f: *const ScriptFile, r: ?*const Running, entry: ?u32, why: []const u8) void {
    for (u.all.items) |*x| {
        if (x.of != f or x.state == .refused) continue;
        if (entry) |e| {
            const at = r.?.entryRound(x.name) orelse continue;
            if (at != e and !r.?.defined.isIn(at, e)) continue;
        }
        if (x.state == .has) {
            if (entry != null and x.by != f) u.filesOf().fail(x.by, f.place.path);
            continue;
        }
        x.state = .refused;
        x.why = gpa.dupe(u8, why) catch "";
    }
    u.filesOf().moved();
}

/// `f` is about to end. Its users run again, or fail if `f` failed.
pub fn tell(u: *Uses, f: *ScriptFile, has_failed: bool) void {
    const files = u.filesOf();
    for (u.all.items) |x| if (x.of == f and x.state == .has and x.by != f and !x.by.told) {
        if (x.by.closing) files.end(x.by) else if (has_failed) files.fail(x.by, f.place.path) else files.again(x.by);
    }
}

/// Whether something still uses `f`. With `to_stop`, ignores files that `f` also uses, so cycles can end.
pub fn isHeld(u: *const Uses, f: *const ScriptFile, to_stop: bool) bool {
    for (u.all.items) |x| if (x.of == f and x.state == .has) {
        if (!to_stop or !u.needs(f, x.by, u.all.items.len)) return true;
    }
    return false;
}

/// `f` ended and uses nothing now. If part of it is stuck, files it used stay loaded.
pub fn drop(u: *Uses, f: *const ScriptFile, is_stuck: bool) void {
    var i: usize = 0;
    while (i < u.all.items.len) {
        if (u.all.items[i].by != f) {
            i += 1;
            continue;
        }
        const x = u.all.swapRemove(i);
        if (is_stuck and x.state == .has) x.of.running.?.is_stuck = true;
        x.of.ring();
        x.free();
    }
}
