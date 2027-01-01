//! A patch that jumps through a cell, or a function pointer, with a chain of hooks. One store switches hooks.

const Target = @This();

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const atomic = os.atomic;
const relocate = asm_.relocate;
const Hook = @import("Hook.zig");
const gate = @import("gate.zig");
const returns = @import("returns.zig");

const log = std.log.scoped(.hook);

/// Code, for function, mid and inject hooks, or a function pointer.
pub const Kind = enum { code, slot };

kind: Kind,
address: usize,
id: u64 = 0,

/// The newest hook's stub, or `bottom` if there are none.
cell: *atomic.Value(usize),

/// The end of the chain: the trampoline, or what the slot held.
bottom: usize,

/// Oldest first.
hooks: std.ArrayList(*Hook) = .empty,

/// Removed hooks whose calls haven't finished, and may still reach its code.
leaving: std.ArrayList(*Hook) = .empty,

/// Just past the code, or in the trampoline if the patch covered more.
resume_addr: usize = 0,

/// For code, laid out as `[lead | jump through cell | cell | trampoline]`.
place: ?mem.Placement = null,

claimed: ?*mem.claims.Claim = null,
patch_len: u8 = 0,
stolen_len: u8 = 0,
patch_bytes: [asm_.max_jmp_len]u8 = @splat(0),
original_bytes: [relocate.max_stolen_bytes]u8 = @splat(0),

/// Room for the lead, the jump and the cell, before the trampoline.
const head_room = 32;

const jump_offset = gate.lead.len;
const cell_offset = std.mem.alignForward(usize, jump_offset + asm_.jmp_through_len, @sizeOf(usize));
const Head = [jump_offset + asm_.jmp_through_len]u8;

fn headAt(base: usize) ?Head {
    return gate.lead ++ (asm_.encodeJmpThrough(base + jump_offset, base + cell_offset) orelse return null);
}

/// Prepares a patch of at least `replace` bytes, through a cell that leads to the original. `patch` applies it.
pub fn createCode(gpa: std.mem.Allocator, address: usize, replace: u8, owner: []const u8) !*Target {
    if (!mem.isReadable(address, 1)) return error.InvalidAddress;
    var place, const rel = moveOut(address, replace, false, owner) catch |err| switch (err) {
        // Some code can't run far away, or has no room for a long jump
        error.UnsupportedInstruction, error.FunctionTooSmall => moveOut(address, replace, true, owner) catch return err,
        else => return err,
    };
    errdefer place.free();
    const base = @intFromPtr(place.code.ptr);
    const tramp = base + head_room;
    const targeted = if (replace > 0) replace else rel.firstLen();
    const resume_offset = rel.after(targeted) orelse return error.SplitsInstruction;
    place.code[0..@sizeOf(Head)].* = headAt(base) orelse return error.OutOfReach;
    const cell: *atomic.Value(usize) = @ptrCast(@alignCast(place.code[cell_offset..].ptr));
    cell.store(base + head_room, .release);
    // Last, since it fills in any relay
    const jump = try place.link(address, base);

    const t = try gpa.create(Target);
    errdefer gpa.destroy(t);
    t.* = .{
        .kind = .code,
        .address = address,
        .cell = cell,
        .bottom = tramp,
        .resume_addr = if (targeted == rel.stolen_len) address + rel.stolen_len else tramp + resume_offset,
        .place = place,
        .patch_len = jump.len,
        .stolen_len = rel.stolen_len,
        .patch_bytes = jump.bytes,
        .original_bytes = rel.original_bytes,
    };
    return t;
}

/// Allocates its code and moves the instructions the patch covers there.
fn moveOut(address: usize, replace: u8, only_near: bool, owner: []const u8) !struct { mem.Placement, relocate.RelocateResult } {
    var place = try mem.Placement.place(.{ .target = address, .code = head_room + trampolineRoom(address, replace), .only_near = only_near, .owner = owner });
    errdefer place.free();
    return .{ place, try relocate.buildTrampoline(address, @max(place.jumpLen(), replace), @intFromPtr(place.code.ptr) + head_room, place.code[head_room..]) };
}

/// A target for the function pointer at `address`. Hooks replace the pointer.
pub fn createSlot(gpa: std.mem.Allocator, address: usize) !*Target {
    if (address % @alignOf(usize) != 0) return error.MisalignedPointer;
    if (!os.memory.isReadable(address, @sizeOf(usize))) return error.InvalidAddress;
    const cell: *atomic.Value(usize) = @ptrFromInt(address);
    const held = cell.load(.acquire);
    if (held == 0) return error.InvalidAddress;
    const t = try gpa.create(Target);
    t.* = .{ .kind = .slot, .address = address, .cell = cell, .bottom = held };
    return t;
}

pub fn head(t: *const Target) usize {
    return t.cell.load(.acquire);
}

/// `error.TargetModified` if a slot doesn't hold `old`, as someone else changed it.
pub fn setHead(t: *Target, old: usize, new: usize) !void {
    switch (t.kind) {
        .code => t.cell.store(new, .release),
        .slot => if (!try os.memory.swapPointer(t.address, old, new)) return error.TargetModified,
    }
}

/// Frees a target whose patch was never applied.
pub fn discard(t: *Target, gpa: std.mem.Allocator) void {
    if (t.place) |*place| place.free();
    if (t.claimed) |c| mem.claims.drop(c);
    t.hooks.deinit(gpa);
    t.leaving.deinit(gpa);
    gpa.destroy(t);
}

/// Call once it has no hooks. False if it has to stay patched, with nothing freed.
pub fn destroy(t: *Target, gpa: std.mem.Allocator) bool {
    std.debug.assert(t.hooks.items.len == 0);
    if (t.place != null and !t.unpatch()) return false;
    defer gpa.destroy(t);
    t.hooks.deinit(gpa);
    t.leaving.deinit(gpa);
    if (t.claimed) |c| mem.claims.drop(c);
    if (t.place) |*place| {
        var guard = t.freezeLeft() catch |err| {
            log.err("Couldn't safely free the hook code for 0x{x} ({}), leaking it", .{ t.address, err });
            return true;
        };
        const restored = place.unlink();
        guard.deinit();
        place.free();
        if (!restored) log.warn("Couldn't restore the code cave for 0x{x}", .{t.address});
    }
    return true;
}

pub fn patchedRange(t: *const Target) os.freeze.CodeRange {
    return .{ .start = t.address, .len = if (t.kind == .slot) @sizeOf(usize) else t.stolen_len };
}

/// Its code and any relay.
pub fn placedRanges(t: *const Target) [2]os.freeze.CodeRange {
    const p = t.place orelse return @splat(.{ .start = 0, .len = 0 });
    return .{
        .{ .start = @intFromPtr(p.code.ptr), .len = p.code.len },
        .{ .start = p.relay, .len = if (p.relay != 0) asm_.jmp_through_len else 0 },
    };
}

/// Patches a function. Don't log, allocate or lock here, as other threads are frozen.
pub fn patch(t: *Target) !void {
    const unlocked = try os.memory.unlockCode(t.address, t.patch_len);
    defer unlocked.lock();
    var guard = try t.freezePatched();
    defer guard.deinit();
    if (!std.mem.eql(u8, t.bytes(t.stolen_len), t.original_bytes[0..t.stolen_len])) return error.TargetModified;
    unlocked.write(t.address, t.patch_bytes[0..t.patch_len]);
}

/// False if its code has to stay, like when someone else patched it. The cell still leads to the original.
fn unpatch(t: *Target) bool {
    var ours = true;
    {
        const unlocked = os.memory.unlockCode(t.address, @max(t.patch_len, t.stolen_len)) catch |err| return t.stuck(err);
        defer unlocked.lock();
        var guard = t.freezePatched() catch |err| return t.stuck(err);
        defer guard.deinit();
        if (t.isIntact()) {
            unlocked.write(t.address, t.original_bytes[0..t.stolen_len]);
        } else ours = false;
    }
    if (!ours) log.info("Something else hooks through 0x{x}, so it stays patched", .{t.address});
    return ours;
}

fn stuck(t: *const Target, err: anyerror) bool {
    log.warn("Couldn't unpatch the hook at 0x{x} ({}), leaving it", .{ t.address, err });
    return false;
}

/// All jumps to the cell are still as we wrote them: in the function, any relay and our code.
fn isIntact(t: *const Target) bool {
    const place = &t.place.?;
    return std.mem.eql(u8, t.bytes(t.patch_len), t.patch_bytes[0..t.patch_len]) and
        place.isRelayIntact() and std.mem.eql(u8, place.code[0..@sizeOf(Head)], &headAt(@intFromPtr(place.code.ptr)).?);
}

fn bytes(t: *const Target, len: usize) []const u8 {
    const at: [*]const u8 = @ptrFromInt(t.address);
    return at[0..len];
}

/// Freezes other threads once none are partway through the patched bytes. Being at the first byte is fine.
fn freezePatched(t: *const Target) !os.freeze.Frozen {
    const patched = t.patchedRange();
    return os.freeze.threads(std.heap.page_allocator, .{
        .executing = &.{.{ .start = patched.start + 1, .len = patched.len - 1 }},
    });
}

/// Freezes other threads once none are in our code or will return to it.
fn freezeLeft(t: *const Target) !os.freeze.Frozen {
    const placed = t.placedRanges();
    const back = returns.in(t.place.?.code[head_room..]);
    return os.freeze.threads(std.heap.page_allocator, .{
        .executing = &.{ placed[0], placed[1], gate.range() },
        .returning = back.slice(),
    });
}

/// Sized as if placed far away, where instructions grow the most.
fn trampolineRoom(address: usize, replace: u8) usize {
    var scratch: [512]u8 = undefined;
    const far_away = if (asm_.near_reaches_all) address else address ^ (@as(usize, 1) << 44);
    for ([_]u8{ asm_.abs_jmp_len, asm_.near_jmp_len }) |min| {
        const rel = relocate.buildTrampoline(address, @max(min, replace), far_away, &scratch) catch continue;
        return std.mem.alignForward(usize, rel.trampoline_len, 16);
    }
    // It can't be built, and `createCode` will say why
    return scratch.len;
}
