//! Records what uses memory, or what an instruction uses, with a debug register. Exceptions count hits, so the table is allocated ahead.

const Watch = @This();

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const asm_ = @import("host_asm");
const W = @import("wraith").Wraith;
const exceptions = @import("exceptions.zig");
const points = @import("points.zig");
const registers = @import("registers.zig");

const atomic = os.atomic;
const insn = asm_.insn;

pub const Kind = W.WatchKind;

const What = union(enum) {
    memory: struct { address: usize, kind: Kind },

    /// The instruction's original bytes.
    instruction: struct { address: usize, bytes: [insn.max_len]u8, len: u8 },
};

a: std.mem.Allocator,
what: What,
size: u8,

/// For growing and reading the table, not for hits.
lock: os.sync.Mutex = .{},

slot: ?registers.Slot = null,
table: atomic.Value(*Table),
missed: atomic.Value(u64) = .init(0),

/// A counter for ordering uses.
seen: atomic.Value(u32) = .init(0),

pub const Error = error{ OutOfMemory, NoneFree, CantInstall, Unreadable, InvalidInstruction };

/// What writes or reads `size` bytes at `address`, or as many as a register covers.
pub fn onMemory(a: std.mem.Allocator, address: usize, size: usize, kind: Kind) Error!*Watch {
    const len = registers.lengthFor(address, size);
    if (!os.memory.isReadable(address, len)) return error.Unreadable;
    return start(a, .{ .memory = .{ .address = address, .kind = kind } }, len, switch (kind) {
        .reads => .access,
        else => .write,
    }, address);
}

/// What the instruction at `address` uses.
pub fn onInstruction(a: std.mem.Allocator, address: usize) Error!*Watch {
    var what: What = .{ .instruction = .{ .address = address, .bytes = undefined, .len = insn.max_len } };
    const i = &what.instruction;
    // Less than the longest can be all there is
    while (!mem.probe.read(address, i.bytes[0..i.len])) {
        i.len -= 1;
        if (i.len == 0) return error.Unreadable;
    }
    points.hide(address, i.bytes[0..i.len]);
    const d = insn.decodeBytes(i.bytes[0..i.len], address) catch return error.InvalidInstruction;
    i.len = @intCast(d.len);
    return start(a, what, 1, .execute, address);
}

fn start(a: std.mem.Allocator, what: What, size: u8, when: registers.When, address: usize) Error!*Watch {
    const w = try a.create(Watch);
    errdefer a.destroy(w);
    w.* = .{ .a = a, .what = what, .size = size, .table = .init(try Table.create(a, first_room)) };
    errdefer w.table.raw.destroy(a);
    w.slot = try registers.take(.{ .address = address, .len = size, .when = when, .ctx = w, .hit = hit, .tick = tick });
    return w;
}

/// Frees its register. What it found stays.
pub fn stop(w: *Watch) void {
    w.lock.lock();
    const slot = w.slot;
    w.slot = null;
    // `tick` is under the registers' lock and takes ours
    w.lock.unlock();
    if (slot) |s| registers.release(s);
}

pub fn destroy(w: *Watch) void {
    w.stop();
    w.table.raw.destroy(w.a);
    w.a.destroy(w);
}

pub fn clear(w: *Watch) void {
    w.lock.lock();
    defer w.lock.unlock();
    const old = w.swap(&Table.none);
    @memset(old.entries, .{});
    old.used.store(0, .monotonic);
    w.table.store(old, .seq_cst);
    w.missed.store(0, .monotonic);
}

/// The uses, one per instruction or address, oldest first, allocated with `a`.
pub fn uses(w: *Watch, a: std.mem.Allocator) error{OutOfMemory}![]W.WatchUse {
    w.lock.lock();
    defer w.lock.unlock();
    const table = w.table.raw;
    const Found = struct {
        order: u32,
        use: W.WatchUse,

        fn before(_: void, x: @This(), y: @This()) bool {
            return x.order < y.order;
        }
    };
    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(a);
    try found.ensureTotalCapacity(a, table.used.load(.acquire));
    for (table.entries) |*e| {
        if (!e.filled.load(.acquire)) continue;
        while (e.busy.swap(true, .acquire)) atomic.spinLoopHint();
        const use = w.useOf(e);
        e.busy.store(false, .release);
        if (use) |u| try found.append(a, .{ .order = e.order, .use = u });
    }
    std.mem.sort(Found, found.items, {}, Found.before);
    const out = try a.alloc(W.WatchUse, found.items.len);
    for (out, found.items) |*o, f| o.* = f.use;
    return out;
}

/// Null for one a watch for reads isn't for.
fn useOf(w: *Watch, e: *Entry) ?W.WatchUse {
    var use: W.WatchUse = .{
        .instruction = .from(null),
        .address = e.key.load(.monotonic),
        .size = e.size,
        .reads = e.reads,
        .writes = e.writes,
        .times = e.times.load(.monotonic),
        .value = e.value,
        .cpu = e.cpu,
        .thread = e.thread,
    };
    switch (w.what) {
        .instruction => |i| use.instruction = .from(i.address),
        .memory => |m| {
            if (!e.told) {
                e.told = true;
                e.by = instructionBefore(use.address, &e.cpu, m.address, w.size, m.kind);
            }
            use.address = m.address;
            use.size = w.size;
            use.writes = m.kind == .writes;
            use.reads = m.kind == .reads;
            if (e.by) |by| {
                if (m.kind == .reads and !by.reads) return null;
                use.instruction = .from(by.address);
                use.reads = by.reads;
                use.writes = by.writes;
                if (by.end > m.address) use.size = @intCast(by.end - m.address);
            }
            // The next bytes belong to something else
            if (use.size < 8) use.value &= (@as(u64, 1) << @intCast(use.size * 8)) - 1;
        },
    }
    return use;
}

const By = struct {
    address: usize,
    reads: bool,
    writes: bool,

    /// The end of the memory it used, or 0 if unknown.
    end: usize = 0,
};

/// The instruction that ends at `next` and used the memory: of several, the one nearby code most often decodes to.
fn instructionBefore(next: usize, cpu: *const asm_.Cpu, address: usize, size: usize, kind: Kind) ?By {
    var bytes: [32 + insn.max_len]u8 = undefined;
    var back: usize = 32;
    while (!mem.probe.read(next -% back, bytes[0..back])) {
        back -= 1;
        if (back == 0) return null;
    }
    const code = bytes[0..back];
    points.hide(next - back, code);
    return before(code, next, cpu, address, size, kind);
}

/// As `instructionBefore`, from the `code` before `next`.
fn before(code: []const u8, next: usize, cpu: *const asm_.Cpu, address: usize, size: usize, kind: Kind) ?By {
    const begins = next - code.len;
    // How many places to start from land on one this long
    var landed: [insn.max_len + 1]u8 = @splat(0);
    for (0..code.len) |from| {
        var at = from;
        while (at < code.len) {
            const d = insn.decodeBytes(code[at..], begins + at) catch break;
            if (at + d.len == code.len) landed[d.len] += 1;
            at += d.len;
        }
    }
    var best: ?By = null;
    var most: u8 = 0;
    for (landed[1..], 1..) |times, len| {
        if (times <= most) continue;
        var found: [insn.max_accesses]insn.Access = undefined;
        for (insn.accessesOf(code[code.len - len ..], next - len, cpu, &found) catch continue) |x| {
            if (x.address >= address + size or address >= x.address + x.size or (kind == .writes and !x.writes)) continue;
            best = .{ .address = next - len, .reads = x.reads, .writes = x.writes, .end = x.address + x.size };
            most = times;
            break;
        }
    }
    if (best != null) return best;
    for (landed[1..], 1..) |times, len| {
        if (times == 0) continue;
        const x = asm_.disasm.decode(code[code.len - len ..], next - len) orelse continue;
        // Some instructions use memory implicitly, like a push. Those go after the rest
        const says = if (kind == .writes) x.writes_memory else x.reads_memory or x.writes_memory;
        const score = times + if (says) @as(u8, 64) else 0;
        if (score <= most) continue;
        best = .{ .address = next - len, .reads = x.reads_memory, .writes = x.writes_memory or kind == .writes };
        most = score;
    }
    return best;
}

/// On the thread that hit it.
fn hit(ctx: *anyopaque, e: *exceptions.Event) void {
    const w: *Watch = @ptrCast(@alignCast(ctx));
    const table = w.table.load(.seq_cst);
    switch (w.what) {
        .memory => |m| {
            // Us looking at it isn't the game
            if (mem.probe.isCopying(e.ip())) return;
            const entry = table.at(w, e.ip()) orelse return;
            entry.count(e, .{ .address = m.address, .size = w.size, .reads = false, .writes = false }, valueAt(m.address));
        },
        .instruction => |*i| {
            const cpu = e.cpu();
            var found: [insn.max_accesses]insn.Access = undefined;
            for (insn.accessesOf(i.bytes[0..i.len], i.address, &cpu, &found) catch return) |x| {
                const entry = table.at(w, x.address) orelse continue;
                entry.count(e, x, 0);
            }
        },
    }
}

/// The watched value, and the bytes after it, as more may have been used.
fn valueAt(address: usize) u64 {
    var value: u64 = 0;
    // The next page may not be readable
    const here: usize = @min(8, os.memory.page_size - address % os.memory.page_size);
    _ = mem.probe.read(address, std.mem.asBytes(&value)[0..here]);
    return value;
}

/// Runs often, outside of hits, so there's space before it's needed.
fn tick(ctx: *anyopaque) void {
    const w: *Watch = @ptrCast(@alignCast(ctx));
    w.lock.lock();
    defer w.lock.unlock();
    const table = w.table.raw;
    if (table.used.load(.acquire) * 2 < table.entries.len) return;
    const bigger = Table.create(w.a, table.entries.len * 4) catch return;
    const old = w.swap(bigger);
    defer old.destroy(w.a);
    for (old.entries) |*e| if (e.filled.load(.acquire)) bigger.take(w, e);
}

/// Returns the old table once no hit is using it. Call with `lock` held.
fn swap(w: *Watch, table: *Table) *Table {
    const old = w.table.swap(table, .seq_cst);
    registers.settle();
    return old;
}

const first_room = 1024;

const Entry = struct {
    /// Where the thread was just after, or the memory used. 0 if it's free.
    key: atomic.Value(usize) = .init(0),

    times: atomic.Value(u64) = .init(0),

    /// The rest is there.
    filled: atomic.Value(bool) = .init(false),

    /// Someone has the rest. A hit that finds it so only counts.
    busy: atomic.Value(bool) = .init(false),

    order: u32 = 0,
    size: u16 = 0,
    reads: bool = false,
    writes: bool = false,
    value: u64 = 0,
    thread: u32 = 0,
    cpu: asm_.Cpu = undefined,

    /// For memory, the instruction, once it's been looked for.
    told: bool = false,

    by: ?By = null,

    fn count(e: *Entry, event: *const exceptions.Event, access: insn.Access, value: u64) void {
        _ = e.times.fetchAdd(1, .monotonic);
        if (e.busy.swap(true, .acquire)) return;
        e.size = access.size;
        e.reads = access.reads;
        e.writes = access.writes;
        e.value = value;
        e.thread = os.thread.currentId();
        e.cpu = event.cpu();
        e.busy.store(false, .release);
        e.filled.store(true, .release);
    }
};

/// Found by key, a hit taking a free one without a lock.
const Table = struct {
    /// A power of two.
    entries: []Entry,

    used: atomic.Value(usize) = .init(0),

    /// Used while one is cleared, so hits count as missed.
    var none: Table = .{ .entries = &.{} };

    fn create(a: std.mem.Allocator, room: usize) error{OutOfMemory}!*Table {
        const t = try a.create(Table);
        errdefer a.destroy(t);
        t.* = .{ .entries = try a.alloc(Entry, room) };
        @memset(t.entries, .{});
        return t;
    }

    fn destroy(t: *Table, a: std.mem.Allocator) void {
        a.free(t.entries);
        a.destroy(t);
    }

    /// Null if it's new and the table is full, which `w` counts.
    fn at(t: *Table, w: *Watch, key: usize) ?*Entry {
        const mask = t.entries.len -% 1;
        var i: usize = @truncate(std.hash.int(@as(u64, key)));
        for (0..t.entries.len) |_| {
            const e = &t.entries[i & mask];
            i +%= 1;
            const now = e.key.load(.acquire);
            if (now == key) return e;
            if (now != 0) continue;
            // Some stay free, so looking for one is quick
            if (t.used.load(.monotonic) * 4 >= t.entries.len * 3) break;
            if (e.key.cmpxchgStrong(0, key, .acq_rel, .acquire)) |other| {
                if (other == key) return e;
                continue;
            }
            e.order = w.seen.fetchAdd(1, .monotonic);
            _ = t.used.fetchAdd(1, .release);
            return e;
        }
        _ = w.missed.fetchAdd(1, .monotonic);
        return null;
    }

    /// Adds another table's, which no hit is in.
    fn take(t: *Table, w: *Watch, old: *const Entry) void {
        const e = t.at(w, old.key.raw) orelse return;
        _ = e.times.fetchAdd(old.times.raw, .monotonic);
        while (e.busy.swap(true, .acquire)) atomic.spinLoopHint();
        defer e.busy.store(false, .release);
        e.order = old.order;
        e.told = old.told;
        e.by = old.by;
        // It was hit again already
        if (e.filled.load(.acquire)) return;
        e.size = old.size;
        e.reads = old.reads;
        e.writes = old.writes;
        e.value = old.value;
        e.thread = old.thread;
        e.cpu = old.cpu;
        e.filled.store(true, .release);
    }
};

const tests = struct {
    const testing = std.testing;

    const Car = struct { speed: f32 align(8) = 0, gear: u32 = 0, rows: [600]u32 = @splat(0) };
    var car: Car = .{};

    noinline fn drive(c: *volatile Car) void {
        c.speed = 12.5;
    }

    noinline fn look(c: *const volatile Car) u32 {
        return c.gear;
    }

    fn fill(to: [*]volatile u32, n: usize, with: u32) void {
        for (0..n) |i| put(&to[i], with);
    }

    /// One store, as an optimized loop has several.
    noinline fn put(to: *volatile u32, with: u32) void {
        to.* = with;
    }

    fn testInit() !void {
        try mem.probe.init();
    }

    test "what writes memory, with how often, what it wrote and the instruction" {
        try testInit();
        defer mem.probe.deinit();
        // One byte of it's enough to know it all
        const w = try onMemory(testing.allocator, @intFromPtr(&car.speed), 1, .writes);
        defer w.destroy();
        try testing.expectEqual(1, w.size);
        for (0..3) |_| drive(&car);
        const all = try w.uses(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqual(1, all.len);
        const use = all[0];
        try testing.expectEqual(3, use.times);
        try testing.expect(use.writes);
        try testing.expectEqual(4, use.size);
        try testing.expectEqual(@as(u32, @bitCast(@as(f32, 12.5))), @as(u32, @truncate(use.value)));
        try testing.expectEqual(os.thread.currentId(), use.thread);
        const at = use.instruction.get().?;
        const ip = if (asm_.bits == 64) use.cpu.rip else use.cpu.eip;
        try testing.expectEqual(ip, at + (try insn.decode(at)).len);

        // Off, but its results stay
        w.stop();
        drive(&car);
        const after = try w.uses(testing.allocator);
        defer testing.allocator.free(after);
        try testing.expectEqual(3, after[0].times);
        w.clear();
        const none = try w.uses(testing.allocator);
        defer testing.allocator.free(none);
        try testing.expectEqual(0, none.len);
    }

    test "the instruction is the one the code before it leads to, though another ends there too" {
        var cpu: asm_.Cpu = std.mem.zeroes(asm_.Cpu);
        const address = 0x10000;
        if (asm_.bits == 64) cpu.rax = address else cpu.eax = address;
        // movss xmm0, [..], then movss [rax], xmm0, which end in bytes that decode as test dword [rax], 0x110ff3
        const code = [_]u8{ 0x90, 0x90, 0x90, 0xf3, 0x0f, 0x10, 0x05, 0xe0, 0xa4, 0xf7, 0x00, 0xf3, 0x0f, 0x11, 0x00 };
        for ([_]Kind{ .writes, .reads }) |kind| {
            const by = before(&code, 0x20000, &cpu, address, 4, kind).?;
            try testing.expectEqual(0x20000 - 4, by.address);
            try testing.expect(by.writes and !by.reads);
        }
    }

    test "what reads memory, not what only writes it" {
        try testInit();
        defer mem.probe.deinit();
        const w = try onMemory(testing.allocator, @intFromPtr(&car.gear), 4, .reads);
        defer w.destroy();
        @as(*volatile u32, &car.gear).* = 3;
        try testing.expectEqual(3, look(&car));
        try testing.expectEqual(3, mem.probe.load(u32, @intFromPtr(&car.gear)).?);
        const all = try w.uses(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqual(1, all.len);
        try testing.expect(all[0].reads and !all[0].writes);
    }

    /// The first instruction from `from` that writes memory, other than the stack.
    fn storeIn(from: usize) !usize {
        var at = from;
        for (0..64) |_| {
            const d = try insn.decode(at);
            const bytes: [*]const u8 = @ptrFromInt(at);
            const x = asm_.disasm.decode(bytes[0..insn.max_len], at).?;
            const stack = for ([_][]const u8{ "push", "sp", "bp" }) |word| {
                if (std.mem.find(u8, x.text(), word) != null) break true;
            } else false;
            if (x.writes_memory and !d.isCall() and !stack) return at;
            at += d.len;
        }
        return error.NoStore;
    }

    test "what an instruction uses, with more than it first had room for" {
        try testInit();
        defer mem.probe.deinit();
        try testing.expectError(error.Unreadable, onInstruction(testing.allocator, 0x10));
        const store = try storeIn(@intFromPtr(&put));
        const w = try onInstruction(testing.allocator, store);
        defer w.destroy();
        const rows = &car.rows;
        fill(rows, rows.len, 1);
        tick(w);
        try testing.expect(w.table.raw.entries.len > first_room);
        fill(rows, rows.len, 2);
        const all = try w.uses(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqual(0, w.missed.load(.monotonic));
        var times: u64 = 0;
        for (all, 0..) |use, i| {
            if (i > 0) try testing.expect(all[i - 1].address < use.address);
            try testing.expect(use.writes);
            try testing.expectEqual(store, use.instruction.get().?);
            times += use.times * use.size;
        }
        try testing.expectEqual(2 * @sizeOf(@TypeOf(car.rows)), times);
    }
};

test {
    _ = tests;
}
