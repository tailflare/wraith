//! Reads and writes memory directly, with an exception handler for faults. Restores guard pages it touches.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const sys = os.sys;
const F = sys.Win32.Foundation;
const Debug = sys.Win32.System.Diagnostics.Debug;

// `rep movsb` from `src` to `dst`, returns 0. A fault lands on `fault`, which returns 1
comptime {
    if (builtin.cpu.arch == .x86_64) asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global wraith_probe_copy
        \\.global wraith_probe_copy_at
        \\.global wraith_probe_copy_end
        \\.global wraith_probe_copy_fault
        \\wraith_probe_copy:
        \\push rdi
        \\push rsi
        \\mov rdi, rcx
        \\mov rsi, rdx
        \\mov rcx, r8
        \\wraith_probe_copy_at:
        \\rep movsb
        \\wraith_probe_copy_end:
        \\pop rsi
        \\pop rdi
        \\xor eax, eax
        \\ret
        \\wraith_probe_copy_fault:
        \\pop rsi
        \\pop rdi
        \\mov eax, 1
        \\ret
        \\.att_syntax prefix
    ) else asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global _wraith_probe_copy
        \\.global _wraith_probe_copy_at
        \\.global _wraith_probe_copy_end
        \\.global _wraith_probe_copy_fault
        \\_wraith_probe_copy:
        \\push edi
        \\push esi
        \\mov edi, [esp + 12]
        \\mov esi, [esp + 16]
        \\mov ecx, [esp + 20]
        \\_wraith_probe_copy_at:
        \\rep movsb
        \\_wraith_probe_copy_end:
        \\pop esi
        \\pop edi
        \\xor eax, eax
        \\ret
        \\_wraith_probe_copy_fault:
        \\pop esi
        \\pop edi
        \\mov eax, 1
        \\ret
        \\.att_syntax prefix
    );
}

extern fn wraith_probe_copy(dst: [*]u8, src: [*]const u8, len: usize) callconv(.c) u32;
extern const wraith_probe_copy_at: anyopaque;
extern const wraith_probe_copy_end: anyopaque;
extern const wraith_probe_copy_fault: anyopaque;

var lock: os.sync.Mutex = .{};
var users: u32 = 0;
var handle: ?*anyopaque = null;
var ready: os.atomic.Value(bool) = .init(false);

/// Each `init` needs a `deinit`. Till the first, reads and writes ask first, as they'd crash.
pub fn init() !void {
    lock.lock();
    defer lock.unlock();
    if (users > 0) {
        users += 1;
        return;
    }
    // First, as nobody else should see our own faults
    handle = Debug.AddVectoredExceptionHandler(1, vectored) orelse return error.InstallFailed;
    users = 1;
    ready.store(true, .release);
}

pub fn deinit() void {
    lock.lock();
    defer lock.unlock();
    if (users == 0) return;
    users -= 1;
    if (users > 0) return;
    ready.store(false, .release);
    _ = Debug.RemoveVectoredExceptionHandler(handle.?);
    handle = null;
}

/// Whether the fault at `ip` is ours, for handlers that run before this one.
pub fn isOurs(ip: usize) bool {
    return ip >= @intFromPtr(&wraith_probe_copy_at) and ip < @intFromPtr(&wraith_probe_copy_end);
}

/// Whether the code that stopped before or at `ip` is our memory copy.
pub fn isCopying(ip: usize) bool {
    return isOurs(ip) or ip == @intFromPtr(&wraith_probe_copy_end);
}

/// All of `out` from `at`, else false, with `out` part written.
pub fn read(at: usize, out: []u8) bool {
    if (out.len == 0) return true;
    if (at == 0 or at +% out.len < at) return false;
    if (!ready.load(.acquire)) return os.memory.isReadable(at, out.len) and os.memory.readSafe(at, out);
    return wraith_probe_copy(out.ptr, @ptrFromInt(at), out.len) == 0;
}

/// More than this is quicker to ask Windows about.
const most_touched = 16 * std.heap.page_size_min;

/// Whether all of it can be read. Asking Windows takes longer the more memory is like it, so a little is touched instead.
pub fn isReadable(at: usize, len: usize) bool {
    if (!ready.load(.acquire) or len > most_touched) return os.memory.isReadable(at, len);
    if (len == 0) return true;
    const end = std.math.add(usize, at, len) catch return false;
    var cur = at;
    while (cur < end) : (cur = std.mem.alignBackward(usize, cur, std.heap.page_size_min) +| std.heap.page_size_min) {
        if (load(u8, cur) == null) return false;
    }
    return true;
}

/// Writes all of `bytes` to `at`. If that fails, returns false with some of it written. Only for writable memory.
pub fn write(at: usize, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    if (at == 0 or at +% bytes.len < at) return false;
    if (!ready.load(.acquire)) return os.memory.writeSafe(at, bytes);
    return wraith_probe_copy(@ptrFromInt(at), bytes.ptr, bytes.len) == 0;
}

/// Reads a `T` from `at`, aligned or not. Null if it can't be read.
pub fn load(comptime T: type, at: usize) ?T {
    var value: T = undefined;
    return if (read(at, std.mem.asBytes(&value))) value else null;
}

fn vectored(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    const record = info.ExceptionRecord.?;
    const code = record.ExceptionCode;
    if (code != F.STATUS_ACCESS_VIOLATION and code != F.STATUS_GUARD_PAGE_VIOLATION and code != F.STATUS_IN_PAGE_ERROR) return Debug.EXCEPTION_CONTINUE_SEARCH;
    const ctx = info.ContextRecord.?;
    const ip = if (comptime builtin.cpu.arch == .x86_64) &ctx.Rip else &ctx.Eip;
    if (!isOurs(@intCast(ip.*))) return Debug.EXCEPTION_CONTINUE_SEARCH;
    // Windows removed the guard when it raised this, so put it back
    if (code == F.STATUS_GUARD_PAGE_VIOLATION and record.NumberParameters >= 2) os.memory.guard(record.ExceptionInformation[1]) catch {};
    ip.* = @intCast(@intFromPtr(&wraith_probe_copy_fault));
    return Debug.EXCEPTION_CONTINUE_EXECUTION;
}

const tests = struct {
    const testing = std.testing;

    test "reads what's there, and says so where nothing is, without asking first" {
        try init();
        defer deinit();
        var bytes: [16]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = @intCast(i);
        var out: [16]u8 = undefined;
        try testing.expect(read(@intFromPtr(&bytes), &out));
        try testing.expectEqualSlices(u8, &bytes, &out);
        try testing.expectEqual(0x0706, load(u16, @intFromPtr(&bytes) + 6).?);

        const page = try os.memory.allocAny(std.heap.pageSize());
        const gone = @intFromPtr(page.ptr);
        os.memory.free(page);
        try testing.expect(!read(gone, &out) and !isReadable(gone, 1));
        try testing.expectEqual(null, load(u32, gone));
        try testing.expectEqual(null, load(u32, 0));
        // Past the end of the mapping
        const two = try os.memory.allocAny(2 * std.heap.pageSize());
        defer os.memory.free(two);
        _ = try os.memory.protect(@intFromPtr(two.ptr) + std.heap.pageSize(), std.heap.pageSize(), .no_access);
        try testing.expect(!read(@intFromPtr(two.ptr) + std.heap.pageSize() - 8, &out));
        try testing.expect(read(@intFromPtr(two.ptr) + std.heap.pageSize() - 8, out[0..8]));

        const start = @intFromPtr(two.ptr);
        const size = std.heap.pageSize();
        try testing.expect(isReadable(start, size) and isReadable(start + size - 8, 8) and isReadable(0, 0));
        try testing.expect(!isReadable(start + size - 8, 9) and !isReadable(start, 2 * size));
        try testing.expect(!isReadable(0, 1) and !isReadable(std.math.maxInt(usize) - 3, 8));
    }

    test "writes what's writable, and not what isn't" {
        try init();
        defer deinit();
        var bytes: [4]u8 = @splat(0);
        try testing.expect(write(@intFromPtr(&bytes), &.{ 1, 2, 3, 4 }));
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &bytes);
        const page = try os.memory.allocAny(16);
        defer os.memory.free(page);
        _ = try os.memory.protect(@intFromPtr(page.ptr), page.len, .read);
        try testing.expect(!write(@intFromPtr(page.ptr), &.{1}));
    }

    test "a guard page it touches stays a guard page" {
        try init();
        defer deinit();
        const page = try os.memory.allocAny(std.heap.pageSize());
        defer os.memory.free(page);
        try os.memory.guard(@intFromPtr(page.ptr));
        var out: [4]u8 = undefined;
        try testing.expect(!read(@intFromPtr(page.ptr), &out));
        try testing.expect(os.memory.isGuard(@intFromPtr(page.ptr)));
    }

    test "far quicker than asking first" {
        try init();
        defer deinit();
        var value: u64 = 7;
        const at = @intFromPtr(&value);
        const n = 4_000;
        var sum: u64 = 0;
        // The best of a few, as other programs run too
        var ours: u64 = std.math.maxInt(u64);
        var asking = ours;
        for (0..5) |_| {
            const a = os.time.nanos();
            for (0..n) |_| sum +%= load(u64, at).?;
            const b = os.time.nanos();
            var out: u64 = 0;
            for (0..n) |_| {
                _ = os.memory.isReadable(at, 8) and os.memory.readSafe(at, std.mem.asBytes(&out));
                sum +%= out;
            }
            const c = os.time.nanos();
            ours = @min(ours, @as(u64, @intCast(b - a)));
            asking = @min(asking, @as(u64, @intCast(c - b)));
        }
        std.mem.doNotOptimizeAway(sum);
        // Asking first is two system calls a read
        try testing.expect(ours * 10 < asking);
    }
};

test {
    _ = tests;
}
