//! Writes to game memory, each with undo. Writable memory is written directly.
//! Read-only memory, like code, gets a patch, removed by `restore` or when the workbench unloads.
//! Overlapping or touching byte patches merge into one. Asm patches stay separate.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const bytes_ = @import("bytes.zig");
const units = @import("../units.zig");
const Shared = @import("../Shared.zig");
const Workbench = @import("wraith_workbench").Wraith.Workbench;
const W = wraith.Wraith;
const skry = wraith.skry;
const Part = Workbench.PatchPart;

const Patches = @This();

a: std.mem.Allocator,
api: W.Api,

/// Goes up when they change, so views read again.
changes: atomic.Value(u32) = .init(0),

/// Guards everything below, as undo can run on any thread.
lock: std.Io.Mutex = .init,
all: std.ArrayList(One) = .empty,

/// Undo handlers for those, and for direct writes.
handling: [2]wraith.Skry.Owned = @splat(.none),

/// How many changes there have been, to tell them apart in the history.
count: u64 = 0,

/// Where a run of bytes typed one after another started, where it's got to and when.
run: struct { start: usize = 0, end: usize = 0, at: u64 = 0 } = .{},

/// The place of the last undo or redo, until it's shown.
undone: ?Where = null,

pub const Where = struct { address: usize, size: usize, is_asm: bool };

const io = std.Io.Threaded.global_single_threaded.io();

/// A byte typed later than this after the last one starts a new step.
const pause = std.time.ns_per_s;

/// As stored in the history, so it can be applied again.
const One = struct {
    part: Part,
    patch: W.Patch,

    fn on(x: *const One, start: usize, size: usize) bool {
        return x.part.address < start +| size and start < x.part.address + x.part.size;
    }

    fn touches(x: *const One, start: usize, size: usize) bool {
        return x.part.address <= start +| size and start <= x.part.address + x.part.size;
    }

    /// It can be in its own code, so it's never merged with another.
    fn isAsm(x: *const One) bool {
        return x.part.source.len > 0;
    }
};

pub const Error = error{ OutOfMemory, AsmThere, NotAsLeft } || W.CodeError.Error || W.MemoryError.Error;

pub fn deinit(p: *Patches) void {
    for (p.handling) |x| if (x.table != null) x.drop();
    for (p.all.items) |x| p.end(x);
    p.all.deinit(p.a);
}

fn end(p: *Patches, x: One) void {
    x.patch.drop();
    p.free(x.part);
}

fn free(p: *Patches, x: Part) void {
    p.a.free(x.bytes.slice());
    p.a.free(x.source.slice());
}

/// Writes `bytes` typed in a hex view at `address`: directly if that's writable, or else as a patch.
pub fn write(p: *Patches, address: usize, bytes: []const u8) Error!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    try p.put(address, bytes, true);
    // Bytes typed in a row are merged
    const now = units.nanos(p.api);
    const goes_on = p.run.end == address and now -| p.run.at < pause;
    p.run = .{ .start = if (goes_on) p.run.start else address, .end = address +| bytes.len, .at = now };
    p.step("Write bytes at", p.run.start, goes_on);
}

/// Likewise, for a value typed somewhere else, as a step called `title`.
pub fn set(p: *Patches, title: []const u8, address: usize, bytes: []const u8) Error!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    try p.put(address, bytes, false);
    p.api.history().step(.from(title));
}

/// Under the lock, as what follows `takeUndone` is.
fn put(p: *Patches, address: usize, bytes: []const u8, in_hex: bool) Error!void {
    p.handle();
    const memory = p.api.memory();
    const region = try memory.regionAt(address).get();
    if (!region.writable) return p.patch(address, bytes, in_hex);
    const was = try p.a.alloc(u8, bytes.len);
    defer p.a.free(was);
    try memory.read(address, .from(was)).check();
    try memory.write(address, .from(bytes)).check();
    p.api.history().changes(Workbench.WrittenAt, Workbench.WrittenBytes).changed(.{ .address = address, .inHex = in_hex }, .from(Workbench.WrittenBytes{ .bytes = .from(was) }), .from(Workbench.WrittenBytes{ .bytes = .from(bytes) }));
}

fn step(p: *Patches, what: []const u8, address: usize, goes_on: bool) void {
    var buf: [64]u8 = undefined;
    const title: skry.String = .from(std.fmt.bufPrint(&buf, "{s} {X}", .{ what, address }) catch unreachable);
    const history = p.api.history();
    if (goes_on) history.join(title) else history.step(title);
}

fn patch(p: *Patches, address: usize, bytes: []const u8, in_hex: bool) Error!void {
    var from = address;
    var to = address + bytes.len;
    for (p.all.items) |*x| if (x.touches(from, to - from)) {
        if (x.isAsm()) {
            if (x.on(address, bytes.len)) return error.AsmThere;
            continue;
        }
        from = @min(from, x.part.address);
        to = @max(to, x.part.address + x.part.size);
    };
    const now = try p.a.alloc(u8, to - from);
    defer p.a.free(now);
    try p.api.memory().read(from, .from(now)).check();
    @memcpy(now[address - from ..][0..bytes.len], bytes);
    // Take out the ones it's merged with first
    var out: std.ArrayList(Part) = .empty;
    defer out.deinit(p.a);
    for (p.all.items) |*x| if (!x.isAsm() and x.part.address >= from and x.part.address + x.part.size <= to) try out.append(p.a, x.part);
    return p.change(out.items, &.{.{ .address = from, .size = @intCast(to - from), .bytes = .from(now), .source = .empty }}, "", in_hex);
}

/// Writes asm over the `size` bytes at `address`, which must be whole instructions. Jumps to new code if it doesn't fit. `there` is the current code, unless our own patches are there, which are removed first.
pub fn writeAsm(p: *Patches, address: usize, size: usize, source: []const u8, there: []const u8) Error!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.handle();
    const out = try p.partsOn(address, size);
    defer p.a.free(out);
    const expect = try bytes_.say(p.a, there);
    defer p.a.free(expect);
    try p.change(out, &.{.{ .address = address, .size = @intCast(size), .bytes = .empty, .source = .from(source) }}, if (out.len > 0) "" else expect, true);
    p.step("Write asm at", address, false);
}

/// Removes the ones on the `size` bytes at `address`.
pub fn restore(p: *Patches, address: usize, size: usize) Error!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.handle();
    const out = try p.partsOn(address, size);
    defer p.a.free(out);
    if (out.len == 0) return;
    try p.change(out, &.{}, "", true);
    p.step("Restore original at", address, false);
}

pub fn any(p: *Patches, address: usize, size: usize) bool {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    for (p.all.items) |*x| if (x.on(address, size)) return true;
    return false;
}

/// Returns each undo or redo once.
pub fn takeUndone(p: *Patches) ?Where {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    defer p.undone = null;
    return p.undone;
}

// What follows is under the lock

fn partsOn(p: *Patches, address: usize, size: usize) error{OutOfMemory}![]Part {
    var out: std.ArrayList(Part) = .empty;
    errdefer out.deinit(p.a);
    for (p.all.items) |*x| if (x.on(address, size)) try out.append(p.a, x.part);
    return out.toOwnedSlice(p.a);
}

/// Replaces `out`, which must be applied, with `in`, as part of the next step. `expect` is as in `PatchOptions`.
fn change(p: *Patches, out: []const Part, in: []const Part, expect: []const u8, in_hex: bool) Error!void {
    // Theirs go with them
    const copy = try p.a.alloc(Part, out.len);
    defer p.a.free(copy);
    var n: usize = 0;
    defer for (copy[0..n]) |x| p.free(x);
    for (out) |x| {
        copy[n] = try p.copied(x);
        n += 1;
    }
    try p.swap(copy, in, expect);
    p.count += 1;
    p.api.history().changes(Workbench.PatchChange, Workbench.PatchParts).changed(.{ .number = p.count, .inHex = in_hex }, .from(Workbench.PatchParts{ .all = .from(copy) }), .from(Workbench.PatchParts{ .all = .from(in) }));
}

fn copied(p: *Patches, x: Part) error{OutOfMemory}!Part {
    const bytes = try p.a.dupe(u8, x.bytes.slice());
    errdefer p.a.free(bytes);
    return .{ .address = x.address, .size = x.size, .bytes = .from(bytes), .source = .from(try p.a.dupe(u8, x.source.slice())) };
}

/// Takes `out` out and puts `in` in. If one fails, nothing changes.
fn swap(p: *Patches, out: []const Part, in: []const Part, expect: []const u8) Error!void {
    for (out) |x| if (p.find(x) == null) return error.NotAsLeft;
    _ = p.changes.fetchAdd(1, .monotonic);
    for (out) |x| p.end(p.all.swapRemove(p.find(x).?));
    for (in, 0..) |x, i| p.make(x, expect) catch |err| {
        for (in[0..i]) |made| p.end(p.all.swapRemove(p.find(made).?));
        for (out) |was| p.make(was, "") catch {};
        return err;
    };
}

fn find(p: *const Patches, x: Part) ?usize {
    for (p.all.items, 0..) |*one, i| {
        const is = one.part;
        if (is.address == x.address and is.size == x.size and std.mem.eql(u8, is.bytes.slice(), x.bytes.slice()) and std.mem.eql(u8, is.source.slice(), x.source.slice())) return i;
    }
    return null;
}

fn make(p: *Patches, x: Part, expect: []const u8) Error!void {
    try p.all.ensureUnusedCapacity(p.a, 1);
    const part = try p.copied(x);
    errdefer p.free(part);
    const code = p.api.code();
    const made = try (if (x.source.len > 0) code.patch(x.address, x.source, .{ .size = x.size, .expect = .from(expect) }) else code.patchBytes(x.address, x.bytes, .empty)).get();
    p.all.appendAssumeCapacity(.{ .part = part, .patch = made });
}

/// How they're undone, from the first on.
fn handle(p: *Patches) void {
    if (p.handling[0].table != null) return;
    const history = p.api.history();
    p.handling = .{
        history.changes(Workbench.PatchChange, Workbench.PatchParts).handle(.init(p, putPatches)),
        history.changes(Workbench.WrittenAt, Workbench.WrittenBytes).handle(.init(p, putBytes)),
    };
}

/// Any thread.
fn putPatches(p: *Patches, of: Workbench.PatchChange, from: skry.Opt(Workbench.PatchParts), to: skry.Opt(Workbench.PatchParts)) void {
    const out = from.get().?.all.slice();
    const in = to.get().?.all.slice();
    const one = if (in.len > 0) in[0] else out[0];
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.swap(out, in, "") catch |err| return p.failed(one.address, err);
    if (of.inHex) p.undone = .{ .address = one.address, .size = one.size, .is_asm = one.source.len > 0 };
}

/// Any thread. Bytes the game changed since are left alone.
fn putBytes(p: *Patches, of: Workbench.WrittenAt, from: skry.Opt(Workbench.WrittenBytes), to: skry.Opt(Workbench.WrittenBytes)) void {
    const left = from.get().?.bytes.slice();
    const bytes = to.get().?.bytes;
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.writeBack(of.address, left, bytes) catch |err| return p.failed(of.address, err);
    if (of.inHex) p.undone = .{ .address = of.address, .size = bytes.len, .is_asm = false };
}

fn writeBack(p: *Patches, address: usize, left: []const u8, to: skry.ConstSlice(u8)) Error!void {
    const memory = p.api.memory();
    const now = try p.a.alloc(u8, left.len);
    defer p.a.free(now);
    try memory.read(address, .from(now)).check();
    if (!std.mem.eql(u8, now, left)) return error.NotAsLeft;
    try memory.write(address, to).check();
}

fn failed(p: *Patches, address: usize, err: Error) void {
    var buf: [32]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "Memory at {X}", .{address}) catch unreachable;
    _ = p.api.toasts().push(.{ .kind = .failure, .title = .from(title), .text = .from(Shared.whyFrom(p.api, err)) });
}
