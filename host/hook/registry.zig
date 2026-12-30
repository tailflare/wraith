//! Every hook by target, newest first, and every patch. Removing a target's last hook unpatches it.

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const usage = @import("lib_usage");
const atomic = os.atomic;
const Hook = @import("Hook.zig");
const Target = @import("Target.zig");
const Patch = @import("Patch.zig");
const gate = @import("gate.zig");
const returns = @import("returns.zig");

const log = std.log.scoped(.hook);

pub const gpa = usage.heap.named("hooks");

/// Guards everything here. Never held while waiting for calls, as those take it.
var lock: os.sync.Mutex = .{};

var targets: std.ArrayList(*Target) = .empty;
var patches: std.ArrayList(*Patch) = .empty;
var next_id: atomic.Value(u64) = .init(1);

/// Removed hooks that couldn't be freed, as calls in them never finished.
var left: std.ArrayList(Left) = .empty;

/// How long a hook being taken out waits for its calls.
pub var destroy_timeout_ms: u32 = 2000;

const Left = struct {
    hook: *Hook,

    /// A copy, as whoever owned it may be gone.
    owner: []const u8,
};

/// Destroys every hook and patch, newest first, once threads have left. False if one is stuck, so this binary can't unload.
pub fn deinit() bool {
    var clear = true;
    while (true) {
        const p = blk: {
            lock.lock();
            defer lock.unlock();
            break :blk patches.getLastOrNull();
        } orelse break;
        removePatch(p);
    }
    while (true) {
        const hook = blk: {
            lock.lock();
            defer lock.unlock();
            for (targets.items) |t| {
                var i = t.hooks.items.len;
                while (i > 0) : (i -= 1) if (!t.hooks.items[i - 1].closing.load(.acquire)) break :blk t.hooks.items[i - 1];
            }
            break :blk null;
        } orelse break;
        if (!remove(hook)) clear = false;
    }
    // What others were hooked through may be free of them now
    var before: u64 = std.math.maxInt(u64);
    while (stayingBefore(before)) |s| {
        before = s.id;
        if (!remove(s.hook)) clear = false;
    }
    // Ones other threads are taking out
    while (isLeaving()) os.thread.sleepMs(1);
    lock.lock();
    defer lock.unlock();
    freeLeft();
    // Hooks whose calls never finished stay patched and still reach the original
    var stuck: usize = 0;
    for (targets.items) |t| stuck += @intFromBool(needsUs(t));
    if (stuck != 0) {
        log.warn("{d} hooked places are left patched", .{stuck});
        clear = false;
    }
    var guard = os.freeze.threads(std.heap.page_allocator, .{ .executing = &.{gate.range()} }) catch |err| {
        log.warn("Can't tell whether a thread's still in the hooks' code, as {t}", .{err});
        return false;
    };
    guard.deinit();
    return clear;
}

/// The newest hook older than `id` that others' code goes through.
fn stayingBefore(id: u64) ?struct { hook: *Hook, id: u64 } {
    lock.lock();
    defer lock.unlock();
    var newest: ?*Hook = null;
    for (targets.items) |t| for (t.hooks.items) |h| {
        if (h.stays and h.id < id and (newest == null or h.id > newest.?.id)) newest = h;
    };
    const h = newest orelse return null;
    return .{ .hook = h, .id = h.id };
}

/// Whether calls through it may still reach this binary, not only what's placed.
fn needsUs(t: *const Target) bool {
    for (t.hooks.items) |h| if (!h.stays) return true;
    return leftAt(t) != null;
}

fn isLeaving() bool {
    lock.lock();
    defer lock.unlock();
    return for (targets.items) |t| {
        if (t.leaving.items.len != 0) break true;
    } else false;
}

/// What `add` hooks, and with what.
pub const Spec = struct {
    kind: Hook.Kind,
    address: usize,
    detour: usize = 0,
    mid: Hook.Mid = undefined,

    /// Bytes a mid hook or inject replaces.
    replace: u8 = 0,

    /// An inject's code.
    code: ?Hook.InjectBuild = null,

    /// Data an inject's code reads.
    reach: []const usize = &.{},

    /// Where an inject's code was placed. We own it even if `add` fails.
    place: ?mem.Placement = null,

    options: Hook.Options = .{},
};

pub fn add(spec: Spec) !*Hook {
    var given = spec.place;
    errdefer if (given) |*g| g.free();
    // Outside the lock, as the loader can run code of anyone's
    const library = os.Library.hold(spec.address);
    errdefer if (library) |l| l.close();
    lock.lock();
    defer lock.unlock();
    const address = spec.address;
    const kind: Target.Kind = if (spec.kind == .slot) .slot else .code;
    // Goes on past the original code, so nothing can be under it
    const first = spec.kind == .inject or spec.replace > 0;

    var created = false;
    const t = find(kind, address) orelse t: {
        // Inside another's patch, which can't be read as code
        if (mem.claims.refuses(.hook, address, 1, spec.options.by.who())) return error.AlreadyHooked;
        const t = switch (kind) {
            .code => try Target.createCode(gpa, address, spec.replace, spec.options.by.name),
            .slot => try Target.createSlot(gpa, address),
        };
        // Overlapping patches would relocate each other and put back stale bytes
        const range = t.patchedRange();
        t.claimed = mem.claims.add(.hook, range.start, range.len, spec.options.by.who()) catch |err| {
            t.discard(gpa);
            return if (err == error.Claimed) error.AlreadyHooked else err;
        };
        if (kind == .code) t.patch() catch |err| {
            t.discard(gpa);
            return err;
        };
        t.id = next_id.fetchAdd(1, .monotonic);
        targets.append(gpa, t) catch |err| {
            _ = t.destroy(gpa);
            return err;
        };
        created = true;
        break :t t;
    };
    errdefer if (created) dropTarget(t);
    if (first and !created) return error.AlreadyHooked;

    try t.hooks.ensureUnusedCapacity(gpa, 1);
    // So taking them all out can't fail
    try t.leaving.ensureTotalCapacity(gpa, t.leaving.items.len + t.hooks.items.len + 1);
    const hook = try gpa.create(Hook);
    errdefer gpa.destroy(hook);
    const room = switch (spec.kind) {
        .function, .slot, .mid => gate.stub_len,
        .inject => if (given) |g| g.code.len else injectRoom(address, spec.code.?, spec.replace, spec.reach),
    };
    var stub = if (given) |g| g else try mem.Placement.place(.{ .target = if (kind == .slot) 0 else address, .code = room, .reach = spec.reach, .jump = false, .owner = spec.options.by.name });
    given = null;
    errdefer stub.free();

    const before = t.head();
    hook.* = .{
        .id = next_id.fetchAdd(1, .monotonic),
        .kind = spec.kind,
        .target = t,
        .gate = .{ .address = address },
        .place = stub,
        .detour = spec.detour,
        .context = spec.options.context,
        .disabled = .init(!spec.options.enabled),
        .mid = spec.mid,
        .replaces = spec.kind == .mid and spec.replace > 0,
        .direct = spec.options.direct,
        .by = spec.options.by,
        .library = library,
        .record = if (spec.kind == .inject) null else usage.timing.findHook(spec.options.by.name, address) catch null,
    };
    switch (spec.kind) {
        .function, .slot => gate.writeStub(stub.code, &hook.gate, .function, before),
        .mid => gate.writeStub(stub.code, &hook.gate, .mid, before),
        .inject => try buildInject(t, spec, stub.code),
    }
    hook.next().store(before, .release);
    if (spec.options.original) |out| out.* = gate.originalIn(hook.entry());
    // Last, since calls start coming in
    try t.setHead(before, hook.entry());
    t.hooks.appendAssumeCapacity(hook);
    return hook;
}

/// Builds an inject's code into `code`, then a jump to the original code or past the part it replaces.
fn buildInject(t: *const Target, spec: Spec, code: []u8) !void {
    if (code.len < asm_.max_jmp_len) return error.TooLong;
    const build = spec.code.?;
    const entry = @intFromPtr(code.ptr);
    const site: Hook.InjectSite = .{ .code = entry, .original = t.bottom, .resume_at = t.resume_addr };
    const len = try build.build(build.context, site, code[0 .. code.len - asm_.max_jmp_len]);
    const back = asm_.encodeJmp(entry + len, if (spec.replace > 0) t.resume_addr else t.bottom);
    @memcpy(code[len..][0..back.len], back.slice());
}

/// Where one that never says it fits is given up on.
const most_inject = 16 << 20;

/// Room for an inject's code, from a trial build near its data or target, or half a page if that fails.
pub fn injectRoom(address: usize, build: Hook.InjectBuild, replace: u8, reach: []const usize) usize {
    const at = if (reach.len > 0) reach[0] else address;
    const site: Hook.InjectSite = .{ .code = at, .original = at, .resume_at = address + replace, .trial = true };
    var size: usize = mem.pages.size / 2;
    while (true) : (size *= 2) {
        const scratch = gpa.alloc(u8, size) catch break;
        defer gpa.free(scratch);
        const len = build.build(build.context, site, scratch) catch |err| if (err == error.TooLong and size < most_inject) continue else break;
        // Some encodings grow with distance
        return len + len / 2 + 32 + asm_.max_jmp_len;
    }
    return mem.pages.size / 2;
}

/// Removes `hook`, waits for its calls, then frees it. False if its detour may still run. Fine to call twice.
pub fn remove(hook: *Hook) bool {
    // Released last, with none of our code left in it
    var library: ?os.Library = null;
    defer if (library) |l| l.close();
    const t = switch (takeOut(hook)) {
        .gone => return true,
        .stays => return hook.waitForCalls(destroy_timeout_ms),
        .from => |t| t,
    };
    // Unlocked, as its calls can add and remove hooks too
    const finished = hook.waitForCalls(destroy_timeout_ms);
    lock.lock();
    defer lock.unlock();
    _ = t.leaving.swapRemove(std.mem.findScalar(*Hook, t.leaving.items, hook).?);
    if (!finished) {
        log.warn("Calls into hook {d} on 0x{x} are still running after {d}ms, leaving it", .{ hook.id, hook.address(), destroy_timeout_ms });
        leave(hook);
        return false;
    }
    if (!freeStub(hook)) {
        leave(hook);
        return true;
    }
    library = hook.library;
    destroyHook(hook);
    if (isUnused(t)) dropTarget(t);
    return true;
}

const Taken = union(enum) {
    gone,

    /// Others' code goes through its stub.
    stays,

    /// Its target, which stays while it's in `leaving`.
    from: *Target,
};

fn takeOut(hook: *Hook) Taken {
    lock.lock();
    defer lock.unlock();
    // Found before it's touched, as it may be gone
    const t, const i = for (targets.items) |t| {
        if (std.mem.indexOfScalar(*Hook, t.hooks.items, hook)) |i| break .{ t, i };
    } else return .gone;
    // An inject's code could be any, so there's no telling
    if (hook.kind != .inject and !gate.isIntact(hook.place.code, &hook.gate)) return stay(hook);
    const next = hook.next().load(.acquire);
    if (i == t.hooks.items.len - 1) {
        // Someone else replaced the slot, and may still call ours
        t.setHead(hook.entry(), next) catch return stay(hook);
    } else {
        const newer = t.hooks.items[i + 1].next();
        // The same, with a hook of ours made over theirs since
        if (newer.load(.acquire) != hook.entry()) return stay(hook);
        newer.store(next, .release);
    }
    _ = t.hooks.orderedRemove(i);
    hook.closing.store(true, .seq_cst);
    t.leaving.appendAssumeCapacity(hook);
    // Calls in ones that went before it still go on to it
    for (t.leaving.items) |h| pass(h, hook.entry(), next);
    for (left.items) |one| if (one.hook.target == t) pass(one.hook, hook.entry(), next);
    return .{ .from = t };
}

/// Keeps its place in the chain with its stub only passing calls on, which needs nothing of this binary.
fn stay(hook: *Hook) Taken {
    if (hook.stays) return .stays;
    log.info("Something else hooks through hook {d} on 0x{x}, so its stub stays", .{ hook.id, hook.address() });
    hook.closing.store(true, .seq_cst);
    gate.passOn(hook.place.code);
    // Whoever owned it may go
    hook.by = .{ .name = gpa.dupe(u8, hook.by.name) catch "" };
    hook.stays = true;
    return .stays;
}

fn destroyHook(hook: *Hook) void {
    if (hook.stays) gpa.free(hook.by.name);
    gpa.destroy(hook);
}

fn pass(h: *Hook, from: usize, to: usize) void {
    if (h.next().load(.acquire) == from) h.next().store(to, .release);
}

/// Whether no call can still reach its code through a hook.
fn isUnused(t: *const Target) bool {
    return t.hooks.items.len == 0 and t.leaving.items.len == 0 and leftAt(t) == null;
}

fn leave(hook: *Hook) void {
    const owner = gpa.dupe(u8, hook.by.name) catch "";
    left.append(gpa, .{ .hook = hook, .owner = owner }) catch gpa.free(owner);
}

/// The newest leftover that was on `t`.
fn leftAt(t: *const Target) ?Left {
    var i = left.items.len;
    while (i > 0) : (i -= 1) {
        const one = left.items[i - 1];
        if (one.hook.address() == t.address and (one.hook.kind == .slot) == (t.kind == .slot)) return one;
    }
    return null;
}

/// Frees leftovers whose calls have finished, and targets only they used.
fn freeLeft() void {
    var i = left.items.len;
    while (i > 0) {
        i -= 1;
        const one = left.items[i];
        if (one.hook.active() != 0 or !freeStub(one.hook)) continue;
        if (one.hook.library) |l| l.close();
        destroyHook(one.hook);
        gpa.free(one.owner);
        _ = left.orderedRemove(i);
    }
    if (left.items.len == 0) left.clearAndFree(gpa);
    i = targets.items.len;
    while (i > 0) {
        i -= 1;
        const t = targets.items[i];
        if (isUnused(t)) dropTarget(t);
    }
}

/// Writes `bytes` at `address`, unless it's claimed by something that can't share it.
pub fn addPatch(address: usize, bytes: []const u8, by: Hook.By) !*Patch {
    const library = os.Library.hold(address);
    errdefer if (library) |l| l.close();
    lock.lock();
    defer lock.unlock();
    const claimed = mem.claims.add(.patch, address, bytes.len, by.who()) catch |err| return if (err == error.Claimed) error.AlreadyHooked else err;
    errdefer mem.claims.drop(claimed);
    try patches.ensureUnusedCapacity(gpa, 1);
    const p = try gpa.create(Patch);
    errdefer gpa.destroy(p);
    const copies = try gpa.alloc(u8, bytes.len * 2);
    errdefer gpa.free(copies);
    @memcpy(copies[0..bytes.len], bytes);
    p.* = .{ .id = next_id.fetchAdd(1, .monotonic), .address = address, .bytes = copies[0..bytes.len], .original = copies[bytes.len..], .by = by, .library = library, .claimed = claimed };
    try p.apply();
    patches.appendAssumeCapacity(p);
    return p;
}

/// Puts back what `p` wrote, then frees it. One already gone is left be.
pub fn removePatch(p: *Patch) void {
    var library: ?os.Library = null;
    defer if (library) |l| l.close();
    lock.lock();
    defer lock.unlock();
    const i = std.mem.indexOfScalar(*Patch, patches.items, p) orelse return;
    _ = patches.orderedRemove(i);
    if (patches.items.len == 0) patches.clearAndFree(gpa);
    if (!p.restore()) log.warn("Something else overwrote the patch at 0x{x}, leaving it", .{p.address});
    library = p.library;
    if (p.claimed) |c| mem.claims.drop(c);
    gpa.free(p.bytes.ptr[0 .. p.bytes.len * 2]);
    gpa.destroy(p);
}

/// What changed some bytes, for tools: a hook or patch, or code placed for one.
pub const Found = struct {
    start: usize,
    len: usize,

    /// Code put there, not written over the game's.
    placed: bool,

    /// Null for a patch, or a target's own code shared by its hooks.
    hook: ?Hook.Kind,

    /// The hooked address, for a hook or its code.
    of: usize = 0,

    /// 0 is the newest hook on its target, which runs first.
    depth: u32 = 0,

    /// Empty is the host, or shared.
    owner: []const u8 = "",

    /// A hook's calls.
    time: usage.timing.Figures = .{},

    /// Calls in a hook now.
    running: u32 = 0,

    /// Its hook's been taken out, but couldn't be freed.
    left: bool = false,
};

/// The hooks, stubs, caves and patches that overlap `start..start+len`. Allocated with `a`.
pub fn found(a: std.mem.Allocator, start: usize, len: usize) error{OutOfMemory}![]Found {
    lock.lock();
    defer lock.unlock();
    const want: os.freeze.CodeRange = .{ .start = start, .len = len };
    var out: std.ArrayList(Found) = .empty;
    for (targets.items) |t| {
        var i = t.hooks.items.len;
        var depth: u32 = 0;
        while (i > 0) : (depth += 1) {
            i -= 1;
            const h = t.hooks.items[i];
            for ([_]os.freeze.CodeRange{ t.patchedRange(), h.range() }, [_]bool{ false, true }) |r, placed| {
                if (overlap(r, want)) try out.append(a, .{ .start = r.start, .len = r.len, .placed = placed, .hook = h.kind, .of = t.address, .depth = depth, .owner = try a.dupe(u8, h.by.name), .time = if (placed) .{} else h.time.get(), .running = if (placed) 0 else h.active(), .left = h.closing.load(.acquire) });
            }
        }
        // Still patched, so leftovers can reach the original
        if (t.kind == .code and t.hooks.items.len == 0) if (leftAt(t)) |one| {
            const r = t.patchedRange();
            if (overlap(r, want)) try out.append(a, .{ .start = r.start, .len = r.len, .placed = false, .hook = one.hook.kind, .of = t.address, .owner = try a.dupe(u8, one.owner), .left = true });
        };
        // Its relay is in the claim table
        const r = t.placedRanges()[0];
        if (r.len != 0 and overlap(r, want)) try out.append(a, .{ .start = r.start, .len = r.len, .placed = true, .hook = null, .of = t.address });
    }
    for (left.items) |one| {
        const r = one.hook.range();
        if (overlap(r, want)) try out.append(a, .{ .start = r.start, .len = r.len, .placed = true, .hook = one.hook.kind, .of = one.hook.address(), .owner = try a.dupe(u8, one.owner), .running = one.hook.active(), .left = true });
    }
    for (patches.items) |p| {
        const r = p.range();
        if (overlap(r, want)) try out.append(a, .{ .start = r.start, .len = r.len, .placed = false, .hook = null, .owner = try a.dupe(u8, p.by.name) });
    }
    return out.items;
}

/// Starts every hook's calls and time over.
pub fn resetTimes() void {
    lock.lock();
    defer lock.unlock();
    for (targets.items) |t| for (t.hooks.items) |h| h.time.reset();
}

fn find(kind: Target.Kind, address: usize) ?*Target {
    for (targets.items) |t| if (t.kind == kind and t.address == address) return t;
    return null;
}

fn overlap(a: os.freeze.CodeRange, b: os.freeze.CodeRange) bool {
    return a.start < b.start + b.len and b.start < a.start + a.len;
}

/// Unless it has to stay patched. Then it's used again by the next hook there.
fn dropTarget(t: *Target) void {
    if (!t.destroy(gpa)) return;
    if (std.mem.indexOfScalar(*Target, targets.items, t)) |i| _ = targets.swapRemove(i);
    if (targets.items.len == 0) targets.clearAndFree(gpa);
}

/// Frees its stub if no thread is in it or about to be. False if that can't be confirmed.
fn freeStub(hook: *Hook) bool {
    const r = hook.range();
    // An inject's code may call the game's
    const back: returns.Found = if (hook.kind == .inject) returns.in(hook.place.code) else .{};
    var guard = os.freeze.threads(std.heap.page_allocator, .{
        .executing = &.{ r, gate.range() },
        .referenced = &.{r},
        // The game may hold the pointer it was hooked through. Otherwise only our code goes to a stub
        .referenced_asleep = hook.kind == .slot,
        .returning = back.slice(),
    }) catch |err| {
        log.err("Couldn't safely free the stub of hook {d} ({}), leaking it", .{ hook.id, err });
        return false;
    };
    guard.deinit();
    hook.place.free();
    return true;
}
