//! This process's memory: pages, protection, safe reads, and code writes.

const std = @import("std");
const builtin = @import("builtin");

const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const Memory = sys.Win32.System.Memory;
const Debug = sys.Win32.System.Diagnostics.Debug;
const Flags = Memory.PAGE_PROTECTION_FLAGS;

pub const page_size = std.heap.page_size_min;
pub const PageSlice = []align(page_size) u8;

pub const Protection = enum { no_access, read, read_write, read_execute, read_write_execute };

const is64 = builtin.cpu.arch == .x86_64;

/// True if `rel32` reaches everywhere.
pub const near_reaches_all = !is64;

/// ~2GB less 64KB, so 64KB-granular allocations stay in `rel32` reach.
pub const near_range: usize = if (is64) 0x7FFF_0000 else std.math.maxInt(usize);

const alloc_granularity: usize = 0x10000;

/// Out of `rel32` reach of where modules load, below and above.
const far_from: usize = 0x40_0000_0000;

const committed: Memory.VIRTUAL_ALLOCATION_TYPE = .{ .MEM_COMMIT = true, .MEM_RESERVE = true };
const runnable: Flags = .{ .PAGE_EXECUTE_READWRITE = true };

fn process() F.HANDLE {
    return sys.Win32.System.Threading.GetCurrentProcess();
}

fn query(at: usize) ?Memory.MEMORY_BASIC_INFORMATION {
    var info: Memory.MEMORY_BASIC_INFORMATION = .{};
    return if (Memory.VirtualQuery(@ptrFromInt(at), &info, @sizeOf(Memory.MEMORY_BASIC_INFORMATION)) == 0) null else info;
}

const Information = sys.Win32.System.SystemInformation;

fn statusNow() ?Information.MEMORYSTATUSEX {
    var status: Information.MEMORYSTATUSEX = .{ .dwLength = @sizeOf(Information.MEMORYSTATUSEX) };
    return if (sys.ok(Information.GlobalMemoryStatusEx(&status))) status else null;
}

/// How many bytes of addresses the process has. 2 GB for a 32-bit one that isn't large address aware.
pub fn addressSpace() error{Unexpected}!u64 {
    return (statusNow() orelse return error.Unexpected).ullTotalVirtual;
}

/// Less than a quarter of the process's addresses is free, or an eighth of the PC's memory.
pub fn isShort() bool {
    const status = statusNow() orelse return false;
    return status.ullAvailVirtual < status.ullTotalVirtual / 4 or status.ullAvailPhys < status.ullTotalPhys / 8;
}

/// RWX pages within `rel32` range of `target`. Null if there's no space.
pub fn allocNear(target: usize, size: usize) error{ InvalidSize, Unexpected }!?PageSlice {
    return allocNearSpan(target, target +| 1, size);
}

/// In range of everything from `start` to `end`, like a whole module. Null if there's no space.
pub fn allocNearSpan(start: usize, end: usize, size: usize) error{ InvalidSize, Unexpected }!?PageSlice {
    if (size == 0) return error.InvalidSize;
    if (near_reaches_all) return try allocAny(size);
    const aligned = std.mem.alignForward(usize, size, page_size);
    // VirtualAlloc2 fails past user space, which ±2GB reaches near system DLLs
    var info: sys.Win32.System.SystemInformation.SYSTEM_INFO = .{};
    sys.Win32.System.SystemInformation.GetSystemInfo(&info);
    const lowest = @max(@intFromPtr(info.lpMinimumApplicationAddress), alloc_granularity);
    const highest_end = @intFromPtr(info.lpMaximumApplicationAddress) +| 1;
    const last = @max(end, start +| 1) - 1;
    // Two near the same place can reach each other too, if there's space
    for ([_]usize{ near_range / 2, near_range }) |range| {
        if (try allocBetween(@max(last -| range, lowest), @min(start +| range, highest_end), aligned)) |pages| return pages;
    }
    return null;
}

fn allocBetween(raw_min: usize, raw_max: usize, aligned: usize) error{Unexpected}!?PageSlice {
    if (raw_max <= raw_min) return null;
    const min = std.mem.alignForward(usize, raw_min, alloc_granularity);
    const max = std.mem.alignBackward(usize, raw_max, alloc_granularity);
    if (max <= min + aligned) return null;
    const p = allocWhere(.{ .LowestStartingAddress = @ptrFromInt(min), .HighestEndingAddress = @ptrFromInt(max - 1) }, aligned, runnable);
    if (p) |bytes| return bytes;
    return switch (F.GetLastError()) {
        .ERROR_NOT_ENOUGH_MEMORY, .ERROR_INVALID_ADDRESS, .ERROR_OUTOFMEMORY => null,
        else => error.Unexpected,
    };
}

fn allocWhere(where: Memory.MEM_ADDRESS_REQUIREMENTS, aligned: usize, flags: Flags) ?PageSlice {
    var requirements = where;
    var parameter: Memory.MEM_EXTENDED_PARAMETER = .{
        .Anonymous1 = .{ ._bitfield = .{ .Type = @intCast(@backingInt(Memory.MEM_EXTENDED_PARAMETER_TYPE.MemExtendedParameterAddressRequirements)) } },
        .Anonymous2 = .{ .Pointer = &requirements },
    };
    const p = Memory.VirtualAlloc2(process(), null, aligned, committed, @bitCast(flags), &parameter, 1) orelse return null;
    const bytes: [*]align(page_size) u8 = @ptrCast(@alignCast(p));
    return bytes[0..aligned];
}

/// Pages for data, out of reach of modules' code. Null on x86, where nothing is.
pub fn allocFar(size: usize, alignment: usize) ?[*]align(page_size) u8 {
    if (!is64 or size == 0 or size > std.math.maxInt(usize) - page_size) return null;
    const where: Memory.MEM_ADDRESS_REQUIREMENTS = .{ .LowestStartingAddress = @ptrFromInt(far_from), .Alignment = if (alignment > alloc_granularity) alignment else 0 };
    const bytes = allocWhere(where, std.mem.alignForward(usize, size, page_size), .{ .PAGE_READWRITE = true }) orelse return null;
    return bytes.ptr;
}

/// RWX pages anywhere, for when `allocNear` finds no space.
pub fn allocAny(size: usize) error{ InvalidSize, Unexpected }!PageSlice {
    if (size == 0) return error.InvalidSize;
    const aligned = std.mem.alignForward(usize, size, page_size);
    const p = Memory.VirtualAlloc(null, aligned, committed, runnable) orelse return error.Unexpected;
    const bytes: [*]align(page_size) u8 = @ptrCast(@alignCast(p));
    return bytes[0..aligned];
}

/// RWX pages from `at`, rounded down to where one can start, for `size` bytes after it. Null if some are in use.
pub fn allocAt(at: usize, size: usize) error{InvalidSize}!?PageSlice {
    const start = std.mem.alignBackward(usize, at, alloc_granularity);
    const end = std.math.add(usize, at, size) catch return error.InvalidSize;
    // 0 would be anywhere
    if (size == 0 or start == 0 or end > std.math.maxInt(usize) - page_size) return error.InvalidSize;
    const len = std.mem.alignForward(usize, end - start, page_size);
    const p = Memory.VirtualAlloc(@ptrFromInt(start), len, committed, runnable) orelse return null;
    const bytes: [*]align(page_size) u8 = @ptrCast(@alignCast(p));
    return bytes[0..len];
}

pub fn free(pages: PageSlice) void {
    if (pages.len == 0) return;
    _ = Memory.VirtualFree(pages.ptr, 0, .MEM_RELEASE);
}

fn flagsOf(p: Protection) Flags {
    return switch (p) {
        .no_access => .{ .PAGE_NOACCESS = true },
        .read => .{ .PAGE_READONLY = true },
        .read_write => .{ .PAGE_READWRITE = true },
        .read_execute => .{ .PAGE_EXECUTE_READ = true },
        .read_write_execute => runnable,
    };
}

fn protectionOf(f: Flags) Protection {
    if (f.PAGE_EXECUTE_READWRITE or f.PAGE_EXECUTE_WRITECOPY) return .read_write_execute;
    if (f.PAGE_EXECUTE_READ or f.PAGE_EXECUTE) return .read_execute;
    if (f.PAGE_READWRITE or f.PAGE_WRITECOPY) return .read_write;
    if (f.PAGE_READONLY) return .read;
    return .no_access;
}

/// Returns the first page's old protection. `InvalidAddress` if it isn't all mapped.
pub fn protect(at: usize, len: usize, protection: Protection) error{ InvalidAddress, Unexpected }!Protection {
    return protectionOf(try change(at, len, flagsOf(protection)));
}

/// Makes the page at `at` a guard page too, and keeps its protection.
pub fn guard(at: usize) error{ InvalidAddress, Unexpected }!void {
    var f = (query(at) orelse return error.InvalidAddress).Protect;
    f.PAGE_GUARD = true;
    _ = try change(at, 1, f);
}

/// Whether the page at `at` is one.
pub fn isGuard(at: usize) bool {
    return (query(at) orelse return false).Protect.PAGE_GUARD;
}

/// Returns the old protection.
fn change(at: usize, len: usize, to: Flags) error{ InvalidAddress, Unexpected }!Flags {
    var old: Flags = .{};
    if (sys.ok(Memory.VirtualProtect(@ptrFromInt(at), len, to, &old))) return old;
    return switch (F.GetLastError()) {
        .ERROR_INVALID_ADDRESS, .ERROR_NOACCESS => error.InvalidAddress,
        else => error.Unexpected,
    };
}

/// Ignores protection and flushes the instruction cache.
pub fn writeCode(at: usize, bytes: []const u8) error{ProtectFailed}!void {
    if (bytes.len == 0) return;
    const unlocked = try unlockCode(at, bytes.len);
    defer unlocked.lock();
    unlocked.write(at, bytes);
}

/// `len` bytes from `at`, writable until `lock`.
pub const Unlocked = struct {
    at: usize,
    len: usize,
    old: Flags,

    /// Inside what was unlocked. No calls but the cache flush, so fine with other threads frozen.
    pub fn write(u: Unlocked, at: usize, bytes: []const u8) void {
        std.debug.assert(at >= u.at and at + bytes.len <= u.at + u.len);
        const to: [*]u8 = @ptrFromInt(at);
        @memcpy(to[0..bytes.len], bytes);
        _ = Debug.FlushInstructionCache(process(), to, bytes.len);
    }

    /// Puts the protection back.
    pub fn lock(u: Unlocked) void {
        _ = change(u.at, u.len, u.old) catch {};
    }
};

/// `ProtectFailed` if it can't be made writable, like when a game's anti-tamper refuses.
pub fn unlockCode(at: usize, len: usize) error{ProtectFailed}!Unlocked {
    return .{ .at = at, .len = len, .old = change(at, len, runnable) catch return error.ProtectFailed };
}

/// Swaps a pointer, even in read-only data like a vtable. False if it didn't hold `expected`.
pub fn swapPointer(at: usize, expected: usize, new: usize) error{ MisalignedPointer, ProtectFailed }!bool {
    if (at % @alignOf(usize) != 0) return error.MisalignedPointer;
    const slot: *usize = @ptrFromInt(at);
    // Keeps execute in case it shares a page with code
    const unlocked = try unlockCode(at, @sizeOf(usize));
    defer unlocked.lock();
    return @cmpxchgStrong(usize, slot, expected, new, .seq_cst, .seq_cst) == null;
}

/// Whether it's all committed and readable, so pointer chains fail instead of crashing.
pub fn isReadable(at: usize, len: usize) bool {
    if (len == 0) return true;
    const end = std.math.add(usize, at, len) catch return false;
    var cur = at;
    while (cur < end) {
        const info = query(cur) orelse return false;
        if (!info.State.MEM_COMMIT or info.Protect == Flags{} or info.Protect.PAGE_NOACCESS or info.Protect.PAGE_GUARD) return false;
        cur = @intFromPtr(info.BaseAddress) + info.RegionSize;
    }
    return true;
}

pub const Region = struct {
    start: usize,
    len: usize,
    writable: bool,
    executable: bool,

    /// Only `committedFrom` gives unreadable ones.
    readable: bool = true,

    kind: Kind = .private,

    /// Write-combined or uncached, like GPU memory. Reading it is slow and can upset the driver.
    uncached: bool = false,

    pub const Kind = enum { private, mapped, image };
};

/// The first readable region at or after `at`. Skips guard pages, as touching a stack's is trouble.
pub fn regionFrom(at: usize) ?Region {
    return walkFrom(at, true);
}

/// The first committed region at or after `at`, readable or not.
pub fn committedFrom(at: usize) ?Region {
    return walkFrom(at, false);
}

pub const Free = struct { start: usize, len: usize };

/// The first range at or after `at` that's neither committed nor reserved.
pub fn freeFrom(at: usize) ?Free {
    var cur = at;
    while (true) {
        const info = query(cur) orelse return null;
        const end = std.math.add(usize, @intFromPtr(info.BaseAddress), info.RegionSize) catch return null;
        if (info.State.MEM_FREE) return .{ .start = @max(@intFromPtr(info.BaseAddress), cur), .len = end - @max(@intFromPtr(info.BaseAddress), cur) };
        if (end <= cur) return null;
        cur = end;
    }
}

/// The whole committed region that `at` is in.
pub fn regionAt(at: usize) ?Region {
    const info = query(at) orelse return null;
    if (!info.State.MEM_COMMIT) return null;
    // A query starts at the page it's asked of, so its neighbours before are found from the first
    var cur = @intFromPtr(info.AllocationBase);
    while (walkFrom(cur, false)) |r| : (cur = r.start + r.len) {
        if (r.start > at) return null;
        if (at - r.start < r.len) return r;
    }
    return null;
}

fn walkFrom(at: usize, readable_only: bool) ?Region {
    var cur = at;
    while (true) {
        const info = query(cur) orelse return null;
        const base = @intFromPtr(info.BaseAddress);
        const end = std.math.add(usize, base, info.RegionSize) catch return null;
        const p = info.Protect;
        const writable = p.PAGE_READWRITE or p.PAGE_WRITECOPY or p.PAGE_EXECUTE_READWRITE or p.PAGE_EXECUTE_WRITECOPY;
        const readable = info.State.MEM_COMMIT and !p.PAGE_GUARD and (writable or p.PAGE_READONLY or p.PAGE_EXECUTE_READ);
        if (readable or (!readable_only and info.State.MEM_COMMIT)) {
            // The first may start before `cur`
            const start = @max(base, cur);
            return .{
                .start = start,
                .len = end - start,
                .writable = writable,
                .executable = p.PAGE_EXECUTE or p.PAGE_EXECUTE_READ or p.PAGE_EXECUTE_READWRITE or p.PAGE_EXECUTE_WRITECOPY,
                .readable = readable,
                .kind = if (info.Type.MEM_IMAGE) .image else if (info.Type.MEM_MAPPED) .mapped else .private,
                .uncached = p.PAGE_NOCACHE or p.PAGE_WRITECOMBINE,
            };
        }
        if (end <= cur) return null;
        cur = end;
    }
}

/// Whether `at` is executable, so code rather than data.
pub fn isExecutable(at: usize) bool {
    const r = regionAt(at) orelse return false;
    return r.executable;
}

/// Safe even if the memory is freed during the read. If false, `out` is garbage.
pub fn readSafe(at: usize, out: []u8) bool {
    if (out.len == 0) return true;
    var n: usize = 0;
    return at != 0 and sys.ok(Debug.ReadProcessMemory(process(), @ptrFromInt(at), out.ptr, out.len, &n)) and n == out.len;
}

/// Safe like `readSafe`. False if it couldn't, with nothing or part written.
pub fn writeSafe(at: usize, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    var n: usize = 0;
    return at != 0 and sys.ok(Debug.WriteProcessMemory(process(), @ptrFromInt(at), @constCast(bytes.ptr), bytes.len, &n)) and n == bytes.len;
}

const tests = struct {
    test allocAt {
        const taken = try allocAny(page_size);
        const at = @intFromPtr(taken.ptr);
        try std.testing.expectEqual(null, try allocAt(at, 64));
        free(taken);
        const pages = (try allocAt(at + 16, 64)) orelse return error.InUse;
        defer free(pages);
        try std.testing.expectEqual(at, @intFromPtr(pages.ptr));
        try std.testing.expectEqual(page_size, pages.len);
        try std.testing.expectError(error.InvalidSize, allocAt(at, 0));
    }

    const testing = std.testing;

    fn nearby(x: u32) callconv(.c) u32 {
        return x + 42;
    }

    test "a process has all the addresses it can" {
        // The build makes 32-bit tests large address aware
        try std.testing.expect(try addressSpace() > 3 << 30);
    }

    test "pages near a target are in reach of it, and run" {
        const at = @intFromPtr(&nearby);
        const pages = (try allocNear(at, 64)) orelse return error.NoRoom;
        defer free(pages);
        const p = @intFromPtr(pages.ptr);
        try testing.expect((if (p > at) p - at else at - p) <= near_range);
        // mov eax, 0x1337; ret
        @memcpy(pages[0..6], &[_]u8{ 0xB8, 0x37, 0x13, 0x00, 0x00, 0xC3 });
        try testing.expectEqual(0x1337, @as(*const fn () callconv(.c) u32, @ptrCast(pages.ptr))());
    }

    test "code writes go through read-only protection, and pointers swap" {
        const pages = try allocAny(64);
        defer free(pages);
        // mov eax, 1; ret
        @memcpy(pages[0..6], &[_]u8{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xC3 });
        try testing.expectEqual(.read_write_execute, try protect(@intFromPtr(pages.ptr), page_size, .read_execute));
        try writeCode(@intFromPtr(pages.ptr) + 1, &.{ 99, 0, 0, 0 });
        try testing.expectEqual(99, @as(*const fn () callconv(.c) u32, @ptrCast(pages.ptr))());
        try testing.expectEqual(.read_execute, try protect(@intFromPtr(pages.ptr), page_size, .read));

        const slot = @intFromPtr(pages.ptr) + 16;
        try testing.expect(try swapPointer(slot, @as(*const usize, @ptrFromInt(slot)).*, 0xB0));
        try testing.expectEqual(0xB0, @as(*const usize, @ptrFromInt(slot)).*);
        try testing.expect(!try swapPointer(slot, 0xA0, 0xC0));
        try testing.expectError(error.MisalignedPointer, swapPointer(slot + 1, 0, 0));
    }

    test "regions, and reads that fail rather than crash" {
        const pages = try allocAny(page_size);
        const at = @intFromPtr(pages.ptr);
        pages[0] = 0x5A;
        const found = regionFrom(at).?;
        try testing.expect(found.start <= at and at < found.start + found.len and found.writable and found.executable);
        var out: [8]u8 = undefined;
        try testing.expect(readSafe(at, &out) and out[0] == 0x5A);
        try testing.expect(writeSafe(at, &.{0x5B}) and pages[0] == 0x5B);
        try testing.expect(isReadable(at, 8));

        _ = try protect(at, page_size, .no_access);
        try testing.expect(!isReadable(at, 8));
        const hidden = committedFrom(at).?;
        try testing.expect(hidden.start == at and !hidden.readable);
        if (regionFrom(at)) |next| try testing.expect(next.start > at);
        try testing.expectEqual(at, regionAt(at + 8).?.start);
        free(pages);
        try testing.expect(!readSafe(at, &out));
        try testing.expectError(error.InvalidAddress, protect(at, page_size, .read));
        try testing.expect(!isReadable(0x10, 8));
        try testing.expect(!isReadable(std.math.maxInt(usize) - 3, 8));
    }
};

test {
    _ = tests;
}
