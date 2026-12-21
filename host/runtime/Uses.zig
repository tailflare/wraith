//! Tracks files using each other's statics and functions. Using one runs its file. If a file ends, the ones using it restart or fail.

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

/// Under the files' lock, as all here is.
all: std.ArrayList(Use) = .empty,

/// One file's of one of another's.
const Use = struct {
    by: *ScriptFile,
    of: *ScriptFile,
    name: []const u8,
    state: State = .asked,

    /// Why it was refused.
    why: []const u8 = "",

    const State = enum {
        /// It's to have begun.
        asked,

        /// Its file has started everything that was wanted.
        seen,
        has,

        /// Its file failed. Not tried again for this run of `by`.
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
    // It stays, as it's still used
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

/// For a console, which keeps nothing running: where `d` is now.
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

/// The running file that has `key`, or null until it's ready to use.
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
        // The older one is from before the file changed
        if (of.order < by.order) {
            files.again(of);
            return null;
        }
        files.again(by);
        why.* = try std.fmt.allocPrint(a, "{s} has changed, running this again", .{of.place.path});
        return error.NotThere;
    }
    // One that waits for this has begun as much of it as it can
    if (!u.waits(of, by, u.all.items.len)) {
        of.ring();
        return null;
    }
    x.state = .has;
    return in;
}

/// The running instance of `of`, if it's ready.
fn readyIn(_: *const Uses, of: ?*ScriptFile) ?*Running {
    const f = of orelse return null;
    const r = f.running orelse return null;
    return if (f.told or f.broken.len > 0 or r.is_ending) null else r;
}

/// Whether `r`'s version of `d` is the same as the one in `u`.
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

/// A type from another file can change without changing the text that names it
fn isAsBig(u: *const Unit, v: usize, t: Unit.TypeId, other: *const Unit, w: usize, x: Unit.TypeId) bool {
    if (u.resolved(t) == .void or other.resolved(x) == .void) return u.resolved(t) == .void and other.resolved(x) == .void;
    return std.meta.eql(u.mem(t, v), other.mem(x, w));
}

/// Whether `f` waits for `on`, or for one that does. `most` is how many there can be between.
fn waits(u: *const Uses, f: *const ScriptFile, on: *const ScriptFile, most: usize) bool {
    if (f == on) return true;
    if (most == 0) return false;
    for (u.all.items) |x| if (x.by == f and (x.state == .asked or x.state == .seen) and u.waits(x.of, on, most - 1)) return true;
    return false;
}

/// Whether `f` uses `of`, or one that does.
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
    };
}

/// Everything wanted from `f` has started, so earlier requests are ready.
pub fn settle(u: *Uses, f: *const ScriptFile) void {
    var any = false;
    for (u.all.items) |*x| if (x.of == f and x.state == .seen) {
        x.state = .has;
        any = true;
    };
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

/// `f` is about to end, so each using it is too: it runs again, or fails if `f` did.
pub fn tell(u: *Uses, f: *ScriptFile, has_failed: bool) void {
    const files = u.filesOf();
    for (u.all.items) |x| if (x.of == f and x.state == .has and x.by != f and !x.by.told) {
        if (x.by.closing) files.end(x.by) else if (has_failed) files.fail(x.by, f.place.path) else files.again(x.by);
    };
}

/// Whether something still uses `f`. With `to_stop`, ignores files that `f` also uses, so cycles can end.
pub fn isHeld(u: *const Uses, f: *const ScriptFile, to_stop: bool) bool {
    for (u.all.items) |x| if (x.of == f and x.state == .has) {
        if (!to_stop or !u.needs(f, x.by, u.all.items.len)) return true;
    };
    return false;
}

/// `f` has ended and uses nothing, unless part of it never ended. Then what it used stays.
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
